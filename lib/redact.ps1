$PublicFormat = "compute-api-test.public/1"

$PublicPassRule = [ordered]@{
  "A1"       = "Sequential reads over gpu-types, limits and quotes, then requests at 5 and at 10 in parallel; each read waits for room in the live X-RateLimit-* headers; every answer is 2xx."
  "A1-LIMIT" = "Parallel reads beyond the read limit get at least one 429 rate_limit_exceeded; every 429 carries X-RateLimit-Limit, -Remaining, -Reset, Retry-After and retry-after-ms; no answer other than 2xx and 429; the first read after the delay of the first 429 answers 200."
  "A2"       = "Every deliberate bad request answers its documented status and error.code with an x-request-id; no 5xx."
  "A3"       = "X-RateLimit-Limit, -Remaining and -Reset on every A1 and A2 answer counted in a rate class (all but the 405s)."
  "A4"       = "Every isolation case that runs is refused with its documented status and code; no Access-Control-Allow-Origin header on compute answers."
  "E3"       = "GET, stop and DELETE of an unknown instance id of the right shape answer 404 not_found."
  "E5"       = "A compute key switched off in the dashboard answers 401 invalid_api_key."
  "E6"       = "A key with instances read-only gets 403 compute_scope_insufficient on create, stop and DELETE, and instance #1 stays running."
  "E7"       = "With a key of a second account, GET, stop, DELETE and charges of instance #1 answer exactly as an unknown id does; its list holds none of the main account's instances; #1 and its charge lines are unchanged."
  "B1"       = "Ten parallel creates with one Idempotency-Key and one body give one instance; replays return the same id; a list by name shows exactly one; the same key with another body answers 422 idempotency_key_reused; only that id carries charge lines."
  "E1"       = "A create whose answer is lost, sent again with the same Idempotency-Key and body, ends with one 201 and exactly one instance, the only one with charge lines."
  "B2"       = "Each created instance reaches running with its connection details; the times from create sent to 201 and to running are recorded."
  "B3"       = "On each running instance, bench.py finds the CUDA device of the GPU type ordered and finishes a first computation; the time from create sent to first GPU compute is recorded."
  "B4"       = "On each running instance, bench.py measures BF16 matrix multiply, device memory copy and host transfers; the spread between instances is recorded."
  "B5"       = "The fleet is stopped in parallel until stopped, then started until running; auto_terminate_at does not change."
  "B6"       = "DELETE sent three times to one instance answers 200 each time, and the instance ends terminating or terminated."
  "E2"       = "Stop and DELETE sent at the same moment: DELETE answers 200, stop answers 200 or 409 invalid_instance_state; the instance ends, and no running charge line starts after it ended."
  "C-RUNWAY" = "With the limit-test key below its cap and its first instance running, a second create answers 402 budget_exhausted, because the part of the cap left cannot cover the minimum running time of both; nothing is created."
  "C-STOP"   = "Once the limit-test key reaches its cap, the instance is stopped; at the stop the overshoot is at most one billing cycle at the running rate, taken from the instance's own charge lines; no running charge line ends after the stop."
  "C2"       = "A create and a start with the limit-test key at its cap answer 402 budget_exhausted."
  "C3"       = "A DELETE with the limit-test key at its cap answers 200."
  "B7"       = "An instance the test does not delete ends by itself at auto_terminate_at or shortly after."
  "D1"       = "For each instance, every charge line equals its rate from the quote times its own period, within the smallest amount the API reports per line; the net difference is reported in seconds."
  "D2"       = "The sum of all charges of the run equals the GET /v1/compute/usage total of the run's window and the change of the account, within the smallest amount the API reports per line."
  "E4"       = "After the cleanup, every instance whose name carries the run tag is terminating or terminated."
}

