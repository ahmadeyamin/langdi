# Contributing to Langdi

Thank you for your interest in contributing to Langdi!

## Development Principles

1. **Zero SwiftUI / Electron overhead** — The app target (`Sources/Langdi/`) stays pure AppKit + CoreAnimation to keep idle memory around ~25 MB.
2. **100% Local & Privacy-First** — Never send audio, transcripts, or analytics over the network. Network calls are strictly limited to explicit user-initiated model downloads (HuggingFace TinyASR) and GitHub Releases update checks.
3. **Swift 6 Strict Concurrency** — All targets compile in Swift 6 language mode. Keep concurrency boundaries explicit (`@MainActor`, `Sendable`, actor/lock isolation).
4. **Apple Silicon Portability** — Never break M1 compatibility. Always keep `RUST_TARGET_CPU=apple-m1` as the default in release builds.

## Setup

```bash
./scripts/build_tinyasr.sh
./scripts/download_models.sh --helpers-only
swift test
./scripts/make_app.sh
```

## Before Opening a Pull Request

- Run `swift test` and confirm all unit tests pass with zero regressions.
- Build the app bundle (`./scripts/make_app.sh`) and verify `codesign --verify --deep --strict dist/Langdi.app` and `plutil -lint dist/Langdi.app/Contents/Info.plist`.
- Add unit tests under `Tests/LangdiCoreTests/` for new logic or bug fixes.
- Include the SPDX license header (`// SPDX-License-Identifier: GPL-3.0-or-later`) on new Swift source files.
- Keep pull requests focused and describe how you tested on macOS (macOS version + Apple Silicon chip).

## Licensing of Contributions

By submitting a contribution to Langdi, you agree that your contribution is licensed under the **GNU General Public License v3.0 or later** (see [LICENSE](LICENSE)) and the Section 7 additional permission in [LICENSE-EXCEPTION.md](LICENSE-EXCEPTION.md).
