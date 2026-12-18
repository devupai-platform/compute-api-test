# Scenarios

Every scenario of `compute-api-test.ps1`, grouped by what it checks. Each one has a fixed pass rule, written before the run, and one of four statuses: PASS, FAIL, INCONCLUSIVE or SKIPPED (see [reading-results.md](reading-results.md)). A step is never sent again to get a better number. A create is sent again only with the same `Idempotency-Key` and the same body.

Paths are relative to `/v1/compute` unless they start with `/v1/user`. Instances are named by role: `#1` to `#N` are the fleet instances, created with the fleet key. The limit-test instance is created with the limit-test key.

| Role | Created in | Used by |
|---|---|---|
| `#1` | B1 | B2 to B5, E6, E7, then deleted three times in B6 |
| `#2` | E1 | B2 to B5, then E2 |
| `#3` | B1, beside the storm | B2 to B5, then left to its timer in B7 |
| `#4` to `#N` | B1, when the fleet size is above 3 | B2 to B5, deleted once each in B6 |
| limit-test | C-STOP | C-RUNWAY, C2, C3 |

## Id changes

Earlier versions of this tool used the id E3 for four scenarios. 1.0.0 gives each its own id:

| Old name | New id and name |
|---|---|
| E3 unknown instance id | E3 unknown instance id (unchanged) |
| E3 switched-off key | E5 switched-off key |
| E3 read-only custom key | E6 read-only custom key |
| E3 cross-account isolation | E7 cross-account isolation |
| C1 spending cap stop | C-STOP spending cap stop |

## Free scenarios

These run in `-Mode free`, and all but A1-LIMIT also run at the start of `-Mode full`. They create nothing. A1-LIMIT runs in `-Mode free` only, last, because it uses up the read limit.

A full run sends them in this order: A1, A2, A3, A4, E5, E3, B1, E1, B2, the manual GPU step, B3, B4, E6, E7, B5, B6, E2, C-STOP (with C-RUNWAY inside it), C2, C3, B7, D1, D2, then the cleanup and E4.

### A1 latency

- **Rule.** 200 sequential reads rotating `GET /gpu-types`, `GET /limits` and `POST /quotes`, then 60 requests at 5 and at 10 in parallel. Before every read and every parallel level, the script waits until the live `X-RateLimit-*` headers of the read class leave room for it. Every answer is 2xx. p50, p95, p99 and max are reported per level and per endpoint. A 429 after pacing, missing rate headers or a level that could not be sent make it INCONCLUSIVE: the pacing could not be proven. Any other non-2xx answer is a FAIL.
- **Fields read.** The time of each answer, `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset` and the `Date` header.
- **Why it matters.** These are the reads a client sends most often: the catalog, the limits, a quote. The numbers tell you what to expect from one client, sequential and in parallel, while staying inside the documented limit.

### A1-LIMIT rate limit enforced

- **Rule.** After A1, `GET /gpu-types` is sent by parallel workers faster than the read window allows, in waves of a tenth of the limit (at most 20 in flight), at most two limits plus one wave in total, and stops at the first answer that is not 2xx. At least one 429 `rate_limit_exceeded` comes back; every 429 carries `X-RateLimit-Limit`, `-Remaining`, `-Reset`, `Retry-After` and `retry-after-ms`; no answer is other than 2xx or 429. After waiting the delay of the first 429, the next read answers 200.
- **Fields read.** Status, `error.code`, the rate headers, `Retry-After`, `retry-after-ms`.
- **Why it matters.** A limit that is documented but not enforced, or enforced without telling the client how long to wait, breaks every retry loop. This shows the limit is real and the wait it gives is right.
- **Side effect.** It uses up your account's read limit until the window resets. The dashboard reads from the same limit, so its compute lists may answer 429 for that time.

### A2 error contract

