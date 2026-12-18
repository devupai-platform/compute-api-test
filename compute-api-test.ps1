#Requires -Version 7.4
[CmdletBinding()]
param(
  [string]$Mode = "preflight",
  [string]$ApiBase = "https://api.devupai.com",
  [string]$RunTag = "",
  [string]$OutDir = "./out",
  [Parameter(DontShow)][string]$StopAfterScenario = "",
  [Parameter(DontShow)][string]$ManualFile = "",
  [Parameter(DontShow, ValueFromRemainingArguments)][object[]]$Unknown = @()
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "lib/rules.ps1")
. (Join-Path $PSScriptRoot "lib/console.ps1")
. (Join-Path $PSScriptRoot "lib/run.ps1")
. (Join-Path $PSScriptRoot "lib/http.ps1")
. (Join-Path $PSScriptRoot "lib/output.ps1")
. (Join-Path $PSScriptRoot "lib/manual-step.ps1")
. (Join-Path $PSScriptRoot "lib/api-checks.ps1")
. (Join-Path $PSScriptRoot "lib/preflight.ps1")
. (Join-Path $PSScriptRoot "lib/fleet.ps1")
. (Join-Path $PSScriptRoot "lib/cap.ps1")
. (Join-Path $PSScriptRoot "lib/billing.ps1")
. (Join-Path $PSScriptRoot "lib/cleanup.ps1")
. (Join-Path $PSScriptRoot "lib/redact.ps1")

$ToolName = "compute-api-test"
$ToolVersion = "1.0.0"

$apiUri = $null
$badParameter = $null
if ($Unknown.Count -gt 0) { $badParameter = ("Unknown parameter or value: {0}." -f ($Unknown -join " ")) }
elseif ($Mode -cnotin "preflight", "full", "free") { $badParameter = "Mode must be preflight, full or free." }
elseif (-not [Uri]::TryCreate($ApiBase, [UriKind]::Absolute, [ref]$apiUri) -or -not ($apiUri.Scheme -eq "https" -or ($apiUri.Scheme -eq "http" -and $apiUri.IsLoopback))) { $badParameter = "ApiBase must be an https address (http only for a loopback address)." }
elseif ($apiUri.UserInfo -ne "" -or $apiUri.Query -ne "" -or $apiUri.Fragment -ne "") { $badParameter = "ApiBase must hold no user name, query or fragment." }
elseif ($RunTag -ne "" -and $RunTag -cnotmatch '^[0-9a-f]{8}$') { $badParameter = "RunTag must be 8 lower-case hex characters." }
elseif ([string]::IsNullOrWhiteSpace($OutDir)) { $badParameter = "OutDir must not be empty." }
elseif (($StopAfterScenario -ne "" -or $ManualFile -ne "") -and -not $apiUri.IsLoopback) { $badParameter = "This setting is accepted with a loopback API address only." }
if ($badParameter) {
  Show-Line ("{0} Nothing was sent." -f $badParameter)
  $Http.Dispose()
  exit 2
}
$ApiBase = $ApiBase.TrimEnd("/")

$Mech = [ordered]@{
  ContainerDiskGb       = 20
  ReadCallsA1           = 200
  ConcurrencyLevels     = @(5, 10)
  ConcurrentSamples     = 60
  MinPollMs             = 2000
  RateMarginMs          = 250
  PaceMaxRounds         = 4
  BurstMaxInFlight      = 20
  ParallelGoDelayMs     = 3000
  LostAnswerMinCancelMs = 200
  LostAnswerMaxSends    = 60
  CreateRetryMax        = 6
  PauseReserveFactor    = 2
  ManualLinesMax        = 50
  SweepMaxPages         = 20
  MaxStoredRequestIds   = 500
  MaxTextChars          = 300
}

$S = @{
  RunTag           = $(if ($RunTag -ne "") { $RunTag } else { [guid]::NewGuid().ToString("N").Substring(0, 8) })
  DeadlineMs       = [long]::MaxValue
  Created          = [System.Collections.Generic.List[object]]::new()
  Names            = [System.Collections.Generic.List[string]]::new()
  Secrets          = [System.Collections.Generic.List[string]]::new()
  Hosts            = [System.Collections.Generic.List[string]]::new()
  HeaderPool       = [System.Collections.Generic.List[object]]::new()
  RateState        = @{}
  Fleet            = @{}
  SeenIds          = @{}
  ChargeCache      = @{}
  Deferred         = [ordered]@{}
  Cleanup          = [System.Collections.Generic.List[object]]::new()
  CleanupOk        = $null
  Completed        = $false
  StopReason       = $null
  Meta             = [ordered]@{}
  Env              = [ordered]@{}
  Manual           = $null
  Pause            = $null
  B7               = $null
  C1               = $null
  E2EndedAt        = $null
  ShortestCreateMs = $null
  RunStartS        = 0
  Probes           = @{}
  Gates            = [System.Collections.Generic.List[object]]::new()
  PreflightPassed  = $false
}
$Scenarios = [System.Collections.Generic.List[object]]::new()
$Keys = @{}

