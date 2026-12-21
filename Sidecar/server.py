"""
Freefall Local MLX Voice Sidecar

Serves two local-only voice modes on 127.0.0.1 with bearer token auth:
  1. smart_uncensored (default, recommended for M3/M4 16GB):
       STT (Parakeet TDT 0.6B v3 MLX)
       -> Uncensored LLM (Qwen3.5-9B-abliterated-MLX-4bit or Qwen3-8B-abliterated)
       -> Streaming TTS (Kokoro-82M-bf16, 24 kHz PCM int16)
  2. native_audio (Ultra-Low-Latency Native Audio toggle):
       Direct Audio-In -> Audio-Out via LFM2.5-Audio-1.5B-5bit (MLX)
       emitting interleaved text deltas + 24 kHz PCM int16 chunks.

Strictly binds to loopback (127.0.0.1). No outbound traffic except explicit
Hugging Face model download/loading.
"""

from __future__ import annotations

import asyncio
import base64
from concurrent.futures import ThreadPoolExecutor
import gc
import io
import json
import os
import re
import signal
import sys
import tempfile
import threading
import time
import traceback
from contextlib import asynccontextmanager
from typing import Any, AsyncIterator, Dict, List, Optional

import numpy as np
import soundfile as sf
from fastapi import Depends, FastAPI, Header, HTTPException
from fastapi.responses import JSONResponse, StreamingResponse
from pydantic import BaseModel

# ---------------------------------------------------------------------------
# Configuration & Constants
# ---------------------------------------------------------------------------

AUTH_TOKEN = os.environ.get("FREEFALL_TOKEN", "")
PARENT_PID = int(os.environ.get("FREEFALL_PARENT_PID", "0") or "0")

DEFAULT_STT_MODEL = os.environ.get(
    "FREEFALL_STT_MODEL", "mlx-community/parakeet-tdt-0.6b-v3"
)
DEFAULT_LLM_MODEL = os.environ.get(
    "FREEFALL_LLM_MODEL", "lukey03/Qwen3.5-9B-abliterated-MLX-4bit"
)
DEFAULT_TTS_MODEL = os.environ.get(
    "FREEFALL_TTS_MODEL", "mlx-community/Kokoro-82M-bf16"
)
DEFAULT_NATIVE_MODEL = os.environ.get(
    "FREEFALL_NATIVE_MODEL", "mlx-community/LFM2.5-Audio-1.5B-5bit"
)

KNOWN_MODELS = [
    "lukey03/Qwen3.5-9B-abliterated-MLX-4bit",
    "mlx-community/Qwen3-8B-abliterated-v2-mxfp4",
    "mlx-community/parakeet-tdt-0.6b-v3",
    "mlx-community/Kokoro-82M-bf16",
    "mlx-community/LFM2.5-Audio-1.5B-5bit",
    "mlx-community/LFM2.5-Audio-1.5B-bf16",
]

KOKORO_VOICES = [
    {"id": "af_heart", "label": "Heart (US Female)", "lang": "a"},
    {"id": "af_bella", "label": "Bella (US Female)", "lang": "a"},
    {"id": "af_nova", "label": "Nova (US Female)", "lang": "a"},
    {"id": "am_michael", "label": "Michael (US Male)", "lang": "a"},
    {"id": "am_adam", "label": "Adam (US Male)", "lang": "a"},
    {"id": "bf_emma", "label": "Emma (UK Female)", "lang": "b"},
    {"id": "bm_george", "label": "George (UK Male)", "lang": "b"},
]

DEFAULT_SYSTEM_PROMPT = (
    "You are Freefall, a sharp, natural, unfiltered local voice companion on the user's Mac. "
    "Respond directly in concise spoken English (1 to 3 sentences unless asked for more). "
    "Use contractions and a calm conversational tone. Never use markdown, bullet lists, emojis, "
    "code blocks, or robotic disclaimers."
)

# MLX 0.33+ maintains GPU streams per thread; run ALL MLX calls on one dedicated worker thread.
MLX_EXECUTOR = ThreadPoolExecutor(max_workers=1, thread_name_prefix="freefall-mlx")


# ---------------------------------------------------------------------------
# Runtime State
# ---------------------------------------------------------------------------

class CancelRegistry:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._events: Dict[str, threading.Event] = {}

    def register(self, req_id: str) -> threading.Event:
        ev = threading.Event()
        with self._lock:
            self._events[req_id] = ev
        return ev

    def cancel(self, req_id: str) -> bool:
        with self._lock:
            ev = self._events.get(req_id)
            if ev is not None:
                ev.set()
                return True
        return False

    def clear(self, req_id: str) -> None:
        with self._lock:
            self._events.pop(req_id, None)


