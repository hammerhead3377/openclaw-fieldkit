"""Tests for the Waiting Room. Run: uv run pytest -q"""

import importlib
import os
import sys

import pytest
from fastapi.testclient import TestClient

TOKEN  = "t" * 40
SECRET = "s" * 40


def load_main(monkeypatch, token=TOKEN, secret=SECRET):
    monkeypatch.setenv("SPRING_TOKEN", token)
    monkeypatch.setenv("JWT_SECRET", secret)
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    monkeypatch.delenv("GROQ_API_KEY", raising=False)
    monkeypatch.chdir(os.path.dirname(__file__))
    for name in ("main", "router"):
        sys.modules.pop(name, None)
    return importlib.import_module("main")


@pytest.fixture
def main(monkeypatch):
    return load_main(monkeypatch)


@pytest.fixture
def client(main):
    return TestClient(main.app)


def auth(client, token=TOKEN, model="*"):
    return client.post("/auth", headers={
        "X-Spring-Token": token, "X-AI-Model": model, "X-Node-ID": "test-node"})


# --- refuses to start with unsafe secrets ---------------------------------

@pytest.mark.parametrize("token,secret", [
    ("", SECRET),
    (TOKEN, ""),
    (TOKEN, "change-me"),
    ("your-secret-token-here", SECRET),
    ("short", SECRET),
    (TOKEN, TOKEN),
])
def test_refuses_unsafe_secrets(monkeypatch, token, secret):
    with pytest.raises(SystemExit):
        load_main(monkeypatch, token, secret)


def test_binds_localhost_by_default(main):
    assert main.HOST == "127.0.0.1"


# --- auth -----------------------------------------------------------------

def test_auth_ok(client):
    r = auth(client)
    assert r.status_code == 200
    assert r.json()["jwt"]


def test_auth_wrong_token(client):
    assert auth(client, token="x" * 40).status_code == 401


def test_auth_unknown_model(client):
    assert auth(client, model="gpt-9").status_code == 403


def test_chat_needs_pass(client):
    assert client.post("/chat", json={"prompt": "hi"}).status_code == 401


def test_forged_pass_rejected(client):
    import jwt as pyjwt
    forged = pyjwt.encode({"sub": "x", "exp": 9999999999}, "change-me", algorithm="HS256")
    r = client.post("/chat", json={"prompt": "hi"},
                    headers={"Authorization": f"Bearer {forged}"})
    assert r.status_code == 401


# --- chat -----------------------------------------------------------------

def bearer(client):
    return {"Authorization": f"Bearer {auth(client).json()['jwt']}"}


def test_chat_passes_history(client, main, monkeypatch):
    seen = {}

    async def fake_route(prompt, system, history):
        seen.update(prompt=prompt, history=history)
        return {"response": "ok", "model_used": "ollama", "model_type": "local_free"}

    monkeypatch.setattr(main.model_router, "route", fake_route)
    r = client.post("/chat", headers=bearer(client), json={
        "prompt": "and now?",
        "messages": [{"role": "user", "content": "hello"},
                     {"role": "assistant", "content": "hi Thomas"}],
    })
    assert r.status_code == 200
    assert r.json()["response"] == "ok"
    assert seen["prompt"] == "and now?"
    assert [t["role"] for t in seen["history"]] == ["user", "assistant"]


def test_chat_history_capped(client, main, monkeypatch):
    seen = {}

    async def fake_route(prompt, system, history):
        seen["n"] = len(history)
        return {"response": "ok", "model_used": "ollama", "model_type": "local_free"}

    monkeypatch.setattr(main.model_router, "route", fake_route)
    turns = [{"role": "user", "content": f"m{i}"} for i in range(50)]
    client.post("/chat", headers=bearer(client), json={"prompt": "x", "messages": turns})
    assert seen["n"] == main.MAX_HISTORY_TURNS


@pytest.mark.parametrize("body,code", [
    ({}, 400),
    ({"prompt": "x", "messages": "nope"}, 400),
    ({"prompt": "x", "messages": [{"role": "system", "content": "x"}]}, 400),
    ({"prompt": "x" * 40000}, 413),
])
def test_chat_bad_bodies(client, body, code):
    assert client.post("/chat", headers=bearer(client), json=body).status_code == code


def test_chat_all_models_down(client, main, monkeypatch):
    async def fail(prompt, system, history):
        raise RuntimeError("All models failed: []")

    monkeypatch.setattr(main.model_router, "route", fail)
    r = client.post("/chat", headers=bearer(client), json={"prompt": "x"})
    assert r.status_code == 503


def test_router_free_by_default(main):
    enabled = [m["id"] for m in main.model_router.MODEL_CHAIN if m["enabled"]]
    assert enabled == ["ollama"]


def test_health_public(client):
    assert client.get("/health").json()["status"] == "online"
