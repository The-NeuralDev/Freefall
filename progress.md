# Freefall — Engineering Progress & Agent Handoff

> Last updated: **2026-12-21**
> Goal (current milestone): Nail **local live voice conversation** with the **transparent floating 21st.dev Orb** on **Apple Silicon M3/M4 16 GB** before expanding into screen/AX/camera/computer-use phases from [Build Plan.md](Build%20Plan.md).

---

## 1. Machine & Build Environment

- **Hardware**: Apple M4, **16 GB** unified memory (`arm64`), MacBook Air built-in **3-channel 48 kHz microphone** (`MacBook Air Microphone`) + speakers (`MacBook Air Speakers`).
- **Disk**: 228 GiB SSD — **`8.3 GiB` free** at last check (`df -h /`). Keep an eye on `~/.cache/huggingface/hub/` when downloading large models.
- **OS / Toolchain**: Xcode **27.3** (`27C47`), macOS SDK **27.3**, Homebrew Python **`3.12.16`** at `/opt/homebrew/bin/python3.12` (system `/usr/bin/python3` is `3.9.6`).
- **Xcode project format**: New JSON `Freefall.xcodeproj/project.xcproj` with folder-based target membership (`Freefall/` — any `.swift` file placed under `Freefall/` is automatically compiled into the target).
- **Important build settings**:
  - `ENABLE_APP_SANDBOX = NO` (turned OFF so the app can spawn the local Python MLX sidecar and later support macOS automation per `Build Plan.md` Phase 0).
  - `ENABLE_HARDENED_RUNTIME = YES`.
  - `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`.
  - `SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY = YES` (every file must explicitly `import` what it uses).
- **Entitlements** (`Freefall/Freefall.entitlements`): `com.apple.security.device.audio-input` and `com.apple.security.network.client` (`app-sandbox` removed).
- **Build command**:
  ```bash
  xcodebuild -project Freefall.xcodeproj -scheme Freefall -configuration Debug -derivedDataPath .derivedData build
  ```
- **Last verified build**: **`BUILD SUCCEEDED`** (0 errors, 0 `SendableClosureCaptures` warnings). Standard macOS 27 deprecation warnings exist on `AVAudioEngine` `connect`/`installTap`/`play`.

---

## 2. Current Repository Layout

```text
Freefall/
├── App/
│   └── AppState.swift              # Central @Observable state, persisted settings, orb/session lifecycle, isEngineBusy/isConversationLocked
├── Audio/
│   └── AudioEngine.swift           # Full-duplex AVAudioEngine + VoiceProcessingIO AEC + direct 7ch->mono 16k capture + 900ms pre-roll VAD + barge-in + 24k PCM16 playback
├── Voice/
│   ├── VoiceModels.swift           # VoiceMode, AppSection, KokoroVoiceOption, LLMModelOption, NativeModelOption, ChatMessage, LatencyMetrics, ModelInventoryItem, SidecarHealth
│   ├── SidecarSupervisor.swift     # One-click setup runner, loopback uvicorn launcher w/ bearer token, health poller, parallel model download/delete & local HF cache scanner
│   └── VoiceController.swift       # Coordinates AudioEngine + SSE streaming (/v1/turn/smart, /v1/turn/native) + barge-in cancellation + mode switching
├── Theme/
│   └── LiquidGlass.swift           # Obsidian/zinc dark studio palette, StudioButtonStyle, studioCard, freefallGlass
├── UI/
│   ├── Orb/                        # Exact 21st.dev `konsstepnov/ai-orb` port — TRANSPARENT background across all states
│   │   ├── ParticleOrbRenderer.swift
│   │   ├── OrbView.swift
│   │   └── OrbPanelController.swift
│   ├── Shell/
│   │   └── MainShellView.swift     # Sidebar nav (Conversation / Models & Voice / Diagnostics), Ultra-Low-Latency Native Audio toggle, Floating Orb toggle
│   ├── Conversation/
│   │   └── ConversationView.swift  # Status header, empty orb stage, streaming transcript timeline, inline setup/loading banner, floating command capsule
│   ├── Settings/
│   │   ├── ModelsVoiceView.swift   # Header storage pill, sidecar card w/ one-click setup, mode selector, ALL 6 models w/ parallel cloud download + trash delete + progress bars, Kokoro voice/speed, persona editor
│   │   └── DiagnosticsView.swift   # Latency tiles, live RMS meter w/ amber VAD threshold marker, VAD/silence sliders, live sidecar log viewer
│   ├── MenuBar/
│   │   └── MenuBarView.swift       # Popover w/ 22pt live orb, Ultra-Low-Latency Native Audio toggle, Start/Stop/Set Up, Mute, Orb toggle, Open Freefall, Quit
│   └── Onboarding/
│       ├── WelcomeView.swift
│       └── PermissionsView.swift
├── FreefallApp.swift
├── ContentView.swift
├── Freefall.entitlements
└── Assets.xcassets/

Sidecar/
├── .venv/                          # Python 3.12 virtualenv created by one-click in-app setup
├── requirements.txt                # MLX + FastAPI + lightweight Kokoro G2P deps (NO torch!)
├── setup.sh                        # Idempotent Python 3.12 venv + pip installer w/ STAGE: markers
└── server.py                       # FastAPI loopback-only MLX server (127.0.0.1, Bearer auth, parent-PID watchdog)
```

