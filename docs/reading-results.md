# Reading the results

## The three files

Every run writes to `-OutDir` (default `./out`), with `<tag>` the run tag:

| File | Written by | Contains | Share it? |
|---|---|---|---|
| `private-<tag>.json` | the script | Every observation, including the amounts read from your account: quotes, caps, used amounts, charge lines, the usage total and the balance difference. Also each scenario's `expected` text, `notes` and request ids, and the detail text of each gate. | Never. It is git-ignored in this repo. |
| `public-<tag>.json` | the script, through `lib/redact.ps1` | The allowlisted fields below. Money is turned into a boolean, a ratio or a number of seconds. | Yes, if you want to. Check it first with `offline/redaction-tests.ps1`. |
| `manual-gpu-<tag>.jsonl` | you, through the SSH commands at the pause | One bench.py line per instance: clocks, GPU name, versions and the benchmark samples. | It holds no amounts. |

The first console line of every run, repeated at the end, is:

```text
The private file <path> contains amounts from your account. Do not publish it.
```

Keys are in neither file. Instance hosts, ports and users are in neither file.

The script also writes the public JSON text to its output stream, as its only output object, so a pipeline gets the safe file:

```powershell
$public = ./compute-api-test.ps1 -Mode free | ConvertFrom-Json
```

## Statuses

| Status | Used when |
|---|---|
| `PASS` | The scenario's pass rule held. |
| `FAIL` | The pass rule did not hold. |
| `INCONCLUSIVE` | The scenario ran but could not decide. Examples: an instance it needed was not created or not running; the pause left no time for the manual GPU step, or a bench.py line is missing; an instance did not settle before the wall-clock limit; the cap was not reached before the limit-test instance ended; other instances or balance movements on the account during the run may explain a billing difference; A1 got a 429 after pacing, so the pacing could not be proven. |
| `SKIPPED` | C-RUNWAY, when the minimum running time is left empty. The entry carries `skip_reason: "minimum running time not given"`. |

A scenario that cannot run at all is left out of both files and named on the console with the reason, for example E5 without a switched-off key, or C3 when the limit-test instance was never created.

INCONCLUSIVE is never counted as a pass. It means: look at the `notes` in the private file, fix the cause, and run again.

## Exit codes

