#Requires -Version 7.4
$ErrorActionPreference = "Stop"

$script:Passed = 0
$script:Failed = 0

function Show-Check([string]$Label, [bool]$Condition, [string]$Detail = "") {
  if ($Condition) { $script:Passed++; Write-Host ("  ok   {0}" -f $Label) }
  else { $script:Failed++; Write-Host ("  FAIL {0}{1}" -f $Label, $(if ($Detail) { " ($Detail)" } else { "" })) }
}

function Show-Result {
  Write-Host ("REDACTION {0} {1}" -f $script:Passed, $script:Failed)
}

. (Join-Path $PSScriptRoot "../lib/redact.ps1")

$MoneyKeyPattern = '(?i)dzd|price|rate(?!_?limit)|hold|balance|amount|cost|budget|cap(?!_overshoot_percent)|spend|usd|eur'
$Invariant = [Globalization.CultureInfo]::InvariantCulture

function Get-RandomAmount([int]$Low, [int]$High) {
  return [decimal](Get-Random -Minimum ($Low * 1000000) -Maximum ($High * 1000000)) / 1000000
}

function Format-Amount([decimal]$Value) {
  return $Value.ToString("F6", $Invariant)
}

function Get-KeyName($Node) {
  if ($Node -is [System.Collections.IDictionary]) {
    foreach ($entry in $Node.GetEnumerator()) {
      [string]$entry.Key
      Get-KeyName $entry.Value
    }
  }
  elseif ($Node -is [System.Collections.IList] -and $Node -isnot [string]) {
    foreach ($item in $Node) { Get-KeyName $item }
  }
}

function Get-LeafPath($Node, [string]$Prefix) {
  if ($Node -is [System.Collections.IDictionary]) {
    foreach ($entry in $Node.GetEnumerator()) {
      $path = if ($Prefix) { "$Prefix/$($entry.Key)" } else { [string]$entry.Key }
      Get-LeafPath $entry.Value $path
    }
    return
  }
  if ($Node -is [System.Collections.IList] -and $Node -isnot [string] -and -not (Test-ScalarList $Node)) {
    foreach ($item in $Node) { Get-LeafPath $item $Prefix }
    return
  }
  $Prefix
}

function ConvertTo-PathPattern([string[]]$Segments, [string]$Rename) {
  $parts = [System.Collections.Generic.List[string]]::new()
  for ($i = 0; $i -lt $Segments.Count; $i++) {
    $segment = $Segments[$i].Replace("[]", "")
    if ($i -eq $Segments.Count - 1 -and $Rename) { $segment = $Rename }
    $parts.Add($(if ($segment -eq "*") { "[^/]+" } else { [regex]::Escape($segment) }))
  }
  return "^" + ($parts -join "/") + "$"
}

function Test-AmountInText([string]$Amount, [string]$Text) {
  $short = ([decimal]::Parse($Amount, $Invariant)).ToString($Invariant).TrimEnd("0").TrimEnd(".")
  foreach ($form in @($Amount, $short)) {
    if ([regex]::IsMatch($Text, '(?<![\d.])' + [regex]::Escape($form) + '(?!\d)')) { return $true }
  }
  return $false
}

$DerivedPattern = @{
  "C-RUNWAY" = @('^below_limit_(before|after)$', '^look_ahead_at_create/(quote_status|below_limit|left_covers_one_instance|left_covers_two_instances)$')
  "C-STOP"   = @('^(limit_seen_t_ms|used_at_or_above_limit_at_stop|cap_overshoot_percent|overshoot_share_of_bound|bound_rule)$', '^look_ahead_at_create/(quote_status|below_limit|left_covers_one_instance|left_covers_two_instances)$')
  "D1"       = @('^[^/]+/(sum_within_tolerance|quote_and_instance_agree|line_tolerance_rule)$')
  "D2"       = @('^(usage_total_matches_charges|usage_difference_is_zero|account_change_matches_charges|account_change_difference_is_zero|three_way_match)$')
}

