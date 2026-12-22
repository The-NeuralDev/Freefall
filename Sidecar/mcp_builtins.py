#!/usr/bin/env python3
"""
Freefall Built-in MCP Server (Tier 1 Offline Essentials)

A standard Model Context Protocol (MCP) server speaking newline-delimited
JSON-RPC 2.0 over stdio. Provides 12 zero-permission, offline daily tools:
  - Date & Time: get_current_datetime, convert_timezone, date_math
  - Math & Units: calculate, convert_units
  - Timers: set_timer, list_timers, cancel_timer
  - Clipboard: read_clipboard, write_clipboard
  - System Info: get_battery_status, get_system_info
"""

from __future__ import annotations

import ast
import datetime as dt
import json
import math
import operator
import os
import platform
import re
import shutil
import subprocess
import sys
import threading
import time
import uuid
from typing import Any, Callable, Dict, List, Optional
from zoneinfo import ZoneInfo

SERVER_NAME = "freefall-essentials"
SERVER_VERSION = "1.0.0"
PROTOCOL_VERSION = "2024-11-05"

# ---------------------------------------------------------------------------
# Timezone aliases for natural voice queries & smaller local LLMs
# ---------------------------------------------------------------------------

TIMEZONE_ALIASES: Dict[str, str] = {
    "utc": "UTC",
    "gmt": "UTC",
    "z": "UTC",
    "ist": "Asia/Kolkata",
    "india": "Asia/Kolkata",
    "kolkata": "Asia/Kolkata",
    "mumbai": "Asia/Kolkata",
    "delhi": "Asia/Kolkata",
    "bengaluru": "Asia/Kolkata",
    "bangalore": "Asia/Kolkata",
    "est": "America/New_York",
    "edt": "America/New_York",
    "et": "America/New_York",
    "eastern": "America/New_York",
    "new york": "America/New_York",
    "nyc": "America/New_York",
    "cst": "America/Chicago",
    "cdt": "America/Chicago",
    "ct": "America/Chicago",
    "central": "America/Chicago",
    "chicago": "America/Chicago",
    "mst": "America/Denver",
    "mdt": "America/Denver",
    "mt": "America/Denver",
    "mountain": "America/Denver",
    "denver": "America/Denver",
    "pst": "America/Los_Angeles",
    "pdt": "America/Los_Angeles",
    "pt": "America/Los_Angeles",
    "pacific": "America/Los_Angeles",
    "los angeles": "America/Los_Angeles",
    "la": "America/Los_Angeles",
    "san francisco": "America/Los_Angeles",
    "sf": "America/Los_Angeles",
    "seattle": "America/Los_Angeles",
    "london": "Europe/London",
    "uk": "Europe/London",
    "bst": "Europe/London",
    "paris": "Europe/Paris",
    "berlin": "Europe/Berlin",
    "cet": "Europe/Berlin",
    "cest": "Europe/Berlin",
    "amsterdam": "Europe/Amsterdam",
    "zurich": "Europe/Zurich",
    "dubai": "Asia/Dubai",
    "gst": "Asia/Dubai",
    "singapore": "Asia/Singapore",
    "sgt": "Asia/Singapore",
    "tokyo": "Asia/Tokyo",
    "japan": "Asia/Tokyo",
    "jst": "Asia/Tokyo",
    "seoul": "Asia/Seoul",
    "kst": "Asia/Seoul",
    "shanghai": "Asia/Shanghai",
    "beijing": "Asia/Shanghai",
    "china": "Asia/Shanghai",
    "hong kong": "Asia/Hong_Kong",
    "sydney": "Australia/Sydney",
    "melbourne": "Australia/Melbourne",
    "aest": "Australia/Sydney",
    "auckland": "Pacific/Auckland",
    "toronto": "America/Toronto",
    "vancouver": "America/Vancouver",
    "sao paulo": "America/Sao_Paulo",
}