class ModelManager:
    def __init__(self) -> None:
        self.lock = threading.RLock()
        self.mode: str = "smart_uncensored"
        self.loading: bool = False
        self.loading_stage: str = ""
        self.last_error: str = ""

        # Smart Uncensored models
        self.stt_model_id: str = DEFAULT_STT_MODEL
        self.llm_model_id: str = DEFAULT_LLM_MODEL
        self.tts_model_id: str = DEFAULT_TTS_MODEL
        self.stt_model: Any = None
        self.llm_model: Any = None
        self.llm_tokenizer: Any = None
        self.tts_model: Any = None

        # Native Audio (LFM2.5-Audio)
        self.native_model_id: str = DEFAULT_NATIVE_MODEL
        self.native_model: Any = None
        self.native_processor: Any = None

        # Conversation history (shared lightweight text turns for Smart mode)
        self.history: List[Dict[str, str]] = []
        self.native_chat: Any = None
        self.last_memory_mb: float = 0.0

    def _clear_mlx_cache(self) -> None:
        gc.collect()
        try:
            import mlx.core as mx
            if hasattr(mx, "clear_cache"):
                mx.clear_cache()
            elif hasattr(mx, "metal") and hasattr(mx.metal, "clear_cache"):
                mx.metal.clear_cache()
        except Exception:
            pass

    def unload_smart(self) -> None:
        with self.lock:
            self.stt_model = None
            self.llm_model = None
            self.llm_tokenizer = None
            self.tts_model = None
            self._clear_mlx_cache()
            self.last_memory_mb = self.active_memory_mb()

    def unload_native(self) -> None:
        with self.lock:
            self.native_model = None
            self.native_processor = None
            self.native_chat = None
            self._clear_mlx_cache()
            self.last_memory_mb = self.active_memory_mb()

    def active_memory_mb(self) -> float:
        try:
            import mlx.core as mx
            if hasattr(mx, "get_active_memory"):
                val = round(float(mx.get_active_memory()) / (1024 * 1024), 1)
                self.last_memory_mb = val
                return val
            if hasattr(mx, "metal") and hasattr(mx.metal, "get_active_memory"):
                val = round(float(mx.metal.get_active_memory()) / (1024 * 1024), 1)
                self.last_memory_mb = val
                return val
        except Exception:
            pass
        return self.last_memory_mb

    def is_ready(self) -> bool:
        if self.mode == "native_audio":
            return self.native_model is not None and self.native_processor is not None
        return (
            self.stt_model is not None
            and self.llm_model is not None
            and self.tts_model is not None
        )

    def status_dict(self) -> Dict[str, Any]:
        loaded: List[str] = []
        if self.stt_model is not None:
            loaded.append(self.stt_model_id)
        if self.llm_model is not None:
            loaded.append(self.llm_model_id)
        if self.tts_model is not None:
            loaded.append(self.tts_model_id)
        if self.native_model is not None:
            loaded.append(self.native_model_id)

        return {
            "ok": True,
            "mode": self.mode,
            "ready": self.is_ready(),
            "loading": self.loading,
            "loading_stage": self.loading_stage,
            "last_error": self.last_error,
            "loaded_models": loaded,
            "memory_mb": self.last_memory_mb,
            "stt_model": self.stt_model_id,
            "llm_model": self.llm_model_id,
            "tts_model": self.tts_model_id,
            "native_model": self.native_model_id,
            "history_turns": len(self.history),
        }

    def load_smart(
        self,
        stt_model: Optional[str] = None,
        llm_model: Optional[str] = None,
        tts_model: Optional[str] = None,
    ) -> None:
        with self.lock:
            self.loading = True
            self.last_error = ""
            try:
                # Free native model first so 16GB M4 stays comfortably under pressure
                if self.native_model is not None:
                    self.loading_stage = "Unloading native audio model..."
                    self.unload_native()

                target_stt = stt_model or self.stt_model_id
                target_llm = llm_model or self.llm_model_id
                target_tts = tts_model or self.tts_model_id

                if self.stt_model is None or target_stt != self.stt_model_id:
                    self.loading_stage = f"Loading STT ({target_stt.split('/')[-1]})..."
                    self.stt_model = None
                    self._clear_mlx_cache()
                    from mlx_audio.stt.utils import load as load_stt
                    self.stt_model = load_stt(target_stt)
                    self.stt_model_id = target_stt

                if self.llm_model is None or target_llm != self.llm_model_id:
                    self.loading_stage = f"Loading LLM ({target_llm.split('/')[-1]})..."
                    self.llm_model = None
                    self.llm_tokenizer = None
                    self._clear_mlx_cache()
                    from mlx_lm import load as load_llm
                    import mlx_lm.utils as mlu
                    # Some Qwen3.5 text-only HF checkpoints tag model_type as "qwen3_5_text".
                    mlu.MODEL_REMAPPING.setdefault("qwen3_5_text", "qwen3_5")
                    self.llm_model, self.llm_tokenizer = load_llm(target_llm)
                    self.llm_model_id = target_llm

                if self.tts_model is None or target_tts != self.tts_model_id:
                    self.loading_stage = f"Loading TTS ({target_tts.split('/')[-1]})..."
                    self.tts_model = None
                    self._clear_mlx_cache()
                    from mlx_audio.tts.utils import load as load_tts
                    self.tts_model = load_tts(target_tts)
                    self.tts_model_id = target_tts

                self.mode = "smart_uncensored"
                self.loading_stage = "Ready"
            except Exception as exc:
                self.last_error = str(exc)
                self.loading_stage = f"Error: {exc}"
                traceback.print_exc()
                raise
            finally:
                self.loading = False

    def load_native(self, native_model: Optional[str] = None) -> None:
        with self.lock:
            self.loading = True
            self.last_error = ""
            try:
                # Free 9B smart stack first so 16GB unified memory stays light (~1.5GB)
                if any(x is not None for x in (self.stt_model, self.llm_model, self.tts_model)):
                    self.loading_stage = "Unloading Smart Uncensored stack..."
                    self.unload_smart()

                target_native = native_model or self.native_model_id
                if self.native_model is None or target_native != self.native_model_id:
                    self.loading_stage = f"Loading Native Audio ({target_native.split('/')[-1]})..."
                    self.native_model = None
                    self.native_processor = None
                    self._clear_mlx_cache()
                    from mlx_audio.sts.models.lfm_audio import (
                        LFM2AudioModel,
                        LFM2AudioProcessor,
                    )
                    self.native_model = LFM2AudioModel.from_pretrained(target_native)
                    self.native_processor = LFM2AudioProcessor.from_pretrained(target_native)
                    self.native_model_id = target_native
                    self.native_chat = None

                self.mode = "native_audio"
                self.loading_stage = "Ready"
            except Exception as exc:
                self.last_error = str(exc)
                self.loading_stage = f"Error: {exc}"
                traceback.print_exc()
                raise
            finally:
                self.loading = False

    def reset_history(self) -> None:
        with self.lock:
            self.history.clear()
            self.native_chat = None