$tag = "a1b2c3d4"
$cap = Get-RandomAmount 50 90
$overshoot = Get-RandomAmount 1 3
$bound = $overshoot + (Get-RandomAmount 5 9)
$used = $cap + $overshoot
$capLeft = Get-RandomAmount 4 8
$oneInstance = $capLeft - (Get-RandomAmount 1 2)
$twoInstances = $capLeft + (Get-RandomAmount 1 2)
$lineAmount = Get-RandomAmount 1 4
$tolerance = [decimal]0.000001
$served = @($cap, $overshoot, $bound, $used, $capLeft, $oneInstance, $twoInstances, $lineAmount) | ForEach-Object { Format-Amount $_ }

$secretValues = @(
  "sk-devup-$(New-Guid)"
  "10.20.30.40"
  "someone@example.com"
  "gpu_9f8e7d6c5b4a"
  "req_0123456789abcdef"
  "cat-$tag-f1"
  "cat-$tag-c1"
  "secret-host.example.com"
)

$private = [ordered]@{
  meta             = [ordered]@{
    tool                     = "compute-api-test"
    version                  = "1.0.0"
    mode                     = "full"
    date                     = [datetime]::new(2026, 12, 18, 10, 0, 0, [DateTimeKind]::Utc)
    run_tag                  = $tag
    script_sha256            = "0" * 64
    api_base                 = "https://api.example.invalid"
    sdk_free                 = $true
    powershell               = "7.4.0"
    gpu_type_id              = $secretValues[3]
    gpu_type_name            = "Example GPU"
    template_name            = "Example template"
    environment              = [ordered]@{ device = "Example GPU"; cuda = "12.8"; torch = "2.8.0"; driver = "570.1"; os = "secret-host.example.com" }
    fleet_size               = 3
    automatic_delete_minutes = 40
    wall_clock_limit_minutes = 240
    minimum_running_minutes  = $null
    completed                = $true
    mechanics                = [ordered]@{ RateMarginMs = 250; ReadCallsA1 = 200; SecretThing = (Format-Amount $cap) }
    preflight                = [ordered]@{
      gates = @(
        [ordered]@{ gate = "budget"; ok = $true; detail = "budget $(Format-Amount $cap) covers the maximum" }
        [ordered]@{ gate = "fleet key cap"; ok = $false; detail = "cap $(Format-Amount $capLeft)" }
      )
      cost  = [ordered]@{ settlement_wait_minutes = 3; maximum_dzd = (Format-Amount $used) }
    }
  }
  scenarios        = @(
    [ordered]@{
      name        = "A1 latency"; status = "PASS"; ms = 1234; request_ids = @($secretValues[4])
      observed    = [ordered]@{
        key               = "read-only"
        sequential        = [ordered]@{ samples = 3; p50_ms = 1.23456789; samples_ms = @(1.23456789, 2.5, 3); per_endpoint = [ordered]@{ "GET limits" = [ordered]@{ samples = 3; p50_ms = 2 } } }
        rate_headers_seen = $true
        spending_cap_dzd  = (Format-Amount $cap)
        api_key           = $secretValues[0]
      }
    }
    [ordered]@{
      name     = "A2 error contract"; status = "PASS"; ms = 10
      observed = [ordered]@{
        requests = 1; as_expected = 1; answers_5xx = 0
        answers  = @([ordered]@{ request = "no key"; status = 401; code = "invalid_api_key"; request_id = $secretValues[4]; request_id_present = $true; expected_status = 401; expected_code = "invalid_api_key"; as_expected = $true; message = $secretValues[2] })
      }
    }
    [ordered]@{
      name     = "B2 time to running"; status = "PASS"; ms = 20
      observed = [ordered]@{
        instances = [ordered]@{ "#1" = [ordered]@{ status = "running"; t1_ms = 900; t2_ms = 30000; id = $secretValues[3]; connection = [ordered]@{ host = $secretValues[7]; ip = $secretValues[1]; port = 22022; user = "root" }; connection_offered = $true } }
      }
    }
    [ordered]@{
      name        = "C-RUNWAY look-ahead refusal"; status = "SKIPPED"; ms = 0; skip_reason = "minimum running time not given"
      observed    = [ordered]@{}
    }
    [ordered]@{
      name     = "C-STOP spending cap stop"; status = "PASS"; ms = 30
      observed = [ordered]@{
        create_status     = 201
        first_poll_at_cap = [ordered]@{ t_ms = 61000; used_dzd = (Format-Amount $used) }
        spending_cap_dzd  = (Format-Amount $cap)
        used_at_stop_dzd  = (Format-Amount $used)
        overshoot_dzd     = (Format-Amount $overshoot)
        bound_dzd         = (Format-Amount $bound)
        within_bound      = $true
        runway_at_create  = [ordered]@{ quote_status = 200; under_cap = $true; cap_left_dzd = (Format-Amount $capLeft); required_one_instance_dzd = (Format-Amount $oneInstance); required_two_instances_dzd = (Format-Amount $twoInstances) }
      }
    }
    [ordered]@{
      name     = "D1 quote equals charge"; status = "PASS"; ms = 40
      observed = [ordered]@{
        "cat-$tag-f1" = [ordered]@{ status = "terminated"; charge_lines = 2; net_difference_running_seconds = -0.705; difference_dzd = "0.000000"; tolerance_dzd = (Format-Amount $tolerance); expected_from_quote_dzd = (Format-Amount $lineAmount); expected_from_instance_price_dzd = (Format-Amount $lineAmount); lines = @([ordered]@{ type = "running"; seconds = 301; amount_dzd = (Format-Amount $lineAmount); within_tolerance = $true }) }
        "cat-$tag-c1" = [ordered]@{ status = "terminated"; charge_lines = 1; net_difference_running_seconds = 0.451; difference_dzd = (Format-Amount $lineAmount); tolerance_dzd = (Format-Amount $tolerance); expected_from_quote_dzd = (Format-Amount $lineAmount); expected_from_instance_price_dzd = (Format-Amount $cap) }
      }
    }
    [ordered]@{
      name     = "D2 three-way match"; status = "PASS"; ms = 50
      observed = [ordered]@{ all_settled = $true; charge_lines = 3; usage_minus_charges_dzd = "0.000000"; balance_minus_charges_dzd = "0.000000"; tolerance_dzd = (Format-Amount $tolerance); balance_label = "matches"; charges_total_dzd = (Format-Amount $lineAmount) }
    }
    [ordered]@{
      name     = "Z9 not a known scenario"; status = "PASS"; ms = 1
      observed = [ordered]@{ anything = (Format-Amount $cap); nested = [ordered]@{ value = $secretValues[0] } }
    }
  )
  cleanup          = [ordered]@{ ids = @($secretValues[3]) }
  cleanup_verified = $true
  summary          = [ordered]@{ scenarios = 8; pass = 7; fail = 0; inconclusive = 0; skipped = 1 }
}

