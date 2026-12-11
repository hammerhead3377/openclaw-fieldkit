"""
main.py — Lighthouse Waiting Room
Endpoints:
  POST /auth    — validate header, issue short-lived pass (JWT)
  POST /chat    — validate pass, route to best AI model
  GET  /memory  — return MEMORY.md bootstrap (pass required)
  GET  /health  — model endpoint status (no auth)

Refinements (2026-12):
  - Binds to 127.0.0.1 by default. Reach it over Tailscale with
    `tailscale serve`, never on the open local network.
  - Refuses to start when SPRING_TOKEN or JWT_SECRET is missing, short,
    or still a placeholder value.
  - Constant-time password comparison.
  - /chat accepts optional prior conversation turns ("messages").
  - Keeps the August 2026 Jetson edits: /memory is tiered (none, card,
    orient, full) from Patricia's memory share, with depth set by the
    caller's model.
"""

import hmac
import os
import pathlib
import time
from datetime import datetime, timedelta, timezone

import jwt
from dotenv import load_dotenv
from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import PlainTextResponse

load_dotenv()

import router as model_router  # noqa: E402  (after load_dotenv on purpose)

SPRING_TOKEN = os.getenv("SPRING_TOKEN", "")
JWT_SECRET   = os.getenv("JWT_SECRET", "")
JWT_TTL_MIN  = int(os.getenv("JWT_TTL_MINUTES", "15"))
HOST         = os.getenv("WAITING_ROOM_HOST", "127.0.0.1")
PORT         = int(os.getenv("WAITING_ROOM_PORT", "8443"))
MEMORY_DIR   = pathlib.Path(os.getenv("MEMORY_DIR", "/mnt/patricia-memory/memory"))

# Prior turns accepted per /chat call, and the size cap on all text in one call.
MAX_HISTORY_TURNS = int(os.getenv("MAX_HISTORY_TURNS", "20"))
MAX_REQUEST_CHARS = int(os.getenv("MAX_REQUEST_CHARS", "32000"))

PLACEHOLDERS = {
    "", "change-me", "change-me-to-something-strong",
    "your-secret-token-here",
}
MIN_SECRET_LEN = 32

VALID_MODELS = {
    "claude-sonnet-4-6", "claude-haiku-4-5",
    "llama3-local", "groq-llama3", "*",
    "bonsai-27b-q1", "deepseek-r1:8b",
}

# Bootstrap tiers, smallest first. Depth is DERIVED from the caller's model
# (carried in the JWT) rather than asked for — a model that cannot hold the
# full file must never be handed it by default.
# File names come from .env so they stay off the public repository.
def _tier_file(env_name: str, default: str) -> pathlib.Path | None:
    name = os.getenv(env_name, default).strip()
    return MEMORY_DIR / name if name else None

MEMORY_TIERS = {
    "none":   None,                                                  #      0 tok
    "card":   _tier_file("MEMORY_CARD_FILE", "MEMORY-CARD.md"),      #   ~560 tok
    "orient": _tier_file("MEMORY_ORIENT_FILE", ""),                  #  ~3.0k tok
    "full":   _tier_file("MEMORY_FULL_FILE", "MEMORY.md"),           # ~16.1k tok
}

# model -> default depth.
# "*" stays "full" on purpose: memory-fetch.sh authenticates as "*" and its
# --save flag writes the response back over MEMORY.md. Shrinking the wildcard
# would let --save overwrite canonical memory with a summary of itself.
MODEL_DEPTH = {
    "bonsai-27b-q1":     "card",
    "deepseek-r1:8b":    "card",
    "llama3-local":      "card",
    "groq-llama3":       "orient",
    "claude-haiku-4-5":  "full",
    "claude-sonnet-4-6": "full",
    "*":                 "full",
}
# Unknown / hand-picked models get the smallest useful bootstrap. Force-feeding
# a manually selected model the whole Patricia stack is what this prevents.
DEFAULT_DEPTH = "card"


def config_problems(token: str, secret: str) -> list[str]:
    """Every reason the secrets are unsafe to run with. Empty list = OK."""
    problems = []
    for name, value in (("SPRING_TOKEN", token), ("JWT_SECRET", secret)):
        if value in PLACEHOLDERS:
            problems.append(f"{name} is missing or still a placeholder")
        elif len(value) < MIN_SECRET_LEN:
            problems.append(f"{name} is shorter than {MIN_SECRET_LEN} characters")
    if token and token == secret:
        problems.append("SPRING_TOKEN and JWT_SECRET must be different")
    return problems


_problems = config_problems(SPRING_TOKEN, JWT_SECRET)
if _problems:
    raise SystemExit(
        "Waiting Room will not start: " + "; ".join(_problems)
        + ". Generate values with: openssl rand -hex 32"
    )

app = FastAPI(title="Lighthouse Waiting Room", version="0.2.0")


def _validate_header(request: Request) -> dict:
    token   = request.headers.get("X-Spring-Token", "")
    model   = request.headers.get("X-AI-Model", "")
    node_id = request.headers.get("X-Node-ID", "unknown")
    if not hmac.compare_digest(token.encode(), SPRING_TOKEN.encode()):
        raise HTTPException(401, "Invalid token")
    if model not in VALID_MODELS:
        raise HTTPException(403, f"Model '{model}' not authorized")
    return {"model": model, "node_id": node_id}


