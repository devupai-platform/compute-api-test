# Offline tests

The offline suite runs `compute-api-test.ps1` end to end against a local mock of the Compute API. It sends nothing to the internet, needs no key and no account, and costs nothing.

## Requirements

- PowerShell 7.4 or later (`pwsh` on the PATH).
- Node.js, a current LTS release. The mock and the runner use only Node's standard library; there is nothing to install.
- Python 3, optional. When it is on the PATH, the suite also checks the shape of bench.py's line on your computer (no GPU needed); without it, that check is skipped.

## Run it

```powershell
node offline/run-offline.mjs
pwsh -File offline/unit-tests.ps1
pwsh -File offline/redaction-tests.ps1
```

| Command | What it checks | Time |
|---|---|---|
| `node offline/run-offline.mjs` | The script end to end, in every mode, against the mock: 29 cases, including injected faults. | about 25 minutes |
| `pwsh -File offline/unit-tests.ps1` | The pure rule functions in `lib/rules.ps1`: status rules, percentiles, burst plans, bounds, tolerances. | seconds |
| `pwsh -File offline/redaction-tests.ps1` | The public writer in `lib/redact.ps1`, on a private document built in memory with random amounts and planted ids, keys, addresses and instance names: no money key, no amount, none of the planted values, no field outside the allowlist, and the derived booleans and ratios computed right. | seconds |

Each command ends with its passed and failed counts, and exits with a code other than 0 when anything failed.

## The mock

`offline/mock-server.mjs` listens on 127.0.0.1 only, on a free port, and answers the endpoints the script uses: catalog, templates, quotes, limits, usage, instances (create, list, get, stop, start, delete, credentials, charges) and the account balance. It keeps instance state, moves instances through `pending`, `running`, `stopped`, `terminating` and `terminated` on a clock, writes charge lines per billing tick, applies spending caps and a read rate limit with the `X-RateLimit-*` headers, and honours `Idempotency-Key`.

**Random amounts.** Every price, hold, cap and starting balance is drawn at random when the mock starts, with six decimals and a last digit that is not zero. The mock records every amount it served. The suite then checks two things for each run:

- the public file contains none of those amounts, as a number, as text, or inside another value;
- the private file of the same run does contain them.

The second check proves that the public writer removed the amounts, rather than the run never seeing them. Because the amounts change on every start, no amount is written anywhere in the repo, and a test cannot pass by matching a fixed value.

**Faults it can inject**, one case at a time:

- GPU stock levels, including `unavailable`;
- a read-only or second-account key that can wrongly write;
- caps, balances and live-instance limits that make a gate fail;
- a minimum running time, for the look-ahead refusal;
- an instance that never ends, or ends late;
- an instance that cannot be deleted;
- an over-charged line;
- a cap stop that never comes, or comes some billing ticks late;
- a smaller read limit, a sliding read window, a hidden lower limit, a forced 429 just after a reset;
- answers with no rate headers, a 429 with no headers, a 500 in place of the first 429;
- charge lines with a duration in ms;
- a decoy instance in the list by name;
- a stop and a delete that race, and a stop that answers 503 during a delete.

The options are listed in `offline/mock-server.mjs`.

## How the script is driven

`offline/run-script.ps1` runs the script in the same PowerShell process, so its console lines and its output object can be captured. It defines a `Read-Host` function in its own scope that returns queued answers; in PowerShell a function takes precedence over a cmdlet of the same name, so the script reads the queued answers instead of the keyboard. The public script has no test hook for its prompts.

The manual GPU step is replaced by a fixture: the runner passes one of `offline/fixtures/manual-gpu-*.jsonl` to the script with the hidden `-ManualFile` parameter. Each case writes its files to its own `-OutDir` in a temporary output folder.

## Add a scenario

1. **Write the rule first.** Decide the pass rule, the fields it reads, and when it is INCONCLUSIVE. If the status logic is more than one comparison, put it in a function in `lib/rules.ps1`.
2. **Add the scenario to the script.** Its name starts with a new id, for example `E8 my scenario`. Its `observed` keys must avoid the substrings the redaction test refuses in a key (money words, `rate` not followed by `limit`, `cap` outside `cap_overshoot_percent`); see `offline/redaction-tests.ps1`.
3. **Allowlist its public fields.** Add its fields to `$PublicField` and its pass rule, with no figure, to the pass-rule table in `lib/redact.ps1`. Money is never copied: write a boolean, a ratio or seconds.
4. **Teach the mock** the behaviour the scenario needs, and the fault that should make it fail.
5. **Add cases.** One case in `offline/run-offline.mjs` where it passes and one where it fails. Unit tests in `offline/unit-tests.ps1` for any new function in `lib/rules.ps1`.
6. **Document it** in [scenarios.md](scenarios.md), the README's scenario table and `CHANGELOG.md`.
7. Run the three commands above. All must pass.

## Check published results

`results/` holds the published files. They were written by `ConvertTo-PublicResult` in `lib/redact.ps1`, the writer the redaction tests check. Each file is plain JSON: open it and compare it with [reading-results.md](reading-results.md).