def _resolve_tz(name: Optional[str]) -> ZoneInfo | dt.tzinfo:
    if not name or name.strip().lower() in ("local", "system", "here"):
        return dt.datetime.now().astimezone().tzinfo or dt.timezone.utc
    key = name.strip()
    candidates = [key]
    # Handle inputs like "Canada, Toronto" or "Toronto, Canada"
    if "," in key:
        for part in key.split(","):
            s = part.strip()
            if s:
                candidates.append(s)
    for cand in candidates:
        mapped = TIMEZONE_ALIASES.get(cand.lower(), cand)
        for trial in (mapped, mapped.replace(" ", "_")):
            try:
                return ZoneInfo(trial)
            except Exception:
                continue
    raise ValueError(f"Unknown timezone: '{name}'. Use an IANA name or city like 'Asia/Tokyo' or 'Toronto'.")


def _parse_datetime(value: Optional[str], tz: dt.tzinfo) -> dt.datetime:
    if not value or value.strip().lower() in ("now", "today"):
        return dt.datetime.now(tz=tz)
    raw = value.strip()
    # Handle trailing Z
    if raw.endswith("Z") or raw.endswith("z"):
        raw = raw[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(raw)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=tz)
        return parsed
    except ValueError:
        pass
    for fmt in (
        "%Y-%m-%d %H:%M:%S",
        "%Y-%m-%d %H:%M",
        "%Y-%m-%d",
        "%H:%M:%S",
        "%H:%M",
        "%I:%M %p",
        "%I:%M%p",
        "%B %d, %Y",
        "%b %d, %Y",
        "%d %B %Y",
        "%d %b %Y",
    ):
        try:
            parsed = dt.datetime.strptime(raw, fmt)
            if fmt in ("%H:%M:%S", "%H:%M", "%I:%M %p", "%I:%M%p"):
                now = dt.datetime.now(tz=tz)
                parsed = now.replace(hour=parsed.hour, minute=parsed.minute, second=parsed.second, microsecond=0)
            else:
                parsed = parsed.replace(tzinfo=tz)
            return parsed
        except ValueError:
            continue
    raise ValueError(f"Could not parse date/time '{value}'. Use ISO format like '2026-12-25' or '14:30'.")


# ---------------------------------------------------------------------------
# Tool 1-3: Date & Time
# ---------------------------------------------------------------------------

def _fmt_utc_offset(d: dt.datetime) -> str:
    off = d.utcoffset()
    if off is None:
        return "UTC"
    total_min = int(round(off.total_seconds() / 60))
    sign = "+" if total_min >= 0 else "-"
    h, m = divmod(abs(total_min), 60)
    return f"UTC{sign}{h}:{m:02d}"


def _fmt_offset_diff(src: dt.datetime, dst: dt.datetime) -> str:
    s_off = src.utcoffset()
    d_off = dst.utcoffset()
    if s_off is None or d_off is None:
        return "0h"
    diff_min = int(round((d_off - s_off).total_seconds() / 60))
    if diff_min == 0:
        return "same time"
    sign = "+" if diff_min > 0 else "-"
    h, m = divmod(abs(diff_min), 60)
    if h and m:
        return f"{sign}{h}h {m}m"
    return f"{sign}{h}h" if h else f"{sign}{m}m"


def tool_get_current_datetime(args: Dict[str, Any]) -> Dict[str, Any]:
    tz = _resolve_tz(args.get("timezone"))
    now = dt.datetime.now(tz=tz)
    return {
        "readable": now.strftime("%A, %B %d, %Y at %I:%M %p"),
        "timezone": str(now.tzname() or tz),
        "utc_offset": _fmt_utc_offset(now),
        "date": now.strftime("%Y-%m-%d"),
    }


def tool_convert_timezone(args: Dict[str, Any]) -> Dict[str, Any]:
    from_tz = _resolve_tz(args.get("from_timezone"))
    to_tz = _resolve_tz(args.get("to_timezone"))
    src = _parse_datetime(args.get("datetime"), from_tz)
    dst = src.astimezone(to_tz)
    return {
        "source": src.strftime("%A, %b %d, %I:%M %p %Z"),
        "readable": dst.strftime("%A, %B %d, %Y at %I:%M %p %Z"),
        "utc_offset": _fmt_utc_offset(dst),
        "offset_from_source": _fmt_offset_diff(src, dst),
    }


