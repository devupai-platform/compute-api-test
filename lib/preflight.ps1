function Invoke-FreeRun {
  Show-Line "Free mode: reads and refused requests only. Nothing is created, and there is no YES prompt."
  Show-Line "A1-LIMIT, the last scenario, uses up the account's read limit until its window resets. Compute lists in the dashboard may answer 429 during that time."
  $Keys["read-only"] = Read-Answer "Read-only key: compute API key, Read only" -Secret
  $Keys["fleet"] = Read-Answer "Fleet key: compute API key with write access and a spending cap" -Secret
  $Keys["model"] = Read-Answer "Model key: model API key (Enter to skip)" -Secret
  Register-Key -Required "read-only", "fleet"
  $Run.A1Who = "read-only"
  Show-Line "Pre-flight (free reads)..."
  $pre = [ordered]@{ mode = $Mode; instances_to_create = 0 }
  $S.Meta.preflight = $pre
  $lr = Invoke-Api -Who "read-only" -Method GET -Path "/v1/compute/limits"
  if ($lr.Status -ne 200) { Exit-Run ("GET /v1/compute/limits with the read-only key answered {0} {1}" -f $lr.Status, $lr.Code) }
  $gt = Invoke-Api -Who "read-only" -Method GET -Path "/v1/compute/gpu-types"
  if ($gt.Status -ne 200) { Exit-Run ("GET /v1/compute/gpu-types with the read-only key answered {0} {1}" -f $gt.Status, $gt.Code) }
  $gpu = @($gt.Json.data | Where-Object { $_.offered -eq $true }) | Select-Object -First 1
  if ($null -eq $gpu) { Exit-Run "GET /v1/compute/gpu-types lists no offered GPU type: the quote of A1 needs one" }
  $Run.Gpu = $gpu
  $pre.gpu_type_id = [string]$gpu.id
  $S.Meta.gpu_type_id = [string]$gpu.id; $S.Meta.gpu_type_name = [string]$gpu.name
  $Run.QuoteText = ([ordered]@{ type = "gpu"; gpu_type = [string]$gpu.id; gpu_count = 1; container_disk_gb = $Mech.ContainerDiskGb }) | ConvertTo-Json -Compress
  $q = Invoke-Api -Who "read-only" -Method POST -Path "/v1/compute/quotes" -BodyText $Run.QuoteText
  $pre.quote_status = $q.Status
  if ($q.Status -ne 200) { Exit-Run ("POST /v1/compute/quotes with the read-only key answered {0} {1}" -f $q.Status, $q.Code) }
  $lf = Invoke-Api -Who "fleet" -Method GET -Path "/v1/compute/limits"
  if ($lf.Status -ne 200) { Exit-Run ("GET /v1/compute/limits with the fleet key answered {0} {1}" -f $lf.Status, $lf.Code) }
  $p = Invoke-ScopeProbe "read-only"
  $S.Probes["read-only"] = $p
  $readOnly = Test-ReadOnlyAnswer $p
  $pre.scope_probes = @([ordered]@{ key = "read-only"; status = $p.Status; code = $p.Code; request_id_present = (Test-ReqId $p.RequestId); read_only = $readOnly })
  Add-Gate -Name "scope read-only key" -Ok $readOnly -Detail $(if ($readOnly) { "403 compute_scope_insufficient: no write access to instances" } else { "answered {0} {1}: the read-only key is not read-only on instances; create a Read only key" -f $p.Status, $p.Code })
  $pre.gates = $S.Gates
  Show-Gate
  if (-not $readOnly) { Exit-Run "a pre-flight gate failed: scope read-only key" }
  $S.PreflightPassed = $true

  Invoke-ApiCheck

  $limitExpected = "after A1, GET /v1/compute/gpu-types sent by parallel workers faster than the window allows, at most two X-RateLimit-Limit + one wave, stopping at the first answer that is not 2xx (one wave in flight: a tenth of the limit, at most BurstMaxInFlight): at least one 429 rate_limit_exceeded; every 429 carries X-RateLimit-Limit, -Remaining, -Reset, Retry-After and retry-after-ms; no other answer than 2xx and 429; after waiting the delay of the first 429, one read answers 200"
  Invoke-Scenario -Name "A1-LIMIT rate limit enforced" -Expected $limitExpected -Body {
    param($sc)
    $who = $Run.A1Who
    $key = "{0}|read" -f $KeyAccount[$who]
    $probe = Invoke-Api -Who $who -Method GET -Path "/v1/compute/limits"
    Add-Rid $sc $probe
    $obs = [ordered]@{ sent = $false; probe_status = $probe.Status }
    $sc.observed = $obs
    if (-not (Test-RateHeaderSet $probe)) {
      $sc.notes.Add("The probe answer carries no X-RateLimit-* headers: the burst cannot be bounded from them and was not sent.")
      $sc.status = Get-A1LimitVerdict -Sent $false -N429 0 -BadCode 0 -NoRateHeaders 0 -NoRetryAfter 0 -Other 0 -AfterStatuses @()
      return
    }
    $plan = Get-BurstPlan ([long]$probe.RateLimit) $Mech.BurstMaxInFlight
    Show-Line ("   burst: at most {0} reads, {1} in flight, until the first answer that is not 2xx" -f $plan.Cap, $plan.Wave)
    $plain = ConvertFrom-Secure $Keys[$who]
    $tickets = [System.Collections.Concurrent.ConcurrentQueue[int]]::new()
    for ($i = 1; $i -le $plan.Cap; $i++) { $tickets.Enqueue($i) }
    $flags = [System.Collections.Concurrent.ConcurrentDictionary[string, int]]::new()
    $client = $Http; $base = $ApiBase; $fn = $SendHttpText
    try {
      $burst = @(1..$plan.Wave | ForEach-Object -ThrottleLimit $plan.Wave -Parallel {
          ${function:Send-Http} = $using:fn
          $queue = $using:tickets; $stopFlags = $using:flags
          $ticket = 0
          while (-not $stopFlags.ContainsKey("stop") -and $queue.TryDequeue([ref]$ticket)) {
            $r = Send-Http -Client $using:client -Base $using:base -Method GET -Path "/v1/compute/gpu-types" -Auth $using:plain
            $r | Add-Member -NotePropertyName Seq -NotePropertyValue $ticket -Force
            if ($r.Status -lt 200 -or $r.Status -gt 299) { $null = $stopFlags.TryAdd("stop", $ticket) }
            $r
          }
        })
    } finally { $plain = $null }
    Register-RateStateFromSet -Acct $KeyAccount[$who] -Resps $burst
    $burst = @($burst | Sort-Object { [int]$_.Seq })
    foreach ($r in $burst) { Add-Rid $sc $r }
    $l429 = @($burst | Where-Object { $_.Status -eq 429 })
    $n2xx = @($burst | Where-Object { $_.Status -ge 200 -and $_.Status -le 299 }).Count
    $other = @($burst | Where-Object { ($_.Status -lt 200 -or $_.Status -gt 299) -and $_.Status -ne 429 }).Count
    $badCode = @($l429 | Where-Object { $_.Code -ne "rate_limit_exceeded" }).Count
    $noHdr = @($l429 | Where-Object { -not (Test-RateHeaderSet $_) }).Count
    $noRetry = @($l429 | Where-Object { [string]$_.RetryAfter -notmatch '^\d+$' -or [string]$_.RetryAfterMs -notmatch '^\d+$' }).Count
    $first = if ($l429.Count -gt 0) { $l429[0] } else { $null }
    $after = [System.Collections.Generic.List[object]]::new()
    $waitMs = $null
    if ($null -ne $first -and $other -eq 0) {
      $from = $first
      for ($round = 1; $round -le $Mech.PaceMaxRounds; $round++) {
        Test-Deadline
        $w = Get-RetryWait -Resp $from -NowMs (Get-EpochMillisecond) -MarginMs $Mech.RateMarginMs
        if ($null -eq $w) { break }
        if ($null -eq $waitMs) { $waitMs = $w }
        Show-Line ("   waiting {0} ms (the delay of the 429), then one read" -f $w)
        Start-Sleep -Milliseconds ([int][math]::Min([long][int]::MaxValue, $w))
        $S.RateState.Remove($key)
        $a = Invoke-Api -Who $who -Method GET -Path "/v1/compute/gpu-types"
        Add-Rid $sc $a
        $after.Add([ordered]@{ wait_ms = $w; status = $a.Status })
        if ($a.Status -ne 429) { break }
        $from = $a
      }
    }
    $afterStatuses = [int[]]@($after | ForEach-Object { [int]$_.status })
    $obs.sent = $true
    $obs.limit_header = [long]$probe.RateLimit; $obs.remaining_at_start = [long]$probe.RateRemaining
    $obs.wave_size = $plan.Wave; $obs.send_cap = $plan.Cap; $obs.sends = $burst.Count
    $obs.answers_2xx = $n2xx; $obs.answers_429 = $l429.Count; $obs.other_non_2xx = $other
    $obs.first_429_at_send = $(if ($first) { [int]$first.Seq } else { $null })
    $obs.codes_not_rate_limit_exceeded = $badCode; $obs.answers_429_without_rate_headers = $noHdr; $obs.answers_429_without_retry_after = $noRetry
    $obs.wait_ms = $waitMs; $obs.reads_after_reset = @($after); $obs.first_read_after_reset_status = $(if ($after.Count -gt 0) { $after[0].status } else { $null })
    $sc.notes.Add("Counts only. The 429 may come from the per-address limit of the compute API (checked before the key) or from the read class; both answer 429 rate_limit_exceeded with their own X-RateLimit-* headers.")
    if ($l429.Count -eq 0 -and $other -eq 0) { $sc.notes.Add("No 429 came within the burst.") }
    if ($after.Count -gt 1 -and $afterStatuses -contains 200) { $sc.notes.Add("The first read after the delay of the 429 answered 429 again; a later one answered 200 (the window slides: at the reset the previous window still counts).") }
    $sc.status = Get-A1LimitVerdict -Sent $true -N429 $l429.Count -BadCode $badCode -NoRateHeaders $noHdr -NoRetryAfter $noRetry -Other $other -AfterStatuses $afterStatuses
  }
  $S.Completed = $true
}

