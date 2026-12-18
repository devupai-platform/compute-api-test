$KeyAccount = @{
  "fleet" = "main"; "limit-test" = "main"; "read-only" = "main"; "instances-read-only" = "main"; "switched-off" = "main"
  "second-account" = "second"; "model" = "model"
}

$Handler = [System.Net.Http.SocketsHttpHandler]::new()
$Handler.UseCookies = $false
$Handler.AllowAutoRedirect = $false
$Http = [System.Net.Http.HttpClient]::new($Handler)

function Send-Http {
  param($Client, [string]$Base, [string]$Method, [string]$Path, [string]$Auth, [string]$BodyText, [hashtable]$Headers, [int]$CancelAfterMs = 0)
  $sentAt = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $out = [ordered]@{
    Status = 0; Json = $null; Raw = $null; Code = $null; RequestId = $null; Replayed = $null
    RateLimit = $null; RateRemaining = $null; RateReset = $null; RetryAfter = $null; RetryAfterMs = $null
    Acao = $null; Allow = $null; ServerDate = $null; Ms = 0; SentAtMs = $sentAt; Transport = $null; Method = $Method; Path = $Path
  }
  $msg = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), $Base + $Path)
  $cts = $null
  try {
    if ($Auth) { [void]$msg.Headers.TryAddWithoutValidation("Authorization", "Bearer $Auth") }
    if ($Headers) { foreach ($k in $Headers.Keys) { [void]$msg.Headers.TryAddWithoutValidation([string]$k, [string]$Headers[$k]) } }
    if ($PSBoundParameters.ContainsKey("BodyText") -and $null -ne $BodyText) {
      $msg.Content = [System.Net.Http.StringContent]::new($BodyText, [Text.Encoding]::UTF8, "application/json")
    }
    if ($CancelAfterMs -gt 0) {
      $cts = [System.Threading.CancellationTokenSource]::new($CancelAfterMs)
      $resp = $Client.SendAsync($msg, $cts.Token).GetAwaiter().GetResult()
    } else {
      $resp = $Client.SendAsync($msg).GetAwaiter().GetResult()
    }
    try {
      $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
      $out.Status = [int]$resp.StatusCode
      $out.Raw = $text
      $names = @{
        RequestId = "x-request-id"; Replayed = "Idempotent-Replayed"; RateLimit = "X-RateLimit-Limit"
        RateRemaining = "X-RateLimit-Remaining"; RateReset = "X-RateLimit-Reset"; RetryAfter = "Retry-After"
        RetryAfterMs = "retry-after-ms"; Acao = "Access-Control-Allow-Origin"; Allow = "Allow"; ServerDate = "Date"
      }
      foreach ($field in $names.Keys) {
        $vals = $null
        if ($resp.Headers.TryGetValues($names[$field], [ref]$vals)) { $out[$field] = ($vals -join ",") }
        elseif ($resp.Content.Headers.TryGetValues($names[$field], [ref]$vals)) { $out[$field] = ($vals -join ",") }
      }
      if ($text) {
        try { $out.Json = $text | ConvertFrom-Json -Depth 64 } catch { $out.Transport = "body_not_json" }
      }
      if ($out.Json -and $out.Json.PSObject.Properties["error"] -and $out.Json.error) { $out.Code = [string]$out.Json.error.code }
    } finally { $resp.Dispose() }
  } catch {
    $out.Transport = $_.Exception.GetType().Name
    if ($_.Exception.InnerException) { $out.Transport = $_.Exception.InnerException.GetType().Name }
  } finally {
    $msg.Dispose()
    if ($cts) { $cts.Dispose() }
    $out.Ms = $sw.ElapsedMilliseconds
  }
  return [pscustomobject]$out
}

$SendHttpText = ${function:Send-Http}.ToString()

