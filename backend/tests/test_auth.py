"""Focused unit tests for Supabase Auth JWT verification and auth dependencies.

All tests mock JWKS responses and use ephemeral ES256 key pairs (no live Supabase calls).
"""
import asyncio
from datetime import datetime, timedelta, timezone
import json
from unittest import mock
from uuid import uuid4

from cryptography.hazmat.primitives.asymmetric import ec
from fastapi import Depends, FastAPI
from fastapi.testclient import TestClient
import httpx
import jwt
from jwt.algorithms import ECAlgorithm
import pytest

from app.core.auth import (
    AuthUnavailableError,
    AuthVerificationError,
    AuthenticatedUser,
    SupabaseJWTVerifier,
    get_optional_current_user,
    jwt_verifier,
)
from app.core.config import Settings, settings
from app.main import app

TEST_SUPABASE_URL = "https://test-project.supabase.co"
TEST_ISSUER = f"{TEST_SUPABASE_URL}/auth/v1"
TEST_JWKS_URL = f"{TEST_SUPABASE_URL}/auth/v1/.well-known/jwks.json"
TEST_AUDIENCE = "authenticated"


def _make_es256_keypair(kid: str):
    private_key = ec.generate_private_key(ec.SECP256R1())
    jwk = json.loads(ECAlgorithm.to_jwk(private_key.public_key()))
    jwk.update({"kid": kid, "alg": "ES256", "use": "sig"})
    return private_key, jwk


def _make_token(
    private_key,
    kid: str,
    *,
    sub: str | None = None,
    iss: str = TEST_ISSUER,
    aud: str = TEST_AUDIENCE,
    exp_delta: timedelta = timedelta(minutes=15),
    alg: str = "ES256",
    extra_claims: dict | None = None,
) -> str:
    now = datetime.now(timezone.utc)
    claims: dict = {
        "iss": iss,
        "aud": aud,
        "iat": now,
        "exp": now + exp_delta,
        "role": "authenticated",
        "email": "user@example.com",
    }
    if sub is not None:
        claims["sub"] = sub
    if extra_claims:
        claims.update(extra_claims)
    headers = {"kid": kid} if kid is not None else {}
    return jwt.encode(claims, private_key, algorithm=alg, headers=headers)


class _FakeAsyncClient:
    def __init__(self, handler):
        self._handler = handler

    async def __aenter__(self):
        return self

    async def __aexit__(self, exc_type, exc, tb):
        return False

    async def get(self, url):
        return await self._handler(url)


def _jwks_response(jwks_keys: list[dict], url: str = TEST_JWKS_URL) -> httpx.Response:
    return httpx.Response(
        200,
        json={"keys": jwks_keys},
        request=httpx.Request("GET", url),
    )


@pytest.fixture
def auth_env():
    jwt_verifier.clear_cache()
    with (
        mock.patch.object(settings, "SUPABASE_URL", TEST_SUPABASE_URL),
        mock.patch.object(settings, "SUPABASE_JWT_AUDIENCE", TEST_AUDIENCE),
    ):
        yield
    jwt_verifier.clear_cache()


def test_config_derives_supabase_auth_urls_and_validates_settings():
    cfg = Settings(SUPABASE_URL="https://example.supabase.co/")
    assert cfg.SUPABASE_URL == "https://example.supabase.co"
    assert cfg.supabase_auth_issuer == "https://example.supabase.co/auth/v1"
    assert cfg.supabase_jwks_url == "https://example.supabase.co/auth/v1/.well-known/jwks.json"

    for bad_url in (
        "http://example.supabase.co",
        "https://",
        "https://user:pass@example.supabase.co",
        "https://example.supabase.co?foo=bar",
        "https://example.supabase.co#frag",
    ):
        with pytest.raises(ValueError, match="SUPABASE_URL"):
            Settings(SUPABASE_URL=bad_url)

    with pytest.raises(ValueError, match="SUPABASE_JWT_AUDIENCE"):
        Settings(SUPABASE_JWT_AUDIENCE="  ")
    with pytest.raises(ValueError, match="SUPABASE_JWKS_CACHE_TTL_SECONDS"):
        Settings(SUPABASE_JWKS_CACHE_TTL_SECONDS=0)
    with pytest.raises(ValueError, match="SUPABASE_JWKS_TIMEOUT_SECONDS"):
        Settings(SUPABASE_JWKS_TIMEOUT_SECONDS=0)


