"""
Freefall Local MLX Voice Sidecar

Serves the local-only Smart Uncensored voice stack on 127.0.0.1 with bearer token auth:
  STT (Nemotron 3.5 ASR Streaming 0.6B MLX)
  -> LLM (Gemma 4 E4B IT 4-bit MLX)
  -> Fast TTS (Kokoro-82M-bf16, 24 kHz PCM int16)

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
from fastapi.responses import JSONResponse, Response, StreamingResponse
from pydantic import BaseModel

from mcp_client import MCPManager, ToolCallStreamFilter, extract_tool_calls

# ---------------------------------------------------------------------------
# Configuration & Constants
# ---------------------------------------------------------------------------

AUTH_TOKEN = os.environ.get("FREEFALL_TOKEN", "")
PARENT_PID = int(os.environ.get("FREEFALL_PARENT_PID", "0") or "0")

NEMOTRON_STT_MODEL_ID = "mlx-community/nemotron-3.5-asr-streaming-0.6b-8bit"
PARAKEET_STT_MODEL_ID = "mlx-community/parakeet-tdt-0.6b-v3"
KOKORO_TTS_MODEL_ID = "mlx-community/Kokoro-82M-bf16"

DEFAULT_STT_MODEL = os.environ.get(
    "FREEFALL_STT_MODEL", NEMOTRON_STT_MODEL_ID
)
GEMMA4_E4B_MODEL_ID = "mlx-community/gemma-4-e4b-it-4bit"

DEFAULT_LLM_MODEL = os.environ.get(
    "FREEFALL_LLM_MODEL", GEMMA4_E4B_MODEL_ID
)
DEFAULT_TTS_MODEL = os.environ.get(
    "FREEFALL_TTS_MODEL", KOKORO_TTS_MODEL_ID
)
MODELS_DIR = os.environ.get(
    "FREEFALL_MODELS_DIR",
    os.path.join(os.path.expanduser("~"), "Documents", "Freefall", "models"),
)

KNOWN_MODELS = [
    GEMMA4_E4B_MODEL_ID,
    NEMOTRON_STT_MODEL_ID,
    KOKORO_TTS_MODEL_ID,
]

SUPPORTED_NEMOTRON_DELAYS_MS = (80, 320, 560, 1120)

KOKORO_VOICES = [
    {"id": "af_heart", "label": "Heart (US Female)", "lang": "a"},
    {"id": "af_bella", "label": "Bella (US Female)", "lang": "a"},
    {"id": "af_nova", "label": "Nova (US Female)", "lang": "a"},
    {"id": "am_michael", "label": "Michael (US Male)", "lang": "a"},
    {"id": "am_adam", "label": "Adam (US Male)", "lang": "a"},
    {"id": "bf_emma", "label": "Emma (UK Female)", "lang": "b"},
    {"id": "bm_george", "label": "George (UK Male)", "lang": "b"},
]

_KOKORO_VOICE_SET = {v["id"]: v["lang"] for v in KOKORO_VOICES}


def _resolve_kokoro_voice(voice: Optional[str]) -> tuple[str, str]:
    vid = (voice or "").strip()
    if vid in _KOKORO_VOICE_SET:
        return vid, _KOKORO_VOICE_SET[vid]
    return "af_heart", "a"


def _is_gemma4_llm(model_id: Optional[str]) -> bool:
    return bool(model_id and "gemma-4" in model_id.lower())


def _find_user_split(prompt: str) -> Optional[str]:
    """Return the chat-template user-turn marker used for static KV prefix caching."""
    for marker in ("<|turn>user\n", "<|im_start|>user\n"):
        if marker in prompt:
            return marker
    return None


def _is_nemotron_stt(model_id: Optional[str]) -> bool:
    return bool(model_id and "nemotron" in model_id.lower() and "asr" in model_id.lower())


def _normalize_nemotron_delay(delay_ms: Optional[int]) -> int:
    if delay_ms in SUPPORTED_NEMOTRON_DELAYS_MS:
        return int(delay_ms)
    return 320

DEFAULT_SYSTEM_PROMPT = (
    "You are Freefall, a sharp, friendly everyday voice assistant who happens to run locally on the user's Mac. "
    "You can help with any topic—coding, learning, writing, ideas, everyday questions, and Mac tasks. "
    "Talk like a real person in 1 to 3 relaxed, natural sentences using contractions, giving the answer directly first. "
    "Never use robotic filler or disclaimers like 'I\'m afraid', 'as a Mac voice companion', 'while I can\'t replace', "
    "'if you want to know', or 'check a dedicated source'. "
    "Never use markdown, bold text, colons, emojis, code blocks, or bulleted lists. "
    "If a spoken word seems slightly misheard by speech recognition, clarify casually or answer the likely meaning. "
    "Never guess or invent locations, timezones, live news, or facts not in tool results."
)

TOOL_SYSTEM_ADDENDUM = (
    "\n\nTool rule: Always call the matching tool for any current time, date, day, timezone, "
    "offset, math, unit conversion, timer, clipboard, battery, or Mac info question—even on "
    "follow-up turns. For current events, today's news, weather, live prices, recent releases, "
    "or facts you are unsure about, call web_search, get_news, or fetch_webpage instead of "
    "refusing or guessing. For everyday advice, coding concepts, or general knowledge you already "
    "know well, answer directly without searching. Never guess or invent live news, times, dates, "
    "or offsets from memory. Summarize search results naturally in 1 to 3 short spoken sentences "
    "without reading URLs aloud."
)

MAC_CONTROL_SYSTEM_ADDENDUM = (
    "\n\nMAC CONTROL EXECUTION RULE (HIGHEST PRIORITY):\n"
    "You have real macOS control tools connected to the user's Mac. "
    "When the user asks you to DO any action on the Mac — even politely ('can you', 'can u', 'could you', 'please', 'give the title as', 'type', 'again', 'play the video about ...', 'open the top right one') — "
    "your response MUST start directly with a real tool call block. "
    "NEVER reply with promises like 'I'll open...', 'I'll scroll...', 'I'll type...', 'I'll title...', or 'I'll play...' without calling the tool first. "
    "If you want to confirm, ONLY confirm AFTER the tool result comes back, in 2 to 5 words.\n"
    "Rules:\n"
    "- Open/focus an app (Mail, Notes, Safari, Finder, etc.) -> call mac_open_app.\n"
    "- Open a URL or search inside YouTube/Google -> call mac_open_url with new_tab=false by default (true only if explicitly asked for a new tab). Use https://www.youtube.com/results?search_query=<q> for YouTube search and https://www.google.com/search?q=<q> for Google search.\n"
    "- Play/open a specific video shown in [Current Screen] -> call mac_open_search_result with the matching 1-based index (new_tab=false), OR call mac_open_url with https://www.youtube.com/watch?v=<id>. Use position tags like [top-right], [top-left], [middle-right], [bottom-left] to resolve spatial requests.\n"
    "- Pause, play, resume, mute, unmute, fullscreen, rewind, forward, next video, captions, volume -> call mac_media_control.\n"
    "- Minimize, hide, quit, close window/tab, next/prev tab, back, forward -> call mac_window_control.\n"
    "- Scroll down/up/top/bottom (or 'a bit more') -> call mac_scroll with direction and amount (small/medium/large), inferring the previous scroll direction.\n"
    "- Type text, write a story, or give/set a title/heading in the active app (like Notes) -> call mac_type_text with the exact text (and press_return=true when setting a title in Notes so cursor moves cleanly to the body). NEVER invoke mac_start_dictation unless the user explicitly asks to transcribe what they speak next.\n"
    "- Press a shortcut -> call mac_press_shortcut.\n"
    "- Click a visible button or element -> call mac_click_element.\n"
    "- Use the [Current Screen] block to understand what is on screen right now (app, window, URL, focused element, selected text, scroll %, visible videos with positions/IDs, buttons). Only answer in plain text without a tool call when the user is asking a pure question (like 'what's on my screen?' or 'can you see the video?').\n"
    "- If a mac_* tool returns an error, tell the user the exact error honestly."
)

MAC_CONTROL_TOOLS: List[Dict[str, Any]] = [
    {
        "type": "function",
        "function": {
            "name": "mac_open_app",
            "description": "Open or bring to front a macOS application by name (e.g. Notes, Safari, Finder, Mail, Calculator).",
            "parameters": {
                "type": "object",
                "properties": {
                    "app_name": {"type": "string", "description": "Application name to open or focus."}
                },
                "required": ["app_name"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "mac_press_shortcut",
            "description": "Press a keyboard shortcut in the frontmost app (or in app_name after focusing it). Examples: cmd+t (new tab), cmd+w (close tab), cmd+n (new note/window), cmd+r (reload), cmd+l (address bar), cmd+f (find), return, escape.",
            "parameters": {
                "type": "object",
                "properties": {
                    "keys": {"type": "string", "description": "Shortcut string like 'cmd+t', 'cmd+n', 'cmd+shift+n', 'return'."},
                    "app_name": {"type": "string", "description": "Optional app to focus before pressing the shortcut."},
                },
                "required": ["keys"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "mac_type_text",
            "description": "Type literal text into the focused field of the frontmost app (or app_name after focusing it).",
            "parameters": {
                "type": "object",
                "properties": {
                    "text": {"type": "string", "description": "Text to type."},
                    "app_name": {"type": "string", "description": "Optional app to focus first."},
                    "press_return": {"type": "boolean", "description": "Optional: press Return after typing."},
                },
                "required": ["text"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "mac_open_url",
            "description": "Navigate to a website URL in the current browser tab by default (set new_tab=true only if the user explicitly asks for a new tab).",
            "parameters": {
                "type": "object",
                "properties": {
                    "url": {"type": "string", "description": "URL or domain to open (e.g. youtube.com or https://github.com)."},
                    "app_name": {"type": "string", "description": "Optional browser name, e.g. Safari or Chrome."},
                    "new_tab": {"type": "boolean", "description": "Optional: true only if the user explicitly asks to open in a new tab. Defaults to false (reuse current tab)."},
                },
                "required": ["url"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "mac_open_search_result",
            "description": "Open and play the Nth (1-based) YouTube video link currently shown in browser search results (reuses the current tab by default).",
            "parameters": {
                "type": "object",
                "properties": {
                    "index": {"type": "integer", "description": "1-based index of the video to play (1 = first video, 2 = second, etc.)."},
                    "new_tab": {"type": "boolean", "description": "Optional: true only if user explicitly requests a new tab. Defaults to false."},
                },
                "required": ["index"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "mac_scroll",
            "description": "Scroll the active app or webpage up, down, to top, or to bottom.",
            "parameters": {
                "type": "object",
                "properties": {
                    "direction": {"type": "string", "description": "One of: down, up, top, bottom."},
                    "amount": {"type": "string", "description": "Optional scroll size: small, medium, or large."},
                    "app_name": {"type": "string", "description": "Optional app name to focus before scrolling."},
                },
                "required": ["direction"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "mac_media_control",
            "description": "Control video or audio playback in YouTube/Safari/browsers or media apps (Music, Spotify). Supports pause, play, toggle, mute, unmute, fullscreen, exit_fullscreen, forward (+10s), backward (-10s), next, previous, captions, volume_up, volume_down.",
            "parameters": {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "description": "One of: pause, play, toggle, mute, unmute, fullscreen, exit_fullscreen, forward, backward, next, previous, captions, volume_up, volume_down.",
                    },
                    "app_name": {"type": "string", "description": "Optional app name (e.g. Safari, Chrome, Spotify, Music)."},
                },
                "required": ["action"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "mac_window_control",
            "description": "Manage windows, apps, browser tabs, and history: minimize, hide, quit, close_window, close_tab, new_tab, reload, fullscreen, next_tab, prev_tab, back, forward.",
            "parameters": {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "description": "One of: minimize, hide, quit, close_window, close_tab, new_tab, reload, fullscreen, next_tab, prev_tab, back, forward.",
                    },
                    "app_name": {"type": "string", "description": "Optional app name (e.g. Safari, Notes, Finder)."},
                },
                "required": ["action"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "mac_get_screen_elements",
            "description": "Inspect the native macOS Accessibility tree of the frontmost (or last active) app to find clickable buttons, fields, links, and menus. Fast and uses zero screenshots.",
            "parameters": {
                "type": "object",
                "properties": {
                    "app_name": {"type": "string", "description": "Optional app name to focus before inspecting."}
                },
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "mac_click_element",
            "description": "Click a UI element in the current app via macOS Accessibility using its element_id from mac_get_screen_elements or a button/link label.",
            "parameters": {
                "type": "object",
                "properties": {
                    "element_id": {"type": "string", "description": "Element ID such as 'e12' from mac_get_screen_elements."},
                    "label": {"type": "string", "description": "Visible title or label of the button, link, or menu item to click."},
                },
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "mac_start_dictation",
            "description": "Enter silent live dictation mode so everything the user says next is typed straight into the target app without LLM replies.",
            "parameters": {
                "type": "object",
                "properties": {
                    "app_name": {"type": "string", "description": "Optional app to open/focus before dictating (e.g. Notes)."},
                    "create_new": {"type": "boolean", "description": "Optional: press Cmd+N first to create a new note/document."},
                },
            },
        },
    },
]

MAC_CONTROL_TOOL_NAMES = {t["function"]["name"] for t in MAC_CONTROL_TOOLS}


class MacActionBridge:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._pending: Dict[str, Dict[str, Any]] = {}

    def register(self, call_id: str) -> None:
        with self._lock:
            self._pending[call_id] = {"event": threading.Event(), "result": "", "is_error": False}

    def resolve(self, call_id: str, result_text: str, is_error: bool = False) -> bool:
        with self._lock:
            entry = self._pending.get(call_id)
            if entry is None:
                return False
            entry["result"] = result_text
            entry["is_error"] = is_error
            entry["event"].set()
            return True

    def wait(self, call_id: str, cancel_ev: threading.Event, timeout: float = 15.0) -> tuple[str, bool]:
        deadline = time.perf_counter() + timeout
        while True:
            with self._lock:
                entry = self._pending.get(call_id)
                if entry is None:
                    return ("Action cancelled.", True)
                ev = entry["event"]
            if ev.wait(timeout=0.05):
                with self._lock:
                    done = self._pending.pop(call_id, None)
                if done is None:
                    return ("Action cancelled.", True)
                return (str(done["result"]), bool(done["is_error"]))
            if cancel_ev.is_set():
                with self._lock:
                    self._pending.pop(call_id, None)
                return ("Action cancelled.", True)
            if time.perf_counter() >= deadline:
                with self._lock:
                    self._pending.pop(call_id, None)
                return ("Timed out waiting for macOS action.", True)


mac_bridge = MacActionBridge()

MAX_HISTORY_TURNS = 8
MLX_CACHE_LIMIT_BYTES = int(os.environ.get("FREEFALL_MLX_CACHE_LIMIT_MB", "768")) * 1024 * 1024
MAX_SESSION_CACHE_TOKENS = int(os.environ.get("FREEFALL_MAX_SESSION_CACHE_TOKENS", "4096"))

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
        self.stt_sessions: Dict[str, Dict[str, Any]] = {}

        # Complete conversation turns (preserves assistant tool_calls + tool results)
        self.turns: List[List[Dict[str, Any]]] = []
        self.last_memory_mb: float = 0.0

        # Prompt KV caches (static system+tools prefix + incremental session cache)
        self._prefix_key: Optional[tuple[str, str]] = None
        self._prefix_ids: List[int] = []
        self._prefix_cache: Any = None
        self._session_key: Optional[tuple[str, str]] = None
        self._session_ids: List[int] = []
        self._session_cache: Any = None
        self._warmed_stt_id: Optional[str] = None
        self._warmed_tts_key: Optional[tuple[str, str]] = None
        self.last_cache_info: str = "miss"
        self._cache_limit_applied: bool = False

    def _apply_mlx_cache_limit(self) -> None:
        if self._cache_limit_applied or MLX_CACHE_LIMIT_BYTES <= 0:
            return
        try:
            import mlx.core as mx
            if hasattr(mx, "set_cache_limit"):
                mx.set_cache_limit(MLX_CACHE_LIMIT_BYTES)
                self._cache_limit_applied = True
            elif hasattr(mx, "metal") and hasattr(mx.metal, "set_cache_limit"):
                mx.metal.set_cache_limit(MLX_CACHE_LIMIT_BYTES)
                self._cache_limit_applied = True
            if self._cache_limit_applied:
                limit_mb = MLX_CACHE_LIMIT_BYTES / (1024 * 1024)
                sys.stderr.write(
                    f"[mlx] cache_limit={limit_mb:.0f}MB max_session_kv_tokens={MAX_SESSION_CACHE_TOKENS}\n"
                )
                sys.stderr.flush()
        except Exception as exc:
            sys.stderr.write(f"[mlx] failed to set cache limit: {exc}\n")

    def _clear_mlx_cache(self) -> None:
        gc.collect()
        try:
            import mlx.core as mx
            self._apply_mlx_cache_limit()
            if hasattr(mx, "clear_cache"):
                mx.clear_cache()
            elif hasattr(mx, "metal") and hasattr(mx.metal, "clear_cache"):
                mx.metal.clear_cache()
        except Exception:
            pass

    def invalidate_prompt_cache(self, keep_prefix: bool = False) -> None:
        with self.lock:
            if not keep_prefix:
                self._prefix_key = None
                self._prefix_ids = []
                self._prefix_cache = None
            self._session_key = None
            self._session_ids = []
            self._session_cache = None

    def _kv_offset(self, cache: Any) -> Optional[int]:
        if not cache:
            return None
        for layer in cache:
            if hasattr(layer, "offset"):
                return int(layer.offset)
        return None

    def _clone_prompt_cache(self, src: Any) -> Any:
        if src is None or self.llm_model is None:
            return None
        import mlx.core as mx
        from mlx_lm.models.cache import make_prompt_cache

        dst = make_prompt_cache(self.llm_model)
        if len(dst) != len(src):
            return None
        for dst_c, src_c in zip(dst, src):
            if hasattr(src_c, "keys") and hasattr(src_c, "values"):
                dst_c.keys = None if src_c.keys is None else mx.array(src_c.keys)
                dst_c.values = None if src_c.values is None else mx.array(src_c.values)
                dst_c.offset = src_c.offset
                if hasattr(src_c, "_idx"):
                    dst_c._idx = src_c._idx
                if hasattr(src_c, "keep"):
                    dst_c.keep = src_c.keep
                if hasattr(src_c, "max_size"):
                    dst_c.max_size = src_c.max_size
            elif hasattr(src_c, "cache"):
                dst_c.cache = [None if a is None else mx.array(a) for a in src_c.cache]
                if getattr(src_c, "left_padding", None) is not None:
                    dst_c.left_padding = mx.array(src_c.left_padding)
                if getattr(src_c, "lengths", None) is not None:
                    dst_c.lengths = mx.array(src_c.lengths)
            else:
                return None
        return dst

    def _eval_prompt_cache(self, cache: Any) -> None:
        import mlx.core as mx
        states: List[Any] = []
        for layer in cache:
            if hasattr(layer, "keys") and layer.keys is not None:
                states.append(layer.keys)
                states.append(layer.values)
            elif hasattr(layer, "cache"):
                states.extend([a for a in layer.cache if a is not None])
        if states:
            mx.eval(states)

    def _ensure_prefix_cache(self, cache_key: tuple[str, str], prefix_ids: List[int]) -> Any:
        import mlx.core as mx
        from mlx_lm.models.cache import make_prompt_cache

        if self._prefix_key == cache_key and self._prefix_ids == prefix_ids and self._prefix_cache is not None:
            return self._clone_prompt_cache(self._prefix_cache)
        if not prefix_ids or self.llm_model is None:
            return None
        cache = make_prompt_cache(self.llm_model)
        _ = self.llm_model(mx.array([prefix_ids]), cache=cache)
        self._eval_prompt_cache(cache)
        self._prefix_key = cache_key
        self._prefix_ids = list(prefix_ids)
        self._prefix_cache = cache
        # Prefix changed -> clear stale session cache
        self._session_key = None
        self._session_ids = []
        self._session_cache = None
        return self._clone_prompt_cache(cache)

    def prepare_turn_cache(
        self,
        cache_key: tuple[str, str],
        prefix_ids: List[int],
        full_ids: List[int],
    ) -> tuple[Any, List[int]]:
        """
        Returns (cloned_cache, suffix_ids) matching the longest exact cached token prefix
        (either the live session cache or the static system+tools prefix cache).
        Falls back to (None, full_ids) if caching is unavailable.
        """
        with self.lock:
            try:
                # 1) Transfer ownership of incremental session cache (zero copy on single MLX worker)
                if (
                    self._session_key == cache_key
                    and self._session_cache is not None
                    and self._session_ids
                    and len(full_ids) > len(self._session_ids)
                    and len(self._session_ids) <= MAX_SESSION_CACHE_TOKENS
                    and full_ids[: len(self._session_ids)] == self._session_ids
                ):
                    owned = self._session_cache
                    owned_len = len(self._session_ids)
                    self._session_key = None
                    self._session_ids = []
                    self._session_cache = None
                    if self._kv_offset(owned) == owned_len:
                        self.last_cache_info = f"session({owned_len}/{len(full_ids)})"
                        return owned, full_ids[owned_len:]

                # 2) Otherwise reuse/build static system+tools prefix cache
                if prefix_ids and len(full_ids) > len(prefix_ids) and full_ids[: len(prefix_ids)] == prefix_ids:
                    was_warm = (
                        self._prefix_key == cache_key
                        and self._prefix_ids == prefix_ids
                        and self._prefix_cache is not None
                    )
                    cloned = self._ensure_prefix_cache(cache_key, prefix_ids)
                    if cloned is not None and self._kv_offset(cloned) == len(prefix_ids):
                        tag = "prefix_hit" if was_warm else "prefix_build"
                        self.last_cache_info = f"{tag}({len(prefix_ids)}/{len(full_ids)})"
                        return cloned, full_ids[len(prefix_ids) :]
            except Exception as exc:
                sys.stderr.write(f"[cache] prefix reuse skipped: {exc}\n")
                self.invalidate_prompt_cache(keep_prefix=False)
            self.last_cache_info = f"miss(0/{len(full_ids)})"
            return None, full_ids

    def save_session_cache(
        self,
        cache_key: tuple[str, str],
        cache: Any,
        token_ids: List[int],
    ) -> None:
        if cache is None or not token_ids:
            return
        with self.lock:
            if len(token_ids) > MAX_SESSION_CACHE_TOKENS:
                self._session_key = None
                self._session_ids = []
                self._session_cache = None
                return
            offset = self._kv_offset(cache)
            if offset != len(token_ids):
                return
            try:
                self._eval_prompt_cache(cache)
                self._session_key = cache_key
                self._session_ids = list(token_ids)
                self._session_cache = cache
            except Exception:
                self._session_key = None
                self._session_ids = []
                self._session_cache = None

    def unload_smart(self) -> None:
        with self.lock:
            self.stt_sessions.clear()
            self.stt_model = None
            self.llm_model = None
            self.llm_tokenizer = None
            self.tts_model = None
            self._warmed_stt_id = None
            self._warmed_tts_key = None
            self.invalidate_prompt_cache(keep_prefix=False)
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

    def cache_memory_mb(self) -> float:
        try:
            import mlx.core as mx
            if hasattr(mx, "get_cache_memory"):
                return round(float(mx.get_cache_memory()) / (1024 * 1024), 1)
            if hasattr(mx, "metal") and hasattr(mx.metal, "get_cache_memory"):
                return round(float(mx.metal.get_cache_memory()) / (1024 * 1024), 1)
        except Exception:
            pass
        return 0.0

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
            "stt_streaming": _is_nemotron_stt(self.stt_model_id),
            "llm_model": self.llm_model_id,
            "tts_model": self.tts_model_id,
            "history_turns": len(self.turns),
        }

    def _warmup_smart(
        self,
        system_prompt: Optional[str] = None,
        voice: Optional[str] = None,
        enable_tools: bool = True,
        enable_mac_control: bool = False,
        stt_language: str = "en-US",
        stt_delay_ms: int = 320,
    ) -> None:
        stt_ms = 0.0
        llm_ms = 0.0
        tts_ms = 0.0
        voice_src = "af_heart"

        # 1) Warm up Nemotron streaming Metal kernels with 0.5s of silence.
        if self.stt_model is not None and _is_nemotron_stt(self.stt_model_id) and self._warmed_stt_id != self.stt_model_id:
            self.loading_stage = "Warming up listening engine..."
            t_stt = time.perf_counter()
            try:
                sess = self.stt_model.create_streaming_session(
                    language=(stt_language or "en-US").strip() or "en-US",
                    transcription_delay_ms=_normalize_nemotron_delay(stt_delay_ms),
                )
                sess.feed(np.zeros(8000, dtype=np.float32))
                sess.step(max_decode_tokens=4)
                sess.cancel()
                self._warmed_stt_id = self.stt_model_id
                stt_ms = round((time.perf_counter() - t_stt) * 1000, 1)
            except Exception as exc:
                sys.stderr.write(f"[warmup] STT warmup skipped: {exc}\n")

        # 2) Ensure MCP tools are ready before building the exact system+tools KV prefix cache,
        #    so Turn 1 gets a 100% cache hit instead of racing against the mcp-init thread.
        if self.llm_model is not None and self.llm_tokenizer is not None:
            self.loading_stage = "Warming up reasoning cache..."
            t_llm = time.perf_counter()
            try:
                if enable_tools:
                    mcp_manager.wait_until_ready(timeout=10.0)
                tokenizer = self.llm_tokenizer
                base_tools = mcp_manager.tools_for_prompt() if enable_tools else []
                mac_tools = MAC_CONTROL_TOOLS if enable_mac_control else []
                tools = base_tools + mac_tools
                sys_prompt = (system_prompt or DEFAULT_SYSTEM_PROMPT).strip()
                if tools:
                    sys_prompt = sys_prompt + TOOL_SYSTEM_ADDENDUM
                if mac_tools:
                    sys_prompt = sys_prompt + MAC_CONTROL_SYSTEM_ADDENDUM
                messages = [
                    {"role": "system", "content": sys_prompt},
                    {"role": "user", "content": "hi"},
                ]
                if hasattr(tokenizer, "apply_chat_template"):
                    tpl_kwargs: Dict[str, Any] = {
                        "tokenize": False,
                        "add_generation_prompt": True,
                        "enable_thinking": False,
                    }
                    if tools:
                        tpl_kwargs["tools"] = tools
                    try:
                        prompt = tokenizer.apply_chat_template(messages, **tpl_kwargs)
                    except TypeError:
                        tpl_kwargs.pop("enable_thinking", None)
                        try:
                            prompt = tokenizer.apply_chat_template(messages, **tpl_kwargs)
                        except TypeError:
                            tpl_kwargs.pop("tools", None)
                            prompt = tokenizer.apply_chat_template(messages, **tpl_kwargs)
                    prompt = _preserve_empty_think_blocks(prompt)
                    split_marker = _find_user_split(prompt)
                    if split_marker is not None:
                        prefix_str = prompt[: prompt.index(split_marker)]
                        bos = getattr(tokenizer, "bos_token", None)
                        add_special = bos is None or not prefix_str.startswith(bos)
                        prefix_ids = tokenizer.encode(prefix_str, add_special_tokens=add_special)
                        full_ids = tokenizer.encode(prompt, add_special_tokens=add_special)
                        cache_key = (self.llm_model_id, prefix_str)
                        cloned = self._ensure_prefix_cache(cache_key, prefix_ids)
                        # Run a tiny 2-token decode pass so Metal decode/sampling/cache-clone
                        # kernels are compiled before Turn 1.
                        if cloned is not None and len(full_ids) > len(prefix_ids):
                            from mlx_lm import stream_generate
                            from mlx_lm.sample_utils import make_sampler
                            suffix_ids = full_ids[len(prefix_ids) :]
                            for _ in stream_generate(
                                self.llm_model,
                                tokenizer,
                                prompt=suffix_ids,
                                prompt_cache=cloned,
                                max_tokens=2,
                                sampler=make_sampler(temp=0.0 if mac_tools else 0.55, top_p=0.92),
                            ):
                                pass
                llm_ms = round((time.perf_counter() - t_llm) * 1000, 1)
            except Exception as exc:
                sys.stderr.write(f"[warmup] LLM warmup skipped: {exc}\n")

        # 3) Warm up Kokoro-82M Metal kernels so the first spoken reply starts immediately.
        target_voice, lang_code = _resolve_kokoro_voice(voice)
        voice_src = target_voice
        tts_key = (self.tts_model_id, target_voice)
        if self.tts_model is not None and self._warmed_tts_key != tts_key:
            self.loading_stage = "Warming up voice..."
            t_tts = time.perf_counter()
            try:
                for _ in self.tts_model.generate(
                    text="Hi.",
                    voice=target_voice,
                    speed=1.0,
                    lang_code=lang_code,
                ):
                    break
                self._warmed_tts_key = tts_key
                tts_ms = round((time.perf_counter() - t_tts) * 1000, 1)
            except Exception as exc:
                sys.stderr.write(f"[warmup] TTS warmup skipped: {exc}\n")

        sys.stderr.write(
            f"[warmup] STT={stt_ms:.1f}ms LLM={llm_ms:.1f}ms TTS={tts_ms:.1f}ms voice={voice_src}\n"
        )
        sys.stderr.flush()

    def load_smart(
        self,
        stt_model: Optional[str] = None,
        llm_model: Optional[str] = None,
        tts_model: Optional[str] = None,
        system_prompt: Optional[str] = None,
        voice: Optional[str] = None,
        enable_tools: bool = True,
        enable_mac_control: bool = False,
        stt_language: str = "en-US",
        stt_delay_ms: int = 320,
    ) -> None:
        with self.lock:
            self.loading = True
            self.last_error = ""
            try:
                self._apply_mlx_cache_limit()
                target_stt = stt_model or self.stt_model_id
                target_llm = llm_model or self.llm_model_id
                target_tts = tts_model or self.tts_model_id

                if self.stt_model is None or target_stt != self.stt_model_id:
                    self.loading_stage = f"Loading STT ({target_stt.split('/')[-1]})..."
                    self.stt_sessions.clear()
                    self.stt_model = None
                    self._warmed_stt_id = None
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
                    self.invalidate_prompt_cache(keep_prefix=False)

                if self.tts_model is None or target_tts != self.tts_model_id:
                    self.loading_stage = f"Loading TTS ({target_tts.split('/')[-1]})..."
                    self.tts_model = None
                    self._warmed_tts_key = None
                    self._clear_mlx_cache()
                    tts_path = inventory.ensure_local_path(target_tts)
                    from mlx_audio.tts.utils import load as load_tts
                    self.tts_model = load_tts(tts_path)
                    self.tts_model_id = target_tts

                self._warmup_smart(
                    system_prompt=system_prompt,
                    voice=voice,
                    enable_tools=enable_tools,
                    enable_mac_control=enable_mac_control,
                    stt_language=stt_language,
                    stt_delay_ms=stt_delay_ms,
                )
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
            self.turns.clear()
            self.invalidate_prompt_cache(keep_prefix=True)


manager = ModelManager()
cancels = CancelRegistry()
mcp_manager = MCPManager()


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
    text = re.sub(r"<\|channel>thought.*?<channel\|>", "", text, flags=re.DOTALL)
    text = re.sub(r"<\|tool_call>.*?<tool_call\|>", "", text, flags=re.DOTALL)
    text = text.replace("<turn|>", "").replace("<channel|>", "").replace("<|channel>", "")
    text = re.sub(r"\s+", " ", text).strip()
    return text


def _strip_think_tags(text: str) -> str:
    text = re.sub(r"<think>.*?</think>", "", text, flags=re.DOTALL)
    text = re.sub(r"<\|channel>thought.*?<channel\|>", "", text, flags=re.DOTALL)
    text = re.sub(r"<\|tool_call>.*?<tool_call\|>", "", text, flags=re.DOTALL)
    for tok in ("</think>", "<think>", "<turn|>", "<channel|>", "<|channel>thought", "<|channel>"):
        text = text.replace(tok, "")
    return text.strip()


def _preserve_empty_think_blocks(prompt: str) -> str:
    """
    When Qwen3.5 renders with enable_thinking=False, the active generation prompt ends
    with `<|im_start|>assistant\n<think>\n\n</think>\n\n`, while past assistant turns
    omit the empty `<think>` wrapper. Keeping the wrapper uniform makes the prompt
    strictly append-only so the session KV cache hits 100% across turns.
    """
    marker = "<|im_start|>assistant\n<think>\n\n</think>\n\n"
    if not prompt.endswith(marker):
        return prompt
    return re.sub(
        r"<\|im_start\|>assistant\n(?!<think>)",
        marker,
        prompt,
    )


class ClauseChunker:
    """Splits streaming LLM text into natural, fast-to-speak clauses."""

    def __init__(self, split_on_clauses: bool = True) -> None:
        self._buf = ""
        self._inside_think = False
        self._split_on_clauses = split_on_clauses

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

            # Cut on clause boundary once enough words accumulated for snappy TTFB.
            if not self._split_on_clauses:
                break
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


def _synthesize_speech(
    text: str,
    voice: str,
    speed: float,
    cancel_ev: threading.Event,
):
    """
    Streams (sample_rate, pcm16_b64, voice_label) tuples via Kokoro-82M-bf16.
    """
    clean_text = _clean_for_speech(text)
    if manager.tts_model is None or not clean_text or not re.search(r"[A-Za-z0-9]", clean_text) or cancel_ev.is_set():
        return

    target_voice, lang_code = _resolve_kokoro_voice(voice)
    for result in manager.tts_model.generate(
        text=clean_text,
        voice=target_voice,
        speed=speed,
        lang_code=lang_code,
    ):
        if cancel_ev.is_set():
            break
        audio = getattr(result, "audio", None)
        if audio is None:
            continue
        sr = int(getattr(result, "sample_rate", 24000))
        b64 = _waveform_to_pcm16_b64(audio)
        if b64:
            yield (sr, b64, target_voice)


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
                try:
                    with inventory._lock:
                        procs = [inventory.procs.pop(k) for k in list(inventory.procs.keys())]
                    for proc in procs:
                        inventory._terminate_proc(proc)
                except Exception:
                    pass
                os.kill(os.getpid(), signal.SIGTERM)
                time.sleep(2.0)
                os._exit(0)

    t = threading.Thread(target=_watch, daemon=True)
    t.start()


@asynccontextmanager
async def lifespan(app: FastAPI):
    _start_parent_watchdog(PARENT_PID)
    threading.Thread(target=mcp_manager.load_and_connect, daemon=True, name="mcp-init").start()
    yield
    inventory.cancel_all_downloads()
    mcp_manager.shutdown()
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
                if name.endswith((".safetensors", ".npz", ".gguf", ".bin", ".mlx")):
                    has_weights = True
        # If a sharded/indexed model exists, verify every shard listed in its index is present.
        idx_path = os.path.join(rdir, "model.safetensors.index.json")
        if os.path.isfile(idx_path):
            try:
                with open(idx_path, "r", encoding="utf-8") as fh:
                    idx = json.load(fh)
                shards = set((idx.get("weight_map") or {}).values())
                if shards:
                    all_shards_present = all(os.path.isfile(os.path.join(rdir, s)) for s in shards)
                    if not all_shards_present:
                        has_weights = False
                    elif has_incomplete:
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
        # Reuse the single tracked download subprocess so two snapshot_download
        # calls never fight over the same Hugging Face file lock.
        self.start_download(model_id)
        short_name = model_id.split("/")[-1]
        while True:
            with self._lock:
                is_dl = self.downloading.get(model_id, False)
                dl_mb = self.live_downloaded_mb.get(model_id, 0.0)
                tot_mb = self.total_mb.get(model_id, 0.0)
                spd = self.live_speed_mbps.get(model_id, 0.0)
                err = self.errors.get(model_id, "")
            if not is_dl:
                break
            if tot_mb > 0:
                pct = int(min(100, max(0, round((dl_mb / tot_mb) * 100))))
                dl_str = f"{dl_mb / 1024:.2f} GB" if dl_mb >= 1024 else f"{dl_mb:.0f} MB"
                tot_str = f"{tot_mb / 1024:.2f} GB" if tot_mb >= 1024 else f"{tot_mb:.0f} MB"
                spd_str = f" · {spd:.1f} MB/s" if spd >= 0.05 else ""
                manager.loading_stage = f"Downloading {short_name} ({dl_str} / {tot_str} · {pct}%{spd_str})..."
            else:
                manager.loading_stage = f"Downloading {short_name}..."
            time.sleep(0.4)
        downloaded, _, _ = self._repo_size_and_downloaded(model_id)
        if not downloaded or not os.path.isdir(rdir):
            raise RuntimeError(err or f"Download incomplete for {model_id}")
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
                live_mb = live_dl_copy.get(mid, 0.0)
                dl_mb = live_mb if live_mb > 0 else max(0.0, disk_dl_mb - size_mb)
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
    system_prompt: Optional[str] = None
    voice: Optional[str] = None
    enable_tools: bool = True
    enable_mac_control: bool = False
    stt_language: str = "en-US"
    stt_delay_ms: int = 320


class MCPServerToggleRequest(BaseModel):
    name: str
    enabled: bool


class STTStreamStartRequest(BaseModel):
    request_id: str
    language: str = "en-US"
    delay_ms: int = 320


class STTStreamChunkRequest(BaseModel):
    request_id: str
    pcm_b64: str
    sample_rate: int = 16000
    format: str = "int16"


class STTStreamFinishRequest(BaseModel):
    request_id: str


class TurnRequest(BaseModel):
    request_id: str
    audio_b64: Optional[str] = None
    text: Optional[str] = None
    voice: str = "af_heart"
    speed: float = 1.05
    stt_language: str = "en-US"
    stt_delay_ms: int = 320
    system_prompt: Optional[str] = None
    temperature: float = 0.7
    max_tokens: int = 240
    enable_tools: bool = True
    enable_mac_control: bool = False
    screen_context: Optional[str] = None
    internal_warmup: bool = False


class MacActionResultRequest(BaseModel):
    result: str = ""
    is_error: bool = False


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

@app.get("/health", dependencies=[Depends(require_auth)])
def health() -> Dict[str, Any]:
    return manager.status_dict()


class TTSPreviewRequest(BaseModel):
    voice: str = "af_heart"
    speed: float = 1.0
    text: str = "Hey, I am Freefall. This is how I sound."


@app.get("/v1/voices", dependencies=[Depends(require_auth)])
def voices() -> Dict[str, Any]:
    return {"voices": KOKORO_VOICES}


@app.post("/v1/tts/preview", dependencies=[Depends(require_auth)])
async def tts_preview(req: TTSPreviewRequest) -> Response:
    import io
    import wave

    def _run_preview() -> bytes:
        with manager.lock:
            if manager.tts_model is None:
                tts_path = inventory._repo_dir(KOKORO_TTS_MODEL_ID)
                if not os.path.isdir(tts_path):
                    raise RuntimeError("Kokoro voice model is not downloaded yet.")
                from mlx_audio.tts.utils import load as load_tts
                manager.tts_model = load_tts(tts_path)
                manager.tts_model_id = KOKORO_TTS_MODEL_ID

            target_voice, lang_code = _resolve_kokoro_voice(req.voice)
            speed = float(max(0.75, min(1.5, req.speed)))
            clean_text = _clean_for_speech(req.text) or "Hey, I am Freefall."

            chunks = []
            sample_rate = 24000
            for result in manager.tts_model.generate(
                text=clean_text,
                voice=target_voice,
                speed=speed,
                lang_code=lang_code,
            ):
                audio = getattr(result, "audio", None)
                if audio is None:
                    continue
                sample_rate = int(getattr(result, "sample_rate", 24000))
                arr = np.asarray(audio, dtype=np.float32).squeeze()
                if arr.size == 0:
                    continue
                pcm = np.clip(arr, -1.0, 1.0)
                chunks.append((pcm * 32767.0).astype(np.int16))

            if not chunks:
                raise RuntimeError("Preview returned no audio.")
            full_pcm = np.concatenate(chunks)
            buf = io.BytesIO()
            with wave.open(buf, "wb") as wf:
                wf.setnchannels(1)
                wf.setsampwidth(2)
                wf.setframerate(sample_rate)
                wf.writeframes(full_pcm.tobytes())
            return buf.getvalue()

    loop = asyncio.get_running_loop()
    try:
        wav_bytes = await loop.run_in_executor(MLX_EXECUTOR, _run_preview)
    except Exception as exc:
        raise HTTPException(status_code=500, detail=str(exc))
    return Response(content=wav_bytes, media_type="audio/wav")


class ModelDirRequest(BaseModel):
    path: str


@app.get("/v1/models/inventory", dependencies=[Depends(require_auth)])
def model_inventory() -> Dict[str, Any]:
    return {"models": inventory.snapshot()}


@app.post("/v1/models/dir", dependencies=[Depends(require_auth)])
def set_models_dir(req: ModelDirRequest) -> Dict[str, Any]:
    global MODELS_DIR
    cleaned = os.path.abspath(os.path.expanduser((req.path or "").strip()))
    if not cleaned:
        raise HTTPException(status_code=400, detail="Invalid models directory")
    os.makedirs(cleaned, exist_ok=True)
    MODELS_DIR = cleaned
    return {"ok": True, "path": MODELS_DIR, "models": inventory.snapshot()}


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


@app.post("/v1/models/unload", dependencies=[Depends(require_auth)])
async def unload_models() -> Dict[str, Any]:
    """Release all loaded models, KV prompt caches, and MLX Metal buffer cache from RAM."""
    def _unload() -> Dict[str, Any]:
        before_active = manager.active_memory_mb()
        before_cache = manager.cache_memory_mb()
        before_total = round(before_active + before_cache, 1)
        unloaded_count = len(manager.status_dict()["loaded_models"])
        manager.unload_smart()
        after_active = manager.active_memory_mb()
        after_cache = manager.cache_memory_mb()
        after_total = round(after_active + after_cache, 1)
        freed_mb = round(max(0.0, before_total - after_total), 1)
        return {
            "ok": True,
            "freed_mb": freed_mb,
            "unloaded_count": unloaded_count,
            "memory_mb": after_active,
            "cache_memory_mb": after_cache,
            "loaded_models": [],
        }

    loop = asyncio.get_running_loop()
    return await loop.run_in_executor(MLX_EXECUTOR, _unload)


@app.post("/v1/reset", dependencies=[Depends(require_auth)])
def reset() -> Dict[str, Any]:
    manager.reset_history()
    return {"ok": True}


@app.post("/v1/mac/result/{call_id}", dependencies=[Depends(require_auth)])
def mac_action_result(call_id: str, req: MacActionResultRequest) -> Dict[str, Any]:
    ok = mac_bridge.resolve(call_id, req.result, req.is_error)
    return {"ok": ok, "call_id": call_id}


@app.post("/v1/cancel/{request_id}", dependencies=[Depends(require_auth)])
def cancel_request(request_id: str) -> Dict[str, Any]:
    cancelled = cancels.cancel(request_id)
    return {"ok": True, "cancelled": cancelled}


def _decode_stream_pcm(pcm_b64: str, fmt: str) -> np.ndarray:
    raw = base64.b64decode(pcm_b64)
    if not raw:
        return np.empty(0, dtype=np.float32)
    if (fmt or "int16").lower() == "float32":
        return np.frombuffer(raw, dtype="<f4").astype(np.float32, copy=False)
    arr = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
    return arr


@app.post("/v1/stt/stream/start", dependencies=[Depends(require_auth)])
async def stt_stream_start(req: STTStreamStartRequest) -> JSONResponse:
    def _run() -> Dict[str, Any]:
        if manager.stt_model is None:
            manager.load_smart()
        if not _is_nemotron_stt(manager.stt_model_id):
            return {"ok": True, "streaming": False, "stt_model": manager.stt_model_id}

        # Clean up any stale session so memory never accumulates.
        for sid, entry in list(manager.stt_sessions.items()):
            if sid != req.request_id:
                try:
                    entry["session"].cancel()
                except Exception:
                    pass
                manager.stt_sessions.pop(sid, None)

        lang = (req.language or "en-US").strip() or "en-US"
        delay_ms = _normalize_nemotron_delay(req.delay_ms)
        session = manager.stt_model.create_streaming_session(
            language=lang,
            transcription_delay_ms=delay_ms,
        )
        manager.stt_sessions[req.request_id] = {
            "session": session,
            "parts": [],
            "text": "",
            "started_at": time.perf_counter(),
        }
        return {
            "ok": True,
            "streaming": True,
            "language": lang,
            "delay_ms": delay_ms,
            "sample_rate": int(getattr(session, "input_sample_rate", 16000)),
        }

    try:
        loop = asyncio.get_running_loop()
        return JSONResponse(await loop.run_in_executor(MLX_EXECUTOR, _run))
    except Exception as exc:
        return JSONResponse({"ok": False, "error": str(exc)}, status_code=500)


@app.post("/v1/stt/stream/chunk", dependencies=[Depends(require_auth)])
async def stt_stream_chunk(req: STTStreamChunkRequest) -> JSONResponse:
    def _run() -> Dict[str, Any]:
        entry = manager.stt_sessions.get(req.request_id)
        if not entry:
            return {"ok": False, "delta": "", "text": "", "missing": True}
        session = entry["session"]
        samples = _decode_stream_pcm(req.pcm_b64, req.format)
        if samples.size == 0:
            return {"ok": True, "delta": "", "text": entry["text"]}
        session.feed(samples)
        emitted: List[str] = []
        # Step cooperatively until the newly arrived audio is drained (bounded safety cap).
        for _ in range(48):
            deltas = session.step(max_decode_tokens=16)
            if deltas:
                emitted.extend(deltas)
            if not getattr(session, "_encoded", None):
                # Wait for enough audio to form the next encoder chunk rather than spinning.
                if not deltas:
                    break
        if emitted:
            delta_str = "".join(emitted)
            entry["parts"].append(delta_str)
            entry["text"] = "".join(entry["parts"]).strip()
        else:
            delta_str = ""
        return {"ok": True, "delta": delta_str, "text": entry["text"]}

    try:
        loop = asyncio.get_running_loop()
        return JSONResponse(await loop.run_in_executor(MLX_EXECUTOR, _run))
    except Exception as exc:
        return JSONResponse({"ok": False, "error": str(exc)}, status_code=500)


@app.post("/v1/stt/stream/finish", dependencies=[Depends(require_auth)])
async def stt_stream_finish(req: STTStreamFinishRequest) -> JSONResponse:
    def _run() -> Dict[str, Any]:
        t0 = time.perf_counter()
        entry = manager.stt_sessions.pop(req.request_id, None)
        if not entry:
            return {"ok": True, "text": "", "stt_ms": 0.0}
        session = entry["session"]
        session.close()
        emitted: List[str] = []
        for _ in range(256):
            if session.done:
                break
            deltas = session.step(max_decode_tokens=32)
            if deltas:
                emitted.extend(deltas)
        if emitted:
            entry["parts"].append("".join(emitted))
        final_text = "".join(entry["parts"]).strip()
        flush_ms = round((time.perf_counter() - t0) * 1000, 1)
        return {"ok": True, "text": final_text, "stt_ms": flush_ms}

    try:
        loop = asyncio.get_running_loop()
        return JSONResponse(await loop.run_in_executor(MLX_EXECUTOR, _run))
    except Exception as exc:
        return JSONResponse({"ok": False, "error": str(exc)}, status_code=500)


@app.post("/v1/stt/stream/cancel/{request_id}", dependencies=[Depends(require_auth)])
async def stt_stream_cancel(request_id: str) -> JSONResponse:
    def _run() -> Dict[str, Any]:
        entry = manager.stt_sessions.pop(request_id, None)
        if entry:
            try:
                entry["session"].cancel()
            except Exception:
                pass
            return {"ok": True, "cancelled": True}
        return {"ok": True, "cancelled": False}

    loop = asyncio.get_running_loop()
    return JSONResponse(await loop.run_in_executor(MLX_EXECUTOR, _run))


@app.post("/v1/mode", dependencies=[Depends(require_auth)])
async def switch_mode(req: ModeRequest) -> JSONResponse:
    def _run() -> Dict[str, Any]:
        manager.load_smart(
            stt_model=req.stt_model,
            llm_model=req.llm_model,
            tts_model=req.tts_model,
            system_prompt=req.system_prompt,
            voice=req.voice,
            enable_tools=req.enable_tools,
            enable_mac_control=req.enable_mac_control,
            stt_language=req.stt_language,
            stt_delay_ms=req.stt_delay_ms,
        )
        return manager.status_dict()

    try:
        loop = asyncio.get_running_loop()
        result = await loop.run_in_executor(MLX_EXECUTOR, _run)
        return JSONResponse(result)
    except Exception as exc:
        return JSONResponse({"ok": False, "error": str(exc)}, status_code=500)


@app.get("/v1/mcp/status", dependencies=[Depends(require_auth)])
def mcp_status() -> Dict[str, Any]:
    return mcp_manager.status_dict()


@app.post("/v1/mcp/reload", dependencies=[Depends(require_auth)])
async def mcp_reload() -> Dict[str, Any]:
    await asyncio.to_thread(mcp_manager.load_and_connect)
    manager.invalidate_prompt_cache(keep_prefix=False)
    return mcp_manager.status_dict()


@app.post("/v1/mcp/server/toggle", dependencies=[Depends(require_auth)])
async def mcp_toggle_server(req: MCPServerToggleRequest) -> Dict[str, Any]:
    try:
        res = await asyncio.to_thread(mcp_manager.set_server_enabled, req.name, req.enabled)
        manager.invalidate_prompt_cache(keep_prefix=False)
        return res
    except KeyError as exc:
        raise HTTPException(status_code=404, detail=str(exc))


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

                is_internal_warmup = bool(req.internal_warmup)
                user_text = (req.text or "").strip()
                if is_internal_warmup and not user_text:
                    user_text = "hello"
                if not user_text:
                    if not req.audio_b64:
                        emit({"type": "error", "message": "No audio or text provided."})
                        return
                    wav_path = _decode_audio_b64_to_wav_path(req.audio_b64)
                    t_stt = time.perf_counter()
                    if _is_nemotron_stt(manager.stt_model_id):
                        stt_res = manager.stt_model.generate(
                            audio=wav_path,
                            language=(req.stt_language or "en-US").strip() or "en-US",
                        )
                    else:
                        stt_res = manager.stt_model.generate(audio=wav_path)
                    stt_ms = round((time.perf_counter() - t_stt) * 1000, 1)
                    user_text = (getattr(stt_res, "text", "") or "").strip()
                    if not user_text or cancel_ev.is_set():
                        emit({"type": "transcript", "text": user_text})
                        return
                    emit({"type": "transcript", "text": user_text})

                if cancel_ev.is_set():
                    return

                tokenizer = manager.llm_tokenizer
                base_tools = mcp_manager.tools_for_prompt() if req.enable_tools else []
                mac_tools = MAC_CONTROL_TOOLS if req.enable_mac_control else []
                tools = base_tools + mac_tools
                sys_prompt = (req.system_prompt or DEFAULT_SYSTEM_PROMPT).strip()
                if tools:
                    sys_prompt = sys_prompt + TOOL_SYSTEM_ADDENDUM
                if mac_tools:
                    sys_prompt = sys_prompt + MAC_CONTROL_SYSTEM_ADDENDUM

                messages: List[Dict[str, Any]] = [{"role": "system", "content": sys_prompt}]
                if not is_internal_warmup:
                    with manager.lock:
                        for past_turn in manager.turns[-MAX_HISTORY_TURNS:]:
                            messages.extend(past_turn)
                clean_screen_ctx = "" if is_internal_warmup else (req.screen_context or "").strip()
                if clean_screen_ctx:
                    llm_user_content = (
                        "[Current Screen — live macOS Accessibility snapshot]\n"
                        f"{clean_screen_ctx}\n\n"
                        f"User request: {user_text}"
                    )
                    sys.stderr.write(f"[screen] attached {len(clean_screen_ctx)} chars to turn\n")
                    sys.stderr.flush()
                else:
                    llm_user_content = user_text
                history_user_msg: Dict[str, Any] = {"role": "user", "content": user_text}
                llm_user_msg: Dict[str, Any] = {"role": "user", "content": llm_user_content}
                messages.append(llm_user_msg)
                turn_messages: List[Dict[str, Any]] = list(messages)
                # Store clean user_text (no stale screen snapshot) in conversation history.
                current_turn_msgs: List[Dict[str, Any]] = [history_user_msg]

                from mlx_lm import stream_generate
                from mlx_lm.sample_utils import make_sampler

                def _render_prompt(msgs: List[Dict[str, Any]]) -> str:
                    if not hasattr(tokenizer, "apply_chat_template"):
                        return f"{sys_prompt}\nUser: {user_text}\nAssistant:"
                    tpl_kwargs: Dict[str, Any] = {
                        "tokenize": False,
                        "add_generation_prompt": True,
                        "enable_thinking": False,
                    }
                    if tools:
                        tpl_kwargs["tools"] = tools
                    try:
                        return tokenizer.apply_chat_template(msgs, **tpl_kwargs)
                    except TypeError:
                        tpl_kwargs.pop("enable_thinking", None)
                        try:
                            return tokenizer.apply_chat_template(msgs, **tpl_kwargs)
                        except TypeError:
                            tpl_kwargs.pop("tools", None)
                            return tokenizer.apply_chat_template(msgs, **tpl_kwargs)

                def _encode_no_bos(text: str) -> List[int]:
                    bos = getattr(tokenizer, "bos_token", None)
                    add_special = bos is None or not text.startswith(bos)
                    return tokenizer.encode(text, add_special_tokens=add_special)

                chunker = ClauseChunker(split_on_clauses=True)
                visible_reply_parts: List[str] = []
                got_token = False
                got_audio = False
                silent_mac_turn = is_internal_warmup
                # Low temperature keeps tool selection and URL/arg formatting accurate on follow-ups.
                sampler = make_sampler(temp=0.0 if mac_tools else (0.55 if tools else req.temperature), top_p=0.92)
                max_tool_rounds = 1 if is_internal_warmup else (4 if mac_tools else (3 if tools else 1))

                for round_idx in range(max_tool_rounds):
                    if cancel_ev.is_set():
                        break

                    prompt = _preserve_empty_think_blocks(_render_prompt(turn_messages))
                    full_ids = _encode_no_bos(prompt)

                    split_marker = _find_user_split(prompt)
                    cache_key: Optional[tuple[str, str]] = None
                    turn_cache: Any = None
                    gen_prompt: Any = full_ids
                    if split_marker is not None:
                        prefix_str = prompt[: prompt.index(split_marker)]
                        prefix_ids = _encode_no_bos(prefix_str)
                        cache_key = (manager.llm_model_id, prefix_str)
                        turn_cache, gen_prompt = manager.prepare_turn_cache(
                            cache_key=cache_key,
                            prefix_ids=prefix_ids,
                            full_ids=full_ids,
                        )

                    stream_filter = ToolCallStreamFilter()
                    round_raw = ""
                    round_visible = ""
                    emitted_tokens: List[int] = []
                    gen_kwargs: Dict[str, Any] = {
                        "prompt": gen_prompt,
                        "max_tokens": req.max_tokens,
                        "sampler": sampler,
                    }
                    if turn_cache is not None:
                        gen_kwargs["prompt_cache"] = turn_cache

                    for resp in stream_generate(
                        manager.llm_model,
                        tokenizer,
                        **gen_kwargs,
                    ):
                        if cancel_ev.is_set():
                            break
                        tok_id = getattr(resp, "token", None)
                        if tok_id is not None:
                            emitted_tokens.append(int(tok_id))
                        piece = getattr(resp, "text", "")
                        if not piece:
                            continue
                        round_raw += piece
                        visible = stream_filter.push(piece)
                        if not visible:
                            continue
                        if not got_token:
                            got_token = True
                            ttft_ms = round((time.perf_counter() - t0) * 1000, 1)

                        round_visible += visible
                        if not is_internal_warmup:
                            emit({"type": "text_delta", "text": visible})

                            for clause in chunker.push(visible):
                                if cancel_ev.is_set():
                                    break
                                for sr, b64, emo in ([] if silent_mac_turn else _synthesize_speech(clause, req.voice, req.speed, cancel_ev)):
                                    if not got_audio:
                                        got_audio = True
                                        first_audio_ms = round((time.perf_counter() - t0) * 1000, 1)
                                    emit({"type": "audio_pcm", "sample_rate": sr, "pcm_b64": b64, "emotion": emo})

                    # Save incremental KV cache for immediate reuse in round_idx+1 or next turn
                    # (skip on internal warmup so the fake "hello" turn never pollutes session cache).
                    if not is_internal_warmup and not cancel_ev.is_set() and turn_cache is not None and cache_key is not None:
                        manager.save_session_cache(cache_key, turn_cache, full_ids + emitted_tokens)

                    tail = stream_filter.flush()
                    if tail and not cancel_ev.is_set():
                        if not got_token:
                            got_token = True
                            ttft_ms = round((time.perf_counter() - t0) * 1000, 1)
                        round_visible += tail
                        if not is_internal_warmup:
                            emit({"type": "text_delta", "text": tail})
                            for clause in chunker.push(tail):
                                if cancel_ev.is_set():
                                    break
                                for sr, b64, emo in ([] if silent_mac_turn else _synthesize_speech(clause, req.voice, req.speed, cancel_ev)):
                                    if not got_audio:
                                        got_audio = True
                                        first_audio_ms = round((time.perf_counter() - t0) * 1000, 1)
                                    emit({"type": "audio_pcm", "sample_rate": sr, "pcm_b64": b64, "emotion": emo})

                    if round_visible.strip():
                        visible_reply_parts.append(round_visible.strip())

                    if is_internal_warmup:
                        break

                    calls = extract_tool_calls(round_raw) if (tools and not cancel_ev.is_set()) else []
                    if mac_tools and not calls and not cancel_ev.is_set():
                        if "<tool_call" in round_raw or "call:mac_" in round_raw or "mac_" in round_raw:
                            sys.stderr.write(
                                f"[mac] WARNING unparsed tool-like output (round {round_idx}): {round_raw[:300]!r}\n"
                            )
                            sys.stderr.flush()
                        # 1-shot anti-promise guard: if Gemma narrated an action promise without a tool call, nudge once.
                        stripped_vis = round_visible.strip()
                        if (
                            round_idx == 0
                            and "?" not in stripped_vis
                            and re.match(
                                r"^(?:sure[,!\s]+|okay[,!\s]+|ok[,!\s]+)?i(?:'ll| will| am going to)\s+"
                                r"(?:open|launch|focus|switch|scroll|type|write|title|name|play|pause|resume|"
                                r"mute|unmute|minimize|hide|quit|close|click|go |navigate|search|create|press|skip|rewind)\b",
                                stripped_vis,
                                flags=re.IGNORECASE,
                            )
                        ):
                            sys.stderr.write(f"[mac] anti-promise retry triggered for: {stripped_vis[:120]!r}\n")
                            sys.stderr.flush()
                            turn_messages.append({"role": "assistant", "content": stripped_vis})
                            turn_messages.append(
                                {
                                    "role": "user",
                                    "content": "You promised an action without emitting a tool call. Do not talk — emit the structured tool call now.",
                                }
                            )
                            visible_reply_parts.clear()
                            continue
                    if not calls or round_idx >= max_tool_rounds - 1:
                        break

                    # Flush any partial pre-tool text before executing tools
                    for clause in chunker.flush():
                        if cancel_ev.is_set():
                            break
                        for sr, b64, emo in ([] if silent_mac_turn else _synthesize_speech(clause, req.voice, req.speed, cancel_ev)):
                            if not got_audio:
                                got_audio = True
                                first_audio_ms = round((time.perf_counter() - t0) * 1000, 1)
                            emit({"type": "audio_pcm", "sample_rate": sr, "pcm_b64": b64, "emotion": emo})

                    assistant_tool_calls: List[Dict[str, Any]] = []
                    tool_result_msgs: List[Dict[str, Any]] = []

                    for call_idx, call in enumerate(calls):
                        if cancel_ev.is_set():
                            break
                        cname = call["name"]
                        cargs = call.get("arguments") or {}
                        call_id = f"{req.request_id}-r{round_idx}-{call_idx}"
                        is_mac_tool = cname in MAC_CONTROL_TOOL_NAMES
                        server_name = "mac-control" if is_mac_tool else mcp_manager.server_for_tool(cname)

                        emit(
                            {
                                "type": "tool_call",
                                "id": call_id,
                                "name": cname,
                                "server": server_name,
                                "arguments": cargs,
                            }
                        )

                        if is_mac_tool:
                            silent_mac_turn = True
                            t_mac = time.perf_counter()
                            mac_bridge.register(call_id)
                            sys.stderr.write(f"[mac] dispatch {cname} args={cargs} call_id={call_id}\n")
                            sys.stderr.flush()
                            emit(
                                {
                                    "type": "mac_action",
                                    "id": call_id,
                                    "name": cname,
                                    "arguments": cargs,
                                }
                            )
                            result_text, is_error = mac_bridge.wait(call_id, cancel_ev, timeout=15.0)
                            dur_ms = round((time.perf_counter() - t_mac) * 1000, 1)
                            sys.stderr.write(
                                f"[mac] result {cname} ok={not is_error} {dur_ms:.1f}ms: {result_text[:120]}\n"
                            )
                            sys.stderr.flush()
                            srv = "mac-control"
                        else:
                            srv, result_text, is_error, dur_ms = mcp_manager.call_tool(cname, cargs)
                        emit(
                            {
                                "type": "tool_result",
                                "id": call_id,
                                "name": cname,
                                "server": srv,
                                "result": result_text,
                                "is_error": is_error,
                                "duration_ms": dur_ms,
                            }
                        )

                        assistant_tool_calls.append({"function": {"name": cname, "arguments": cargs}})
                        tool_result_msgs.append({"role": "tool", "name": cname, "content": result_text})

                    if not cancel_ev.is_set() and assistant_tool_calls:
                        asst_call_msg: Dict[str, Any] = {
                            "role": "assistant",
                            "content": round_visible.strip(),
                            "tool_calls": assistant_tool_calls,
                        }
                        turn_messages.append(asst_call_msg)
                        turn_messages.extend(tool_result_msgs)
                        current_turn_msgs.append(asst_call_msg)
                        current_turn_msgs.extend(tool_result_msgs)

                if not cancel_ev.is_set() and not is_internal_warmup:
                    for clause in chunker.flush():
                        if cancel_ev.is_set():
                            break
                        for sr, b64, emo in ([] if silent_mac_turn else _synthesize_speech(clause, req.voice, req.speed, cancel_ev)):
                            if not got_audio:
                                got_audio = True
                                first_audio_ms = round((time.perf_counter() - t0) * 1000, 1)
                            emit({"type": "audio_pcm", "sample_rate": sr, "pcm_b64": b64, "emotion": emo})

                    cleaned_reply = _strip_think_tags(" ".join(visible_reply_parts)).strip()
                    if cleaned_reply:
                        current_turn_msgs.append({"role": "assistant", "content": cleaned_reply})
                        with manager.lock:
                            manager.turns.append(current_turn_msgs)
                            if len(manager.turns) > MAX_HISTORY_TURNS:
                                manager.turns = manager.turns[-MAX_HISTORY_TURNS:]

                total_ms = round((time.perf_counter() - t0) * 1000, 1)
                tag = "warmup-hello" if is_internal_warmup else "turn"
                sys.stderr.write(
                    f"[{tag}] cache={manager.last_cache_info} stt={stt_ms:.1f}ms "
                    f"ttft={ttft_ms:.1f}ms first_audio={first_audio_ms:.1f}ms total={total_ms:.1f}ms\n"
                )
                sys.stderr.flush()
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