def tool_date_math(args: Dict[str, Any]) -> Dict[str, Any]:
    mode = str(args.get("mode", "diff")).strip().lower()
    tz = _resolve_tz(args.get("timezone"))
    start = _parse_datetime(args.get("start_date"), tz)

    if mode == "add":
        days = float(args.get("days", 0) or 0)
        hours = float(args.get("hours", 0) or 0)
        minutes = float(args.get("minutes", 0) or 0)
        weeks = float(args.get("weeks", 0) or 0)
        target = start + dt.timedelta(days=days, weeks=weeks, hours=hours, minutes=minutes)
        return {
            "start": start.strftime("%A, %Y-%m-%d %H:%M %Z"),
            "result": target.strftime("%A, %B %d, %Y at %I:%M %p %Z"),
            "date": target.strftime("%Y-%m-%d"),
            "weekday": target.strftime("%A"),
            "iso": target.isoformat(timespec="seconds"),
        }

    end = _parse_datetime(args.get("end_date"), tz)
    delta = end - start
    total_seconds = delta.total_seconds()
    sign = -1 if total_seconds < 0 else 1
    abs_sec = abs(int(round(total_seconds)))
    days_part, rem = divmod(abs_sec, 86400)
    hours_part, rem = divmod(rem, 3600)
    mins_part = rem // 60
    return {
        "start": start.strftime("%Y-%m-%d %H:%M"),
        "end": end.strftime("%Y-%m-%d %H:%M"),
        "total_days": round(total_seconds / 86400.0, 2),
        "total_hours": round(total_seconds / 3600.0, 2),
        "breakdown": f"{'-' if sign < 0 else ''}{days_part} days, {hours_part} hours, {mins_part} minutes",
    }


# ---------------------------------------------------------------------------
# Tool 4: Safe AST Math Evaluator
# ---------------------------------------------------------------------------

_ALLOWED_BINOPS: Dict[type[ast.operator], Callable[[float, float], float]] = {
    ast.Add: operator.add,
    ast.Sub: operator.sub,
    ast.Mult: operator.mul,
    ast.Div: operator.truediv,
    ast.FloorDiv: operator.floordiv,
    ast.Mod: operator.mod,
    ast.Pow: operator.pow,
}

_ALLOWED_UNARYOPS: Dict[type[ast.unaryop], Callable[[float], float]] = {
    ast.UAdd: operator.pos,
    ast.USub: operator.neg,
}

_ALLOWED_FUNCS: Dict[str, Callable[..., Any]] = {
    "abs": abs,
    "round": round,
    "min": min,
    "max": max,
    "sqrt": math.sqrt,
    "sin": math.sin,
    "cos": math.cos,
    "tan": math.tan,
    "asin": math.asin,
    "acos": math.acos,
    "atan": math.atan,
    "log": math.log,
    "log10": math.log10,
    "log2": math.log2,
    "exp": math.exp,
    "ceil": math.ceil,
    "floor": math.floor,
    "pow": math.pow,
    "radians": math.radians,
    "degrees": math.degrees,
    "factorial": math.factorial,
}

_ALLOWED_CONSTS: Dict[str, float] = {
    "pi": math.pi,
    "e": math.e,
    "tau": math.tau,
}


def _eval_node(node: ast.AST) -> Any:
    if isinstance(node, ast.Expression):
        return _eval_node(node.body)
    if isinstance(node, ast.Constant) and isinstance(node.value, (int, float)):
        return node.value
    if isinstance(node, ast.Name) and node.id in _ALLOWED_CONSTS:
        return _ALLOWED_CONSTS[node.id]
    if isinstance(node, ast.UnaryOp) and type(node.op) in _ALLOWED_UNARYOPS:
        return _ALLOWED_UNARYOPS[type(node.op)](_eval_node(node.operand))
    if isinstance(node, ast.BinOp) and type(node.op) in _ALLOWED_BINOPS:
        left = _eval_node(node.left)
        right = _eval_node(node.right)
        if isinstance(node.op, ast.Pow) and abs(right) > 1000:
            raise ValueError("Exponent too large.")
        return _ALLOWED_BINOPS[type(node.op)](left, right)
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id in _ALLOWED_FUNCS:
        if node.keywords:
            raise ValueError("Keyword arguments are not supported.")
        fn = _ALLOWED_FUNCS[node.func.id]
        args = [_eval_node(a) for a in node.args]
        if node.func.id == "factorial" and (len(args) != 1 or args[0] > 170 or args[0] < 0):
            raise ValueError("Factorial input must be between 0 and 170.")
        return fn(*args)
    raise ValueError(f"Unsupported expression element: {type(node).__name__}")