function Get-RateClass([string]$Method, [string]$Path) {
  $p = ($Path -split '\?')[0]
  if (-not $p.StartsWith("/v1/compute/")) { return "other" }
  $leaf = $p.Substring("/v1/compute/".Length)
  if ($leaf -match '^instances/([^/]+)/(charges|load)$' -or $leaf -eq 'usage') { return "usage" }
  if ($leaf -match '^instances/[^/]+/credentials$') { return "credential" }
  if ($leaf -match '^instances/[^/]+/start$') { return "start" }
  if ($leaf -match '^instances/[^/]+/stop$') { return "action" }
  if ($leaf -match '^instances/([^/]+)$') { if ($Method -eq "DELETE") { return "action" } else { return "poll:" + $Matches[1] } }
  if ($leaf -match '^(instances|volumes)$' -and $Method -eq "POST") { return "start" }
  if ($leaf -match '^volumes/[^/]+$' -and $Method -eq "DELETE") { return "action" }
  return "read"
}

function Register-RateState([string]$Acct, [string]$Class, $Resp) {
  if (-not (Test-RateHeaderSet $Resp)) { return }
  if ($Class -eq "start" -and $Resp.Path -match '/instances$' -and ($Resp.Replayed -eq "true" -or $Resp.Status -in 409, 422)) { $Class = "read" }
  $S.RateState["$Acct|$Class"] = @{ Limit = [long]$Resp.RateLimit; Remaining = [long]$Resp.RateRemaining; ResetMs = [long]$Resp.RateReset; OffsetMs = (Get-ClockOffset ([string]$Resp.ServerDate) ([long]$Resp.SentAtMs + [long]$Resp.Ms)) }
}

function Register-RateStateFromSet([string]$Acct, $Resps) {
  $with = @($Resps | Where-Object { Test-RateHeaderSet $_ })
  if ($with.Count -eq 0) { return }
  $maxReset = ($with | ForEach-Object { [long]$_.RateReset } | Measure-Object -Maximum).Maximum
  $pick = @($with | Where-Object { [long]$_.RateReset -eq $maxReset } | Sort-Object { [long]$_.RateRemaining })[0]
  Register-RateState -Acct $Acct -Class "read" -Resp $pick
}

function Wait-RateRoom([string]$Class, [int]$Need = 1, [string]$Acct = "main") {
  $st = $S.RateState["$Acct|$Class"]
  if (-not $st) { return }
  $now = Get-EpochMillisecond
  if ($st.ResetMs -le $now) { return }
  if (Test-RateRoom -Limit $st.Limit -Remaining $st.Remaining -Need $Need) { return }
  $wait = [int]([math]::Min([long][int]::MaxValue, [long]($st.ResetMs - $now + $Mech.RateMarginMs)))
  Start-Sleep -Milliseconds $wait
  $S.RateState.Remove("$Acct|$Class")
}

function Get-RetryDelay($Resp) {
  if ([string]$Resp.RetryAfterMs -match '^\d{1,9}$') { return [int]$Resp.RetryAfterMs }
  if ([string]$Resp.RetryAfter -match '^\d{1,6}$') { return [int]([long]$Resp.RetryAfter * 1000) }
  $retryAt = ConvertFrom-HttpDate ([string]$Resp.RetryAfter)
  if ($null -ne $retryAt) { return [int][math]::Min([long]600000, [math]::Max([long]0, $retryAt * 1000 - (Get-EpochMillisecond))) }
  return [int]$Mech.MinPollMs
}

function Get-PollDelay($Resp) {
  $d = [long]$Mech.MinPollMs
  if ($Resp -and $Resp.RateRemaining -and $Resp.RateReset) {
    $window = [math]::Max([long]0, [long]([long]$Resp.RateReset - (Get-EpochMillisecond)))
    $d = [math]::Max($d, [long][math]::Ceiling($window / [math]::Max([long]1, [long]$Resp.RateRemaining)))
  }
  if ($Resp -and $Resp.Status -eq 429) { $d = [math]::Max($d, [long](Get-RetryDelay $Resp)) }
  return [int]$d
}

