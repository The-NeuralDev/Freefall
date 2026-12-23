"""
Freefall MCP Client & Tool-Call Stream Utilities

Implements a lightweight, zero-dependency MCP stdio client (JSON-RPC 2.0)
so Freefall's built-in Tier 1 tools and any future third-party stdio MCP
servers share the exact same protocol, registry, and execution pipeline.

Also provides:
  - Qwen3.5 XML (`<tool_call><function=name><parameter=k>v</parameter></function></tool_call>`)
    and Qwen3 JSON (`<tool_call>{"name": ..., "arguments": {...}}</tool_call>`) parsing
  - Streaming `ToolCallStreamFilter` that suppresses `<tool_call>` and `<think>`
    blocks before they reach the UI or Kokoro TTS.
"""

from __future__ import annotations

import ast
import json
import os
import queue
import re
import subprocess
import sys
import threading
import time
from typing import Any, Dict, List, Optional, Tuple

PROTOCOL_VERSION = "2024-11-05"
SIDECAR_DIR = os.path.dirname(os.path.abspath(__file__))
DEFAULT_CONFIG_PATH = os.path.join(SIDECAR_DIR, "mcp_servers.json")


def _default_config() -> Dict[str, Any]:
    return {
        "servers": {
            "freefall-essentials": {
                "command": "__PYTHON__",
                "args": ["mcp_builtins.py"],
                "enabled": True,
                "builtin": True,
                "description": "Offline daily essentials (date/time, math, units, timers, clipboard, Mac system info).",
            },
            "freefall-web-search": {
                "command": "__PYTHON__",
                "args": ["mcp_web_search.py"],
                "enabled": True,
                "builtin": True,
                "description": "Live web search, today's news headlines, and public webpage reading (no API keys required).",
            }
        }
    }


def _resolve_command(cmd: str) -> str:
    if cmd == "__PYTHON__":
        return sys.executable
    return cmd


def _resolve_args(args: List[str]) -> List[str]:
    out: List[str] = []
    for a in args:
        if a in ("mcp_builtins.py", "mcp_web_search.py"):
            out.append(os.path.join(SIDECAR_DIR, a))
        else:
            out.append(a)
    return out


# ---------------------------------------------------------------------------
# Stdio MCP Client (one persistent subprocess per server)
# ---------------------------------------------------------------------------