def test_auth_me_valid_jwt(auth_env):
    priv, jwk = _make_es256_keypair("kid-1")
    user_id = str(uuid4())
    token = _make_token(
        priv,
        "kid-1",
        sub=user_id,
        extra_claims={"session_id": "secret-session", "app_metadata": {"provider": "email"}},
    )

    async def handler(url):
        assert url == TEST_JWKS_URL
        return _jwks_response([jwk])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        resp = TestClient(app).get(
            "/api/v1/auth/me",
            headers={"Authorization": f"Bearer {token}"},
        )

    assert resp.status_code == 200
    body = resp.json()
    assert body == {
        "user_id": user_id,
        "email": "user@example.com",
        "role": "authenticated",
        "audience": TEST_AUDIENCE,
    }
    assert "session_id" not in body
    assert "app_metadata" not in body
    assert token not in resp.text


def test_auth_me_missing_token_returns_401(auth_env):
    resp = TestClient(app).get("/api/v1/auth/me")
    assert resp.status_code == 401
    assert resp.headers.get("www-authenticate") == "Bearer"


def test_auth_me_invalid_signature_returns_401(auth_env):
    _, jwk = _make_es256_keypair("kid-1")
    wrong_priv, _ = _make_es256_keypair("kid-1")
    token = _make_token(wrong_priv, "kid-1", sub=str(uuid4()))

    async def handler(url):
        return _jwks_response([jwk])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        resp = TestClient(app).get(
            "/api/v1/auth/me",
            headers={"Authorization": f"Bearer {token}"},
        )

    assert resp.status_code == 401


def test_auth_me_expired_token_returns_401(auth_env):
    priv, jwk = _make_es256_keypair("kid-1")
    token = _make_token(priv, "kid-1", sub=str(uuid4()), exp_delta=timedelta(seconds=-60))

    async def handler(url):
        return _jwks_response([jwk])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        resp = TestClient(app).get(
            "/api/v1/auth/me",
            headers={"Authorization": f"Bearer {token}"},
        )

    assert resp.status_code == 401


def test_auth_me_incorrect_issuer_returns_401(auth_env):
    priv, jwk = _make_es256_keypair("kid-1")
    token = _make_token(priv, "kid-1", sub=str(uuid4()), iss="https://evil.example.com/auth/v1")

    async def handler(url):
        return _jwks_response([jwk])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        resp = TestClient(app).get(
            "/api/v1/auth/me",
            headers={"Authorization": f"Bearer {token}"},
        )

    assert resp.status_code == 401


def test_auth_me_incorrect_audience_returns_401(auth_env):
    priv, jwk = _make_es256_keypair("kid-1")
    token = _make_token(priv, "kid-1", sub=str(uuid4()), aud="anon")

    async def handler(url):
        return _jwks_response([jwk])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        resp = TestClient(app).get(
            "/api/v1/auth/me",
            headers={"Authorization": f"Bearer {token}"},
        )

    assert resp.status_code == 401


@pytest.mark.parametrize("bad_sub", [None, "", "not-a-uuid"])
def test_auth_me_missing_or_invalid_subject_returns_401(auth_env, bad_sub):
    priv, jwk = _make_es256_keypair("kid-1")
    token = _make_token(priv, "kid-1", sub=bad_sub)

    async def handler(url):
        return _jwks_response([jwk])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        resp = TestClient(app).get(
            "/api/v1/auth/me",
            headers={"Authorization": f"Bearer {token}"},
        )

    assert resp.status_code == 401


