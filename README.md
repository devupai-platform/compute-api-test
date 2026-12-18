<p align="center">
  <img src="docs/assets/banner.jpg" alt="DEVUP Compute API: manage cloud GPUs from code, with auto-delete timers, per-key spending caps and safe retries" width="100%">
</p>

# compute-api-test

Reproducible end-to-end tests for the DEVUP Compute API: idempotent creates, auto-delete, spending caps, billing reconciliation and GPU throughput.

<p>
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-blue"></a>
  <img alt="PowerShell 7.4+" src="https://img.shields.io/badge/PowerShell-7.4%2B-5391fe">
  <img alt="Offline tests: passing" src="https://img.shields.io/badge/offline%20tests-passing-brightgreen">
</p>

One PowerShell script, `compute-api-test.ps1`, runs up to 25 scenarios against the Compute API on your own account, with your own keys, and writes the evidence to JSON. It needs no SDK. The published results below come from the same scenarios, run by DEVUP on its own account.

## What this proves

- **A lost answer costs one instance, not two.** The answer to a create was cut off on purpose. Sent again with the same `Idempotency-Key`, the create was recovered in 4.7 s, and exactly one instance existed. [E1](docs/scenarios.md#e1-lost-answer-then-retry)
- **Billing adds up to the last digit.** The charge lines, the `GET /v1/compute/usage` total and the change in the account balance agreed with a difference of 0.000000. [D2](docs/scenarios.md#d2-three-way-match)
- **The spending cap holds.** The instance was stopped 0.75 % past the cap (one billing cycle). Before that, a second create that the rest of the cap could not cover for its minimum running time was refused before it started. [C-STOP](docs/scenarios.md#c-stop-spending-cap-stop), [C-RUNWAY](docs/scenarios.md#c-runway-look-ahead-refusal)
- **Auto-delete is on time.** An instance the script never deleted ended 64 s after its `auto_terminate_at`. [B7](docs/scenarios.md#b7-automatic-delete)
- **A stop during a delete is answered.** A stop and a delete sent at the same moment both answered 200. Neither answered 503 "try again later". [E2](docs/scenarios.md#e2)

## How a run works

Each mode stops at a different point. Only `-Mode full` creates instances, and only after every pre-flight gate passes and you type `YES`.

```mermaid
flowchart TD
    S([Start]) --> K[Read the keys, hidden]
    K --> M{"-Mode"}
    M -- free --> FP{"Read-only key refused a write?"}
    FP -- no --> X3
    FP -- yes --> F["A1, A2, A3, A4, E3, then A1-LIMIT<br/>reads and refusals only"]
    F --> FO[Write the private and public files]
    M -- "preflight (default)" --> P[Free reads and probes]
    M -- full --> P
    P --> G{"Every pre-flight gate passed?"}
    G -- no --> X3["Stop, exit 3<br/>nothing created"]
    G -- "yes, preflight mode" --> X0["Stop, exit 0<br/>nothing created"]
    G -- "yes, full mode" --> Y{"You type YES"}
    Y -- no --> X3
    Y -- yes --> SC["Run the scenarios in order<br/>every create sends auto_terminate_after_minutes"]
    SC --> PA["Pause: you run bench.py over SSH<br/>B3 and B4"]
    PA --> SC2[Remaining scenarios, billing checks]
    SC2 --> CL["Cleanup sweep: delete what has not ended<br/>E4 lists the run again"]
    CL --> FO
```

## Contents

- [How a run works](#how-a-run-works)
- [Safety first](#safety-first)
- [Requirements](#requirements)
- [Quick start](#quick-start)
- [Inputs reference](#inputs-reference)
- [Scenarios](#scenarios)
- [Our results (2026-12-18)](#our-results-2026-12-18)
- [Methodology](#methodology)
- [Reading the results](#reading-the-results)
- [Run it offline](#run-it-offline)
- [Honest limits](#honest-limits)
- [Troubleshooting](#troubleshooting)
- [Security](#security)
- [FAQ](#faq)
- [Contributing, license, links](#contributing-license-links)

## Safety first

`-Mode preflight` is the default. A run without `-Mode` reads, checks and prints, and creates nothing. `-Mode free` also creates nothing. Only `-Mode full` creates instances and costs money.

**What a full run creates.** N instances with the fleet key (N is 3 or more, 3 by default) and 1 with the limit-test key, all of the GPU type you choose, with a PyTorch template that offers SSH and a 20 GB container disk. Instance names start with `cat-<tag>-`, where `<tag>` is the run tag.

**The guards it always sets:**

- **Auto-delete on every instance.** Every create sends `auto_terminate_after_minutes` with the minutes you type. The platform deletes the instance at its `auto_terminate_at` even if the script, your computer or your network stops. A stopped instance is deleted at that time too.
- **A YES gate.** Nothing is created until you type `YES` at a prompt that states how many instances each key will create.
- **Pre-flight gates.** Before the YES prompt, free reads check your balance against the first-hour holds and the maximum, the live-instance limit, GPU stock, each key's cap and each key's access. Every gate is printed. One failed gate stops the run with exit code 3.
- **A wall-clock limit.** The run stops itself and cleans up when it reaches six times the automatic delete minutes.
- **A cleanup sweep at the end.** The script deletes every instance of the run that has not ended, then lists them again with both keys (scenario E4). It never touches an instance whose name does not carry the run tag.

The script's guards sit on top of the platform's own. Each layer stops something the others do not:

```mermaid
flowchart LR
    subgraph Script["This script"]
        direction TB
        A1G["Pre-flight gates<br/>balance, live limit, stock, caps, access"] --> A2G["YES prompt"]
        A2G --> A3G["Wall-clock limit<br/>6 x the automatic delete minutes"]
        A3G --> A4G["Cleanup sweep and E4"]
    end
    subgraph Platform["DEVUP platform"]
        direction TB
        B1G["Spending cap on the key<br/>stops the running instances it created"]
        B2G["auto_terminate_at on the instance<br/>deletes it, running or stopped"]
        B3G["Prepaid balance<br/>no create it cannot cover"]
    end
    Script --> Platform
```

**The worst-case cost.** The pre-flight computes a maximum, not an estimate, from the live quote of your configuration: the fleet size plus one (plus two when you give the minimum running time), times the sum of the running and the stopped hourly price, times the automatic delete minutes plus the lag minutes, divided by 60. The extra instances are the limit-test instance and, with C-RUNWAY, one more in case the look-ahead refusal wrongly accepts its create. The lag is the time the platform may take to stop an instance at the cap; the interval is not published, so the script takes the automatic delete minutes. The maximum bills every instance at both the running and the stopped price for that whole time, so it is well above what a normal run costs. It does not count extra instances the API might create by mistake in the scenarios that test exactly that (B1, E1, C2); give the fleet key a spending cap so they stay bounded too. The console prints the maximum, the estimate and your budget. The numbers stay on your screen and in the private file.

**Why the budget has no default.** You type it at a prompt, every run. There is no parameter for it, so it never lands in your shell history, and a run without it does not start. The `budget` gate passes only when the maximum is at or below it.

**Use capped keys.** Create the fleet key and the limit-test key in Cloud Compute, API keys, with a spending cap on each. The `fleet key cap` gate checks that the cap left covers the fleet's maximum. The limit-test key needs the smallest cap you can set, one that the limit-test instance reaches within half the automatic delete time; the `limit-test key spending limit` gate checks it. See [Spending cap](https://devupai.com/docs/compute/api/authentication#spending-cap).

**Ctrl+C.** Press it once. PowerShell runs the script's cleanup block, so the cleanup and the E4 sweep run before it exits; a second Ctrl+C stops the cleanup itself. If you close the window or kill the process, the cleanup does not run. Every instance still deletes itself at its `auto_terminate_at`.

**Check that nothing is left.** The last console lines give the E4 result, and exit code 4 means the cleanup was not verified. To check by hand, open My Compute in the dashboard, or list `GET /v1/compute/instances?status=running` and `?status=stopped` with the fleet key and look for names that start with `cat-<tag>-`.

### What the cap does not stop

A spending cap stops the running instances that its key created. It does not end your costs:

- After a cap stop, a stopped instance keeps billing its disk at the stopped rate until it is deleted.
- Network volumes are not deleted by the cap. Their data stays, and they keep billing storage.

```mermaid
stateDiagram-v2
    [*] --> pending: create
    pending --> running
    running --> stopped: cap reached, platform stops it
    stopped --> stopped: disk still billed at the stopped rate
    stopped --> terminated: auto_terminate_at, or your delete
    running --> terminated: auto_terminate_at, or your delete
    terminated --> [*]
```

Set a cap on the key **and** `auto_terminate_after_minutes` on every instance you create. The cap bounds what the key spends while instances run; the timer deletes the instance, stopped or not. [docs/safety.md](docs/safety.md) has the long version.

## Requirements

- **PowerShell 7.4 or later** on Windows, macOS or Linux. Nothing else is installed: the script uses the HTTP client built into PowerShell.
- **For `-Mode full` only:** an SSH client and the `bench/bench.py` file of this repo. The instance runs it; your computer only pipes it.
- **A DEVUP account** with:
  - the compute data terms accepted;
  - the first top-up done;
  - an SSH public key saved;
  - two-factor authentication on, which the dashboard asks for when you create a key with write access.

**Keys.** Compute API keys are created in Cloud Compute, API keys. The model key is a model API key.

| Role | Key | free | preflight, full |
|---|---|---|---|
| fleet | Compute API key, Full access, with a spending cap | required | required |
| limit-test | Compute API key, Full access, with the smallest spending cap | n/a | required |
| read-only | Compute API key, Read only | required | required |
| model | Model API key | optional | required |
| switched-off | Compute API key, switched off in the dashboard | n/a | optional (E5) |
| instances-read-only | Compute API key, Custom, Read on Instances | n/a | optional (E6) |
| second-account | Compute API key, Read only, of a second DEVUP account | n/a | optional (E7) |

The model key reads the account balance for the three-way match (D2) and checks that a model key is refused on a compute route (A4).

## Quick start

```powershell
git clone https://github.com/devupai-platform/compute-api-test
cd compute-api-test

pwsh -File ./compute-api-test.ps1 -Mode free
pwsh -File ./compute-api-test.ps1
pwsh -File ./compute-api-test.ps1 -Mode full
```

1. **`-Mode free`: run this first, it costs nothing.** It asks for the read-only key, the fleet key and, optionally, the model key. It runs A1 latency, A1-LIMIT, A2 error contract, A3 rate headers, A4 key isolation and E3 unknown id. Nothing is created and there is no YES prompt. Expect about 8 minutes: A1 and A1-LIMIT alone took 6.8 minutes in our run. A1-LIMIT goes last because it uses up your account's read limit until the window resets; close the dashboard while it runs.
2. **`-Mode preflight` (the default): free.** It asks every input of a full run, sends the free reads and probes, prints every gate with its result, the maximum and your budget, and stops before the YES prompt. Exit code 0 means no gate failed; gates the API cannot prove, such as `stock`, are printed as not proven.
3. **`-Mode full`: paid.** The same pre-flight, then the YES prompt, then every scenario but A1-LIMIT. About halfway through, the script pauses and prints one ready command per fleet instance for the manual GPU step:

   ```powershell
   Get-Content -Raw '<path>/bench/bench.py' | ssh -o StrictHostKeyChecking=accept-new -p <port> <user>@<host> 'python3 - --instance <n> --run-tag <tag>' | Add-Content -Encoding utf8NoBOM -Path '<path>/out/manual-gpu-<tag>.jsonl'
   ```

   Run each command in PowerShell 7, then press Enter. Our final run took about 55 minutes with a 40-minute automatic delete.

Every run starts with this line, and repeats it at the end next to both file paths:

```text
The private file <path> contains amounts from your account. Do not publish it.
```

## Inputs reference

Parameters:

| Parameter | Type | Default | Controls |
|---|---|---|---|
| `-Mode` | `preflight`, `full` or `free` | `preflight` | What runs and whether anything is created. |
| `-ApiBase` | URL | `https://api.devupai.com` | The API address. HTTPS is required, except on a loopback address (the offline tests). |
| `-RunTag` | 8 lower-case hex characters | random when omitted | The tag in instance names, `Idempotency-Key` values and file names. |
| `-OutDir` | path | `./out` | Where the private, public and manual GPU files go. Created when missing. |

Prompts, in order for preflight and full. Free mode asks only the read-only key, the fleet key and the model key, in that order. Keys are read hidden.

| Prompt | Modes | Required | Example | Controls |
|---|---|---|---|---|
| `Fleet key: compute API key with write access and a spending cap` | all | yes | (hidden) | The N fleet instances and most requests. |
| `Limit-test key: compute API key with write access and the smallest spending cap` | preflight, full | yes | (hidden) | The limit-test instance and C-RUNWAY, C-STOP, C2, C3. |
| `Read-only key: compute API key, Read only` | all | yes | (hidden) | A1 and A1-LIMIT in free mode, and the read-only refusal in A4. In full mode A1 uses the fleet key. |
| `Model key: model API key` | all | preflight, full: yes; free: Enter to skip | (hidden) | A4's model key case and the balance reads of D2. |
| `Budget for this run, in your account currency (it must cover the maximum, not the estimate)` | preflight, full | yes | `<your budget>` | The `budget` gate. No default. |
| `Automatic delete minutes for every instance` | preflight, full | yes | `40` | `auto_terminate_after_minutes` on every create, the lag and the wall-clock limit. |
| `GPU type search text` | preflight, full | yes | `RTX PRO 4000` | The GPU type of every instance, matched against the catalog. |
| `Fleet size (3 or more; Enter for 3)` | preflight, full | no | `3` | N, the fleet instances. |
| `Minimum running time of a capped key, in minutes (Enter to skip C-RUNWAY)` | preflight, full | no | Enter | Runs C-RUNWAY and its two gates. The platform does not publish this value yet; type it if you know it. |
| `Switched-off key (Enter to skip E5)` | preflight, full | no | (hidden) | E5. |
| `Instances-read-only key (Enter to skip E6)` | preflight, full | no | (hidden) | E6. |
| `Second-account read-only key (Enter to skip E7)` | preflight, full | no | (hidden) | E7. |
| `Type YES to create <N> instances with the fleet key and 1 with the limit-test key` | full | yes | `YES` | The only way past the pre-flight. |
| `Run the manual GPU step now, then press Enter` | full | yes | Enter | The end of the pause for B3 and B4. |

## Scenarios

A full run goes through the scenarios in this order. Later phases act on the instances earlier phases created, which is why a scenario cannot run alone.

```mermaid
flowchart TB
    P1["1 Reads and errors<br/>A1 A2 A3 A4 E5 E3"] --> P2["2 Fleet create<br/>B1 E1 B2"]
    P2 --> P3["3 Manual GPU step<br/>B3 B4"]
    P3 --> P4["4 Access<br/>E6 E7"]
    P4 --> P5["5 Lifecycle<br/>B5 B6 E2"]
    P5 --> P6["6 Money guards<br/>C-RUNWAY C-STOP C2 C3"]
    P6 --> P7["7 Timer<br/>B7"]
    P7 --> P8["8 Billing<br/>D1 D2"]
    P8 --> P9["9 Cleanup<br/>E4"]
```

Paths are relative to `/v1/compute` unless they start with `/v1/user`. Scenarios marked "free" run in `-Mode free`, and all of them but A1-LIMIT also run in `-Mode full`; the others run in `-Mode full` only. [docs/scenarios.md](docs/scenarios.md) gives each one with its rule, the fields it reads and why it matters.

| ID | What it does | Pass rule | API calls | Docs |
|---|---|---|---|---|
| A1 (free) | 200 paced sequential reads, then 60 requests at 5 and at 10 in parallel | every answer 2xx; p50, p95, p99 and max per level and per endpoint | `GET /gpu-types`, `GET /limits`, `POST /quotes` | [rate limits][rl] |
| A1-LIMIT (free) | Reads faster than the read window allows, until the first non-2xx | at least one 429 `rate_limit_exceeded`, each with the rate headers and `Retry-After`; no other non-2xx; the first read after the delay answers 200 | `GET /gpu-types` | [rate limits][rl] |
| A2 (free) | 23 bad requests on purpose | each answers its documented status and `error.code` with an `x-request-id`; 0 answers 5xx | instances, quotes, volumes, usage | [errors][err] |
| A3 (free) | Checks the headers of every A1 and A2 answer | `X-RateLimit-Limit`, `-Remaining`, `-Reset` on every answer in a rate class (all but the 405s) | none of its own | [rate limits][rl] |
| A4 (free) | Wrong key, no key, cookie, browser preflight | 6/6 refused with the documented code; no `Access-Control-Allow-Origin` on compute answers | `GET /limits`, `GET /v1/user/balance`, `POST /instances`, stop, `OPTIONS /instances` | [authentication][auth] |
| E3 (free) | GET, stop and DELETE of a well-formed id that does not exist | 404 `not_found` on all three | `GET`, `POST .../stop`, `DELETE /instances/{id}` | [instances][inst] |
| E5 | A switched-off key | 401 `invalid_api_key` | `GET /limits` | [authentication][auth] |
| E6 | A key with Read on Instances tries to create, stop and delete | 403 `compute_scope_insufficient` three times; instance #1 stays running | `POST /instances`, stop, `DELETE` | [access per area][area] |
| E7 | A key of a second account reads, stops, deletes and lists instance #1 | each answer equals the answer for an unknown id; the list holds none of your instances; #1 and its charge lines unchanged | `GET`, stop, `DELETE`, charges, `GET /instances` | [authentication][auth] |
| B1 | 10 parallel creates of #1 with one `Idempotency-Key` and one body | one instance id; one listed by name; the same key with another body answers 422 `idempotency_key_reused`; only that id has charge lines | `POST /instances`, `GET /instances?name=`, charges | [idempotency][idem] |
| E1 | Cancels the create of #2 after it is sent, then resends it | one 201 (a replay when the first reached the platform); exactly one listed by name; one instance with charge lines | `POST /instances`, `GET /instances?name=`, charges | [idempotency][idem] |
| B2 | Polls each instance from create to running | each reaches `running` with its connection details; time to 201 and to running recorded | `GET /instances/{id}` | [instances][inst] |
| B3 | Reads the bench.py line of each instance | CUDA found and a first GPU computation done, on the GPU type ordered | none (reads your manual file) | [instances][inst] |
| B4 | BF16 matmul, device copy and host transfers on each instance | a bench.py line per instance with median and CV; spread between instances | none (reads your manual file) | [gpu-bench][gpub] |
| B5 | Stops the whole fleet, then starts it | each reaches `stopped`, then `running`; `auto_terminate_at` unchanged | stop, start, `GET /instances/{id}` | [instances][inst] |
| B6 | Deletes #1 three times | 200 every time; the instance ends | `DELETE /instances/{id}` | [instances][inst] |
| E2 | Stop and DELETE of #2 at the same moment | DELETE 200; stop 200 or 409 `invalid_instance_state`, never 503; #2 ends; no running charge line starts after `ended_at` | stop, `DELETE`, charges | [instances][inst] |
| C-RUNWAY | A second create with the limit-test key while its first instance runs | 402 `budget_exhausted` while the key is below its cap before and after; nothing created | `GET /limits`, `POST /instances`, `GET /instances?name=` | [spending cap][cap] |
| C-STOP | Runs the limit-test instance until the cap is reached | the platform stops it; the overshoot is at most one billing cycle at the running rate; no running charge line after the stop | `POST /instances`, `GET /limits`, `GET /instances/{id}`, charges | [spending cap][cap] |
| C2 | A create and a start with the limit-test key at the cap | 402 `budget_exhausted` on both | `POST /instances`, start | [spending cap][cap] |
| C3 | A delete with the limit-test key at the cap | 200: a delete is never capped | `DELETE /instances/{id}` | [spending cap][cap] |
| B7 | Leaves #3 to its timer | it ends at `auto_terminate_at` or later, within the lag | `GET /instances/{id}` | [auto-delete][auto] |
| D1 | Compares every charge line with the quote | each line within its tolerance; the sum within the sum of the tolerances | `POST /quotes`, charges | [usage and limits][use] |
| D2 | Charges, usage total, balance change | the three agree within the tolerance; INCONCLUSIVE when other account activity may explain a difference | charges, `GET /usage`, `GET /v1/user/balance` | [billing][bill] |
| E4 | Lists every instance of the run after the cleanup | every one is terminating or terminated | `GET /instances?name=` | [instances][inst] |

[rl]: https://devupai.com/docs/compute/api/idempotency-and-retries#rate-limits
[err]: https://devupai.com/docs/errors
[auth]: https://devupai.com/docs/compute/api/authentication
[area]: https://devupai.com/docs/compute/api/authentication#access-per-area
[idem]: https://devupai.com/docs/compute/api/idempotency-and-retries
[inst]: https://devupai.com/docs/compute/api/instances
[gpub]: https://github.com/devupai-platform/gpu-bench
[cap]: https://devupai.com/docs/compute/api/authentication#spending-cap
[auto]: https://devupai.com/docs/compute/api/instances#auto-terminate
[use]: https://devupai.com/docs/compute/api/usage-and-limits
[bill]: https://devupai.com/docs/compute/billing

## Our results (2026-12-18)

Three runs, all on 2026-12-18 (UTC), on DEVUP's own account:

| File | Run | Scenarios |
|---|---|---|
| [`results/2026-12-18-rtx-pro-4000.json`](results/2026-12-18-rtx-pro-4000.json) | Final run: 3 fleet + 1 limit-test instance, NVIDIA RTX PRO 4000 Blackwell, PyTorch 2.15 · CUDA 13.2 · Ubuntu 24.04 template, automatic delete 40 min | 21: 20 PASS, 1 FAIL (A1); cleanup verified |
| [`results/2026-12-18-latency.json`](results/2026-12-18-latency.json) | Paced latency re-run, read-only key | 2: A1 and A1-LIMIT, both PASS |
| [`results/2026-12-18-a40.json`](results/2026-12-18-a40.json) | Earlier run: 3 fleet instances, NVIDIA A40, same template, automatic delete 15 min | 15: 14 PASS, 1 FAIL (E2); cleanup verified |

The final run (2026-12-18) had 21 scenarios: 20 passed; A1 failed because the test sent bursts faster than the documented rate limit, then passed in the paced re-run, which also added A1-LIMIT. That is 22 distinct scenarios, all passing.

E6 and E7 ran in the A40 run and passed. E5 is in none of the published runs. The A40 file is published whole, with its FAIL. A stop sent during a delete answered 503 in the A40 run; this was fixed on 2026-12-18, and the RTX PRO 4000 run passed E2.

These files were written by the internal version of this script (`tool.version` is `0.9.0-internal`), through the same public writer a run of 1.0.0 uses. Published results contain no prices or amounts by design.

### Reliability and control (RTX PRO 4000 run)

E1 cut the answer of a create on purpose, the way a timeout or a dropped connection would. This is what the script saw:

```mermaid
sequenceDiagram
    autonumber
    participant C as Script
    participant A as Compute API
    C->>A: POST /instances, Idempotency-Key K
    Note over C,A: the platform receives it, the answer is lost
    C->>A: POST /instances, same K, same body
    A-->>C: 409 duplicate_request, create still in progress
    C->>A: POST /instances, same K, same body
    A-->>C: 201, the same instance (replay)
    Note over C,A: recovered in 4.7 s, exactly one instance exists
```

| Scenario | Result |
|---|---|
| E1 lost answer, then retry | Recovered in 4.7 s; 1 instance. The first send got no answer, the resend got 409 `duplicate_request`, the next a 201 replay. |
| B1 idempotency storm | 10 parallel creates with one key: one 201, nine 409 `duplicate_request`, one instance id; a later replay returned the same id; the same key with another body answered 422 `idempotency_key_reused`. |
| B2 time to running | 21.4 s, 8.3 s, 24.2 s from create sent (A40 run: 18.5 s, 7.5 s, 21.4 s). |
| B5 stop and start | Stopped in 2.4–3.6 s, running again in 13.2–15.6 s; `auto_terminate_at` unchanged on all 3. |
| B6 delete three times | 200, 200, 200. |
| E2 stop during delete | Stop 200, delete 200, no 503, 0 instances left running or stopped. |
| B7 automatic delete | Ended 64 s after `auto_terminate_at` (A40 run: 85 s). |
| E3 unknown id | 404 `not_found` on GET, stop and DELETE. |
| A2, A3, A4 | 23/23 documented errors and 0 answers 5xx; 341/341 answers with the three rate headers; 6/6 isolation cases. |
| E6, E7 (A40 run) | 403 `compute_scope_insufficient` on create, stop and delete; a second account got the same answers as for an unknown id. |
| E4 final sweep | 0 instances left. |

### Money guards (RTX PRO 4000 run)

| Scenario | Result |
|---|---|
| C-RUNWAY look-ahead refusal | Create refused with 402 `budget_exhausted` while the key was below its cap before and after; nothing was created. |
| C-STOP cap stop | Stopped at the same poll that saw the cap reached. Overshoot 0.75 % of the cap (one billing cycle), 0.027 of the allowed bound. 0 running charge lines after the stop. |
| C2, C3 | Create and start refused with 402 at the cap; delete answered 200. |
| D1 quote equals charge | 4 instances, 26 charge lines, 0 outside tolerance. Quote vs charge net difference: −0.705 s to +0.451 s of running time across the 4 instances. |
| D2 three-way match | Charge lines = usage total = balance change, difference 0.000000. The balance change equals the sum of the charge lines, so every first-hour hold was released in full. |

The billing cycle was about 300 s in the final run, read from the length of the running charge lines.

D2 reads the same money from three places that are computed apart, and requires all three to agree:

```mermaid
flowchart LR
    L["Sum of the charge lines<br/>of every instance of the run"] --> EQ{"Equal?"}
    U["Usage total for the run's window<br/>GET /v1/compute/usage"] --> EQ
    B["Change in the account balance<br/>GET /v1/user/balance"] --> EQ
    EQ -- "difference 0.000000" --> OK([D2 PASS])
```

### Speed and GPUs

| Item | Result |
|---|---|
| A1 sequential reads (latency run) | p50 136 ms, p95 355 ms, p99 358 ms, max 391 ms; n = 200; 0 non-2xx |
| A1, 5 in parallel | p50 166 ms, p95 836 ms, p99 1,195 ms; n = 60 |
| A1, 10 in parallel | p50 421 ms, p95 2,277 ms, p99 2,470 ms; n = 60 |
| A1 per endpoint (sequential p50) | gpu-types 127 ms (n = 67), limits 348 ms (n = 67), quotes 135 ms (n = 66) |
| A1-LIMIT | First 429 at send 55; 7 answers 429, each with the rate headers and `Retry-After`; the read after the 46.3 s delay answered 200 |
| B4 BF16, RTX PRO 4000 | Medians 70.68, 71.52, 69.87 TFLOPS; CV 0.385 %, 0.098 %, 0.358 %; spread 2.33 % |
| B4 BF16, A40 | Medians 111.90, 113.11, 108.29 TFLOPS; CV 3.357 %, 3.499 %, 2.480 %; spread 4.34 % |
| B4 device memory copy | RTX PRO 4000 552.8–553.6 GB/s (spread 0.14 %); A40 559.7–560.1 GB/s (spread 0.07 %) |
| B3 time to first GPU compute | RTX PRO 4000: 75.9 s, 68.5 s, 90.1 s from create sent, of which 52.2–63.8 s was the manual SSH step. A40: 45.5 s, 38.8 s, 57.9 s, of which 24.5–34.1 s. CUDA was found about 2 s after bench.py started. |

Latency of the paced re-run. The bars are p50 and the line is p95, in milliseconds:

```mermaid
xychart-beta
    title "A1 latency (ms): bar p50, line p95"
    x-axis ["sequential", "5 in parallel", "10 in parallel"]
    y-axis "ms" 0 --> 2500
    bar [136, 166, 421]
    line [355, 836, 2277]
```

BF16 median per instance, in TFLOPS. RTX is the NVIDIA RTX PRO 4000 run, A40 the NVIDIA A40 run. Each GPU type's three instances sit within a few percent of each other:

```mermaid
xychart-beta
    title "B4 BF16 median per instance (TFLOPS)"
    x-axis ["RTX 1", "RTX 2", "RTX 3", "A40 1", "A40 2", "A40 3"]
    y-axis "TFLOPS" 0 --> 120
    bar [70.68, 71.52, 69.87, 111.90, 113.11, 108.29]
```

### What testing caught before launch

1. A stop sent during a delete answered 503. It now answers 200 or 409.
2. A refused stop was treated as stopped. A stop is now confirmed by reading the machine state, and billing follows the confirmed state.
3. The spending cap stopped instances one billing cycle late. It now stops at the cycle where the cap is reached.

The test had its own fault too: the first A1 run sent bursts faster than the documented rate limit, and got 11 answers 429. See [Honest limits](#honest-limits).

## Methodology

The long version, with every setting, is in [docs/methodology.md](docs/methodology.md).

- **Clocks.** Server time comes from the `Date` header of each answer (RFC 9110, section 6.6.1); client time is epoch milliseconds. The offset between them is recorded, so a wait until `X-RateLimit-Reset` is a wait on server time.
- **Polling.** At least 2,000 ms between two polls of the same instance. The rate headers can only raise that interval.
- **Time to running (B2)** runs from the moment the create is sent to the first poll that sees `running`. It is bounded by the poll interval. It does not include booting the template or loading anything onto the GPU.
- **Time to first GPU compute (B3)** runs from the create to bench.py's first GPU computation. It includes the manual SSH step, which took 24.5–63.8 s in our runs, so it measures the tool and its operator as much as the platform.
- **Latency (A1).** 200 sequential reads rotating `GET /gpu-types`, `GET /limits` and `POST /quotes`, then 60 requests at 5 and at 10 in parallel. Each read waits for room in the live `X-RateLimit-*` headers. The window slides, so the room is read again after each wait. Percentiles use the nearest-rank method. Our client was in Algeria, on the public internet.
- **BF16 (B4).** 8192 × 8192 matmul, 10 warm-up rounds, then 100 measured rounds. Reported: the median TFLOPS and the coefficient of variation. Spread between instances = (max − min) / mean of their medians.
- **Billing (D1, D2).** The tolerance of a charge line is the smallest amount the API reports; a line with periods in whole seconds also allows one second at its own rate. The three-way match compares the charge lines, the `GET /v1/compute/usage` total for the run's window and the change in the account balance.
- **Settlement.** An instance is settled when it is terminated and two reads of its charges, one poll apart, return the same lines. D1 and D2 wait for every instance to settle, within the wall-clock limit.

## Reading the results

Each run writes to `-OutDir`:

```mermaid
flowchart LR
    R[Run] --> PR["private file<br/>everything, amounts included<br/>never publish"]
    PR --> W["Public writer<br/>allowlist of fields"]
    W --> PU["public file<br/>money as booleans, ratios or seconds"]
    R --> MG["manual GPU file<br/>bench.py lines, no amounts"]
```

| File | Contents | Publish? |
|---|---|---|
| `private-<tag>.json` | Everything, including the amounts read from your account: quotes, caps, charges, balance. | Never. |
| `public-<tag>.json` | Built by an allowlist of fields. Money becomes a boolean, a ratio or seconds. | Yes, if you want to. |
| `manual-gpu-<tag>.jsonl` | One bench.py line per instance, written by your SSH commands. | It holds no amounts. |

Statuses:

| Status | Meaning |
|---|---|
| `PASS` | The pass rule held. |
| `FAIL` | The pass rule did not hold. |
| `INCONCLUSIVE` | The scenario could not decide, for example an instance was not created, an instance did not settle in time, or other activity on the account may explain a billing difference. |
| `SKIPPED` | Used for C-RUNWAY when the minimum running time is left empty. |

A scenario that cannot run at all, such as E5 without a switched-off key, is left out of the files and named on the console.

Exit codes:

| Code | When |
|---|---|
| 0 | Completed with no FAIL (SKIPPED allowed), or the pre-flight passed. |
| 1 | A FAIL, or a run that did not complete after YES or in free mode. |
| 2 | A bad parameter. |
| 3 | Stopped before YES: a gate failed, YES was not typed, or an input was not accepted. Also a failed free pre-flight. |
| 4 | The cleanup was not verified. Check your instances now. |

[docs/reading-results.md](docs/reading-results.md) lists every public field.

## Run it offline

The offline suite runs the script against a local mock of the Compute API on 127.0.0.1. It needs PowerShell 7.4 and Node.js; it sends nothing to the internet and costs nothing.

```powershell
node offline/run-offline.mjs
pwsh -File offline/unit-tests.ps1
pwsh -File offline/redaction-tests.ps1
```

- `run-offline.mjs` runs the script end to end in every mode against the mock, including injected faults: 29 cases, about 25 minutes.
- `unit-tests.ps1` tests the pure rule functions, in seconds.
- `redaction-tests.ps1` tests the public writer on a private document built in memory, with random amounts and planted keys, ids, addresses and instance names: none may reach the public file, and every published field must be on the allowlist. It takes seconds.

The mock draws its prices, holds, caps and starting balance at random each time it starts, and records every amount it served. The suite then fails if any of those amounts appears in a public file. [docs/offline-tests.md](docs/offline-tests.md) explains the mock and how to add a scenario.

## Honest limits

- **Small fleet.** 3–4 instances per run. This is not a load test.
- **One account.** All published runs used DEVUP's own account.
- **Run by DEVUP itself.** The tool is open so that you can check the results on your own account.
- **One client location.** Latency was measured from Algeria, on the public internet. Your numbers depend on where you are.
- **GPU stock varies.** The GPU type you want may be out of stock when you run; the pre-flight can only say "unavailable", never how many instances are free.
- **No network-volume scenario yet.** The tests create no volume.
- **E5 has not run in a published run.**
- **The first latency run failed, and we kept it.** The final run's A1 got 11 answers 429 at 5 in parallel. The script waited for `X-RateLimit-Reset`, but the read window slides: at the reset, the previous window still counts. The fix reads the room again after each wait. The paced re-run passed with 0 non-2xx. The FAIL stays in the published file.

## Troubleshooting

| Answer | What it means | What to do |
|---|---|---|
| 402 `budget_exhausted` | The key is at its spending cap, or the cap left does not cover the minimum running time of the instance. | Expected in C-RUNWAY and C2. Elsewhere, raise the cap or use a key with more cap left. |
| 402 `compute_top_up_required` or `insufficient_balance` | The first top-up is not done, or the balance does not cover one hour of the configuration. | Add funds, then run the pre-flight again. |
| 403 `compute_scope_insufficient` | The key lacks the access the endpoint needs. The message names the area and level. | Expected for the read-only and instances-read-only keys. For the fleet or limit-test key, use Full access. |
| 403 `compute_consent_required` | The compute data terms are not accepted, or do not cover the country of the instance. | Accept them in the dashboard. |
| 403 `compute_key_required` | A model key was sent to a compute route. | Expected in A4. Elsewhere, check which key you typed at which prompt. |
| 409 `duplicate_request` | A create with this `Idempotency-Key` is still in progress. | The script resends with the same key. Expected in B1 and E1. |
| 422 `idempotency_key_reused` | The same `Idempotency-Key` with another body. | Expected in B1. |
| 429 `rate_limit_exceeded` | A rate class is full. The answer carries `Retry-After` and `retry-after-ms`. | The script waits for them. Close the dashboard during A1 and A1-LIMIT: it reads from the same account limit. |
| 503 `out_of_stock`, 409 `insufficient_capacity` | The configuration is not available right now. | Pick another GPU type or try later. |
| A gate fails | The pre-flight printed the gate and its reason. | Fix what the line says and run `-Mode preflight` again. Nothing was created. |
| INCONCLUSIVE | The scenario could not decide. | Read its `notes` in the private file. Common causes: an instance was not created; the pause left no time for the manual step; settlement did not finish before the wall-clock limit; other instances or balance movements on the account during the run. |

## Security

- Keys are read hidden (`Read-Host -AsSecureString`), kept in memory only, never printed and never written to any file.
- Instance host, port and user appear on your console at the pause, for the SSH commands. They are in neither output file.
- The private file holds the amounts of your account (quotes, caps, charges, balance) and request ids. It is git-ignored in this repo. Do not publish it.
- The public file is built from an allowlist. `offline/redaction-tests.ps1` checks any public file you want to share.

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## FAQ

**Does this cost money?** `-Mode free` and `-Mode preflight` cost nothing and create nothing. `-Mode full` creates instances and is billed like any other use; the pre-flight prints the maximum first, and the run does not start unless your budget covers it.

**Can I run it without a GPU?** Yes, for `-Mode free` and `-Mode preflight`. They read and refuse; they never create. Only `-Mode full` creates GPU instances, and your own computer needs no GPU for it.

**Why PowerShell?** It runs on Windows, macOS and Linux, reads keys hidden with no extra package, and has an HTTP client built in. The script needs no SDK, so the results test the API itself.

**Can I run only one scenario?** Not in 1.0.0. The scenarios depend on each other: B5, B6 and E2 act on the instances B1 and E1 created, B7 waits for one of them, and D1 and D2 check every charge of the run. `-Mode free` is the smallest set.

**Why are there no prices in the results?** Prices change and differ by account. The claims here are about behaviour, not about price: whether a charge matches its quote, whether the cap stops in time. A boolean, a ratio or a number of seconds says that, and a published file with no amounts cannot leak anything about the account that made it.

**How do I compare with another cloud?** B2, B3 and B4 measure things every GPU cloud has: time to running, time to first GPU compute, BF16 throughput. `bench/bench.py` runs on any machine with PyTorch and CUDA. For GPU throughput alone, [gpu-bench](https://github.com/devupai-platform/gpu-bench) is the better tool.

**Can AI agents use the Compute API safely?** That is the use case behind E1, B1 and the money guards: an agent that retries a create after a timeout must not pay twice, and a key with a cap and an auto-delete timer bounds what it can spend.

## Contributing, license, links

Contributions are welcome; see [CONTRIBUTING.md](CONTRIBUTING.md) and [CHANGELOG.md](CHANGELOG.md). MIT, see [LICENSE](LICENSE). To cite the tool or its results, use [CITATION.cff](CITATION.cff).

- API reference: https://api-reference.devupai.com
- Compute API docs: https://devupai.com/docs/compute/api
- Idempotency and retries: https://devupai.com/docs/compute/api/idempotency-and-retries
- Usage and limits: https://devupai.com/docs/compute/api/usage-and-limits
- Spending cap: https://devupai.com/docs/compute/api/authentication#spending-cap
- Automatic delete: https://devupai.com/docs/compute/api/instances#auto-terminate
- Compute billing: https://devupai.com/docs/compute/billing
- Node.js SDK: `npm install devupai` ([github.com/devupai-platform/devupai-node](https://github.com/devupai-platform/devupai-node))
- Python SDK: `pip install devupai`
- [The article behind these tests](https://devupai.com/blog/en/compute-api-rent-gpu-from-code)
- GPU micro-benchmarks: https://github.com/devupai-platform/gpu-bench