- **Rule.** Every request below answers its documented status and stable `error.code`, with an `x-request-id`. 0 answers are 5xx.
- **The 23 requests** (sent with the fleet key; none can create anything):

  | Request | Expected |
  |---|---|
  | create with no body; create with a body that is not JSON | 400 `validation_error` |
  | create with no `Idempotency-Key`; create with a malformed one | 400 `idempotency_key_required` |
  | quote with an unknown field; quote that is not JSON; quote with no body | 400 `validation_error` |
  | quote with an unknown GPU type | 400 `invalid_gpu` |
  | get, delete, stop, start, credentials and charges of an unknown instance id | 404 `not_found` |
  | get of a malformed instance id | 400 `validation_error` |
  | get of an unknown volume id | 404 `network_volume_not_found` |
  | get of a malformed volume id | 400 `validation_error` |
  | `PUT /instances`; `PATCH /limits` | 405 `method_not_allowed` |
  | name filter of 51 characters; status filter `stopping` | 400 `validation_error` |
  | `include` value not accepted on `GET /gpu-types` | 400 `validation_error` |
  | `GET /usage` with a `start_time` that is not Unix seconds | 400 `validation_error` |

- **Why it matters.** Code that handles errors branches on `error.code`. A code that changes, or a 500 where a 400 belongs, turns a clear mistake into a retry loop.

### A3 rate headers

- **Rule.** `X-RateLimit-Limit`, `-Remaining` and `-Reset` are present on every A1 and A2 answer counted in a rate class, that is every answer but the 405s. No 429 is caused on purpose.
- **Fields read.** The three headers on answers already received. A3 sends no request of its own.
- **Why it matters.** A client can only pace itself if every answer tells it where it stands.

### A4 key isolation

- **Rule.** All 6 cases are refused with the documented code, and no compute answer carries `Access-Control-Allow-Origin`.

  | Case | Expected |
  |---|---|
  | model key on `GET /limits` | 403 `compute_key_required` |
  | compute key on `GET /v1/user/balance` | 401 `invalid_api_key` |
  | read-only key creating an instance | 403 `compute_scope_insufficient` |
  | no key on `GET /limits` | 401 `missing_api_key` |
  | stop with a `Cookie` header | 403 `forbidden_origin` |
  | `OPTIONS /instances` with an `Origin` | 204, no CORS headers |

- The read-only case reuses the read-only key's probe from the pre-flight; it is not sent twice. On the model route, `Access-Control-Allow-Origin` is recorded but not judged: model routes keep their own browser CORS by design.
- In `-Mode free` the model key is optional. Without it, the first case is reported with `skipped: true`, and A4 passes when every case that ran is as expected.
- **Why it matters.** A compute key leaked into a browser, or a model key used where a compute key belongs, must fail closed.

### E3 unknown instance id

- **Rule.** `GET`, stop and `DELETE` of an instance id with the right shape that does not exist all answer 404 `not_found`.
- **Why it matters.** No instance is reachable by guessing an id.

## Isolation with optional keys

### E5 switched-off key

- **Rule.** A compute key switched off in the dashboard answers 401 `invalid_api_key` on `GET /limits`.
- **Needs.** The switched-off key. Without it, E5 is left out and named on the console.
- **Why it matters.** Switching a key off is how you stop a leaked key. It must work at once.

### E6 read-only custom key

- **Rule.** With a Custom key that has Read on Instances: a create probe, a stop of `#1` and a `DELETE` of `#1` each answer 403 `compute_scope_insufficient`, and `#1` is still running afterwards.
- **Needs.** The instances-read-only key. Its scope is also a pre-flight gate.
- **Why it matters.** Give a monitoring job a key that can read instances but never change them.

### E7 cross-account isolation

- **Rule.** With a Read only key of a second account: `GET`, stop, `DELETE` and the charges of `#1` each answer exactly as an unknown id does, with the same status and code (404 `not_found`, or 403 `compute_scope_insufficient` for stop and `DELETE`, since the key is Read only). The second account's list holds none of your instances. Afterwards, `#1`'s state and its existing charge lines are unchanged, read with the fleet key. New running charge lines of `#1` between the two reads are its normal billing.
- **Needs.** The second-account read-only key. A 401 on that key makes E7 INCONCLUSIVE.
- **Why it matters.** Another account cannot even learn that your instance exists.

## Fleet scenarios

These run in `-Mode full` after the YES prompt.

### B1 idempotency storm