manager = ModelManager()
cancels = CancelRegistry()


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _sse(payload: Dict[str, Any]) -> str:
    return f"data: {json.dumps(payload, ensure_ascii=False)}\n\n"


def _waveform_to_pcm16_b64(waveform: Any) -> str:
    arr = np.asarray(waveform, dtype=np.float32).squeeze()
    if arr.ndim > 1:
        arr = arr.mean(axis=-1)
    if arr.size == 0:
        return ""
    # Remove any DC offset before clamping so chunks join cleanly.
    arr = arr - float(np.mean(arr))
    clipped = np.clip(arr, -1.0, 1.0)
    pcm16 = (clipped * 32767.0).astype("<i2")
    return base64.b64encode(pcm16.tobytes()).decode("ascii")


def _clean_for_speech(text: str) -> str:
    text = re.sub(r"```.*?```", " ", text, flags=re.DOTALL)
    text = re.sub(r"`([^`]+)`", r"\1", text)
    text = re.sub(r"https?://\S+", " ", text)
    text = re.sub(r"[*_#]+", "", text)
    text = re.sub(r"<think>.*?</think>", "", text, flags=re.DOTALL)
    text = re.sub(r"\s+", " ", text).strip()
    return text


def _strip_think_tags(text: str) -> str:
    return re.sub(r"<think>.*?</think>", "", text, flags=re.DOTALL).strip()


class ClauseChunker:
    """Splits streaming LLM text into natural, fast-to-speak clauses."""

    def __init__(self) -> None:
        self._buf = ""
        self._inside_think = False

    def push(self, delta: str) -> List[str]:
        self._buf += delta
        chunks: List[str] = []

        # Strip streaming <think>...</think> blocks so reasoning tokens aren't spoken
        while True:
            if not self._inside_think:
                start = self._buf.find("<think>")
                if start != -1:
                    before = self._buf[:start]
                    self._buf = self._buf[start + len("<think>"):]
                    self._inside_think = True
                    chunks.extend(self._extract_ready(before, force=True, update_buf=False))
                    continue
                break
            else:
                end = self._buf.find("</think>")
                if end != -1:
                    self._buf = self._buf[end + len("</think>"):]
                    self._inside_think = False
                    continue
                return chunks

        chunks.extend(self._extract_ready(self._buf, force=False))
        return chunks

    def flush(self) -> List[str]:
        if self._inside_think:
            self._buf = ""
            self._inside_think = False
            return []
        out = self._extract_ready(self._buf, force=True)
        self._buf = ""
        return out

    def _extract_ready(self, text: str, force: bool, update_buf: bool = True) -> List[str]:
        ready: List[str] = []
        working = text
        while True:
            match = re.search(r"([.!?]+)(\s+|$)", working)
            if match and match.end() >= 4:
                seg = _clean_for_speech(working[: match.end()])
                if seg:
                    ready.append(seg)
                working = working[match.end() :]
                continue

            # Cut on clause boundary once enough words accumulated for snappy TTFB
            clause = re.search(r"([,;—–:]\s+)", working)
            if clause and len(working[: clause.end()].split()) >= 6:
                seg = _clean_for_speech(working[: clause.end()])
                if seg:
                    ready.append(seg)
                working = working[clause.end() :]
                continue
            break

        if force:
            rem = _clean_for_speech(working)
            if rem:
                ready.append(rem)
            if update_buf:
                self._buf = ""
        elif update_buf:
            self._buf = working
        return ready


