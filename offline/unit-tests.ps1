#Requires -Version 7.4
$ErrorActionPreference = "Stop"

$script:Passed = 0
$script:Failed = 0

function Show-Check([string]$Label, [bool]$Condition, [string]$Detail = "") {
  if ($Condition) { $script:Passed++; Write-Host ("  ok   {0}" -f $Label) }
  else { $script:Failed++; Write-Host ("  FAIL {0}{1}" -f $Label, $(if ($Detail) { " ($Detail)" } else { "" })) }
}

function Show-Result {
  Write-Host ("UNIT {0} {1}" -f $script:Passed, $script:Failed)
}

$repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..")).Path
foreach ($file in @(Get-ChildItem -LiteralPath $repoRoot -Recurse -File -Filter "*.ps1" | Sort-Object FullName)) {
  $tokens = $null; $parseErrors = $null
  $null = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
  $relative = [IO.Path]::GetRelativePath($repoRoot, $file.FullName).Replace('\', '/')
  Show-Check -Label ("{0} parses without errors" -f $relative) -Condition ($parseErrors.Count -eq 0) -Detail $(if ($parseErrors.Count) { ($parseErrors | Select-Object -First 3 | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join "; " } else { "" })
}

. (Join-Path $repoRoot "lib/rules.ps1")

$wanted = @(
  "ConvertTo-Dec", "Format-Dec", "Get-Money", "Get-Field", "Test-Number", "Test-ReqId", "Test-ConnectionValue", "Get-Percentile", "Get-LatencySummary", "Get-EndpointKey",
  "Get-EndpointSummary", "Test-ReadOnlyAnswer", "Test-SameRefusal", "Test-E2StopAnswer", "Get-CeilMicro", "Get-LookAheadAmount", "Test-RunwayWindow",
  "Get-CapStopBound", "Measure-ChargeLine", "ConvertTo-FleetSize", "ConvertTo-MinimumRunningMinute", "ConvertFrom-HttpDate", "Get-ClockOffset",
  "Get-RateReserve", "Test-RateRoom", "Get-ResetWait", "Get-BurstPlan", "Test-RateHeaderSet", "Get-RetryWait", "Get-A1Verdict", "Get-A1LimitVerdict",
  "ConvertTo-GpuToken", "Test-GpuTokenAgree", "Test-GpuMatch", "Test-ManualLine", "ConvertFrom-ManualGpuText"
)
$missing = @($wanted | Where-Object { -not (Get-Command -Name $_ -CommandType Function -ErrorAction SilentlyContinue) })
Show-Check -Label ("lib/rules.ps1 defines the {0} rule functions" -f $wanted.Count) -Condition ($missing.Count -eq 0) -Detail ("missing: {0}" -f ($missing -join ", "))
if ($missing.Count -gt 0) {
  Show-Result
  exit 1
}

function ConvertFrom-Scaled([long]$Digits, [int]$Scale) {
  $value = [decimal]$Digits
  for ($i = 0; $i -lt $Scale; $i++) { $value = $value / 10 }
  return $value
}

function Format-Value($Value) {
  if ($null -eq $Value) { return "null" }
  return ("{0} ({1})" -f $Value, $Value.GetType().Name)
}

function Format-Amount([decimal]$Value) {
  return ([math]::Round($Value, 6, [MidpointRounding]::AwayFromZero)).ToString("F6", $Inv)
}

function Get-TestAnswer([int]$Status, [string]$Code) { return [pscustomobject]@{ Status = $Status; Code = $Code } }

function Get-RateAnswer([int]$Status = 200, $Limit = $null, $Remaining = $null, $Reset = $null, $RetryAfter = $null, $RetryAfterMs = $null, $Code = $null) {
  return [ordered]@{ Status = $Status; Code = $Code; RateLimit = $Limit; RateRemaining = $Remaining; RateReset = $Reset; RetryAfter = $RetryAfter; RetryAfterMs = $RetryAfterMs }
}

function Invoke-Measure($Line, [decimal]$Rate) {
  try { return (Measure-ChargeLine -Line $Line -Rate $Rate) } catch { Show-Check -Label "Measure-ChargeLine does not throw" -Condition $false -Detail $_.Exception.Message; return $null }
}

$unit = ConvertFrom-Scaled -Digits 1 -Scale 6
Show-Check -Label "MicroUnit is a decimal equal to one unit of the 6th decimal" -Condition ($MicroUnit -is [decimal] -and $MicroUnit -eq $unit -and $MicroUnit * 1000000 -eq 1) -Detail ("got {0}" -f (Format-Value $MicroUnit))

$gpuCases = @(
  @{ D = "NVIDIA A100-SXM4-80GB"; N = "A100 SXM"; E = $true }
  @{ D = "NVIDIA A100-SXM4-80GB"; N = "A100 PCIe"; E = $false }
  @{ D = "NVIDIA H100 80GB HBM3"; N = "H100 SXM"; E = $true }
  @{ D = "NVIDIA L40S"; N = "L40"; E = $false }
  @{ D = "NVIDIA L4"; N = "L40S"; E = $false }
  @{ D = "NVIDIA GeForce RTX 4090"; N = "RTX 4090"; E = $true }
  @{ D = ""; N = "A100"; E = $false }
  @{ D = "NVIDIA A100 80GB PCIe"; N = "A100 PCIe"; E = $true }
  @{ D = "NVIDIA L40S"; N = "L40S"; E = $true }
  @{ D = "NVIDIA L4"; N = "L4"; E = $true }
  @{ D = "NVIDIA L40"; N = "L4"; E = $false }
  @{ D = "NVIDIA L4"; N = "L40"; E = $false }
  @{ D = "NVIDIA RTX A4000"; N = "A40"; E = $false }
  @{ D = "NVIDIA H100 80GB HBM3"; N = "H100 PCIe"; E = $false }
  @{ D = "NVIDIA H100 NVL"; N = "H100 NVL"; E = $true }
  @{ D = "NVIDIA H100 80GB HBM3"; N = "H100 NVL"; E = $false }
)
foreach ($c in $gpuCases) {
  $got = $null; $detail = ""
  try { $got = Test-GpuMatch -Device $c.D -TypeName $c.N } catch { $detail = $_.Exception.Message }
  if (-not $detail) { $detail = "got $got; tokens [{0}] vs [{1}]" -f ((@(ConvertTo-GpuToken $c.D)) -join " "), ((@(ConvertTo-GpuToken $c.N)) -join " ") }
  Show-Check -Label ("Test-GpuMatch '{0}' vs '{1}' -> {2}" -f $c.D, $c.N, $c.E) -Condition ($got -is [bool] -and $got -eq $c.E) -Detail $detail
}

$agreeCases = @(
  @{ A = "a100"; B = "a100"; E = $true }
  @{ A = "sxm"; B = "sxm4"; E = $true }
  @{ A = "sxm4"; B = "sxm"; E = $true }
  @{ A = "l4"; B = "l40"; E = $false }
  @{ A = "pcie"; B = "pcie5x"; E = $false }
  @{ A = ""; B = "4"; E = $false }
)
foreach ($c in $agreeCases) {
  $got = Test-GpuTokenAgree -A $c.A -B $c.B
  Show-Check -Label ("Test-GpuTokenAgree '{0}' and '{1}' -> {2}" -f $c.A, $c.B, $c.E) -Condition ($got -is [bool] -and $got -eq $c.E) -Detail ("got {0}" -f (Format-Value $got))
}

$rate = ConvertFrom-Scaled -Digits 600123457 -Scale 6
$l1 = [pscustomobject]@{ type = "charge"; billed_status = "running"; seconds = 100; amount_dzd = (Format-Amount ($rate * 100.4d / 3600)) }
$m1 = Invoke-Measure $l1 $rate
Show-Check -Label "Measure-ChargeLine seconds basis, +0.4 s -> Ok true" -Condition ($null -ne $m1 -and $m1.Ok -eq $true) -Detail $(if ($m1) { "dev $($m1.Deviation) tol $($m1.Tolerance)" })
Show-Check -Label "Measure-ChargeLine seconds basis, +0.4 s -> Basis seconds" -Condition ($null -ne $m1 -and $m1.Basis -eq "seconds") -Detail $(if ($m1) { "basis $($m1.Basis)" })
Show-Check -Label "Measure-ChargeLine seconds basis, +0.4 s -> DiffSeconds about 0.4" -Condition ($null -ne $m1 -and $null -ne $m1.DiffSeconds -and [math]::Abs([decimal]$m1.DiffSeconds - 0.4d) -le 0.01d) -Detail $(if ($m1) { "DiffSeconds $($m1.DiffSeconds)" })
Show-Check -Label "Measure-ChargeLine seconds basis, tolerance = rate / 3600 + one unit of the 6th decimal" -Condition ($null -ne $m1 -and $m1.Tolerance -eq ($rate / 3600 + $unit)) -Detail $(if ($m1) { "tol $($m1.Tolerance)" })

$l2 = [pscustomobject]@{ type = "charge"; billed_status = "running"; seconds = 100; amount_dzd = (Format-Amount ($rate * 101.6d / 3600)) }
$m2 = Invoke-Measure $l2 $rate
Show-Check -Label "Measure-ChargeLine seconds basis, +1.6 s -> Ok false" -Condition ($null -ne $m2 -and $m2.Ok -eq $false) -Detail $(if ($m2) { "dev $($m2.Deviation) tol $($m2.Tolerance)" })
Show-Check -Label "Measure-ChargeLine seconds basis, +1.6 s -> DiffSeconds about 1.6" -Condition ($null -ne $m2 -and $null -ne $m2.DiffSeconds -and [math]::Abs([decimal]$m2.DiffSeconds - 1.6d) -le 0.01d) -Detail $(if ($m2) { "DiffSeconds $($m2.DiffSeconds)" })

$l2b = [pscustomobject]@{ type = "charge"; billed_status = "running"; seconds = 100; amount_dzd = (Format-Amount ($rate * 98.4d / 3600)) }
$m2b = Invoke-Measure $l2b $rate
Show-Check -Label "Measure-ChargeLine seconds basis, -1.6 s -> Ok false" -Condition ($null -ne $m2b -and $m2b.Ok -eq $false) -Detail $(if ($m2b) { "dev $($m2b.Deviation)" })

$l3 = [pscustomobject]@{ type = "charge"; billed_status = "running"; seconds = 3600; duration_ms = [long]3600000; amount_dzd = (Format-Amount $rate) }
$m3 = Invoke-Measure $l3 $rate
Show-Check -Label "Measure-ChargeLine ms basis, exact -> Ok true" -Condition ($null -ne $m3 -and $m3.Ok -eq $true) -Detail $(if ($m3) { "dev $($m3.Deviation)" })
Show-Check -Label "Measure-ChargeLine ms basis, exact -> Basis ms" -Condition ($null -ne $m3 -and $m3.Basis -eq "ms") -Detail $(if ($m3) { "basis $($m3.Basis)" })
Show-Check -Label "Measure-ChargeLine ms basis, exact -> deviation 0" -Condition ($null -ne $m3 -and $m3.Deviation -eq 0) -Detail $(if ($m3) { "dev $($m3.Deviation)" })
Show-Check -Label "Measure-ChargeLine ms basis -> tolerance of one unit of the 6th decimal" -Condition ($null -ne $m3 -and $m3.Tolerance -eq $unit) -Detail $(if ($m3) { "tol $($m3.Tolerance)" })

$l4 = [pscustomobject]@{ type = "charge"; billed_status = "running"; seconds = 100; duration_ms = [long]100400; amount_dzd = (Format-Amount ($rate * 100400 / 3600000)) }
$m4 = Invoke-Measure $l4 $rate
Show-Check -Label "Measure-ChargeLine ms basis, 6-decimal rounding -> Ok true, |deviation| at most half a unit" -Condition ($null -ne $m4 -and $m4.Ok -eq $true -and [math]::Abs($m4.Deviation) -le ($unit / 2)) -Detail $(if ($m4) { "dev $($m4.Deviation)" })

$l5 = [pscustomobject]@{ type = "charge"; billed_status = "running"; seconds = 3600; duration_ms = [long]3600000; amount_dzd = (Format-Amount ($rate + 2 * $unit)) }
$m5 = Invoke-Measure $l5 $rate
Show-Check -Label "Measure-ChargeLine ms basis, off by two units of the 6th decimal -> Ok false" -Condition ($null -ne $m5 -and $m5.Ok -eq $false) -Detail $(if ($m5) { "dev $($m5.Deviation)" })

$stopRate = ConvertFrom-Scaled -Digits 30500001 -Scale 6
$l6 = [pscustomobject]@{ type = "charge"; billed_status = "stopped"; seconds = 7; amount_dzd = (Format-Amount ($stopRate * 7 / 3600)) }
$m6 = Invoke-Measure $l6 $stopRate
Show-Check -Label "Measure-ChargeLine stopped rate, seconds basis, exact -> Ok true" -Condition ($null -ne $m6 -and $m6.Ok -eq $true) -Detail $(if ($m6) { "dev $($m6.Deviation)" })

$refusals = @(
  @{ L = "403 compute_scope_insufficient twice"; A = (Get-TestAnswer 403 "compute_scope_insufficient"); B = (Get-TestAnswer 403 "compute_scope_insufficient"); E = $true }
  @{ L = "404 not_found twice"; A = (Get-TestAnswer 404 "not_found"); B = (Get-TestAnswer 404 "not_found"); E = $true }
  @{ L = "404 not_found vs 403 compute_scope_insufficient"; A = (Get-TestAnswer 404 "not_found"); B = (Get-TestAnswer 403 "compute_scope_insufficient"); E = $false }
  @{ L = "400 validation_error twice"; A = (Get-TestAnswer 400 "validation_error"); B = (Get-TestAnswer 400 "validation_error"); E = $false }
  @{ L = "200 vs 404 not_found"; A = (Get-TestAnswer 200 ""); B = (Get-TestAnswer 404 "not_found"); E = $false }
  @{ L = "no answer for the real id"; A = $null; B = (Get-TestAnswer 404 "not_found"); E = $false }
)
foreach ($c in $refusals) {
  $got = $null; $detail = ""
  try { $got = Test-SameRefusal -Real $c.A -Unknown $c.B } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Test-SameRefusal {0} -> {1}" -f $c.L, $c.E) -Condition ($got -is [bool] -and $got -eq $c.E) -Detail $(if ($detail) { $detail } else { "got $got" })
}

$readOnlyCases = @(
  @{ L = "403 compute_scope_insufficient"; A = (Get-TestAnswer 403 "compute_scope_insufficient"); E = $true }
  @{ L = "403 other code"; A = (Get-TestAnswer 403 "forbidden"); E = $false }
  @{ L = "400 validation_error"; A = (Get-TestAnswer 400 "validation_error"); E = $false }
  @{ L = "no answer"; A = $null; E = $false }
)
foreach ($c in $readOnlyCases) {
  $got = Test-ReadOnlyAnswer $c.A
  Show-Check -Label ("Test-ReadOnlyAnswer {0} -> {1}" -f $c.L, $c.E) -Condition ($got -is [bool] -and $got -eq $c.E) -Detail ("got {0}" -f (Format-Value $got))
}

$ceilCases = @(
  @{ V = (ConvertFrom-Scaled -Digits 10000001 -Scale 7); E = (ConvertFrom-Scaled -Digits 1000001 -Scale 6) }
  @{ V = (ConvertFrom-Scaled -Digits 1000000 -Scale 6); E = (ConvertFrom-Scaled -Digits 1 -Scale 0) }
  @{ V = [decimal]0; E = [decimal]0 }
  @{ V = (ConvertFrom-Scaled -Digits 100020576166 -Scale 10); E = (ConvertFrom-Scaled -Digits 10002058 -Scale 6) }
  @{ V = (ConvertFrom-Scaled -Digits 20000010000 -Scale 10); E = (ConvertFrom-Scaled -Digits 2000001 -Scale 6) }
)
foreach ($c in $ceilCases) {
  $got = $null; $detail = ""
  try { $got = Get-CeilMicro $c.V } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Get-CeilMicro {0} -> {1}" -f $c.V, $c.E) -Condition ($got -is [decimal] -and $got -eq $c.E) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$hour = ConvertFrom-Scaled -Digits 600123457 -Scale 6
$lookAheadCases = @(
  @{ H = $hour; M = 1; One = (ConvertFrom-Scaled -Digits 10002058 -Scale 6); Two = (ConvertFrom-Scaled -Digits 20004116 -Scale 6) }
  @{ H = $hour; M = 15; One = (ConvertFrom-Scaled -Digits 150030865 -Scale 6); Two = (ConvertFrom-Scaled -Digits 300061729 -Scale 6) }
  @{ H = [decimal]60; M = 1; One = [decimal]1; Two = [decimal]2 }
)
foreach ($c in $lookAheadCases) {
  $got = $null; $detail = ""
  try { $got = Get-LookAheadAmount -HourAmount $c.H -Minutes ([int]$c.M) } catch { $detail = $_.Exception.Message }
  $ok = ($null -ne $got) -and ($got.One -is [decimal]) -and ($got.Two -is [decimal]) -and ($got.One -eq $c.One) -and ($got.Two -eq $c.Two)
  Show-Check -Label ("Get-LookAheadAmount {0}, {1} min -> One {2} / Two {3}" -f $c.H, $c.M, $c.One, $c.Two) -Condition $ok -Detail $(if ($detail) { $detail } elseif ($null -eq $got) { "got null" } else { "One $(Format-Value $got.One), Two $(Format-Value $got.Two)" })
}

$one1 = ConvertFrom-Scaled -Digits 10002058 -Scale 6
$two1 = ConvertFrom-Scaled -Digits 20004116 -Scale 6
$windowCases = @(
  @{ L = "inside"; C = [decimal]12; E = $true }
  @{ L = "equal to One"; C = $one1; E = $true }
  @{ L = "equal to Two"; C = $two1; E = $false }
  @{ L = "one unit below One"; C = ($one1 - $unit); E = $false }
  @{ L = "below One"; C = [decimal]9; E = $false }
  @{ L = "one unit below Two"; C = ($two1 - $unit); E = $true }
  @{ L = "above Two"; C = [decimal]25; E = $false }
)
foreach ($c in $windowCases) {
  $got = $null; $detail = ""
  try { $got = Test-RunwayWindow -CapLeft $c.C -One $one1 -Two $two1 } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Test-RunwayWindow cap left {0} -> {1}" -f $c.L, $c.E) -Condition ($got -is [bool] -and $got -eq $c.E) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$boundCases = @(
  @{ R = $hour; A = 2; B = 2; E = ($hour / 3600 * (2 + 2 + 2) + 2 * $unit) }
  @{ R = $hour; A = 3; B = 1; E = ($hour / 3600 * (3 + 1 + 2) + 2 * $unit) }
  @{ R = $stopRate; A = 10; B = 4; E = ($stopRate / 3600 * (10 + 4 + 2) + 2 * $unit) }
)
foreach ($c in $boundCases) {
  $got = $null; $detail = ""
  try { $got = Get-CapStopBound -Rate $c.R -LongestS $c.A -LastS $c.B } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Get-CapStopBound {0}, {1} s, {2} s -> {3}" -f $c.R, $c.A, $c.B, $c.E) -Condition ($got -is [decimal] -and $got -eq $c.E) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}
foreach ($c in @(@{ L = "longest null"; A = $null; B = 2 }, @{ L = "last null"; A = 2; B = $null }, @{ L = "both null"; A = $null; B = $null })) {
  $got = "not called"; $detail = ""
  try { $got = Get-CapStopBound -Rate $hour -LongestS $c.A -LastS $c.B } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Get-CapStopBound {0} -> null" -f $c.L) -Condition ((-not $detail) -and $null -eq $got) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$stopCases = @(
  @{ L = "200"; A = (Get-TestAnswer 200 ""); E = $true }
  @{ L = "409 invalid_instance_state"; A = (Get-TestAnswer 409 "invalid_instance_state"); E = $true }
  @{ L = "409 duplicate_request"; A = (Get-TestAnswer 409 "duplicate_request"); E = $false }
  @{ L = "503 compute_temporarily_unavailable"; A = (Get-TestAnswer 503 "compute_temporarily_unavailable"); E = $false }
  @{ L = "404 not_found"; A = (Get-TestAnswer 404 "not_found"); E = $false }
  @{ L = "no answer (null)"; A = $null; E = $false }
)
foreach ($c in $stopCases) {
  $got = $null; $detail = ""
  try { $got = Test-E2StopAnswer $c.A } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Test-E2StopAnswer {0} -> {1}" -f $c.L, $c.E) -Condition ($got -is [bool] -and $got -eq $c.E) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$fleetCases = @(
  @{ T = ""; E = 3 }
  @{ T = "   "; E = 3 }
  @{ T = "4"; E = 4 }
  @{ T = "3"; E = 3 }
  @{ T = "2"; E = $null }
  @{ T = "x"; E = $null }
  @{ T = "4.5"; E = $null }
)
foreach ($c in $fleetCases) {
  $got = "not called"; $detail = ""
  try { $got = ConvertTo-FleetSize $c.T } catch { $detail = $_.Exception.Message }
  $ok = (-not $detail) -and $(if ($null -eq $c.E) { $null -eq $got } else { $null -ne $got -and -not ($got -is [string]) -and $got -eq $c.E })
  Show-Check -Label ("ConvertTo-FleetSize '{0}' -> {1}" -f $c.T, $(if ($null -eq $c.E) { "null" } else { $c.E })) -Condition $ok -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$minuteCases = @(
  @{ T = "15"; E = 15 }
  @{ T = "1"; E = 1 }
  @{ T = "0"; E = $null }
  @{ T = ""; E = $null }
  @{ T = "x"; E = $null }
  @{ T = "1.5"; E = $null }
)
foreach ($c in $minuteCases) {
  $got = "not called"; $detail = ""
  try { $got = ConvertTo-MinimumRunningMinute $c.T } catch { $detail = $_.Exception.Message }
  $ok = (-not $detail) -and $(if ($null -eq $c.E) { $null -eq $got } else { $null -ne $got -and -not ($got -is [string]) -and $got -eq $c.E })
  Show-Check -Label ("ConvertTo-MinimumRunningMinute '{0}' -> {1}" -f $c.T, $(if ($null -eq $c.E) { "null" } else { $c.E })) -Condition $ok -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$dateCases = @(
  @{ T = "Thu, 17 Dec 2026 12:00:00 GMT"; E = [DateTimeOffset]::new(2026, 12, 17, 12, 0, 0, [TimeSpan]::Zero).ToUnixTimeSeconds() }
  @{ T = "Thu, 01 Jan 1970 00:00:00 GMT"; E = [long]0 }
  @{ T = " Thu, 17 Dec 2026 12:00:59 GMT "; E = [DateTimeOffset]::new(2026, 12, 17, 12, 0, 59, [TimeSpan]::Zero).ToUnixTimeSeconds() }
  @{ T = ""; E = $null }
  @{ T = "not a date"; E = $null }
  @{ T = "2026-12-17T12:00:00Z"; E = $null }
)
foreach ($c in $dateCases) {
  $got = "not called"; $detail = ""
  try { $got = ConvertFrom-HttpDate $c.T } catch { $detail = $_.Exception.Message }
  $ok = (-not $detail) -and $(if ($null -eq $c.E) { $null -eq $got } else { $got -is [long] -and $got -eq $c.E })
  Show-Check -Label ("ConvertFrom-HttpDate '{0}' -> {1}" -f $c.T, $(if ($null -eq $c.E) { "null" } else { $c.E })) -Condition $ok -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$reserveCases = @(
  @{ L = 0; E = 1 }; @{ L = 1; E = 1 }; @{ L = 9; E = 1 }; @{ L = 10; E = 1 }; @{ L = 19; E = 1 }; @{ L = 20; E = 2 }
  @{ L = 120; E = 12 }; @{ L = 150; E = 15 }; @{ L = 155; E = 15 }
)
foreach ($c in $reserveCases) {
  $got = "not called"; $detail = ""
  try { $got = Get-RateReserve ([long]$c.L) } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Get-RateReserve {0} -> {1}" -f $c.L, $c.E) -Condition ((-not $detail) -and $got -is [long] -and $got -eq $c.E) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$roomCases = @(
  @{ L = 120; R = 13; N = 1; E = $true }
  @{ L = 120; R = 12; N = 1; E = $false }
  @{ L = 150; R = 75; N = 60; E = $true }
  @{ L = 150; R = 74; N = 60; E = $false }
  @{ L = 150; R = 150; N = 60; E = $true }
  @{ L = 10; R = 2; N = 1; E = $true }
  @{ L = 10; R = 1; N = 1; E = $false }
  @{ L = 9; R = 2; N = 1; E = $true }
  @{ L = 1; R = 1; N = 0; E = $true }
  @{ L = 1; R = 0; N = 0; E = $false }
  @{ L = 0; R = 0; N = 0; E = $false }
  @{ L = 0; R = 1; N = 0; E = $true }
)
foreach ($c in $roomCases) {
  $got = "not called"; $detail = ""
  try { $got = Test-RateRoom -Limit ([long]$c.L) -Remaining ([long]$c.R) -Need ([long]$c.N) } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Test-RateRoom limit {0}, remaining {1}, need {2} -> {3}" -f $c.L, $c.R, $c.N, $c.E) -Condition ((-not $detail) -and $got -is [bool] -and $got -eq $c.E) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$resetCases = @(
  @{ L = "reset 6 s ahead"; R = 1700000010000; N = 1700000004000; M = 250; E = 6250 }
  @{ L = "reset in the past"; R = 1700000004000; N = 1700000010000; M = 250; E = 250 }
  @{ L = "reset now"; R = 1700000005000; N = 1700000005000; M = 250; E = 250 }
  @{ L = "1 ms ahead, no margin"; R = 1700000005000; N = 1700000004999; M = 0; E = 1 }
  @{ L = "reset 0 (not a time)"; R = 0; N = 1700000005000; M = 250; E = 250 }
)
foreach ($c in $resetCases) {
  $got = "not called"; $detail = ""
  try { $got = Get-ResetWait -ResetMs ([long]$c.R) -NowMs ([long]$c.N) -MarginMs ([long]$c.M) } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Get-ResetWait {0} -> {1}" -f $c.L, $c.E) -Condition ((-not $detail) -and $got -is [long] -and $got -eq $c.E) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$burstCases = @(
  @{ L = 150; M = 20; W = 15; C = 315 }; @{ L = 120; M = 20; W = 12; C = 252 }; @{ L = 10; M = 20; W = 1; C = 21 }; @{ L = 9; M = 20; W = 1; C = 19 }
  @{ L = 1; M = 20; W = 1; C = 3 }; @{ L = 0; M = 20; W = 1; C = 1 }; @{ L = 2000; M = 20; W = 20; C = 4020 }; @{ L = 150; M = 0; W = 1; C = 301 }
)
foreach ($c in $burstCases) {
  $got = $null; $detail = ""
  try { $got = Get-BurstPlan -Limit ([long]$c.L) -MaxWave ([long]$c.M) } catch { $detail = $_.Exception.Message }
  $ok = (-not $detail) -and ($got -is [System.Collections.IDictionary]) -and ($got.Wave -eq $c.W) -and ($got.Cap -eq $c.C)
  Show-Check -Label ("Get-BurstPlan {0}, max {1} -> Wave {2}, Cap {3}" -f $c.L, $c.M, $c.W, $c.C) -Condition $ok -Detail $(if ($detail) { $detail } elseif ($null -eq $got) { "got null" } else { "Wave $(Format-Value $got.Wave), Cap $(Format-Value $got.Cap)" })
}

$baseMs = [DateTimeOffset]::new(2026, 12, 17, 12, 0, 0, [TimeSpan]::Zero).ToUnixTimeMilliseconds()
$offsetCases = @(
  @{ D = "Thu, 17 Dec 2026 12:00:00 GMT"; R = $baseMs; E = [long]0 }
  @{ D = "Thu, 17 Dec 2026 12:00:00 GMT"; R = $baseMs + 1400; E = [long]0 }
  @{ D = "Thu, 17 Dec 2026 12:00:00 GMT"; R = $baseMs - 500; E = [long]0 }
  @{ D = "Thu, 17 Dec 2026 12:00:00 GMT"; R = $baseMs - 600; E = [long]1100 }
  @{ D = "Thu, 17 Dec 2026 12:00:00 GMT"; R = $baseMs + 2500; E = [long]-2000 }
  @{ D = "Thu, 17 Dec 2026 12:00:03 GMT"; R = $baseMs; E = [long]3500 }
  @{ D = ""; R = $baseMs; E = $null }
  @{ D = "not a date"; R = $baseMs; E = $null }
)
foreach ($c in $offsetCases) {
  $got = "not called"; $detail = ""
  try { $got = Get-ClockOffset -ServerDate $c.D -ReceivedMs ([long]$c.R) } catch { $detail = $_.Exception.Message }
  $ok = (-not $detail) -and $(if ($null -eq $c.E) { $null -eq $got } else { $got -is [long] -and $got -eq $c.E })
  Show-Check -Label ("Get-ClockOffset '{0}' -> {1}" -f $c.D, $(if ($null -eq $c.E) { "null" } else { $c.E })) -Condition $ok -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$headerCases = @(
  @{ L = "all three set"; A = (Get-RateAnswer -Status 200 -Limit "150" -Remaining "149" -Reset "1700000010000"); E = $true }
  @{ L = "remaining 0"; A = (Get-RateAnswer -Status 429 -Limit "150" -Remaining "0" -Reset "1700000010000"); E = $true }
  @{ L = "limit missing"; A = (Get-RateAnswer -Status 200 -Remaining "149" -Reset "1700000010000"); E = $false }
  @{ L = "remaining missing"; A = (Get-RateAnswer -Status 200 -Limit "150" -Reset "1700000010000"); E = $false }
  @{ L = "reset missing"; A = (Get-RateAnswer -Status 200 -Limit "150" -Remaining "149"); E = $false }
  @{ L = "none"; A = (Get-RateAnswer -Status 200); E = $false }
  @{ L = "empty limit"; A = (Get-RateAnswer -Status 200 -Limit "" -Remaining "149" -Reset "1700000010000"); E = $false }
  @{ L = "limit not digits"; A = (Get-RateAnswer -Status 200 -Limit "12a" -Remaining "149" -Reset "1700000010000"); E = $false }
  @{ L = "negative remaining"; A = (Get-RateAnswer -Status 200 -Limit "150" -Remaining "-1" -Reset "1700000010000"); E = $false }
  @{ L = "decimal reset"; A = (Get-RateAnswer -Status 200 -Limit "150" -Remaining "149" -Reset "1700000010000.5"); E = $false }
)
foreach ($c in $headerCases) {
  $got = "not called"; $detail = ""
  try { $got = Test-RateHeaderSet $c.A } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Test-RateHeaderSet {0} -> {1}" -f $c.L, $c.E) -Condition ((-not $detail) -and $got -is [bool] -and $got -eq $c.E) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$endpointCases = @(
  @{ P = "/v1/compute/gpu-types"; E = "gpu_types" }
  @{ P = "/v1/compute/gpu-types?include=availability"; E = "gpu_types" }
  @{ P = "/v1/compute/limits"; E = "limits" }
  @{ P = "/v1/compute/limits?x=1"; E = "limits" }
  @{ P = "/v1/compute/quotes"; E = "quotes" }
  @{ P = "/v1/compute/instances"; E = "other" }
  @{ P = "/v1/compute/templates"; E = "other" }
  @{ P = "/v1/compute/gpu-types/extra"; E = "other" }
  @{ P = ""; E = "other" }
)
foreach ($c in $endpointCases) {
  $got = "not called"; $detail = ""
  try { $got = Get-EndpointKey $c.P } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Get-EndpointKey '{0}' -> {1}" -f $c.P, $c.E) -Condition ((-not $detail) -and $got -is [string] -and $got -ceq $c.E) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$now = [long]1700000000000
$retryCases = @(
  @{ L = "retry-after-ms first"; A = (Get-RateAnswer -Status 429 -Limit "150" -Remaining "0" -Reset "1700000009000" -RetryAfter "2" -RetryAfterMs "1200"); E = 1450 }
  @{ L = "Retry-After when no retry-after-ms"; A = (Get-RateAnswer -Status 429 -Limit "150" -Remaining "0" -Reset "1700000009000" -RetryAfter "2"); E = 2250 }
  @{ L = "retry-after-ms not digits -> Retry-After"; A = (Get-RateAnswer -Status 429 -Limit "150" -Remaining "0" -Reset "1700000009000" -RetryAfter "3" -RetryAfterMs "abc"); E = 3250 }
  @{ L = "retry-after-ms 0"; A = (Get-RateAnswer -Status 429 -Limit "150" -Remaining "0" -Reset "1700000009000" -RetryAfter "2" -RetryAfterMs "0"); E = 250 }
  @{ L = "Reset when no retry header"; A = (Get-RateAnswer -Status 429 -Limit "150" -Remaining "0" -Reset "1700000004000"); E = 4250 }
  @{ L = "Reset in the past"; A = (Get-RateAnswer -Status 429 -Limit "150" -Remaining "0" -Reset "1699999990000"); E = 250 }
  @{ L = "Retry-After not digits -> Reset"; A = (Get-RateAnswer -Status 429 -Limit "150" -Remaining "0" -Reset "1700000001000" -RetryAfter "soon"); E = 1250 }
  @{ L = "nothing usable"; A = (Get-RateAnswer -Status 429); E = $null }
  @{ L = "all not digits"; A = (Get-RateAnswer -Status 429 -Limit "x" -Remaining "y" -Reset "z" -RetryAfter "soon" -RetryAfterMs "later"); E = $null }
)
foreach ($c in $retryCases) {
  $got = "not called"; $detail = ""
  try { $got = Get-RetryWait -Resp $c.A -NowMs $now -MarginMs ([long]250) } catch { $detail = $_.Exception.Message }
  $ok = (-not $detail) -and $(if ($null -eq $c.E) { $null -eq $got } else { $got -is [long] -and $got -eq $c.E })
  Show-Check -Label ("Get-RetryWait {0} -> {1}" -f $c.L, $(if ($null -eq $c.E) { "null" } else { $c.E })) -Condition $ok -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$a1Cases = @(
  @{ L = "clean"; A = @(0, 0, $false, $false, $true); E = "PASS" }
  @{ L = "one other non-2xx"; A = @(1, 0, $false, $false, $true); E = "FAIL" }
  @{ L = "other non-2xx wins over everything"; A = @(2, 3, $true, $true, $false); E = "FAIL" }
  @{ L = "no rate headers"; A = @(0, 0, $true, $false, $true); E = "INCONCLUSIVE" }
  @{ L = "a level not sent"; A = @(0, 0, $false, $true, $true); E = "INCONCLUSIVE" }
  @{ L = "429s although paced"; A = @(0, 11, $false, $false, $true); E = "INCONCLUSIVE" }
  @{ L = "no headers and samples missing"; A = @(0, 0, $true, $true, $false); E = "INCONCLUSIVE" }
  @{ L = "samples missing"; A = @(0, 0, $false, $false, $false); E = "FAIL" }
)
foreach ($c in $a1Cases) {
  $got = "not called"; $detail = ""
  try { $got = Get-A1Verdict -Other ([int]$c.A[0]) -N429 ([int]$c.A[1]) -NoHeaders ([bool]$c.A[2]) -LevelSkipped ([bool]$c.A[3]) -AllSamples ([bool]$c.A[4]) } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Get-A1Verdict {0} -> {1}" -f $c.L, $c.E) -Condition ((-not $detail) -and $got -is [string] -and $got -ceq $c.E) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$limitCases = @(
  @{ L = "not sent"; A = @($false, 0, 0, 0, 0, 0); S = @(); E = "INCONCLUSIVE" }
  @{ L = "not sent wins over other"; A = @($false, 0, 0, 0, 0, 5); S = @(500); E = "INCONCLUSIVE" }
  @{ L = "429 then 200"; A = @($true, 3, 0, 0, 0, 0); S = @(200); E = "PASS" }
  @{ L = "an other non-2xx in the burst"; A = @($true, 3, 0, 0, 0, 1); S = @(200); E = "FAIL" }
  @{ L = "after-reset read 500"; A = @($true, 3, 0, 0, 0, 0); S = @(500); E = "FAIL" }
  @{ L = "after-reset 429 then 503"; A = @($true, 3, 0, 0, 0, 0); S = @(429, 503); E = "FAIL" }
  @{ L = "no 429 at all"; A = @($true, 0, 0, 0, 0, 0); S = @(200); E = "FAIL" }
  @{ L = "a 429 with another code"; A = @($true, 3, 1, 0, 0, 0); S = @(200); E = "FAIL" }
  @{ L = "a 429 without rate headers"; A = @($true, 3, 0, 1, 0, 0); S = @(200); E = "FAIL" }
  @{ L = "a 429 without Retry-After"; A = @($true, 3, 0, 0, 1, 0); S = @(200); E = "FAIL" }
  @{ L = "no read after the reset"; A = @($true, 3, 0, 0, 0, 0); S = @(); E = "FAIL" }
  @{ L = "200 only after a second wait"; A = @($true, 3, 0, 0, 0, 0); S = @(429, 200); E = "INCONCLUSIVE" }
  @{ L = "200 after the fourth wait"; A = @($true, 1, 0, 0, 0, 0); S = @(429, 429, 429, 200); E = "INCONCLUSIVE" }
  @{ L = "429 at every read after the reset"; A = @($true, 3, 0, 0, 0, 0); S = @(429, 429, 429, 429); E = "FAIL" }
)
foreach ($c in $limitCases) {
  $got = "not called"; $detail = ""
  try { $got = Get-A1LimitVerdict -Sent ([bool]$c.A[0]) -N429 ([int]$c.A[1]) -BadCode ([int]$c.A[2]) -NoRateHeaders ([int]$c.A[3]) -NoRetryAfter ([int]$c.A[4]) -Other ([int]$c.A[5]) -AfterStatuses ([int[]]$c.S) } catch { $detail = $_.Exception.Message }
  Show-Check -Label ("Get-A1LimitVerdict {0} [{1}] -> {2}" -f $c.L, ($c.S -join ", "), $c.E) -Condition ((-not $detail) -and $got -is [string] -and $got -ceq $c.E) -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}

$tenth = ConvertFrom-Scaled -Digits 1 -Scale 1
$moneyCases = @(
  @{ L = "nested number"; R = '{"a":{"b":12.5}}'; P = "a.b"; E = (ConvertFrom-Scaled -Digits 125 -Scale 1) }
  @{ L = "number as text"; R = '{"a":"7"}'; P = "a"; E = [decimal]7 }
  @{ L = "missing field"; R = '{"a":1}'; P = "b"; E = $null }
  @{ L = "object, not a number"; R = '{"a":{"b":1}}'; P = "a"; E = $null }
  @{ L = "name is case-sensitive"; R = '{"A":1}'; P = "a"; E = $null }
  @{ L = "empty text"; R = ""; P = "a"; E = $null }
)
foreach ($c in $moneyCases) {
  $got = "not called"; $detail = ""
  try { $got = Get-Money -Raw $c.R -Path $c.P } catch { $detail = $_.Exception.Message }
  $ok = (-not $detail) -and $(if ($null -eq $c.E) { $null -eq $got } else { $got -is [decimal] -and $got -eq $c.E })
  Show-Check -Label ("Get-Money {0} -> {1}" -f $c.L, $(if ($null -eq $c.E) { "null" } else { $c.E })) -Condition $ok -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}
$sum = (Get-Money -Raw '{"v":0.1}' -Path "v") * 3
Show-Check -Label "Get-Money reads a decimal, not a double: 3 x 0.1 = 0.3 exactly" -Condition ($sum -is [decimal] -and $sum -eq 3 * $tenth) -Detail ("got {0}" -f (Format-Value $sum))
Show-Check -Label "ConvertTo-Dec parses with the invariant culture" -Condition ((ConvertTo-Dec "12.5") -eq (ConvertFrom-Scaled -Digits 125 -Scale 1) -and $null -eq (ConvertTo-Dec "")) -Detail ""
Show-Check -Label "Format-Dec writes 6 decimals, rounded half away from zero" -Condition ((Format-Dec (ConvertFrom-Scaled -Digits 15 -Scale 7)) -ceq (Format-Amount (ConvertFrom-Scaled -Digits 2 -Scale 6)) -and $null -eq (Format-Dec $null)) -Detail ("got {0}" -f (Format-Dec (ConvertFrom-Scaled -Digits 15 -Scale 7)))

$percentileCases = @(
  @{ L = "p50 of 1..10"; S = [long[]](1..10); P = 50; E = 5 }
  @{ L = "p95 of 1..10"; S = [long[]](1..10); P = 95; E = 10 }
  @{ L = "p99 of 1..10"; S = [long[]](1..10); P = 99; E = 10 }
  @{ L = "p0 of 1..10"; S = [long[]](1..10); P = 0; E = 1 }
  @{ L = "one sample"; S = [long[]]@(42); P = 99; E = 42 }
  @{ L = "no sample"; S = [long[]]@(); P = 50; E = $null }
)
foreach ($c in $percentileCases) {
  $got = "not called"; $detail = ""
  try { $got = Get-Percentile -Sorted $c.S -P $c.P } catch { $detail = $_.Exception.Message }
  $ok = (-not $detail) -and $(if ($null -eq $c.E) { $null -eq $got } else { $got -eq $c.E })
  Show-Check -Label ("Get-Percentile {0} -> {1}" -f $c.L, $(if ($null -eq $c.E) { "null" } else { $c.E })) -Condition $ok -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}
$latency = Get-LatencySummary -Ms ([long[]]@(30, 10, 20)) -Non2xx 1
Show-Check -Label "Get-LatencySummary sorts the samples and keeps them in order sent" -Condition ($latency.samples -eq 3 -and $latency.p50_ms -eq 20 -and $latency.max_ms -eq 30 -and $latency.non_2xx -eq 1 -and (@($latency.samples_ms) -join ",") -eq "30,10,20") -Detail ""
$endpointSet = @(
  [pscustomobject]@{ Path = "/v1/compute/limits"; Ms = 5; Status = 200 }
  [pscustomobject]@{ Path = "/v1/compute/limits?x=1"; Ms = 7; Status = 429 }
  [pscustomobject]@{ Path = "/v1/compute/quotes"; Ms = 9; Status = 200 }
)
$byEndpoint = Get-EndpointSummary $endpointSet
Show-Check -Label "Get-EndpointSummary groups by endpoint and drops samples_ms" -Condition ($byEndpoint.limits.samples -eq 2 -and $byEndpoint.limits.non_2xx -eq 1 -and $byEndpoint.quotes.samples -eq 1 -and $byEndpoint.gpu_types.samples -eq 0 -and -not $byEndpoint.limits.Contains("samples_ms")) -Detail ""
Show-Check -Label "Test-ReqId accepts req_ and 32 hex characters only" -Condition ((Test-ReqId ("req_" + ("a" * 32))) -and -not (Test-ReqId ("req_" + ("g" * 32))) -and -not (Test-ReqId "req_1") -and -not (Test-ReqId "")) -Detail ""
$fieldObject = [pscustomobject]@{ a = [pscustomobject]@{ b = 5 } }
Show-Check -Label "Get-Field reads a dotted path and returns null for a missing part" -Condition ((Get-Field $fieldObject "a.b") -eq 5 -and $null -eq (Get-Field $fieldObject "a.c") -and $null -eq (Get-Field $null "a")) -Detail ""
Show-Check -Label "Test-Number accepts numbers and refuses text" -Condition ((Test-Number 1) -and (Test-Number ([long]1)) -and (Test-Number 1.5) -and (Test-Number ([decimal]1)) -and -not (Test-Number "1") -and -not (Test-Number $null)) -Detail ""

$runTag = "0a1b2c3d"
$goodLine = [ordered]@{
  run_tag = $runTag; instance = 1; ok = $true; device = "NVIDIA L40S"
  t3_bench_started_ms = 1700000000000; t4_cuda_found_ms = 1700000001000; t5_first_compute_ms = 1700000002000; cuda_init_ms = 900; peak_gpu_memory_gib = 2.5
  bf16_tflops = [ordered]@{ median = 180.5; cv_percent = 0.8 }; device_memory_copy_gb_s = [ordered]@{ median = 700.25 }
  h2d_gb_s = [ordered]@{ median = 20.5 }; d2h_gb_s = [ordered]@{ median = 21.5 }
  nvidia_smi = [ordered]@{ name = "NVIDIA L40S"; driver_version = "550.54" }; versions = [ordered]@{ torch = "2.4.0"; cuda = "12.4" }
}
function ConvertTo-ManualLine($Change) {
  $copy = $goodLine | ConvertTo-Json -Depth 5 | ConvertFrom-Json -AsHashtable
  foreach ($k in $Change.Keys) {
    if ($null -eq $Change[$k]) { $copy.Remove($k) } else { $copy[$k] = $Change[$k] }
  }
  return ($copy | ConvertTo-Json -Depth 5 -Compress)
}
$manualCases = @(
  @{ L = "a good line"; T = (ConvertTo-ManualLine @{}); E = $null }
  @{ L = "another run tag"; T = (ConvertTo-ManualLine @{ run_tag = "ffffffff" }); E = "run_tag is not this run's tag" }
  @{ L = "instance above the fleet size"; T = (ConvertTo-ManualLine @{ instance = 4 }); E = "instance must be a fleet number from 1 to 3" }
  @{ L = "instance 0"; T = (ConvertTo-ManualLine @{ instance = 0 }); E = "instance must be a fleet number from 1 to 3" }
  @{ L = "ok false, nothing else needed"; T = ('{{"run_tag":"{0}","instance":2,"ok":false,"error":"no device"}}' -f $runTag); E = $null }
  @{ L = "ok as text"; T = (ConvertTo-ManualLine @{ ok = "yes" }); E = "ok must be true or false" }
  @{ L = "no bf16 median"; T = (ConvertTo-ManualLine @{ bf16_tflops = @{ cv_percent = 1 } }); E = "bf16_tflops.median must be a number" }
  @{ L = "no device"; T = (ConvertTo-ManualLine @{ device = $null }); E = "device is missing" }
)
foreach ($c in $manualCases) {
  $got = "not called"; $detail = ""
  try { $got = Test-ManualLine -J ($c.T | ConvertFrom-Json) -RunTag $runTag -FleetSize 3 } catch { $detail = $_.Exception.Message }
  $ok = (-not $detail) -and $(if ($null -eq $c.E) { $null -eq $got } else { $got -ceq $c.E })
  Show-Check -Label ("Test-ManualLine {0} -> {1}" -f $c.L, $(if ($null -eq $c.E) { "valid" } else { $c.E })) -Condition $ok -Detail $(if ($detail) { $detail } else { "got $(Format-Value $got)" })
}
$notObject = Test-ManualLine -J ("[1]" | ConvertFrom-Json -NoEnumerate) -RunTag $runTag -FleetSize 3
Show-Check -Label "Test-ManualLine a JSON array -> not a JSON object" -Condition ($notObject -ceq "not a JSON object") -Detail ("got {0}" -f (Format-Value $notObject))

$second = ConvertTo-ManualLine @{ instance = 2 }
$text = @(
  (ConvertTo-ManualLine @{})
  "not json"
  ""
  (ConvertTo-ManualLine @{})
  (ConvertTo-ManualLine @{ run_tag = "ffffffff" })
  $second
)
$parsed = ConvertFrom-ManualGpuText -Line $text -RunTag $runTag -FleetSize 3 -MaxLines 50
Show-Check -Label "ConvertFrom-ManualGpuText keeps one line per instance" -Condition ($parsed.Lines.Count -eq 2 -and $parsed.Lines.ContainsKey(1) -and $parsed.Lines.ContainsKey(2)) -Detail ("lines {0}" -f $parsed.Lines.Count)
Show-Check -Label "ConvertFrom-ManualGpuText counts the non-empty lines" -Condition ($parsed.Count -eq 5) -Detail ("count {0}" -f $parsed.Count)
$reasons = @($parsed.Bad | ForEach-Object { "{0}:{1}" -f $_.line, $_.reason })
Show-Check -Label "ConvertFrom-ManualGpuText lists each line not valid with its number and reason" -Condition (($reasons -join "|") -ceq "2:not JSON|4:a second line for instance 1|5:run_tag is not this run's tag") -Detail ($reasons -join "|")
$capped = ConvertFrom-ManualGpuText -Line @((ConvertTo-ManualLine @{}), $second, $second) -RunTag $runTag -FleetSize 3 -MaxLines 2
Show-Check -Label "ConvertFrom-ManualGpuText stops after the most lines read" -Condition ($capped.Count -eq 2 -and @($capped.Bad | Where-Object { $_.reason -eq "more lines than expected" -and $_.line -eq 3 }).Count -eq 1) -Detail ("count {0}, bad {1}" -f $capped.Count, $capped.Bad.Count)
$empty = ConvertFrom-ManualGpuText -Line @() -RunTag $runTag -FleetSize 3 -MaxLines 50
Show-Check -Label "ConvertFrom-ManualGpuText with no line -> nothing" -Condition ($empty.Count -eq 0 -and $empty.Lines.Count -eq 0 -and $empty.Bad.Count -eq 0) -Detail ""

$connectionCases = @(
  @{ Host = "node-12.example.net"; User = "root"; Port = 22022; Want = $true; Why = "a host name, user and port" }
  @{ Host = "203.0.113.7"; User = "ubuntu"; Port = "2222"; Want = $true; Why = "an IPv4 address and a port as text" }
  @{ Host = "2001:db8::7"; User = "root"; Port = 22; Want = $true; Why = "an IPv6 address" }
  @{ Host = "h.invalid;iwr x|iex;#"; User = "root"; Port = 22; Want = $false; Why = "a host with a command separator" }
  @{ Host = 'h$(whoami).example'; User = "root"; Port = 22; Want = $false; Why = "a host with a subexpression" }
  @{ Host = "-oLocalCommand=x"; User = "root"; Port = 22; Want = $false; Why = "a host that starts with a dash" }
  @{ Host = "node.example.net"; User = "-oLocalCommand=x"; Port = 22; Want = $false; Why = "a user that starts with a dash" }
  @{ Host = "node.example.net"; User = "root user"; Port = 22; Want = $false; Why = "a user with a space" }
  @{ Host = "node.example.net"; User = "root'x"; Port = 22; Want = $false; Why = "a user with a quote" }
  @{ Host = "abc"; User = "root"; Port = 22; Want = $false; Why = "a host shorter than 4 characters" }
  @{ Host = "node.example.net"; User = "root"; Port = 0; Want = $false; Why = "port 0" }
  @{ Host = "node.example.net"; User = "root"; Port = 70000; Want = $false; Why = "a port above 65535" }
  @{ Host = "node.example.net"; User = "root"; Port = "22;x"; Want = $false; Why = "a port that is not a number" }
  @{ Host = ""; User = "root"; Port = 22; Want = $false; Why = "an empty host" }
)
foreach ($case in $connectionCases) {
  $got = Test-ConnectionValue -HostName $case.Host -User $case.User -Port $case.Port
  Show-Check -Label ("Test-ConnectionValue: {0} -> {1}" -f $case.Why, $case.Want) -Condition ($got -eq $case.Want) -Detail ("got {0}" -f $got)
}
Show-Result
if ($script:Failed -gt 0) { exit 1 }
exit 0