| Code | When |
|---|---|
| 0 | Completed with no FAIL (SKIPPED allowed), or `-Mode preflight` with every gate passed. |
| 1 | At least one FAIL, or a run that did not complete after YES or in `-Mode free`. |
| 2 | A bad parameter, such as an unknown parameter, an unknown mode or a run tag that is not 8 lower-case hex characters. |
| 3 | Stopped before YES: a gate failed, YES was not typed, or an input was not accepted. Also a failed free pre-flight in `-Mode free`. Nothing was created. |
| 4 | The cleanup was not verified. Check your instances now; see [safety.md](safety.md#check-that-nothing-is-left). |

## The public file

Top level:

```text
format          "compute-api-test.public/1"
tool            name, version, script_sha256
run             tag, mode, date, powershell, api_base, sdk_free,
                gpu_type_name, template_name, fleet_size,
                automatic_delete_minutes, wall_clock_limit_minutes, settlement_wait_minutes,
                minimum_running_minutes (null when skipped),
                versions (python, torch, cuda, cudnn, driver), device,
                completed, cleanup_verified, exit_code, mechanics
preflight       gates[]: gate, passed
summary         scenarios, pass, fail, inconclusive, skipped
scenarios[]     id, name, status, skip_reason, pass_rule, duration_ms, observed
dropped_fields  the number of fields left out by the allowlist
```

- `pass_rule` is a fixed text per scenario id, with no figure.
- `preflight.gates[]` keeps the gate name and whether it passed. The detail line is dropped, because it holds amounts.
- Instance ids, request ids, charge-line ids, hosts, ports, users, notes and instance names are never copied. Instances appear by role: `#1` to `#N` for the fleet, and in D1 `fleet-1` to `fleet-N` and `cap-1`.
- Every float is rounded to at most 4 decimals; percentages to 2, ratios to 3. A number with 5 or more decimals cannot appear, which is one of the checks of `offline/redaction-tests.ps1`.

### Derived fields

These are computed from amounts in memory. Only the result is written.

| Scenario | Field | Meaning |
|---|---|---|
| C-RUNWAY | `below_limit_before`, `below_limit_after` | The key's used amount was below its cap before and after the create. |
| C-RUNWAY | `look_ahead_at_create` | At the create: `quote_status` (the HTTP status of the quote read for it), `below_limit`, `left_covers_one_instance` and `left_covers_two_instances` (whether the cap left covered the minimum running time of one and of two instances). Booleans and a status only, no amount. Absent when C-RUNWAY is SKIPPED. |
| C-RUNWAY | `left_covers_one_instance`, `left_covers_two_instances` | The cap left covered the minimum running time of one instance, of two. |
| C-STOP | `used_at_or_above_limit_at_stop` | At the stop, the used amount was at or above the cap. |
| C-STOP | `cap_overshoot_percent` | (used at the stop − cap) / cap × 100. |
| C-STOP | `overshoot_share_of_bound` | The overshoot divided by the allowed bound of one billing cycle. Below 1 means within the bound. |
| C-STOP | `look_ahead_at_create` | At the create: the quote status, whether the key was below its cap, and whether the cap left covered one and two instances. |
| C-STOP | `bound_rule` | How the bound is computed, in words. |
| D1 | `sum_within_tolerance` | The sum of the instance's lines is within the sum of their tolerances. |
| D1 | `quote_equals_instance_price` | The quote and the price shown on the instance give the same expected sum. |
| D1 | `line_tolerance_rule` | The tolerance rule, in words. |
| D2 | `usage_total_matches_charges` | The usage total minus the charge lines is zero within the tolerance. |
| D2 | `account_change_matches_charges` | The balance change minus the charge lines is zero within the tolerance. |
| D2 | `three_way_match` | Both of the above. |

### Fields copied as they are

The authoritative list is the `$PublicField` table in `lib/redact.ps1`. `offline/redaction-tests.ps1` fails on any published field that is neither in it nor one of the derived fields above. In short:

| Scenario | Fields |
|---|---|
| A1 | `key_role`; `sequential` and `concurrency.level_5`, `level_10`: samples, p50_ms, p95_ms, p99_ms, max_ms, non_2xx, samples_ms, per_endpoint; `rate_limited_429`, `other_non_2xx`, `paced_waits`, `paced_waits_ms`, `pace_probes`, `pace_probe_429`, `limit_headers_seen`, `clock_offset_ms` |
| A1-LIMIT | `sent`, `probe_status`, `limit_header`, `remaining_at_start`, `wave_size`, `send_ceiling`, `sends`, `answers_2xx`, `answers_429`, `other_non_2xx`, `first_429_at_send`, `codes_not_rate_limit_exceeded`, `answers_429_without_limit_headers`, `answers_429_without_retry_after`, `wait_ms`, `reads_after_reset`, `first_read_after_reset_status` |
| A2 | `requests`, `as_expected`, `answers_5xx`, `answers[]` (request, status, code, expected status and code, as_expected) |
| A3 | `answers_checked`, `with_all_three_headers`, `missing`, `exempt_405`, `missing_examples`, `intentional_429` |
| A4 | `refused_as_documented`, `cases[]` (case, status, code, CORS header absent, expected, as_expected, skipped) |
| E3, E5, E6, E7 | status and code of each request; E6 the state of `#1` after; E7 whether each answer equals the unknown-id answer, the list count, and whether `#1` and its charge lines were unchanged |
| B1, E1 | status, code, replay flag and timing of each send; ids seen; list by name; the charge check |
| B2 | per instance: status, T1 and T2 in ms, `auto_terminate_at`, `started_at`, `connection_offered`, `connection_valid` (a plain host name or address, user and port); poll interval |
| B3 | the manual file check; the pause; per instance: clocks, time to first GPU compute, manual step ms, device, `nvidia_smi`, versions, `matches_gpu_type` |
| B4 | per instance: settings, BF16 median and CV, copy and transfer medians, CUDA init ms, peak memory, raw samples; spread between instances |
| B5, B6, E2 | status, code, instance status and timing of each request; for E2 the charge check against `ended_at` |
| C2, C3 | status and code |
| C-STOP | create status, poll times, `limit_seen_t_ms`, `stopped_seen_t_ms`, `waited_after_limit_ms`, `gap_seconds_upper_bound`, `within_bound`, the running-line lengths, the charge check |
| B7 | `auto_terminate_at`, `ended_at`, the gaps in seconds, polls, `lag_bound_seconds` |
| D1 | per instance: settlement, charge-line count, seconds, `net_difference_seconds`, `net_difference_running_seconds`, `lines_outside_tolerance`, and each line's type, period, seconds and deviation in seconds |
| D2 | the window, `all_settled`, the line count, the usage status, other instances in the window, volumes |
| E4 | per key: list status and completeness; per instance: status and whether it ended; `not_ended` |

## Comparing runs

- Compare `tool.version` and `tool.script_sha256` first: a different script may measure differently. `script_sha256` is the SHA-256 of a list of lines `<path> <sha256>`, one for `compute-api-test.ps1` and one per `lib/*.ps1` in name order, so it changes when any of them changes.
- Compare `run.mechanics`: they are the settings of [methodology.md](methodology.md).
- Our published files carry `tool.version` `0.9.0-internal`. They were written by the internal version of this script, through the same public writer.