def _decode_audio_b64_to_wav_path(audio_b64: str) -> str:
    raw = base64.b64decode(audio_b64)
    fd, path = tempfile.mkstemp(suffix=".wav", prefix="freefall_")
    with os.fdopen(fd, "wb") as f:
        f.write(raw)
    return path


def _synthesize_kokoro(text: str, voice: str, speed: float, cancel_ev: threading.Event) -> List[tuple[int, str]]:
    if manager.tts_model is None or not text.strip():
        return []
    lang_code = "b" if voice.startswith("b") else "a"
    out: List[tuple[int, str]] = []
    for result in manager.tts_model.generate(
        text=text,
        voice=voice,
        speed=speed,
        lang_code=lang_code,
    ):
        if cancel_ev.is_set():
            break
        sr = int(getattr(result, "sample_rate", 24000))
        b64 = _waveform_to_pcm16_b64(result.audio)
        if b64:
            out.append((sr, b64))
    return out


# ---------------------------------------------------------------------------
# FastAPI Lifespan & Parent Watchdog
# ---------------------------------------------------------------------------

def _start_parent_watchdog(pid: int) -> None:
    if pid <= 0:
        return

    def _watch() -> None:
        while True:
            time.sleep(2.0)
            try:
                os.kill(pid, 0)
            except OSError:
                os.kill(os.getpid(), signal.SIGTERM)
                return

    t = threading.Thread(target=_watch, daemon=True)
    t.start()


@asynccontextmanager
async def lifespan(app: FastAPI):
    _start_parent_watchdog(PARENT_PID)
    yield
    loop = asyncio.get_running_loop()
    try:
        await loop.run_in_executor(MLX_EXECUTOR, manager.unload_smart)
        await loop.run_in_executor(MLX_EXECUTOR, manager.unload_native)
    except Exception:
        pass
    MLX_EXECUTOR.shutdown(wait=False)


app = FastAPI(title="Freefall MLX Sidecar", lifespan=lifespan)


def require_auth(authorization: Optional[str] = Header(default=None)) -> None:
    if not AUTH_TOKEN:
        return
    if authorization != f"Bearer {AUTH_TOKEN}":
        raise HTTPException(status_code=401, detail="Invalid bearer token")


# ---------------------------------------------------------------------------
# Request Models
# ---------------------------------------------------------------------------