$public = ConvertTo-PublicResult $private
$text = $public | ConvertTo-Json -Depth 40
$scenarioById = @{}
foreach ($s in $public["scenarios"]) { $scenarioById[$s["id"]] = $s }

Show-Check "the public document has exactly the documented top-level fields" ((@($public.Keys) -join ",") -eq "format,tool,run,preflight,summary,scenarios,dropped_fields") (@($public.Keys) -join ",")
Show-Check "the format is compute-api-test.public/1" ($public["format"] -eq "compute-api-test.public/1")

$moneyKeys = @(Get-KeyName $public | Where-Object { $_ -match $MoneyKeyPattern } | Sort-Object -Unique)
Show-Check "no key of the public document matches the money key pattern" ($moneyKeys.Count -eq 0) ($moneyKeys -join ", ")

$longDecimals = [regex]::Matches($text, '\d+\.\d{5,}')
Show-Check "no number in the public document has 5 or more decimals" ($longDecimals.Count -eq 0) (@($longDecimals | ForEach-Object { $_.Value }) -join ", ")

$servedFound = @($served | Where-Object { Test-AmountInText $_ $text })
Show-Check "no amount of the private document appears in the public document" ($servedFound.Count -eq 0) ($servedFound -join ", ")

foreach ($value in $secretValues) {
  Show-Check ("the value '{0}' does not reach the public document" -f ($value -replace 'sk-devup-.*', 'sk-devup-<key>')) (-not $text.Contains($value))
}
Show-Check "no sk-devup- text in the public document" (-not $text.Contains("sk-devup-"))
Show-Check "no IPv4 address in the public document" ($text -notmatch '\b\d{1,3}(\.\d{1,3}){3}\b')
Show-Check "no e-mail address in the public document" ($text -notmatch '[\w.+-]+@[\w-]+\.[\w.]+')

