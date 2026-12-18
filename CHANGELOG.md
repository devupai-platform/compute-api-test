# Changelog

## [1.0.0] - 2026-12-18

First public release.

- `compute-api-test.ps1` with three modes:
  - `-Mode preflight` (default): every pre-flight gate, nothing created;
  - `-Mode free`: A1 latency, A1-LIMIT, A2 error contract, A3 rate headers, A4 key isolation and E3 unknown id, nothing created;
  - `-Mode full`: the paid run, with every scenario but A1-LIMIT.
- 25 scenarios covering idempotent creates, a lost answer, time to running and to first GPU compute, a BF16 benchmark, stop and start, repeated deletes, a stop racing a delete, the spending cap stop and its look-ahead refusal, automatic delete, quote-to-charge matching and a three-way billing match. See [docs/scenarios.md](docs/scenarios.md).
- Two output files per run: `private-<tag>.json` with every observation, and `public-<tag>.json`, built by an allowlist, with no amount. The first console line warns about the private file.
- At the manual GPU step, one ready SSH command per instance that runs `bench/bench.py` and appends its line to `manual-gpu-<tag>.jsonl`.
- Offline suite: a local mock of the Compute API with random amounts, the end-to-end runner, unit tests of the rule functions, and a redaction test for public files.
- Published results of 2026-12-18 in `results/`: the final run on NVIDIA RTX PRO 4000 Blackwell, the paced latency run, and an earlier run on NVIDIA A40, published whole with its FAIL.

Changes from the internal version that produced the published results (`0.9.0-internal`):

- Distinct ids for the isolation scenarios: E5 switched-off key, E6 read-only custom key, E7 cross-account isolation (all were E3). C1 is C-STOP.
- Keys are named by role (fleet, limit-test, read-only, model, switched-off, instances-read-only, second-account) in prompts and output.
- The minimum running time is optional. Without it, C-RUNWAY is `SKIPPED`.
- A1 reads the rate window again after each wait, because the window slides. The internal final run's A1 failed on this; the paced re-run passed.
- `#Requires -Version 7.4`.