class ModelInventoryState:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.downloading: Dict[str, bool] = {}
        self.total_mb: Dict[str, float] = {}
        self.errors: Dict[str, str] = {}

    @staticmethod
    def _hub_dir() -> str:
        return os.path.expanduser("~/.cache/huggingface/hub")

    @staticmethod
    def _repo_dir(model_id: str) -> str:
        safe = "models--" + model_id.replace("/", "--")
        return os.path.join(ModelInventoryState._hub_dir(), safe)

    @classmethod
    def _repo_size_and_downloaded(cls, model_id: str) -> tuple[bool, float, float]:
        rdir = cls._repo_dir(model_id)
        if not os.path.isdir(rdir):
            return False, 0.0, 0.0
        seen: set[str] = set()
        complete_bytes = 0
        incomplete_bytes = 0
        has_weights = False
        for root, _, files in os.walk(rdir):
            for name in files:
                p = os.path.join(root, name)
                if name.endswith(".incomplete"):
                    try:
                        incomplete_bytes += os.path.getsize(p)
                    except OSError:
                        pass
                    continue
                real = os.path.realpath(p)
                if real in seen or not os.path.isfile(real):
                    continue
                seen.add(real)
                sz = os.path.getsize(real)
                complete_bytes += sz
                if name.endswith(".safetensors") or sz > 20 * 1024 * 1024:
                    has_weights = True
        return (
            has_weights,
            round(complete_bytes / (1024 * 1024), 1),
            round((complete_bytes + incomplete_bytes) / (1024 * 1024), 1),
        )

    def snapshot(self) -> List[Dict[str, Any]]:
        out: List[Dict[str, Any]] = []
        with self._lock:
            dl_copy = dict(self.downloading)
            tot_copy = dict(self.total_mb)
            err_copy = dict(self.errors)
        for mid in KNOWN_MODELS:
            downloaded, size_mb, dl_mb = self._repo_size_and_downloaded(mid)
            total = tot_copy.get(mid, 0.0)
            is_dl = dl_copy.get(mid, False)
            progress = 0.0
            if downloaded:
                progress = 1.0
            elif is_dl and total > 0:
                progress = min(0.99, max(0.01, dl_mb / total))
            out.append(
                {
                    "id": mid,
                    "downloaded": downloaded,
                    "size_mb": size_mb,
                    "downloaded_mb": dl_mb,
                    "total_mb": total,
                    "progress": round(progress, 3),
                    "downloading": is_dl,
                    "error": err_copy.get(mid, ""),
                }
            )
        return out

    def start_download(self, model_id: str) -> None:
        with self._lock:
            if self.downloading.get(model_id, False):
                return
            self.downloading[model_id] = True
            self.errors[model_id] = ""

        def _dl() -> None:
            try:
                from huggingface_hub import HfApi, snapshot_download

                # Fetch exact total repo size up front for accurate % progress bars.
                try:
                    info = HfApi().model_info(model_id, files_metadata=True)
                    total_bytes = sum((s.size or 0) for s in (info.siblings or []))
                    if total_bytes > 0:
                        with self._lock:
                            self.total_mb[model_id] = round(total_bytes / (1024 * 1024), 1)
                except Exception:
                    pass

                snapshot_download(repo_id=model_id)
            except Exception as exc:
                with self._lock:
                    self.errors[model_id] = str(exc)
            finally:
                with self._lock:
                    self.downloading[model_id] = False

        # Independent thread per model enables true concurrent parallel downloads
        # without blocking MLX GPU inference or other downloads.
        threading.Thread(target=_dl, daemon=True, name=f"dl-{model_id.split('/')[-1]}").start()

    def delete_model(self, model_id: str) -> float:
        import shutil
        rdir = self._repo_dir(model_id)
        if not os.path.isdir(rdir):
            return 0.0
        shutil.rmtree(rdir)

        # Safely prune ONLY unreferenced shared Xet blobs
        hub = self._hub_dir()
        referenced: set[str] = set()
        for entry in os.listdir(hub):
            if not entry.startswith("models--"):
                continue
            full = os.path.join(hub, entry)
            if not os.path.isdir(full):
                continue
            for root, _, files in os.walk(full):
                for name in files:
                    p = os.path.join(root, name)
                    if os.path.islink(p):
                        referenced.add(os.path.realpath(p))

        freed = 0
        blobs_dir = os.path.join(hub, "blobs")
        if os.path.isdir(blobs_dir):
            for root, dirs, files in os.walk(blobs_dir, topdown=False):
                for name in files:
                    p = os.path.join(root, name)
                    if os.path.realpath(p) not in referenced:
                        try:
                            freed += os.path.getsize(p)
                            os.unlink(p)
                        except OSError:
                            pass
                for dname in dirs:
                    dp = os.path.join(root, dname)
                    try:
                        os.rmdir(dp)
                    except OSError:
                        pass
        with self._lock:
            self.errors[model_id] = ""
        return round(freed / (1024 * 1024), 1)


inventory = ModelInventoryState()


class ModelIDRequest(BaseModel):
    model_id: str


class ModeRequest(BaseModel):
    mode: str  # "smart_uncensored" | "native_audio"
    stt_model: Optional[str] = None
    llm_model: Optional[str] = None
    tts_model: Optional[str] = None
    native_model: Optional[str] = None


class TurnRequest(BaseModel):
    request_id: str
    audio_b64: Optional[str] = None
    text: Optional[str] = None
    voice: str = "af_heart"
    speed: float = 1.05
    system_prompt: Optional[str] = None
    temperature: float = 0.7
    max_tokens: int = 240


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

@app.get("/health", dependencies=[Depends(require_auth)])
def health() -> Dict[str, Any]:
    return manager.status_dict()


@app.get("/v1/voices", dependencies=[Depends(require_auth)])
def voices() -> Dict[str, Any]:
    return {"voices": KOKORO_VOICES}


@app.get("/v1/models/inventory", dependencies=[Depends(require_auth)])
def model_inventory() -> Dict[str, Any]:
    return {"models": inventory.snapshot()}


@app.post("/v1/models/download", dependencies=[Depends(require_auth)])
def download_model(req: ModelIDRequest) -> Dict[str, Any]:
    if req.model_id not in KNOWN_MODELS:
        raise HTTPException(status_code=400, detail="Unknown model id")
    inventory.start_download(req.model_id)
    return {"ok": True, "models": inventory.snapshot()}


