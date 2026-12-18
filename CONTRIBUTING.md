# Contributing

Thanks for helping make the Compute API easier to trust.

## Before you open a pull request

Run the three offline commands. All must pass:

```powershell
node offline/run-offline.mjs
pwsh -File offline/unit-tests.ps1
pwsh -File offline/redaction-tests.ps1
```

A change to the script, `lib/` or the mock needs all three, including the full offline suite (about 25 minutes). A change to the docs needs none.

## Sharing your results

You are welcome to add a run on your own account to `results/`.

- Add the **public** file only, as `results/YYYY-MM-DD-<gpu>.json`. Never a private file.
- The file must be the tool's own output, written by `lib/redact.ps1`. Read it before you open the pull request: it holds no amount, key, id or address, only statuses, times, counts, booleans and ratios.
- Change nothing in the file except its name. We do not edit other people's results, including results with a FAIL.
- Say in the pull request where you ran it from (country, and whether on the public internet), since latency depends on it.

## Adding or changing a scenario

See [docs/offline-tests.md](docs/offline-tests.md#add-a-scenario). In short: the pass rule first, then the script, the allowlist in `lib/redact.ps1`, the mock, a passing and a failing offline case, and the docs.

A pass rule that changes is a method change. It needs a version bump and a line in `CHANGELOG.md`, because published results depend on it.

## Code style

- **No comments in code.** Names explain the code; explanations go to `README.md` and `docs/`. The only exceptions are `#Requires -Version 7.4` at the top of PowerShell entry points and a `#!` line where a file must run directly.
- **PowerShell.** Verb-Noun function names with approved verbs (`Get-Verb`), singular nouns, PascalCase parameters, 2-space indent, opening brace on the same line. Console output goes through the `Show-*` functions. PSScriptAnalyzer's default rules, with the settings in `PSScriptAnalyzerSettings.psd1`:

  ```powershell
  Install-Module PSScriptAnalyzer -Scope CurrentUser
  Invoke-ScriptAnalyzer -Path compute-api-test.ps1,lib,offline -Recurse -Settings PSScriptAnalyzerSettings.psd1
  ```

- **Python** (`bench/bench.py`). PEP 8, formatted at line length 100:

  ```powershell
  python -m ruff format --check --line-length 100 bench
  python -m ruff check --select E,W,F,N --line-length 100 bench
  ```

  bench.py must always print exactly one JSON line, even when a step fails, and it must keep running with only the Python standard library and the template's PyTorch.
- **JavaScript** (`offline/*.mjs`). camelCase, 2-space indent, semicolons, Node's standard library only.
- **Console text.** Short and factual, sentence case, present tense for state and past tense for what happened.

## Money in code

- Read amounts from the answer text as `[decimal]`, never through a `double`.
- Parse a decimal constant with `[decimal]::Parse(text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture)`. Do not cast a string: on PowerShell 7.7 with .NET 11, a cast of a six-decimal string to `[decimal]` goes through a `double` and loses the exact value.
- No amount literal anywhere in the repo: not in code, defaults, fixtures, tests or docs. The mock draws its amounts at random so that tests never need one.
- A public field never holds money. Write a boolean, a ratio, a percentage or seconds.

## Words we do not use

The offline suite also scans every file of the repo for a short list of names and words that must not appear. If it fails on your change, rename what it reports.

## License

By contributing, you agree that your contribution is licensed under the [MIT License](LICENSE).
