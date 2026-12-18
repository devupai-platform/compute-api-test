# Safety

`-Mode full` creates paid GPU instances on your account. This page explains every guard the script sets, how it computes the most a run can cost, and what it cannot protect you from.

## What each mode creates

| Mode | Creates | Cost |
|---|---|---|
| `preflight` (default) | nothing | free: reads, one quote and refused probes only |
| `free` | nothing | free: reads, refused requests and one rate-limited burst |
| `full` | N instances with the fleet key (N is 3 or more) and 1 with the limit-test key | paid, bounded by the `budget` gate |

A full run can create one more instance in one case: if C-RUNWAY's create, which should be refused, is accepted by mistake. The script deletes it at once, and the maximum counts it.

Every instance has 1 GPU of the type you chose, a PyTorch template with SSH and a 20 GB container disk. Its name is `cat-<tag>-f<n>` for the fleet and `cat-<tag>-c1`, `-c2` or `-cr` for the limit-test key. No volume is created.

## The guards

### Auto-delete on every instance

Every create sends `auto_terminate_after_minutes` with the minutes you type. The API answers with `auto_terminate_at`, and the platform deletes the instance at that time or shortly after. This is the guard that holds when nothing else does:

- It is counted from the first start of the instance. A stop and a start do not move it.
- A stopped instance is deleted at this time too.
- It needs nothing from the script, your computer or your network.
- Charges end when the instance is deleted, as for a `DELETE`.

