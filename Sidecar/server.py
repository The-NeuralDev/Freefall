"""
Freefall Local MLX Voice Sidecar

Serves the local-only Smart Uncensored voice stack on 127.0.0.1 with bearer token auth:
  STT (Parakeet TDT 0.6B v3 MLX)
  -> Uncensored LLM (Qwen3.5-9B-abliterated-MLX-4bit or Qwen3-8B-abliterated)
  -> Streaming TTS (Kokoro-82M-bf16, 24 kHz PCM int16)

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
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from contextlib import asynccontextmanager
from typing import Any, AsyncIterator, Dict, List, Optional

import numpy as np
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
MODELS_DIR = os.environ.get(
    "FREEFALL_MODELS_DIR",
    os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "models"),
)

KNOWN_MODELS = [
    "lukey03/Qwen3.5-9B-abliterated-MLX-4bit",
    "mlx-community/Qwen3-8B-abliterated-v2-mxfp4",
    "mlx-community/parakeet-tdt-0.6b-v3",
    "mlx-community/Kokoro-82M-bf16",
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

        # Conversation history
        self.history: List[Dict[str, str]] = []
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

        return {
            "ok": True,
            "ready": self.is_ready(),
            "loading": self.loading,
            "loading_stage": self.loading_stage,
            "last_error": self.last_error,
            "loaded_models": loaded,
            "memory_mb": self.last_memory_mb,
            "stt_model": self.stt_model_id,
            "llm_model": self.llm_model_id,
            "tts_model": self.tts_model_id,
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
                target_stt = stt_model or self.stt_model_id
                target_llm = llm_model or self.llm_model_id
                target_tts = tts_model or self.tts_model_id

                if self.stt_model is None or target_stt != self.stt_model_id:
                    self.loading_stage = f"Loading STT ({target_stt.split('/')[-1]})..."
                    self.stt_model = None
                    self._clear_mlx_cache()
                    stt_path = inventory.ensure_local_path(target_stt)
                    from mlx_audio.stt.utils import load as load_stt
                    self.stt_model = load_stt(stt_path)
                    self.stt_model_id = target_stt

                if self.llm_model is None or target_llm != self.llm_model_id:
                    self.loading_stage = f"Loading LLM ({target_llm.split('/')[-1]})..."
                    self.llm_model = None
                    self.llm_tokenizer = None
                    self._clear_mlx_cache()
                    llm_path = inventory.ensure_local_path(target_llm)
                    from mlx_lm import load as load_llm
                    import mlx_lm.utils as mlu
                    # Some Qwen3.5 text-only HF checkpoints tag model_type as "qwen3_5_text".
                    mlu.MODEL_REMAPPING.setdefault("qwen3_5_text", "qwen3_5")
                    self.llm_model, self.llm_tokenizer = load_llm(llm_path)
                    self.llm_model_id = target_llm

                if self.tts_model is None or target_tts != self.tts_model_id:
                    self.loading_stage = f"Loading TTS ({target_tts.split('/')[-1]})..."
                    self.tts_model = None
                    self._clear_mlx_cache()
                    tts_path = inventory.ensure_local_path(target_tts)
                    from mlx_audio.tts.utils import load as load_tts
                    self.tts_model = load_tts(tts_path)
                    self.tts_model_id = target_tts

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
    inventory.cancel_all_downloads()
    loop = asyncio.get_running_loop()
    try:
        await loop.run_in_executor(MLX_EXECUTOR, manager.unload_smart)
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
        self.procs: Dict[str, subprocess.Popen[str]] = {}
        self.cancelled: set[str] = set()
        self.live_downloaded_mb: Dict[str, float] = {}
        self.live_speed_mbps: Dict[str, float] = {}

    @staticmethod
    def _models_dir() -> str:
        return MODELS_DIR

    @staticmethod
    def _repo_dir(model_id: str) -> str:
        parts = [p for p in model_id.split("/") if p and p not in (".", "..")]
        return os.path.join(ModelInventoryState._models_dir(), *parts)

    @classmethod
    def _repo_size_and_downloaded(cls, model_id: str) -> tuple[bool, float, float]:
        rdir = cls._repo_dir(model_id)
        if not os.path.isdir(rdir):
            return False, 0.0, 0.0
        complete_bytes = 0
        incomplete_bytes = 0
        has_weights = False
        has_incomplete = False
        for root, _, files in os.walk(rdir):
            rel_root = os.path.relpath(root, rdir)
            in_cache = rel_root == ".cache" or rel_root.startswith(".cache" + os.sep)
            for name in files:
                p = os.path.join(root, name)
                if name.endswith(".incomplete"):
                    has_incomplete = True
                    try:
                        incomplete_bytes += os.path.getsize(p)
                    except OSError:
                        pass
                    continue
                if in_cache or not os.path.isfile(p):
                    continue
                try:
                    sz = os.path.getsize(p)
                except OSError:
                    continue
                complete_bytes += sz
                if name.endswith(".safetensors") or sz > 20 * 1024 * 1024:
                    has_weights = True
        # If a sharded/indexed model exists, verify every shard listed in its index is present.
        if has_weights and has_incomplete:
            idx_path = os.path.join(rdir, "model.safetensors.index.json")
            if os.path.isfile(idx_path):
                try:
                    with open(idx_path, "r", encoding="utf-8") as fh:
                        idx = json.load(fh)
                    shards = set((idx.get("weight_map") or {}).values())
                    if shards and all(os.path.isfile(os.path.join(rdir, s)) for s in shards):
                        has_incomplete = False
                except Exception:
                    pass
        return (
            has_weights and not has_incomplete,
            round(complete_bytes / (1024 * 1024), 1),
            round((complete_bytes + incomplete_bytes) / (1024 * 1024), 1),
        )

    def ensure_local_path(self, model_id: str) -> str:
        rdir = self._repo_dir(model_id)
        downloaded, _, _ = self._repo_size_and_downloaded(model_id)
        if downloaded and os.path.isdir(rdir):
            return rdir
        os.makedirs(rdir, exist_ok=True)
        from huggingface_hub import snapshot_download
        snapshot_download(repo_id=model_id, local_dir=rdir)
        return rdir

    def snapshot(self) -> List[Dict[str, Any]]:
        out: List[Dict[str, Any]] = []
        with self._lock:
            dl_copy = dict(self.downloading)
            tot_copy = dict(self.total_mb)
            live_dl_copy = dict(self.live_downloaded_mb)
            live_spd_copy = dict(self.live_speed_mbps)
            err_copy = dict(self.errors)
        for mid in KNOWN_MODELS:
            downloaded, size_mb, disk_dl_mb = self._repo_size_and_downloaded(mid)
            total = tot_copy.get(mid, 0.0)
            is_dl = dl_copy.get(mid, False)
            speed_mbps = live_spd_copy.get(mid, 0.0) if is_dl else 0.0
            if is_dl:
                # Use live subprocess tqdm progress so stale .incomplete files never inflate numbers.
                dl_mb = live_dl_copy.get(mid, 0.0)
                if total > 0 and dl_mb > total:
                    dl_mb = total
            else:
                dl_mb = size_mb if downloaded else disk_dl_mb
            progress = 0.0
            if is_dl and total > 0:
                progress = min(0.999, max(0.0, dl_mb / total))
            elif downloaded:
                progress = 1.0
            out.append(
                {
                    "id": mid,
                    "downloaded": downloaded and not is_dl,
                    "size_mb": size_mb,
                    "downloaded_mb": round(dl_mb, 1),
                    "total_mb": round(total, 1),
                    "progress": round(progress, 4),
                    "downloading": is_dl,
                    "speed_mbps": round(speed_mbps, 2),
                    "error": err_copy.get(mid, ""),
                }
            )
        return out

    def start_download(self, model_id: str) -> None:
        with self._lock:
            if self.downloading.get(model_id, False):
                return
            self.cancelled.discard(model_id)
            self.downloading[model_id] = True
            self.live_downloaded_mb[model_id] = 0.0
            self.live_speed_mbps[model_id] = 0.0
            self.errors[model_id] = ""

        def _cleanup_incomplete(repo_dir: str) -> None:
            cache_dir = os.path.join(repo_dir, ".cache", "huggingface", "download")
            if not os.path.isdir(cache_dir):
                return
            for root, _, files in os.walk(cache_dir):
                for name in files:
                    if name.endswith(".incomplete"):
                        try:
                            os.unlink(os.path.join(root, name))
                        except OSError:
                            pass

        def _dl() -> None:
            proc: Optional[subprocess.Popen[str]] = None
            target_dir = self._repo_dir(model_id)
            try:
                from huggingface_hub import HfApi

                # Fetch exact total repo size up front for accurate progress denominator.
                try:
                    info = HfApi().model_info(model_id, files_metadata=True)
                    total_bytes = sum((s.size or 0) for s in (info.siblings or []))
                    if total_bytes > 0:
                        with self._lock:
                            self.total_mb[model_id] = round(total_bytes / (1024 * 1024), 1)
                except Exception:
                    pass

                with self._lock:
                    if model_id in self.cancelled:
                        return

                os.makedirs(target_dir, exist_ok=True)

                # Subprocess streams live JSON progress from huggingface_hub's byte bars
                # (works accurately for both hf_xet and standard HTTP downloads).
                helper_code = r'''
import json, sys, threading, time
from collections import deque
from huggingface_hub import snapshot_download
from huggingface_hub.utils import tqdm as hf_tqdm

state_lock = threading.Lock()
transfer_n = 0
reconstruct_n = 0
reconstruct_total = 0
last_emit = 0.0
samples = deque()

def emit(force=False):
    global last_emit
    now = time.monotonic()
    with state_lock:
        if not force and (now - last_emit) < 0.15:
            return
        last_emit = now
        cur = max(transfer_n, reconstruct_n)
        # Keep a 2.5s rolling window for a smooth, responsive speed readout.
        samples.append((now, cur))
        while len(samples) > 1 and (now - samples[0][0]) > 2.5:
            samples.popleft()
        speed_bps = 0.0
        if len(samples) >= 2:
            dt = samples[-1][0] - samples[0][0]
            db = samples[-1][1] - samples[0][1]
            if dt > 0.05 and db >= 0:
                speed_bps = db / dt
        payload = {
            "downloaded_bytes": int(cur),
            "transfer_bytes": int(transfer_n),
            "reconstruct_bytes": int(reconstruct_n),
            "total_bytes": int(reconstruct_total),
            "speed_bps": round(speed_bps, 1),
        }
    print("FREEFALL_DL:" + json.dumps(payload), flush=True)

class _ProgressTqdm(hf_tqdm):
    def __init__(self, *args, **kwargs):
        self._ff_name = kwargs.get("name") or ""
        self._ff_is_transfer = (self._ff_name == "huggingface_hub.snapshot_download.transfer")
        self._ff_is_reconstruct = (self._ff_name == "huggingface_hub.snapshot_download")
        # Keep bar active for callbacks while suppressing terminal ANSI output.
        kwargs["disable"] = False
        super().__init__(*args, **kwargs)

    def display(self, msg=None, pos=None):
        return True

    def refresh(self, nolock=False, lock_args=None):
        global reconstruct_total
        if self._ff_is_reconstruct and self.total:
            with state_lock:
                if self.total > reconstruct_total:
                    reconstruct_total = int(self.total)
            emit(force=False)
        return True

    def update(self, n=1):
        global transfer_n, reconstruct_n, reconstruct_total
        if n:
            if self._ff_is_transfer:
                with state_lock:
                    transfer_n += int(n)
                emit(force=False)
            elif self._ff_is_reconstruct:
                with state_lock:
                    reconstruct_n += int(n)
                    if self.total and self.total > reconstruct_total:
                        reconstruct_total = int(self.total)
                emit(force=False)
        return super().update(n)

    def close(self):
        if self._ff_is_transfer or self._ff_is_reconstruct:
            emit(force=True)
        return super().close()

snapshot_download(
    repo_id=sys.argv[1],
    local_dir=sys.argv[2],
    tqdm_class=_ProgressTqdm,
)
emit(force=True)
'''
                cmd = [sys.executable, "-u", "-c", helper_code, model_id, target_dir]
                proc = subprocess.Popen(
                    cmd,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    bufsize=1,
                )
                with self._lock:
                    cancelled_now = model_id in self.cancelled
                    if not cancelled_now:
                        self.procs[model_id] = proc
                if cancelled_now:
                    self._terminate_proc(proc)
                    return

                # Drain stderr on a helper thread so pipes never deadlock.
                stderr_chunks: List[str] = []

                def _drain_stderr(pipe: Any) -> None:
                    try:
                        data = pipe.read()
                        if data:
                            stderr_chunks.append(data)
                    except Exception:
                        pass

                err_thread = threading.Thread(target=_drain_stderr, args=(proc.stderr,), daemon=True)
                err_thread.start()

                if proc.stdout is not None:
                    for line in proc.stdout:
                        line = line.strip()
                        if not line.startswith("FREEFALL_DL:"):
                            continue
                        try:
                            info = json.loads(line[len("FREEFALL_DL:"):])
                        except Exception:
                            continue
                        dl_bytes = float(info.get("downloaded_bytes", 0) or 0)
                        tot_bytes = float(info.get("total_bytes", 0) or 0)
                        spd_bps = float(info.get("speed_bps", 0) or 0)
                        with self._lock:
                            if model_id in self.cancelled:
                                continue
                            self.live_downloaded_mb[model_id] = dl_bytes / (1024 * 1024)
                            if tot_bytes > 0:
                                cur_tot = self.total_mb.get(model_id, 0.0)
                                new_tot = tot_bytes / (1024 * 1024)
                                if cur_tot <= 0 or new_tot > cur_tot:
                                    self.total_mb[model_id] = round(new_tot, 1)
                            self.live_speed_mbps[model_id] = spd_bps / (1024 * 1024)

                proc.wait()
                err_thread.join(timeout=2.0)

                with self._lock:
                    was_cancelled = model_id in self.cancelled
                if not was_cancelled and proc.returncode == 0:
                    _cleanup_incomplete(target_dir)
                elif not was_cancelled and proc.returncode != 0:
                    stderr_text = "".join(stderr_chunks)
                    msg = stderr_text.strip().splitlines()
                    err_line = msg[-1] if msg else f"Download failed (exit {proc.returncode})"
                    with self._lock:
                        self.errors[model_id] = err_line
            except Exception as exc:
                with self._lock:
                    if model_id not in self.cancelled:
                        self.errors[model_id] = str(exc)
            finally:
                with self._lock:
                    self.procs.pop(model_id, None)
                    was_cancelled = model_id in self.cancelled
                    self.cancelled.discard(model_id)
                    self.downloading[model_id] = False
                    self.live_speed_mbps[model_id] = 0.0
                    self.live_downloaded_mb.pop(model_id, None)
                if was_cancelled:
                    has_weights, _, _ = self._repo_size_and_downloaded(model_id)
                    if not has_weights:
                        self.delete_model(model_id)

        # Independent watcher thread per model enables parallel downloads without blocking MLX.
        threading.Thread(target=_dl, daemon=True, name=f"dl-{model_id.split('/')[-1]}").start()

    def _terminate_proc(self, proc: subprocess.Popen[str]) -> None:
        if proc.poll() is not None:
            return
        try:
            proc.terminate()
            proc.wait(timeout=2.0)
        except subprocess.TimeoutExpired:
            try:
                proc.kill()
                proc.wait(timeout=1.0)
            except Exception:
                pass
        except Exception:
            pass

    def cancel_download(self, model_id: str) -> bool:
        with self._lock:
            was_active = self.downloading.get(model_id, False) or model_id in self.procs
            if not was_active:
                return False
            self.cancelled.add(model_id)
            self.downloading[model_id] = False
            self.live_speed_mbps[model_id] = 0.0
            self.live_downloaded_mb.pop(model_id, None)
            self.errors[model_id] = ""
            proc = self.procs.pop(model_id, None)

        if proc is not None:
            self._terminate_proc(proc)

        has_weights, _, _ = self._repo_size_and_downloaded(model_id)
        if not has_weights:
            self.delete_model(model_id)
        return True

    def cancel_all_downloads(self) -> None:
        with self._lock:
            ids = list(self.procs.keys())
            for mid in ids:
                self.cancelled.add(mid)
                self.downloading[mid] = False
            procs = [self.procs.pop(mid) for mid in ids]
        for proc in procs:
            self._terminate_proc(proc)

    def delete_model(self, model_id: str) -> float:
        import shutil
        rdir = self._repo_dir(model_id)
        if not os.path.isdir(rdir):
            return 0.0
        freed = 0
        for root, _, files in os.walk(rdir):
            for name in files:
                try:
                    freed += os.path.getsize(os.path.join(root, name))
                except OSError:
                    pass
        shutil.rmtree(rdir)
        # Clean up empty <org> parent directory inside models/
        parent = os.path.dirname(rdir)
        models_root = os.path.abspath(self._models_dir())
        if os.path.abspath(parent) != models_root and os.path.isdir(parent):
            try:
                if not os.listdir(parent):
                    os.rmdir(parent)
            except OSError:
                pass
        with self._lock:
            self.errors[model_id] = ""
        return round(freed / (1024 * 1024), 1)


inventory = ModelInventoryState()


class ModelIDRequest(BaseModel):
    model_id: str


class ModeRequest(BaseModel):
    stt_model: Optional[str] = None
    llm_model: Optional[str] = None
    tts_model: Optional[str] = None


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


@app.post("/v1/models/cancel", dependencies=[Depends(require_auth)])
async def cancel_model_download(req: ModelIDRequest) -> Dict[str, Any]:
    if req.model_id not in KNOWN_MODELS:
        raise HTTPException(status_code=400, detail="Unknown model id")
    cancelled = await asyncio.to_thread(inventory.cancel_download, req.model_id)
    return {"ok": True, "cancelled": cancelled, "models": inventory.snapshot()}


@app.post("/v1/models/delete", dependencies=[Depends(require_auth)])
async def delete_model(req: ModelIDRequest) -> Dict[str, Any]:
    # Unload if this model is currently resident in MLX memory
    def _unload_if_needed() -> None:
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
    def _run() -> Dict[str, Any]:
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
                if not manager.is_ready():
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