def test_auth_me_disallowed_algorithm_returns_401(auth_env):
    token = jwt.encode(
        {
            "sub": str(uuid4()),
            "iss": TEST_ISSUER,
            "aud": TEST_AUDIENCE,
            "exp": datetime.now(timezone.utc) + timedelta(minutes=15),
        },
        "shared-secret-value-at-least-32-bytes",
        algorithm="HS256",
        headers={"kid": "kid-1"},
    )
    resp = TestClient(app).get(
        "/api/v1/auth/me",
        headers={"Authorization": f"Bearer {token}"},
    )
    assert resp.status_code == 401


def test_auth_me_unknown_signing_key_returns_401(auth_env):
    priv_unknown, _ = _make_es256_keypair("kid-unknown")
    _, jwk_known = _make_es256_keypair("kid-known")
    token = _make_token(priv_unknown, "kid-unknown", sub=str(uuid4()))

    calls = 0

    async def handler(url):
        nonlocal calls
        calls += 1
        return _jwks_response([jwk_known])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        resp = TestClient(app).get(
            "/api/v1/auth/me",
            headers={"Authorization": f"Bearer {token}"},
        )

    assert resp.status_code == 401
    assert calls == 1


def test_auth_me_jwks_network_failure_returns_503_without_leaking(auth_env):
    priv, _ = _make_es256_keypair("kid-1")
    token = _make_token(priv, "kid-1", sub=str(uuid4()))

    async def handler(url):
        raise httpx.ConnectError("secret-internal-host unreachable")

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        resp = TestClient(app).get(
            "/api/v1/auth/me",
            headers={"Authorization": f"Bearer {token}"},
        )

    assert resp.status_code == 503
    assert "secret-internal-host" not in resp.text
    assert token not in resp.text


def test_jwks_caching_avoids_refetch(auth_env):
    verifier = SupabaseJWTVerifier(cache_ttl_seconds=300)
    priv, jwk = _make_es256_keypair("kid-1")
    token = _make_token(priv, "kid-1", sub=str(uuid4()))
    calls = 0

    async def handler(url):
        nonlocal calls
        calls += 1
        return _jwks_response([jwk])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        user1 = asyncio.run(verifier.verify_token(token))
        user2 = asyncio.run(verifier.verify_token(token))

    assert user1.user_id == user2.user_id
    assert calls == 1


def test_jwks_refreshes_on_key_rotation():
    verifier = SupabaseJWTVerifier(cache_ttl_seconds=300, refresh_cooldown_seconds=30)
    priv_old, jwk_old = _make_es256_keypair("kid-old")
    priv_new, jwk_new = _make_es256_keypair("kid-new")
    token_old = _make_token(priv_old, "kid-old", sub=str(uuid4()))
    token_new = _make_token(priv_new, "kid-new", sub=str(uuid4()))
    calls = 0
    now = [100.0]

    async def handler(url):
        nonlocal calls
        calls += 1
        return _jwks_response([jwk_old] if calls == 1 else [jwk_old, jwk_new])

    with (
        mock.patch.object(settings, "SUPABASE_URL", TEST_SUPABASE_URL),
        mock.patch.object(settings, "SUPABASE_JWT_AUDIENCE", TEST_AUDIENCE),
        mock.patch("app.core.auth.time.monotonic", side_effect=lambda: now[0]),
        mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)),
    ):
        asyncio.run(verifier.verify_token(token_old))
        # Within cooldown: unknown kid rejected without refetch
        with pytest.raises(AuthVerificationError):
            asyncio.run(verifier.verify_token(token_new))
        assert calls == 1
        # After cooldown: refreshes and discovers rotated key
        now[0] += 31.0
        user_new = asyncio.run(verifier.verify_token(token_new))

    assert calls == 2
    assert user_new.role == "authenticated"


