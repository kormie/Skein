# Security Policy

## Supported Versions

Skein is an experiment and [promises nothing](docs/STABILITY.md), so do not run it in
production. A security fix goes to `main` and into the next release. Older releases are
not patched.

## Reporting a Vulnerability

Please report vulnerabilities privately via
[GitHub Security Advisories](https://github.com/kormie/Skein/security/advisories/new)
rather than opening a public issue. You should receive a response within a
few days. Please include a minimal reproduction where possible.

Skein programs declare their effects via capabilities; reports about
capability-enforcement bypasses (code performing I/O its module never
declared) are especially valuable.
