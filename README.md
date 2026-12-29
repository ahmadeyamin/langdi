# Langdi

**Ultra-lightweight, 100% local, privacy-first multilingual voice-to-text for macOS.**

Langdi lives quietly in your macOS menu bar (~25 MB idle RAM), detects your spoken language automatically across **75 languages** (including English, বাংলা / Bengali, Hindi, Arabic, Spanish, Japanese, Chinese, and more), and types directly at your cursor—with **zero cloud calls**, **zero telemetry**, and **zero Electron/SwiftUI overhead**.

Powered by [TinyASR](https://github.com/dkaraush/tinyasr) (quantized INT4 Rust inference engine) and pure AppKit + CoreAnimation.

---

## Highlights

- **100% On-Device & Private** — Audio is captured and transcribed locally on your Mac. Nothing leaves your device.
- **Tiny Footprint** — ~10 MB app bundle (only the 7 MB VAD/LID/paragraph helpers are bundled). Language packs (~30–38 MB each) download on-demand to `~/Library/Application Support/Langdi/models` and automatically unload from RAM when idle.
- **Automatic Language Detection** — Speak English, Bengali, or any of 75 supported languages seamlessly; TinyLID detects speech via Silero VAD and routes to the matching model.
- **Fast Apple Silicon Inference** — Portable ARM64 build targeting Apple M1 and newer (M1/M2/M3/M4+) with runtime SIMD dispatch.
- **Hold-to-Talk or Toggle** — Works globally with `⌥Space`, `F5`, `Right ⌥`, `Right ⌘`, or `Fn / Globe`, with a live floating glow pill and dictation history.
- **Native In-App Auto-Updater** — Check, verify (HTTPS + SHA-256 + `codesign` + Team ID continuity), and install GitHub Releases directly from inside Langdi.

---

## Requirements

- **macOS 15.0 (Sequoia) or newer**
- **Apple Silicon Mac** (M1, M2, M3, M4, or newer)

---

## Installation

1. Download the latest `Langdi-<version>-arm64.dmg` (or `.app.zip`) from the [GitHub Releases](https://github.com/ahmadeyamin/langdi/releases) page.
2. Verify the download if desired against `checksums.txt`:
   ```bash
   shasum -a 256 -c checksums.txt --ignore-missing
   ```
3. Drag **Langdi.app** into `/Applications` and launch it.
4. Grant the requested permissions when prompted:
   - **Microphone** *(required)* — captures your voice locally.
   - **Accessibility** *(recommended)* — enables pasting at cursor and global shortcuts.
   - **Input Monitoring** *(optional)* — only needed if you choose modifier-only shortcuts (`Right ⌥`, `Right ⌘`, or `Fn`). `⌥Space` and `F5` work without Input Monitoring.

> **Unsigned / Community Builds:** If a release was built without an Apple Developer ID certificate, macOS Gatekeeper may warn on first open. Right-click `Langdi.app` → **Open**, or run `xattr -dr com.apple.quarantine /Applications/Langdi.app` after inspecting the release checksums.

---

## Building from Source

### Prerequisites

- macOS 15.0+ on Apple Silicon (`arm64`)
- Xcode / Swift toolchain supporting **Swift 6.2+** (`swift --version`)
- **Rust** (`rustup` + `cargo` with `aarch64-apple-darwin` target, Rust Edition 2024 / `rustc 1.85+`)

### Quick Build & Run

```bash
# 1. Build portable Apple Silicon libtinyasr.a (clones pinned tinyasr if absent)
./scripts/build_tinyasr.sh

# 2. Download & SHA-256 verify the 3 tiny bundled helpers (~7.1 MB)
./scripts/download_models.sh --helpers-only

# 3. Run the Swift test suite
swift test

# 4. Assemble dist/Langdi.app
./scripts/make_app.sh

# 5. Launch
open dist/Langdi.app
```

To also download the default English (`en-ru-uk.tzf`) and Bengali (`bn.tzf`) packs for local CLI testing via `langdi-probe`:

```bash
./scripts/download_models.sh
swift run -c release langdi-probe --help
```

---

## Release Packaging & Auto-Updater Configuration

Langdi's native in-app updater (`AppUpdater`) reads the GitHub repository slug exclusively from the signed `Info.plist` key `LangdiGitHubRepository` (`owner/repo`).

- **Official builds** default `LangdiGitHubRepository` to `ahmadeyamin/langdi`.
- **Forkers & Maintainers** can point updates to their own repository by setting `LANGDI_GITHUB_REPO` when building a release:

```bash
LANGDI_GITHUB_REPO="ahmadeyamin/langdi" \
LANGDI_VERSION="$(cat VERSION)" \
./scripts/release.sh
```

This builds `dist/Langdi.app`, packages `dist/Langdi-<version>-arm64.app.zip` and `dist/Langdi-<version>-arm64.dmg`, and writes `dist/checksums.txt`.

### Optional Code Signing & Notarization

Set environment variables before running `./scripts/release.sh`:

| Variable | Purpose |
|---|---|
| `CODESIGN_IDENTITY` | Signing identity (e.g. `Developer ID Application: Name (TEAMID)`). Defaults to installed Developer ID / Apple Development, else ad-hoc `-`. |
| `APPLE_NOTARY_PROFILE` | Keychain profile stored via `xcrun notarytool store-credentials` (recommended for local releases). |
| `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_SPECIFIC_PASSWORD` | Alternative CI notarization credentials. |
| `RUST_TARGET_CPU` | Override Rust CPU target (defaults to `apple-m1` for M1+ portability). |

GitHub Actions workflows are included in `.github/workflows/ci.yml` and `.github/workflows/release.yml` (pushing a `vX.Y.Z` tag automatically sets `LangdiGitHubRepository` to `${{ github.repository }}` and publishes the release artifacts + `checksums.txt`).

---

## Architecture Overview

| Target | Path | Responsibility |
|---|---|---|
| `CTinyASR` | `Sources/CTinyASR/` | C modulemap bridging `vendor/tinyasr/include/{tinyasr,tinylid}.h` |
| `LangdiCore` | `Sources/LangdiCore/` | Audio capture, TinyASR/TinyLID engine, hotkey monitor, text injection, model manager, settings, native `AppUpdater` |
| `Langdi` | `Sources/Langdi/` | Pure AppKit menu bar app, CoreAnimation glow pill, tabbed Settings window |
| `LangdiProbe` | `Sources/LangdiProbe/` | CLI tool for deterministic audio benchmarking & QA |

---

## License & Third-Party Attribution

Langdi is free software licensed under the **GNU General Public License v3.0 or later** ([LICENSE](LICENSE)), with an additional app-store distribution permission under GPLv3 Section 7 ([LICENSE-EXCEPTION.md](LICENSE-EXCEPTION.md)).

See [NOTICE.md](NOTICE.md) for full third-party attribution, including:

- **[tinyasr](https://github.com/dkaraush/tinyasr)** & **[TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR)** — GPL-3.0-or-later (with Section 7 app-store exception)
- **YODAS v3** (ESPnet) — CC BY 3.0 training corpus attribution
- **[Silero VAD](https://github.com/snakers4/silero-vad)** — MIT License
- **[kotib.ai](https://kotib.ai/)** — Uzbek model dataset & benchmarking collaboration