class StdioMCPClient:
    def __init__(self, name: str, config: Dict[str, Any]) -> None:
        self.name = name
        self.config = config
        self.proc: Optional[subprocess.Popen[str]] = None
        self.tools: List[Dict[str, Any]] = []
        self.last_error: str = ""
        self._lock = threading.Lock()
        self._next_id = 1
        self._pending: Dict[int, "queue.Queue[Dict[str, Any]]"] = {}
        self._reader_thread: Optional[threading.Thread] = None

    @property
    def is_connected(self) -> bool:
        return self.proc is not None and self.proc.poll() is None

    def connect(self, timeout: float = 8.0) -> None:
        self.close()
        self.last_error = ""
        cmd = _resolve_command(str(self.config.get("command", "")))
        args = _resolve_args([str(a) for a in (self.config.get("args") or [])])
        if not cmd:
            self.last_error = "Missing server command."
            return

        env = os.environ.copy()
        extra_env = self.config.get("env") or {}
        if isinstance(extra_env, dict):
            for k, v in extra_env.items():
                env[str(k)] = str(v)
        env["PYTHONUNBUFFERED"] = "1"

        try:
            self.proc = subprocess.Popen(
                [cmd, *args],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                bufsize=1,
                cwd=SIDECAR_DIR,
                env=env,
            )
        except Exception as exc:
            self.last_error = f"Launch failed: {exc}"
            self.proc = None
            return

        self._reader_thread = threading.Thread(
            target=self._read_loop,
            daemon=True,
            name=f"mcp-reader-{self.name}",
        )
        self._reader_thread.start()

        # Drain stderr silently to prevent pipe deadlocks
        threading.Thread(
            target=self._drain_stderr,
            daemon=True,
            name=f"mcp-stderr-{self.name}",
        ).start()

        try:
            self._rpc(
                "initialize",
                {
                    "protocolVersion": PROTOCOL_VERSION,
                    "capabilities": {},
                    "clientInfo": {"name": "freefall-sidecar", "version": "1.0.0"},
                },
                timeout=timeout,
            )
            self._notify("notifications/initialized", {})
            res = self._rpc("tools/list", {}, timeout=timeout)
            raw_tools = res.get("tools") or []
            self.tools = [t for t in raw_tools if isinstance(t, dict) and t.get("name")]
        except Exception as exc:
            self.last_error = str(exc)
            self.close()

    def close(self) -> None:
        proc = self.proc
        self.proc = None
        with self._lock:
            pending = list(self._pending.values())
            self._pending.clear()
        for q in pending:
            q.put({"error": {"code": -32000, "message": "MCP server closed"}})
        if proc is not None and proc.poll() is None:
            try:
                proc.terminate()
                proc.wait(timeout=1.5)
            except subprocess.TimeoutExpired:
                try:
                    proc.kill()
                except Exception:
                    pass
            except Exception:
                pass

    def call_tool(self, tool_name: str, arguments: Dict[str, Any], timeout: float = 12.0) -> Tuple[str, bool]:
        if not self.is_connected:
            self.connect(timeout=6.0)
        if not self.is_connected:
            return f"Error: MCP server '{self.name}' is unavailable ({self.last_error}).", True

        res = self._rpc("tools/call", {"name": tool_name, "arguments": arguments}, timeout=timeout)
        is_error = bool(res.get("isError", False))
        content = res.get("content") or []
        parts: List[str] = []
        for item in content:
            if isinstance(item, dict) and item.get("type") == "text":
                parts.append(str(item.get("text", "")))
        text = "\n".join(parts).strip()
        if not text:
            text = json.dumps(res, ensure_ascii=False)
        return text, is_error

    def _notify(self, method: str, params: Dict[str, Any]) -> None:
        proc = self.proc
        if proc is None or proc.stdin is None:
            return
        msg = json.dumps({"jsonrpc": "2.0", "method": method, "params": params}, ensure_ascii=False)
        with self._lock:
            proc.stdin.write(msg + "\n")
            proc.stdin.flush()

    def _rpc(self, method: str, params: Dict[str, Any], timeout: float) -> Dict[str, Any]:
        proc = self.proc
        if proc is None or proc.stdin is None:
            raise RuntimeError(f"MCP server '{self.name}' not running.")
        resp_q: "queue.Queue[Dict[str, Any]]" = queue.Queue(maxsize=1)
        with self._lock:
            req_id = self._next_id
            self._next_id += 1
            self._pending[req_id] = resp_q
            msg = json.dumps(
                {"jsonrpc": "2.0", "id": req_id, "method": method, "params": params},
                ensure_ascii=False,
            )
            proc.stdin.write(msg + "\n")
            proc.stdin.flush()

        try:
            resp = resp_q.get(timeout=timeout)
        except queue.Empty as exc:
            with self._lock:
                self._pending.pop(req_id, None)
            raise TimeoutError(f"MCP call '{method}' on '{self.name}' timed out after {timeout}s.") from exc

        if "error" in resp:
            err = resp["error"]
            raise RuntimeError(err.get("message", str(err)) if isinstance(err, dict) else str(err))
        return resp.get("result") or {}

    def _read_loop(self) -> None:
        proc = self.proc
        if proc is None or proc.stdout is None:
            return
        try:
            for line in proc.stdout:
                line = line.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if not isinstance(msg, dict):
                    continue
                req_id = msg.get("id")
                if req_id is None:
                    continue
                with self._lock:
                    q = self._pending.pop(int(req_id), None)
                if q is not None:
                    q.put(msg)
        except Exception:
            pass
        finally:
            with self._lock:
                pending = list(self._pending.values())
                self._pending.clear()
            for q in pending:
                q.put({"error": {"code": -32000, "message": f"MCP server '{self.name}' disconnected."}})

    def _drain_stderr(self) -> None:
        proc = self.proc
        if proc is None or proc.stderr is None:
            return
        try:
            for line in proc.stderr:
                stripped = line.strip()
                if stripped:
                    sys.stderr.write(f"[mcp:{self.name}] {stripped}\n")
                    sys.stderr.flush()
        except Exception:
            pass


# ---------------------------------------------------------------------------
# Multi-Server MCP Manager
# ---------------------------------------------------------------------------