$outFull = [IO.Path]::GetFullPath($OutDir, $PWD.Path)
$privatePath = Join-Path $outFull ("private-{0}.json" -f $S.RunTag)
$publicPath = Join-Path $outFull ("public-{0}.json" -f $S.RunTag)
$Run = @{
  A1Who = $null; T = $null; FleetN = $null; RunwayMin = $null; Gpu = $null; Template = $null; QuoteText = $null
  RunRate = $null; StopRate = $null; Lag = $null; SettleMin = $null; W = $null; WFormula = $null; Runway = $null; BalanceBefore = $null
  ManualPath = $(if ($ManualFile -ne "") { [IO.Path]::GetFullPath($ManualFile, $PWD.Path) } else { Join-Path $outFull ("manual-gpu-{0}.jsonl" -f $S.RunTag) })
  BenchPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "bench/bench.py"))
}

$warning = "The private file {0} contains amounts from your account. Do not publish it." -f $privatePath
$exitCode = 3
$pastYes = $false
$cleanupRan = $false
$interrupted = $true
try {
  Show-Line $warning
  Show-Line ("{0} {1}, run {2}, mode {3}." -f $ToolName, $ToolVersion, $S.RunTag, $Mode)
  Show-Line "Keys are typed hidden and are never printed or saved."
  if ($Mode -eq "free") {
    $null = Invoke-FreeRun
  } else {
    $null = Invoke-Preflight
    if ($Mode -eq "preflight") {
      Show-Line "Pre-flight mode: every gate is printed above. Nothing was created."
      $S.StopReason = "pre-flight only"
    } else {
      Show-Line ("Manual GPU file (written by your own command during the pause): {0}" -f $Run.ManualPath)
      Show-Line ("Wall-clock limit: {0} minutes ({1})." -f $Run.W, $Run.WFormula)
      $unproven = @($S.Gates | Where-Object { $null -eq $_.ok } | ForEach-Object { $_.gate })
      if ($unproven.Count -gt 0) { Show-Line ("Not proven from the API: {0}. Typing YES accepts them." -f ($unproven -join ", ")) -Color "Yellow" }
      $answer = Read-Answer ("Type YES to create {0} instances with the fleet key and 1 with the limit-test key" -f $Run.FleetN)
      if ($answer -ne "YES") {
        Show-Line "Nothing was created."
        $S.StopReason = "not confirmed"
      } else {
        $pastYes = $true
        $S.DeadlineMs = (Get-EpochMillisecond) + [long]$Run.W * 60000
        $S.RunStartS = [long][math]::Floor((Get-EpochMillisecond) / 1000)
        $null = Invoke-ApiCheck
        $null = Invoke-FleetPhase
        $null = Invoke-CapPhase
        $null = Invoke-BillingPhase
        $S.Completed = $true
      }
    }
  }
  $interrupted = $false
} catch [RunStopped] {
  $interrupted = $false
  if ($_.Exception.Message -ne "pre-flight") {
    Show-Line ("Run stopped: {0}" -f $_.Exception.Message)
    $S.StopReason = $_.Exception.Message
  }
} catch [RunDeadline] {
  $interrupted = $false
  Show-Line "The wall-clock limit was reached: cleaning up."
  $S.StopReason = "wall-clock limit"
} catch {
  $interrupted = $false
  Show-Line ("Run stopped by an error: {0}" -f (Format-Error $_))
  $S.StopReason = Format-Error $_
} finally {
  if ($interrupted) {
    $S.StopReason = "interrupted"
    Show-Line "Run interrupted: cleaning up. Do not press Ctrl+C again until the script ends."
  }
  if ($pastYes -or $S.Created.Count -gt 0) {
    $cleanupRan = $true
    Invoke-Cleanup
  }

  foreach ($key in @($S.Deferred.Keys)) {
    $dsc = $S.Deferred[$key]
    $dsc.observed["charges_check_status"] = "not run (the run stopped before settlement)"
    if ($dsc.status -eq "PASS") { $dsc.status = "INCONCLUSIVE" }
  }

  $list = @($Scenarios | ForEach-Object {
      $entry = [ordered]@{ name = $_.name; status = $_.status; expected = $_.expected; observed = $_.observed; notes = @($_.notes); ms = $_.ms; request_ids = @($_.request_ids); request_ids_not_stored = $_.dropped }
      if ($_.ContainsKey("skip_reason")) { $entry.skip_reason = $_.skip_reason }
      $entry
    })
  $nPass = @($list | Where-Object { $_.status -eq "PASS" }).Count
  $nFail = @($list | Where-Object { $_.status -eq "FAIL" }).Count
  $nInc = @($list | Where-Object { $_.status -eq "INCONCLUSIVE" }).Count
  $nSkip = @($list | Where-Object { $_.status -eq "SKIPPED" }).Count
  $cleanupVerified = $(if ($cleanupRan) { [bool]$S.CleanupOk } else { $null })
  $S.Env.template_name = $S.Meta.template_name
  $S.Env.run_date = [DateTimeOffset]::UtcNow.ToString("yyyy-MM-dd", $Inv)
  $doc = [ordered]@{
    meta             = [ordered]@{
      tool = $ToolName; version = $ToolVersion; mode = $Mode
      date = [DateTimeOffset]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ", $Inv); run_tag = $S.RunTag
      script_sha256 = Get-ToolHash -EntryPath $PSCommandPath
      api_base = $ApiBase; sdk_free = $true; powershell = $PSVersionTable.PSVersion.ToString()
      gpu_type_id = $S.Meta.gpu_type_id; gpu_type_name = $S.Meta.gpu_type_name; template_id = $S.Meta.template_id; template_name = $S.Meta.template_name
      environment = $S.Env; past_yes = $pastYes; completed = [bool]$S.Completed; stop_reason = $S.StopReason
      automatic_delete_minutes = $Run.T; lag_minutes = $Run.Lag; wall_clock_limit_minutes = $Run.W; fleet_size = $Run.FleetN
      minimum_running_minutes = $Run.RunwayMin
      mechanics = $Mech; preflight = $S.Meta.preflight
      manual_gpu_step = $(if ($S.Pause) { [ordered]@{ pause = $S.Pause; file = $S.Manual.FileName; found = $S.Manual.Found; valid_lines = $S.Manual.Lines.Count; lines_not_valid = @($S.Manual.Bad) } } else { $null })
    }
    scenarios        = $list
    cleanup          = @($S.Cleanup)
    cleanup_verified = $cleanupVerified
    summary          = [ordered]@{ scenarios = $list.Count; pass = $nPass; fail = $nFail; inconclusive = $nInc; skipped = $nSkip; completed = [bool]$S.Completed; cleanup_verified = $cleanupVerified }
  }

  $saved = $false
  try {
    Save-RunFile -Path $privatePath -Text (Protect-Text ($doc | ConvertTo-Json -Depth 30))
    $publicText = Protect-Text ((ConvertTo-PublicResult -Private $doc) | ConvertTo-Json -Depth 30)
    Save-RunFile -Path $publicPath -Text $publicText
    $saved = $true
    Write-Output $publicText
  } catch {
    Show-Line ("The result files were not saved: {0}" -f (Format-Error $_)) -Color "Red"
  }

  Show-Line ""
  Show-Line "Summary:"
  foreach ($e in $list) {
    $color = switch ($e.status) { "PASS" { "Green" } "FAIL" { "Red" } default { "Yellow" } }
    Show-Line ("{0,-12} {1}" -f $e.status, $e.name) -Color $color
  }
  Show-Line ("{0} PASS, {1} FAIL, {2} INCONCLUSIVE, {3} SKIPPED; completed: {4}; cleanup verified: {5}; run tag {6}." -f $nPass, $nFail, $nInc, $nSkip, [bool]$S.Completed, $(if ($cleanupRan) { [bool]$S.CleanupOk } else { "not needed" }), $S.RunTag)
  if ($saved) { Show-Line ("Public file: {0}" -f $publicPath) }
  Show-Line $warning

  if ($cleanupRan -and -not $S.CleanupOk) { $exitCode = 4 }
  elseif ($pastYes) { $exitCode = $(if ($S.Completed -and $nFail -eq 0) { 0 } else { 1 }) }
  elseif ($Mode -eq "free" -and $S.PreflightPassed) { $exitCode = $(if ($S.Completed -and $nFail -eq 0) { 0 } else { 1 }) }
  elseif ($Mode -eq "preflight" -and $S.PreflightPassed) { $exitCode = 0 }
  else { $exitCode = 3 }
  if (-not $saved -and $exitCode -eq 0) { $exitCode = 1 }

  foreach ($k in @($Keys.Keys)) { if ($Keys[$k]) { $Keys[$k].Dispose() } }
  $Keys.Clear()
  $S.Secrets.Clear()
  $Http.Dispose()
  exit $exitCode
}
