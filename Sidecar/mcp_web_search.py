#!/usr/bin/env python3
"""
Freefall Built-in MCP Server (Web Search & Live News)

A standard Model Context Protocol (MCP) server speaking newline-delimited
JSON-RPC 2.0 over stdio. Provides 3 zero-API-key live web tools:
  - web_search: Search the live web (ddgs primary, DDG IA + Wikipedia fallback)
  - get_news: Fetch today's live headlines (Google News RSS primary, ddgs fallback)
  - fetch_webpage: Read main text from a public http/https URL (SSRF-guarded)
"""

from __future__ import annotations

import html
import ipaddress
import json
import re
import socket
import sys
import threading
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from typing import Any, Callable, Dict, List, Optional
from urllib.parse import urlparse

import requests

SERVER_NAME = "freefall-web-search"
SERVER_VERSION = "1.0.0"
PROTOCOL_VERSION = "2024-11-05"

HTTP_HEADERS = {
    "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
    "Accept-Language": "en-US,en;q=0.9",
}

REGION_LOCALE: Dict[str, tuple[str, str, str]] = {
    "in": ("en-IN", "IN", "IN:en"),
    "india": ("en-IN", "IN", "IN:en"),
    "us": ("en-US", "US", "US:en"),
    "usa": ("en-US", "US", "US:en"),
    "uk": ("en-GB", "GB", "GB:en"),
    "gb": ("en-GB", "GB", "GB:en"),
    "ca": ("en-CA", "CA", "CA:en"),
    "canada": ("en-CA", "CA", "CA:en"),
    "au": ("en-AU", "AU", "AU:en"),
    "australia": ("en-AU", "AU", "AU:en"),
    "global": ("en-US", "US", "US:en"),
    "world": ("en-US", "US", "US:en"),
}


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _clamp_int(val: Any, default: int, lo: int, hi: int) -> int:
    try:
        n = int(val)
    except (TypeError, ValueError):
        return default
    return max(lo, min(hi, n))


def _clean_text(raw: str, max_len: int = 240) -> str:
    txt = html.unescape(re.sub(r"<[^>]+>", " ", str(raw or "")))
    txt = re.sub(r"\s+", " ", txt).strip()
    if len(txt) > max_len:
        txt = txt[: max_len - 1].rstrip() + "…"
    return txt


def _is_safe_public_url(url: str) -> tuple[bool, str]:
    parsed = urlparse(url.strip())
    if parsed.scheme not in ("http", "https"):
        return False, "Only http and https URLs are allowed."
    host = (parsed.hostname or "").strip().lower()
    if not host:
        return False, "URL is missing a hostname."
    if host in ("localhost", "localhost.localdomain") or host.endswith(".local"):
        return False, "Localhost URLs are blocked."
    try:
        infos = socket.getaddrinfo(host, None)
    except socket.gaierror as exc:
        return False, f"Could not resolve host: {exc}"
    for info in infos:
        ip_str = info[4][0]
        try:
            ip = ipaddress.ip_address(ip_str)
        except ValueError:
            continue
        if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_multicast or ip.is_reserved or ip.is_unspecified:
            return False, "Private or loopback addresses are blocked."
    return True, ""


class _TextExtractor(HTMLParser):
    _SKIP_TAGS = {"script", "style", "noscript", "svg", "nav", "footer", "header", "aside"}

    def __init__(self) -> None:
        super().__init__()
        self._skip_depth = 0
        self._chunks: List[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, Optional[str]]]) -> None:
        if tag.lower() in self._SKIP_TAGS:
            self._skip_depth += 1

    def handle_endtag(self, tag: str) -> None:
        if tag.lower() in self._SKIP_TAGS and self._skip_depth > 0:
            self._skip_depth -= 1

    def handle_data(self, data: str) -> None:
        if self._skip_depth == 0:
            s = data.strip()
            if s:
                self._chunks.append(s)

    def get_text(self) -> str:
        return re.sub(r"\s+", " ", " ".join(self._chunks)).strip()


# ---------------------------------------------------------------------------
# Tool Handlers
# ---------------------------------------------------------------------------