$PublicField = [ordered]@{
  "A1"       = @(
    "key=>key_role"
    "sequential.{samples,p50_ms,p95_ms,p99_ms,max_ms,non_2xx,samples_ms}"
    "sequential.per_endpoint.*.{samples,p50_ms,p95_ms,p99_ms,max_ms,non_2xx}"
    "concurrency.*.{sent,reason,samples,p50_ms,p95_ms,p99_ms,max_ms,non_2xx,samples_ms}"
    "concurrency.*.per_endpoint.*.{samples,p50_ms,p95_ms,p99_ms,max_ms,non_2xx}"
    "{rate_limited_429,other_non_2xx,paced_waits,paced_waits_ms,pace_probes,pace_probe_429,clock_offset_ms}"
    "rate_headers_seen=>limit_headers_seen"
  )
  "A1-LIMIT" = @(
    "{sent,probe_status,limit_header,remaining_at_start,wave_size,sends,answers_2xx,answers_429,other_non_2xx,first_429_at_send}"
    "{codes_not_rate_limit_exceeded,answers_429_without_retry_after,wait_ms,first_read_after_reset_status}"
    "send_cap=>send_ceiling"
    "answers_429_without_rate_headers=>answers_429_without_limit_headers"
    "reads_after_reset[].{wait_ms,status}"
  )
  "A2"       = @(
    "{requests,as_expected,answers_5xx}"
    "answers[].{request,status,code,request_id_present,expected_status,expected_code,as_expected}"
  )
  "A3"       = @(
    "{answers_checked,with_all_three_headers,missing,exempt_405}"
    "missing_examples[].{scenario,method,path,status}"
    "deliberate_429=>intentional_429"
  )
  "A4"       = @(
    "refused_as_documented"
    "cases[].{case,status,code,request_id_present,access_control_allow_origin_absent,acao_judged,from_preflight_probe,expected_status,expected_code,as_expected,skipped}"
  )
  "E3"       = @("{get,stop,delete}.{status,code}")
  "E5"       = @("{status,code,request_id_present}")
  "E6"       = @("{probe,stop,delete}.{status,code}", "{instance_1_after,stop_and_delete_sent}")
  "E7"       = @(
    "by_id.*.{instance_1,unknown_id}.{status,code}"
    "by_id.*.same_answer"
    "list.{status,code,items,main_account_instances}"
    "instance_1.{state_unchanged,existing_charge_lines_changed,new_lines_other_than_running_charges,charge_lines_before,charge_lines_after}"
  )
  "B1"       = @(
    "calls[].{instance,status,code,idempotent_replayed,ms,sent_offset_ms,no_answer}"
    "{storm_first_answers_201,storm_other_answers,ids_seen_for_1,charges_check_status}"
    "follow_ups_same_key.*.{final_status,final_code}"
    "follow_ups_same_key.*.attempts[].{status,code,idempotent_replayed,ms,no_answer}"
    "replay_after_storm.{status,idempotent_replayed,same_id}"
    "list_by_name.{status,count,same_id}"
    "same_key_other_body.{status,code}"
    "created.*"
    "charges_check.{ids_seen,ids_with_charge_lines,ids_not_settled}"
  )
  "E1"       = @(
    "{cancel_after_ms,time_to_recover_ms,ids_seen_for_2,charges_check_status}"
    "first_send.{answered,status,outcome}"
    "retries_same_key[].{status,code,idempotent_replayed,ms,no_answer}"
    "final.{status,code,idempotent_replayed}"
    "list_by_name.{status,count,same_id}"
    "charges_check.{ids_seen,ids_with_charge_lines,ids_not_settled}"
  )
  "B2"       = @(
    "instances.*.{status,t1_ms,t2_ms,auto_terminate_at,started_at,auto_terminate_at_is_started_plus_minutes,connection_offered,connection_valid}"
    "poll_interval_ms.{floor,used_max}"
    "instances_not_tested.*.{created,tested,reason}"
    "instances_not_tested.*.create_answer.{status,code}"
  )
  "B3"       = @(
    "manual_file.{found,lines,valid}"
    "manual_file.not_valid[].{line,reason}"
    "pause.{allowance_ms,pause_ms,reserve_ms,overran}"
    "pause.fleet_after.*"
    "instances.*.epoch_ms.{t0_create_sent,t1_201_received,t2_running_seen,t3_bench_started,t4_cuda_found,t5_first_compute}"
    "instances.*.ms_from_t0.{t1,t2,t3,t4,t5}"
    "instances.*.{time_to_first_gpu_compute_ms,manual_step_ms,clocks_consistent,device,matches_gpu_type}"
    "instances.*.on_instance_ms.{cuda_found_after_bench_start,first_compute_after_bench_start}"
    "instances.*.nvidia_smi.{name,memory_total_mib,driver_version}"
    "instances.*.versions.{python,torch,cuda,cudnn,driver}"
    "instances.*.match_tokens.{device,nvidia_smi_name,gpu_type_name}"
    "instances_not_tested.*.{created,tested,reason}"
    "instances_not_tested.*.create_answer.{status,code}"
  )
  "B4"       = @(
    "per_instance.*.{ok,device,bf16_matmul_tflops_median,bf16_matmul_tflops_cv_percent,device_memory_copy_gb_s_median,host_to_device_gb_s_median,device_to_host_gb_s_median,cuda_init_ms,peak_gpu_memory_gib,bench_total_s}"
    "per_instance.*.settings.{matrix_n,warmup,rounds,copy_bytes,copy_warmup,copy_rounds,transfer_bytes,transfer_warmup,transfer_rounds}"
    "per_instance.*.raw.{matmul_ms,bf16_tflops,device_memory_copy_gb_s,h2d_gb_s,d2h_gb_s}"
    "instances_tested"
    "spread_between_the_instances_tested.{tflops_median_percent,device_copy_median_percent}"
    "instances_not_tested.*.{created,tested,reason}"
    "instances_not_tested.*.create_answer.{status,code}"
  )
  "B5"       = @(
    "*.{stop_status,stop_ms_to_stopped,start_status,start_code,start_sends,start_ms_to_running,auto_terminate_at_unchanged}"
    "instances_not_tested.*.{created,tested,reason}"
    "instances_not_tested.*.create_answer.{status,code}"
  )
  "B6"       = @(
    "*[].{send,status,code,instance_status,ended_at}"
    "other_fleet_instances.*.{status,code,instance_status}"
  )
  "E2"       = @(
    "answers.{stop,delete}.{status,code,instance_status,sent_offset_ms,ms}"
    "{stop_answered_503,final_status,ended_at,instances_of_2_left_live,charges_check_status}"
    "charges_check.{settled,running_lines_starting_after_ended_at}"
  )
  "C-RUNWAY" = @(
    "create.{status,code,request_id_present}"
    "list_by_name.{status,count}"
    "created_and_deleted.delete_status"
  )
  "C-STOP"   = @(
    "{create_status,create_sends,stopped_seen_t_ms,gap_seconds_upper_bound,ended_instead,poll_interval_ms_max,within_bound}"
    "{longest_running_line_seconds,last_running_line_seconds,charge_lines_read,stop_limit_ms,charges_check_status}"
    "waited_after_cap_ms=>waited_after_limit_ms"
    "limits_polls[].{t_ms,status}"
    "charges_check.{settled,stop_seen_at,stop_seen_clock,running_lines,running_lines_ending_after_stop,running_lines_starting_after_stop}"
  )
  "C2"       = @("{create,start}.{status,code}")
  "C3"       = @("{status,code,instance_status}")
  "B7"       = @("{auto_terminate_at,first_seen_status,first_seen_at,ended_at,gap_seconds_seen,gap_seconds_ended_at,polls,lag_bound_seconds}")
  "D1"       = @(
    "*.{status,settled,settle_rule,charge_reads,charges_read,charge_lines,running_seconds,stopped_seconds,started_at,ended_at}"
    "*.{lifetime_seconds,billed_seconds,basis,net_difference_seconds,net_difference_running_seconds,lines_outside_tolerance}"
    "*.lines[].{type,billed_status,period_start_at,period_end_at,seconds,basis,deviation_seconds,within_tolerance}"
  )
  "D2"       = @(
    "window.{start_time,end_time}"
    "{all_settled,charge_lines,usage_status,other_instances_in_window,volumes}"
  )
  "E4"       = @(
    "lists.*.{status,code,complete}"
    "instances[].{status,ended}"
    "not_ended"
  )
}