$closureMisses = [System.Collections.Generic.List[string]]::new()
foreach ($s in $public["scenarios"]) {
  $id = $s["id"]
  $patterns = [System.Collections.Generic.List[string]]::new()
  if ($PublicField.Contains($id)) {
    foreach ($spec in $PublicField[$id]) { foreach ($field in (Expand-FieldSpec $spec)) { $patterns.Add((ConvertTo-PathPattern $field.Segments $field.Rename)) } }
  }
  if ($DerivedPattern.ContainsKey($id)) { foreach ($p in $DerivedPattern[$id]) { $patterns.Add($p) } }
  foreach ($path in @(Get-LeafPath $s["observed"] "")) {
    if (-not $path) { continue }
    $hit = $false
    foreach ($p in $patterns) { if ($path -match $p) { $hit = $true; break } }
    if (-not $hit) { $closureMisses.Add("$id/$path") }
  }
}
Show-Check "every observed field of the public document is in the allowlist or a documented derived field" ($closureMisses.Count -eq 0) ($closureMisses -join ", ")

$gateShapes = (@($public["preflight"]["gates"] | ForEach-Object { @($_.Keys) -join "," }) | Sort-Object -Unique) -join ";"
Show-Check "a scenario with no allowlist entry publishes no observed field" ($scenarioById["Z9"]["observed"].Count -eq 0)
Show-Check "dropped_fields counts the fields left out" ($public["dropped_fields"] -gt 0) ([string]$public["dropped_fields"])
Show-Check "a gate publishes only its name and result" ($gateShapes -eq "gate,passed") $gateShapes
Show-Check "a failed gate stays failed" ($public["preflight"]["gates"][1]["passed"] -eq $false)
Show-Check "mechanics are renamed and unknown ones are left out" (((@($public["run"]["mechanics"].Keys)) -join ",") -eq "sequential_reads,reset_margin_ms") ((@($public["run"]["mechanics"].Keys)) -join ",")
Show-Check "the run date is an ISO UTC text" ($public["run"]["date"] -eq "2026-12-18T10:00:00Z") ([string]$public["run"]["date"])
Show-Check "summary.skipped is carried" ($public["summary"]["skipped"] -eq 1)
Show-Check "a SKIPPED scenario keeps its reason" ($scenarioById["C-RUNWAY"]["status"] -eq "SKIPPED" -and $scenarioById["C-RUNWAY"]["skip_reason"] -eq "minimum running time not given")
Show-Check "the pass rule comes from the fixed table" ($scenarioById["A1"]["pass_rule"] -eq $PublicPassRule["A1"])
Show-Check "floats are rounded to 4 decimals" ($scenarioById["A1"]["observed"]["sequential"]["p50_ms"] -eq 1.2346 -and $scenarioById["A1"]["observed"]["sequential"]["samples_ms"][0] -eq 1.2346)
Show-Check "A1 key is published as key_role" ($scenarioById["A1"]["observed"]["key_role"] -eq "read-only" -and -not $scenarioById["A1"]["observed"].Contains("key"))
Show-Check "A1 rate_headers_seen is published as limit_headers_seen" ($scenarioById["A1"]["observed"]["limit_headers_seen"] -eq $true)
Show-Check "A2 publishes request_id_present, not the request id" ($scenarioById["A2"]["observed"]["answers"][0]["request_id_present"] -eq $true -and -not $scenarioById["A2"]["observed"]["answers"][0].Contains("request_id"))
Show-Check "B2 publishes connection_offered, not the connection" ($scenarioById["B2"]["observed"]["instances"]["#1"]["connection_offered"] -eq $true -and -not $scenarioById["B2"]["observed"]["instances"]["#1"].Contains("connection"))

