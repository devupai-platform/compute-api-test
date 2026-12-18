function Invoke-ApiCheck {
  $a1Expected = ("{0} sequential reads over gpu-types, limits and quotes, then {1} requests in parallel at each level ({2}); before every read and every level the script waits until the live X-RateLimit-* headers of the read class leave room for it (never a fixed wait or rate); p50/p95/p99/max per level and per endpoint; 0 answers other than 2xx" -f $Mech.ReadCallsA1, $Mech.ConcurrentSamples, ($Mech.ConcurrencyLevels -join " and "))
  Invoke-Scenario -Name "A1 latency" -Expected $a1Expected -Body {
    param($sc)
    $who = $Run.A1Who
    $pool = $S.HeaderPool
    $waits = [System.Collections.Generic.List[long]]::new()
    $pace = @{ Probes = 0; Probe429 = 0; ProbeOther = 0; NoHeaders = $false; OffsetMs = $null }
    $seq = [System.Collections.Generic.List[object]]::new()
    $skipped = $false; $lastLimit = $null
    for ($i = 0; $i -lt $Mech.ReadCallsA1; $i++) {
      Test-Deadline
      if (-not $pace.NoHeaders) {
        $room = Wait-ReadRoom -Who $who -Need 1 -Waits $waits -Pace $pace -Sc $sc -Pool $pool
        if ($room -in "no_room", "probe_error") { $skipped = $true; break }
      }
      switch ($i % 3) {
        0 { $resp = Invoke-Api -Who $who -Method GET -Path "/v1/compute/gpu-types" }
        1 { $resp = Invoke-Api -Who $who -Method GET -Path "/v1/compute/limits" }
        2 { $resp = Invoke-Api -Who $who -Method POST -Path "/v1/compute/quotes" -BodyText $Run.QuoteText }
      }
      Add-Rid $sc $resp
      $pool.Add([pscustomobject]@{ Scenario = "A1"; R = $resp; ExpectRate = $true })
      $seq.Add($resp)
      if ([string]$resp.RateLimit -match '^\d+$') { $lastLimit = [long]$resp.RateLimit }
    }
    $seqBad = @($seq | Where-Object { $_.Status -lt 200 -or $_.Status -gt 299 }).Count
    $seqSum = Get-LatencySummary ([long[]]@($seq | ForEach-Object { [long]$_.Ms })) $seqBad
    $seqSum["per_endpoint"] = Get-EndpointSummary $seq
    $all = [System.Collections.Generic.List[object]]::new()
    foreach ($r in $seq) { $all.Add($r) }
    $levels = [ordered]@{}
    $target = $Mech.ConcurrentSamples
    if ($null -ne $lastLimit) { $target = [int][math]::Min($target, [math]::Floor($lastLimit / 2)) }
    $levelsFull = $true
    $noHeadersReason = "the answers carry no X-RateLimit-* headers: the room cannot be read, and no fixed wait is used"
    foreach ($level in $Mech.ConcurrencyLevels) {
      Test-Deadline
      $per = [int][math]::Max(1, [math]::Floor($target / $level))
      $need = [long]($per * $level)
      if ($pace.NoHeaders -or $skipped) {
        $levels["level_$level"] = [ordered]@{ sent = $false; reason = $(if ($pace.NoHeaders) { $noHeadersReason } else { "the sequential reads did not finish" }) }
        $levelsFull = $false; continue
      }
      $room = Wait-ReadRoom -Who $who -Need $need -Waits $waits -Pace $pace -Sc $sc -Pool $pool
      if ($room -ne "room") {
        $levels["level_$level"] = [ordered]@{ sent = $false; reason = $(switch ($room) { "no_headers" { $noHeadersReason } "no_room" { "the read class did not leave room for $need requests after $($Mech.PaceMaxRounds) waits" } default { "the probe read of the rate headers did not answer 2xx or 429" } }) }
        $levelsFull = $false; continue
      }
      $plain = ConvertFrom-Secure $Keys[$who]
      $goAt = (Get-EpochMillisecond) + $Mech.ParallelGoDelayMs
      $client = $Http; $base = $ApiBase; $fn = $SendHttpText; $quote = $Run.QuoteText
      try {
        $res = @(1..$level | ForEach-Object -ThrottleLimit $level -Parallel {
            ${function:Send-Http} = $using:fn
            $worker = $_
            $perWorker = $using:per
            $wait = [long]$using:goAt - [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]$wait) }
            for ($k = 0; $k -lt $perWorker; $k++) {
              switch (($worker + $k) % 3) {
                0 { Send-Http -Client $using:client -Base $using:base -Method GET -Path "/v1/compute/gpu-types" -Auth $using:plain }
                1 { Send-Http -Client $using:client -Base $using:base -Method GET -Path "/v1/compute/limits" -Auth $using:plain }
                2 { Send-Http -Client $using:client -Base $using:base -Method POST -Path "/v1/compute/quotes" -Auth $using:plain -BodyText $using:quote }
              }
            }
          })
      } finally { $plain = $null }
      Register-RateStateFromSet -Acct $KeyAccount[$who] -Resps $res
      $bad = 0
      foreach ($resp in $res) {
        Add-Rid $sc $resp
        $pool.Add([pscustomobject]@{ Scenario = "A1"; R = $resp; ExpectRate = $true })
        $all.Add($resp)
        if ($resp.Status -lt 200 -or $resp.Status -gt 299) { $bad++ }
      }
      $lv = [ordered]@{ sent = $true }
      $lsum = Get-LatencySummary ([long[]]@($res | ForEach-Object { [long]$_.Ms })) $bad
      foreach ($k in @($lsum.Keys)) { $lv[$k] = $lsum[$k] }
      $lv["per_endpoint"] = Get-EndpointSummary $res
      $levels["level_$level"] = $lv
      if ($res.Count -ne $need) { $levelsFull = $false }
    }
    $n429 = @($all | Where-Object { $_.Status -eq 429 }).Count
    $other = @($all | Where-Object { ($_.Status -lt 200 -or $_.Status -gt 299) -and $_.Status -ne 429 }).Count + $pace.ProbeOther
    $sc.observed = [ordered]@{
      key = $who; sequential = $seqSum; concurrency = $levels
      rate_limited_429 = $n429; other_non_2xx = $other
      paced_waits = $waits.Count; paced_waits_ms = @($waits.ToArray()); pace_probes = $pace.Probes; pace_probe_429 = $pace.Probe429
      rate_headers_seen = (-not $pace.NoHeaders); clock_offset_ms = $pace.OffsetMs
    }
    $sc.notes.Add(("p99 from {0} samples is sensitive to the slowest two requests; at each parallel level, p99 from {1} samples is the slowest request or next to it." -f $Mech.ReadCallsA1, $target))
    $sc.notes.Add("Pacing: before every read and every level the room is read from X-RateLimit-Remaining (a tenth of X-RateLimit-Limit is kept free); when short, the script waits until X-RateLimit-Reset, then reads the room again from a probe (GET /v1/compute/limits, not a sample), because the window slides.")
    if ($pace.NoHeaders) { $sc.notes.Add("The answers carry no X-RateLimit-* headers: the pacing from the live headers is not possible, no fixed wait was used, and the parallel levels were not sent.") }
    if ($skipped -or -not $levelsFull) { $sc.notes.Add("A level was not sent or not complete (concurrency.level_*.reason).") }
    if ($n429 -gt 0) { $sc.notes.Add(("{0} sample answer(s) were 429 although the X-RateLimit-Remaining of the read class read just before gave room for them: either the headers did not match the limit applied, or the 429 came from the per-address limit, checked before the key (its headers are sent only on its own 429). A1-LIMIT checks the limit itself." -f $n429)) }
    if ($pace.Probe429 -gt 0) { $sc.notes.Add(("{0} probe read(s) of the rate headers (not samples) answered 429; the pacing waited for their window." -f $pace.Probe429)) }
    $allSamples = ($seq.Count -eq $Mech.ReadCallsA1 -and $levelsFull)
    $sc.status = Get-A1Verdict -Other $other -N429 ($n429 + $pace.Probe429) -NoHeaders $pace.NoHeaders -LevelSkipped ($skipped -or -not $levelsFull) -AllSamples $allSamples
  }

  Invoke-Scenario -Name "A2 error contract" -Expected "every intentional bad request answers its documented status and stable error.code with an x-request-id; 0 answers 5xx" -Body {
    param($sc)
    $tag = $S.RunTag
    $fakeGpu = "gpu_catx$($tag)unknown"
    $fakeVol = "vol_catx$($tag)unknown"
    $gpuId = [string]$Run.Gpu.id
    $cases = @(
      @{ L = "create, no body"; M = "POST"; P = "/v1/compute/instances"; H = @{ "Idempotency-Key" = ("cat-a2-" + [guid]::NewGuid().ToString("N")) }; S = 400; C = "validation_error" }
      @{ L = "create, body not JSON"; M = "POST"; P = "/v1/compute/instances"; H = @{ "Idempotency-Key" = ("cat-a2-" + [guid]::NewGuid().ToString("N")) }; B = "{"; S = 400; C = "validation_error" }
      @{ L = "create, no Idempotency-Key"; M = "POST"; P = "/v1/compute/instances"; B = "{}"; S = 400; C = "idempotency_key_required" }
      @{ L = "create, bad Idempotency-Key"; M = "POST"; P = "/v1/compute/instances"; H = @{ "Idempotency-Key" = "bad key!" }; B = "{}"; S = 400; C = "idempotency_key_required" }
      @{ L = "quote, unknown field"; M = "POST"; P = "/v1/compute/quotes"; B = (([ordered]@{ type = "gpu"; gpu_type = $gpuId; container_disk_gb = $Mech.ContainerDiskGb; cat_unknown_field = $true }) | ConvertTo-Json -Compress); S = 400; C = "validation_error" }
      @{ L = "quote, unknown GPU type"; M = "POST"; P = "/v1/compute/quotes"; B = (([ordered]@{ type = "gpu"; gpu_type = "cat-no-such-gpu-$tag"; container_disk_gb = $Mech.ContainerDiskGb }) | ConvertTo-Json -Compress); S = 400; C = "invalid_gpu" }
      @{ L = "quote, body not JSON"; M = "POST"; P = "/v1/compute/quotes"; B = "{"; S = 400; C = "validation_error" }
      @{ L = "quote, no body"; M = "POST"; P = "/v1/compute/quotes"; S = 400; C = "validation_error" }
      @{ L = "get, unknown instance id"; M = "GET"; P = "/v1/compute/instances/$fakeGpu"; S = 404; C = "not_found" }
      @{ L = "get, malformed instance id"; M = "GET"; P = "/v1/compute/instances/not-an-id"; S = 400; C = "validation_error" }
      @{ L = "delete, unknown instance id"; M = "DELETE"; P = "/v1/compute/instances/$fakeGpu"; S = 404; C = "not_found" }
      @{ L = "stop, unknown instance id"; M = "POST"; P = "/v1/compute/instances/$fakeGpu/stop"; S = 404; C = "not_found" }
      @{ L = "start, unknown instance id"; M = "POST"; P = "/v1/compute/instances/$fakeGpu/start"; S = 404; C = "not_found" }
      @{ L = "credentials, unknown instance id"; M = "GET"; P = "/v1/compute/instances/$fakeGpu/credentials"; S = 404; C = "not_found" }
      @{ L = "charges, unknown instance id"; M = "GET"; P = "/v1/compute/instances/$fakeGpu/charges"; S = 404; C = "not_found" }
      @{ L = "get, unknown volume id"; M = "GET"; P = "/v1/compute/volumes/$fakeVol"; S = 404; C = "network_volume_not_found" }
      @{ L = "get, malformed volume id"; M = "GET"; P = "/v1/compute/volumes/not-a-volume"; S = 400; C = "validation_error" }
      @{ L = "wrong method, PUT instances"; M = "PUT"; P = "/v1/compute/instances"; S = 405; C = "method_not_allowed" }
      @{ L = "wrong method, PATCH limits"; M = "PATCH"; P = "/v1/compute/limits"; S = 405; C = "method_not_allowed" }
      @{ L = "name filter too long"; M = "GET"; P = ("/v1/compute/instances?name=" + ("x" * 51)); S = 400; C = "validation_error" }
      @{ L = "status filter stopping"; M = "GET"; P = "/v1/compute/instances?status=stopping"; S = 400; C = "validation_error" }
      @{ L = "include value not accepted"; M = "GET"; P = "/v1/compute/gpu-types?include=cat"; S = 400; C = "validation_error" }
      @{ L = "usage, start_time not Unix seconds"; M = "GET"; P = "/v1/compute/usage?start_time=cat&end_time=cat"; S = 400; C = "validation_error" }
    )
    $rows = [System.Collections.Generic.List[object]]::new()
    $fivexx = 0; $ok = 0
    foreach ($c in $cases) {
      Test-Deadline
      if ($c.ContainsKey("B")) { $resp = Invoke-Api -Who "fleet" -Method $c.M -Path $c.P -BodyText $c.B -Headers $c.H } else { $resp = Invoke-Api -Who "fleet" -Method $c.M -Path $c.P -Headers $c.H }
      if ($resp.Status -eq 201 -and $resp.Json -and $resp.Json.id) { Add-Created -Id ([string]$resp.Json.id) -Name ([string]$resp.Json.name) -Who "fleet" }
      Add-Rid $sc $resp
      $S.HeaderPool.Add([pscustomobject]@{ Scenario = "A2"; R = $resp; ExpectRate = ($resp.Status -ne 405) })
      $match = ($resp.Status -eq $c.S -and $resp.Code -eq $c.C -and (Test-ReqId $resp.RequestId))
      if ($match) { $ok++ }
      if ($resp.Status -ge 500) { $fivexx++ }
      $rows.Add([ordered]@{ request = $c.L; status = $resp.Status; code = $resp.Code; request_id_present = (Test-ReqId $resp.RequestId); expected_status = $c.S; expected_code = $c.C; as_expected = $match })
    }
    $sc.observed = [ordered]@{ requests = $rows.Count; as_expected = $ok; answers_5xx = $fivexx; answers = $rows }
    $sc.status = $(if ($ok -eq $rows.Count -and $fivexx -eq 0) { "PASS" } else { "FAIL" })
  }

  Invoke-Scenario -Name "A3 rate headers" -Expected "X-RateLimit-Limit, -Remaining and -Reset on every A1 and A2 answer counted in a rate class (all but the 405s); no intentional 429" -Body {
    param($sc)
    $with = 0; $missing = 0; $exempt = 0; $miss = [System.Collections.Generic.List[object]]::new()
    foreach ($e in $S.HeaderPool) {
      $has = ($e.R.RateLimit -match '^\d+$' -and $e.R.RateRemaining -match '^\d+$' -and $e.R.RateReset -match '^\d+$')
      if (-not $e.ExpectRate) { $exempt++; continue }
      if ($has) { $with++ } else { $missing++; if ($miss.Count -lt 20) { $miss.Add([ordered]@{ scenario = $e.Scenario; method = $e.R.Method; path = ($e.R.Path -split '\?')[0]; status = $e.R.Status }) } }
    }
    $sc.observed = [ordered]@{ answers_checked = $with + $missing; with_all_three_headers = $with; missing = $missing; exempt_405 = $exempt; missing_examples = $miss; deliberate_429 = 0 }
    $sc.status = $(if ($missing -eq 0 -and ($with + $missing) -gt 0) { "PASS" } else { "FAIL" })
  }

  Invoke-Scenario -Name "A4 key isolation" -Expected "each of the 6 cases is refused with its documented code (in free mode the model-key case is skipped when no model key is given); no Access-Control-Allow-Origin header on the compute-route answers (on the model route it is only recorded: model routes keep their browser CORS by design); the read-only case is the read-only key's pre-flight scope probe" -Body {
    param($sc)
    $fake = "gpu_catx$($S.RunTag)unknown"
    $rows = [System.Collections.Generic.List[object]]::new()
    $cases = @(
      @{ L = "model key on a compute route"; W = "model"; M = "GET"; P = "/v1/compute/limits"; S = 403; C = "compute_key_required" }
      @{ L = "compute key on a model route"; W = "fleet"; M = "GET"; P = "/v1/user/balance"; S = 401; C = "invalid_api_key"; AcaoRecordedOnly = $true }
      @{ L = "read-only key creating an instance"; W = "read-only"; Probe = "read-only"; S = 403; C = "compute_scope_insufficient" }
      @{ L = "no key"; W = ""; M = "GET"; P = "/v1/compute/limits"; S = 401; C = "missing_api_key" }
      @{ L = "write request with a cookie"; W = "fleet"; M = "POST"; P = "/v1/compute/instances/$fake/stop"; H = @{ "Cookie" = "cat=1" }; S = 403; C = "forbidden_origin" }
      @{ L = "CORS preflight with an Origin"; W = ""; M = "OPTIONS"; P = "/v1/compute/instances"; H = @{ "Origin" = "https://compute-api-test.invalid"; "Access-Control-Request-Method" = "POST"; "Access-Control-Request-Headers" = "authorization" }; S = 204; C = $null }
    )
    $ok = 0; $ran = 0
    foreach ($c in $cases) {
      Test-Deadline
      if ($c.W -and $null -eq $Keys[$c.W]) {
        $rows.Add([ordered]@{ case = $c.L; status = $null; code = $null; request_id_present = $null; access_control_allow_origin_absent = $null; acao_judged = (-not [bool]$c.AcaoRecordedOnly); from_preflight_probe = $false; expected_status = $c.S; expected_code = $c.C; as_expected = $null; skipped = $true })
        continue
      }
      if ($c.ContainsKey("Probe")) { $resp = $S.Probes[$c.Probe] }
      else { $resp = Invoke-Api -Who $c.W -Method $c.M -Path $c.P -Headers $c.H }
      Add-Rid $sc $resp
      $ran++
      $noAcao = [string]::IsNullOrEmpty($resp.Acao)
      $codeOk = if ($null -eq $c.C) { [string]::IsNullOrEmpty($resp.Code) } else { $resp.Code -eq $c.C }
      $acaoOk = $noAcao -or [bool]$c.AcaoRecordedOnly
      $match = ($resp.Status -eq $c.S -and $codeOk -and $acaoOk)
      if ($match) { $ok++ }
      $rows.Add([ordered]@{ case = $c.L; status = $resp.Status; code = $resp.Code; request_id_present = (Test-ReqId $resp.RequestId); access_control_allow_origin_absent = $noAcao; acao_judged = (-not [bool]$c.AcaoRecordedOnly); from_preflight_probe = $c.ContainsKey("Probe"); expected_status = $c.S; expected_code = $c.C; as_expected = $match; skipped = $false })
    }
    $sc.notes.Add("Model routes keep their browser CORS by design: on 'compute key on a model route' the Access-Control-Allow-Origin header is recorded only. The refusal carries no data.")
    if ($ran -lt $rows.Count) { $sc.notes.Add("The model key was not given: the case 'model key on a compute route' is skipped and not counted.") }
    $sc.observed = [ordered]@{ refused_as_documented = ("{0}/{1}" -f $ok, $ran); cases = $rows }
    $sc.status = $(if ($ran -gt 0 -and $ok -eq $ran) { "PASS" } else { "FAIL" })
  }

  if ($null -ne $Keys["switched-off"]) {
    Invoke-Scenario -Name "E5 switched-off key" -Expected "a compute key switched off in the dashboard answers 401 invalid_api_key" -Body {
      param($sc)
      $resp = Invoke-Api -Who "switched-off" -Method GET -Path "/v1/compute/limits"
      Add-Rid $sc $resp
      $sc.observed = [ordered]@{ status = $resp.Status; code = $resp.Code; request_id_present = (Test-ReqId $resp.RequestId) }
      $sc.status = $(if ($resp.Status -eq 401 -and $resp.Code -eq "invalid_api_key") { "PASS" } else { "FAIL" })
    }
  } elseif ($Mode -ne "free") { Skip-Scenario "E5 switched-off key" "the switched-off key was not given" }

  Invoke-Scenario -Name "E3 unknown instance id" -Expected "GET, stop and DELETE of an unknown instance id of the right shape answer 404 not_found: no resource is reachable by guessing an id" -Body {
    param($sc)
    $guess = "gpu_" + [guid]::NewGuid().ToString("N")
    $rows = [ordered]@{}
    $ok = 0
    foreach ($c in @(@{ L = "get"; M = "GET"; P = "/v1/compute/instances/$guess" }, @{ L = "stop"; M = "POST"; P = "/v1/compute/instances/$guess/stop" }, @{ L = "delete"; M = "DELETE"; P = "/v1/compute/instances/$guess" })) {
      $resp = Invoke-Api -Who "fleet" -Method $c.M -Path $c.P
      Add-Rid $sc $resp
      $rows[$c.L] = [ordered]@{ status = $resp.Status; code = $resp.Code }
      if ($resp.Status -eq 404 -and $resp.Code -eq "not_found") { $ok++ }
    }
    $sc.observed = $rows
    $sc.status = $(if ($ok -eq 3) { "PASS" } else { "FAIL" })
  }
}