$PublicMechanicName = [ordered]@{
  ContainerDiskGb       = "container_disk_gb"
  ReadCallsA1           = "sequential_reads"
  ConcurrencyLevels     = "concurrency_levels"
  ConcurrentSamples     = "concurrent_samples"
  MinPollMs             = "min_poll_ms"
  RateMarginMs          = "reset_margin_ms"
  PaceMaxRounds         = "pace_max_rounds"
  BurstMaxInFlight      = "burst_max_in_flight"
  ParallelGoDelayMs     = "parallel_go_delay_ms"
  LostAnswerMinCancelMs = "lost_answer_min_cancel_ms"
  LostAnswerMaxSends    = "lost_answer_max_sends"
  CreateRetryMax        = "create_retry_max"
  PauseReserveFactor    = "pause_reserve_factor"
  ManualLinesMax        = "manual_lines_max"
  SweepMaxPages         = "sweep_max_pages"
  MaxStoredRequestIds   = "max_stored_request_ids"
  MaxTextChars          = "max_text_chars"
}

$PublicBoundRule = "one billing cycle at the running rate, from the instance's own charge lines (the longest and the last running line), plus the stopped lines read right after the stop"
$PublicLineToleranceRule = "a line with a period in milliseconds: the smallest amount the API reports; a line with a period in whole seconds: one second of the line's own rate plus that amount"