function Invoke-Api {
  param([string]$Who, [string]$Method, [string]$Path, [string]$BodyText = $null, [hashtable]$Headers = $null, [int]$CancelAfterMs = 0)
  $class = Get-RateClass $Method $Path
  $acct = if ($Who) { $KeyAccount[$Who] } else { "none" }
  Wait-RateRoom -Class $class -Need 1 -Acct $acct
  $auth = if ($Who) { ConvertFrom-Secure $Keys[$Who] } else { $null }
  try {
    if ($PSBoundParameters.ContainsKey("BodyText")) { $resp = Send-Http -Client $Http -Base $ApiBase -Method $Method -Path $Path -Auth $auth -BodyText $BodyText -Headers $Headers -CancelAfterMs $CancelAfterMs }
    else { $resp = Send-Http -Client $Http -Base $ApiBase -Method $Method -Path $Path -Auth $auth -Headers $Headers -CancelAfterMs $CancelAfterMs }
  } finally { $auth = $null }
  Register-RateState -Acct $acct -Class $class -Resp $resp
  return $resp
}

function Invoke-ParallelApi([string]$Who, [object[]]$Requests) {
  $plain = ConvertFrom-Secure $Keys[$Who]
  $goAt = (Get-EpochMillisecond) + $Mech.ParallelGoDelayMs
  $client = $Http; $base = $ApiBase; $fn = $SendHttpText
  try {
    $out = @($Requests | ForEach-Object -ThrottleLimit ([math]::Max(1, $Requests.Count)) -Parallel {
        ${function:Send-Http} = $using:fn
        $q = $_
        $wait = [long]$using:goAt - [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]$wait) }
        if ($null -ne $q.BodyText) {
          $resp = Send-Http -Client $using:client -Base $using:base -Method $q.Method -Path $q.Path -Auth $using:plain -BodyText $q.BodyText -Headers $q.Headers
        } else {
          $resp = Send-Http -Client $using:client -Base $using:base -Method $q.Method -Path $q.Path -Auth $using:plain -Headers $q.Headers
        }
        [pscustomobject]@{ Tag = $q.Tag; R = $resp }
      })
  } finally { $plain = $null }
  foreach ($o in ($out | Sort-Object { $_.R.SentAtMs + $_.R.Ms })) { Register-RateState -Acct $KeyAccount[$Who] -Class (Get-RateClass $o.R.Method $o.R.Path) -Resp $o.R }
  return [pscustomobject]@{ GoAtMs = $goAt; Results = $out }
}

function Wait-ReadRoom([string]$Who, [long]$Need, $Waits, $Pace, $Sc, $Pool) {
  $key = "{0}|read" -f $KeyAccount[$Who]
  $rounds = 0
  while ($true) {
    Test-Deadline
    $st = $S.RateState[$key]
    $srvNow = (Get-EpochMillisecond) + $(if ($st -and $null -ne $st.OffsetMs) { [long]$st.OffsetMs } else { 0 })
    if (-not $st -or $st.ResetMs -le $srvNow) {
      $p = Invoke-Api -Who $Who -Method GET -Path "/v1/compute/limits"
      Add-Rid $Sc $p
      if ($null -ne $Pool) { $Pool.Add([pscustomobject]@{ Scenario = "A1"; R = $p; ExpectRate = $true }) }
      $Pace.Probes++
      if ($p.Status -eq 429) { $Pace.Probe429++ }
      elseif ($p.Status -lt 200 -or $p.Status -gt 299) { $Pace.ProbeOther++; return "probe_error" }
      if (-not (Test-RateHeaderSet $p)) { $Pace.NoHeaders = $true; return "no_headers" }
      $st = $S.RateState[$key]
      if ($null -ne $st.OffsetMs) { $Pace.OffsetMs = [long]$st.OffsetMs }
      $srvNow = (Get-EpochMillisecond) + $(if ($null -ne $st.OffsetMs) { [long]$st.OffsetMs } else { 0 })
    }
    if (Test-RateRoom -Limit $st.Limit -Remaining $st.Remaining -Need $Need) { return "room" }
    if ($rounds -ge $Mech.PaceMaxRounds) { return "no_room" }
    $wait = Get-ResetWait -ResetMs $st.ResetMs -NowMs $srvNow -MarginMs $Mech.RateMarginMs
    Show-Line ("   pacing: read class {0} of {1} left, {2} needed + {3} kept: waiting {4} ms" -f $st.Remaining, $st.Limit, $Need, (Get-RateReserve $st.Limit), $wait)
    $Waits.Add($wait)
    Start-Sleep -Milliseconds ([int][math]::Min([long][int]::MaxValue, $wait))
    $S.RateState.Remove($key)
    $rounds++
  }
}