class MCPManager:
    def __init__(self, config_path: str = DEFAULT_CONFIG_PATH) -> None:
        self.config_path = config_path
        self._lock = threading.RLock()
        self._config: Dict[str, Any] = {}
        self._clients: Dict[str, StdioMCPClient] = {}
        # Maps exposed tool name -> (server_name, original_tool_name, schema)
        self._tool_index: Dict[str, Tuple[str, str, Dict[str, Any]]] = {}
        self._init_done = threading.Event()

    def ensure_config_exists(self) -> None:
        if os.path.isfile(self.config_path):
            return
        with open(self.config_path, "w", encoding="utf-8") as fh:
            json.dump(_default_config(), fh, indent=2)

    def load_and_connect(self) -> None:
        self.ensure_config_exists()
        with self._lock:
            self.shutdown()
            try:
                with open(self.config_path, "r", encoding="utf-8") as fh:
                    self._config = json.load(fh)
            except Exception as exc:
                sys.stderr.write(f"[mcp] Failed to read {self.config_path}: {exc}\n")
                self._config = _default_config()

            servers = self._config.get("servers") or {}
            index: Dict[str, Tuple[str, str, Dict[str, Any]]] = {}
            for name, cfg in servers.items():
                if not isinstance(cfg, dict) or not cfg.get("enabled", True):
                    continue
                client = StdioMCPClient(name, cfg)
                client.connect()
                self._clients[name] = client
                for tool in client.tools:
                    tname = str(tool["name"])
                    # Keep tool names clean for single-server built-ins; namespace only on collision
                    exposed = tname if tname not in index else f"{name}__{tname}"
                    index[exposed] = (name, tname, tool)
            self._tool_index = index
            self._init_done.set()

    def wait_until_ready(self, timeout: float = 10.0) -> bool:
        return self._init_done.wait(timeout=timeout)

    def shutdown(self) -> None:
        with self._lock:
            clients = list(self._clients.values())
            self._clients.clear()
            self._tool_index.clear()
        for c in clients:
            c.close()

    def set_server_enabled(self, server_name: str, enabled: bool) -> Dict[str, Any]:
        with self._lock:
            self.ensure_config_exists()
            with open(self.config_path, "r", encoding="utf-8") as fh:
                cfg = json.load(fh)
            servers = cfg.setdefault("servers", {})
            if server_name not in servers:
                raise KeyError(f"Unknown MCP server: {server_name}")
            servers[server_name]["enabled"] = bool(enabled)
            with open(self.config_path, "w", encoding="utf-8") as fh:
                json.dump(cfg, fh, indent=2)
        self.load_and_connect()
        return self.status_dict()

    def tools_for_prompt(self) -> List[Dict[str, Any]]:
        with self._lock:
            out: List[Dict[str, Any]] = []
            for exposed, (_, _, schema) in self._tool_index.items():
                out.append(
                    {
                        "type": "function",
                        "function": {
                            "name": exposed,
                            "description": schema.get("description", ""),
                            "parameters": schema.get("inputSchema") or {"type": "object", "properties": {}},
                        },
                    }
                )
            return out

    def tool_schema(self, tool_name: str) -> Optional[Dict[str, Any]]:
        with self._lock:
            entry = self._tool_index.get(tool_name)
            return entry[2].get("inputSchema") if entry else None

    def server_for_tool(self, tool_name: str) -> str:
        with self._lock:
            entry = self._tool_index.get(tool_name)
            return entry[0] if entry else "unknown"

    def call_tool(self, tool_name: str, arguments: Dict[str, Any], timeout: float = 12.0) -> Tuple[str, str, bool, float]:
        t0 = time.perf_counter()
        with self._lock:
            entry = self._tool_index.get(tool_name)
            client = self._clients.get(entry[0]) if entry else None
        if entry is None or client is None:
            ms = round((time.perf_counter() - t0) * 1000, 1)
            return "unknown", f"Error: Tool '{tool_name}' is not available.", True, ms

        server_name, original_name, schema = entry
        coerced = coerce_arguments(arguments, schema.get("inputSchema") or {})
        try:
            text, is_error = client.call_tool(original_name, coerced, timeout=timeout)
        except Exception as exc:
            text, is_error = f"Error: {exc}", True
        ms = round((time.perf_counter() - t0) * 1000, 1)
        return server_name, text, is_error, ms

    def status_dict(self) -> Dict[str, Any]:
        with self._lock:
            servers_cfg = self._config.get("servers") or {}
            servers_out: List[Dict[str, Any]] = []
            for name, cfg in servers_cfg.items():
                client = self._clients.get(name)
                servers_out.append(
                    {
                        "name": name,
                        "enabled": bool(cfg.get("enabled", True)),
                        "builtin": bool(cfg.get("builtin", False)),
                        "connected": bool(client and client.is_connected),
                        "description": str(cfg.get("description", "")),
                        "tool_count": len(client.tools) if client else 0,
                        "error": client.last_error if client else "",
                    }
                )
            tools_out: List[Dict[str, Any]] = []
            for exposed, (srv, _, schema) in self._tool_index.items():
                tools_out.append(
                    {
                        "name": exposed,
                        "server": srv,
                        "description": str(schema.get("description", "")),
                    }
                )
            return {
                "config_path": self.config_path,
                "servers": servers_out,
                "tools": tools_out,
            }


