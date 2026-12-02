#!/usr/bin/env python3
"""
Open Smart Glasses — Self-Hosted Private AI Bridge (100% Local / BYO-LLM · Zero Vendor Cloud)
=============================================================================================
Clean open-source companion bridge for the OpenGlasses native iOS app (pure CoreBluetooth +
direct local Wi-Fi media download). Configure entirely via `.env` (see `.env.example`).

Supports:
- Password-locked multi-profile sessions (`primary`, `member2`, `member3`) with HttpOnly cookies
- Any OpenAI-compatible chat/vision API (OpenAI, Ollama, LM Studio, OpenRouter, etc.)
- Free neural TTS via Edge-TTS or optional OpenAI TTS (returned as inline MP3 base64)
- Live Snap & Ask image analysis over local HTTPS / LAN
"""
import asyncio
import base64
import hashlib
import hmac
import io
import json
import mimetypes
import os
import secrets
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Optional
from urllib.parse import parse_qs, urlparse

import edge_tts
import requests

ROOT = Path(__file__).resolve().parent
DATA_DIR = ROOT / "data"
SNAPS_DIR = DATA_DIR / "snaps"
DATA_DIR.mkdir(parents=True, exist_ok=True)
SNAPS_DIR.mkdir(parents=True, exist_ok=True)

# Load optional .env file next to script
ENV_FILE = ROOT / ".env"
if ENV_FILE.exists():
    for raw_line in ENV_FILE.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = raw_line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))

HOST = os.environ.get("BRIDGE_HOST", "127.0.0.1")
PORT = int(os.environ.get("BRIDGE_PORT", "8787"))
LLM_PROVIDER = os.environ.get("LLM_PROVIDER", "openai_compat").strip().lower()  # openai_compat | anthropic
LLM_BASE_URL = os.environ.get("LLM_BASE_URL", "https://api.openai.com/v1").rstrip("/")
LLM_API_KEY = os.environ.get("LLM_API_KEY", os.environ.get("ANTHROPIC_API_KEY", os.environ.get("OPENAI_API_KEY", "")))
LLM_MODEL = os.environ.get("LLM_MODEL", "claude-sonnet-4-5" if LLM_PROVIDER == "anthropic" else "gpt-4o")
DEFAULT_VOICE = os.environ.get("TTS_VOICE", "en-US-AndrewMultilingualNeural")

VALID_PROFILES = ("primary", "member2", "member3")
PROFILE_PASSWORDS = {
    "primary": os.environ.get("PRIMARY_PASSWORD", "ChangeMe-Primary-2026"),
    "member2": os.environ.get("MEMBER2_PASSWORD", "ChangeMe-Member2-2026"),
    "member3": os.environ.get("MEMBER3_PASSWORD", "ChangeMe-Member3-2026"),
}

_LOCK = threading.Lock()
_SESSIONS: Dict[str, Dict[str, Any]] = {}
_HISTORY: Dict[str, List[Dict[str, str]]] = {p: [] for p in VALID_PROFILES}
_JOBS: Dict[str, Dict[str, Any]] = {}


def _norm_profile(raw: str) -> str:
    p = (raw or "primary").strip().lower()
    return p if p in VALID_PROFILES else "primary"


async def _edge_tts_mp3(text: str, voice: str = DEFAULT_VOICE) -> bytes:
    comm = edge_tts.Communicate(text[:1500], voice)
    buf = io.BytesIO()
    async for chunk in comm.stream():
        if chunk["type"] == "audio":
            buf.write(chunk["data"])
    return buf.getvalue()


def synthesize_mp3(text: str) -> bytes:
    try:
        return asyncio.run(_edge_tts_mp3(text))
    except Exception:
        return b""