function Invoke-ScopeProbe([string]$Who) {
  return (Invoke-Api -Who $Who -Method POST -Path "/v1/compute/instances" -BodyText "{}" -Headers @{ "Idempotency-Key" = ("cat-probe-" + [guid]::NewGuid().ToString("N")) })
}

function Send-Create([string]$Who, [string]$IdemKey, [string]$BodyText, [string]$Name, $Sc, $Attempts, [int]$MaxSends = 0) {
  if ($MaxSends -le 0) { $MaxSends = $Mech.CreateRetryMax }
  $last = $null
  for ($i = 1; $i -le $MaxSends; $i++) {
    Test-Deadline
    $resp = Invoke-Api -Who $Who -Method POST -Path "/v1/compute/instances" -BodyText $BodyText -Headers @{ "Idempotency-Key" = $IdemKey }
    Add-Rid $Sc $resp
    if ($null -ne $Attempts) { $Attempts.Add([ordered]@{ status = $resp.Status; code = $resp.Code; idempotent_replayed = ($resp.Replayed -eq "true"); ms = $resp.Ms; no_answer = [bool]$resp.Transport }) }
    $last = $resp
    if ($resp.Status -eq 201) { Add-Created -Id ([string]$resp.Json.id) -Name $Name -Who $Who; return $resp }
    $retry = ($resp.Status -eq 0) -or ($resp.Status -in 409, 429) -or ($resp.Status -ge 500)
    if (-not $retry) { return $resp }
    Start-Sleep -Milliseconds (Get-RetryDelay $resp)
  }
  return $last
}

function Wait-InstanceState {
  param([string]$Who, [string[]]$Ids, [string[]]$Want, [string[]]$Halt = @("failed"), $Sc, [long]$UntilMs = [long]::MaxValue, [switch]$SideWatch, $Delays)
  $res = @{}
  $limit = [math]::Min($UntilMs, $S.DeadlineMs)
  while ($true) {
    $open = @($Ids | Where-Object { -not $res.ContainsKey($_) })
    if ($open.Count -eq 0) { break }
    Test-Deadline
    if ((Get-EpochMillisecond) -ge $limit) { break }
    $delay = [int]$Mech.MinPollMs
    foreach ($id in $open) {
      $g = Invoke-Api -Who $Who -Method GET -Path "/v1/compute/instances/$id"
      Add-Rid $Sc $g
      $seen = $g.SentAtMs + $g.Ms
      if ($g.Status -eq 200 -and $g.Json) {
        $st = [string]$g.Json.status
        if ($Want -contains $st -or $Halt -contains $st) { $res[$id] = @{ Status = $st; SeenAtMs = $seen; Json = $g.Json; Raw = $g.Raw } }
      } elseif ($g.Status -eq 404) {
        $res[$id] = @{ Status = "not_found"; SeenAtMs = $seen; Json = $null; Raw = $null }
      }
      $delay = [math]::Max($delay, (Get-PollDelay $g))
    }
    if ($SideWatch) { Step-B7Watch }
    if (@($Ids | Where-Object { -not $res.ContainsKey($_) }).Count -gt 0) {
      if ($null -ne $Delays) { $Delays.Add([long]$delay) }
      Start-Sleep -Milliseconds $delay
    }
  }
  return $res
}

