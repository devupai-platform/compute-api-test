# Methodology

How `compute-api-test.ps1` measures, and the settings it uses. Every setting below is fixed in the script and recorded in each output file under `run.mechanics`. None of them is money and none is a limit of the API.

## Principles

- **The pass rule comes first.** Each scenario's rule is fixed in the script before the run. The result is PASS, FAIL, INCONCLUSIVE or SKIPPED against that rule; it is never adjusted afterwards.
- **One run per scenario.** A step is never sent again to get a better number. A create is sent again only with the same `Idempotency-Key` and the same body.
- **Every value comes from the API or from you.** Prices, holds, caps, limits and times are read from the catalog, the quote, `GET /v1/compute/limits` and the instance objects, or typed at a prompt. Nothing is assumed.
- **Money is exact.** Amounts are read from the answer text as `[decimal]`, never through a floating-point number.
- **No SDK.** Every request is a plain HTTPS call, so the results test the API, not a client library.

## Clocks

- **Server time** is read from the `Date` header of each answer, the standard HTTP header defined in RFC 9110, section 6.6.1. The offset between your clock and the server's is recorded per answer. A wait until `X-RateLimit-Reset` is a wait on server time. When an answer has no usable `Date` header, the offset is 0 and the scenario notes say so.
- **Client time** is Unix epoch milliseconds, read before a request is sent and when its answer arrives.
- **Instance time.** bench.py reads the same epoch clock on the instance. B3 checks that its clocks are consistent with the script's (`clocks_consistent`).
- **API times** (`started_at`, `ended_at`, `auto_terminate_at`, charge periods) are Unix seconds from the API.

## Polling

- At least 2,000 ms between two polls of the same instance.
- The rate headers can only raise that interval, never lower it. When a class has no room left, the script waits until its reset plus a margin of 250 ms.
- Every time measured by polling (time to running, time to stopped, the cap stop) is bounded by the poll interval: the event happened between the previous poll and the one that saw it. The largest interval used is recorded.

## Time to running (B2)

- **T0** is the moment the create is sent. **T1** is the 201 received. **T2** is the first poll that sees `running` with connection details.
- T2 − T0 includes the network, the create and the platform's start of the instance.
- It does not include the template's own boot work after `running`, loading data, or the first GPU computation. B3 covers that part.

## Time to first GPU compute (B3)

- **T3** is bench.py starting on the instance, **T4** the CUDA device found, **T5** the first GPU computation done (a 1024 × 1024 matmul).
- Time to first GPU compute = T5 − T0.
- It includes the manual SSH step: the time you take to run the printed command. In our runs that step took 24.5–63.8 s of a 38.8–90.1 s total. Read B3 as the time a person needs, with this tool, to go from "create" to a computation on the GPU. CUDA itself was found about 2 s after bench.py started.

## The manual GPU step

The script never opens a connection to an instance. When the fleet is running, it pauses and prints one command per instance:

```powershell
Get-Content -Raw '<path>/bench/bench.py' | ssh -o StrictHostKeyChecking=accept-new -p <port> <user>@<host> 'python3 - --instance <n> --run-tag <tag>' | Add-Content -Encoding utf8NoBOM -Path '<path>/out/manual-gpu-<tag>.jsonl'
```

The command runs in PowerShell 7 on every OS. It sends bench.py over the connection and appends the one line it prints to the manual file.

bench.py runs with the template's own Python and PyTorch, prints exactly one JSON line, and exits. It prints that line even when a step fails: the error is written into the line, so a missing GPU or a driver problem shows up as data, not as a missing file. The pause has an allowance: it must end with at least twice the slowest time to running left before the first automatic delete. The script reads at most 50 lines from the file.

## Latency (A1)

- **Sequential.** 200 reads, rotating `GET /gpu-types`, `GET /limits` and `POST /quotes` (one GPU, the same configuration each time).
- **Parallel.** 60 requests at 5 in parallel, then 60 at 10 in parallel. Requests are prepared first, then all sent together 3,000 ms later.
- **Pacing.** Before each read, and before each parallel level, the script waits until the live `X-RateLimit-*` headers of the read class leave room for it. The read window slides: at its reset, the previous window still counts. So after each wait the script reads the room again from a fresh answer, and never assumes it. A level that still has no room after 4 waits is not sent, and A1 is INCONCLUSIVE.
- **Percentiles** use the nearest-rank method: p is the value at rank ceil(p / 100 × n) of the sorted samples. Each level and each endpoint reports n, p50, p95, p99 and max. The raw samples are in the file.
- **Location.** Our published numbers were measured from one client in Algeria, on the public internet. Latency includes the network between you and the API.

## Rate limit (A1-LIMIT)