def _normalize_math_expr(raw: str) -> str:
    expr = raw.strip()
    expr = expr.replace("×", "*").replace("÷", "/").replace("−", "-").replace("^", "**")
    expr = expr.replace(",", "")
    # Handle "X% of Y" -> "(X / 100) * Y"
    expr = re.sub(r"(\d+(?:\.\d+)?)\s*%\s*of\s*(\d+(?:\.\d+)?)", r"((\1/100)*\2)", expr, flags=re.IGNORECASE)
    # Handle standalone "X%" -> "(X/100)"
    expr = re.sub(r"(\d+(?:\.\d+)?)\s*%", r"(\1/100)", expr)
    return expr


def tool_calculate(args: Dict[str, Any]) -> Dict[str, Any]:
    raw = str(args.get("expression", "")).strip()
    if not raw:
        raise ValueError("Missing 'expression'.")
    normalized = _normalize_math_expr(raw)
    tree = ast.parse(normalized, mode="eval")
    result = _eval_node(tree)
    if isinstance(result, float):
        if math.isfinite(result) and abs(result - round(result)) < 1e-12:
            formatted = str(int(round(result)))
        else:
            formatted = f"{result:.10g}"
    else:
        formatted = str(result)
    return {"expression": raw, "result": formatted}


# ---------------------------------------------------------------------------
# Tool 5: Unit Conversion
# ---------------------------------------------------------------------------

_LINEAR_UNITS: Dict[str, tuple[str, float]] = {
    # Length -> meters
    "m": ("length", 1.0), "meter": ("length", 1.0), "meters": ("length", 1.0),
    "km": ("length", 1000.0), "kilometer": ("length", 1000.0), "kilometers": ("length", 1000.0),
    "cm": ("length", 0.01), "centimeter": ("length", 0.01), "centimeters": ("length", 0.01),
    "mm": ("length", 0.001), "millimeter": ("length", 0.001), "millimeters": ("length", 0.001),
    "mi": ("length", 1609.344), "mile": ("length", 1609.344), "miles": ("length", 1609.344),
    "yd": ("length", 0.9144), "yard": ("length", 0.9144), "yards": ("length", 0.9144),
    "ft": ("length", 0.3048), "foot": ("length", 0.3048), "feet": ("length", 0.3048),
    "in": ("length", 0.0254), "inch": ("length", 0.0254), "inches": ("length", 0.0254),
    # Weight/Mass -> kilograms
    "kg": ("mass", 1.0), "kilogram": ("mass", 1.0), "kilograms": ("mass", 1.0),
    "g": ("mass", 0.001), "gram": ("mass", 0.001), "grams": ("mass", 0.001),
    "mg": ("mass", 1e-6), "milligram": ("mass", 1e-6), "milligrams": ("mass", 1e-6),
    "lb": ("mass", 0.45359237), "lbs": ("mass", 0.45359237), "pound": ("mass", 0.45359237), "pounds": ("mass", 0.45359237),
    "oz": ("mass", 0.028349523125), "ounce": ("mass", 0.028349523125), "ounces": ("mass", 0.028349523125),
    "t": ("mass", 1000.0), "tonne": ("mass", 1000.0), "tonnes": ("mass", 1000.0),
    # Volume -> liters
    "l": ("volume", 1.0), "liter": ("volume", 1.0), "liters": ("volume", 1.0), "litre": ("volume", 1.0), "litres": ("volume", 1.0),
    "ml": ("volume", 0.001), "milliliter": ("volume", 0.001), "milliliters": ("volume", 0.001),
    "gal": ("volume", 3.785411784), "gallon": ("volume", 3.785411784), "gallons": ("volume", 3.785411784),
    "qt": ("volume", 0.946352946), "quart": ("volume", 0.946352946), "quarts": ("volume", 0.946352946),
    "cup": ("volume", 0.2365882365), "cups": ("volume", 0.2365882365),
    "floz": ("volume", 0.0295735296), "tbsp": ("volume", 0.0147867648), "tsp": ("volume", 0.0049289216),
    # Speed -> m/s
    "m/s": ("speed", 1.0), "mps": ("speed", 1.0),
    "km/h": ("speed", 1.0 / 3.6), "kmh": ("speed", 1.0 / 3.6), "kph": ("speed", 1.0 / 3.6),
    "mph": ("speed", 0.44704),
    "knot": ("speed", 0.514444), "knots": ("speed", 0.514444),
    # Time -> seconds
    "s": ("time", 1.0), "sec": ("time", 1.0), "second": ("time", 1.0), "seconds": ("time", 1.0),
    "min": ("time", 60.0), "minute": ("time", 60.0), "minutes": ("time", 60.0),
    "h": ("time", 3600.0), "hr": ("time", 3600.0), "hour": ("time", 3600.0), "hours": ("time", 3600.0),
    "day": ("time", 86400.0), "days": ("time", 86400.0),
    "week": ("time", 604800.0), "weeks": ("time", 604800.0),
    # Data (binary 1024) -> bytes
    "b": ("data", 1.0), "byte": ("data", 1.0), "bytes": ("data", 1.0),
    "kb": ("data", 1024.0), "mb": ("data", 1024.0 ** 2), "gb": ("data", 1024.0 ** 3), "tb": ("data", 1024.0 ** 4),
}

