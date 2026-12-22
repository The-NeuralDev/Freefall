<p align="center">
  <img src="freefall%20cover.png" alt="Freefall — Your Mac, at the speed of thought" width="100%" />
</p>

<h1 align="center">Freefall</h1>

<p align="center">
  A local-first macOS voice companion powered by <a href="https://github.com/ml-explore/mlx">MLX</a>.<br />
  Natural, low-latency voice conversation running directly on Apple Silicon — no cloud API keys required.
</p>

<p align="center">
  <a href="https://github.com/The-NeuralDev/Freefall/releases/latest">
    <img src="https://img.shields.io/github/v/release/The-NeuralDev/Freefall?style=flat-square&color=111111" alt="Latest Release" />
  </a>
  <a href="LICENSE">
    <img src="https://img.shields.io/github/license/The-NeuralDev/Freefall?style=flat-square&color=111111" alt="License" />
  </a>
  <img src="https://img.shields.io/badge/macOS-15.6%2B-111111?style=flat-square&logo=apple&logoColor=white" alt="macOS 15.6+" />
  <img src="https://img.shields.io/badge/Apple%20Silicon-M1%E2%80%93M4%2B-111111?style=flat-square" alt="Apple Silicon" />
  <img src="https://img.shields.io/badge/MLX-local%20inference-111111?style=flat-square" alt="MLX Local Inference" />
</p>

<p align="center">
  <a href="#features">Features</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#building-from-source">Building from Source</a> ·
  <a href="#contributing">Contributing</a> ·
  <a href="#license">License</a>
</p>

---

## Overview

Freefall pairs a native **SwiftUI / AppKit** macOS app with a lightweight, loopback-only **Python FastAPI + MLX** sidecar. Audio capture, echo cancellation, speech-to-text, reasoning, and speech synthesis all run on your Mac with no cloud API keys or accounts required.

---

## Features

- **On-device streaming voice pipeline** — End-to-end local STT → LLM → TTS accelerated by Apple Silicon via MLX.
- **Full-duplex audio with barge-in** — Single `AVAudioEngine` graph with `VoiceProcessingIO` hardware echo cancellation so you can interrupt naturally while Freefall is speaking.
- **Floating particle orb** — Transparent, borderless, non-activating `NSPanel` orb that reacts live to listening, thinking, and speaking states without stealing focus.
- **One-click runtime setup** — Bootstraps an isolated Python/MLX environment automatically into `~/Library/Application Support/Freefall/Sidecar/` with no Terminal required.
- **Built-in MCP tools**
  - `freefall-essentials` *(offline)* — date/time, math, unit conversions, timers, clipboard, and Mac system info.
  - `freefall-web-search` *(optional, online)* — live web search, news headlines, and public webpage reading with no API keys required. Toggleable in **Settings**.
- **Privacy by default** — Loopback-only (`127.0.0.1`) sidecar secured with a per-launch random bearer token and parent-PID watchdog. No telemetry, no analytics.

---

## Requirements

| Requirement | Specification |
| --- | --- |
| **Hardware** | Apple Silicon Mac (M1, M2, M3, M4 or newer) — Intel Macs are not supported |
| **OS** | macOS 15.6 or later |
| **Memory** | 16 GB unified memory recommended |
| **Disk** | ~10 GB free space (for the Python/MLX runtime and local model weights) |

---

## Default Model Stack

Models are downloaded on first setup from Hugging Face into `~/Documents/Freefall/models` (configurable in **Settings**).

| Stage | Model | Approx. Size |
| --- | --- | --- |
| **STT** | `mlx-community/nemotron-3.5-asr-streaming-0.6b-8bit` | ~721 MB |
| **LLM** | `mlx-community/gemma-4-e4b-it-4bit` | ~4.8 GB |
| **TTS** | `mlx-community/Kokoro-82M-bf16` (default voice: `af_heart`) | ~371 MB |

---

## Installation

