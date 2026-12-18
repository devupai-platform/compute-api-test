function Invoke-Cleanup {
  $S.DeadlineMs = [long]::MaxValue
  try {
    foreach ($name in $S.Names) {
      $who = if ($name.EndsWith("-c1") -or $name.EndsWith("-c2") -or $name.EndsWith("-cr")) { "limit-test" } else { "fleet" }
      $ln = Invoke-Api -Who $who -Method GET -Path ("/v1/compute/instances?name=" + [uri]::EscapeDataString($name))
      if ($ln.Status -eq 200) { foreach ($it in @($ln.Json.data)) { Add-Created -Id ([string]$it.id) -Name ([string]$it.name) -Who $who } }
    }
    foreach ($c in @($S.Created)) {
      $entry = [ordered]@{ name = $c.Name; action = "none" }
      try {
        $g = Invoke-Api -Who $c.Who -Method GET -Path "/v1/compute/instances/$($c.Id)"
        if ($g.Status -eq 404) { $entry.action = "not found (404)"; $S.Cleanup.Add($entry); continue }
        if ($g.Status -eq 200 -and $g.Json) {
          $nm = [string]$g.Json.name
          if (-not $nm.Contains($S.RunTag)) { $entry.name = "(not this run)"; $entry.action = "left alone: the name does not carry this run's tag"; $S.Cleanup.Add($entry); continue }
          $st = [string]$g.Json.status
          if ($st -in "terminating", "terminated", "failed") { $entry.action = ("already ended ({0})" -f $st); $S.Cleanup.Add($entry); continue }
        } else {
          $st = ("not read ({0})" -f $g.Status)
        }
        $d = $null
        for ($i = 1; $i -le $Mech.CreateRetryMax; $i++) {
          $d = Invoke-Api -Who $c.Who -Method DELETE -Path "/v1/compute/instances/$($c.Id)"
          if (-not (($d.Status -eq 0) -or ($d.Status -eq 429) -or ($d.Status -ge 500))) { break }
          Start-Sleep -Milliseconds (Get-RetryDelay $d)
        }
        $entry.action = ("deleted from {0}: {1} {2}" -f $st, $d.Status, $(if ($d.Json) { [string](Get-Field $d.Json "status") } else { "" }))
        $S.Cleanup.Add($entry)
        if ($d.Status -ne 200) { Show-Line ("Cleanup: the delete of {0} answered {1}. Delete it in the dashboard." -f $c.Name, $d.Status) -Color "Red" }
      } catch {
        $entry.action = ("error: " + (Format-Error $_))
        $S.Cleanup.Add($entry)
        Show-Line ("Cleanup: the delete of {0} did not finish. Delete it in the dashboard." -f $c.Name) -Color "Red"
      }
    }
  } catch {
    $S.Cleanup.Add([ordered]@{ name = "cleanup"; action = ("error: " + (Format-Error $_)) })
    Show-Line "Cleanup did not finish. Check your instances in the dashboard." -Color "Red"
  }

  $sweepKeys = @("fleet", "limit-test" | Where-Object { $null -ne $Keys[$_] })
  $sc = Initialize-Scenario -Name "E4 final sweep" -Expected ("after the cleanup, every instance whose name carries this run's tag, listed with the {0} key{1}, is terminating or terminated" -f ($sweepKeys -join " and the "), $(if ($sweepKeys.Count -gt 1) { "s" } else { "" }))
  Show-Line "-- E4 final sweep"
  $found = [ordered]@{}
  $lists = [ordered]@{}
  try {
    foreach ($who in $sweepKeys) {
      $page = Get-InstancePage -Who $who -Sc $sc
      $lists[$who] = [ordered]@{ status = $page.Status; code = $page.Code; complete = $page.Complete }
      foreach ($it in $page.Items) { if (([string]$it.name).Contains($S.RunTag)) { $found[[string]$it.id] = $it } }
      foreach ($name in $S.Names) {
        $ln = Invoke-Api -Who $who -Method GET -Path ("/v1/compute/instances?name=" + [uri]::EscapeDataString($name))
        Add-Rid $sc $ln
        if ($ln.Status -eq 200) { foreach ($it in @($ln.Json.data)) { if (([string]$it.name).Contains($S.RunTag)) { $found[[string]$it.id] = $it } } }
      }
    }
    $rows = [System.Collections.Generic.List[object]]::new()
    $bad = 0
    foreach ($id in $found.Keys) {
      $it = $found[$id]
      $st = [string]$it.status
      $ended = $st -in "terminating", "terminated", "failed"
      if (-not $ended) {
        $bad++
        Show-Line ("Not ended: {0} ({1}) is {2}. Delete it in the dashboard." -f $id, $it.name, $st) -Color "Red"
      }
      $rows.Add([ordered]@{ id = $id; name = [string]$it.name; status = $st; ended = $ended })
    }
    $sc.observed = [ordered]@{ lists = $lists; instances = $rows; not_ended = $bad }
    $listsOk = @($sweepKeys | Where-Object { $lists[$_].status -ne 200 }).Count -eq 0
    $S.CleanupOk = ($bad -eq 0 -and $listsOk -and $sweepKeys.Count -gt 0)
    $sc.status = $(if ($S.CleanupOk) { "PASS" } else { "FAIL" })
    if (-not $listsOk) { $sc.notes.Add("A list could not be read; the cleanup is not verified.") }
  } catch {
    $S.CleanupOk = $false
    $sc.status = "FAIL"
    $sc.observed["error"] = Format-Error $_
    Show-Line "The final sweep did not finish. Check your instances in the dashboard." -Color "Red"
  }
  $sc.ms = $sc.sw.ElapsedMilliseconds
  $Scenarios.Add($sc)
}