_TEMP_ALIASES: Dict[str, str] = {
    "c": "c", "celsius": "c", "°c": "c",
    "f": "f", "fahrenheit": "f", "°f": "f",
    "k": "k", "kelvin": "k",
}


def tool_convert_units(args: Dict[str, Any]) -> Dict[str, Any]:
    val = float(args["value"])
    u_from = str(args["from_unit"]).strip().lower()
    u_to = str(args["to_unit"]).strip().lower()

    if u_from in _TEMP_ALIASES and u_to in _TEMP_ALIASES:
        f_t, t_t = _TEMP_ALIASES[u_from], _TEMP_ALIASES[u_to]
        # Convert to Celsius
        if f_t == "c":
            c = val
        elif f_t == "f":
            c = (val - 32.0) * (5.0 / 9.0)
        else:
            c = val - 273.15
        # Convert from Celsius
        if t_t == "c":
            res = c
        elif t_t == "f":
            res = c * (9.0 / 5.0) + 32.0
        else:
            res = c + 273.15
        return {"value": val, "from_unit": u_from, "to_unit": u_to, "result": round(res, 4)}

    if u_from not in _LINEAR_UNITS or u_to not in _LINEAR_UNITS:
        raise ValueError(f"Unsupported unit conversion: '{u_from}' to '{u_to}'.")
    cat_a, factor_a = _LINEAR_UNITS[u_from]
    cat_b, factor_b = _LINEAR_UNITS[u_to]
    if cat_a != cat_b:
        raise ValueError(f"Cannot convert {u_from} ({cat_a}) to {u_to} ({cat_b}).")
    res = (val * factor_a) / factor_b
    return {"value": val, "from_unit": u_from, "to_unit": u_to, "result": round(res, 6)}


# ---------------------------------------------------------------------------
# Tool 6-8: Background Timers (native macOS notification when done)
# ---------------------------------------------------------------------------