function Invoke-Preflight {
  $Keys["fleet"] = Read-Answer "Fleet key: compute API key with write access and a spending cap" -Secret
  $Keys["limit-test"] = Read-Answer "Limit-test key: compute API key with write access and the smallest spending cap" -Secret
  $Keys["read-only"] = Read-Answer "Read-only key: compute API key, Read only" -Secret
  $Keys["model"] = Read-Answer "Model key: model API key" -Secret
  $budgetText = Read-Answer "Budget for this run, in your account currency (it must cover the maximum, not the estimate)"
  $minutesText = Read-Answer "Automatic delete minutes for every instance"
  $gpuText = ([string](Read-Answer "GPU type search text")).Trim()
  $fleetText = Read-Answer "Fleet size (3 or more; Enter for 3)"
  $runwayText = Read-Answer "Minimum running time of a capped key, in minutes (Enter to skip C-RUNWAY)"
  $Keys["switched-off"] = Read-Answer "Switched-off key (Enter to skip E5)" -Secret
  $Keys["instances-read-only"] = Read-Answer "Instances-read-only key (Enter to skip E6)" -Secret
  $Keys["second-account"] = Read-Answer "Second-account read-only key (Enter to skip E7)" -Secret
  Register-Key -Required "fleet", "limit-test", "read-only", "model"
  $Run.A1Who = "fleet"
  $budget = [decimal]0
  if (-not [decimal]::TryParse($budgetText, [Globalization.NumberStyles]::Float, $Inv, [ref]$budget) -or $budget -le 0) { Exit-Run "the budget must be a positive number" }
  $minutes = 0
  if (-not [int]::TryParse($minutesText, [ref]$minutes) -or $minutes -lt 1) { Exit-Run "the automatic delete minutes must be a positive integer" }
  $Run.T = $minutes
  if ($gpuText -eq "") { Exit-Run "the GPU type search text is empty" }
  $Run.FleetN = ConvertTo-FleetSize $fleetText
  if ($null -eq $Run.FleetN) { Exit-Run "the fleet size must be a whole number of 3 or more (Enter for 3)" }
  if (([string]$runwayText).Trim() -ne "") {
    $Run.RunwayMin = ConvertTo-MinimumRunningMinute $runwayText
    if ($null -eq $Run.RunwayMin) { Exit-Run "the minimum running time must be a whole number of 1 or more (Enter to skip C-RUNWAY)" }
  }
  $hasRunway = ($null -ne $Run.RunwayMin)
  $fleetN = $Run.FleetN
  $nCreate = $fleetN + 1
  $t = $Run.T

  Show-Line "Pre-flight (free)..."
  $pre = [ordered]@{}
  $S.Meta.preflight = $pre
  $pre.mode = $Mode
  $pre.instances_to_create = $nCreate
  $lim = @{}; $limRaw = @{}
  foreach ($k in "fleet", "limit-test") {
    $lr = Invoke-Api -Who $k -Method GET -Path "/v1/compute/limits"
    if ($lr.Status -ne 200 -or -not $lr.Json) { Exit-Run ("GET /v1/compute/limits with the {0} key answered {1} {2}" -f $k, $lr.Status, $lr.Code) }
    $lim[$k] = $lr.Json; $limRaw[$k] = $lr.Raw
  }
  $limF = $lim["fleet"]
  if (-not [bool]$limF.ssh_key_set) { Exit-Run "no public key is saved in the account settings (ssh_key_set false): the manual GPU step needs one" }
  if (-not [bool](Get-Field $limF "consent.accepted")) { Exit-Run "the compute data terms are not accepted (consent.accepted false)" }
  if (-not [bool]$limF.top_up_ready) { Exit-Run "the first top-up is not done (top_up_ready false)" }
  if ([bool]$limF.access_restricted) { Exit-Run "new compute is restricted on the account (access_restricted true)" }
  $maxLive = $limF.max_live_instances
  $room = if ($null -eq $maxLive) { $null } else { [long]$maxLive - [long]$limF.live_instances }

  $gt = Invoke-Api -Who "fleet" -Method GET -Path "/v1/compute/gpu-types"
  if ($gt.Status -ne 200) { Exit-Run ("GET /v1/compute/gpu-types answered {0} {1}" -f $gt.Status, $gt.Code) }
  $found = @($gt.Json.data | Where-Object {
      $_.offered -eq $true -and (([string]$_.id).IndexOf($gpuText, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or ([string]$_.name).IndexOf($gpuText, [StringComparison]::OrdinalIgnoreCase) -ge 0)
    })
  if ($found.Count -eq 0) { Exit-Run ("no offered GPU type matches '{0}'" -f $gpuText) }
  if ($found.Count -gt 1) { Exit-Run ("{0} offered GPU types match '{1}': {2}. Type a more precise text" -f $found.Count, $gpuText, (($found | ForEach-Object { $_.name }) -join ", ")) }
  $gpu = $found[0]
  $Run.Gpu = $gpu
  $consentCountries = @(Get-Field $limF "consent.countries")
  $coverage = @(@($gpu.countries) | Where-Object { $consentCountries -contains $_ })
  if ($coverage.Count -eq 0) { Exit-Run "the accepted compute data terms cover none of the countries where this GPU type can be placed" }

  $tp = Invoke-Api -Who "fleet" -Method GET -Path ("/v1/compute/templates?type=gpu&gpu_type=" + [uri]::EscapeDataString([string]$gpu.id))
  if ($tp.Status -ne 200) { Exit-Run ("GET /v1/compute/templates answered {0} {1}" -f $tp.Status, $tp.Code) }
  $tpls = @($tp.Json.data | Where-Object {
      $_.compatible -eq $true -and (Get-Field $_ "ssh") -eq $true -and
      ((([string]$_.name) + " " + ([string](Get-Field $_ "category")) + " " + ([string](Get-Field $_ "group"))) -match '(?i)pytorch') -and
      ($null -eq (Get-Field $_ "gpu_counts") -or @($_.gpu_counts) -contains 1)
    } | Sort-Object -Property @{ Expression = { $_.default -eq $true }; Descending = $true }, @{ Expression = { $_.source -eq "devup" }; Descending = $true }, @{ Expression = { [string]$_.name }; Descending = $false })
  if ($tpls.Count -eq 0) { Exit-Run "no PyTorch template with remote login is marked compatible with this GPU type" }
  $tpl = $tpls[0]
  $Run.Template = $tpl

  $Run.QuoteText = ([ordered]@{ type = "gpu"; gpu_type = [string]$gpu.id; gpu_count = 1; container_disk_gb = $Mech.ContainerDiskGb }) | ConvertTo-Json -Compress
  $q = Invoke-Api -Who "fleet" -Method POST -Path "/v1/compute/quotes" -BodyText $Run.QuoteText
  if ($q.Status -ne 200) { Exit-Run ("POST /v1/compute/quotes answered {0} {1}" -f $q.Status, $q.Code) }
  $runRate = Get-Money $q.Raw "running_per_hour_dzd"
  $stopRate = Get-Money $q.Raw "stopped_per_hour_dzd"
  $hold = Get-Money $q.Raw "first_hour_hold_dzd"
  if ($null -eq $runRate -or $null -eq $stopRate) { Exit-Run "the quote has no running or stopped price" }
  $Run.RunRate = $runRate; $Run.StopRate = $stopRate
  $lag = $t
  $settleMin = $lag
  $Run.Lag = $lag; $Run.SettleMin = $settleMin
  $Run.W = 3 * $t + 2 * $lag + $settleMin
  $Run.WFormula = "3 x automatic delete minutes + 2 x lag + settlement wait"
  $lagNote = "The billing interval is not published; the automatic delete time is used for the cap-stop lag."
  $hoursMax = [decimal]($t + $lag) / 60
  $maxUnits = $fleetN + 1 + $(if ($hasRunway) { 1 } else { 0 })
  $maxCost = $maxUnits * ($runRate + $stopRate) * $hoursMax
  $fleetMax = $fleetN * ($runRate + $stopRate) * $hoursMax
  $capF = Get-Money $limRaw["fleet"] "spending_cap_dzd"; $usedF = Get-Money $limRaw["fleet"] "spending_cap_used_dzd"
  $capC = Get-Money $limRaw["limit-test"] "spending_cap_dzd"; $usedC = Get-Money $limRaw["limit-test"] "spending_cap_used_dzd"
  $remC = if ($null -ne $capC -and $null -ne $usedC) { $capC - $usedC } else { $null }
  $estimate = if ($null -ne $remC) { $fleetN * $runRate * ([decimal]$t / 60) + [math]::Min($remC + $runRate * ([decimal]$lag / 60), $runRate * $hoursMax) + $stopRate * ([decimal]$lag / 60) } else { $null }
  $ratio = if ($null -ne $estimate -and $estimate -gt 0) { [math]::Round($maxCost / $estimate, 2) } else { $null }
  $balanceNow = Get-Money $limRaw["fleet"] "balance_dzd"

  $liveNow = $limF.live_instances
  $holdUnits = if ($null -ne $liveNow) { $nCreate + [long]$liveNow } else { $null }
  $holdNeed = if ($null -ne $hold -and $null -ne $holdUnits) { $holdUnits * $hold + $maxCost } else { $null }
  if ($null -eq $hold) { Add-Gate -Name "holds" -Ok $false -Detail "the quote carries no first_hour_hold_dzd: the holds cannot be checked" }
  elseif ($null -eq $balanceNow) { Add-Gate -Name "holds" -Ok $false -Detail "GET /v1/compute/limits carries no balance_dzd" }
  elseif ($null -eq $liveNow) { Add-Gate -Name "holds" -Ok $false -Detail "GET /v1/compute/limits carries no live_instances" }
  else { $covers = ($balanceNow -ge $holdNeed); Add-Gate -Name "holds" -Ok $covers -Detail ("balance_dzd covers ({0} to create + {1} live) x first_hour_hold_dzd {2} + maximum {3} = {4}: {5}" -f $nCreate, $liveNow, (Format-Dec $hold), (Format-Dec $maxCost), (Format-Dec $holdNeed), $(if ($covers) { "yes" } else { "no" })) }
  if ($null -eq $limF.live_instances) { Add-Gate -Name "live-instance cap" -Ok $false -Detail "GET /v1/compute/limits carries no live_instances" }
  elseif ($null -eq $maxLive) { Add-Gate -Name "live-instance cap" -Ok $true -Detail ("max_live_instances is null (no cap reported); live_instances {0}; {1} needed" -f $limF.live_instances, $nCreate) }
  else { Add-Gate -Name "live-instance cap" -Ok ($room -ge $nCreate) -Detail ("max_live_instances {0} - live_instances {1} = {2}; {3} needed" -f $maxLive, $limF.live_instances, $room, $nCreate) }
  $avail = Get-Field $gpu "availability"
  if ([string]$avail -eq "unavailable") { Add-Gate -Name "stock" -Ok $false -Detail ("availability of {0} is unavailable" -f $gpu.name) }
  else { Add-Gate -Name "stock" -Ok $null -Detail ("availability {0}: the catalog gives a level, not a count; stock for {1} instance(s) cannot be proven before the creates" -f $(if ($null -ne $avail) { $avail } else { "not given" }), $nCreate) }
  if ($null -ne $capF -and $null -eq $usedF) { Add-Gate -Name "fleet key cap" -Ok $false -Detail "the fleet key has a cap but GET /limits carries no spending_cap_used_dzd" }
  elseif ($null -eq $capF) { Add-Gate -Name "fleet key cap" -Ok $true -Detail ("the fleet key has no spending cap; the fleet's maximum is {0}" -f (Format-Dec $fleetMax)) }
  else { Add-Gate -Name "fleet key cap" -Ok (($capF - $usedF) -ge $fleetMax) -Detail ("cap left {0} >= the fleet's maximum {1} (raise the cap if not)" -f (Format-Dec ($capF - $usedF)), (Format-Dec $fleetMax)) }
  $reachC = $runRate * ([decimal]$t / 60) / 2
  if ($null -eq $capC) { Add-Gate -Name "limit-test key spending limit" -Ok $false -Detail "the limit-test key has no spending cap (spending_cap_dzd null)" }
  elseif ($null -eq $usedC) { Add-Gate -Name "limit-test key spending limit" -Ok $false -Detail "GET /limits with the limit-test key carries no spending_cap_used_dzd" }
  elseif ($remC -le 0) { Add-Gate -Name "limit-test key spending limit" -Ok $false -Detail "the limit-test key has already reached its spending cap" }
  else { Add-Gate -Name "limit-test key spending limit" -Ok ($remC -le $reachC) -Detail ("cap left {0} is reached within half the automatic delete time ({1} reachable); give the limit-test key a smaller cap if not" -f (Format-Dec $remC), (Format-Dec $reachC)) }
  $runway = $null
  if ($hasRunway) {
    if ($null -eq $hold) { Add-Gate -Name "limit-test key look-ahead" -Ok $false -Detail "the quote carries no first_hour_hold_dzd: the look-ahead amounts cannot be computed" }
    elseif ($null -eq $remC) { Add-Gate -Name "limit-test key look-ahead" -Ok $false -Detail "the limit-test key has no spending cap, or GET /limits carries no spending_cap_used_dzd" }
    else {
      $runway = Get-LookAheadAmount $hold $Run.RunwayMin
      $inWindow = Test-RunwayWindow -CapLeft $remC -One $runway.One -Two $runway.Two
      $both = ""
      if ($runway.One -gt $reachC) { $both = ("; with the 'limit-test key spending limit' gate the range is empty: the look-ahead of one instance ({0}) is above what the limit-test key reaches in half the automatic delete time ({1}); both gates pass only when the minimum running time is at most about half the automatic delete time ({2} min)" -f (Format-Dec $runway.One), (Format-Dec $reachC), $t) }
      Add-Gate -Name "limit-test key look-ahead" -Ok $inWindow -Detail ("cap left {0}: >= {1} (look-ahead of one instance, {2} min) for C-STOP and < {3} (look-ahead of two) for C-RUNWAY: {4}; set the limit-test key's cap to its used amount + a value in that range if not{5}" -f (Format-Dec $remC), (Format-Dec $runway.One), $Run.RunwayMin, (Format-Dec $runway.Two), $(if ($inWindow) { "yes" } else { "no" }), $both)
    }
    $nVol = $limF.network_volumes
    $acct = Get-InstancePage -Who "fleet" -Sc $null
    $held = @($acct.Items | Where-Object { [string]$_.status -in "pending", "running", "stopping", "stopped" })
    if ($acct.Status -eq 200 -and $acct.Complete -and $held.Count -eq 0 -and $null -ne $nVol -and [long]$nVol -eq 0) { Add-Gate -Name "limit-test key live rows" -Ok $true -Detail "no pending, running, stopping or stopped instance and no network volume on the account: the limit-test key has nothing in its look-ahead" }
    else { Add-Gate -Name "limit-test key live rows" -Ok $null -Detail ("pending, running, stopping or stopped instances on the account: {0} (list {1}{2}), network_volumes {3}: the API does not say which key created them; the limit-test key must have none (they count in its look-ahead, stopped ones included)" -f $held.Count, $acct.Status, $(if ($acct.Complete) { "" } else { ", incomplete" }), $nVol) }
  }
  $Run.Runway = $runway
  $probeRows = [System.Collections.Generic.List[object]]::new()
  $hints = @{
    "read-only" = "the read-only key is not read-only on instances; create a Read only key"
    "instances-read-only" = "the instances-read-only key is not read-only on instances; create a custom key with instances read-only"
    "second-account" = "the second-account key is not read-only on instances; create a Read only key on the second account"
  }
  foreach ($k in "read-only", "instances-read-only", "second-account") {
    if ($null -eq $Keys[$k]) { continue }
    $p = Invoke-ScopeProbe $k
    $S.Probes[$k] = $p
    $readOnly = Test-ReadOnlyAnswer $p
    $probeRows.Add([ordered]@{ key = $k; status = $p.Status; code = $p.Code; request_id_present = (Test-ReqId $p.RequestId); read_only = $readOnly })
    Add-Gate -Name ("scope {0} key" -f $k) -Ok $readOnly -Detail $(if ($readOnly) { "403 compute_scope_insufficient: no write access to instances" } else { "answered {0} {1}: {2}" -f $p.Status, $p.Code, $hints[$k] })
  }
  Add-Gate -Name "budget" -Ok ($maxCost -le $budget) -Detail ("maximum {0} <= budget {1}" -f (Format-Dec $maxCost), (Format-Dec $budget))

  $pre.limits_fleet = [ordered]@{ ssh_key_set = [bool]$limF.ssh_key_set; consent_accepted = [bool](Get-Field $limF "consent.accepted"); consent_covers = $coverage; top_up_ready = [bool]$limF.top_up_ready; access_restricted = [bool]$limF.access_restricted; max_live_instances = $maxLive; live_instances = $limF.live_instances; room = $room; idempotency_window_hours = $limF.idempotency_window_hours; spending_cap_dzd = (Format-Dec $capF); spending_cap_used_dzd = (Format-Dec $usedF) }
  $pre.limits_limit_test = [ordered]@{ spending_cap_dzd = (Format-Dec $capC); spending_cap_used_dzd = (Format-Dec $usedC) }
  $pre.quote = [ordered]@{ running_per_hour_dzd = (Format-Dec $runRate); stopped_per_hour_dzd = (Format-Dec $stopRate); first_hour_hold_dzd = (Format-Dec $hold); compute_per_hour_dzd = (Format-Dec (Get-Money $q.Raw "compute_per_hour_dzd")); running_disk_per_hour_dzd = (Format-Dec (Get-Money $q.Raw "running_disk_per_hour_dzd")); container_disk_gb = $q.Json.container_disk_gb }
  $pre.gpu_availability = $avail
  $pre.scope_probes = $probeRows
  $pre.fleet_size = $fleetN
  $pre.runway = [ordered]@{
    minutes_typed = $Run.RunwayMin; hour_dzd = (Format-Dec $hold)
    required_one_instance_dzd = $(if ($runway) { Format-Dec $runway.One } else { $null }); required_two_instances_dzd = $(if ($runway) { Format-Dec $runway.Two } else { $null })
    cap_left_limit_test_dzd = (Format-Dec $remC)
    source = $(if ($hasRunway) { "minutes typed at the prompt (GET /v1/compute/limits does not carry them); hour = first_hour_hold_dzd of the quote; required = ceil to 6 decimals of hours x minutes / 60" } else { "minimum running time not given: C-RUNWAY is skipped" })
  }
  $pre.cost = [ordered]@{
    budget_dzd = (Format-Dec $budget); maximum_dzd = (Format-Dec $maxCost); estimate_dzd = (Format-Dec $estimate); maximum_over_estimate = $ratio
    maximum_formula = $(if ($hasRunway) { "(N + 2) x (running_per_hour_dzd + stopped_per_hour_dzd) x (automatic delete minutes + lag minutes) / 60, N = $($fleetN): N fleet instances, 1 with the limit-test key, 1 for a C-RUNWAY create accepted by mistake" } else { "(N + 1) x (running_per_hour_dzd + stopped_per_hour_dzd) x (automatic delete minutes + lag minutes) / 60, N = $($fleetN): N fleet instances, 1 with the limit-test key" })
    estimate_formula = "N (= $fleetN) x running_per_hour_dzd x minutes / 60 + min(cap left on the limit-test key + running_per_hour_dzd x lag / 60, running_per_hour_dzd x (minutes + lag) / 60) + stopped_per_hour_dzd x lag / 60"
    holds_formula = "balance_dzd >= (instances to create + live_instances) x first_hour_hold_dzd + maximum"
    pause_and_benchmark = "the manual GPU step (bench.py) runs on the fleet instances during the pause, inside their automatic delete time: every instance is deleted at auto_terminate_at whatever happens at the pause, so the pause adds no instance and no time to the maximum"
    lag_minutes = $lag; lag_source = $lagNote; settlement_wait_minutes = $settleMin
    wall_clock_limit_minutes = $Run.W; wall_clock_formula = $Run.WFormula
  }
  $pre.gates = $S.Gates
  $S.Meta.gpu_type_id = [string]$gpu.id
  $S.Meta.gpu_type_name = [string]$gpu.name
  $S.Meta.template_id = [string]$tpl.id
  $S.Meta.template_name = [string]$tpl.name

  Show-Line ""
  Show-Line ("GPU type: {0} ({1}), availability {2}." -f $gpu.name, $gpu.id, $(if ($null -ne $avail) { $avail } else { "not given" }))
  Show-Line ("Template: {0}." -f $tpl.name)
  Show-Line ("Quote: running {0} per hour, stopped {1} per hour, first-hour hold {2}." -f (Format-Dec $runRate), (Format-Dec $stopRate), (Format-Dec $hold))
  Show-Line ("Limit-test key cap: {0}, used {1}." -f (Format-Dec $capC), (Format-Dec $usedC))
  Show-Line ("Fleet: {0} instances with the fleet key, 1 with the limit-test key." -f $fleetN)
  if ($hasRunway) { Show-Line ("Minimum running time: {0} min. Look-ahead for one instance {1}, for two instances {2}." -f $Run.RunwayMin, $(if ($runway) { Format-Dec $runway.One } else { "not computed" }), $(if ($runway) { Format-Dec $runway.Two } else { "not computed" })) }
  else { Show-Line "Minimum running time: not given. C-RUNWAY is skipped; C-STOP still runs." }
  Show-Line ("Lag: {0}" -f $lagNote)
  Show-Line ("Estimate: {0}." -f (Format-Dec $estimate))
  Show-Line ("Maximum cost: {0}. Budget: {1}. Maximum / estimate: {2}." -f (Format-Dec $maxCost), (Format-Dec $budget), $(if ($null -ne $ratio) { $ratio.ToString($Inv) } else { "not computed" }))
  Show-Line "The budget must cover the maximum, not the estimate."
  Show-Line ("Pause: once the fleet instances run, the script waits for the manual GPU step. It must end {0} x the slowest time to running before the first automatic delete ({1} min after the first start). The exact limit is printed at the pause." -f $Mech.PauseReserveFactor, $t)
  Show-Line ("Settlement: after the last instance ends, D1 waits at most {0} min for settled charge lines, inside the wall-clock limit." -f $settleMin)
  Show-Gate

  $bb = Invoke-Api -Who "model" -Method GET -Path "/v1/user/balance"
  $Run.BalanceBefore = if ($bb.Status -eq 200) { Get-Money $bb.Raw "balance_dzd" } else { $null }
  if ($null -eq $Run.BalanceBefore) { Exit-Run ("GET /v1/user/balance with the model key answered {0} {1}" -f $bb.Status, $bb.Code) }

  $failedGates = @($S.Gates | Where-Object { $_.ok -eq $false })
  if ($failedGates.Count -gt 0) { Exit-Run ("a pre-flight gate failed: " + (($failedGates | ForEach-Object { "{0} ({1})" -f $_.gate, $_.detail }) -join "; ")) }
  $S.PreflightPassed = $true
}