def test_optional_current_user_no_token_and_invalid_token(auth_env):
    priv, jwk = _make_es256_keypair("kid-1")
    user_id = str(uuid4())
    valid_token = _make_token(priv, "kid-1", sub=user_id)

    test_app = FastAPI()

    @test_app.get("/optional")
    async def optional_route(
        user: AuthenticatedUser | None = Depends(get_optional_current_user),
    ):
        return {"authenticated": user is not None, "user_id": str(user.user_id) if user else None}

    client = TestClient(test_app)

    # No token -> allowed, user is None
    resp_none = client.get("/optional")
    assert resp_none.status_code == 200
    assert resp_none.json() == {"authenticated": False, "user_id": None}

    # Valid token -> authenticated user returned
    async def handler(url):
        return _jwks_response([jwk])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        resp_valid = client.get("/optional", headers={"Authorization": f"Bearer {valid_token}"})
    assert resp_valid.status_code == 200
    assert resp_valid.json() == {"authenticated": True, "user_id": user_id}

    # Invalid / malformed / non-Bearer headers -> 401
    for header_val in ("Bearer not-a-jwt", "Basic dXNlcjpwYXNz", "Bearer ", "Bearer", "malformed"):
        resp_bad = client.get("/optional", headers={"Authorization": header_val})
        assert resp_bad.status_code == 401, f"Expected 401 for {header_val!r}"


@pytest.mark.parametrize("header_val", ["Basic dXNlcjpwYXNz", "Bearer ", "Bearer", "malformed"])
def test_auth_me_malformed_authorization_headers_return_401(auth_env, header_val):
    resp = TestClient(app).get("/api/v1/auth/me", headers={"Authorization": header_val})
    assert resp.status_code == 401
    assert resp.headers.get("www-authenticate") == "Bearer"


def test_auth_me_alg_none_returns_401(auth_env):
    token = jwt.encode(
        {
            "sub": str(uuid4()),
            "iss": TEST_ISSUER,
            "aud": TEST_AUDIENCE,
            "exp": datetime.now(timezone.utc) + timedelta(minutes=15),
        },
        "",
        algorithm="none",
        headers={"kid": "kid-1"},
    )
    resp = TestClient(app).get("/api/v1/auth/me", headers={"Authorization": f"Bearer {token}"})
    assert resp.status_code == 401


@pytest.mark.parametrize("bad_kid", [None, "", "   "])
def test_auth_me_missing_or_empty_kid_returns_401(auth_env, bad_kid):
    priv, _ = _make_es256_keypair("kid-1")
    token = _make_token(priv, bad_kid, sub=str(uuid4()))
    resp = TestClient(app).get("/api/v1/auth/me", headers={"Authorization": f"Bearer {token}"})
    assert resp.status_code == 401


def test_auth_me_unconfigured_supabase_url_returns_503():
    jwt_verifier.clear_cache()
    with mock.patch.object(settings, "SUPABASE_URL", None):
        resp = TestClient(app).get("/api/v1/auth/me", headers={"Authorization": "Bearer dummy"})
    assert resp.status_code == 503


@pytest.mark.parametrize("missing_claim", ["exp", "iss", "aud", "sub"])
def test_auth_me_missing_required_claim_returns_401(auth_env, missing_claim):
    priv, jwk = _make_es256_keypair("kid-1")
    now = datetime.now(timezone.utc)
    claims = {
        "sub": str(uuid4()),
        "iss": TEST_ISSUER,
        "aud": TEST_AUDIENCE,
        "exp": now + timedelta(minutes=15),
    }
    claims.pop(missing_claim)
    token = jwt.encode(claims, priv, algorithm="ES256", headers={"kid": "kid-1"})

    async def handler(url):
        return _jwks_response([jwk])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        resp = TestClient(app).get("/api/v1/auth/me", headers={"Authorization": f"Bearer {token}"})

    assert resp.status_code == 401


def test_auth_me_audience_list_returns_configured_audience(auth_env):
    priv, jwk = _make_es256_keypair("kid-1")
    token = _make_token(priv, "kid-1", sub=str(uuid4()), aud=["other", TEST_AUDIENCE])

    async def handler(url):
        return _jwks_response([jwk])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        resp = TestClient(app).get("/api/v1/auth/me", headers={"Authorization": f"Bearer {token}"})

    assert resp.status_code == 200
    assert resp.json()["audience"] == TEST_AUDIENCE


