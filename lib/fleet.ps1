function Get-ManualGap([int[]]$Fleet) {
  $m = $S.Manual
  if (-not $m -or -not $m.Found) { return "the manual GPU file was not found" }
  if ($m.Bad.Count -gt 0) { return ("{0} line(s) of the manual GPU file are not valid" -f $m.Bad.Count) }
  $missing = @($Fleet | Where-Object { -not $m.Lines.ContainsKey($_) })
  if ($missing.Count -gt 0) { return ("no line for instance(s) " + (($missing | ForEach-Object { "#$_" }) -join ", ")) }
  return $null
}

function Invoke-FleetPhase {
  $gpuId = [string]$Run.Gpu.id
  $tplId = [string]$Run.Template.id
  $plainNs = [int[]]@(Get-FleetNumber | Where-Object { $_ -ge 3 })
  foreach ($n in (Get-FleetNumber)) {
    $instanceName = "cat-$($S.RunTag)-f$n"
    $S.Names.Add($instanceName)
    $createBody = [ordered]@{ type = "gpu"; name = $instanceName; gpu_type = $gpuId; gpu_count = 1; template = $tplId; container_disk_gb = $Mech.ContainerDiskGb; auto_terminate_after_minutes = $Run.T }
    $S.Fleet[$n] = @{ N = $n; Name = $instanceName; IdemKey = ("cat-$($S.RunTag)-f$n-" + [guid]::NewGuid().ToString("N")); BodyText = ($createBody | ConvertTo-Json -Compress); Id = $null; T0Ms = $null; T1Ms = $null; T2Ms = $null; Running = $false; Conn = $null; AutoAt = $null; StartedAt = $null; CreateAnswer = $null }
  }
  $b1Others = $(if ($Run.FleetN -gt 3) { "#3 to #$($Run.FleetN)" } else { "#3" })
  Invoke-Scenario -Name "B1 idempotency storm" -Expected ("10 parallel creates of #1 with one Idempotency-Key and one body, sent with the create of {0} (each with its own key): one id for #1 (201 once, the rest replays, 409 or 429, every 201 and replay with that id); {0} created; GET /instances?name=#1 lists exactly one; #1's key with another body answers 422 idempotency_key_reused; after settlement, only that id carries charge lines" -f $b1Others) -Body {
    param($sc)
    $reqs = [System.Collections.Generic.List[object]]::new()
    for ($i = 1; $i -le 10; $i++) { $reqs.Add(@{ Tag = "1"; Method = "POST"; Path = "/v1/compute/instances"; BodyText = $S.Fleet[1].BodyText; Headers = @{ "Idempotency-Key" = $S.Fleet[1].IdemKey } }) }
    foreach ($n in $plainNs) { $reqs.Add(@{ Tag = [string]$n; Method = "POST"; Path = "/v1/compute/instances"; BodyText = $S.Fleet[$n].BodyText; Headers = @{ "Idempotency-Key" = $S.Fleet[$n].IdemKey } }) }
    Wait-RateRoom -Class "start" -Need (1 + $plainNs.Count)
    Wait-RateRoom -Class "read" -Need (9 + $plainNs.Count + 1)
    $storm = Invoke-ParallelApi -Who "fleet" -Requests $reqs.ToArray()
    $calls = [System.Collections.Generic.List[object]]::new()
    foreach ($n in @(1) + $plainNs) { $S.Fleet[$n].T0Ms = $storm.GoAtMs }
    foreach ($o in $storm.Results) {
      Add-Rid $sc $o.R
      $n = [int]$o.Tag
      $id = if ($o.R.Status -eq 201 -and $o.R.Json) { [string]$o.R.Json.id } else { $null }
      if ($id) { Add-Created -Id $id -Name $S.Fleet[$n].Name -Who "fleet"; Add-Seen $n $id; Register-CreateAnswer $n $o.R }
      $calls.Add([ordered]@{ instance = "#" + $o.Tag; status = $o.R.Status; code = $o.R.Code; id = $id; idempotent_replayed = ($o.R.Replayed -eq "true"); ms = $o.R.Ms; sent_offset_ms = ($o.R.SentAtMs - $storm.GoAtMs); no_answer = [bool]$o.R.Transport })
    }
    $oneCalls = @($calls | Where-Object { $_.instance -eq "#1" })
    $oneFirst = @($oneCalls | Where-Object { $_.status -eq 201 -and -not $_.idempotent_replayed }).Count
    $oneBad = @($oneCalls | Where-Object { $_.status -notin 201, 409, 429 }).Count
    $follow = [ordered]@{}
    foreach ($n in @(1) + $plainNs) {
      $have = @($calls | Where-Object { $_.instance -eq "#$n" -and $_.id } | Select-Object -First 1)
      if ($have.Count -gt 0) { $S.Fleet[$n].Id = $have[0].id; $S.Fleet[$n].CreateAnswer = [ordered]@{ status = 201; code = $null }; continue }
      $att = [System.Collections.Generic.List[object]]::new()
      $resp = Send-Create -Who "fleet" -IdemKey $S.Fleet[$n].IdemKey -BodyText $S.Fleet[$n].BodyText -Name $S.Fleet[$n].Name -Sc $sc -Attempts $att
      if ($resp.Status -eq 201) { $S.Fleet[$n].Id = [string]$resp.Json.id; Add-Seen $n $S.Fleet[$n].Id; Register-CreateAnswer $n $resp }
      $S.Fleet[$n].CreateAnswer = [ordered]@{ status = $resp.Status; code = $resp.Code }
      $follow["#$n"] = [ordered]@{ final_status = $resp.Status; final_code = $resp.Code; attempts = $att }
    }
    $rp = Send-Create -Who "fleet" -IdemKey $S.Fleet[1].IdemKey -BodyText $S.Fleet[1].BodyText -Name $S.Fleet[1].Name -Sc $sc -Attempts $null
    $rpId = if ($rp.Json) { [string](Get-Field $rp.Json "id") } else { $null }
    Add-Seen 1 $rpId
    $replayOk = ($rp.Status -eq 201 -and $rp.Replayed -eq "true" -and $rpId -eq $S.Fleet[1].Id)
    $ln = Invoke-Api -Who "fleet" -Method GET -Path ("/v1/compute/instances?name=" + [uri]::EscapeDataString($S.Fleet[1].Name))
    Add-Rid $sc $ln
    $listed = if ($ln.Status -eq 200) { @($ln.Json.data | Where-Object { [string]$_.name -eq $S.Fleet[1].Name }) } else { @() }
    foreach ($it in $listed) { Add-Created -Id ([string]$it.id) -Name ([string]$it.name) -Who "fleet"; Add-Seen 1 ([string]$it.id) }
    $otherName = "cat-$($S.RunTag)-f1x"
    $S.Names.Add($otherName)
    $other = [ordered]@{ type = "gpu"; name = $otherName; gpu_type = $gpuId; gpu_count = 1; template = $tplId; container_disk_gb = $Mech.ContainerDiskGb; auto_terminate_after_minutes = $Run.T }
    $ro = Invoke-Api -Who "fleet" -Method POST -Path "/v1/compute/instances" -BodyText ($other | ConvertTo-Json -Compress) -Headers @{ "Idempotency-Key" = $S.Fleet[1].IdemKey }
    Add-Rid $sc $ro
    if ($ro.Status -eq 201 -and $ro.Json) { Add-Created -Id ([string]$ro.Json.id) -Name $otherName -Who "fleet" }
    $listedOne = ($listed.Count -eq 1 -and [string]$listed[0].id -eq $S.Fleet[1].Id)
    $idsOne = @($S.SeenIds[1])
    $created = [ordered]@{ "#1" = [bool]$S.Fleet[1].Id }
    foreach ($n in $plainNs) { $created["#$n"] = [bool]$S.Fleet[$n].Id }
    $sc.observed = [ordered]@{
      calls = $calls; storm_first_answers_201 = $oneFirst; storm_other_answers = $oneBad; ids_seen_for_1 = $idsOne.Count
      follow_ups_same_key = $follow
      replay_after_storm = [ordered]@{ status = $rp.Status; idempotent_replayed = ($rp.Replayed -eq "true"); same_id = ($rpId -eq $S.Fleet[1].Id) }
      list_by_name = [ordered]@{ status = $ln.Status; count = $listed.Count; same_id = $listedOne }
      same_key_other_body = [ordered]@{ status = $ro.Status; code = $ro.Code }
      created = $created
    }
    $plainOk = @($plainNs | Where-Object { -not $S.Fleet[$_].Id }).Count -eq 0
    $sc.status = $(if ($idsOne.Count -eq 1 -and $oneBad -eq 0 -and $oneFirst -le 1 -and $replayOk -and $listedOne -and
        $ro.Status -eq 422 -and $ro.Code -eq "idempotency_key_reused" -and $plainOk) { "PASS" } else { "FAIL" })
    $S.Deferred["B1"] = $sc
  }

  Invoke-Scenario -Name "E1 lost answer then retry" -Expected "the create of #2 is cancelled after it is sent, so its answer cannot arrive; sent again with the same Idempotency-Key and body until an answer (bounded): one 201 (a replay when the first reached the platform), GET /instances?name=#2 lists exactly one; after settlement, one instance carries charge lines" -Body {
    param($sc)
    $f = $S.Fleet[2]
    $cancelMs = [int]$Mech.LostAnswerMinCancelMs
    if ($null -ne $S.ShortestCreateMs) { $cancelMs = [int][math]::Max($cancelMs, [math]::Floor($S.ShortestCreateMs / 2)) }
    Wait-RateRoom -Class "start" -Need 1
    $f.T0Ms = Get-EpochMillisecond
    $first = Invoke-Api -Who "fleet" -Method POST -Path "/v1/compute/instances" -BodyText $f.BodyText -Headers @{ "Idempotency-Key" = $f.IdemKey } -CancelAfterMs $cancelMs
    Add-Rid $sc $first
    $firstLost = ($first.Status -eq 0)
    if ($first.Status -eq 201) { $f.Id = [string]$first.Json.id; Add-Created -Id $f.Id -Name $f.Name -Who "fleet"; Add-Seen 2 $f.Id; Register-CreateAnswer 2 $first }
    $att = [System.Collections.Generic.List[object]]::new()
    $final = Send-Create -Who "fleet" -IdemKey $f.IdemKey -BodyText $f.BodyText -Name $f.Name -Sc $sc -Attempts $att -MaxSends $Mech.LostAnswerMaxSends
    if ($final.Status -eq 201) { $f.Id = [string]$final.Json.id; Add-Seen 2 $f.Id; Register-CreateAnswer 2 $final }
    $f.CreateAnswer = [ordered]@{ status = $final.Status; code = $final.Code }
    $saw409 = @($att | Where-Object { $_.status -eq 409 }).Count -gt 0
    $ln = Invoke-Api -Who "fleet" -Method GET -Path ("/v1/compute/instances?name=" + [uri]::EscapeDataString($f.Name))
    Add-Rid $sc $ln
    $listed = if ($ln.Status -eq 200) { @($ln.Json.data | Where-Object { [string]$_.name -eq $f.Name }) } else { @() }
    foreach ($it in $listed) { Add-Created -Id ([string]$it.id) -Name ([string]$it.name) -Who "fleet"; Add-Seen 2 ([string]$it.id) }
    $isOne = ($listed.Count -eq 1 -and [string]$listed[0].id -eq $f.Id)
    $sc.observed = [ordered]@{
      cancel_after_ms = $cancelMs
      first_send = [ordered]@{ answered = (-not $firstLost); status = $first.Status; outcome = $(if ($firstLost) { "no answer (" + $first.Transport + ")" } else { "answered" }) }
      retries_same_key = $att; final = [ordered]@{ status = $final.Status; code = $final.Code; idempotent_replayed = ($final.Replayed -eq "true") }
      time_to_recover_ms = $(if ($final.Status -eq 201) { ($final.SentAtMs + $final.Ms) - $f.T0Ms } else { $null })
      list_by_name = [ordered]@{ status = $ln.Status; count = $listed.Count; same_id = $isOne }
      ids_seen_for_2 = $S.SeenIds[2].Count
    }
    if ($final.Status -ne 201 -or -not $isOne -or $S.SeenIds[2].Count -ne 1) { $sc.status = "FAIL" }
    elseif (-not $firstLost) { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("The first answer arrived before the cancel: no answer was lost.") }
    elseif ($final.Replayed -eq "true" -or $saw409) { $sc.status = "PASS" }
    else { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("The retry was not a replay: the first request may not have reached the platform before the cancel.") }
    $S.Deferred["E1"] = $sc
  }

  $fleetIds = @(Get-FleetNumber | Where-Object { $S.Fleet[$_].Id } | ForEach-Object { $S.Fleet[$_].Id })
  if ($fleetIds.Count -gt 0) {
    Invoke-Scenario -Name "B2 time to running" -Expected "each created instance reaches running with its connection details (an instance not created is listed with its create answer: INCONCLUSIVE for it); T1 (201 received) and T2 (running seen) in ms from T0 (create sent); T2 is bounded by the poll interval" -Body {
      param($sc)
      $delays = [System.Collections.Generic.List[long]]::new()
      $res = Wait-InstanceState -Who "fleet" -Ids $fleetIds -Want @("running") -Halt @("failed", "terminating", "terminated") -Sc $sc -Delays $delays
      $rows = [ordered]@{}
      foreach ($n in (Get-FleetNumber)) {
        $f = $S.Fleet[$n]
        if (-not $f.Id) { continue }
        $x = $res[$f.Id]
        if ($x -and $x.Status -eq "running") {
          $f.T2Ms = $x.SeenAtMs
          $f.AutoAt = Get-Field $x.Json "auto_terminate_at"
          $f.StartedAt = Get-Field $x.Json "started_at"
          $conn = Get-Field $x.Json "connection.ssh"
          $connValid = [bool]$conn -and (Test-ConnectionValue -HostName ([string]$conn.host) -User ([string]$conn.user) -Port $conn.port)
          if ($connValid) { $f.Conn = @{ Host = [string]$conn.host; Port = [int]$conn.port; User = [string]$conn.user }; $S.Hosts.Add([string]$conn.host) }
          elseif ($conn) { Show-Line ("Instance #{0}: its connection details are not a plain host name, user and port, so no command is printed for it." -f $n) }
          if ($conn) { $f.Running = $true }
          $rows["#$n"] = [ordered]@{ status = "running"; t1_ms = $(if ($f.T1Ms) { $f.T1Ms - $f.T0Ms } else { $null }); t2_ms = ($f.T2Ms - $f.T0Ms); auto_terminate_at = $f.AutoAt; started_at = $f.StartedAt; auto_terminate_at_is_started_plus_minutes = ($null -ne $f.AutoAt -and $null -ne $f.StartedAt -and [long]$f.AutoAt -eq [long]$f.StartedAt + 60 * $Run.T); connection_offered = [bool]$conn; connection_valid = $connValid }
        } else {
          $rows["#$n"] = [ordered]@{ status = $(if ($x) { $x.Status } else { "not running before the limit" }) }
        }
      }
      $sc.observed = [ordered]@{ instances = $rows; poll_interval_ms = [ordered]@{ floor = $Mech.MinPollMs; used_max = $(if ($delays.Count) { ($delays | Measure-Object -Maximum).Maximum } else { $null }) } }
      $sc.notes.Add("T2 is the first poll that showed running: it is late by at most one poll interval.")
      Resolve-FleetVerdict -Sc $sc -Good @(Get-FleetNumber | Where-Object { $S.Fleet[$_].Running }).Count -TestedNs ([int[]]@(Get-FleetNumber | Where-Object { $S.Fleet[$_].Id }))
    }
  } else { Skip-Scenario "B2 time to running" "no fleet instance was created" }

  $runningFleet = [int[]]@(Get-FleetNumber | Where-Object { $S.Fleet[$_].Running })

  if ($runningFleet.Count -gt 0) {
    $autoMin = $runningFleet | ForEach-Object { $S.Fleet[$_].AutoAt } | Where-Object { $null -ne $_ } | ForEach-Object { [long]$_ } | Measure-Object -Minimum
    $slowest = (@($runningFleet | ForEach-Object { $S.Fleet[$_].T2Ms - $S.Fleet[$_].T0Ms }) | Measure-Object -Maximum).Maximum
    $reserveMs = [long]$Mech.PauseReserveFactor * [long]$slowest
    $pauseUntilMs = if ($autoMin.Count -gt 0) { [long]$autoMin.Minimum * 1000 - $reserveMs } else { $S.DeadlineMs }
    $pauseUntilMs = [math]::Min($pauseUntilMs, $S.DeadlineMs)
    $pauseStartMs = Get-EpochMillisecond
    $allowMs = [math]::Max([long]0, [long]($pauseUntilMs - $pauseStartMs))
    Show-Line ""
    Show-ManualGpuCommand -Fleet ([int[]]@($runningFleet | Where-Object { $S.Fleet[$_].Conn }))
    Show-Line ("The pause allows {0} s: press Enter before {1} UTC. The first automatic delete is at {2} UTC. {3} x the slowest time to running ({4} ms) is kept for the stop and start of B5." -f [math]::Floor($allowMs / 1000), [DateTimeOffset]::FromUnixTimeMilliseconds($pauseUntilMs).ToString("HH:mm:ss", $Inv), $(if ($autoMin.Count -gt 0) { [DateTimeOffset]::FromUnixTimeSeconds([long]$autoMin.Minimum).ToString("HH:mm:ss", $Inv) } else { "not set" }), $Mech.PauseReserveFactor, $slowest)
    if ($allowMs -le 0) { Show-Line "No time is left for the manual step. Press Enter now; B3 and B4 will be INCONCLUSIVE." }
    $null = Read-Answer "Run the manual GPU step now, then press Enter"
    $pauseEndMs = Get-EpochMillisecond
    $S.Pause = [ordered]@{ allowance_ms = $allowMs; pause_ms = ($pauseEndMs - $pauseStartMs); reserve_ms = $reserveMs; overran = ($pauseEndMs -gt $pauseUntilMs) }
    if ($S.Pause.overran) { Show-Line "The pause went past its limit. The later fleet steps may find instances already deleted." }
    Test-Deadline
    $manualFound = Test-Path -LiteralPath $Run.ManualPath -PathType Leaf
    $manualText = if ($manualFound) { [string[]]@(Get-Content -LiteralPath $Run.ManualPath -Encoding utf8 -TotalCount ($Mech.ManualLinesMax + 1)) } else { [string[]]@() }
    $S.Manual = ConvertFrom-ManualGpuText -Line $manualText -RunTag $S.RunTag -FleetSize $Run.FleetN -MaxLines $Mech.ManualLinesMax
    $S.Manual.FileName = Split-Path -Leaf $Run.ManualPath
    $S.Manual.Found = $manualFound
    Show-Line ("Manual GPU file: {0}; {1} valid line(s), {2} not valid." -f $(if ($manualFound) { "found" } else { "not found" }), $S.Manual.Lines.Count, $S.Manual.Bad.Count)
    $fleetAfter = [ordered]@{}
    foreach ($n in $runningFleet) {
      $g = Invoke-Api -Who "fleet" -Method GET -Path "/v1/compute/instances/$($S.Fleet[$n].Id)"
      $st = if ($g.Status -eq 200 -and $g.Json) { [string]$g.Json.status } else { "not read ($($g.Status))" }
      if ($st -ne "running") { $S.Fleet[$n].Running = $false }
      $fleetAfter["#$n"] = $st
    }
    $S.Pause.fleet_after = $fleetAfter

    Invoke-Scenario -Name "B3 time to first GPU compute" -Expected "for each running instance, bench.py's line: CUDA device found (T4) and a first GPU computation done (T5), on the GPU type ordered; T0-T2 from this script, T3-T5 from bench.py; time to first GPU compute = T5 - T0" -Body {
      param($sc)
      $gap = Get-ManualGap $runningFleet
      $rows = [ordered]@{}
      $okCount = 0; $failed = 0
      foreach ($n in $runningFleet) {
        $f = $S.Fleet[$n]
        $j = if ($S.Manual) { $S.Manual.Lines[$n] } else { $null }
        if (-not $j) { $rows["#$n"] = [ordered]@{ line = "none" }; continue }
        $smiName = [string](Get-Field $j "nvidia_smi.name")
        $typeName = [string]$S.Meta.gpu_type_name
        $match = (Test-GpuMatch $smiName $typeName) -or (Test-GpuMatch ([string]$j.device) $typeName)
        if ($j.ok -ne $true) {
          $failed++
          $rows["#$n"] = [ordered]@{ ok = $false; cuda_available = (Get-Field $j "cuda_available"); error = (Limit-Text ([string](Get-Field $j "error"))); nvidia_smi = (Get-Field $j "nvidia_smi") }
          continue
        }
        $t3 = [long]$j.t3_bench_started_ms; $t4 = [long]$j.t4_cuda_found_ms; $t5 = [long]$j.t5_first_compute_ms
        if (-not $match) { $failed++ } else { $okCount++ }
        $rows["#$n"] = [ordered]@{
          epoch_ms = [ordered]@{ t0_create_sent = $f.T0Ms; t1_201_received = $f.T1Ms; t2_running_seen = $f.T2Ms; t3_bench_started = $t3; t4_cuda_found = $t4; t5_first_compute = $t5 }
          ms_from_t0 = [ordered]@{ t1 = $(if ($f.T1Ms) { $f.T1Ms - $f.T0Ms } else { $null }); t2 = $f.T2Ms - $f.T0Ms; t3 = $t3 - $f.T0Ms; t4 = $t4 - $f.T0Ms; t5 = $t5 - $f.T0Ms }
          time_to_first_gpu_compute_ms = $t5 - $f.T0Ms
          on_instance_ms = [ordered]@{ cuda_found_after_bench_start = $t4 - $t3; first_compute_after_bench_start = $t5 - $t3 }
          manual_step_ms = $t3 - $f.T2Ms
          clocks_consistent = ($t3 -ge $f.T2Ms -and $t4 -ge $t3 -and $t5 -ge $t4)
          device = [string]$j.device; nvidia_smi = $j.nvidia_smi; versions = $j.versions; matches_gpu_type = $match
          match_tokens = [ordered]@{ device = @(ConvertTo-GpuToken ([string]$j.device)); nvidia_smi_name = @(ConvertTo-GpuToken $smiName); gpu_type_name = @(ConvertTo-GpuToken $typeName) }
        }
      }
      $sc.observed = [ordered]@{ manual_file = $(if ($S.Manual) { [ordered]@{ name = $S.Manual.FileName; found = $S.Manual.Found; lines = $S.Manual.Count; valid = $S.Manual.Lines.Count; not_valid = @($S.Manual.Bad) } } else { $null }); pause = $S.Pause; instances = $rows }
      $sc.notes.Add("T0-T2 are this computer's clock; T3-T5 are the instance's clock (both are normally kept by NTP; not checked). clocks_consistent is false when the two clocks disagree.")
      $sc.notes.Add("T3 is when bench.py started on the instance, after the manual step: T5 - T0 includes the operator's time (manual_step_ms). The platform part is T2 - T0; the on-instance part is T5 - T3.")
      $sc.notes.Add("matches_gpu_type: the device name (nvidia-smi or torch) against the GPU type's display name, after a normalisation (case, spaces and dashes, the NVIDIA prefix, memory words; 'sxm' agrees with 'sxm4'); match_tokens shows both sides.")
      if ($gap) { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("Not measured in full: $gap.") }
      elseif ($failed -gt 0) { $sc.status = "FAIL" }
      else { Resolve-FleetVerdict -Sc $sc -Good $okCount -TestedNs $runningFleet }
      $firstOk = @($runningFleet | Where-Object { $S.Manual -and $S.Manual.Lines[$_] -and $S.Manual.Lines[$_].ok -eq $true } | Select-Object -First 1)
      if ($firstOk.Count -gt 0) {
        $j = $S.Manual.Lines[$firstOk[0]]
        $S.Env.cuda = [string](Get-Field $j "versions.cuda"); $S.Env.torch = [string](Get-Field $j "versions.torch"); $S.Env.driver = [string](Get-Field $j "nvidia_smi.driver_version"); $S.Env.device = [string]$j.device
      }
    }

    Invoke-Scenario -Name "B4 benchmark" -Expected "for each running instance, bench.py's line with the template's torch: fixed BF16 matmul size, warm-up then N measured rounds (median TFLOPS and coefficient of variation), device memory copy, host-to-device and device-to-host transfer, CUDA init time and peak GPU memory, with raw samples; spread between the instances tested ($($Run.FleetN) when all were created)" -Body {
      param($sc)
      $gap = Get-ManualGap $runningFleet
      $rows = [ordered]@{}
      $medians = [System.Collections.Generic.List[double]]::new(); $copyMed = [System.Collections.Generic.List[double]]::new()
      $failed = 0
      foreach ($n in $runningFleet) {
        $j = if ($S.Manual) { $S.Manual.Lines[$n] } else { $null }
        if (-not $j) { $rows["#$n"] = [ordered]@{ line = "none" }; continue }
        if ($j.ok -ne $true) { $failed++; $rows["#$n"] = [ordered]@{ ok = $false; error = (Limit-Text ([string](Get-Field $j "error"))) }; continue }
        $medians.Add([double]$j.bf16_tflops.median); $copyMed.Add([double]$j.device_memory_copy_gb_s.median)
        $rows["#$n"] = [ordered]@{
          ok = $true; device = [string]$j.device; settings = (Get-Field $j "settings")
          bf16_matmul_tflops_median = $j.bf16_tflops.median; bf16_matmul_tflops_cv_percent = $j.bf16_tflops.cv_percent
          device_memory_copy_gb_s_median = $j.device_memory_copy_gb_s.median
          host_to_device_gb_s_median = $j.h2d_gb_s.median; device_to_host_gb_s_median = $j.d2h_gb_s.median
          cuda_init_ms = $j.cuda_init_ms; peak_gpu_memory_gib = $j.peak_gpu_memory_gib; bench_total_s = (Get-Field $j "total_s")
          raw = [ordered]@{ matmul_ms = @(Get-Field $j "matmul_ms"); bf16_tflops = @(Get-Field $j "bf16_tflops.samples"); device_memory_copy_gb_s = @(Get-Field $j "device_memory_copy_gb_s.samples"); h2d_gb_s = @(Get-Field $j "h2d_gb_s.samples"); d2h_gb_s = @(Get-Field $j "d2h_gb_s.samples") }
        }
      }
      $spread = {
        param($v)
        if ($v.Count -lt 2) { return $null }
        $mean = ($v | Measure-Object -Average).Average
        if ($mean -le 0) { return $null }
        return [math]::Round((($v | Measure-Object -Maximum).Maximum - ($v | Measure-Object -Minimum).Minimum) / $mean * 100, 2)
      }
      $sc.observed = [ordered]@{
        per_instance = $rows
        instances_tested = $medians.Count
        spread_between_the_instances_tested = [ordered]@{ tflops_median_percent = (& $spread $medians); device_copy_median_percent = (& $spread $copyMed) }
      }
      $sc.notes.Add(("The spread is between the {0} instances tested, not a property of the whole platform." -f $medians.Count))
      if ($gap) { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("Not measured in full: $gap.") }
      elseif ($failed -gt 0) { $sc.status = "FAIL" }
      else { Resolve-FleetVerdict -Sc $sc -Good $medians.Count -TestedNs $runningFleet }
    }
  } else {
    Skip-Scenario "B3 time to first GPU compute" "no fleet instance is running"
    Skip-Scenario "B4 benchmark" "no fleet instance is running"
  }

  $liveFleet = [int[]]@(Get-FleetNumber | Where-Object { $S.Fleet[$_].Running })
  $one = $S.Fleet[1]

  if ($null -ne $Keys["instances-read-only"]) {
    Invoke-Scenario -Name "E6 read-only custom key" -Expected "a custom key with instances read-only: a create probe answers 403 compute_scope_insufficient, then stop and DELETE of instance #1 answer 403 compute_scope_insufficient, and #1 stays running" -Body {
      param($sc)
      if (-not $one.Running) { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("Instance #1 is not running."); return }
      $p = Invoke-Api -Who "instances-read-only" -Method POST -Path "/v1/compute/instances" -BodyText "{}" -Headers @{ "Idempotency-Key" = ("cat-e3-" + [guid]::NewGuid().ToString("N")) }
      Add-Rid $sc $p
      if (-not ($p.Status -eq 403 -and $p.Code -eq "compute_scope_insufficient")) {
        $sc.observed = [ordered]@{ probe = [ordered]@{ status = $p.Status; code = $p.Code }; stop_and_delete_sent = $false }
        $sc.notes.Add("The key is not read-only on instances: stop and DELETE were not sent, to protect instance #1.")
        $sc.status = "FAIL"; return
      }
      $s1 = Invoke-Api -Who "instances-read-only" -Method POST -Path "/v1/compute/instances/$($one.Id)/stop"
      $d1 = Invoke-Api -Who "instances-read-only" -Method DELETE -Path "/v1/compute/instances/$($one.Id)"
      Add-Rid $sc $s1; Add-Rid $sc $d1
      $after = Invoke-Api -Who "fleet" -Method GET -Path "/v1/compute/instances/$($one.Id)"
      Add-Rid $sc $after
      $st = if ($after.Json) { [string]$after.Json.status } else { $null }
      $sc.observed = [ordered]@{ probe = [ordered]@{ status = $p.Status; code = $p.Code }; stop = [ordered]@{ status = $s1.Status; code = $s1.Code }; delete = [ordered]@{ status = $d1.Status; code = $d1.Code }; instance_1_after = $st }
      $sc.status = $(if ($s1.Status -eq 403 -and $s1.Code -eq "compute_scope_insufficient" -and $d1.Status -eq 403 -and $d1.Code -eq "compute_scope_insufficient" -and $st -eq "running") { "PASS" } else { "FAIL" })
    }
  } else { Skip-Scenario "E6 read-only custom key" "the instances-read-only key was not given" }

  if ($null -ne $Keys["second-account"]) {
    Invoke-Scenario -Name "E7 cross-account isolation" -Expected "with a compute key of a second account: GET, stop, DELETE and charges of instance #1 each answer exactly as an unknown id does (same status and code: 404 not_found, or 403 compute_scope_insufficient for stop and DELETE when the key is Read only); the list holds none of the main account's instances; afterwards #1's state and its existing charge lines are unchanged (read with the fleet key)" -Body {
      param($sc)
      if (-not $one.Running) { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("Instance #1 is not running."); return }
      $nowS = [long][math]::Floor((Get-EpochMillisecond) / 1000)
      $before = Invoke-Api -Who "fleet" -Method GET -Path "/v1/compute/instances/$($one.Id)"
      $chBefore = Get-ChargeLine -Who "fleet" -Id $one.Id -FromS $S.RunStartS -ToS $nowS -Sc $sc
      Add-Rid $sc $before
      $unknown = "gpu_catx$($S.RunTag)unknownz"
      $rows = [ordered]@{}; $same = 0
      foreach ($c in @(
          @{ L = "get"; M = "GET"; Sfx = "" }, @{ L = "stop"; M = "POST"; Sfx = "/stop" }, @{ L = "delete"; M = "DELETE"; Sfx = "" }, @{ L = "charges"; M = "GET"; Sfx = "/charges" })) {
        $real = Invoke-Api -Who "second-account" -Method $c.M -Path ("/v1/compute/instances/" + $one.Id + $c.Sfx)
        $unk = Invoke-Api -Who "second-account" -Method $c.M -Path ("/v1/compute/instances/" + $unknown + $c.Sfx)
        Add-Rid $sc $real; Add-Rid $sc $unk
        $isSame = Test-SameRefusal $real $unk
        if ($isSame) { $same++ }
        $rows[$c.L] = [ordered]@{ instance_1 = [ordered]@{ status = $real.Status; code = $real.Code }; unknown_id = [ordered]@{ status = $unk.Status; code = $unk.Code }; same_answer = $isSame }
      }
      $list = Get-InstancePage -Who "second-account" -Sc $sc
      $mainIds = @($S.Created | ForEach-Object { $_.Id })
      $leaks = @($list.Items | Where-Object { $mainIds -contains [string]$_.id -or ([string]$_.name).Contains($S.RunTag) }).Count
      $after = Invoke-Api -Who "fleet" -Method GET -Path "/v1/compute/instances/$($one.Id)"
      Add-Rid $sc $after
      $chAfter = Get-ChargeLine -Who "fleet" -Id $one.Id -FromS $S.RunStartS -ToS ([long][math]::Floor((Get-EpochMillisecond) / 1000)) -Sc $sc
      $stateSame = ($before.Json -and $after.Json -and [string]$before.Json.status -eq [string]$after.Json.status -and [string]$after.Json.status -eq "running" -and
        (Get-Field $before.Json "started_at") -eq (Get-Field $after.Json "started_at") -and $null -eq (Get-Field $after.Json "ended_at"))
      $afterById = @{}; foreach ($l in $chAfter.Lines) { $afterById[[string]$l.id] = $l }
      $changed = 0
      foreach ($l in $chBefore.Lines) { $m = $afterById[[string]$l.id]; if (-not $m -or [string]$m.amount_dzd -ne [string]$l.amount_dzd) { $changed++ } }
      $beforeIds = @($chBefore.Lines | ForEach-Object { [string]$_.id })
      $newOther = @($chAfter.Lines | Where-Object { $beforeIds -notcontains [string]$_.id -and ($_.type -ne "charge" -or $_.billed_status -ne "running") }).Count
      $sc.observed = [ordered]@{
        by_id = $rows; list = [ordered]@{ status = $list.Status; code = $list.Code; items = $list.Items.Count; main_account_instances = $leaks }
        instance_1 = [ordered]@{ state_unchanged = $stateSame; existing_charge_lines_changed = $changed; new_lines_other_than_running_charges = $newOther; charge_lines_before = $chBefore.Lines.Count; charge_lines_after = $chAfter.Lines.Count }
      }
      $sc.notes.Add("New running charge lines of #1 between the two reads are its normal billing while it runs.")
      if (@($rows.Values | Where-Object { $_.instance_1.status -eq 403 }).Count -gt 0) { $sc.notes.Add("The second-account key is Read only: stop and DELETE are refused (403 compute_scope_insufficient) before the id is looked up, for the real and the unknown id alike. The rule checked is no difference between a real and an unknown id.") }
      if ($list.Status -eq 401) { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("The second-account key was not accepted (401): isolation is not shown.") }
      elseif ($same -eq 4 -and $list.Status -eq 200 -and $leaks -eq 0 -and $stateSame -and $changed -eq 0 -and $newOther -eq 0 -and $chBefore.Ok -and $chAfter.Ok) { $sc.status = "PASS" }
      else { $sc.status = "FAIL" }
    }
  } else { Skip-Scenario "E7 cross-account isolation" "the second-account key was not given" }

  if ($liveFleet.Count -gt 0) {
    Invoke-Scenario -Name "B5 stop and start the fleet" -Expected "stop all in parallel and wait for stopped, then start all in parallel and wait for running; ms of each transition; auto_terminate_at unchanged" -Body {
      param($sc)
      $live = @($liveFleet)
      $ids = @($live | ForEach-Object { $S.Fleet[$_].Id })
      Wait-RateRoom -Class "action" -Need $ids.Count
      $stop = Invoke-ParallelApi -Who "fleet" -Requests @($live | ForEach-Object { @{ Tag = [string]$_; Method = "POST"; Path = "/v1/compute/instances/$($S.Fleet[$_].Id)/stop"; BodyText = $null; Headers = $null } })
      foreach ($o in $stop.Results) { Add-Rid $sc $o.R }
      $stopped = Wait-InstanceState -Who "fleet" -Ids $ids -Want @("stopped") -Halt @("failed", "terminating", "terminated") -Sc $sc
      $stoppedIds = @($ids | Where-Object { $stopped[$_] -and $stopped[$_].Status -eq "stopped" })
      Wait-RateRoom -Class "start" -Need $stoppedIds.Count
      $startReqs = @($live | Where-Object { $stoppedIds -contains $S.Fleet[$_].Id } | ForEach-Object { @{ Tag = [string]$_; Method = "POST"; Path = "/v1/compute/instances/$($S.Fleet[$_].Id)/start"; BodyText = $null; Headers = $null } })
      $start = if ($startReqs.Count -gt 0) { Invoke-ParallelApi -Who "fleet" -Requests $startReqs } else { [pscustomobject]@{ GoAtMs = (Get-EpochMillisecond); Results = @() } }
      $startAnswers = @{}
      foreach ($o in $start.Results) {
        Add-Rid $sc $o.R
        $resp = $o.R
        $tries = 1
        while ((($resp.Status -eq 429 -and $resp.Code -eq "concurrency_limit_exceeded") -or ($resp.Status -eq 503 -and $resp.Code -eq "service_unavailable")) -and $tries -lt $Mech.CreateRetryMax) {
          Start-Sleep -Milliseconds (Get-RetryDelay $resp)
          $resp = Invoke-Api -Who "fleet" -Method POST -Path "/v1/compute/instances/$($S.Fleet[[int]$o.Tag].Id)/start"
          Add-Rid $sc $resp
          $tries++
        }
        $startAnswers[$o.Tag] = @{ R = $resp; Tries = $tries }
      }
      $running = if ($stoppedIds.Count -gt 0) { Wait-InstanceState -Who "fleet" -Ids $stoppedIds -Want @("running") -Halt @("failed", "terminating", "terminated") -Sc $sc } else { @{} }
      $rows = [ordered]@{}
      foreach ($n in $live) {
        $f = $S.Fleet[$n]
        $so = @($stop.Results | Where-Object { $_.Tag -eq [string]$n })[0]
        $sa = $startAnswers[[string]$n]
        $x1 = $stopped[$f.Id]; $x2 = $running[$f.Id]
        $rows["#$n"] = [ordered]@{
          stop_status = $so.R.Status; stop_ms_to_stopped = $(if ($x1 -and $x1.Status -eq "stopped") { $x1.SeenAtMs - $stop.GoAtMs } else { $null })
          start_status = $(if ($sa) { $sa.R.Status } else { $null }); start_code = $(if ($sa) { $sa.R.Code } else { $null }); start_sends = $(if ($sa) { $sa.Tries } else { 0 })
          start_ms_to_running = $(if ($x2 -and $x2.Status -eq "running") { $x2.SeenAtMs - $start.GoAtMs } else { $null })
          auto_terminate_at_unchanged = $(if ($x2 -and $x2.Json -and $null -ne $f.AutoAt) { [long](Get-Field $x2.Json "auto_terminate_at") -eq [long]$f.AutoAt } else { $null })
        }
        if ($x2 -and $x2.Status -eq "running") { $conn = Get-Field $x2.Json "connection.ssh"; if ($conn -and (Test-ConnectionValue -HostName ([string]$conn.host) -User ([string]$conn.user) -Port $conn.port)) { $S.Hosts.Add([string]$conn.host) } } else { $f.Running = $false }
      }
      $sc.observed = $rows
      $good = @($rows.Values | Where-Object { $_.stop_status -eq 200 -and $null -ne $_.stop_ms_to_stopped -and $_.start_status -eq 200 -and $null -ne $_.start_ms_to_running -and $_.auto_terminate_at_unchanged -ne $false }).Count
      if ($S.Pause -and $S.Pause.overran -and $live.Count -lt $Run.FleetN) { $sc.notes.Add("The pause went past its limit: not every fleet instance was still running.") }
      Resolve-FleetVerdict -Sc $sc -Good $good -TestedNs ([int[]]$live)
    }
  } else { Skip-Scenario "B5 stop and start the fleet" "no fleet instance is running" }

  $extraNs = [int[]]@(Get-FleetNumber | Where-Object { $_ -gt 3 -and $S.Fleet[$_].Id })
  if ($S.Fleet[1].Id) {
    $b6Extra = $(if ($extraNs.Count -gt 0) { "; #4 to #$($Run.FleetN) deleted once each: 200, terminating or terminated" } else { "" })
    Invoke-Scenario -Name "B6 delete three times" -Expected ("#1 deleted 3 times: 200 every time; the first answer is terminating or terminated, the next ones leave it ended{0}" -f $b6Extra) -Body {
      param($sc)
      $f = $S.Fleet[1]
      $answers = [System.Collections.Generic.List[object]]::new()
      for ($i = 1; $i -le 3; $i++) {
        Test-Deadline
        $d = Invoke-Api -Who "fleet" -Method DELETE -Path "/v1/compute/instances/$($f.Id)"
        Add-Rid $sc $d
        $answers.Add([ordered]@{ send = $i; status = $d.Status; code = $d.Code; instance_status = $(if ($d.Json) { [string](Get-Field $d.Json "status") } else { $null }); ended_at = $(if ($d.Json) { Get-Field $d.Json "ended_at" } else { $null }) })
      }
      $sc.observed = [ordered]@{ "#1" = $answers }
      $ok = (@($answers | Where-Object { $_.status -ne 200 }).Count -eq 0 -and @($answers | Where-Object { $_.instance_status -notin "terminating", "terminated" }).Count -eq 0)
      if ($extraNs.Count -gt 0) {
        $others = [ordered]@{}
        foreach ($n in $extraNs) {
          Test-Deadline
          $d = Invoke-Api -Who "fleet" -Method DELETE -Path "/v1/compute/instances/$($S.Fleet[$n].Id)"
          Add-Rid $sc $d
          $ist = if ($d.Json) { [string](Get-Field $d.Json "status") } else { $null }
          $others["#$n"] = [ordered]@{ status = $d.Status; code = $d.Code; instance_status = $ist }
          if ($d.Status -ne 200 -or $ist -notin "terminating", "terminated") { $ok = $false }
        }
        $sc.observed["other_fleet_instances"] = $others
      }
      $sc.status = $(if ($ok) { "PASS" } else { "FAIL" })
    }
  } else { Skip-Scenario "B6 delete three times" "#1 was not created" }

  if ($S.Fleet[2].Id) {
    Invoke-Scenario -Name "E2 stop and delete at the same moment" -Expected "stop and DELETE of #2 sent at the same moment: DELETE answers 200, stop answers 200 or 409 invalid_instance_state (a 503 is not an accepted answer); #2 ends terminating or terminated and is not left running or stopped; after settlement, no running charge line of #2 starts after its ended_at" -Body {
      param($sc)
      $f = $S.Fleet[2]
      Wait-RateRoom -Class "action" -Need 2
      $par = Invoke-ParallelApi -Who "fleet" -Requests @(
        @{ Tag = "stop"; Method = "POST"; Path = "/v1/compute/instances/$($f.Id)/stop"; BodyText = $null; Headers = $null },
        @{ Tag = "delete"; Method = "DELETE"; Path = "/v1/compute/instances/$($f.Id)"; BodyText = $null; Headers = $null })
      $ans = [ordered]@{}
      $stopResp = $null
      foreach ($o in $par.Results) {
        Add-Rid $sc $o.R
        if ($o.Tag -eq "stop") { $stopResp = $o.R }
        $ans[$o.Tag] = [ordered]@{ status = $o.R.Status; code = $o.R.Code; instance_status = $(if ($o.R.Json) { [string](Get-Field $o.R.Json "status") } else { $null }); sent_offset_ms = ($o.R.SentAtMs - $par.GoAtMs); ms = $o.R.Ms }
      }
      $stop503 = ($null -ne $stopResp -and $stopResp.Status -eq 503)
      if ($stop503) {
        Show-Line ("E2: the stop answered 503 {0}. Expected 200 or 409 invalid_instance_state." -f $stopResp.Code)
        $sc.notes.Add("A 503 on the stop is not an accepted answer for this case: the expected answers are 200 (the stop came first) or 409 invalid_instance_state (the delete came first).")
      }
      $fin = Wait-InstanceState -Who "fleet" -Ids @($f.Id) -Want @("terminating", "terminated") -Halt @("failed") -Sc $sc -UntilMs ((Get-EpochMillisecond) + [long]$Run.Lag * 60000)
      $x = $fin[$f.Id]
      $S.E2EndedAt = if ($x -and $x.Json) { Get-Field $x.Json "ended_at" } else { $null }
      $ln = Invoke-Api -Who "fleet" -Method GET -Path ("/v1/compute/instances?name=" + [uri]::EscapeDataString($f.Name))
      Add-Rid $sc $ln
      $liveCount = if ($ln.Status -eq 200) { @($ln.Json.data | Where-Object { [string]$_.name -eq $f.Name -and [string]$_.status -in "running", "stopped", "pending", "stopping" }).Count } else { $null }
      $sc.observed = [ordered]@{ answers = $ans; stop_answered_503 = $stop503; final_status = $(if ($x) { $x.Status } else { "not ended before the limit" }); ended_at = $S.E2EndedAt; instances_of_2_left_live = $liveCount }
      $stopOk = Test-E2StopAnswer $stopResp
      $delOk = $ans.Contains("delete") -and $ans["delete"].status -eq 200
      $sc.status = $(if ($stopOk -and $delOk -and $x -and $x.Status -in "terminating", "terminated" -and $liveCount -eq 0) { "PASS" } else { "FAIL" })
      $S.Deferred["E2"] = $sc
    }
  } else { Skip-Scenario "E2 stop and delete at the same moment" "#2 was not created" }

  if ($S.Fleet[3].Id) {
    $S.B7 = @{ Id = $S.Fleet[3].Id; AutoAt = $S.Fleet[3].AutoAt; Rids = [System.Collections.Generic.List[string]]::new(); EndSeenMs = $null; EndStatus = $null; EndedAt = $null; NextPollMs = 0; Polls = 0 }
  }
}