1. Download **`Freefall-1.0.0-arm64.dmg`** from [GitHub Releases](https://github.com/The-NeuralDev/Freefall/releases/latest).
2. Open the DMG and drag **Freefall** into **Applications**.
3. *(Optional)* Verify the download checksum:
   ```bash
   shasum -a 256 Freefall-1.0.0-arm64.dmg
   ```
4. If the build is ad-hoc signed (not notarized), macOS Gatekeeper may block the first launch. Either **Right-click → Open** on `Freefall.app`, or clear the quarantine attribute:
   ```bash
   xattr -cr /Applications/Freefall.app
   ```
5. Launch Freefall, grant **Microphone** permission, and follow the one-click setup to install the local MLX sidecar and download model weights.

---

## Architecture

```text
Freefall.app (SwiftUI + AppKit)
├── AudioEngine           Full-duplex AVAudioEngine + VoiceProcessingIO AEC + VAD + barge-in
├── VoiceController       SSE turn streaming, barge-in cancellation, orb & transcript state
├── SidecarSupervisor     Local venv setup, bearer-auth lifecycle, health polling, downloads
└── UI                    Main shell, Conversation, Models & Voice, Diagnostics, MenuBar, Floating Orb
            │
            │  HTTP + SSE on 127.0.0.1:<random-port> (Bearer token + parent PID watchdog)
            ▼
Sidecar (Python FastAPI + MLX)
├── server.py             Single-executor MLX inference & model inventory/download API
├── mcp_client.py         MCP tool integration layer
├── mcp_builtins.py       Offline essentials tool server
└── mcp_web_search.py     Optional online web search tool server
```

### Repository Structure

```text
.
├── Freefall/             Native macOS SwiftUI/AppKit application
│   ├── App/              Central @Observable AppState & persisted settings
│   ├── Audio/            AVAudioEngine capture, AEC, VAD, and PCM16 playback
│   ├── Voice/            Sidecar supervisor, SSE controller, and models
│   ├── Theme/            Dark studio theme and Liquid Glass helpers
│   └── UI/               Conversation, Orb, Onboarding, Settings, Shell, MenuBar
├── Sidecar/              FastAPI + MLX local inference server & MCP tools
├── scripts/
│   └── build_dmg.sh      Release build, signing, notarization, and DMG packaging
├── Build Plan.md         Long-term architecture & roadmap notes
├── progress.md           Engineering handoff log
└── LICENSE               MIT License
```

---

## Privacy & Security

- **Local execution** — Voice audio, transcription, LLM generation, and TTS run locally on your Mac.
- **No inbound exposure** — The sidecar binds strictly to `127.0.0.1` on a random ephemeral port, requires a per-launch random `Bearer` token, and terminates automatically when the parent app exits.
- **Explicit network usage** — Outbound connections occur only during runtime/model setup or when you enable and call the optional **`freefall-web-search`** MCP tool.
- **No tracking** — Zero telemetry, analytics, or crash reporting services.

Found a security vulnerability? Please avoid opening a public issue — report it privately via GitHub Security Advisories (if enabled) or contact the maintainer directly.

---

## Building from Source

### Xcode

```bash
git clone https://github.com/The-NeuralDev/Freefall.git
cd Freefall
open Freefall.xcodeproj
```

### Release DMG (`arm64`)

```bash
./scripts/build_dmg.sh
```

This builds a Release `arm64` bundle, packages `dist/Freefall-1.0.0-arm64.dmg`, and prints its SHA-256 hash. Only the lightweight sidecar scripts are bundled inside the `.app`; end users bootstrap their Python/MLX environment into `~/Library/Application Support/Freefall/Sidecar/` on first run.

To sign and notarize for a Gatekeeper-clean release:

```bash
DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="freefall-notary" \
./scripts/build_dmg.sh
```

---

## Uninstall

1. Quit Freefall and move `/Applications/Freefall.app` to the Trash.
2. Optionally remove the local sidecar environment and downloaded models:
   ```bash
   rm -rf ~/Library/Application\ Support/Freefall
   rm -rf ~/Documents/Freefall/models
   ```
   *(If you configured a custom model directory in **Settings**, delete that folder instead.)*

---

## Roadmap

Freefall v1.0 focuses on fast, reliable local voice conversation. Planned work documented in [Build Plan.md](Build%20Plan.md) includes:

- Global hotkey (`⌃Space`) and instant kill switch (double-`Esc`)
- Improved turn detection (e.g., Silero VAD)
- Optional local screen/Accessibility perception and computer-use workflows

---

## Contributing

Contributions are welcome!

1. Fork the repository and create a feature branch from `main`.
2. Keep changes focused and test your build locally (`./scripts/build_dmg.sh` or Xcode build + `python3 -m py_compile Sidecar/*.py`).
3. Open a Pull Request describing what changed and why. All PRs require maintainer review and approval before merging.

---

## License

Freefall is licensed under the [MIT License](LICENSE).

Third-party libraries (including `MLX`, `mlx-lm`, `mlx-audio`, `spaCy`, and `eSpeak NG` / `Phonemizer` under GPL-3.0) and separately downloaded model weights remain under their respective licenses. See **Settings → Open-Source Licenses** inside the app for full details.