---

## 3. Sidecar Runtime & Installed Package Versions

Located in `Sidecar/.venv/` (installed via in-app one-click setup):
- **`mlx`**: `0.33.0`
- **`mlx-metal`**: `0.33.0`
- **`mlx-lm`**: `0.32.2`
- **`mlx-audio`**: `0.6.12`
- **`spacy`**: `3.8.21` + `en-core-web-sm==3.8.0` (auto-downloaded by Kokoro on first run)
- **`num2words`**, **`phonemizer-fork`**, **`espeakng-loader`**, **`misaki`** (`0.9.4`)
- **Do NOT install `misaki[en]`** — it drags in `spacy-curated-transformers` → `torch` (`125 MB` wheel + huge extracted footprint), which previously caused `No space left on device`. `Sidecar/requirements.txt` pins the lightweight deps directly instead.

---

## 4. What Is Currently Cached in `~/.cache/huggingface/hub/`

- **`mlx-community/LFM2.5-Audio-1.5B-5bit`** — **Downloaded** (`~1,867.5 MB`, verified working end-to-end for both text and voice input/output).
- **`mlx-community/parakeet-tdt-0.6b-v3`** — **Downloaded** (`~2,392.7 MB`).
- **NOT downloaded** (`0 MB`):
  - `lukey03/Qwen3.5-9B-abliterated-MLX-4bit` (~5.5 GB)
  - `mlx-community/Qwen3-8B-abliterated-v2-mxfp4` (~4.8 GB)
  - `mlx-community/Kokoro-82M-bf16` (~320 MB)
  - `mlx-community/LFM2.5-Audio-1.5B-bf16` (~3.0 GB)

> Earlier we deleted `Qwen3.5-9B-abliterated`, `Kokoro-82M-bf16`, and `parakeet-tdt-0.6b-v3` (reclaiming 7.55 GB); `parakeet-tdt-0.6b-v3` was later re-downloaded when the user toggled into Smart Uncensored. Hugging Face uses shared Xet blobs under `~/.cache/huggingface/hub/blobs/` symlinked from `models--<org>--<repo>/blobs/*` — **always** ref-count symlinks before deleting blobs (both `Sidecar/server.py` and `SidecarSupervisor.swift` already do this safely).

---

## 5. Sidecar HTTP API (`Sidecar/server.py`)

Binds strictly to `127.0.0.1:<random_free_port>`. Requires `Authorization: Bearer <FREEFALL_TOKEN>` (except if env var unset). Exits automatically if `FREEFALL_PARENT_PID` dies.

| Endpoint | Method | Purpose |
|---|---|---|
| `/health` | `GET` | Mode, `ready`, `loading`, `loading_stage`, `last_error`, `loaded_models`, cached `memory_mb` (never calls `mx` from FastAPI thread) |
| `/v1/voices` | `GET` | Curated Kokoro voice list (`af_heart`, `af_bella`, `af_nova`, `am_michael`, `am_adam`, `bf_emma`, `bm_george`) |
| `/v1/models/inventory` | `GET` | Real cache status for all 6 `KNOWN_MODELS`: `downloaded`, `size_mb`, `downloaded_mb` (incl. `.incomplete`), `total_mb`, `progress`, `downloading`, `error` |
| `/v1/models/download` | `POST` | `{model_id}` — spawns an **independent daemon thread** per model (true concurrent parallel downloads, fetches exact `total_mb` via `HfApi().model_info(..., files_metadata=True)` then runs `snapshot_download`) |
| `/v1/models/delete` | `POST` | `{model_id}` — unloads resident model on `MLX_EXECUTOR`, removes repo dir, safely prunes unreferenced shared Xet blobs |
| `/v1/mode` | `POST` | `{mode, stt_model?, llm_model?, tts_model?, native_model?}` — unloads opposite stack first to protect 16 GB RAM, then loads target mode on `MLX_EXECUTOR` |
| `/v1/turn/smart` | `POST` (SSE) | `Parakeet TDT 0.6B v3` STT → `Qwen3.5-9B-abliterated` / `Qwen3-8B-abliterated` (`stream_generate`) → `ClauseChunker` → `Kokoro-82M` 24 kHz PCM16 |
| `/v1/turn/native` | `POST` (SSE) | `LFM2.5-Audio-1.5B` `generate_interleaved` → text deltas + overlapped 24 kHz PCM16 chunks |
| `/v1/cancel/{request_id}` | `POST` | Sets `threading.Event` immediately for barge-in cancellation |
| `/v1/reset` | `POST` | Clears conversation history |