$stop = $scenarioById["C-STOP"]["observed"]
$expectedPercent = [double][math]::Round($overshoot / $cap * 100, 2)
$expectedShare = [double][math]::Round($overshoot / $bound, 3)
Show-Check "C-STOP cap_overshoot_percent is overshoot / cap x 100, 2 decimals" ($stop["cap_overshoot_percent"] -eq $expectedPercent) ("{0} vs {1}" -f $stop["cap_overshoot_percent"], $expectedPercent)
Show-Check "C-STOP overshoot_share_of_bound is overshoot / bound, 3 decimals" ($stop["overshoot_share_of_bound"] -eq $expectedShare) ("{0} vs {1}" -f $stop["overshoot_share_of_bound"], $expectedShare)
Show-Check "C-STOP used_at_or_above_limit_at_stop is true when used >= cap" ($stop["used_at_or_above_limit_at_stop"] -eq $true)
Show-Check "C-STOP limit_seen_t_ms comes from the first poll at the cap" ($stop["limit_seen_t_ms"] -eq 61000)
Show-Check "C-STOP look-ahead: the part left covers one instance, not two" ($stop["look_ahead_at_create"]["left_covers_one_instance"] -eq $true -and $stop["look_ahead_at_create"]["left_covers_two_instances"] -eq $false)

$d1 = $scenarioById["D1"]["observed"]
Show-Check "D1 rows are keyed by role, not by instance name" (((@($d1.Keys)) -join ",") -eq "fleet-1,limit-test-1") ((@($d1.Keys)) -join ",")
Show-Check "D1 sum_within_tolerance is true for a zero difference" ($d1["fleet-1"]["sum_within_tolerance"] -eq $true)
Show-Check "D1 sum_within_tolerance is false for a difference above the tolerance" ($d1["limit-test-1"]["sum_within_tolerance"] -eq $false)
Show-Check "D1 quote_and_instance_agree follows the two expected sums" ($d1["limit-test-1"]["quote_and_instance_agree"] -eq $false -and $d1["fleet-1"]["quote_and_instance_agree"] -eq $true)
Show-Check "D1 keeps the net difference in seconds" ($d1["fleet-1"]["net_difference_running_seconds"] -eq -0.705)

$d2 = $scenarioById["D2"]["observed"]
Show-Check "D2 three_way_match is true when both differences are zero and the label matches" ($d2["three_way_match"] -eq $true -and $d2["usage_difference_is_zero"] -eq $true -and $d2["account_change_difference_is_zero"] -eq $true)

$private["scenarios"][6]["observed"]["balance_label"] = "differs"
$private["scenarios"][6]["observed"]["usage_minus_charges_dzd"] = (Format-Amount $lineAmount)
$second = ConvertTo-PublicResult $private
$d2b = @($second["scenarios"] | Where-Object { $_["id"] -eq "D2" })[0]["observed"]
Show-Check "D2 three_way_match is false when the usage total or the account change differ" ($d2b["three_way_match"] -eq $false -and $d2b["usage_total_matches_charges"] -eq $false -and $d2b["account_change_matches_charges"] -eq $false)

$ruleFigures = @($PublicPassRule.GetEnumerator() | Where-Object { $_.Value -match '\d+\.\d+|(?i)dzd' } | ForEach-Object { $_.Key })
Show-Check "no pass rule holds a decimal figure or a currency" ($ruleFigures.Count -eq 0) ($ruleFigures -join ", ")
$moneyRenames = @($PublicField.Keys | ForEach-Object { $PublicField[$_] } | Where-Object { $_ -match '=>' } | ForEach-Object { ($_ -split "=>")[1] } | Where-Object { $_ -match $MoneyKeyPattern })
Show-Check "no renamed allowlist field matches the money key pattern" ($moneyRenames.Count -eq 0) ($moneyRenames -join ", ")
Show-Check "the allowlist and the pass rules cover the same scenario ids" (((@($PublicField.Keys) | Sort-Object) -join ",") -eq ((@($PublicPassRule.Keys) | Sort-Object) -join ","))

Show-Result
if ($script:Failed -gt 0) { exit 1 }
exit 0