@app.post("/v1/models/delete", dependencies=[Depends(require_auth)])
async def delete_model(req: ModelIDRequest) -> Dict[str, Any]:
    # Unload if this model is currently resident in MLX memory
    def _unload_if_needed() -> None:
        if manager.native_model is not None and manager.native_model_id == req.model_id:
            manager.unload_native()
        if manager.llm_model is not None and manager.llm_model_id == req.model_id:
            manager.unload_smart()
        if manager.stt_model is not None and manager.stt_model_id == req.model_id:
            manager.unload_smart()
        if manager.tts_model is not None and manager.tts_model_id == req.model_id:
            manager.unload_smart()

    loop = asyncio.get_running_loop()
    await loop.run_in_executor(MLX_EXECUTOR, _unload_if_needed)
    freed_mb = await asyncio.to_thread(inventory.delete_model, req.model_id)
    return {"ok": True, "freed_mb": freed_mb, "models": inventory.snapshot()}


@app.post("/v1/reset", dependencies=[Depends(require_auth)])
def reset() -> Dict[str, Any]:
    manager.reset_history()
    return {"ok": True}


@app.post("/v1/cancel/{request_id}", dependencies=[Depends(require_auth)])
def cancel_request(request_id: str) -> Dict[str, Any]:
    cancelled = cancels.cancel(request_id)
    return {"ok": True, "cancelled": cancelled}


@app.post("/v1/mode", dependencies=[Depends(require_auth)])
async def switch_mode(req: ModeRequest) -> JSONResponse:
    if req.mode not in ("smart_uncensored", "native_audio"):
        raise HTTPException(status_code=400, detail="Unknown mode")

    def _run() -> Dict[str, Any]:
        if req.mode == "native_audio":
            manager.load_native(native_model=req.native_model)
        else:
            manager.load_smart(
                stt_model=req.stt_model,
                llm_model=req.llm_model,
                tts_model=req.tts_model,
            )
        return manager.status_dict()

    try:
        loop = asyncio.get_running_loop()
        result = await loop.run_in_executor(MLX_EXECUTOR, _run)
        return JSONResponse(result)
    except Exception as exc:
        return JSONResponse({"ok": False, "error": str(exc)}, status_code=500)