- Sent last in `-Mode free`, after A1.
- Parallel workers send `GET /gpu-types` in waves of a tenth of the limit, at most 20 in flight, up to two limits plus one wave in total, and stop at the first answer that is not 2xx.
- Then the script waits the delay of the first 429 (`retry-after-ms`, else `Retry-After`, else `X-RateLimit-Reset`) plus 250 ms, and sends one read. If that read answers 429 again, it waits again; A1-LIMIT is INCONCLUSIVE when a later read, not the first, answers 200.

## GPU benchmark (B4)

| Measure | Method | Reported as |
|---|---|---|
| BF16 matmul | `torch.matmul` of two 8192 × 8192 BF16 matrices into a preallocated output; 10 warm-up rounds, then 100 measured rounds, each synchronized | TFLOPS = 2 × 8192^3 / seconds per round; median and coefficient of variation |
| Device memory copy | `copy_` of a 1 GiB buffer on the GPU; 3 warm-up, 20 measured | GB/s counting the read and the write (2 × bytes); median |
| Host to device, device to host | `copy_` of a 256 MiB pinned buffer; 2 warm-up, 10 measured | GB/s; median |
| CUDA init | time from the start of CUDA use to the first tensor on the GPU | ms |
| Peak GPU memory | `torch.cuda.max_memory_allocated` | GiB |

- **Coefficient of variation (CV)** = population standard deviation / mean × 100, over the measured rounds of one instance.
- **Spread between instances** = (max − min) / mean of the instances' medians × 100.
- The raw samples of each round are in the file, so any other statistic can be computed from it.

## Billing checks

### Line tolerance (D1)

Each charge line is compared with its price from the quote (running or stopped, per hour) times its own period.

- A line whose period is given in ms is allowed the smallest amount the API reports.
- A line whose period is shown in whole seconds is also allowed one second at its own rate, since the seconds are rounded.
- The sum of an instance's lines must be within the sum of its line tolerances.
- The net difference is converted to seconds of time at the line's rate. That is how the result is published: "−0.705 s to +0.451 s of running time across 4 instances" means the charges and the quote disagree by less than one second per instance.

### Three-way match (D2)

Three independent sums of the same money:

1. the charge lines of every instance of the run;
2. the `GET /v1/compute/usage` total for the run's window;
3. the account balance read just before the YES prompt minus the balance after settlement, both read with the model key on `GET /v1/user/balance`.

They must agree within the tolerance per line. A difference is INCONCLUSIVE, not FAIL, when other activity on the account may explain it: instances or volumes outside the run in the window, or balance movements. Run the full mode on an account with nothing else running for a clean result.

### Settlement

An instance is settled when it is terminated, and two reads of its charges, one poll apart, return the same lines. D1 and D2 wait for every instance to settle. The settlement wait equals the lag and stays inside the wall-clock limit; an instance not settled by then is INCONCLUSIVE.

### Cap stop bound (C-STOP)

No tolerance is published for the cap stop, so the script derives one from the instance's own charge lines: one billing cycle at the running rate. The cycle that crosses the cap bills its period, at most the longest running line, and then settles up to the confirmed stop, the last running line. One second per line is added, since seconds are rounded. The public file gives the overshoot as a share of the cap (`cap_overshoot_percent`) and as a share of this bound (`overshoot_share_of_bound`). In our final run the longest running line was 301 s, which is how the billing cycle of about 300 s was read.

## Settings

| Setting | Value |
|---|---|
| Container disk of every instance | 20 GB |
| A1 sequential reads | 200 |
| A1 parallel levels | 5 and 10 |
| A1 requests per level | 60 |
| Minimum interval between polls of one instance | 2,000 ms |
| Margin after a rate window reset | 250 ms |
| Waits for room before a level is not sent | 4 |
| A1-LIMIT requests in flight, at most | 20 |
| Delay before a prepared parallel batch is sent | 3,000 ms |
| E1 cancel time, at least | 200 ms |
| E1 sends after the lost answer, at most | 60 |
| Sends of any other create with the same key, at most | 6 |
| Pause reserve, as a multiple of the slowest time to running | 2 |
| Lines read from the manual GPU file, at most | 50 |
| List pages read by E4, D2 and E7, at most (100 items a page) | 20 |
| Request ids stored per scenario, at most | 500 |

## Template and GPU choice

- The GPU type is the one offered type in `GET /gpu-types` whose id or name contains your search text, ignoring case. When none or more than one match, the run stops before YES and prints the matches; type a more precise text.
- The template is the first one marked compatible with that GPU type that offers SSH and whose name, category or group mentions PyTorch. The default template and DEVUP's own templates come first.
- Every instance has 1 GPU.
