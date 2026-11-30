# Security Policy

## Local-Only Trust Model

Pleroma is designed to run strictly on the local machine for a single user:

- **Loopback binding only:** `pleroma serve` listens exclusively on `127.0.0.1` (ephemeral port by default).
- **CSRF & DNS-rebinding defense:** Every HTTP request validates the `Host` header (`127.0.0.1:<port>` or `localhost:<port>`). By default, requests carrying any browser `Origin` header are rejected (`403`). When opt-in static web UI hosting (`ui.web_dir` / `PLEROMA_UI_DIR`) is enabled for local browser frontends such as headless Ladybird, only same-origin `127.0.0.1:<port>` / `localhost:<port>` (or explicitly configured `ui.allow_origins`) are accepted; cross-site origins remain blocked, and browser sessions authenticate via single-use 30-second tickets exchanged for `HttpOnly; SameSite=Strict` cookies while static reads are jailed inside `web_dir` against traversal and symlink escapes.
- **Per-agent bearer tokens:** Each Archon and Familiar receives a distinct token scoped to its role. On macOS and Linux, token and runtime state files (`server.json`, `launch/*.json`) are written with `0600` permissions (and `0700` on `launch/`).
- **Zero-secret logging:** Tokens, agent credentials, and optional ANU QRNG API keys are never written to logs or printed by `pleroma doctor`. Keys read into memory are zeroed after use.

## Reporting a Vulnerability

If you discover a security vulnerability in Pleroma, please report it privately using GitHub Security Advisories on this repository rather than opening a public issue. Include reproduction steps and affected platform (macOS or Windows).
