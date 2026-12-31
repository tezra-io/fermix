# Security Policy

## Supported versions

Fermix is pre-1.0 (alpha). Security fixes land on `main` and ship in the next
release. Always run the latest release.

| Version       | Supported |
| ------------- | --------- |
| latest `0.x`  | ✅        |
| older `0.x`   | ❌        |

## Reporting a vulnerability

**Please do not open a public issue for security vulnerabilities.**

Report privately by email to **[security@tezra.io](mailto:security@tezra.io)**.
The same address covers every Fermix repository: the engine, the macOS, Linux,
Android and iPhone apps, the sidecars and the plugins.

Please include:

- a description of the issue and its impact,
- steps to reproduce (or a proof of concept),
- the affected version / commit, and
- any suggested remediation.

We aim to acknowledge reports within a few days and will coordinate a fix and
disclosure timeline with you. Never include real secrets (API keys, tokens) in
a report — redact them.

## What Fermix protects

[docs/THREAT_MODEL.md](docs/THREAT_MODEL.md) says who uses Fermix, what it
protects, from whom, and which limits we accept. Please read it before you
report: a limit listed there under "What we accept" is a decision, not a bug.
Tell us if you find a way past anything it says we defend.

Areas of particular interest:

- how keys and sign-ins are stored, passed on and removed from logs,
- the sandbox that holds the commands Fermix runs,
- what waits for the owner's yes after Fermix has read outside content,
- who may write to Fermix on a chat channel, and what they can reach,
- pairing a phone, and the connection to it,
- the signed `fermix upgrade` path and an Always On server's updates.