function ConvertTo-PlainNode($Node) {
  if ($null -eq $Node) { return $null }
  if ($Node -is [System.Collections.IDictionary]) {
    $out = [ordered]@{}
    foreach ($entry in $Node.GetEnumerator()) { $out[[string]$entry.Key] = ConvertTo-PlainNode $entry.Value }
    return $out
  }
  if ($Node -is [System.Management.Automation.PSCustomObject]) {
    $out = [ordered]@{}
    foreach ($prop in $Node.PSObject.Properties) { $out[$prop.Name] = ConvertTo-PlainNode $prop.Value }
    return $out
  }
  if ($Node -is [System.Collections.IList] -and $Node -isnot [string]) {
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Node) { $list.Add((ConvertTo-PlainNode $item)) }
    return , $list
  }
  if ($Node -is [datetime]) { return $Node.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ", [Globalization.CultureInfo]::InvariantCulture) }
  if ($Node -is [datetimeoffset]) { return $Node.UtcDateTime.ToString("yyyy-MM-ddTHH:mm:ssZ", [Globalization.CultureInfo]::InvariantCulture) }
  return $Node
}

function Compress-PublicNode($Node) {
  if ($Node -is [System.Collections.IDictionary]) {
    foreach ($key in @($Node.Keys)) {
      $value = $Node[$key]
      $isBranch = ($value -is [System.Collections.IDictionary]) -or ($value -is [System.Collections.IList] -and $value -isnot [string] -and -not (Test-ScalarList $value))
      if ($isBranch -and (Compress-PublicNode $value)) { $Node.Remove($key) }
    }
    return ($Node.Count -eq 0)
  }
  if ($Node -is [System.Collections.IList] -and $Node -isnot [string]) {
    $empty = $true
    foreach ($item in $Node) { if (-not (Compress-PublicNode $item)) { $empty = $false } }
    return $empty
  }
  return $false
}

function Test-PublicScalar($Value) {
  return ($null -eq $Value -or $Value -is [string] -or $Value -is [bool] -or $Value -is [ValueType])
}

function Get-PublicValue($Value) {
  if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) { return [math]::Round([double]$Value, 4) }
  if ($Value -is [System.Collections.IList] -and $Value -isnot [string]) {
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Value) { $list.Add((Get-PublicValue $item)) }
    return , $list
  }
  return $Value
}

function Test-ScalarList($Value) {
  if ($Value -isnot [System.Collections.IList] -or $Value -is [string]) { return $false }
  foreach ($item in $Value) { if (-not (Test-PublicScalar $item)) { return $false } }
  return $true
}

function Expand-FieldSpec([string]$Spec) {
  $rename = $null
  $path = $Spec
  if ($Spec.Contains("=>")) {
    $parts = $Spec -split "=>", 2
    $path = $parts[0]; $rename = $parts[1]
  }
  $expanded = [System.Collections.Generic.List[string[]]]::new()
  $expanded.Add([string[]]@())
  foreach ($segment in ($path -split '\.(?![^{]*\})')) {
    $choices = if ($segment -match '^\{(.+)\}$') { $Matches[1] -split "," } else { @($segment) }
    $next = [System.Collections.Generic.List[string[]]]::new()
    foreach ($prefix in $expanded) { foreach ($choice in $choices) { $next.Add([string[]]($prefix + $choice.Trim())) } }
    $expanded = $next
  }
  foreach ($segments in $expanded) { [pscustomobject]@{ Segments = $segments; Rename = $rename } }
}

