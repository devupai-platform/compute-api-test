function Invoke-CapPhase {
  $gpuId = [string]$Run.Gpu.id
  $tplId = [string]$Run.Template.id
  $cName = "cat-$($S.RunTag)-c1"
  $S.Names.Add($cName)
  $cBody = ([ordered]@{ type = "gpu"; name = $cName; gpu_type = $gpuId; gpu_count = 1; template = $tplId; container_disk_gb = $Mech.ContainerDiskGb; auto_terminate_after_minutes = $Run.T } | ConvertTo-Json -Compress)
  $crName = "cat-$($S.RunTag)-cr"
  $crBody = ([ordered]@{ type = "gpu"; name = $crName; gpu_type = $gpuId; gpu_count = 1; template = $tplId; container_disk_gb = $Mech.ContainerDiskGb; auto_terminate_after_minutes = $Run.T } | ConvertTo-Json -Compress)
  $hasRunway = ($null -ne $Run.RunwayMin)
  $crTitle = "C-RUNWAY look-ahead refusal"
  $crExpected = "with the limit-test key's first instance running and the limit-test key under its cap, a second create of the same configuration with the limit-test key answers 402 budget_exhausted: the cap left (below the look-ahead of two instances at the pre-flight, and only going down) cannot cover the minimum running time of both; the limit-test key is under its cap before and after the create (so the refusal is the look-ahead's, not the cap's); GET /instances?name= lists nothing for that name"
  $crBodyBlock = {
    param($sc)
    $S.Names.Add($crName)
    $laCr = Get-LookAheadNow $sc
    $lb = Invoke-Api -Who "limit-test" -Method GET -Path "/v1/compute/limits"
    Add-Rid $sc $lb
    $capB = Get-Money $lb.Raw "spending_cap_dzd"; $usedB = Get-Money $lb.Raw "spending_cap_used_dzd"
    Wait-RateRoom -Class "start" -Need 1
    $cr = Send-Create -Who "limit-test" -IdemKey ("cat-$($S.RunTag)-cr-" + [guid]::NewGuid().ToString("N")) -BodyText $crBody -Name $crName -Sc $sc -Attempts $null
    $la = Invoke-Api -Who "limit-test" -Method GET -Path "/v1/compute/limits"
    Add-Rid $sc $la
    $capA = Get-Money $la.Raw "spending_cap_dzd"; $usedA = Get-Money $la.Raw "spending_cap_used_dzd"
    $ln = Invoke-Api -Who "limit-test" -Method GET -Path ("/v1/compute/instances?name=" + [uri]::EscapeDataString($crName))
    Add-Rid $sc $ln
    $listed = if ($ln.Status -eq 200) { @($ln.Json.data | Where-Object { [string]$_.name -eq $crName }) } else { @() }
    $deleted = $null
    $crIds = [System.Collections.Generic.List[string]]::new()
    if ($cr.Status -eq 201 -and $cr.Json) { $crIds.Add([string]$cr.Json.id) }
    foreach ($it in $listed) { Add-Created -Id ([string]$it.id) -Name $crName -Who "limit-test"; if (-not $crIds.Contains([string]$it.id)) { $crIds.Add([string]$it.id) } }
    foreach ($id in $crIds) {
      $d = Invoke-Api -Who "limit-test" -Method DELETE -Path "/v1/compute/instances/$id"
      Add-Rid $sc $d
      $deleted = [ordered]@{ id = $id; delete_status = $d.Status }
      Show-Line ("C-RUNWAY: the second create with the limit-test key was accepted; instance {0} was deleted at once ({1})." -f $id, $d.Status) -Color "Red"
    }
    $underB = ($null -ne $capB -and $null -ne $usedB -and $usedB -lt $capB)
    $underA = ($null -ne $capA -and $null -ne $usedA -and $usedA -lt $capA)
    $sc.observed = [ordered]@{
      create = [ordered]@{ status = $cr.Status; code = $cr.Code; request_id_present = (Test-ReqId $cr.RequestId) }
      cap_dzd = (Format-Dec $capB); used_before_dzd = (Format-Dec $usedB); used_after_dzd = (Format-Dec $usedA)
      under_cap_before = $underB; under_cap_after = $underA
      cap_left_before_dzd = $(if ($null -ne $capB -and $null -ne $usedB) { Format-Dec ($capB - $usedB) } else { $null })
      minimum_running_minutes = $Run.RunwayMin
      required_one_instance_dzd = $(if ($Run.Runway) { Format-Dec $Run.Runway.One } else { $null })
      required_two_instances_dzd = $(if ($Run.Runway) { Format-Dec $Run.Runway.Two } else { $null })
      runway_at_create = $laCr.Public
      list_by_name = [ordered]@{ status = $ln.Status; count = $listed.Count }
      created_and_deleted = $deleted
    }
    $sc.notes.Add("The minimum running time is the value typed at the prompt: GET /v1/compute/limits does not carry it. cap_left_before_dzd is the cap less the settled charges; the look-ahead also counts the time of the first instance not yet billed, which only lowers what is left.")
    if ($cr.Status -eq 402 -and $cr.Code -eq "budget_exhausted" -and $listed.Count -eq 0 -and $crIds.Count -eq 0) {
      if ($underB -and $underA) { $sc.status = "PASS" }
      else { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("The limit-test key was not under its cap before and after the create: the 402 may be the cap's own refusal.") }
    } elseif ($cr.Status -eq 503) {
      $sc.status = "INCONCLUSIVE"; $sc.notes.Add("The create answered 503 after its retries: the look-ahead check was not answered.")
    } elseif ($crIds.Count -gt 0 -and $null -ne $laCr.Left -and $null -ne $laCr.Two -and $laCr.Left -ge $laCr.Two) {
      $sc.status = "INCONCLUSIVE"; $sc.notes.Add("At the create, the limit-test key's cap left was at or above the look-ahead of two instances at the hour price of that moment (runway_at_create): accepting it was not a look-ahead failure.")
    } else { $sc.status = "FAIL" }
  }

  if (-not $hasRunway) {
    $skip = Initialize-Scenario -Name $crTitle -Expected $crExpected
    $skip.status = "SKIPPED"
    $skip.skip_reason = "minimum running time not given"
    $skip.ms = 0
    $Scenarios.Add($skip)
    Show-Line ("-- {0}: SKIPPED (minimum running time not given)" -f $crTitle)
  }

  $cExpected = "the create with the limit-test key answers 201; the instance is polled, then GET /limits with the limit-test key; once it runs, C-RUNWAY is sent (when the minimum running time is given); after spending_cap_used_dzd reaches spending_cap_dzd the platform stops the instance (stopped) within the lag; at the stop, used is at or above the cap and the overshoot is at most one billing run at the running rate (bound_dzd, computed from the instance's own charge lines); after settlement no running charge line ends after the stop was seen; the time from the cap seen reached to the stop is recorded"
  Invoke-Scenario -Name "C-STOP spending cap stop" -Expected $cExpected -Body {
    param($sc)
    $laNow = Get-LookAheadNow $sc
    Wait-RateRoom -Class "start" -Need 1
    $att = [System.Collections.Generic.List[object]]::new()
    $t0 = Get-EpochMillisecond
    $c = Send-Create -Who "limit-test" -IdemKey ("cat-$($S.RunTag)-c1-" + [guid]::NewGuid().ToString("N")) -BodyText $cBody -Name $cName -Sc $sc -Attempts $att
    if ($c.Status -ne 201) {
      $sc.observed = [ordered]@{ create_status = $c.Status; create_code = $c.Code; attempts = $att; runway_at_create = $laNow.Public }
      if ($hasRunway -and $c.Status -eq 402 -and $c.Code -eq "budget_exhausted" -and $laNow.Public.under_cap) {
        $sc.status = "INCONCLUSIVE"
        $sc.notes.Add("The create with the limit-test key answered 402 budget_exhausted while the limit-test key was under its cap: the look-ahead refused it. The minimum running time typed, or the hour price at the create (runway_at_create), may not match the platform's; check them and the cap left against the look-ahead of one instance.")
      }
      return
    }
    $S.C1 = @{ Id = [string]$c.Json.id; StopSeenS = $null; StopSeenClock = $null }
    $samples = [System.Collections.Generic.List[object]]::new()
    $reach = $null; $stopSeen = $null; $endStatus = $null; $cap = $null; $usedAtStop = $null; $autoAt = $null; $maxDelay = 0
    $runwayDone = $false; $lastTMs = 0
    while ($true) {
      Test-Deadline
      $g = Invoke-Api -Who "limit-test" -Method GET -Path "/v1/compute/instances/$($S.C1.Id)"
      Add-Rid $sc $g
      $l = Invoke-Api -Who "limit-test" -Method GET -Path "/v1/compute/limits"
      Add-Rid $sc $l
      $cap = Get-Money $l.Raw "spending_cap_dzd"; $used = Get-Money $l.Raw "spending_cap_used_dzd"
      $st = if ($g.Json) { [string]$g.Json.status } else { $null }
      if ($g.Json -and $null -eq $autoAt -and $st -ne "pending") { $autoAt = Get-Field $g.Json "auto_terminate_at" }
      $tMs = (Get-EpochMillisecond) - $t0
      $lastTMs = $tMs
      $samples.Add([ordered]@{ t_ms = $tMs; spending_cap_used_dzd = (Format-Dec $used); status = $st })
      $atCap = ($null -ne $cap -and $null -ne $used -and $used -ge $cap)
      if ($null -eq $reach -and $atCap) { $reach = @{ TMs = $tMs; Used = $used } }
      if ($st -eq "stopped") {
        $stopSeen = $tMs; $usedAtStop = $used
        $srvS = ConvertFrom-HttpDate $g.ServerDate
        if ($null -ne $srvS) { $S.C1.StopSeenS = $srvS; $S.C1.StopSeenClock = "server Date header" }
        else { $S.C1.StopSeenS = [long][math]::Floor(($g.SentAtMs + $g.Ms) / 1000); $S.C1.StopSeenClock = "this computer (no Date header)" }
        break
      }
      if ($st -in "terminating", "terminated", "failed") { $endStatus = $st; break }
      if ($hasRunway -and -not $runwayDone -and $st -eq "running" -and -not $atCap) {
        $runwayDone = $true
        Invoke-Scenario -Name $crTitle -Expected $crExpected -Body $crBodyBlock
      }
      if ($null -ne $reach -and $tMs - $reach.TMs -gt [long]$Run.Lag * 60000) { break }
      if ($null -eq $reach -and $null -ne $autoAt -and (Get-EpochMillisecond) -gt ([long]$autoAt * 1000 + [long]$Run.Lag * 60000)) { break }
      Step-B7Watch
      $delay = [math]::Max((Get-PollDelay $g), (Get-PollDelay $l))
      $maxDelay = [math]::Max($maxDelay, $delay)
      Start-Sleep -Milliseconds $delay
    }
    $sc.observed = [ordered]@{
      create_status = $c.Status; create_sends = $att.Count
      spending_cap_dzd = (Format-Dec $cap)
      first_poll_at_cap = $(if ($reach) { [ordered]@{ t_ms = $reach.TMs; spending_cap_used_dzd = (Format-Dec $reach.Used) } } else { $null })
      stopped_seen_t_ms = $stopSeen
      gap_seconds_upper_bound = $(if ($reach -and $null -ne $stopSeen) { [math]::Round(($stopSeen - $reach.TMs) / 1000.0, 1) } else { $null })
      overshoot_dzd = $(if ($null -ne $usedAtStop -and $null -ne $cap) { Format-Dec ($usedAtStop - $cap) } else { $null })
      ended_instead = $endStatus; poll_interval_ms_max = $maxDelay; limits_polls = $samples
    }
    $sc.notes.Add("The gap is an upper bound: the cap and the stop are each seen at the next poll.")
    $bound = $null; $longest = $null; $lastRun = $null; $linesOk = $null; $stoppedAmt = $null
    if ($null -ne $stopSeen) {
      $chs = Get-ChargeLine -Who "limit-test" -Id $S.C1.Id -FromS $S.RunStartS -ToS ([long][math]::Floor((Get-EpochMillisecond) / 1000)) -Sc $sc
      $linesOk = $chs.Ok
      $runLines = @($chs.Lines | Where-Object { $_.type -eq "charge" -and $_.billed_status -eq "running" })
      if ($chs.Ok -and $runLines.Count -gt 0) {
        $longest = [long]($runLines | ForEach-Object { [long]$_.seconds } | Measure-Object -Maximum).Maximum
        $lastRun = [long](@($runLines | Sort-Object -Property @{ Expression = { [long]$_.period_end_at } } -Descending)[0].seconds)
        $stoppedAmt = [decimal]0
        foreach ($sl in @($chs.Lines | Where-Object { $_.type -eq "charge" -and $_.billed_status -eq "stopped" })) {
          $v = ConvertTo-Dec ([string]$sl.amount_dzd)
          if ($null -ne $v) { $stoppedAmt += $v }
        }
        $bound = (Get-CapStopBound -Rate $Run.RunRate -LongestS $longest -LastS $lastRun) + $stoppedAmt
      }
      $S.Deferred["CSTOP"] = $sc
    }
    $over = if ($null -ne $usedAtStop -and $null -ne $cap) { $usedAtStop - $cap } else { $null }
    $within = if ($null -ne $over -and $null -ne $bound) { ($over -le $bound) } else { $null }
    $sc.observed["used_at_stop_dzd"] = (Format-Dec $usedAtStop)
    $sc.observed["bound_dzd"] = (Format-Dec $bound)
    $sc.observed["bound_rule"] = "no tolerance is published for the cap stop: one billing run at the running rate, from the instance's own charge lines = running_per_hour_dzd / 3600 x (longest running line seconds + last running line seconds + 2) + 2 x the smallest amount the API reports (6 decimals), + the stopped charge lines read right after the stop"
    $sc.observed["stopped_lines_dzd"] = (Format-Dec $stoppedAmt)
    $sc.observed["runway_at_create"] = $laNow.Public
    $sc.observed["longest_running_line_seconds"] = $longest
    $sc.observed["last_running_line_seconds"] = $lastRun
    $sc.observed["charge_lines_read"] = $linesOk
    $sc.observed["within_bound"] = $within
    $sc.observed["waited_after_cap_ms"] = $(if ($reach -and $null -eq $stopSeen) { $lastTMs - $reach.TMs } else { $null })
    $sc.observed["stop_limit_ms"] = [long]$Run.Lag * 60000
    $sc.notes.Add("The bound counts the run that crosses the cap: its billing period (at most the longest running line) and the running time it settles up to the confirmed stop (the last running line).")
    if ($runwayDone) { $sc.notes.Add("C-RUNWAY ran inside this poll loop: no poll was sent while it ran, so the gap and the first poll at the cap may be later by its duration.") }
    if ($null -ne $stopSeen) {
      if ($null -eq $usedAtStop -or $null -eq $cap) { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("The cap or the used amount was not read at the stop.") }
      elseif ($usedAtStop -lt $cap) { $sc.status = "FAIL"; $sc.notes.Add("The instance was stopped while the used amount was below the cap: not a cap stop.") }
      elseif ($null -eq $within) { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("The charge lines were not read: the bound cannot be computed.") }
      elseif ($within) { $sc.status = "PASS" }
      else { $sc.status = "FAIL"; $sc.notes.Add("The used amount at the stop is beyond the cap + the bound.") }
    } elseif ($null -ne $reach) {
      $sc.status = "FAIL"
      $sc.notes.Add(("The cap was seen reached at {0} ms and no stop was seen {1} ms later ({2})." -f $reach.TMs, ($lastTMs - $reach.TMs), $(if ($endStatus) { "the instance ended first: $endStatus" } else { "the stop limit, one lag, was reached" })))
    } else {
      $sc.status = "INCONCLUSIVE"; $sc.notes.Add("The cap was not reached before the instance ended or before the limit.")
    }
  }
  if ($hasRunway -and -not @($Scenarios | Where-Object { $_.name -like "C-RUNWAY *" }).Count) { Skip-Scenario $crTitle "the limit-test key's first instance was not seen running under its cap" }

  Invoke-Scenario -Name "C2 refused at the cap" -Expected "a create and a start with the limit-test key answer 402 budget_exhausted" -Body {
    param($sc)
    $c2Name = "cat-$($S.RunTag)-c2"
    $S.Names.Add($c2Name)
    $body = ([ordered]@{ type = "gpu"; name = $c2Name; gpu_type = $gpuId; gpu_count = 1; template = $tplId; container_disk_gb = $Mech.ContainerDiskGb; auto_terminate_after_minutes = $Run.T } | ConvertTo-Json -Compress)
    Wait-RateRoom -Class "start" -Need 2
    $cr = Send-Create -Who "limit-test" -IdemKey ("cat-$($S.RunTag)-c2-" + [guid]::NewGuid().ToString("N")) -BodyText $body -Name $c2Name -Sc $sc -Attempts $null
    $st = $null
    if ($S.C1) {
      $st = Invoke-Api -Who "limit-test" -Method POST -Path "/v1/compute/instances/$($S.C1.Id)/start"
      Add-Rid $sc $st
    }
    $sc.observed = [ordered]@{ create = [ordered]@{ status = $cr.Status; code = $cr.Code }; start = $(if ($st) { [ordered]@{ status = $st.Status; code = $st.Code } } else { "no C-STOP instance to start" }) }
    $sc.status = $(if ($cr.Status -eq 402 -and $cr.Code -eq "budget_exhausted" -and $null -ne $st -and $st.Status -eq 402 -and $st.Code -eq "budget_exhausted") { "PASS" } else { "FAIL" })
  }

  if ($S.C1) {
    Invoke-Scenario -Name "C3 delete at the cap" -Expected "a delete with the limit-test key answers 200 (a delete is never capped)" -Body {
      param($sc)
      $d = Invoke-Api -Who "limit-test" -Method DELETE -Path "/v1/compute/instances/$($S.C1.Id)"
      Add-Rid $sc $d
      $sc.observed = [ordered]@{ status = $d.Status; code = $d.Code; instance_status = $(if ($d.Json) { [string](Get-Field $d.Json "status") } else { $null }) }
      $sc.status = $(if ($d.Status -eq 200) { "PASS" } else { "FAIL" })
    }
  } else { Skip-Scenario "C3 delete at the cap" "no C-STOP instance" }
}