---

## 6. Critical Bugs Found & Fixed (Do NOT Regress These!)

1. **Old Prototype Removed Completely**
   - Deleted `Freefall/Audio/{AudioEngine,PitchAnalyzer,SpeechOut,SpeechService}.swift` and `Freefall/Conversation/{ConversationOrchestrator,FoundationModelClient}.swift` (`AVSpeechSynthesizer` bypassed `AVAudioEngine` AEC; `FoundationModels` was non-streaming and robotic; `SFSpeechRecognizer` dropped words on restart).
2. **21st.dev `AIOrb` Port (`Freefall/UI/Orb/`)**
   - Full mathematical port of `konsstepnov/ai-orb` with all 9 modes (`orbits`, `globe`, `rubik`, `wave`, `web`, `braid`, `ribbon`, `ring`, `morph`), exact `20`/`32`/`64` tuning tables, 200 ms crossfades, and semantic tones (`primary`, `muted`, `attention`, `critical`).
   - **Transparent background everywhere** (`OrbChromeView` is just `84pt` `AIOrbView` on `Color.clear` inside a `104×104` borderless `NSPanel`, no circle backing/border/shadow).
   - **Do NOT add demo galleries/showcases into the main app UI** — the orb should be driven purely by live `appState.orbState`.
   - **Orb appears ONLY when a session starts** (`startSession()` → `showOrb()`; `stopSession()` → `hideOrb()`). `isOrbVisible` defaults to `false`.
3. **MLX 0.33 Per-Thread GPU Stream Crash**
   - Error: `RuntimeError: There is no Stream(gpu, 0) in current thread.`
   - **Fix**: Single persistent `MLX_EXECUTOR = ThreadPoolExecutor(max_workers=1, thread_name_prefix="freefall-mlx")`. **Every** MLX call (`load_smart`, `load_native`, `turn_smart`, `turn_native`, unload, cache clear) must run on `MLX_EXECUTOR`. `/health` reads cached `self.last_memory_mb`.
4. **`mlx-audio 0.6.12` LFM2.5-Audio API Mismatches**
   - `processor.decode_with_detokenizer` **does NOT exist** → use `processor.decode_audio(codes, codec="detokenizer")`.
   - `generate_interleaved` must use the upstream recipe: system prompt `"Respond with interleaved text and audio."`, greedy text, `audio_temperature=0.65` (lowered from `1.0` to reduce hiss), `audio_top_k=4`.
   - Explicitly filter `TEXT_END_TOKEN` (`130`) and `AUDIO_EOS_TOKEN` (`2048`).
   - Verified benchmark on M4 16 GB (`native_audio`, `LFM2.5-Audio-1.5B-5bit`): `ttft_ms: 587.1`, `first_audio_ms: 939.5`, `total_ms: 2186.2` for 4.80 s of audio (**>2× real-time**), `memory_mb: 1493.8 MB`.
5. **7-Channel `VoiceProcessingIO` Zero-Audio Bug (MacBook Air M4)**
   - Live probe revealed enabling `inputNode.setVoiceProcessingEnabled(true)` changes the 3-ch 48 kHz built-in mic into a **7-channel** 48 kHz deinterleaved stream where all 7 channels carry identical copies of the echo-cancelled mono signal.
   - `AVAudioConverter` silently returned `status = .haveData, error = nil, frameLength > 0` with **all `0.0` samples** (`maxConvRMS = 0.0`).
   - **Fix**: Bypassed `AVAudioConverter` completely on capture in `AudioEngine.extractMono16kDirect(from:)`. Picks the highest-RMS channel directly and applies 3:1 averaged decimation (`48 kHz → 16 kHz`, with linear resampling fallback for other rates).
6. **Cropped Initial Speech & Broken Playback Clarity**
   - Capture pre-roll raised from `300 ms` → **`900 ms`** (`14,400` samples @ 16 kHz), onset triggers in **1 frame** on clear speech (`>= vadThreshold * 1.45`), default `vadThreshold = 0.015` (UserDefaults key `freefall.vadThreshold.v2`), DC-offset removal + quiet-mic `tanh` normalization (`normalizeQuietUtterance`).
   - Sidecar `turn_native` switched from isolated chunk decoding (`MAE vs full = 0.01041`) to **6-frame left-context overlap decoding** (`MAE vs full = 0.00269`, **4× cleaner**) + **16 ms raised-cosine crossfade** (`384` samples) + DC removal. Exact `spf = 1920` samples/frame @ 24 kHz.
   - Removed the forced 4 ms fade-to-zero on *every* playback chunk in `AudioEngine.enqueuePCM16` (now fades in only when starting from silence).