function Copy-AllowedPath($Source, [string[]]$Segments, [int]$Index, $Target, [string]$Rename) {
  if ($Source -isnot [System.Collections.IDictionary]) { return }
  $segment = $Segments[$Index]
  $isList = $segment.EndsWith("[]")
  $name = if ($isList) { $segment.Substring(0, $segment.Length - 2) } else { $segment }
  $isLast = ($Index -eq $Segments.Count - 1)
  $keys = if ($name -eq "*") { @($Source.Keys) } elseif ($Source.Contains($name)) { @($name) } else { @() }
  foreach ($key in $keys) {
    $value = $Source[$key]
    $outKey = if ($isLast -and $Rename) { $Rename } else { $key }
    if ($isList) {
      if ($value -isnot [System.Collections.IList] -or $value -is [string]) { continue }
      if ($isLast) {
        if (Test-ScalarList $value) { $Target[$outKey] = Get-PublicValue $value }
        continue
      }
      if (-not $Target.Contains($outKey)) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $value) { $items.Add([ordered]@{}) }
        $Target[$outKey] = $items
      }
      for ($i = 0; $i -lt $value.Count; $i++) { Copy-AllowedPath $value[$i] $Segments ($Index + 1) $Target[$outKey][$i] $Rename }
      continue
    }
    if ($isLast) {
      if ((Test-PublicScalar $value) -or (Test-ScalarList $value)) { $Target[$outKey] = Get-PublicValue $value }
      continue
    }
    if ($value -isnot [System.Collections.IDictionary]) { continue }
    if (-not $Target.Contains($outKey)) { $Target[$outKey] = [ordered]@{} }
    Copy-AllowedPath $value $Segments ($Index + 1) $Target[$outKey] $Rename
  }
}

function Measure-PublicLeaf($Node) {
  if ($Node -is [System.Collections.IDictionary]) {
    $count = 0
    foreach ($value in $Node.Values) { $count += Measure-PublicLeaf $value }
    return $count
  }
  if ($Node -is [System.Collections.IList] -and $Node -isnot [string]) {
    if (Test-ScalarList $Node) { return 1 }
    $count = 0
    foreach ($item in $Node) { $count += Measure-PublicLeaf $item }
    return $count
  }
  return 1
}

function ConvertFrom-MoneyText($Text) {
  if ($null -eq $Text -or [string]$Text -eq "") { return $null }
  return [decimal]::Parse([string]$Text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture)
}

function Test-AtLeast($Left, $Right) {
  $a = ConvertFrom-MoneyText $Left
  $b = ConvertFrom-MoneyText $Right
  if ($null -eq $a -or $null -eq $b) { return $null }
  return ($a -ge $b)
}

function Get-MoneyRatio($Numerator, $Denominator, [int]$Digits, [decimal]$Scale) {
  $n = ConvertFrom-MoneyText $Numerator
  $d = ConvertFrom-MoneyText $Denominator
  if ($null -eq $n -or $null -eq $d -or $d -eq 0) { return $null }
  return [double][math]::Round($n / $d * $Scale, $Digits)
}

function Get-InstanceRole([string]$Name, [int]$Position) {
  if ($Name -match '-f(\d+)$') { return "fleet-$($Matches[1])" }
  if ($Name -match '-c(\d+)$') { return "limit-test-$($Matches[1])" }
  return "instance-$Position"
}

function Get-LookAhead($Block) {
  if ($Block -isnot [System.Collections.IDictionary]) { return $null }
  return [ordered]@{
    quote_status              = $Block["quote_status"]
    below_limit               = $Block["under_cap"]
    left_covers_one_instance  = Test-AtLeast $Block["cap_left_dzd"] $Block["required_one_instance_dzd"]
    left_covers_two_instances = Test-AtLeast $Block["cap_left_dzd"] $Block["required_two_instances_dzd"]
  }
}

