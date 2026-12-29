# Security Policy

## Reporting a Vulnerability

If you discover a security issue in Langdi—especially involving:

- **In-app Auto-Updater** (`AppUpdater.swift`: URL/redirect validation, SHA-256 verification, zip-slip protection, code-signature/Team ID checks, atomic bundle replacement)
- **Clipboard / Secure Input Handling** (`TextInjector.swift`: password field detection, transient pasteboard handling)
- **Model Downloads & Decompression** (`ModelManager.swift`)
- **Native C/Rust FFI Memory Safety** (`CTinyASR` / `TinyASREngine.swift`)

Please report it privately using **GitHub Security Advisories** ("Report a vulnerability" at https://github.com/ahmadeyamin/langdi/security/advisories/new) rather than opening a public issue.

Please include:
- Langdi version (`CFBundleShortVersionString` / commit SHA) and macOS version
- Steps to reproduce or proof-of-concept
- Potential impact and any suggested remediation

We will acknowledge reports within 72 hours and coordinate a fix and disclosure timeline.

## Supported Versions

Security fixes are released on the latest minor version of Langdi targeting macOS 15.0+ (Apple Silicon).