def test_jwks_ttl_expiration_refreshes_cache(auth_env):
    verifier = SupabaseJWTVerifier(cache_ttl_seconds=60, refresh_cooldown_seconds=30)
    priv, jwk = _make_es256_keypair("kid-1")
    token = _make_token(priv, "kid-1", sub=str(uuid4()))
    calls = 0
    now = [100.0]

    async def handler(url):
        nonlocal calls
        calls += 1
        return _jwks_response([jwk])

    with (
        mock.patch("app.core.auth.time.monotonic", side_effect=lambda: now[0]),
        mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)),
    ):
        asyncio.run(verifier.verify_token(token))
        assert calls == 1
        now[0] += 61.0
        asyncio.run(verifier.verify_token(token))
        assert calls == 2


def test_jwks_invalid_json_and_empty_keys_return_503(auth_env):
    verifier = SupabaseJWTVerifier(cache_ttl_seconds=60)
    priv, _ = _make_es256_keypair("kid-1")
    token = _make_token(priv, "kid-1", sub=str(uuid4()))

    async def bad_json_handler(url):
        return httpx.Response(200, content=b"not-json", request=httpx.Request("GET", url))

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(bad_json_handler)):
        with pytest.raises(AuthUnavailableError):
            asyncio.run(verifier.verify_token(token))

    verifier.clear_cache()

    async def empty_keys_handler(url):
        return _jwks_response([])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(empty_keys_handler)):
        with pytest.raises(AuthUnavailableError):
            asyncio.run(verifier.verify_token(token))


def test_jwks_filters_unsuitable_keys_without_overwriting_valid_kid(auth_env):
    verifier = SupabaseJWTVerifier(cache_ttl_seconds=300)
    priv_valid, jwk_valid = _make_es256_keypair("shared-kid")
    _, jwk_enc = _make_es256_keypair("shared-kid")
    jwk_enc["use"] = "enc"
    _, jwk_wrong_alg = _make_es256_keypair("shared-kid")
    jwk_wrong_alg["alg"] = "RS256"
    token = _make_token(priv_valid, "shared-kid", sub=str(uuid4()))

    async def handler(url):
        return _jwks_response([jwk_valid, jwk_enc, jwk_wrong_alg])

    with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
        user = asyncio.run(verifier.verify_token(token))

    assert user.role == "authenticated"


def test_jwks_concurrent_cache_miss_deduplicates_fetch(auth_env):
    verifier = SupabaseJWTVerifier(cache_ttl_seconds=300, refresh_cooldown_seconds=30)
    priv, jwk = _make_es256_keypair("kid-1")
    token = _make_token(priv, "kid-1", sub=str(uuid4()))
    calls = 0

    async def handler(url):
        nonlocal calls
        calls += 1
        await asyncio.sleep(0.02)
        return _jwks_response([jwk])

    async def run():
        with mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)):
            return await asyncio.gather(*(verifier.verify_token(token) for _ in range(5)))

    users = asyncio.run(run())
    assert len(users) == 5
    assert calls == 1


def test_jwks_unknown_kid_cooldown_blocks_repeated_refetches(auth_env):
    verifier = SupabaseJWTVerifier(cache_ttl_seconds=300, refresh_cooldown_seconds=30)
    _, jwk_known = _make_es256_keypair("kid-known")
    priv_unknown_1, _ = _make_es256_keypair("kid-u1")
    priv_unknown_2, _ = _make_es256_keypair("kid-u2")
    calls = 0
    now = [100.0]

    async def handler(url):
        nonlocal calls
        calls += 1
        return _jwks_response([jwk_known])

    with (
        mock.patch("app.core.auth.time.monotonic", side_effect=lambda: now[0]),
        mock.patch("app.core.auth.httpx.AsyncClient", return_value=_FakeAsyncClient(handler)),
    ):
        for priv, kid in ((priv_unknown_1, "kid-u1"), (priv_unknown_2, "kid-u2")):
            tok = _make_token(priv, kid, sub=str(uuid4()))
            with pytest.raises(AuthVerificationError):
                asyncio.run(verifier.verify_token(tok))
        assert calls == 1

        now[0] += 31.0
        tok_after = _make_token(priv_unknown_2, "kid-u2", sub=str(uuid4()))
        with pytest.raises(AuthVerificationError):
            asyncio.run(verifier.verify_token(tok_after))
        assert calls == 2