function Add-DerivedField([string]$Id, $Observed, $Out) {
  switch ($Id) {
    "C-RUNWAY" {
      $Out["below_limit_before"] = $Observed["under_cap_before"]
      $Out["below_limit_after"] = $Observed["under_cap_after"]
      $lookAhead = Get-LookAhead $Observed["runway_at_create"]
      if ($null -ne $lookAhead) { $Out["look_ahead_at_create"] = $lookAhead }
    }
    "C-STOP" {
      $Out["limit_seen_t_ms"] = if ($Observed["first_poll_at_cap"] -is [System.Collections.IDictionary]) { $Observed["first_poll_at_cap"]["t_ms"] } else { $null }
      $Out["used_at_or_above_limit_at_stop"] = Test-AtLeast $Observed["used_at_stop_dzd"] $Observed["spending_cap_dzd"]
      $Out["cap_overshoot_percent"] = Get-MoneyRatio $Observed["overshoot_dzd"] $Observed["spending_cap_dzd"] 2 100
      $Out["overshoot_share_of_bound"] = Get-MoneyRatio $Observed["overshoot_dzd"] $Observed["bound_dzd"] 3 1
      $Out["bound_rule"] = $PublicBoundRule
      $lookAhead = Get-LookAhead $Observed["runway_at_create"]
      if ($null -ne $lookAhead) { $Out["look_ahead_at_create"] = $lookAhead }
    }
    "D1" {
      foreach ($name in @($Observed.Keys)) {
        $row = $Observed[$name]
        $role = $Out["__roles"][$name]
        if ($row -isnot [System.Collections.IDictionary] -or -not $Out.Contains($role)) { continue }
        $difference = ConvertFrom-MoneyText $row["difference_dzd"]
        $tolerance = ConvertFrom-MoneyText $row["tolerance_dzd"]
        $Out[$role]["sum_within_tolerance"] = if ($null -eq $difference -or $null -eq $tolerance) { $null } else { [math]::Abs($difference) -le $tolerance }
        $fromQuote = ConvertFrom-MoneyText $row["expected_from_quote_dzd"]
        $fromInstance = ConvertFrom-MoneyText $row["expected_from_instance_price_dzd"]
        $Out[$role]["quote_and_instance_agree"] = if ($null -eq $fromQuote -or $null -eq $fromInstance) { $null } else { $fromQuote -eq $fromInstance }
        $Out[$role]["line_tolerance_rule"] = $PublicLineToleranceRule
      }
    }
    "D2" {
      $usageDiff = ConvertFrom-MoneyText $Observed["usage_minus_charges_dzd"]
      $accountDiff = ConvertFrom-MoneyText $Observed["balance_minus_charges_dzd"]
      $tolerance = ConvertFrom-MoneyText $Observed["tolerance_dzd"]
      $usageMatches = if ($null -eq $usageDiff -or $null -eq $tolerance) { $null } else { [math]::Abs($usageDiff) -le $tolerance }
      $accountMatches = if ($null -eq $accountDiff) { $null } else { [string]$Observed["balance_label"] -eq "matches" }
      $Out["usage_total_matches_charges"] = $usageMatches
      $Out["usage_difference_is_zero"] = if ($null -eq $usageDiff) { $null } else { $usageDiff -eq 0 }
      $Out["account_change_matches_charges"] = $accountMatches
      $Out["account_change_difference_is_zero"] = if ($null -eq $accountDiff) { $null } else { $accountDiff -eq 0 }
      $Out["three_way_match"] = ($usageMatches -eq $true -and $accountMatches -eq $true)
    }
  }
}

function ConvertTo-PublicObserved([string]$Id, $Observed) {
  $out = [ordered]@{}
  if ($Observed -isnot [System.Collections.IDictionary] -or -not $PublicField.Contains($Id)) {
    return [pscustomobject]@{ Observed = $out; Dropped = (Measure-PublicLeaf $Observed) }
  }
  $source = $Observed
  $roles = @{}
  if ($Id -eq "D1") {
    $source = [ordered]@{}
    $position = 0
    foreach ($name in @($Observed.Keys)) {
      $position++
      $roles[$name] = Get-InstanceRole $name $position
      $source[$roles[$name]] = $Observed[$name]
    }
  }
  foreach ($spec in $PublicField[$Id]) {
    foreach ($field in (Expand-FieldSpec $spec)) { Copy-AllowedPath $source $field.Segments 0 $out $field.Rename }
  }
  $null = Compress-PublicNode $out
  $dropped = [math]::Max(0, (Measure-PublicLeaf $Observed) - (Measure-PublicLeaf $out))
  $out["__roles"] = $roles
  Add-DerivedField $Id $Observed $out
  $out.Remove("__roles")
  return [pscustomobject]@{ Observed = $out; Dropped = $dropped }
}