# ---------------------------------------------------------------------------
# Tool-Call Parsing (Qwen3.5 XML + Qwen3 JSON) & Type Coercion
# ---------------------------------------------------------------------------

def coerce_arguments(raw_args: Dict[str, Any], input_schema: Dict[str, Any]) -> Dict[str, Any]:
    props = input_schema.get("properties") or {}
    out: Dict[str, Any] = {}
    for k, v in raw_args.items():
        if not isinstance(v, str):
            out[k] = v
            continue
        spec = props.get(k) or {}
        t = spec.get("type")
        sv = v.strip()
        try:
            if t == "integer":
                out[k] = int(float(sv))
            elif t == "number":
                out[k] = float(sv)
            elif t == "boolean":
                out[k] = sv.lower() in ("true", "1", "yes")
            elif t in ("object", "array"):
                out[k] = json.loads(sv)
            else:
                out[k] = v
        except Exception:
            out[k] = v
    return out


_TOOL_CALL_RE = re.compile(r"<tool_call>\s*(.*?)\s*</tool_call>", re.DOTALL)
_GEMMA4_TOOL_CALL_RE = re.compile(r"<\|tool_call>\s*(.*?)\s*<tool_call\|>", re.DOTALL)
_FUNC_RE = re.compile(r"<function=([^>\s]+)>\s*(.*?)\s*</function>", re.DOTALL)
_PARAM_RE = re.compile(r"<parameter=([^>\s]+)>\s*(.*?)\s*</parameter>", re.DOTALL)


def extract_tool_calls(text: str) -> List[Dict[str, Any]]:
    calls: List[Dict[str, Any]] = []

    # 1) Gemma 4 format: <|tool_call>call:name{arg:<|"|>val<|"|>}<tool_call|>
    g4_blocks = _GEMMA4_TOOL_CALL_RE.findall(text)
    if g4_blocks:
        try:
            from mlx_lm.tool_parsers import gemma4 as _g4_parser
        except Exception:
            _g4_parser = None
        for block in g4_blocks:
            if _g4_parser is None:
                continue
            try:
                parsed = _g4_parser.parse_tool_call(block)
            except Exception:
                continue
            items = parsed if isinstance(parsed, list) else [parsed]
            for obj in items:
                if isinstance(obj, dict) and obj.get("name"):
                    raw_args = obj.get("arguments")
                    calls.append(
                        {
                            "name": str(obj["name"]).strip(),
                            "arguments": raw_args if isinstance(raw_args, dict) else {},
                        }
                    )
        if calls:
            return calls

    # 2) Qwen3.5 XML & Qwen3 JSON formats: <tool_call>...</tool_call>
    for block in _TOOL_CALL_RE.findall(text):
        func_matches = _FUNC_RE.findall(block)
        if func_matches:
            for fname, body in func_matches:
                args: Dict[str, Any] = {}
                for pname, pval in _PARAM_RE.findall(body):
                    args[pname.strip()] = pval.strip()
                calls.append({"name": fname.strip(), "arguments": args})
            continue

        cleaned = block.strip()
        try:
            obj = json.loads(cleaned)
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict) and obj.get("name"):
            raw_args = obj.get("arguments")
            if isinstance(raw_args, str):
                try:
                    raw_args = json.loads(raw_args)
                except json.JSONDecodeError:
                    raw_args = {}
            calls.append(
                {
                    "name": str(obj["name"]).strip(),
                    "arguments": raw_args if isinstance(raw_args, dict) else {},
                }
            )
    if calls:
        return calls

    # 3) Safety-net fallback: bare Gemma 4 `mac_name{arg:<|"|>val<|"|>}` without delimiters
    for line in text.splitlines():
        candidate = line.strip().strip("`")
        m = re.match(r"^(?:call:)?(mac_[a-z_]+)(\{.*\})$", candidate)
        if not m:
            continue
        try:
            from mlx_lm.tool_parsers import gemma4 as _g4_parser
            parsed = _g4_parser.parse_tool_call(f"call:{m.group(1)}{m.group(2)}")
            items = parsed if isinstance(parsed, list) else [parsed]
            for obj in items:
                if isinstance(obj, dict) and obj.get("name"):
                    raw_args = obj.get("arguments")
                    calls.append(
                        {
                            "name": str(obj["name"]).strip(),
                            "arguments": raw_args if isinstance(raw_args, dict) else {},
                        }
                    )
        except Exception:
            continue
    if calls:
        return calls

    # 4) Safety-net fallback: if Gemma occasionally emits a bare `mac_*(...)` call as plain text
    #    (without <|tool_call>...<tool_call|> delimiters), parse it safely via AST (no eval).
    for line in text.splitlines():
        candidate = line.strip().strip("`")
        if not re.match(r"^mac_[a-z_]+\s*\(.*\)$", candidate):
            continue
        try:
            expr = ast.parse(candidate, mode="eval").body
        except SyntaxError:
            continue
        if not isinstance(expr, ast.Call) or not isinstance(expr.func, ast.Name):
            continue
        fname = expr.func.id
        if not fname.startswith("mac_"):
            continue
        args: Dict[str, Any] = {}
        valid = True
        for kw in expr.keywords:
            if kw.arg is None:
                valid = False
                break
            try:
                args[kw.arg] = ast.literal_eval(kw.value)
            except Exception:
                valid = False
                break
        if valid and not expr.args:
            calls.append({"name": fname, "arguments": args})

    return calls