class _TimerStore:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._timers: Dict[str, Dict[str, Any]] = {}

    def _notify(self, label: str) -> None:
        safe = label.replace("\\", "\\\\").replace('"', '\\"')
        try:
            subprocess.run(
                [
                    "osascript",
                    "-e",
                    f'display notification "{safe} finished" with title "Freefall Timer" sound name "Glass"',
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
            )
        except Exception:
            pass

    def start(self, seconds: float, label: str) -> Dict[str, Any]:
        if seconds <= 0 or seconds > 86400 * 7:
            raise ValueError("Timer duration must be between 1 second and 7 days.")
        tid = uuid.uuid4().hex[:6]
        ends_at = time.time() + seconds
        clean_label = label.strip() or f"{_fmt_duration(seconds)} timer"

        def _on_fire() -> None:
            with self._lock:
                if tid not in self._timers:
                    return
                self._timers.pop(tid, None)
            self._notify(clean_label)

        timer = threading.Timer(seconds, _on_fire)
        timer.daemon = True
        with self._lock:
            self._timers[tid] = {
                "id": tid,
                "label": clean_label,
                "duration_seconds": seconds,
                "ends_at": ends_at,
                "timer": timer,
            }
        timer.start()
        return {
            "id": tid,
            "label": clean_label,
            "duration": _fmt_duration(seconds),
            "ends_at": dt.datetime.fromtimestamp(ends_at).strftime("%I:%M:%S %p"),
        }

    def list_all(self) -> List[Dict[str, Any]]:
        now = time.time()
        out: List[Dict[str, Any]] = []
        with self._lock:
            for tid, info in list(self._timers.items()):
                rem = info["ends_at"] - now
                if rem <= 0:
                    self._timers.pop(tid, None)
                    continue
                out.append(
                    {
                        "id": tid,
                        "label": info["label"],
                        "remaining": _fmt_duration(rem),
                        "remaining_seconds": int(round(rem)),
                    }
                )
        return sorted(out, key=lambda x: x["remaining_seconds"])

    def cancel(self, target: str) -> Dict[str, Any]:
        q = target.strip().lower()
        cancelled: List[str] = []
        with self._lock:
            for tid, info in list(self._timers.items()):
                if q == "all" or tid.lower() == q or q in info["label"].lower():
                    info["timer"].cancel()
                    cancelled.append(info["label"])
                    self._timers.pop(tid, None)
        return {"cancelled": cancelled, "count": len(cancelled)}


def _fmt_duration(seconds: float) -> str:
    s = max(0, int(round(seconds)))
    h, rem = divmod(s, 3600)
    m, sec = divmod(rem, 60)
    parts = []
    if h:
        parts.append(f"{h}h")
    if m:
        parts.append(f"{m}m")
    if sec or not parts:
        parts.append(f"{sec}s")
    return " ".join(parts)


_timer_store = _TimerStore()


def tool_set_timer(args: Dict[str, Any]) -> Dict[str, Any]:
    seconds = float(args.get("duration_seconds", 0) or 0)
    label = str(args.get("label", "") or "")
    return _timer_store.start(seconds=seconds, label=label)


def tool_list_timers(args: Dict[str, Any]) -> Dict[str, Any]:
    timers = _timer_store.list_all()
    return {"count": len(timers), "timers": timers}


def tool_cancel_timer(args: Dict[str, Any]) -> Dict[str, Any]:
    target = str(args.get("target", "all") or "all")
    return _timer_store.cancel(target)


# ---------------------------------------------------------------------------
# Tool 9-10: Clipboard (macOS pbpaste / pbcopy)
# ---------------------------------------------------------------------------

def tool_read_clipboard(args: Dict[str, Any]) -> Dict[str, Any]:
    proc = subprocess.run(["pbpaste"], capture_output=True, text=True, timeout=3)
    text = proc.stdout or ""
    truncated = len(text) > 2000
    if truncated:
        text = text[:2000]
    return {"text": text, "length": len(proc.stdout or ""), "truncated": truncated}


def tool_write_clipboard(args: Dict[str, Any]) -> Dict[str, Any]:
    text = str(args.get("text", ""))
    subprocess.run(["pbcopy"], input=text, text=True, timeout=3, check=True)
    return {"ok": True, "length": len(text)}


# ---------------------------------------------------------------------------
# Tool 11-12: Mac System Info
# ---------------------------------------------------------------------------

def tool_get_battery_status(args: Dict[str, Any]) -> Dict[str, Any]:
    proc = subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True, timeout=3)
    raw = (proc.stdout or "").strip()
    pct_match = re.search(r"(\d+)%", raw)
    rem_match = re.search(r"(\d+:\d+)\s+remaining", raw)
    state = "unknown"
    low = raw.lower()
    if "discharging" in low:
        state = "discharging"
    elif "charging" in low and "not charging" not in low:
        state = "charging"
    elif "charged" in low:
        state = "charged"
    elif "ac power" in low and not pct_match:
        state = "ac_power_no_battery"
    return {
        "percent": int(pct_match.group(1)) if pct_match else None,
        "state": state,
        "time_remaining": rem_match.group(1) if rem_match else None,
        "power_source": "AC" if "ac power" in low else "Battery",
    }