function Step-B7Watch {
  $w = $S.B7
  if (-not $w -or $w.EndSeenMs) { return }
  if ((Get-EpochMillisecond) -lt $w.NextPollMs) { return }
  $g = Invoke-Api -Who "fleet" -Method GET -Path "/v1/compute/instances/$($w.Id)"
  if ($g.RequestId -and $w.Rids.Count -lt $Mech.MaxStoredRequestIds) { $w.Rids.Add([string]$g.RequestId) }
  $w.Polls++
  if ($g.Status -eq 200 -and $g.Json) {
    $st = [string]$g.Json.status
    if ($st -in "terminating", "terminated") { $w.EndSeenMs = $g.SentAtMs + $g.Ms; $w.EndStatus = $st; $w.EndedAt = Get-Field $g.Json "ended_at" }
    elseif ($st -eq "failed") { $w.EndSeenMs = $g.SentAtMs + $g.Ms; $w.EndStatus = $st }
  } elseif ($g.Status -eq 404) { $w.EndSeenMs = $g.SentAtMs + $g.Ms; $w.EndStatus = "not_found" }
  $w.NextPollMs = (Get-EpochMillisecond) + (Get-PollDelay $g)
}

function Get-ChargeLine([string]$Who, [string]$Id, [long]$FromS, [long]$ToS, $Sc) {
  $lines = [System.Collections.Generic.List[object]]::new()
  $after = $null
  $pages = 0
  while ($true) {
    Test-Deadline
    $path = "/v1/compute/instances/$Id/charges?start_time=$FromS&end_time=$ToS&limit=100"
    if ($after) { $path += "&after=$after" }
    $resp = Invoke-Api -Who $Who -Method GET -Path $path
    Add-Rid $Sc $resp
    $pages++
    if ($resp.Status -ne 200) { return [pscustomobject]@{ Ok = $false; Status = $resp.Status; Code = $resp.Code; Lines = $lines } }
    foreach ($l in @($resp.Json.data)) { $lines.Add($l) }
    if (-not $resp.Json.has_more -or -not $resp.Json.last_id -or $pages -ge $Mech.SweepMaxPages) { break }
    $after = [string]$resp.Json.last_id
  }
  return [pscustomobject]@{ Ok = $true; Status = 200; Code = $null; Lines = $lines }
}

function Get-InstancePage([string]$Who, $Sc) {
  $items = [System.Collections.Generic.List[object]]::new()
  $after = $null; $pages = 0; $status = 0; $code = $null; $complete = $true
  while ($true) {
    $path = "/v1/compute/instances?limit=100"
    if ($after) { $path += "&after=$after" }
    $resp = Invoke-Api -Who $Who -Method GET -Path $path
    Add-Rid $Sc $resp
    $pages++; $status = $resp.Status; $code = $resp.Code
    if ($resp.Status -ne 200) { $complete = $false; break }
    foreach ($it in @($resp.Json.data)) { $items.Add($it) }
    if (-not $resp.Json.has_more -or -not $resp.Json.last_id) { break }
    if ($pages -ge $Mech.SweepMaxPages) { $complete = $false; break }
    $after = [string]$resp.Json.last_id
  }
  return [pscustomobject]@{ Status = $status; Code = $code; Items = $items; Complete = $complete }
}

function Get-LookAheadNow($Sc) {
  $q = Invoke-Api -Who "fleet" -Method POST -Path "/v1/compute/quotes" -BodyText $Run.QuoteText
  Add-Rid $Sc $q
  $h = if ($q.Status -eq 200) { Get-Money $q.Raw "first_hour_hold_dzd" } else { $null }
  $l = Invoke-Api -Who "limit-test" -Method GET -Path "/v1/compute/limits"
  Add-Rid $Sc $l
  $cap = Get-Money $l.Raw "spending_cap_dzd"; $used = Get-Money $l.Raw "spending_cap_used_dzd"
  $a = if ($null -ne $h -and $null -ne $Run.RunwayMin) { Get-LookAheadAmount $h $Run.RunwayMin } else { $null }
  $left = if ($null -ne $cap -and $null -ne $used) { $cap - $used } else { $null }
  return @{
    One = $(if ($a) { $a.One } else { $null }); Two = $(if ($a) { $a.Two } else { $null }); Left = $left
    Public = [ordered]@{
      quote_status = $q.Status; hour_dzd = (Format-Dec $h)
      required_one_instance_dzd = $(if ($a) { Format-Dec $a.One } else { $null }); required_two_instances_dzd = $(if ($a) { Format-Dec $a.Two } else { $null })
      cap_left_dzd = (Format-Dec $left); under_cap = ($null -ne $left -and $left -gt 0)
    }
  }
}
