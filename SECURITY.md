# Security Policy

## Reporting a Vulnerability

If you discover a security vulnerability (such as out-of-bounds memory access, integer overflow in segment decoding, denial-of-service on untrusted query/document input, or corruption bugs), please **do not** open a public GitHub issue.

Instead, please report it privately using GitHub Security Advisories for this repository (`Security` -> `Report a vulnerability`).

Please include:
- A minimal reproduction (Zig test case, input document/query, or segment bytes)
- Expected vs. actual behavior
- Zig version and target architecture/OS

We will acknowledge reports promptly and coordinate a fix before public disclosure.
