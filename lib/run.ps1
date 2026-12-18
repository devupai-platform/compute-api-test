class RunDeadline : System.Exception { RunDeadline([string]$Message) : base($Message) {} }
class RunStopped : System.Exception { RunStopped([string]$Message) : base($Message) {} }

function Get-EpochMillisecond { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }

function Get-ToolHash([string]$EntryPath) {
  $root = Split-Path -Parent $EntryPath
  $files = @(Get-Item -LiteralPath $EntryPath) + @(Get-ChildItem -LiteralPath (Join-Path $root "lib") -Filter "*.ps1" -File | Sort-Object Name)
  $lines = foreach ($file in $files) {
    "{0} {1}" -f [IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/'), (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
  }
  $bytes = [Text.Encoding]::UTF8.GetBytes(($lines -join "`n") + "`n")
  return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

function Protect-Text([string]$Text) {
  if ($null -eq $Text) { return $null }
  $t = $Text
  foreach ($h in $S.Hosts) { if ($h) { $t = $t.Replace($h, "x.x.x.x") } }
  foreach ($sec in ($S.Secrets | Sort-Object Length -Descending)) { if ($sec) { $t = $t.Replace($sec, "[redacted]") } }
  $t = [regex]::Replace($t, '\bsk-devup-[A-Za-z0-9_\-]+', '[redacted]')
  $t = [regex]::Replace($t, '\b(?:\d{1,3}\.){3}\d{1,3}\b', 'x.x.x.x')
  $t = [regex]::Replace($t, '(?i)\b(?:[0-9a-f]{1,4}:){4,7}[0-9a-f]{1,4}\b', 'x.x.x.x')
  $t = [regex]::Replace($t, '(?i)\b(?:[0-9a-f]{1,4}:){1,6}:(?:[0-9a-f]{1,4})?\b', 'x.x.x.x')
  $t = [regex]::Replace($t, '[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}', '[redacted]')
  return $t
}

function Limit-Text([string]$Text) {
  if ($null -eq $Text) { return "" }
  $t = Protect-Text ($Text.Trim())
  if ($t.Length -gt $Mech.MaxTextChars) { $t = $t.Substring(0, $Mech.MaxTextChars) + "..." }
  return $t
}

function Format-Error($Record) {
  $line = if ($Record.InvocationInfo) { $Record.InvocationInfo.ScriptLineNumber } else { 0 }
  return (Limit-Text ("{0} at line {1}: {2}" -f $Record.Exception.GetType().Name, $line, $Record.Exception.Message))
}

function Test-Deadline {
  if ((Get-EpochMillisecond) -ge $S.DeadlineMs) { throw [RunDeadline]::new("The wall-clock limit was reached.") }
}

function Initialize-Scenario([string]$Name, [string]$Expected) {
  return @{
    name = $Name; status = "FAIL"; expected = $Expected; observed = [ordered]@{}; notes = [System.Collections.Generic.List[string]]::new(); ms = 0
    request_ids = [System.Collections.Generic.List[string]]::new(); dropped = 0; sw = [Diagnostics.Stopwatch]::StartNew()
  }
}

function Add-Rid($Sc, $Resp) {
  if (-not $Sc -or -not $Resp -or -not $Resp.RequestId) { return }
  if ($Sc.request_ids.Count -lt $Mech.MaxStoredRequestIds) { $Sc.request_ids.Add([string]$Resp.RequestId) } else { $Sc.dropped++ }
}

function Invoke-Scenario([string]$Name, [string]$Expected, [scriptblock]$Body) {
  $sc = Initialize-Scenario -Name $Name -Expected $Expected
  Show-Line ("-- {0}" -f $Name)
  $fatal = $null
  try { $null = & $Body $sc }
  catch [RunDeadline] { $sc.status = "FAIL"; $sc.observed["error"] = "The wall-clock limit was reached."; $fatal = $_.Exception }
  catch [RunStopped] { $sc.status = "FAIL"; $sc.observed["error"] = Limit-Text $_.Exception.Message; $fatal = $_.Exception }
  catch { $sc.status = "FAIL"; $sc.observed["error"] = Format-Error $_ }
  finally {
    $sc.ms = $sc.sw.ElapsedMilliseconds
    $Scenarios.Add($sc)
  }
  if ($fatal) { throw $fatal }
  if ($StopAfterScenario -ne "" -and $Name.StartsWith($StopAfterScenario + " ")) { throw [RunStopped]::new("stopped after $StopAfterScenario") }
}

function Skip-Scenario([string]$Name, [string]$Why) { Show-Line ("-- {0}: not run ({1})" -f $Name, $Why) }

function Add-Created([string]$Id, [string]$Name, [string]$Who) {
  if (-not $Id) { return }
  foreach ($c in $S.Created) { if ($c.Id -eq $Id) { return } }
  $S.Created.Add(@{ Id = $Id; Name = $Name; Who = $Who })
}

function Add-Seen([int]$N, [string]$Id) {
  if (-not $S.SeenIds.ContainsKey($N)) { $S.SeenIds[$N] = [System.Collections.Generic.List[string]]::new() }
  if ($Id -and -not $S.SeenIds[$N].Contains($Id)) { $S.SeenIds[$N].Add($Id) }
}

function Get-FleetNumber { return [int[]]@(1..$Run.FleetN) }

function Register-CreateAnswer([int]$N, $Resp) {
  if ($Resp.Status -ne 201) { return }
  $at = $Resp.SentAtMs + $Resp.Ms
  $f = $S.Fleet[$N]
  if ($null -eq $f.T1Ms -or $at -lt $f.T1Ms) { $f.T1Ms = $at }
  if ($Resp.Replayed -ne "true" -and ($null -eq $S.ShortestCreateMs -or $Resp.Ms -lt $S.ShortestCreateMs)) { $S.ShortestCreateMs = $Resp.Ms }
}

function Resolve-FleetVerdict($Sc, [int]$Good, [int[]]$TestedNs) {
  $missing = [ordered]@{}
  foreach ($n in (Get-FleetNumber)) {
    if ($TestedNs -contains $n) { continue }
    if ($S.Fleet[$n].Id) { $missing["#$n"] = [ordered]@{ created = $true; tested = $false; reason = "not running at this step" }; continue }
    $missing["#$n"] = [ordered]@{ created = $false; create_answer = $(if ($S.Fleet[$n].CreateAnswer) { $S.Fleet[$n].CreateAnswer } else { [ordered]@{ status = $null; code = $null } }) }
  }
  if ($missing.Count -gt 0) { $Sc.observed["instances_not_tested"] = $missing }
  if ($TestedNs.Count -eq 0 -or $Good -lt $TestedNs.Count) { $Sc.status = "FAIL"; return }
  if ($missing.Count -gt 0) {
    $Sc.status = "INCONCLUSIVE"
    $Sc.notes.Add(("Reported on the {0} instance(s) that exist at this step; missing: {1} (listed with the create answer). INCONCLUSIVE for them, not FAIL for the others." -f $TestedNs.Count, (@($missing.Keys) -join ", ")))
    return
  }
  $Sc.status = "PASS"
}

function Exit-Run([string]$Why) {
  Show-Line ("Stopped before any create: {0}." -f $Why)
  $S.StopReason = $Why
  throw [RunStopped]::new("pre-flight")
}

function Add-Gate([string]$Name, $Ok, [string]$Detail) {
  $S.Gates.Add([ordered]@{ gate = $Name; ok = $Ok; detail = $Detail })
}

function Register-Key([string[]]$Required) {
  foreach ($role in $Required) { if ($null -eq $Keys[$role]) { Exit-Run ("the {0} key is empty" -f $role) } }
  $plainKeys = [System.Collections.Generic.List[string]]::new()
  foreach ($role in @($Keys.Keys)) {
    if ($null -eq $Keys[$role]) { continue }
    $plain = ConvertFrom-Secure $Keys[$role]
    if (-not $plain -or $plain.Trim() -eq "") { Exit-Run ("the {0} key is empty" -f $role) }
    $plainKeys.Add($plain)
    $S.Secrets.Add($plain)
    if ($plain.Length -ge 12) { $S.Secrets.Add($plain.Substring($plain.Length - 8)); $S.Secrets.Add($plain.Substring($plain.Length - 6)) }
  }
  $distinct = @($plainKeys | Select-Object -Unique).Count
  $given = $plainKeys.Count
  $plainKeys.Clear()
  if ($distinct -ne $given) { Exit-Run "every key typed must be different" }
}
