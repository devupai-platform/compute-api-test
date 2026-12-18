# Security

## Reporting a vulnerability

Email **support@devupai.com** with "Security: compute-api-test" in the subject. Include what you found, how to reproduce it, and the version (`tool.version` in any output file, or the release tag).

Do not open a public issue for a vulnerability, and do not include a key, a private output file or a request id in your report. If a step needs one to reproduce, say so and we will ask for it privately.

This covers the code in this repository. A vulnerability in the DEVUP Compute API itself goes to the same address.

## What the tool does with your secrets

- **Keys** are read hidden with `Read-Host -AsSecureString`, kept in memory only, never printed and never written to any file. The script sends each key only to the API address you run it against, and only in the `Authorization` header.
- **HTTPS only.** `-ApiBase` must be an HTTPS address with no user name, query or fragment. Plain HTTP is accepted only for a loopback address, which the offline tests use.
- **Instance access.** The host, port and user of each instance are printed on your console at the pause, for the SSH commands. A command is printed only when the host is a plain host name or address, the user a plain user name and the port a number; otherwise the console says so and prints none for that instance. They are written to neither output file. The script never opens a connection to an instance and never reads an instance's login credential.
- **The private file** (`private-<tag>.json`) holds the amounts of your account and the request ids of the run. It is git-ignored in this repository. Do not publish it.
- **The public file** (`public-<tag>.json`) is built from an allowlist of fields: statuses, times, counts, booleans and ratios, with no amount, key, request id, instance id or address. `offline/redaction-tests.ps1` tests the writer that builds it. Read the file before you share it.

## Supported versions

Only the latest release is supported.