def handle_web_search(args: Dict[str, Any]) -> Dict[str, Any]:
    query = str(args.get("query") or "").strip()
    if not query:
        raise ValueError("Missing required parameter 'query'.")
    max_results = _clamp_int(args.get("max_results"), default=5, lo=1, hi=8)

    # Primary: ddgs multi-backend meta search (zero API keys)
    try:
        from ddgs import DDGS

        raw_results = list(DDGS(timeout=6).text(query, max_results=max_results))
        results = [
            {
                "title": _clean_text(r.get("title", ""), 140),
                "snippet": _clean_text(r.get("body", ""), 240),
                "url": str(r.get("href") or ""),
            }
            for r in raw_results
            if r.get("title") or r.get("body")
        ]
        if results:
            return {"query": query, "provider": "ddgs", "results": results}
    except Exception:
        pass

    # Fallback 1: DuckDuckGo Instant Answer JSON API
    results: List[Dict[str, str]] = []
    try:
        r = requests.get(
            "https://api.duckduckgo.com/",
            params={"q": query, "format": "json", "no_html": 1, "skip_disambig": 1},
            headers=HTTP_HEADERS,
            timeout=5,
        )
        if r.status_code == 200:
            data = r.json()
            abstract = _clean_text(data.get("AbstractText", ""), 320)
            if abstract:
                results.append(
                    {
                        "title": _clean_text(data.get("Heading", query), 120),
                        "snippet": abstract,
                        "url": str(data.get("AbstractURL") or ""),
                    }
                )
            for item in data.get("RelatedTopics") or []:
                if len(results) >= max_results:
                    break
                if isinstance(item, dict) and item.get("Text"):
                    results.append(
                        {
                            "title": _clean_text(item["Text"].split(" - ")[0], 100),
                            "snippet": _clean_text(item["Text"], 220),
                            "url": str(item.get("FirstURL") or ""),
                        }
                    )
    except Exception:
        pass

    # Fallback 2: Wikipedia Search API
    if len(results) < max_results:
        try:
            r = requests.get(
                "https://en.wikipedia.org/w/api.php",
                params={
                    "action": "query",
                    "list": "search",
                    "srsearch": query,
                    "format": "json",
                    "srlimit": max(1, max_results - len(results)),
                },
                headers={"User-Agent": "FreefallVoiceAssistant/1.0 (local macOS app)"},
                timeout=5,
            )
            if r.status_code == 200:
                for it in r.json().get("query", {}).get("search", []):
                    title = str(it.get("title") or "").strip()
                    slug = title.replace(" ", "_")
                    results.append(
                        {
                            "title": title,
                            "snippet": _clean_text(it.get("snippet", ""), 220),
                            "url": f"https://en.wikipedia.org/wiki/{slug}" if slug else "",
                        }
                    )
        except Exception:
            pass

    if not results:
        return {"query": query, "provider": "none", "results": [], "note": "No search results found."}
    return {"query": query, "provider": "fallback", "results": results[:max_results]}


def handle_get_news(args: Dict[str, Any]) -> Dict[str, Any]:
    topic = str(args.get("topic") or "").strip()
    region_key = str(args.get("region") or "world").strip().lower()
    max_results = _clamp_int(args.get("max_results"), default=5, lo=1, hi=8)
    hl, gl, ceid = REGION_LOCALE.get(region_key, ("en-US", "US", "US:en"))

    # Primary: Google News RSS (fast, live, no API key)
    try:
        if topic and topic.lower() not in ("top", "headlines", "today", "latest", "world"):
            url = "https://news.google.com/rss/search"
            params = {"q": topic, "hl": hl, "gl": gl, "ceid": ceid}
        else:
            url = "https://news.google.com/rss"
            params = {"hl": hl, "gl": gl, "ceid": ceid}
        resp = requests.get(url, params=params, headers=HTTP_HEADERS, timeout=6)
        if resp.status_code == 200:
            root = ET.fromstring(resp.content)
            articles: List[Dict[str, str]] = []
            for item in root.findall(".//item")[:max_results]:
                raw_title = (item.findtext("title") or "").strip()
                source_el = item.find("source")
                source = (source_el.text or "").strip() if source_el is not None else ""
                if source and raw_title.endswith(f" - {source}"):
                    raw_title = raw_title[: -(len(source) + 3)].strip()
                articles.append(
                    {
                        "title": _clean_text(raw_title, 180),
                        "source": source,
                        "published": (item.findtext("pubDate") or "").strip(),
                        "url": (item.findtext("link") or "").strip(),
                    }
                )
            if articles:
                return {
                    "topic": topic or "top headlines",
                    "region": gl,
                    "provider": "google_news_rss",
                    "articles": articles,
                }
    except Exception:
        pass

    # Fallback: ddgs news
    try:
        from ddgs import DDGS

        q = topic or (f"latest news {region_key}" if region_key not in ("world", "global") else "world news today")
        raw = list(DDGS(timeout=6).news(q, max_results=max_results))
        articles = [
            {
                "title": _clean_text(a.get("title", ""), 180),
                "source": str(a.get("source") or ""),
                "published": str(a.get("date") or ""),
                "url": str(a.get("url") or ""),
            }
            for a in raw
            if a.get("title")
        ]
        if articles:
            return {
                "topic": topic or "top headlines",
                "region": gl,
                "provider": "ddgs_news",
                "articles": articles,
            }
    except Exception:
        pass

    return {
        "topic": topic or "top headlines",
        "region": gl,
        "provider": "none",
        "articles": [],
        "note": "Could not fetch live news right now.",
    }