class ToolCallStreamFilter:
    """
    Filters streaming LLM deltas so Gemma 4 (`<|channel>thought...<channel|>`,
    `<|tool_call>...<tool_call|>`, `<turn|>`) and Qwen (`<think>...</think>`,
    `<tool_call>...</tool_call>`) blocks are never emitted to the UI or spoken by TTS.
    """

    _OPEN_TAGS = (
        "<|tool_call>",
        "<|channel>thought",
        "<|channel>",
        "<channel|>",
        "<turn|>",
        "<tool_call>",
        "<think>",
        "</think>",
    )
    _CLOSE_TAGS = {
        "<|tool_call>": "<tool_call|>",
        "<|channel>thought": "<channel|>",
        "<|channel>": "<channel|>",
        "<tool_call>": "</tool_call>",
        "<think>": "</think>",
    }

    def __init__(self) -> None:
        self._buf = ""
        self._active_tag: Optional[str] = None
        self.saw_tool_call = False

    def push(self, delta: str) -> str:
        self._buf += delta
        visible_parts: List[str] = []

        while self._buf:
            if self._active_tag is not None:
                close_tag = self._CLOSE_TAGS[self._active_tag]
                end = self._buf.find(close_tag)
                if end == -1:
                    break
                self._buf = self._buf[end + len(close_tag):]
                self._active_tag = None
                continue

            # Find earliest opening tag
            best_idx = -1
            best_tag: Optional[str] = None
            for tag in self._OPEN_TAGS:
                idx = self._buf.find(tag)
                if idx != -1 and (best_idx == -1 or idx < best_idx):
                    best_idx = idx
                    best_tag = tag

            if best_idx != -1 and best_tag is not None:
                if best_idx > 0:
                    visible_parts.append(self._buf[:best_idx])
                self._buf = self._buf[best_idx + len(best_tag):]
                if best_tag in self._CLOSE_TAGS:
                    self._active_tag = best_tag
                    if best_tag in ("<tool_call>", "<|tool_call>"):
                        self.saw_tool_call = True
                continue

            # Hold back any trailing prefix that could start a tag
            hold = self._longest_partial_prefix(self._buf)
            if hold > 0:
                visible_parts.append(self._buf[:-hold])
                self._buf = self._buf[-hold:]
            else:
                visible_parts.append(self._buf)
                self._buf = ""
            break

        return "".join(visible_parts)

    def flush(self) -> str:
        if self._active_tag is not None:
            self._buf = ""
            self._active_tag = None
            return ""
        out = self._buf
        self._buf = ""
        return out

    @classmethod
    def _longest_partial_prefix(cls, text: str) -> int:
        max_len = 0
        for tag in cls._OPEN_TAGS:
            limit = min(len(tag) - 1, len(text))
            for k in range(1, limit + 1):
                if text.endswith(tag[:k]) and k > max_len:
                    max_len = k
        return max_len
