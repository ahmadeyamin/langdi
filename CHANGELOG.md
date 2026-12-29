# Changelog

All notable changes to Langdi will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-12-29

### Added
- Pure-AppKit macOS 15+ menu-bar voice-to-text app powered by Telegram TinyASR + TinyLID + Silero VAD + TinyPar (~10 MB bundle, ~24 MB idle RAM, zero SwiftUI/Electron overhead).
- On-demand download & memory management for 38 multilingual packs covering 75 languages (with automatic language detection and idle RAM unloading).
- Global hold-to-talk and press-to-toggle hotkeys (`⌥Space`, `F5`, `Right ⌥`, `Right ⌘`, `Fn / Globe`), floating glow pill live transcription overlay, and recent dictation history.
- Native, zero-dependency in-app Auto-Updater (`AppUpdater`) backed by GitHub Releases (`ahmadeyamin/langdi`) with HTTPS + host allowlisting, streaming SHA-256 verification, zip-slip protection, `codesign` & Team ID continuity checks, atomic swap/relaunch, and non-writable fallback.
- Portable Apple Silicon (`apple-m1` / `aarch64-apple-darwin`) build pipeline, Hardened Runtime entitlements (`com.apple.security.device.audio-input`), DMG + `.app.zip` + `checksums.txt` release packaging, and GitHub Actions CI & Release workflows.

[0.1.0]: https://github.com/ahmadeyamin/langdi/releases/tag/v0.1.0