def tool_get_system_info(args: Dict[str, Any]) -> Dict[str, Any]:
    disk = shutil.disk_usage(os.path.expanduser("~"))
    info: Dict[str, Any] = {
        "macos_version": platform.mac_ver()[0] or platform.platform(),
        "architecture": platform.machine(),
        "disk_free_gb": round(disk.free / (1024 ** 3), 1),
        "disk_total_gb": round(disk.total / (1024 ** 3), 1),
    }
    try:
        load1, _, _ = os.getloadavg()
        info["cpu_load_1m"] = round(load1, 2)
    except OSError:
        pass
    try:
        mem_proc = subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True, timeout=2)
        if mem_proc.returncode == 0 and mem_proc.stdout.strip().isdigit():
            info["memory_total_gb"] = round(int(mem_proc.stdout.strip()) / (1024 ** 3), 1)
    except Exception:
        pass
    try:
        brand = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True, timeout=2)
        if brand.returncode == 0 and brand.stdout.strip():
            info["chip"] = brand.stdout.strip()
    except Exception:
        pass
    # Detect the real Wi-Fi interface and link state via ipconfig/ifconfig instead of
    # `networksetup -getairportnetwork`, which falsely reports "not associated" on modern macOS
    # when Location Services permission isn't granted.
    wifi_iface = "en0"
    try:
        ports = subprocess.run(["networksetup", "-listallhardwareports"], capture_output=True, text=True, timeout=2)
        if ports.returncode == 0:
            m = re.search(r"Hardware Port:\s*(?:Wi-Fi|AirPort)\s*\nDevice:\s*(\S+)", ports.stdout, re.IGNORECASE)
            if m:
                wifi_iface = m.group(1).strip()
    except Exception:
        pass

    wifi_connected = False
    wifi_ssid: Optional[str] = None
    wifi_redacted = False
    try:
        summ = subprocess.run(["ipconfig", "getsummary", wifi_iface], capture_output=True, text=True, timeout=2)
        if summ.returncode == 0:
            out = summ.stdout
            if re.search(r"LinkStatusActive\s*:\s*TRUE", out, re.IGNORECASE):
                wifi_connected = True
            m_ssid = re.search(r"^\s*SSID\s*:\s*(.+)$", out, re.MULTILINE)
            if m_ssid:
                val = m_ssid.group(1).strip()
                if val.lower() == "<redacted>":
                    wifi_redacted = True
                elif val:
                    wifi_ssid = val
                    wifi_connected = True
    except Exception:
        pass

    if not wifi_connected:
        try:
            ifc = subprocess.run(["ifconfig", wifi_iface], capture_output=True, text=True, timeout=2)
            if ifc.returncode == 0:
                if "status: active" in ifc.stdout and re.search(r"\binet\s+\d+\.\d+\.\d+\.\d+", ifc.stdout):
                    wifi_connected = True
        except Exception:
            pass

    info["wifi_connected"] = wifi_connected
    if wifi_connected:
        if wifi_ssid:
            info["wifi"] = wifi_ssid
        else:
            info["wifi_status"] = "Connected"
            info["wifi_note"] = (
                "Connected to Wi-Fi (network name hidden by macOS privacy)."
                if wifi_redacted
                else "Connected to Wi-Fi."
            )
    else:
        info["wifi_status"] = "Disconnected"
    return info


# ---------------------------------------------------------------------------
# Tool Registry (MCP Schema)
# ---------------------------------------------------------------------------