@app.post("/v1/turn/smart", dependencies=[Depends(require_auth)])
async def turn_smart(req: TurnRequest) -> StreamingResponse:
    cancel_ev = cancels.register(req.request_id)

    async def event_stream() -> AsyncIterator[str]:
        t0 = time.perf_counter()
        stt_ms = 0.0
        ttft_ms = 0.0
        first_audio_ms = 0.0
        wav_path: Optional[str] = None
        queue: asyncio.Queue[Optional[str]] = asyncio.Queue()
        loop = asyncio.get_running_loop()

        def emit(payload: Dict[str, Any]) -> None:
            loop.call_soon_threadsafe(queue.put_nowait, _sse(payload))

        def worker() -> None:
            nonlocal stt_ms, ttft_ms, first_audio_ms, wav_path
            try:
                if manager.mode != "smart_uncensored" or not manager.is_ready():
                    emit({"type": "status", "message": "Loading Smart Uncensored stack..."})
                    manager.load_smart()

                user_text = (req.text or "").strip()
                if not user_text:
                    if not req.audio_b64:
                        emit({"type": "error", "message": "No audio or text provided."})
                        return
                    wav_path = _decode_audio_b64_to_wav_path(req.audio_b64)
                    t_stt = time.perf_counter()
                    stt_res = manager.stt_model.generate(audio=wav_path)
                    stt_ms = round((time.perf_counter() - t_stt) * 1000, 1)
                    user_text = (getattr(stt_res, "text", "") or "").strip()
                    if not user_text or cancel_ev.is_set():
                        emit({"type": "transcript", "text": user_text})
                        return
                    emit({"type": "transcript", "text": user_text})

                if cancel_ev.is_set():
                    return

                sys_prompt = (req.system_prompt or DEFAULT_SYSTEM_PROMPT).strip()
                messages: List[Dict[str, str]] = [{"role": "system", "content": sys_prompt}]
                with manager.lock:
                    messages.extend(manager.history[-12:])
                messages.append({"role": "user", "content": user_text})

                tokenizer = manager.llm_tokenizer
                if hasattr(tokenizer, "apply_chat_template"):
                    try:
                        prompt = tokenizer.apply_chat_template(
                            messages,
                            tokenize=False,
                            add_generation_prompt=True,
                            enable_thinking=False,
                        )
                    except TypeError:
                        prompt = tokenizer.apply_chat_template(
                            messages, tokenize=False, add_generation_prompt=True
                        )
                else:
                    prompt = f"{sys_prompt}\nUser: {user_text}\nAssistant:"

                from mlx_lm import stream_generate
                from mlx_lm.sample_utils import make_sampler

                chunker = ClauseChunker()
                full_reply = ""
                got_token = False
                got_audio = False
                sampler = make_sampler(temp=req.temperature)

                for resp in stream_generate(
                    manager.llm_model,
                    tokenizer,
                    prompt=prompt,
                    max_tokens=req.max_tokens,
                    sampler=sampler,
                ):
                    if cancel_ev.is_set():
                        break
                    piece = getattr(resp, "text", "")
                    if not piece:
                        continue
                    if not got_token:
                        got_token = True
                        ttft_ms = round((time.perf_counter() - t0) * 1000, 1)

                    full_reply += piece
                    emit({"type": "text_delta", "text": piece})

                    for clause in chunker.push(piece):
                        if cancel_ev.is_set():
                            break
                        for sr, b64 in _synthesize_kokoro(clause, req.voice, req.speed, cancel_ev):
                            if not got_audio:
                                got_audio = True
                                first_audio_ms = round((time.perf_counter() - t0) * 1000, 1)
                            emit({"type": "audio_pcm", "sample_rate": sr, "pcm_b64": b64})

                if not cancel_ev.is_set():
                    for clause in chunker.flush():
                        if cancel_ev.is_set():
                            break
                        for sr, b64 in _synthesize_kokoro(clause, req.voice, req.speed, cancel_ev):
                            if not got_audio:
                                got_audio = True
                                first_audio_ms = round((time.perf_counter() - t0) * 1000, 1)
                            emit({"type": "audio_pcm", "sample_rate": sr, "pcm_b64": b64})

                    cleaned_reply = _strip_think_tags(full_reply)
                    if cleaned_reply:
                        with manager.lock:
                            manager.history.append({"role": "user", "content": user_text})
                            manager.history.append({"role": "assistant", "content": cleaned_reply})
                            if len(manager.history) > 24:
                                manager.history = manager.history[-24:]

                total_ms = round((time.perf_counter() - t0) * 1000, 1)
                emit(
                    {
                        "type": "metrics",
                        "mode": "smart_uncensored",
                        "stt_ms": stt_ms,
                        "ttft_ms": ttft_ms,
                        "first_audio_ms": first_audio_ms,
                        "total_ms": total_ms,
                        "memory_mb": manager.active_memory_mb(),
                    }
                )
            except Exception as exc:
                traceback.print_exc()
                emit({"type": "error", "message": str(exc)})
            finally:
                if wav_path and os.path.exists(wav_path):
                    try:
                        os.unlink(wav_path)
                    except OSError:
                        pass
                cancels.clear(req.request_id)
                emit({"type": "done", "cancelled": cancel_ev.is_set()})
                loop.call_soon_threadsafe(queue.put_nowait, None)

        loop.run_in_executor(MLX_EXECUTOR, worker)

        while True:
            item = await queue.get()
            if item is None:
                break
            yield item

    return StreamingResponse(event_stream(), media_type="text/event-stream")