def handle_fetch_webpage(args: Dict[str, Any]) -> Dict[str, Any]:
    url = str(args.get("url") or "").strip()
    if not url:
        raise ValueError("Missing required parameter 'url'.")
    max_chars = _clamp_int(args.get("max_chars"), default=2500, lo=400, hi=8000)

    safe, reason = _is_safe_public_url(url)
    if not safe:
        raise ValueError(reason)

    resp = requests.get(url, headers=HTTP_HEADERS, timeout=7, allow_redirects=True)
    if resp.status_code >= 400:
        raise RuntimeError(f"HTTP {resp.status_code} fetching URL.")

    # Re-validate final URL after redirects
    safe_final, reason_final = _is_safe_public_url(resp.url)
    if not safe_final:
        raise ValueError(reason_final)

    ctype = (resp.headers.get("Content-Type") or "").lower()
    if "html" in ctype or "<html" in resp.text[:400].lower():
        parser = _TextExtractor()
        parser.feed(resp.text)
        body = parser.get_text()
    else:
        body = re.sub(r"\s+", " ", resp.text).strip()

    if len(body) > max_chars:
        body = body[: max_chars - 1].rstrip() + "…"
    return {"url": resp.url, "chars": len(body), "text": body}


# ---------------------------------------------------------------------------
# Tool Registry
# ---------------------------------------------------------------------------

TOOLS: List[Dict[str, Any]] = [
    {
        "name": "web_search",
        "description": (
            "Search the live web for current facts, recent releases, prices, weather, "
            "sports scores, events, or anything uncertain. Returns concise titles, snippets, and URLs."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "Short, focused search query."},
                "max_results": {
                    "type": "integer",
                    "description": "Number of results to return (1-8, default 5).",
                },
            },
            "required": ["query"],
        },
        "handler": handle_web_search,
    },
    {
        "name": "get_news",
        "description": (
            "Fetch today's live news headlines or news about a specific topic or country. "
            "Use this whenever the user asks for latest news, breaking news, or what happened today."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "topic": {
                    "type": "string",
                    "description": "Optional topic or keyword (e.g. 'India', 'AI', 'cricket'). Leave empty for top headlines.",
                },
                "region": {
                    "type": "string",
                    "description": "Optional country/region code: 'in', 'us', 'uk', 'ca', 'au', or 'world'.",
                },
                "max_results": {
                    "type": "integer",
                    "description": "Number of headlines to return (1-8, default 5).",
                },
            },
        },
        "handler": handle_get_news,
    },
    {
        "name": "fetch_webpage",
        "description": (
            "Read the main readable text content of a specific public http/https webpage URL "
            "returned by web_search or provided by the user."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "url": {"type": "string", "description": "Public http or https URL to fetch."},
                "max_chars": {
                    "type": "integer",
                    "description": "Maximum text characters to return (400-8000, default 2500).",
                },
            },
            "required": ["url"],
        },
        "handler": handle_fetch_webpage,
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