function ConvertTo-PublicResult($Private) {
  $doc = ConvertTo-PlainNode $Private
  $meta = $doc["meta"]
  $environment = if ($meta["environment"] -is [System.Collections.IDictionary]) { $meta["environment"] } else { [ordered]@{} }
  $preflight = if ($meta["preflight"] -is [System.Collections.IDictionary]) { $meta["preflight"] } else { [ordered]@{} }
  $cost = if ($preflight["cost"] -is [System.Collections.IDictionary]) { $preflight["cost"] } else { [ordered]@{} }
  $mechanics = [ordered]@{}
  if ($meta["mechanics"] -is [System.Collections.IDictionary]) {
    foreach ($name in $PublicMechanicName.Keys) {
      if ($meta["mechanics"].Contains($name)) { $mechanics[$PublicMechanicName[$name]] = Get-PublicValue $meta["mechanics"][$name] }
    }
  }
  $gates = [System.Collections.Generic.List[object]]::new()
  foreach ($gate in @($preflight["gates"])) {
    if ($gate -is [System.Collections.IDictionary]) { $gates.Add([ordered]@{ gate = [string]$gate["gate"]; passed = $gate["ok"] }) }
  }
  $scenarios = [System.Collections.Generic.List[object]]::new()
  $dropped = 0
  foreach ($scenario in @($doc["scenarios"])) {
    if ($scenario -isnot [System.Collections.IDictionary]) { continue }
    $id = ([string]$scenario["name"]).Split(" ")[0]
    $converted = ConvertTo-PublicObserved $id $scenario["observed"]
    $dropped += $converted.Dropped
    $entry = [ordered]@{
      id          = $id
      name        = [string]$scenario["name"]
      status      = [string]$scenario["status"]
      skip_reason = $scenario["skip_reason"]
      pass_rule   = $PublicPassRule[$id]
      duration_ms = $scenario["ms"]
      observed    = $converted.Observed
    }
    $scenarios.Add($entry)
  }
  $summary = if ($doc["summary"] -is [System.Collections.IDictionary]) { $doc["summary"] } else { [ordered]@{} }
  return [ordered]@{
    format         = $PublicFormat
    tool           = [ordered]@{ name = $meta["tool"]; version = $meta["version"]; script_sha256 = $meta["script_sha256"] }
    run            = [ordered]@{
      tag                      = $meta["run_tag"]
      mode                     = $meta["mode"]
      date                     = $meta["date"]
      powershell               = $meta["powershell"]
      api_base                 = $meta["api_base"]
      sdk_free                 = $meta["sdk_free"]
      gpu_type_name            = $meta["gpu_type_name"]
      template_name            = $meta["template_name"]
      device                   = $environment["device"]
      versions                 = [ordered]@{ cuda = $environment["cuda"]; torch = $environment["torch"]; driver = $environment["driver"] }
      fleet_size               = $meta["fleet_size"]
      automatic_delete_minutes = $meta["automatic_delete_minutes"]
      wall_clock_limit_minutes = $meta["wall_clock_limit_minutes"]
      settlement_wait_minutes  = $cost["settlement_wait_minutes"]
      minimum_running_minutes  = $meta["minimum_running_minutes"]
      completed                = $meta["completed"]
      cleanup_verified         = $doc["cleanup_verified"]
      mechanics                = $mechanics
    }
    preflight      = [ordered]@{ gates = $gates }
    summary        = [ordered]@{
      scenarios    = $summary["scenarios"]
      pass         = $summary["pass"]
      fail         = $summary["fail"]
      inconclusive = $summary["inconclusive"]
      skipped      = $(if ($summary.Contains("skipped")) { $summary["skipped"] } else { 0 })
    }
    scenarios      = $scenarios
    dropped_fields = $dropped
  }
}