See [Automatic delete](https://devupai.com/docs/compute/api/instances#auto-terminate).

### Pre-flight gates

Before anything is created, the script sends free reads and refused probes, then prints one line per gate. Any failed gate stops the run before the YES prompt, with exit code 3. A gate that cannot be decided is printed as not proven, with its reason; typing YES accepts it. The `stock` gate is always not proven unless the GPU is unavailable, because the catalog gives a level, not a count.

| Gate | Passes when |
|---|---|
| `holds` | Your balance covers a first-hour hold for every instance to create and every instance already live, plus the maximum. |
| `live-instance cap` | The account's live-instance limit leaves room for every instance to create. |
| `stock` | The GPU type is not `unavailable` in the catalog. The catalog gives a level, not a count, so this gate cannot prove that N instances are free; it can only prove that none is. |
| `fleet key cap` | The fleet key's cap left covers the fleet's maximum. A fleet key with no cap passes, and the line says so. |
| `limit-test key spending limit` | The limit-test key has a cap, is below it, and the cap left is small enough for the limit-test instance to reach it within half the automatic delete time. |
| `limit-test key look-ahead` | Only with a minimum running time. The cap left covers the minimum running time of one instance (so C-STOP can create) but not of two (so C-RUNWAY must be refused). |
| `limit-test key live rows` | Only with a minimum running time. The account has no pending, running or stopped instance and no network volume. The API does not say which key created an instance, so this is the only proof that the limit-test key has nothing else counting against its cap. |
| `scope read-only key` | The read-only key's create probe is refused with 403 `compute_scope_insufficient`. |
| `scope instances-read-only key` | The same, for the instances-read-only key, when given. |
| `scope second-account key` | The same, for the second-account key, when given. |
| `budget` | The maximum is at or below your budget. |

`-Mode preflight` runs exactly these gates and stops. Run it until every gate passes; it costs nothing.

### The YES gate

After the gates, the script prints the maximum, the estimate, your budget, the lag, the pause allowance, the settlement wait and the wall-clock limit, then asks:

```text
Type YES to create <N> instances with the fleet key and 1 with the limit-test key
```

Anything other than `YES` ends the run with exit code 3. Nothing has been created.

### Wall-clock limit

The run stops itself, cleans up and writes its files at a limit of three times the automatic delete minutes, plus twice the lag, plus the settlement wait. With the lag and the settlement wait both equal to the automatic delete minutes, that is six times the automatic delete minutes: 240 minutes for 40.

### Cleanup and the final sweep

When the scenarios end, or the run stops for any reason after YES, the script:

1. lists every instance name of the run with its key, to find any create whose answer was lost;
2. deletes every instance of the run that has not ended, retrying a delete that answers 429, 5xx or nothing;
3. lists them all again with the fleet key and the limit-test key (E4) and checks that each is `terminating` or `terminated`.

It never deletes an instance whose name does not carry the run tag. When E4 cannot verify the cleanup, the script exits with code 4 and the console says to check your instances.

## The worst-case cost

The pre-flight reads a live quote of one instance of your configuration and computes, in your account currency:

- **The maximum.** The fleet size plus one (plus two when the minimum running time is given), times the sum of the running and the stopped hourly price, times the automatic delete minutes plus the lag minutes, divided by 60. The extra instances are the limit-test instance and, with C-RUNWAY, the one it might wrongly create. It bills every instance at both prices for its whole possible life, so a normal run stays well below it. It does not count instances the API might create by mistake in B1, E1 or C2, the scenarios that test exactly that; a spending cap on the fleet key bounds those too.
- **The estimate.** The fleet at the running price for the automatic delete minutes; plus the limit-test instance, at most its cap left plus the running price for the lag, and never more than the running price for the automatic delete minutes plus the lag; plus the stopped price for the lag.
- **The holds.** A create needs a balance that covers one hour of the configuration, and that amount is held while the instance starts. A hold is not a fee. The `holds` gate checks that your balance covers every hold at once, plus the maximum. D2 shows that the holds were released in full: the balance change equals the charge lines.

**The lag.** The platform stops an instance at the cap "shortly after" the cap is reached, and the interval of that check is not published. The script therefore takes the lag to be the automatic delete minutes. It is used for the cap stop bound, the end of B7, the settlement wait and the maximum.

**Why the budget has no default.** It is typed at a prompt on every run, and there is no parameter for it, so it is never in your shell history or a script. An empty budget, or one at or below zero, is not accepted. The `budget` gate compares it with the maximum, not with the estimate.

## Keys and caps

Create the keys in Cloud Compute, API keys. A key with Read and write on Instances needs two-factor authentication on your account; the dashboard asks for the current code when you create it.

- **Fleet key.** Full access, with a spending cap. The cap bounds what the fleet can spend if everything else fails. The `fleet key cap` gate tells you if it is too small for the run.
- **Limit-test key.** Full access, with the smallest cap you can set. C-STOP needs the limit-test instance to reach the cap well before its automatic delete. Use this key for nothing else: everything it created counts against its cap.
- **Read-only key.** Read only. It never needs a cap.

How a cap works, from [Spending cap](https://devupai.com/docs/compute/api/authentication#spending-cap): the charges of the instances and volumes created with the key count, less refunds. At the cap, a create or a start with the key answers 402 `budget_exhausted`, and the running instances created with it are stopped shortly after. Before the cap, a create or a start is also refused when the cap left does not cover the minimum running time of the instance, together with the key's other instances and volumes.

## What the cap does not stop

A spending cap stops the running instances that its key created. It does not end every charge:

- **Stopped instances keep billing their disk.** After a cap stop, the instance is stopped, not deleted. It keeps billing its disk at the stopped rate until it is deleted. The charges can therefore go a little past the cap.
- **Network volumes are not deleted.** Their data stays, and they keep billing storage.

Set a cap on the key **and** `auto_terminate_after_minutes` on every instance. The cap bounds what the key can spend while instances run. The timer deletes each instance at a known time, stopped or not, and with it the disk charges. For a volume, delete it when you no longer need it.

## If you press Ctrl+C

Press Ctrl+C once. PowerShell runs the script's cleanup block, the console prints `Run interrupted: cleaning up.`, and the cleanup and the E4 sweep then run as above; `stop_reason` is `interrupted`. A second Ctrl+C stops the cleanup itself: the instances then end only at their `auto_terminate_at`.

If you close the window, the machine sleeps, or the process is killed, the cleanup does not run. Nothing is lost: every instance still deletes itself at its `auto_terminate_at`, stopped ones included. To end them sooner, delete them yourself.

## Check that nothing is left

- The end of the console output gives E4's result. Exit code 0 or 1 with E4 PASS means every instance of the run has ended.
- In the dashboard, My Compute lists your instances. Names of this tool start with `cat-<tag>-`.
- With the API, using the fleet key and then the limit-test key:

  ```text
  GET /v1/compute/instances?status=running
  GET /v1/compute/instances?status=stopped
  GET /v1/compute/instances?status=pending
  ```

  Delete any instance whose name starts with `cat-<tag>-` with `DELETE /v1/compute/instances/{id}`. A delete is never refused for a cap.