- **Rule.** 10 creates of `#1` with one `Idempotency-Key` and one body are prepared, then sent at the same moment, together with the create of `#3` (and `#4` to `#N`), each with its own key. One id comes back for `#1`: one 201, the rest replays, 409 `duplicate_request` or 429, and every 201 and replay carries that id. `GET /instances?name=` lists exactly one `#1`. `#1`'s key with another body answers 422 `idempotency_key_reused`. After settlement, only that id carries charge lines.
- **Fields read.** Status, `error.code`, `id`, the `Idempotent-Replayed` header, the list by name, the charge lines.
- **Why it matters.** A client that retries a create after a timeout, or two workers that send the same job, must never pay for two instances.

### E1 lost answer then retry

- **Rule.** The create of `#2` is cancelled after it is sent, at half the shortest 201 seen so far and never before 200 ms, so its answer cannot arrive. It is sent again with the same `Idempotency-Key` and body until an answer, at most 60 times. The result is one 201, a replay when the first request reached the platform. `GET /instances?name=` lists exactly one `#2`, and after settlement one instance carries charge lines. If the first answer arrived before the cancel, or the retry was not a replay, E1 is INCONCLUSIVE.
- **Fields read.** Status, `error.code`, `Idempotent-Replayed`, `id`, the list by name, the charge lines.
- **Why it matters.** This is the failure a network causes every day: the request went through, the answer did not. Retrying with the same key must give you the instance you already have.

### B2 time to running

- **Rule.** Each created instance reaches `running` with its connection details. T1 (201 received) and T2 (`running` seen) are recorded in ms from T0 (create sent). The script also records whether `auto_terminate_at` equals `started_at` plus the automatic delete minutes. An instance that was not created is listed with its create answer and makes B2 INCONCLUSIVE for it, never FAIL for the others.
- **Fields read.** `status`, `connection`, `started_at`, `auto_terminate_at`.
- **Why it matters.** It is the wait between "create" and "I can use it". T2 is bounded by the poll interval; see [methodology.md](methodology.md).

### B3 time to first GPU compute

- **Rule.** For each running instance, the bench.py line shows the CUDA device found (T4) and a first GPU computation done (T5), on the GPU type ordered. T0 to T2 come from the script; T3 to T5 come from bench.py. Time to first GPU compute = T5 − T0. A missing file, a bad line, or a running instance with no line makes it INCONCLUSIVE.
- **Fields read.** The bench.py line: its clocks, `nvidia-smi` name, memory and driver, and the PyTorch, CUDA and cuDNN versions. The GPU name must match the GPU type ordered.
- **Why it matters.** Running is not the same as usable. This adds the part a user waits for after `running`. It includes the manual SSH step.

### B4 benchmark

- **Rule.** For each running instance, bench.py's line with the template's own PyTorch: a fixed BF16 matmul size, warm-up then measured rounds (median TFLOPS and coefficient of variation), a device memory copy, host-to-device and device-to-host transfers, CUDA init time and peak GPU memory, with the raw samples. The spread between the instances tested is reported.
- **Why it matters.** Three instances of one GPU type should perform the same. A large spread means you cannot plan on the number.

### B5 stop and start the fleet

- **Rule.** Stop every fleet instance at once and wait for `stopped`, then start them all at once and wait for `running`. The time of each transition is recorded. `auto_terminate_at` does not change.
- **Why it matters.** Stopping is how you save money between jobs. It must be quick, and it must not move the auto-delete time.

### B6 delete three times

- **Rule.** `#1` is deleted three times. Every answer is 200; the first leaves it `terminating` or `terminated`, the next ones leave it ended. `#4` to `#N` are deleted once each: 200, `terminating` or `terminated`.
- **Why it matters.** A retried delete must be safe: no error, no second charge.

<a id="e2"></a>

### E2 stop and delete at the same moment

- **Rule.** A stop and a `DELETE` of `#2` are sent at the same moment. The `DELETE` answers 200; the stop answers 200 or 409 `invalid_instance_state`. A 503 is not an accepted answer. `#2` ends `terminating` or `terminated`, not running or stopped. After settlement, no running charge line of `#2` starts after its `ended_at`.
- **Why it matters.** Two parts of one system often act on the same instance at once. "Try again later" on a stop that can no longer apply is wrong, and a client that obeys it retries for nothing. The A40 run got exactly that answer; see the README.