def _issue_jwt(model: str, node_id: str) -> str:
    payload = {
        "sub":   node_id,
        "model": model,
        "iat":   int(time.time()),
        "exp":   datetime.now(timezone.utc) + timedelta(minutes=JWT_TTL_MIN),
    }
    return jwt.encode(payload, JWT_SECRET, algorithm="HS256")


def _require_jwt(request: Request) -> dict:
    auth = request.headers.get("Authorization", "")
    if not auth.startswith("Bearer "):
        raise HTTPException(401, "Bearer JWT required")
    try:
        return jwt.decode(auth.removeprefix("Bearer "), JWT_SECRET, algorithms=["HS256"])
    except jwt.ExpiredSignatureError:
        raise HTTPException(401, "JWT expired — re-auth at /auth")
    except jwt.InvalidTokenError:
        raise HTTPException(401, "Invalid JWT")


def _clean_history(raw) -> list[dict]:
    """Prior turns: list of {role: user|assistant, content: str}. Keeps the newest."""
    if raw is None:
        return []
    if not isinstance(raw, list):
        raise HTTPException(400, "messages must be a list")
    turns = []
    for item in raw:
        if not isinstance(item, dict):
            raise HTTPException(400, "each message must be an object")
        role, content = item.get("role"), item.get("content")
        if role not in ("user", "assistant") or not isinstance(content, str):
            raise HTTPException(400, "each message needs role user|assistant and text content")
        if content.strip():
            turns.append({"role": role, "content": content})
    return turns[-MAX_HISTORY_TURNS:]


@app.post("/auth")
async def authenticate(request: Request):
    """Present X-Spring-Token + X-AI-Model + X-Node-ID. Returns short-lived JWT."""
    identity = _validate_header(request)
    token    = _issue_jwt(identity["model"], identity["node_id"])
    return {
        "jwt":        token,
        "ttl_min":    JWT_TTL_MIN,
        "node_id":    identity["node_id"],
        "model":      identity["model"],
        "issued_at":  datetime.now(timezone.utc).isoformat(),
    }


@app.post("/chat")
async def chat(request: Request, identity: dict = Depends(_require_jwt)):
    """Send prompt. Routes to best available model.
    Body: {prompt, system?, messages?: [{role, content}, ...]}"""
    try:
        body = await request.json()
    except Exception:
        raise HTTPException(400, "body must be JSON")
    if not isinstance(body, dict):
        raise HTTPException(400, "body must be a JSON object")
    prompt = str(body.get("prompt", "")).strip()
    if not prompt:
        raise HTTPException(400, "prompt required")
    system  = str(body.get("system", "You are Patricia, a sovereign AI agent."))
    history = _clean_history(body.get("messages"))
    total = len(prompt) + len(system) + sum(len(t["content"]) for t in history)
    if total > MAX_REQUEST_CHARS:
        raise HTTPException(413, f"request text over {MAX_REQUEST_CHARS} characters")
    try:
        result = await model_router.route(prompt, system, history)
    except RuntimeError as e:
        raise HTTPException(503, str(e))
    return {
        **result,
        "node_id":   identity.get("sub"),
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }


@app.get("/memory")
async def memory(depth: str | None = None, identity: dict = Depends(_require_jwt)):
    """Bootstrap layer, sized to the caller.

    Depth comes from the JWT model unless explicitly overridden with ?depth=.
    Tiers: none | card | orient | full
    Response carries X-Memory-Depth / X-Memory-Tokens so the caller can see
    what it was charged before it spends the rest of its window.
    """
    model  = identity.get("model", "")
    chosen = depth or MODEL_DEPTH.get(model, DEFAULT_DEPTH)

    if chosen not in MEMORY_TIERS:
        raise HTTPException(400, f"unknown depth '{chosen}' — use one of: "
                                 f"{', '.join(MEMORY_TIERS)}")

    if chosen == "none":                  # depth=none — deliberately empty
        return PlainTextResponse("", media_type="text/markdown", headers={
            "X-Memory-Depth": "none", "X-Memory-Tokens": "0",
            "X-Memory-Model": model or "unknown",
        })

    path = MEMORY_TIERS[chosen]
    if path is None:
        raise HTTPException(404, f"'{chosen}' tier file not configured in .env")
    if not path.exists():
        raise HTTPException(404, f"{path.name} not found")

    text = path.read_text()
    return PlainTextResponse(text, media_type="text/markdown", headers={
        "X-Memory-Depth":  chosen,
        "X-Memory-Model":  model or "unknown",
        "X-Memory-Tokens": str(len(text) // 4),
    })


@app.get("/health")
async def health():
    """Public. Reports which model endpoints are reachable."""
    return {
        "status":      "online",
        "models":      await model_router.health_check(),
        "jwt_ttl_min": JWT_TTL_MIN,
        "timestamp":   datetime.now(timezone.utc).isoformat(),
    }


if __name__ == "__main__":
    import uvicorn
    uvicorn.run("main:app", host=HOST, port=PORT, reload=False)
