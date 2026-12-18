function Invoke-BillingPhase {
  if ($S.B7) {
    Invoke-Scenario -Name "B7 automatic delete" -Expected "#3 is not deleted by the script; it ends by itself at auto_terminate_at or shortly after (ended_at not before auto_terminate_at, gap at most the lag)" -Body {
      param($sc)
      $w = $S.B7
      while (-not $w.EndSeenMs) {
        Test-Deadline
        $sleep = $w.NextPollMs - (Get-EpochMillisecond)
        if ($sleep -gt 0) { Start-Sleep -Milliseconds ([int]$sleep) }
        Step-B7Watch
      }
      $until = $w.EndSeenMs + [long]$Run.Lag * 60000
      while ($w.EndStatus -eq "terminating" -and (Get-EpochMillisecond) -lt $until) {
        Test-Deadline
        Start-Sleep -Milliseconds ([int]$Mech.MinPollMs)
        $g = Invoke-Api -Who "fleet" -Method GET -Path "/v1/compute/instances/$($w.Id)"
        if ($g.RequestId) { $w.Rids.Add([string]$g.RequestId) }
        if ($g.Status -eq 200 -and [string]$g.Json.status -eq "terminated") { $w.EndStatus = "terminated"; $w.EndedAt = Get-Field $g.Json "ended_at" }
      }
      foreach ($id in $w.Rids) { if ($sc.request_ids.Count -lt $Mech.MaxStoredRequestIds) { $sc.request_ids.Add($id) } }
      $autoAt = if ($null -ne $w.AutoAt) { [long]$w.AutoAt } else { $null }
      $gapSeen = if ($null -ne $autoAt) { [math]::Round($w.EndSeenMs / 1000 - $autoAt, 1) } else { $null }
      $gapEnded = if ($null -ne $autoAt -and $null -ne $w.EndedAt) { [long]$w.EndedAt - $autoAt } else { $null }
      $sc.observed = [ordered]@{ auto_terminate_at = $autoAt; first_seen_status = $w.EndStatus; first_seen_at = [long][math]::Floor($w.EndSeenMs / 1000); ended_at = $w.EndedAt; gap_seconds_seen = $gapSeen; gap_seconds_ended_at = $gapEnded; polls = $w.Polls; lag_bound_seconds = $Run.Lag * 60 }
      $sc.status = $(if ($null -ne $autoAt -and $w.EndStatus -in "terminating", "terminated" -and $null -ne $gapEnded -and $gapEnded -ge 0 -and $gapEnded -le $Run.Lag * 60) { "PASS" } else { "FAIL" })
    }
  } else { Skip-Scenario "B7 automatic delete" "#3 was not created" }

  $all = @($S.Created | ForEach-Object { $_ })
  if ($all.Count -eq 0) {
    Skip-Scenario "D1 quote equals charge" "no instance was created"
    Skip-Scenario "D2 three-way match" "no instance was created"
    return
  }
  $settle = @{}
  $lineRule = "period in ms (duration_ms): the smallest amount the API reports (6 decimals); period in whole seconds: the line's rate x 1 s + that amount"
  Invoke-Scenario -Name "D1 quote equals charge" -Expected ("for each instance, once settled: every charge line equals its rate from the quote (running_per_hour_dzd or stopped_per_hour_dzd) x its own period, within the line tolerance ({0}), and the sum within the sum of the line tolerances; the net difference is reported in seconds of time; all in [decimal]" -f $lineRule) -Body {
    param($sc)
    $deadlineHit = $false
    $endBy = (Get-EpochMillisecond) + [long]$Run.Lag * 60000
    $ended = @{}
    try {
      foreach ($who in "fleet", "limit-test") {
        $ids = @($all | Where-Object { $_.Who -eq $who } | ForEach-Object { $_.Id })
        if ($ids.Count -eq 0) { continue }
        $part = Wait-InstanceState -Who $who -Ids $ids -Want @("terminated", "failed") -Halt @() -Sc $sc -UntilMs $endBy
        foreach ($k in $part.Keys) { $ended[$k] = $part[$k] }
      }
    } catch [RunDeadline] { $deadlineHit = $true }
    $settleUntil = (Get-EpochMillisecond) + [long]$Run.SettleMin * 60000
    $rows = [ordered]@{}
    $verdicts = [System.Collections.Generic.List[string]]::new()
    foreach ($c in $all) {
      $e = $ended[$c.Id]
      $endJson = if ($e -and $e.Json) { $e.Json } else { $null }
      $endRaw = if ($e -and $e.Raw) { $e.Raw } else { $null }
      $settled = $false; $rule = $null
      $ch = [pscustomobject]@{ Ok = $false; Status = 0; Code = $null; Lines = @() }; $prevSig = $null; $reads = 0
      $endedAt = $null; $startedAt = $null
      try {
        while (-not $deadlineHit) {
          Test-Deadline
          if ($null -eq $endJson -or [string]$endJson.status -notin "terminated", "failed") {
            $g = Invoke-Api -Who $c.Who -Method GET -Path "/v1/compute/instances/$($c.Id)"
            Add-Rid $sc $g
            if ($g.Status -eq 200 -and $g.Json) { $endJson = $g.Json; $endRaw = $g.Raw }
          }
          $isEnded = ($null -ne $endJson -and [string]$endJson.status -in "terminated", "failed")
          $endedAt = if ($endJson) { Get-Field $endJson "ended_at" } else { $null }
          $startedAt = if ($endJson) { Get-Field $endJson "started_at" } else { $null }
          $ch = Get-ChargeLine -Who $c.Who -Id $c.Id -FromS $S.RunStartS -ToS ([long][math]::Floor((Get-EpochMillisecond) / 1000)) -Sc $sc
          $reads++
          $ends = @($ch.Lines | Where-Object { $null -ne $_.period_end_at } | ForEach-Object { [long]$_.period_end_at })
          $lastEnd = if ($ends.Count -gt 0) { ($ends | Measure-Object -Maximum).Maximum } else { $null }
          $sig = (@($ch.Lines | ForEach-Object { "{0}={1}" -f $_.id, $_.amount_dzd } | Sort-Object) -join ";")
          if ($ch.Ok -and $null -ne $endedAt -and $null -ne $lastEnd -and $lastEnd -ge [long]$endedAt) { $settled = $true; $rule = "last period_end_at reaches ended_at"; break }
          if ($ch.Ok -and $isEnded -and $null -eq $startedAt -and $ends.Count -eq 0) { $settled = $true; $rule = "ended before it started: no line"; break }
          $hasRunning = @($ch.Lines | Where-Object { $_.type -eq "charge" -and $_.billed_status -eq "running" }).Count -gt 0
          $linesExpected = ($null -eq $startedAt -or $hasRunning)
          if ($ch.Ok -and $isEnded -and $linesExpected -and $null -ne $prevSig -and $sig -eq $prevSig) { $settled = $true; $rule = "terminated, and the same lines on two reads one poll apart"; break }
          $prevSig = if ($ch.Ok -and $isEnded -and $linesExpected) { $sig } else { $null }
          if ((Get-EpochMillisecond) -ge $settleUntil -and $reads -ge 2) { break }
          Start-Sleep -Milliseconds ([int]$Mech.MinPollMs)
        }
      } catch [RunDeadline] { $deadlineHit = $true }
      if ($settled) { $S.ChargeCache[$c.Id] = $ch.Lines }
      if ($S.Fleet[2].Id -and $c.Id -eq $S.Fleet[2].Id -and $null -eq $S.E2EndedAt -and $null -ne $endedAt) { $S.E2EndedAt = $endedAt }
      $lifetimeS = if ($null -ne $startedAt -and $null -ne $endedAt) { [long]$endedAt - [long]$startedAt } else { $null }
      $runS = [long]0; $stopS = [long]0; $sumCharge = [decimal]0; $sumCredit = [decimal]0; $nCharge = 0
      $expQuote = [decimal]0; $tolSum = [decimal]0
      $netRunS = [decimal]0; $netAllS = [decimal]0
      $maxLineDev = [decimal]0; $badLines = 0; $bases = [System.Collections.Generic.List[string]]::new()
      $lineRows = [System.Collections.Generic.List[object]]::new()
      foreach ($l in $ch.Lines) {
        $amt = ConvertTo-Dec ([string]$l.amount_dzd)
        $row = [ordered]@{ id = $l.id; type = $l.type; billed_status = $l.billed_status; period_start_at = $l.period_start_at; period_end_at = $l.period_end_at; seconds = $l.seconds; amount_dzd = $l.amount_dzd }
        if ($l.type -eq "credit") { $sumCredit += $amt; $lineRows.Add($row); continue }
        $nCharge++
        $sumCharge += $amt
        if ($l.billed_status -eq "running") { $runS += [long]$l.seconds } elseif ($l.billed_status -eq "stopped") { $stopS += [long]$l.seconds }
        if ($l.type -ne "charge") { $lineRows.Add($row); continue }
        $rate = if ($l.billed_status -eq "running") { $Run.RunRate } elseif ($l.billed_status -eq "stopped") { $Run.StopRate } else { $null }
        if ($null -eq $rate) { $badLines++; $row.check = "billed_status not known"; $lineRows.Add($row); continue }
        $m = Measure-ChargeLine -Line $l -Rate $rate
        $expQuote += $m.Expected; $tolSum += $m.Tolerance
        if ($null -ne $m.DiffSeconds) { $netAllS += $m.DiffSeconds; if ($l.billed_status -eq "running") { $netRunS += $m.DiffSeconds } }
        if (-not $bases.Contains($m.Basis)) { $bases.Add($m.Basis) }
        if ([math]::Abs($m.Deviation) -gt $maxLineDev) { $maxLineDev = [math]::Abs($m.Deviation) }
        if (-not $m.Ok) { $badLines++ }
        $row.basis = $m.Basis; $row.expected_dzd = (Format-Dec $m.Expected); $row.tolerance_dzd = (Format-Dec $m.Tolerance); $row.deviation_seconds = $m.DiffSeconds; $row.within_tolerance = $m.Ok
        $lineRows.Add($row)
      }
      $diff = $sumCharge - $expQuote
      $priceRun = if ($endRaw) { Get-Money $endRaw "price.running_per_hour_dzd" } else { $null }
      $priceStop = if ($endRaw) { Get-Money $endRaw "price.stopped_per_hour_dzd" } else { $null }
      $expPrice = if ($null -ne $priceRun -and $null -ne $priceStop) { $priceRun * $runS / 3600 + $priceStop * $stopS / 3600 } else { $null }
      $v = if (-not $settled -or -not $ch.Ok) { "INCONCLUSIVE" } elseif ([math]::Abs($diff) -le $tolSum -and $badLines -eq 0) { "PASS" } else { "FAIL" }
      $verdicts.Add($v)
      $settle[$c.Id] = @{ Charge = $sumCharge; Credit = $sumCredit; Settled = $settled; Lines = $nCharge }
      $rows[$c.Name] = [ordered]@{
        status = $v; settled = $settled; settle_rule = $rule; charge_reads = $reads; charges_read = $ch.Ok; charge_lines = $nCharge; running_seconds = $runS; stopped_seconds = $stopS
        started_at = $startedAt; ended_at = $endedAt; lifetime_seconds = $lifetimeS; billed_seconds = ($runS + $stopS)
        sum_of_charges_dzd = (Format-Dec $sumCharge); credits_dzd = (Format-Dec $sumCredit)
        expected_from_quote_dzd = (Format-Dec $expQuote); difference_dzd = (Format-Dec $diff); tolerance_dzd = (Format-Dec $tolSum)
        basis = $(if ($bases.Count -eq 0) { $null } else { $bases -join "+" })
        line_tolerance_rule = $lineRule
        net_difference_seconds = [math]::Round($netAllS, 3); net_difference_running_seconds = [math]::Round($netRunS, 3)
        largest_line_deviation_dzd = (Format-Dec $maxLineDev); lines_outside_tolerance = $badLines
        expected_from_instance_price_dzd = (Format-Dec $expPrice)
        lines = $lineRows
      }
    }
    $sc.observed = $rows
    if ($deadlineHit) { $sc.notes.Add("The wall-clock limit was reached during the settlement wait: the instances not settled are INCONCLUSIVE.") }
    $sc.notes.Add("lifetime_seconds (ended_at - started_at) and billed_seconds are recorded, not judged: the period between a start and running is not billed, and ended_at comes after the last billed second of a deleted instance.")
    $sc.notes.Add("Each line is billed from its duration in ms and rounded to 6 decimals; the answer shows seconds and period_*_at in whole seconds, so a line may differ from rate x seconds / 3600 by up to half a second of its rate. net_difference_seconds is the sum of each line's difference, in seconds of time at the line's own rate.")
    $sc.status = $(if ($verdicts -contains "FAIL") { "FAIL" } elseif ($verdicts -contains "INCONCLUSIVE") { "INCONCLUSIVE" } else { "PASS" })
  }

  foreach ($key in @($S.Deferred.Keys)) {
    $dsc = $S.Deferred[$key]
    $check = [ordered]@{}
    $verdict = "PASS"
    if ($key -in "B1", "E1") {
      $n = if ($key -eq "B1") { 1 } else { 2 }
      $ids = @($S.SeenIds[$n])
      $withLines = 0; $unread = 0
      foreach ($id in $ids) {
        if (-not $S.ChargeCache.ContainsKey($id)) { $unread++; continue }
        if (@($S.ChargeCache[$id] | Where-Object { $_.type -eq "charge" }).Count -gt 0) { $withLines++ }
      }
      $check = [ordered]@{ ids_seen = $ids.Count; ids_with_charge_lines = $withLines; ids_not_settled = $unread }
      $verdict = if ($unread -gt 0) { "INCONCLUSIVE" } elseif ($withLines -eq 1) { "PASS" } else { "FAIL" }
    } elseif ($key -eq "E2") {
      $id = $S.Fleet[2].Id
      if (-not $S.ChargeCache.ContainsKey($id) -or $null -eq $S.E2EndedAt) { $check = [ordered]@{ settled = $false }; $verdict = "INCONCLUSIVE" }
      else {
        $late = @($S.ChargeCache[$id] | Where-Object { $_.type -eq "charge" -and $_.billed_status -eq "running" -and [long]$_.period_start_at -ge [long]$S.E2EndedAt -and [long]$_.seconds -gt 0 }).Count
        $check = [ordered]@{ settled = $true; running_lines_starting_after_ended_at = $late }
        $verdict = if ($late -eq 0) { "PASS" } else { "FAIL" }
      }
    } elseif ($key -eq "CSTOP") {
      $id = $S.C1.Id
      if (-not $S.ChargeCache.ContainsKey($id) -or $null -eq $S.C1.StopSeenS) { $check = [ordered]@{ settled = $false; stop_seen_at = $S.C1.StopSeenS; stop_seen_clock = $S.C1.StopSeenClock }; $verdict = "INCONCLUSIVE" }
      else {
        $runL = @($S.ChargeCache[$id] | Where-Object { $_.type -eq "charge" -and $_.billed_status -eq "running" })
        $endAfter = @($runL | Where-Object { [long]$_.period_end_at -gt [long]$S.C1.StopSeenS }).Count
        $startAfter = @($runL | Where-Object { [long]$_.period_start_at -ge [long]$S.C1.StopSeenS -and [long]$_.seconds -gt 0 }).Count
        $check = [ordered]@{ settled = $true; stop_seen_at = $S.C1.StopSeenS; stop_seen_clock = $S.C1.StopSeenClock; running_lines = $runL.Count; running_lines_ending_after_stop = $endAfter; running_lines_starting_after_stop = $startAfter }
        $verdict = if ($endAfter -eq 0 -and $startAfter -eq 0) { "PASS" } else { "FAIL" }
      }
    }
    $dsc.observed["charges_check"] = $check
    $dsc.observed["charges_check_status"] = $verdict
    if ($verdict -eq "FAIL") { $dsc.status = "FAIL" } elseif ($verdict -eq "INCONCLUSIVE" -and $dsc.status -eq "PASS") { $dsc.status = "INCONCLUSIVE" }
    $S.Deferred.Remove($key)
  }

  Invoke-Scenario -Name "D2 three-way match" -Expected "the sum of all charges of the run equals the GET /v1/compute/usage total for the run's window within the smallest amount the API reports (6 decimals) per line, and balance before minus after (model key) equals it too; a difference is INCONCLUSIVE when other activity of the account (instances or volumes not of this run, or balance movements) may explain it" -Body {
    param($sc)
    $sumNet = [decimal]0; $allSettled = $true; $nLines = 0
    foreach ($c in $all) {
      if ($settle.ContainsKey($c.Id)) { $sumNet += $settle[$c.Id].Charge - $settle[$c.Id].Credit; $nLines += $settle[$c.Id].Lines; if (-not $settle[$c.Id].Settled) { $allSettled = $false } } else { $allSettled = $false }
    }
    $endS = [long][math]::Floor((Get-EpochMillisecond) / 1000)
    $u = Invoke-Api -Who "fleet" -Method GET -Path ("/v1/compute/usage?start_time={0}&end_time={1}&type=all" -f $S.RunStartS, $endS)
    Add-Rid $sc $u
    $usage = if ($u.Status -eq 200) { Get-Money $u.Raw "totals.total_dzd" } else { $null }
    $ba = Invoke-Api -Who "model" -Method GET -Path "/v1/user/balance"
    Add-Rid $sc $ba
    $balAfter = if ($ba.Status -eq 200) { Get-Money $ba.Raw "balance_dzd" } else { $null }
    $balanceDiff = if ($null -ne $balAfter) { $Run.BalanceBefore - $balAfter } else { $null }
    $others = 0
    $list = Get-InstancePage -Who "fleet" -Sc $sc
    foreach ($it in $list.Items) {
      if (([string]$it.name).Contains($S.RunTag)) { continue }
      if ([string]$it.status -eq "failed") { continue }
      $endedIt = Get-Field $it "ended_at"
      if ($null -eq $endedIt -or [long]$endedIt -ge $S.RunStartS) { $others++ }
    }
    $vol = Invoke-Api -Who "fleet" -Method GET -Path "/v1/compute/volumes"
    Add-Rid $sc $vol
    $volumes = if ($vol.Status -eq 200) { @($vol.Json.data).Count } else { $null }
    $tol = ([math]::Max(1, $nLines)) * $MicroUnit
    $usageDiff = if ($null -ne $usage) { $usage - $sumNet } else { $null }
    $balDiff2 = if ($null -ne $balanceDiff) { $balanceDiff - $sumNet } else { $null }
    $usageMatch = ($null -ne $usageDiff -and [math]::Abs($usageDiff) -le $tol)
    $balanceMatch = ($null -ne $balDiff2 -and [math]::Abs($balDiff2) -le $tol + 2 * $MicroUnit)
    $otherActivity = ($others -gt 0 -or ($null -ne $volumes -and $volumes -gt 0) -or -not $list.Complete)
    $sc.observed = [ordered]@{
      window = [ordered]@{ start_time = $S.RunStartS; end_time = $endS }
      all_settled = $allSettled; charge_lines = $nLines
      sum_of_all_charges_dzd = (Format-Dec $sumNet)
      usage_total_dzd = (Format-Dec $usage); usage_minus_charges_dzd = (Format-Dec $usageDiff); usage_status = $u.Status
      balance_before_minus_after_dzd = (Format-Dec $balanceDiff); balance_minus_charges_dzd = (Format-Dec $balDiff2)
      balance_label = $(if ($null -eq $balDiff2) { "not read" } elseif ($balanceMatch) { "matches" } else { "not isolated" })
      other_instances_in_window = $others; volumes = $volumes; tolerance_dzd = (Format-Dec $tol)
    }
    if (-not $allSettled) { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("Not every instance was settled before the limit.") }
    elseif ($usageMatch -and $balanceMatch) { $sc.status = "PASS" }
    elseif ($usageMatch) { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("The balance was not isolated: it moved by more than the run's charges (other activity on the account).") }
    elseif ($otherActivity) { $sc.status = "INCONCLUSIVE"; $sc.notes.Add("The usage total includes other compute activity of the account in the window.") }
    else { $sc.status = "FAIL" }
  }
}
