$Inv = [Globalization.CultureInfo]::InvariantCulture
$MicroUnit = [decimal]::new(1, 0, 0, $false, 6)

function ConvertTo-Dec([string]$Value) {
  if ([string]::IsNullOrEmpty($Value)) { return $null }
  return [decimal]::Parse($Value, [Globalization.NumberStyles]::Float, $Inv)
}

function Format-Dec($Value) {
  if ($null -eq $Value) { return $null }
  return ([math]::Round([decimal]$Value, 6, [MidpointRounding]::AwayFromZero)).ToString("F6", $Inv)
}

function Get-Money([string]$Raw, [string]$Path) {
  if ([string]::IsNullOrEmpty($Raw)) { return $null }
  $doc = [System.Text.Json.JsonDocument]::Parse($Raw)
  try {
    $el = $doc.RootElement
    foreach ($part in $Path.Split(".")) {
      if ($el.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $null }
      $found = $false
      foreach ($prop in $el.EnumerateObject()) {
        if ($prop.Name -ceq $part) { $el = $prop.Value; $found = $true; break }
      }
      if (-not $found) { return $null }
    }
    if ($el.ValueKind -eq [System.Text.Json.JsonValueKind]::Number) { return $el.GetDecimal() }
    if ($el.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { return [decimal]::Parse($el.GetString(), [Globalization.NumberStyles]::Float, $Inv) }
    return $null
  } finally { $doc.Dispose() }
}

function Get-Field($Obj, [string]$Path) {
  $cur = $Obj
  foreach ($part in $Path.Split(".")) {
    if ($null -eq $cur) { return $null }
    $prop = $cur.PSObject.Properties[$part]
    if (-not $prop) { return $null }
    $cur = $prop.Value
  }
  return $cur
}

function Test-Number($Value) { return ($Value -is [long] -or $Value -is [int] -or $Value -is [double] -or $Value -is [decimal]) }

function Test-ReqId([string]$Id) { return ($Id -match '^req_[0-9a-f]{32}$') }

function Test-ConnectionValue([string]$HostName, [string]$User, $Port) {
  $portNumber = $Port -as [int]
  if ($null -eq $portNumber -or [string]$portNumber -ne [string]$Port -or $portNumber -lt 1 -or $portNumber -gt 65535) { return $false }
  if ($User -cnotmatch '^[a-z_][a-z0-9_-]{0,31}$') { return $false }
  if ($HostName.Length -lt 4 -or $HostName.Length -gt 253) { return $false }
  return ($HostName -cmatch '^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$' -or $HostName -cmatch '^[0-9A-Fa-f]*:[0-9A-Fa-f:]*$')
}

function Get-Percentile([long[]]$Sorted, [double]$P) {
  if ($Sorted.Count -eq 0) { return $null }
  $idx = [int][math]::Ceiling($P / 100 * $Sorted.Count) - 1
  return $Sorted[[math]::Max(0, [math]::Min($Sorted.Count - 1, $idx))]
}

function Get-LatencySummary([long[]]$Ms, [int]$Non2xx) {
  $sorted = [long[]]@($Ms | Sort-Object)
  return [ordered]@{
    samples = $sorted.Count; p50_ms = (Get-Percentile $sorted 50); p95_ms = (Get-Percentile $sorted 95); p99_ms = (Get-Percentile $sorted 99)
    max_ms = $(if ($sorted.Count -gt 0) { $sorted[-1] } else { $null }); non_2xx = $Non2xx; samples_ms = @($Ms)
  }
}

function Get-EndpointKey([string]$Path) {
  switch (($Path -split '\?')[0]) {
    "/v1/compute/gpu-types" { return "gpu_types" }
    "/v1/compute/limits" { return "limits" }
    "/v1/compute/quotes" { return "quotes" }
    default { return "other" }
  }
}

function Get-EndpointSummary($Resps) {
  $out = [ordered]@{}
  foreach ($ep in "gpu_types", "limits", "quotes") {
    $set = @($Resps | Where-Object { (Get-EndpointKey ([string]$_.Path)) -eq $ep })
    $ms = [long[]]@($set | ForEach-Object { [long]$_.Ms })
    $bad = @($set | Where-Object { $_.Status -lt 200 -or $_.Status -gt 299 }).Count
    $sum = Get-LatencySummary $ms $bad
    $sum.Remove("samples_ms")
    $out[$ep] = $sum
  }
  return $out
}

function Test-ReadOnlyAnswer($Resp) { return ($null -ne $Resp -and $Resp.Status -eq 403 -and $Resp.Code -eq "compute_scope_insufficient") }

function Test-SameRefusal($Real, $Unknown) {
  if ($null -eq $Real -or $null -eq $Unknown) { return $false }
  if ($Real.Status -ne $Unknown.Status -or [string]$Real.Code -ne [string]$Unknown.Code) { return $false }
  return (($Real.Status -eq 404 -and $Real.Code -eq "not_found") -or ($Real.Status -eq 403 -and $Real.Code -eq "compute_scope_insufficient"))
}

function Test-E2StopAnswer($Resp) {
  if ($null -eq $Resp) { return $false }
  return ($Resp.Status -eq 200 -or ($Resp.Status -eq 409 -and $Resp.Code -eq "invalid_instance_state"))
}

function Get-CeilMicro([decimal]$Value) { return ([math]::Ceiling($Value * 1000000) / 1000000) }

function Get-LookAheadAmount([decimal]$HourAmount, [int]$Minutes) {
  $h = [math]::Round($HourAmount, 6, [MidpointRounding]::AwayFromZero)
  return @{ One = (Get-CeilMicro ($h * $Minutes / 60)); Two = (Get-CeilMicro (2 * $h * $Minutes / 60)) }
}

function Test-RunwayWindow([decimal]$CapLeft, [decimal]$One, [decimal]$Two) { return ($CapLeft -ge $One -and $CapLeft -lt $Two) }

function Get-CapStopBound([decimal]$Rate, $LongestS, $LastS) {
  if ($null -eq $LongestS -or $null -eq $LastS) { return $null }
  return ($Rate / 3600 * ([long]$LongestS + [long]$LastS + 2) + 2 * $MicroUnit)
}

function Measure-ChargeLine($Line, [decimal]$Rate) {
  $amount = ConvertTo-Dec ([string]$Line.amount_dzd)
  $perSecond = $Rate / 3600
  $ms = $null
  $p = $Line.PSObject.Properties["duration_ms"]
  if ($p -and (Test-Number $p.Value)) { $ms = [long]$p.Value }
  if ($null -ne $ms) {
    $expected = $Rate * $ms / 3600000; $tol = $MicroUnit; $basis = "ms"
  } else {
    $expected = $Rate * [long]$Line.seconds / 3600; $tol = $perSecond + $MicroUnit; $basis = "seconds"
  }
  $dev = $amount - $expected
  $diffS = if ($perSecond -gt 0) { [math]::Round($dev / $perSecond, 3) } else { $null }
  return @{ Amount = $amount; Expected = $expected; Deviation = $dev; Tolerance = $tol; Basis = $basis; DiffSeconds = $diffS; Ok = ([math]::Abs($dev) -le $tol) }
}

function ConvertTo-FleetSize([string]$Text) {
  $t = ([string]$Text).Trim()
  if ($t -eq "") { return 3 }
  if ($t -notmatch '^\d{1,3}$' -or [int]$t -lt 3) { return $null }
  return [int]$t
}

function ConvertTo-MinimumRunningMinute([string]$Text) {
  $t = ([string]$Text).Trim()
  if ($t -notmatch '^\d{1,5}$' -or [int]$t -lt 1) { return $null }
  return [int]$t
}

function ConvertFrom-HttpDate([string]$Text) {
  if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
  $dto = [DateTimeOffset]::MinValue
  $ok = [DateTimeOffset]::TryParseExact($Text.Trim(), "r", $Inv, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dto)
  if (-not $ok) { return $null }
  return [long]$dto.ToUnixTimeSeconds()
}

function Get-ClockOffset([string]$ServerDate, [long]$ReceivedMs) {
  $serverSeconds = ConvertFrom-HttpDate $ServerDate
  if ($null -eq $serverSeconds) { return $null }
  $off = [long]($serverSeconds * 1000 + 500 - $ReceivedMs)
  if ([math]::Abs($off) -le 1000) { return [long]0 }
  return $off
}

function Get-RateReserve([long]$Limit) { return [long][math]::Max(1, [math]::Floor($Limit / 10)) }

function Test-RateRoom([long]$Limit, [long]$Remaining, [long]$Need) { return ($Remaining -ge ($Need + (Get-RateReserve $Limit))) }

function Get-ResetWait([long]$ResetMs, [long]$NowMs, [long]$MarginMs) { return [long]([math]::Max([long]0, [long]($ResetMs - $NowMs)) + $MarginMs) }

function Get-BurstPlan([long]$Limit, [long]$MaxWave) {
  $wave = [long][math]::Max([long]1, [math]::Min([long](Get-RateReserve $Limit), [long]$MaxWave))
  return @{ Wave = $wave; Cap = 2 * $Limit + $wave }
}

function Test-RateHeaderSet($Resp) {
  if ($null -eq $Resp) { return $false }
  return ([string]$Resp.RateLimit -match '^\d+$' -and [string]$Resp.RateRemaining -match '^\d+$' -and [string]$Resp.RateReset -match '^\d+$')
}

function Get-RetryWait($Resp, [long]$NowMs, [long]$MarginMs) {
  if ($null -eq $Resp) { return $null }
  if ([string]$Resp.RetryAfterMs -match '^\d+$') { return [long]([long]$Resp.RetryAfterMs + $MarginMs) }
  if ([string]$Resp.RetryAfter -match '^\d+$') { return [long]([long]$Resp.RetryAfter * 1000 + $MarginMs) }
  if ([string]$Resp.RateReset -match '^\d+$') { return (Get-ResetWait -ResetMs ([long]$Resp.RateReset) -NowMs $NowMs -MarginMs $MarginMs) }
  return $null
}

function Get-A1Verdict([int]$Other, [int]$N429, [bool]$NoHeaders, [bool]$LevelSkipped, [bool]$AllSamples) {
  if ($Other -gt 0) { return "FAIL" }
  if ($NoHeaders -or $LevelSkipped -or $N429 -gt 0) { return "INCONCLUSIVE" }
  if ($AllSamples) { return "PASS" }
  return "FAIL"
}

function Get-A1LimitVerdict([bool]$Sent, [int]$N429, [int]$BadCode, [int]$NoRateHeaders, [int]$NoRetryAfter, [int]$Other, [int[]]$AfterStatuses) {
  if (-not $Sent) { return "INCONCLUSIVE" }
  if ($Other -gt 0) { return "FAIL" }
  $after = @($AfterStatuses)
  if (@($after | Where-Object { $_ -ne 200 -and $_ -ne 429 }).Count -gt 0) { return "FAIL" }
  if ($N429 -eq 0) { return "FAIL" }
  if ($BadCode -gt 0 -or $NoRateHeaders -gt 0 -or $NoRetryAfter -gt 0) { return "FAIL" }
  if ($after.Count -eq 0) { return "FAIL" }
  if ($after[0] -eq 200) { return "PASS" }
  if ($after -contains 200) { return "INCONCLUSIVE" }
  return "FAIL"
}

function ConvertTo-GpuToken([string]$Name) {
  if ([string]::IsNullOrWhiteSpace($Name)) { return @() }
  $t = [regex]::Replace($Name.ToLowerInvariant(), '[-_/(),]', ' ')
  $raw = @($t -split '\s+' | Where-Object { $_ -ne "" })
  $out = [System.Collections.Generic.List[string]]::new()
  for ($i = 0; $i -lt $raw.Count; $i++) {
    $w = $raw[$i]
    if ($w -in "nvidia", "geforce") { continue }
    if ($w -match '^\d+(gb|g)$' -or $w -match '^(hbm|gddr)\w*$') { continue }
    if ($w -eq "gb") { if ($out.Count -gt 0 -and $out[$out.Count - 1] -match '^\d+$') { $out.RemoveAt($out.Count - 1) }; continue }
    $out.Add($w)
  }
  return @($out)
}

function Test-GpuTokenAgree([string]$A, [string]$B) {
  if ($A -eq $B) { return $true }
  if ($A.Length -gt $B.Length) { $long = $A; $short = $B } else { $long = $B; $short = $A }
  return ($short.Length -gt 0 -and $short -notmatch '\d' -and $long.StartsWith($short) -and $long.Substring($short.Length) -match '^\d+$')
}

function Test-GpuMatch([string]$Device, [string]$TypeName) {
  $d = @(ConvertTo-GpuToken $Device); $n = @(ConvertTo-GpuToken $TypeName)
  if ($d.Count -eq 0 -or $n.Count -eq 0) { return $false }
  $j = 0; $digit = $false
  foreach ($tok in $n) {
    $hit = $false
    for ($k = $j; $k -lt $d.Count; $k++) {
      if (Test-GpuTokenAgree $tok $d[$k]) { $hit = $true; $j = $k + 1; break }
    }
    if (-not $hit) {
      if ($tok -match '^sxm\d*$') { continue }
      return $false
    }
    if ($tok -match '\d') { $digit = $true }
  }
  return $digit
}

function Test-ManualLine($J, [string]$RunTag, [int]$FleetSize) {
  if ($J -isnot [System.Management.Automation.PSCustomObject]) { return "not a JSON object" }
  if ([string](Get-Field $J "run_tag") -ne $RunTag) { return "run_tag is not this run's tag" }
  $inst = [string](Get-Field $J "instance")
  if ($inst -notmatch '^[1-9]\d{0,2}$' -or [int]$inst -gt $FleetSize) { return "instance must be a fleet number from 1 to $FleetSize" }
  $ok = Get-Field $J "ok"
  if ($ok -isnot [bool]) { return "ok must be true or false" }
  if (-not $ok) { return $null }
  foreach ($p in "t3_bench_started_ms", "t4_cuda_found_ms", "t5_first_compute_ms", "cuda_init_ms", "peak_gpu_memory_gib", "bf16_tflops.median", "bf16_tflops.cv_percent", "device_memory_copy_gb_s.median", "h2d_gb_s.median", "d2h_gb_s.median") {
    if (-not (Test-Number (Get-Field $J $p))) { return "$p must be a number" }
  }
  foreach ($p in "device", "nvidia_smi.name", "nvidia_smi.driver_version", "versions.torch", "versions.cuda") {
    if ([string]::IsNullOrWhiteSpace([string](Get-Field $J $p))) { return "$p is missing" }
  }
  return $null
}

function ConvertFrom-ManualGpuText([string[]]$Line, [string]$RunTag, [int]$FleetSize, [int]$MaxLines) {
  $res = @{ Lines = @{}; Bad = [System.Collections.Generic.List[object]]::new(); Count = 0 }
  $no = 0
  foreach ($rawLine in @($Line)) {
    $no++
    $text = ([string]$rawLine).Trim().TrimStart([char]0xFEFF)
    if ($text -eq "") { continue }
    if ($no -gt $MaxLines) { $res.Bad.Add([ordered]@{ line = $no; reason = "more lines than expected" }); break }
    $res.Count++
    $j = $null
    try { $j = $text | ConvertFrom-Json -Depth 20 } catch { $res.Bad.Add([ordered]@{ line = $no; reason = "not JSON" }); continue }
    $reason = Test-ManualLine -J $j -RunTag $RunTag -FleetSize $FleetSize
    if ($reason) { $res.Bad.Add([ordered]@{ line = $no; reason = $reason }); continue }
    $n = [int]$j.instance
    if ($res.Lines.ContainsKey($n)) { $res.Bad.Add([ordered]@{ line = $no; reason = "a second line for instance $n" }); continue }
    $res.Lines[$n] = $j
  }
  return $res
}