TOOLS: List[Dict[str, Any]] = [
    {
        "name": "get_current_datetime",
        "description": "Current date, time, weekday, timezone (default: local).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "timezone": {"type": "string", "description": "City/IANA/alias, e.g. 'Tokyo', 'Toronto', 'IST', 'UTC'."}
            },
        },
        "handler": tool_get_current_datetime,
    },
    {
        "name": "convert_timezone",
        "description": "Convert time between timezones with exact offset diff. Omit datetime/from_timezone for current local time.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "to_timezone": {"type": "string", "description": "Target city/IANA/alias."},
                "datetime": {"type": "string", "description": "Only if not 'now'."},
                "from_timezone": {"type": "string", "description": "Only if not local."},
            },
            "required": ["to_timezone"],
        },
        "handler": tool_convert_timezone,
    },
    {
        "name": "date_math",
        "description": "Date difference ('diff') or add/subtract ('add').",
        "inputSchema": {
            "type": "object",
            "properties": {
                "mode": {"type": "string", "enum": ["diff", "add"]},
                "start_date": {"type": "string"},
                "end_date": {"type": "string"},
                "days": {"type": "number"},
                "weeks": {"type": "number"},
                "hours": {"type": "number"},
                "minutes": {"type": "number"},
                "timezone": {"type": "string"},
            },
            "required": ["mode"],
        },
        "handler": tool_date_math,
    },
    {
        "name": "calculate",
        "description": "Evaluate math (e.g. '15% of 240', 'sqrt(144)').",
        "inputSchema": {
            "type": "object",
            "properties": {"expression": {"type": "string"}},
            "required": ["expression"],
        },
        "handler": tool_calculate,
    },
    {
        "name": "convert_units",
        "description": "Convert length, mass, temp (C/F/K), volume, speed, time, data.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "value": {"type": "number"},
                "from_unit": {"type": "string"},
                "to_unit": {"type": "string"},
            },
            "required": ["value", "from_unit", "to_unit"],
        },
        "handler": tool_convert_units,
    },
    {
        "name": "set_timer",
        "description": "Start macOS countdown timer with notification.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "duration_seconds": {"type": "number"},
                "label": {"type": "string"},
            },
            "required": ["duration_seconds"],
        },
        "handler": tool_set_timer,
    },
    {
        "name": "list_timers",
        "description": "List running timers.",
        "inputSchema": {"type": "object", "properties": {}},
        "handler": tool_list_timers,
    },
    {
        "name": "cancel_timer",
        "description": "Cancel timer by id, label, or 'all'.",
        "inputSchema": {
            "type": "object",
            "properties": {"target": {"type": "string"}},
            "required": ["target"],
        },
        "handler": tool_cancel_timer,
    },
    {
        "name": "read_clipboard",
        "description": "Read Mac clipboard text.",
        "inputSchema": {"type": "object", "properties": {}},
        "handler": tool_read_clipboard,
    },
    {
        "name": "write_clipboard",
        "description": "Copy text to Mac clipboard.",
        "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"],
        },
        "handler": tool_write_clipboard,
    },
    {
        "name": "get_battery_status",
        "description": "Mac battery %, charging state, time remaining.",
        "inputSchema": {"type": "object", "properties": {}},
        "handler": tool_get_battery_status,
    },
    {
        "name": "get_system_info",
        "description": "Mac chip, RAM, macOS, CPU load, free disk, Wi-Fi.",
        "inputSchema": {"type": "object", "properties": {}},
        "handler": tool_get_system_info,
    },
]

TOOL_MAP: Dict[str, Dict[str, Any]] = {t["name"]: t for t in TOOLS}


# ---------------------------------------------------------------------------
# JSON-RPC 2.0 Stdio Server Loop
# ---------------------------------------------------------------------------

_write_lock = threading.Lock()


def _send(payload: Dict[str, Any]) -> None:
    line = json.dumps(payload, ensure_ascii=False)
    with _write_lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def _handle_request(req: Dict[str, Any]) -> None:
    method = req.get("method", "")
    req_id = req.get("id")
    params = req.get("params") or {}

    # Notifications have no id and expect no response.
    if req_id is None:
        return

    if method == "initialize":
        _send(
            {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": PROTOCOL_VERSION,
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
                },
            }
        )
        return

    if method == "ping":
        _send({"jsonrpc": "2.0", "id": req_id, "result": {}})
        return

    if method == "tools/list":
        listed = [
            {
                "name": t["name"],
                "description": t["description"],
                "inputSchema": t["inputSchema"],
            }
            for t in TOOLS
        ]
        _send({"jsonrpc": "2.0", "id": req_id, "result": {"tools": listed}})
        return

    if method == "tools/call":
        name = params.get("name", "")
        arguments = params.get("arguments") or {}
        tool = TOOL_MAP.get(name)
        if tool is None:
            _send(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32602, "message": f"Unknown tool: {name}"},
                }
            )
            return
        try:
            result_obj = tool["handler"](arguments)
            text = json.dumps(result_obj, ensure_ascii=False)
            _send(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": text}],
                        "isError": False,
                    },
                }
            )
        except Exception as exc:
            _send(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "content": [{"type": "text", "text": f"Error: {exc}"}],
                        "isError": True,
                    },
                }
            )
        return

    _send(
        {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        }
    )


def main() -> None:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(req, dict):
            _handle_request(req)


if __name__ == "__main__":
    main()