## Money guards

### C-RUNWAY look-ahead refusal

- **Rule.** While the limit-test instance runs and the limit-test key is below its cap, a second create of the same configuration with the limit-test key answers 402 `budget_exhausted`: the cap left cannot cover the minimum running time of both instances. The key is below its cap before and after the create, so the refusal is the look-ahead's and not the cap's. `GET /instances?name=` lists nothing for that name. If the create is accepted by mistake, the instance is deleted at once.
- **Needs.** The minimum running time of a capped key, typed at the prompt. The platform does not publish it yet. When it is left empty, C-RUNWAY is `SKIPPED (minimum running time not given)`.
- **INCONCLUSIVE when** the key was not below its cap before and after, the create answered 503, or at the moment of the create the cap left did cover both instances.
- **Why it matters.** A cap that only acts after the money is spent lets a new instance start that the cap cannot pay for. This shows the cap looks ahead.

### C-STOP spending cap stop

- **Rule.** The create with the limit-test key answers 201. The instance and `GET /limits` are polled. Once the key's used amount reaches its cap, the platform stops the instance within the lag. At the stop, the used amount is at or above the cap, and the overshoot is at most one billing cycle at the running rate, computed from the instance's own charge lines. After settlement, no running charge line ends after the stop was seen. The time from the cap seen reached to the stop is recorded; it is an upper bound, since both are seen at a poll.
- **Fields read.** `status`, the key's cap and used amount from `GET /limits`, the charge lines.
- **Published as.** `cap_overshoot_percent` (overshoot / cap × 100), `overshoot_share_of_bound` and booleans. No amount.
- **Why it matters.** This is the guarantee behind giving a capped key to a script or an AI agent: what it can spend stops close to the cap, and the excess is bounded and known.

### C2 refused at the cap

- **Rule.** At the cap, a create and a start with the limit-test key both answer 402 `budget_exhausted`.
- **Why it matters.** A key at its cap must not be able to start anything, new or stopped.

### C3 delete at the cap

- **Rule.** At the cap, a `DELETE` with the limit-test key answers 200.
- **Why it matters.** A delete is never capped. You can always stop paying.

## Time and billing

### B7 automatic delete

- **Rule.** `#3` is never deleted by the script. It ends by itself at its `auto_terminate_at` or shortly after: `ended_at` is not before `auto_terminate_at`, and the gap is at most the lag.
- **Fields read.** `status`, `auto_terminate_at`, `ended_at`.
- **Why it matters.** The timer is your last guard when everything else fails: your code, your computer, your network.

### D1 quote equals charge

- **Rule.** For each instance, once settled, every charge line equals its price from the quote (running or stopped, per hour) times its own period, within the line tolerance. The sum of the lines is within the sum of the line tolerances. The net difference is reported in seconds of time. All money arithmetic is done in `[decimal]`.
- **Line tolerance.** The smallest amount the API reports, for a line whose period is given in ms. A line whose period is shown in whole seconds also allows one second at its own rate, since the seconds are rounded.
- **Why it matters.** It proves the per-second billing does what the quote says, line by line.

### D2 three-way match

- **Rule.** The sum of all charge lines of the run equals the `GET /v1/compute/usage` total for the run's window, within the tolerance per line. The account balance before minus after, read with the model key on `GET /v1/user/balance`, equals it too. A difference is INCONCLUSIVE, not FAIL, when other activity on the account (instances or volumes not of this run, or balance movements) may explain it.
- **Published as.** `usage_total_matches_charges`, `account_change_matches_charges` and `three_way_match`, as booleans.
- **Why it matters.** Three views of the same money, built by different parts of the system, must agree. When the balance change equals the charge lines, every first-hour hold taken at a create was released in full.

### E4 final sweep

- **Rule.** After the cleanup, every instance whose name carries the run tag, listed with the fleet key and with the limit-test key, is `terminating` or `terminated`.
- **Why it matters.** The run must leave nothing behind. When E4 cannot verify it, the script exits with code 4.