@app.post("/v1/turn/native", dependencies=[Depends(require_auth)])
async def turn_native(req: TurnRequest) -> StreamingResponse:
    """Direct Audio-In -> Audio-Out via LFM2.5-Audio-1.5B-5bit."""
    cancel_ev = cancels.register(req.request_id)

    async def event_stream() -> AsyncIterator[str]:
        t0 = time.perf_counter()
        ttft_ms = 0.0
        first_audio_ms = 0.0
        wav_path: Optional[str] = None
        queue: asyncio.Queue[Optional[str]] = asyncio.Queue()
        loop = asyncio.get_running_loop()

        def emit(payload: Dict[str, Any]) -> None:
            loop.call_soon_threadsafe(queue.put_nowait, _sse(payload))

        def worker() -> None:
            nonlocal ttft_ms, first_audio_ms, wav_path
            try:
                if manager.mode != "native_audio" or not manager.is_ready():
                    emit({"type": "status", "message": "Loading LFM2.5-Audio-1.5B..."})
                    manager.load_native()

                import mlx.core as mx
                from mlx_audio.sts.models.lfm_audio import ChatState, LFMModality
                from mlx_audio.sts.models.lfm_audio.model import (
                    AUDIO_EOS_TOKEN,
                    TEXT_END_TOKEN,
                )

                processor = manager.native_processor
                model = manager.native_model

                chat = ChatState(processor)
                chat.new_turn("system")
                # Use the exact upstream chat prompt recipe so LFM2.5-Audio stays coherent.
                chat.add_text("Respond with interleaved text and audio.")
                chat.end_turn()

                chat.new_turn("user")
                if req.audio_b64:
                    wav_path = _decode_audio_b64_to_wav_path(req.audio_b64)
                    audio, sr = sf.read(wav_path)
                    audio_arr = mx.array(np.asarray(audio, dtype=np.float32))
                    chat.add_audio(audio_arr, sample_rate=int(sr))
                    emit({"type": "transcript", "text": "[voice input]"})
                elif req.text:
                    chat.add_text(req.text.strip())
                else:
                    emit({"type": "error", "message": "No audio or text provided."})
                    return
                chat.end_turn()
                chat.new_turn("assistant")

                got_text = False
                got_audio = False
                text_done = False
                all_frames: List[Any] = []
                decoded_count = 0
                overlap_frames = 6  # Left-context frames eliminate detokenizer splice hiss/breaks (4x lower MAE)
                spf = 1920  # Exact 24 kHz samples per LFM2.5-Audio frame (80 ms)
                prev_tail: Optional[np.ndarray] = None
                xfade_samples = 384  # 16 ms raised-cosine crossfade across chunk joins
                flush_threshold = 8  # ~640 ms for crisp, clean first-audio playback

                def flush_audio() -> None:
                    nonlocal got_audio, first_audio_ms, decoded_count, prev_tail
                    new_count = len(all_frames) - decoded_count
                    if new_count <= 0:
                        return
                    start_idx = max(0, decoded_count - overlap_frames)
                    sub_frames = all_frames[start_idx:]
                    decoded_count = len(all_frames)
                    try:
                        codes = mx.stack(sub_frames, axis=1)[None, :]
                        wav = processor.decode_audio(codes, codec="detokenizer")
                        mx.eval(wav)
                        arr = np.asarray(wav, dtype=np.float32).squeeze()
                        if arr.ndim > 1:
                            arr = arr.mean(axis=-1)
                        keep = new_count * spf
                        if arr.size > keep:
                            arr = arr[-keep:]
                        arr = arr - float(np.mean(arr))

                        # Smooth 16 ms crossfade with previous chunk's tail for seamless continuous voice
                        if prev_tail is not None and arr.size > xfade_samples and prev_tail.size == xfade_samples:
                            w = 0.5 - 0.5 * np.cos(np.linspace(0.0, np.pi, xfade_samples, dtype=np.float32))
                            arr[:xfade_samples] = prev_tail * (1.0 - w) + arr[:xfade_samples] * w
                        if arr.size > xfade_samples:
                            prev_tail = arr[-xfade_samples:].copy()

                        b64 = _waveform_to_pcm16_b64(arr)
                        if b64:
                            if not got_audio:
                                got_audio = True
                                first_audio_ms = round((time.perf_counter() - t0) * 1000, 1)
                            emit({"type": "audio_pcm", "sample_rate": 24000, "pcm_b64": b64})
                    except Exception as dec_err:
                        traceback.print_exc()
                        emit({"type": "error", "message": f"Audio decode failed: {dec_err}"})

                for token, modality in model.generate_interleaved(
                    **dict(chat),
                    max_new_tokens=max(256, min(1024, req.max_tokens * 3)),
                    audio_temperature=0.65,
                    audio_top_k=4,
                ):
                    if cancel_ev.is_set():
                        break
                    mx.eval(token)
                    if modality == LFMModality.TEXT:
                        tid = int(token.item())
                        if tid == TEXT_END_TOKEN:
                            text_done = True
                            continue
                        if not got_text:
                            got_text = True
                            ttft_ms = round((time.perf_counter() - t0) * 1000, 1)
                        piece = processor.decode_text(token[None])
                        if piece:
                            emit({"type": "text_delta", "text": piece})
                    else:
                        if int(token[0].item()) == AUDIO_EOS_TOKEN:
                            flush_audio()
                            if text_done:
                                break
                            continue
                        all_frames.append(token)
                        if (len(all_frames) - decoded_count) >= flush_threshold:
                            flush_audio()
                            flush_threshold = 14

                if not cancel_ev.is_set():
                    flush_audio()

                total_ms = round((time.perf_counter() - t0) * 1000, 1)
                emit(
                    {
                        "type": "metrics",
                        "mode": "native_audio",
                        "stt_ms": 0.0,
                        "ttft_ms": ttft_ms,
                        "first_audio_ms": first_audio_ms,
                        "total_ms": total_ms,
                        "memory_mb": manager.active_memory_mb(),
                    }
                )
            except Exception as exc:
                traceback.print_exc()
                emit({"type": "error", "message": str(exc)})
            finally:
                if wav_path and os.path.exists(wav_path):
                    try:
                        os.unlink(wav_path)
                    except OSError:
                        pass
                cancels.clear(req.request_id)
                emit({"type": "done", "cancelled": cancel_ev.is_set()})
                loop.call_soon_threadsafe(queue.put_nowait, None)

        loop.run_in_executor(MLX_EXECUTOR, worker)

        while True:
            item = await queue.get()
            if item is None:
                break
            yield item

    return StreamingResponse(event_stream(), media_type="text/event-stream")