7. **`mlx_lm 0.32.2` & `mlx_audio 0.6.12` Smart Uncensored API Fixes**
   - `lukey03/Qwen3.5-9B-abliterated-MLX-4bit` tags `config.json` with `"model_type": "qwen3_5_text"` → added `mlu.MODEL_REMAPPING.setdefault("qwen3_5_text", "qwen3_5")` before `load_llm(...)`.
   - `mlx_lm.stream_generate` removed `temp=` → use `sampler=make_sampler(temp=req.temperature)`.
   - `mlx_audio.tts.utils.load_model` requires `pathlib.Path` → use `mlx_audio.tts.utils.load` (accepts HF repo ID strings).
   - `ParakeetTDT.generate` called with `audio=wav_path` (no unsupported `max_tokens`/`temperature` kwargs).
   - Fixed `ClauseChunker` bug where slicing `<think>` tags cleared `self._buf` prematurely (`update_buf=False`).
   - Verified `Kokoro-82M-bf16` generates clean 24 kHz audio once lightweight deps (`num2words`, `phonemizer-fork`, `espeakng-loader`, `spacy`) are installed.
8. **UI Locking & Navigation Bugs**
   - Fixed misplaced `.disabled(...)` in `MainShellView.swift` that had locked all 3 sidebar tabs when idle (now sits solely on the Floating Orb toggle).
   - `startSession()` now checks `sidecar.lastHealth?.ready == true` **before** opening the mic or showing the floating orb; redirects to **Models & Voice** if loading is needed.
   - Changing mode/settings or loading sets observable `appState.isLoadingMode = true`, immediately stopping mic, hiding orb, and disabling the `Conversation` tab (with a mini spinner) until ready.
   - All cloud download buttons stay enabled during `isEngineBusy` so multiple downloads run concurrently in parallel.

---

## 7. Known Gaps & Recommended Next Steps

1. **Refine audio quality & turn detection (highest impact right now)**:
   - Upgrade RMS energy VAD in `AudioEngine.swift` to **Silero VAD** (via `FluidAudio` Core ML on ANE, or lightweight ONNX/CoreML) so background fan/typing noise never triggers false turns or muddies utterance edges.
   - Test **Smart Uncensored** end-to-end live voice once disk space allows downloading `Qwen3-8B-abliterated-v2-mxfp4` (~4.8 GB) + `Kokoro-82M-bf16` (~320 MB) — `parakeet-tdt-0.6b-v3` is already cached.
   - Test **`LFM2.5-Audio-1.5B-bf16`** (~3.0 GB) vs `5bit` if staying on direct audio-to-audio (removes 5-bit quantization grain).
   - Add a **cancel download** button / endpoint for in-flight HF downloads.
2. **Multi-turn context for `native_audio`**:
   - Currently `turn_native` creates a fresh single-turn `ChatState` per request (unlike `turn_smart`, which keeps rolling `manager.history[-12:]`). Add rolling multi-turn context management carefully so KV/memory stays bounded on 16 GB.
3. **Optional 3rd Engine — `PersonaPlex-7B-v1` / `Haru-4B`**:
   - If the user wants true full-duplex phone-call vibe beyond `LFM2.5-Audio`, integrate `mu-hashmi/personaplex-mlx` (`aufklarer/PersonaPlex-7B-MLX-4bit`, ~5.3 GB, gated NVIDIA Open Model License) or `Haru-4B` (8-bit MLX, ~6.6 GB, Apache 2.0; note 4-bit collapses to gibberish). Both are weaker at factual reasoning/tool-calling than Qwen 8B/9B.
4. **Move to `Build Plan.md` Phase 1–2 / 5+ once live conversation is rock-solid**:
   - Global hotkey (`⌃Space`) + double-`Esc` kill switch.
   - ScreenCaptureKit (`ScreenStreamer`) + `AXObserver` + teach-mode transparent overlay (`OverlayWindow`).
   - Action executor + `TakeoverMonitor` + `SafetyGate`.
   - Remove unused `Freefall/ContentView.swift` if Xcode previews don't need it.

---

## 8. Quick Verification Checklist for Next Agent

```bash
# Build app
xcodebuild -project Freefall.xcodeproj -scheme Freefall -configuration Debug -derivedDataPath .derivedData build

# Syntax-check sidecar & setup script
python3 -m py_compile Sidecar/server.py && bash -n Sidecar/setup.sh

# Inspect live HF cache inventory
Sidecar/.venv/bin/python3 -c 'import sys; sys.path.insert(0,"Sidecar"); import server; print(server.inventory.snapshot())'

# Check free disk space
df -h /
```
