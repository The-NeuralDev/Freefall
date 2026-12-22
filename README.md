<p align="center">
  <img src="freefall%20cover.png" alt="Freefall — Your Mac, at the speed of thought" width="100%" />
</p>

# Freefall

A local-first macOS voice companion powered by [MLX](https://github.com/ml-explore/mlx). Talk naturally with a streaming voice pipeline running directly on your Apple Silicon Mac — no cloud API keys required.

## Requirements

- **Mac:** Apple Silicon (M1, M2, M3, M4 or newer) — Intel Macs are not supported
- **OS:** macOS 15.6 or later
- **Memory:** 16 GB unified memory recommended
- **Disk:** ~10 GB free space (for the Python/MLX runtime and local model weights)

## How It Works

Freefall pairs a native SwiftUI macOS app with a local Python FastAPI/MLX sidecar (`127.0.0.1`, bearer-authenticated):

- **Speech-to-Text (STT):** `mlx-community/nemotron-3.5-asr-streaming-0.6b-8bit` (~721 MB)
- **Language Model (LLM):** `mlx-community/gemma-4-e4b-it-4bit` (~4.8 GB)
- **Text-to-Speech (TTS):** `mlx-community/Kokoro-82M-bf16` (~371 MB, default voice `af_heart`)

Models are downloaded separately on first setup from Hugging Face into `~/Documents/Freefall/models` (configurable in **Settings**).

### Built-in Tools (MCP)

- **`freefall-essentials`** (offline): date/time, math, unit conversions, timers, clipboard, and Mac system info.
- **`freefall-web-search`** (optional, online): live web search, news headlines, and public webpage reading with no API keys required.

## Privacy

- Voice audio, transcription, LLM generation, and speech synthesis all run locally on your Mac.
- Internet access is only used when downloading the runtime/models during setup, or when you invoke the optional **`freefall-web-search`** MCP tool (which can be disabled in **Settings**).
- No telemetry or analytics.

## Installation

1. Download `Freefall-1.0.0-arm64.dmg` from [GitHub Releases](https://github.com/The-NeuralDev/Freefall/releases/latest).
2. Open the DMG and drag **Freefall** into **Applications**.
3. Verify the checksum if desired:
   ```bash
   shasum -a 256 Freefall-1.0.0-arm64.dmg
   ```
4. Because this build is ad-hoc signed (not notarized yet), macOS Gatekeeper will warn on first launch — no Terminal needed:
   1. Try to open **Freefall** once, then click **Done** on the warning dialog.
   2. Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**.
   
   *(Fallback if you see "app is damaged": run `xattr -cr /Applications/Freefall.app` in Terminal.)*
5. Launch Freefall, grant **Microphone** permission, and follow the one-click setup to install the local MLX sidecar and download models.

## Uninstall

1. Quit Freefall and move `/Applications/Freefall.app` to the Trash.
2. Remove local runtime and model data if you no longer need them:
   ```bash
   rm -rf ~/Library/Application\ Support/Freefall
   rm -rf ~/Documents/Freefall/models
   ```
   *(If you selected a custom model folder in Settings, delete that folder instead.)*

## Building from Source

```bash
git clone https://github.com/The-NeuralDev/Freefall.git
cd Freefall
open Freefall.xcodeproj
```

To build a distributable DMG (Release, `arm64`):

```bash
./scripts/build_dmg.sh
```

The script outputs `dist/Freefall-1.0.0-arm64.dmg` along with its SHA-256 hash. It bundles only the lightweight sidecar scripts — end users bootstrap their Python/MLX environment automatically into `~/Library/Application Support/Freefall/Sidecar/`.

For a Gatekeeper-clean notarized release:

```bash
DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="freefall-notary" \
./scripts/build_dmg.sh
```

## License

Freefall is released under the [MIT License](LICENSE).

Third-party libraries (including `MLX`, `mlx-lm`, `mlx-audio`, `spaCy`, `eSpeak NG`/`Phonemizer` GPL-3.0) and separately downloaded model weights remain under their respective licenses. See **Settings → Open-Source Licenses** inside the app for details.