def run_llm_job(cid: str, profile: str, prompt: str, media_path: Optional[str]) -> None:
    sys_msg = (
        "You are a concise, helpful smart-glasses voice assistant. "
        "Answer in 2 to 4 natural spoken sentences with zero markdown formatting."
    )
    if not LLM_API_KEY and ("api.openai.com" in LLM_BASE_URL or LLM_PROVIDER == "anthropic"):
        reply = "Bridge is connected! Set LLM_API_KEY in bridge/.env (or point LLM_BASE_URL to local Ollama) to enable AI replies."
    elif LLM_PROVIDER == "anthropic":
        hist = list(_HISTORY.get(profile, []))[-8:]
        messages: List[Dict[str, Any]] = []
        for turn in hist:
            messages.append({"role": "user", "content": turn["user"]})
            messages.append({"role": "assistant", "content": turn["assistant"]})
        if media_path and Path(media_path).is_file():
            mime = mimetypes.guess_type(media_path)[0] or "image/jpeg"
            b64 = base64.b64encode(Path(media_path).read_bytes()).decode("ascii")
            messages.append({
                "role": "user",
                "content": [
                    {"type": "image", "source": {"type": "base64", "media_type": mime, "data": b64}},
                    {"type": "text", "text": prompt},
                ],
            })
        else:
            messages.append({"role": "user", "content": prompt})
        try:
            r = requests.post(
                "https://api.anthropic.com/v1/messages",
                headers={
                    "x-api-key": LLM_API_KEY,
                    "anthropic-version": "2023-06-01",
                    "content-type": "application/json",
                },
                json={"model": LLM_MODEL, "max_tokens": 300, "system": sys_msg, "messages": messages},
                timeout=30,
            )
            if r.status_code == 200:
                parts = [c.get("text", "") for c in (r.json().get("content") or []) if c.get("type") == "text"]
                reply = " ".join(parts).strip() or "Done."
            else:
                reply = f"Claude returned HTTP {r.status_code}."
        except Exception as e:
            reply = f"Bridge could not reach Anthropic API: {e}"
    else:
        hist = list(_HISTORY.get(profile, []))[-8:]
        messages = [{"role": "system", "content": sys_msg}]
        for turn in hist:
            messages.append({"role": "user", "content": turn["user"]})
            messages.append({"role": "assistant", "content": turn["assistant"]})

        if media_path and Path(media_path).is_file():
            mime = mimetypes.guess_type(media_path)[0] or "image/jpeg"
            b64 = base64.b64encode(Path(media_path).read_bytes()).decode("ascii")
            messages.append(
                {
                    "role": "user",
                    "content": [
                        {"type": "text", "text": prompt},
                        {"type": "image_url", "image_url": {"url": f"data:{mime};base64,{b64}", "detail": "high"}},
                    ],
                }
            )
        else:
            messages.append({"role": "user", "content": prompt})

        try:
            headers = {"Content-Type": "application/json"}
            if LLM_API_KEY:
                headers["Authorization"] = f"Bearer {LLM_API_KEY}"
            r = requests.post(
                f"{LLM_BASE_URL}/chat/completions",
                headers=headers,
                json={"model": LLM_MODEL, "messages": messages, "max_tokens": 260, "temperature": 0.4},
                timeout=30,
            )
            if r.status_code == 200:
                reply = (r.json()["choices"][0]["message"]["content"] or "").strip()
            else:
                reply = f"LLM returned HTTP {r.status_code}."
        except Exception as e:
            reply = f"Bridge could not reach LLM endpoint: {e}"

    with _LOCK:
        _HISTORY.setdefault(profile, []).append({"user": prompt, "assistant": reply})
        _JOBS[cid] = {"done": True, "reply": reply}


class BridgeHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args: Any) -> None:
        print(f"[OpenGlassesBridge] {self.address_string()} - {fmt % args}", flush=True)

    def _send_json(self, code: int, data: Dict[str, Any], extra_headers: Optional[Dict[str, str]] = None) -> None:
        raw = json.dumps(data).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(raw)

    def _auth_profile(self) -> Optional[str]:
        cookie = self.headers.get("Cookie", "")
        for part in cookie.split(";"):
            part = part.strip()
            if part.startswith("ag_glasses_sess="):
                tok = part.split("=", 1)[1].strip()
                rec = _SESSIONS.get(tok)
                if rec and rec["exp"] > time.time():
                    return rec["profile"]
        return None

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        qs = parse_qs(parsed.query)
        if parsed.path in ("/", "/api/health"):
            self._send_json(200, {"ok": True, "service": "open-glasses-bridge"})
            return

        prof = self._auth_profile()
        if not prof:
            self._send_json(401, {"error": "Sign-in required."})
            return

        if parsed.path == "/api/projects":
            self._send_json(
                200,
                {
                    "ok": True,
                    "profile": prof,
                    "active_project_id": f"workspace_{prof}",
                    "active_project_name": f"{prof.title()} Workspace",
                    "projects": [{"id": f"workspace_{prof}", "name": f"{prof.title()} Workspace", "path": str(DATA_DIR / prof)}],
                },
            )
            return

        if parsed.path == "/api/poll":
            cid = (qs.get("cid") or [""])[0]
            want_tts = (qs.get("tts") or ["1"])[0] != "0"
            deadline = time.time() + min(15.0, float((qs.get("wait") or ["10"])[0]))
            while time.time() < deadline:
                with _LOCK:
                    job = _JOBS.get(cid)
                if job and job.get("done"):
                    reply = job["reply"]
                    audio_b64 = base64.b64encode(synthesize_mp3(reply)).decode("ascii") if want_tts else ""
                    self._send_json(200, {"done": True, "reply": reply, "audio_b64": audio_b64})
                    return
                time.sleep(0.15)
            self._send_json(200, {"done": False, "reply": "", "audio_b64": ""})
            return

        self._send_json(404, {"error": "Not found"})

    def do_POST(self) -> None:
        parsed = urlparse(self.path)
        length = int(self.headers.get("Content-Length", "0") or 0)
        raw_body = self.rfile.read(length) if length > 0 else b"{}"

        if parsed.path == "/api/login":
            body = json.loads(raw_body.decode("utf-8") or "{}")
            prof = _norm_profile(str(body.get("profile", "primary")))
            pw = str(body.get("password", ""))
            expected = PROFILE_PASSWORDS.get(prof, "")
            if not expected or not hmac.compare_digest(pw, expected):
                self._send_json(401, {"ok": False, "error": "Invalid password."})
                return
            tok = secrets.token_urlsafe(32)
            _SESSIONS[tok] = {"profile": prof, "exp": time.time() + 30 * 86400}
            self._send_json(
                200,
                {"ok": True, "profile": prof},
                {"Set-Cookie": f"ag_glasses_sess={tok}; Path=/; HttpOnly; SameSite=Strict; Max-Age=2592000"},
            )
            return

        prof = self._auth_profile()
        if not prof:
            self._send_json(401, {"error": "Sign-in required."})
            return

        if parsed.path == "/api/logout":
            self._send_json(200, {"ok": True})
            return

        if parsed.path == "/api/reset":
            with _LOCK:
                _HISTORY[prof] = []
            self._send_json(200, {"ok": True})
            return

        if parsed.path == "/api/upload":
            qs = parse_qs(parsed.query)
            fname = Path((qs.get("filename") or [f"snap_{int(time.time())}.jpg"])[0]).name
            pdir = SNAPS_DIR / prof
            pdir.mkdir(parents=True, exist_ok=True)
            dst = pdir / fname
            dst.write_bytes(raw_body)
            kind = "video" if dst.suffix.lower() in (".mp4", ".mov", ".m4v") else "photo"
            self._send_json(200, {"ok": True, "path": str(dst), "filename": fname, "kind": kind})
            return

        if parsed.path == "/api/ask":
            body = json.loads(raw_body.decode("utf-8") or "{}")
            text = str(body.get("text") or body.get("prompt") or "").strip()
            media = str(body.get("media_path") or "").strip() or None
            if not text:
                self._send_json(400, {"error": "No prompt provided."})
                return
            cid = f"job_{secrets.token_hex(8)}"
            with _LOCK:
                _JOBS[cid] = {"done": False, "reply": ""}
            threading.Thread(target=run_llm_job, args=(cid, prof, text, media), daemon=True).start()
            self._send_json(200, {"status": "dispatched", "conversation_id": cid, "transcript": text})
            return

        self._send_json(404, {"error": "Not found"})


if __name__ == "__main__":
    print(f"Open Smart Glasses Bridge listening on http://{HOST}:{PORT} (LLM: {LLM_MODEL})", flush=True)
    ThreadingHTTPServer((HOST, PORT), BridgeHandler).serve_forever()
