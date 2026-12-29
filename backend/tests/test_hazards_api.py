"""Unit tests for community hazard report creation and geographic retrieval API."""
import asyncio
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient

from app.core.auth import AuthenticatedUser, get_current_user, get_optional_current_user
from app.db.migrate import MIGRATIONS_DIR, apply_migrations, list_migration_files
from app.main import app
from app.schemas.hazards import MAX_DESCRIPTION_LENGTH


class _FakeConn:
    def __init__(self, fetchrow_result=None, fetch_result=None, exc=None):
        self.fetchrow_result = fetchrow_result
        self.fetch_result = fetch_result if fetch_result is not None else []
        self.exc = exc
        self.calls = []

    async def fetchrow(self, query, *args):
        self.calls.append(("fetchrow", query, args))
        if self.exc is not None:
            raise self.exc
        return self.fetchrow_result

    async def fetch(self, query, *args):
        self.calls.append(("fetch", query, args))
        if self.exc is not None:
            raise self.exc
        return self.fetch_result


@asynccontextmanager
async def _fake_acquire(conn):
    yield conn


def _sample_row(**overrides):
    row = {
        "id": uuid4(),
        "hazard_type": "waterlogging",
        "severity": "medium",
        "status": "active",
        "description": "Knee-deep water near Vashi station",
        "latitude": 19.0771,
        "longitude": 72.9986,
        "created_at": datetime(2026, 7, 15, 8, 30, tzinfo=timezone.utc),
        "expires_at": None,
    }
    row.update(overrides)
    return row


@pytest.fixture
def auth_override():
    user = AuthenticatedUser(
        user_id=uuid4(),
        email="reporter@example.com",
        role="authenticated",
        audience="authenticated",
    )

    async def _override():
        return user

    app.dependency_overrides[get_current_user] = _override
    try:
        yield user
    finally:
        app.dependency_overrides.pop(get_current_user, None)


def test_create_hazard_success_uses_authenticated_user(auth_override):
    row = _sample_row()
    conn = _FakeConn(fetchrow_result=row)
    spoofed_user_id = str(uuid4())

    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", True),
        mock.patch("app.api.routes.hazards.db_client._pool", object()),
        mock.patch("app.api.routes.hazards.db_client.acquire", lambda: _fake_acquire(conn)),
    ):
        resp = TestClient(app).post(
            "/api/v1/hazards",
            json={
                "hazard_type": "waterlogging",
                "severity": "medium",
                "latitude": 19.0771,
                "longitude": 72.9986,
                "description": "  Knee-deep water near Vashi station  ",
                "reporter_user_id": spoofed_user_id,
            },
        )

    assert resp.status_code == 201
    body = resp.json()
    assert body["id"] == str(row["id"])
    assert body["hazard_type"] == "waterlogging"
    assert body["severity"] == "medium"
    assert body["status"] == "active"
    assert body["latitude"] == 19.0771
    assert body["longitude"] == 72.9986
    assert body["description"] == "Knee-deep water near Vashi station"
    assert body["created_at"] is not None
    assert "reporter_user_id" not in body

    assert len(conn.calls) == 1
    method, query, args = conn.calls[0]
    assert method == "fetchrow"
    assert "ST_MakePoint($4, $5)" in query
    assert "reporter_user_id" in query
    assert args == (
        "waterlogging",
        "medium",
        "Knee-deep water near Vashi station",
        72.9986,
        19.0771,
        auth_override.user_id,
    )
    assert spoofed_user_id not in str(args)


def test_create_hazard_missing_auth_returns_401():
    resp = TestClient(app).post(
        "/api/v1/hazards",
        json={
            "hazard_type": "waterlogging",
            "severity": "low",
            "latitude": 19.0330,
            "longitude": 73.0297,
        },
    )
    assert resp.status_code == 401
    assert resp.headers.get("www-authenticate") == "Bearer"


@pytest.mark.parametrize(
    "payload",
    [
        # Invalid hazard type
        {"hazard_type": "earthquake", "severity": "high", "latitude": 19.033, "longitude": 73.029},
        # Invalid severity
        {"hazard_type": "waterlogging", "severity": "critical", "latitude": 19.033, "longitude": 73.029},
        # Out-of-range WGS84 coordinates
        {"hazard_type": "waterlogging", "severity": "low", "latitude": 95.0, "longitude": 73.029},
        {"hazard_type": "waterlogging", "severity": "low", "latitude": 19.033, "longitude": 185.0},
        # Outside Navi Mumbai pilot bounds
        {"hazard_type": "waterlogging", "severity": "low", "latitude": 28.6139, "longitude": 77.2090},
        # Description exceeds max length
        {
            "hazard_type": "waterlogging",
            "severity": "low",
            "latitude": 19.033,
            "longitude": 73.029,
            "description": "x" * (MAX_DESCRIPTION_LENGTH + 1),
        },
    ],
)
def test_create_hazard_validation_errors_return_422(auth_override, payload):
    resp = TestClient(app).post("/api/v1/hazards", json=payload)
    assert resp.status_code == 422


def test_create_hazard_database_unavailable_returns_503(auth_override):
    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", False),
        mock.patch("app.api.routes.hazards.db_client._pool", None),
    ):
        resp = TestClient(app).post(
            "/api/v1/hazards",
            json={
                "hazard_type": "flooded_underpass",
                "severity": "high",
                "latitude": 19.0330,
                "longitude": 73.0297,
            },
        )
    assert resp.status_code == 503


def test_list_hazards_geographic_retrieval_and_defaults():
    row = _sample_row()
    conn = _FakeConn(fetch_result=[row])

    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", True),
        mock.patch("app.api.routes.hazards.db_client._pool", object()),
        mock.patch("app.api.routes.hazards.db_client.acquire", lambda: _fake_acquire(conn)),
    ):
        resp = TestClient(app).get(
            "/api/v1/hazards",
            params={"lat": 19.0771, "lon": 72.9986, "radius_m": 2500, "limit": 20},
        )

    assert resp.status_code == 200
    body = resp.json()
    assert body["total"] == 1
    assert len(body["hazards"]) == 1
    item = body["hazards"][0]
    assert item["id"] == str(row["id"])
    assert item["hazard_type"] == "waterlogging"
    assert item["severity"] == "medium"
    assert item["status"] == "active"
    assert item["latitude"] == 19.0771
    assert item["longitude"] == 72.9986
    assert "reporter_user_id" not in item

    method, query, args = conn.calls[0]
    assert method == "fetch"
    assert "ST_DWithin(location, ST_SetSRID(ST_MakePoint($1, $2), 4326)::geography, $3)" in query
    assert "status = $4" in query
    assert "(expires_at IS NULL OR expires_at > NOW())" in query
    assert args == (72.9986, 19.0771, 2500.0, "active", 20)


def test_list_hazards_include_expired_omits_expiry_filter():
    conn = _FakeConn(fetch_result=[])

    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", True),
        mock.patch("app.api.routes.hazards.db_client._pool", object()),
        mock.patch("app.api.routes.hazards.db_client.acquire", lambda: _fake_acquire(conn)),
    ):
        resp = TestClient(app).get(
            "/api/v1/hazards",
            params={"lat": 19.0330, "lon": 73.0297, "include_expired": "true"},
        )

    assert resp.status_code == 200
    assert resp.json() == {"total": 0, "hazards": []}
    _, query, _ = conn.calls[0]
    assert "expires_at > NOW()" not in query


def test_list_hazards_empty_results():
    conn = _FakeConn(fetch_result=[])

    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", True),
        mock.patch("app.api.routes.hazards.db_client._pool", object()),
        mock.patch("app.api.routes.hazards.db_client.acquire", lambda: _fake_acquire(conn)),
    ):
        resp = TestClient(app).get(
            "/api/v1/hazards",
            params={"lat": 19.0330, "lon": 73.0297},
        )

    assert resp.status_code == 200
    assert resp.json() == {"total": 0, "hazards": []}


def test_list_hazards_database_unavailable_returns_503():
    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", False),
        mock.patch("app.api.routes.hazards.db_client._pool", None),
    ):
        resp = TestClient(app).get(
            "/api/v1/hazards",
            params={"lat": 19.0330, "lon": 73.0297},
        )
    assert resp.status_code == 503

    conn = _FakeConn(exc=RuntimeError("connection dropped"))
    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", True),
        mock.patch("app.api.routes.hazards.db_client._pool", object()),
        mock.patch("app.api.routes.hazards.db_client.acquire", lambda: _fake_acquire(conn)),
    ):
        resp = TestClient(app).get(
            "/api/v1/hazards",
            params={"lat": 19.0330, "lon": 73.0297},
        )
    assert resp.status_code == 503


def test_migration_002_adds_reporter_user_id():
    files = [f.name for f in list_migration_files(MIGRATIONS_DIR)]
    assert "002_add_hazard_reporter_user_id.sql" in files
    sql = Path(MIGRATIONS_DIR / "002_add_hazard_reporter_user_id.sql").read_text(encoding="utf-8")
    assert "ADD COLUMN IF NOT EXISTS reporter_user_id UUID" in sql
    assert "idx_hazard_reports_reporter_user_id" in sql


class _FakeTxCtx:
    def __init__(self, conn):
        self._conn = conn

    async def __aenter__(self):
        self._conn.tx_entered += 1
        return self

    async def __aexit__(self, exc_type, exc, tb):
        if exc_type is not None:
            self._conn.tx_rolled_back += 1
        else:
            self._conn.tx_committed += 1
        return False


class _FakeVoteDB:
    """In-memory fake modeling hazard_reports + hazard_votes transactional SQL."""

    def __init__(self, reports=None, exc=None):
        self.reports = dict(reports or {})  # id -> {status, upvotes, downvotes}
        self.votes = {}  # (report_id, voter_user_id) -> int (1 or -1)
        self.exc = exc
        self.executed = []
        self.tx_entered = 0
        self.tx_committed = 0
        self.tx_rolled_back = 0

    def transaction(self):
        return _FakeTxCtx(self)

    async def fetchrow(self, query, *args):
        if self.exc is not None:
            raise self.exc
        if "FROM hazard_reports" in query:
            report = self.reports.get(args[0])
            if report is None:
                return None
            return {"id": args[0], "status": report["status"]}
        if "SELECT vote" in query and "FROM hazard_votes" in query:
            val = self.votes.get((args[0], args[1]))
            return None if val is None else {"vote": val}
        if "COUNT(*)" in query and "FROM hazard_votes" in query:
            report_id = args[0]
            confirms = sum(1 for (rid, _), v in self.votes.items() if rid == report_id and v == 1)
            clears = sum(1 for (rid, _), v in self.votes.items() if rid == report_id and v == -1)
            return {"confirmation_count": confirms, "clearing_count": clears}
        raise AssertionError(f"Unexpected fetchrow query: {query}")

    async def execute(self, query, *args):
        if self.exc is not None:
            raise self.exc
        self.executed.append((query, args))
        if "INSERT INTO hazard_votes" in query:
            key = (args[0], args[1])
            if key in self.votes:
                raise AssertionError("Duplicate vote inserted")
            self.votes[key] = args[2]
        elif "UPDATE hazard_votes" in query:
            self.votes[(args[0], args[1])] = args[2]
        elif "UPDATE hazard_reports" in query:
            report = self.reports[args[0]]
            report["upvotes"] = args[1]
            report["downvotes"] = args[2]
        else:
            raise AssertionError(f"Unexpected execute query: {query}")


def _patch_vote_db(db):
    return (
        mock.patch("app.api.routes.hazards.db_client._is_available", True),
        mock.patch("app.api.routes.hazards.db_client._pool", object()),
        mock.patch("app.api.routes.hazards.db_client.acquire", lambda: _fake_acquire(db)),
    )


def _set_user(user_id):
    user = AuthenticatedUser(
        user_id=user_id,
        email="voter@example.com",
        role="authenticated",
        audience="authenticated",
    )

    async def _override():
        return user

    app.dependency_overrides[get_current_user] = _override
    return user


def test_vote_hazard_confirm_and_clear_and_change_and_repeat():
    report_id = uuid4()
    user_id = uuid4()
    db = _FakeVoteDB(reports={report_id: {"status": "active", "upvotes": 0, "downvotes": 0}})
    _set_user(user_id)
    p1, p2, p3 = _patch_vote_db(db)
    try:
        with p1, p2, p3:
            client = TestClient(app)

            # Confirm vote (ignores spoofed voter_user_id in body)
            r1 = client.post(
                f"/api/v1/hazards/{report_id}/vote",
                json={"vote": "confirm", "voter_user_id": str(uuid4())},
            )
            assert r1.status_code == 200
            assert r1.json() == {
                "report_id": str(report_id),
                "current_user_vote": "confirm",
                "confirmation_count": 1,
                "clearing_count": 0,
                "status": "active",
                "is_owner": None,
            }
            assert db.votes == {(report_id, user_id): 1}
            assert db.reports[report_id]["upvotes"] == 1
            assert db.reports[report_id]["downvotes"] == 0

            # Repeated confirm -> no duplicate insert or update
            executed_before = len(db.executed)
            r_repeat = client.post(f"/api/v1/hazards/{report_id}/vote", json={"vote": "confirm"})
            assert r_repeat.status_code == 200
            assert r_repeat.json()["confirmation_count"] == 1
            assert r_repeat.json()["clearing_count"] == 0
            assert len(db.executed) == executed_before
            assert len(db.votes) == 1

            # Change confirm -> clear
            r2 = client.post(f"/api/v1/hazards/{report_id}/vote", json={"vote": "clear"})
            assert r2.status_code == 200
            assert r2.json() == {
                "report_id": str(report_id),
                "current_user_vote": "clear",
                "confirmation_count": 0,
                "clearing_count": 1,
                "status": "active",
                "is_owner": None,
            }
            assert db.votes == {(report_id, user_id): -1}
            assert db.reports[report_id]["upvotes"] == 0
            assert db.reports[report_id]["downvotes"] == 1

            # Change clear -> confirm
            r3 = client.post(f"/api/v1/hazards/{report_id}/vote", json={"vote": "confirm"})
            assert r3.status_code == 200
            assert r3.json()["confirmation_count"] == 1
            assert r3.json()["clearing_count"] == 0
            assert db.reports[report_id]["upvotes"] == 1
            assert db.reports[report_id]["downvotes"] == 0
            assert db.tx_committed == 4
            assert db.tx_rolled_back == 0
    finally:
        app.dependency_overrides.pop(get_current_user, None)


def test_vote_hazard_counts_consistent_across_users():
    report_id = uuid4()
    u1, u2, u3 = uuid4(), uuid4(), uuid4()
    db = _FakeVoteDB(reports={report_id: {"status": "active", "upvotes": 0, "downvotes": 0}})
    p1, p2, p3 = _patch_vote_db(db)
    try:
        with p1, p2, p3:
            client = TestClient(app)

            _set_user(u1)
            client.post(f"/api/v1/hazards/{report_id}/vote", json={"vote": "confirm"})

            _set_user(u2)
            client.post(f"/api/v1/hazards/{report_id}/vote", json={"vote": "confirm"})

            _set_user(u3)
            r = client.post(f"/api/v1/hazards/{report_id}/vote", json={"vote": "clear"})
            assert r.status_code == 200
            assert r.json()["confirmation_count"] == 2
            assert r.json()["clearing_count"] == 1
            assert db.reports[report_id] == {"status": "active", "upvotes": 2, "downvotes": 1}
            assert len(db.votes) == 3

            _set_user(u2)
            r_flip = client.post(f"/api/v1/hazards/{report_id}/vote", json={"vote": "clear"})
            assert r_flip.status_code == 200
            assert r_flip.json()["confirmation_count"] == 1
            assert r_flip.json()["clearing_count"] == 2
            assert db.reports[report_id] == {"status": "active", "upvotes": 1, "downvotes": 2}
    finally:
        app.dependency_overrides.pop(get_current_user, None)


def test_vote_hazard_missing_auth_returns_401():
    resp = TestClient(app).post(f"/api/v1/hazards/{uuid4()}/vote", json={"vote": "confirm"})
    assert resp.status_code == 401
    assert resp.headers.get("www-authenticate") == "Bearer"


@pytest.mark.parametrize("bad_vote", ["upvote", "downvote", "", None, 1])
def test_vote_hazard_invalid_vote_returns_422(auth_override, bad_vote):
    resp = TestClient(app).post(f"/api/v1/hazards/{uuid4()}/vote", json={"vote": bad_vote})
    assert resp.status_code == 422


def test_vote_hazard_unknown_report_returns_404(auth_override):
    db = _FakeVoteDB(reports={})
    p1, p2, p3 = _patch_vote_db(db)
    with p1, p2, p3:
        resp = TestClient(app).post(f"/api/v1/hazards/{uuid4()}/vote", json={"vote": "confirm"})
    assert resp.status_code == 404
    assert db.tx_rolled_back == 1


@pytest.mark.parametrize("inactive_status", ["resolved", "expired", "dismissed"])
def test_vote_hazard_inactive_report_returns_409(auth_override, inactive_status):
    report_id = uuid4()
    db = _FakeVoteDB(reports={report_id: {"status": inactive_status, "upvotes": 0, "downvotes": 0}})
    p1, p2, p3 = _patch_vote_db(db)
    with p1, p2, p3:
        resp = TestClient(app).post(f"/api/v1/hazards/{report_id}/vote", json={"vote": "confirm"})
    assert resp.status_code == 409
    assert db.tx_rolled_back == 1
    assert db.votes == {}


def test_vote_hazard_database_unavailable_returns_503(auth_override):
    report_id = uuid4()
    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", False),
        mock.patch("app.api.routes.hazards.db_client._pool", None),
    ):
        resp = TestClient(app).post(f"/api/v1/hazards/{report_id}/vote", json={"vote": "confirm"})
    assert resp.status_code == 503

    db = _FakeVoteDB(exc=RuntimeError("connection lost"))
    p1, p2, p3 = _patch_vote_db(db)
    with p1, p2, p3:
        resp = TestClient(app).post(f"/api/v1/hazards/{report_id}/vote", json={"vote": "confirm"})
    assert resp.status_code == 503


def test_migration_003_adds_voter_user_id():
    files = [f.name for f in list_migration_files(MIGRATIONS_DIR)]
    assert "003_add_hazard_voter_user_id.sql" in files
    sql = Path(MIGRATIONS_DIR / "003_add_hazard_voter_user_id.sql").read_text(encoding="utf-8")
    assert "ADD COLUMN IF NOT EXISTS voter_user_id UUID" in sql
    assert "ALTER COLUMN voter_fingerprint DROP NOT NULL" in sql
    assert "idx_hazard_votes_report_voter_user" in sql
    assert "chk_hazard_votes_voter_identity" in sql


class _FakeStatusDB:
    """In-memory transactional fake modeling hazard_reports + hazard_status_history."""

    def __init__(self, reports=None, history=None, exc=None, fail_history_insert=False):
        self.reports = {k: dict(v) for k, v in (reports or {}).items()}
        self.history = [dict(h) for h in (history or [])]
        self.exc = exc
        self.fail_history_insert = fail_history_insert
        self._snapshot = None
        self.tx_entered = 0
        self.tx_committed = 0
        self.tx_rolled_back = 0
        self.last_history_query = None

    def transaction(self):
        return _StatusTxCtx(self)

    async def fetchrow(self, query, *args):
        if self.exc is not None:
            raise self.exc
        if "SELECT id, status, reporter_user_id" in query:
            report = self.reports.get(args[0])
            if report is None:
                return None
            return {
                "id": args[0],
                "status": report["status"],
                "reporter_user_id": report["reporter_user_id"],
            }
        if "SELECT id FROM hazard_reports" in query:
            return {"id": args[0]} if args[0] in self.reports else None
        if "UPDATE hazard_reports" in query:
            report = self.reports[args[0]]
            now = datetime(2026, 7, 15, 10, 0, tzinfo=timezone.utc)
            report["status"] = args[1]
            if args[1] == "resolved":
                report["resolved_at"] = now
            report["updated_at"] = now
            return {"updated_at": now}
        raise AssertionError(f"Unexpected fetchrow query: {query}")

    async def execute(self, query, *args):
        if self.exc is not None:
            raise self.exc
        if "INSERT INTO hazard_status_history" in query:
            if self.fail_history_insert:
                raise RuntimeError("simulated history insert failure")
            self.history.append(
                {
                    "id": uuid4(),
                    "report_id": args[0],
                    "from_status": args[1],
                    "to_status": args[2],
                    "reason": args[3],
                    "changed_by": args[4],
                    "changed_at": args[5],
                }
            )
            return
        raise AssertionError(f"Unexpected execute query: {query}")

    async def fetch(self, query, *args):
        if self.exc is not None:
            raise self.exc
        if "FROM hazard_status_history" in query:
            self.last_history_query = query
            rows = [h for h in self.history if h["report_id"] == args[0]]
            return sorted(rows, key=lambda h: (h["changed_at"], str(h["id"])))
        raise AssertionError(f"Unexpected fetch query: {query}")


class _StatusTxCtx:
    def __init__(self, db):
        self._db = db

    async def __aenter__(self):
        self._db.tx_entered += 1
        self._db._snapshot = (
            {k: dict(v) for k, v in self._db.reports.items()},
            [dict(h) for h in self._db.history],
        )
        return self

    async def __aexit__(self, exc_type, exc, tb):
        if exc_type is not None:
            self._db.reports, self._db.history = self._db._snapshot
            self._db.tx_rolled_back += 1
        else:
            self._db.tx_committed += 1
        self._db._snapshot = None
        return False


def test_owner_resolves_report_and_records_history():
    report_id = uuid4()
    owner_id = uuid4()
    spoofed_actor = str(uuid4())
    db = _FakeStatusDB(
        reports={
            report_id: {
                "status": "active",
                "reporter_user_id": owner_id,
                "resolved_at": None,
                "updated_at": None,
            }
        }
    )
    _set_user(owner_id)
    p1, p2, p3 = _patch_vote_db(db)
    try:
        with p1, p2, p3:
            resp = TestClient(app).patch(
                f"/api/v1/hazards/{report_id}/status",
                json={
                    "status": "resolved",
                    "reason": "  Water receded  ",
                    "changed_by": spoofed_actor,
                    "reporter_user_id": spoofed_actor,
                },
            )
    finally:
        app.dependency_overrides.pop(get_current_user, None)

    assert resp.status_code == 200
    body = resp.json()
    assert body["report_id"] == str(report_id)
    assert body["previous_status"] == "active"
    assert body["status"] == "resolved"
    assert body["updated_at"] is not None
    assert db.reports[report_id]["resolved_at"] is not None
    assert db.tx_committed == 1
    assert len(db.history) == 1
    h = db.history[0]
    assert h["from_status"] == "active"
    assert h["to_status"] == "resolved"
    assert h["reason"] == "Water receded"
    assert h["changed_by"] == owner_id
    assert str(h["changed_by"]) != spoofed_actor


def test_owner_dismisses_report_without_resolved_at():
    report_id = uuid4()
    owner_id = uuid4()
    db = _FakeStatusDB(
        reports={
            report_id: {
                "status": "active",
                "reporter_user_id": owner_id,
                "resolved_at": None,
                "updated_at": None,
            }
        }
    )
    _set_user(owner_id)
    p1, p2, p3 = _patch_vote_db(db)
    try:
        with p1, p2, p3:
            resp = TestClient(app).patch(
                f"/api/v1/hazards/{report_id}/status",
                json={"status": "dismissed", "reason": "Duplicate report"},
            )
    finally:
        app.dependency_overrides.pop(get_current_user, None)

    assert resp.status_code == 200
    assert resp.json()["status"] == "dismissed"
    assert db.reports[report_id]["resolved_at"] is None
    assert len(db.history) == 1
    assert db.history[0]["to_status"] == "dismissed"
    assert db.history[0]["changed_by"] == owner_id


def test_status_update_missing_auth_returns_401():
    resp = TestClient(app).patch(
        f"/api/v1/hazards/{uuid4()}/status",
        json={"status": "resolved"},
    )
    assert resp.status_code == 401
    assert resp.headers.get("www-authenticate") == "Bearer"


@pytest.mark.parametrize("owner_mode", ["other_user", "unowned"])
def test_status_update_non_owner_returns_403(auth_override, owner_mode):
    report_id = uuid4()
    owner_id = uuid4() if owner_mode == "other_user" else None
    db = _FakeStatusDB(
        reports={
            report_id: {
                "status": "active",
                "reporter_user_id": owner_id,
                "resolved_at": None,
                "updated_at": None,
            }
        }
    )
    p1, p2, p3 = _patch_vote_db(db)
    with p1, p2, p3:
        resp = TestClient(app).patch(
            f"/api/v1/hazards/{report_id}/status",
            json={"status": "resolved"},
        )
    assert resp.status_code == 403
    assert db.reports[report_id]["status"] == "active"
    assert db.history == []
    assert db.tx_rolled_back == 1


def test_status_update_unknown_report_returns_404(auth_override):
    db = _FakeStatusDB(reports={})
    p1, p2, p3 = _patch_vote_db(db)
    with p1, p2, p3:
        resp = TestClient(app).patch(
            f"/api/v1/hazards/{uuid4()}/status",
            json={"status": "resolved"},
        )
    assert resp.status_code == 404
    assert db.tx_rolled_back == 1


@pytest.mark.parametrize("bad_status", ["archived", "deleted", "", None])
def test_status_update_invalid_status_returns_422(auth_override, bad_status):
    resp = TestClient(app).patch(
        f"/api/v1/hazards/{uuid4()}/status",
        json={"status": bad_status},
    )
    assert resp.status_code == 422


@pytest.mark.parametrize(
    "current_status,target_status",
    [
        ("resolved", "active"),
        ("resolved", "dismissed"),
        ("resolved", "resolved"),
        ("dismissed", "active"),
        ("dismissed", "resolved"),
        ("dismissed", "dismissed"),
        ("expired", "active"),
        ("expired", "resolved"),
        ("expired", "dismissed"),
        ("active", "active"),
        ("active", "expired"),
    ],
)
def test_status_update_disallowed_transitions_return_409(current_status, target_status):
    report_id = uuid4()
    owner_id = uuid4()
    db = _FakeStatusDB(
        reports={
            report_id: {
                "status": current_status,
                "reporter_user_id": owner_id,
                "resolved_at": None,
                "updated_at": None,
            }
        }
    )
    _set_user(owner_id)
    p1, p2, p3 = _patch_vote_db(db)
    try:
        with p1, p2, p3:
            resp = TestClient(app).patch(
                f"/api/v1/hazards/{report_id}/status",
                json={"status": target_status},
            )
    finally:
        app.dependency_overrides.pop(get_current_user, None)

    assert resp.status_code == 409
    assert db.reports[report_id]["status"] == current_status
    assert db.history == []
    assert db.tx_rolled_back == 1


def test_status_update_rolls_back_when_history_insert_fails():
    report_id = uuid4()
    owner_id = uuid4()
    db = _FakeStatusDB(
        reports={
            report_id: {
                "status": "active",
                "reporter_user_id": owner_id,
                "resolved_at": None,
                "updated_at": None,
            }
        },
        fail_history_insert=True,
    )
    _set_user(owner_id)
    p1, p2, p3 = _patch_vote_db(db)
    try:
        with p1, p2, p3:
            resp = TestClient(app).patch(
                f"/api/v1/hazards/{report_id}/status",
                json={"status": "resolved"},
            )
    finally:
        app.dependency_overrides.pop(get_current_user, None)

    assert resp.status_code == 503
    assert db.tx_rolled_back == 1
    assert db.tx_committed == 0
    assert db.reports[report_id]["status"] == "active"
    assert db.reports[report_id]["resolved_at"] is None
    assert db.history == []


def test_get_hazard_history_chronological_and_404():
    report_id = uuid4()
    actor_id = uuid4()
    t1 = datetime(2026, 7, 15, 8, 0, tzinfo=timezone.utc)
    t2 = datetime(2026, 7, 15, 9, 30, tzinfo=timezone.utc)
    db = _FakeStatusDB(
        reports={
            report_id: {
                "status": "resolved",
                "reporter_user_id": actor_id,
                "resolved_at": t2,
                "updated_at": t2,
            }
        },
        history=[
            {
                "id": uuid4(),
                "report_id": report_id,
                "from_status": "active",
                "to_status": "resolved",
                "reason": "Cleared",
                "changed_by": actor_id,
                "changed_at": t2,
            },
            {
                "id": uuid4(),
                "report_id": report_id,
                "from_status": None,
                "to_status": "active",
                "reason": "Created",
                "changed_by": actor_id,
                "changed_at": t1,
            },
        ],
    )
    p1, p2, p3 = _patch_vote_db(db)
    with p1, p2, p3:
        client = TestClient(app)
        resp = client.get(f"/api/v1/hazards/{report_id}/history")
        assert resp.status_code == 200
        body = resp.json()
        assert body["report_id"] == str(report_id)
        assert body["total"] == 2
        assert [h["to_status"] for h in body["history"]] == ["active", "resolved"]
        assert body["history"][1]["changed_by"] == str(actor_id)
        assert body["history"][1]["reason"] == "Cleared"
        assert "ORDER BY changed_at ASC" in db.last_history_query

        missing = client.get(f"/api/v1/hazards/{uuid4()}/history")
        assert missing.status_code == 404


def test_status_and_history_database_unavailable_returns_503(auth_override):
    report_id = uuid4()
    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", False),
        mock.patch("app.api.routes.hazards.db_client._pool", None),
    ):
        r1 = TestClient(app).patch(
            f"/api/v1/hazards/{report_id}/status",
            json={"status": "resolved"},
        )
        r2 = TestClient(app).get(f"/api/v1/hazards/{report_id}/history")
    assert r1.status_code == 503
    assert r2.status_code == 503


def test_migration_004_adds_changed_by():
    files = [f.name for f in list_migration_files(MIGRATIONS_DIR)]
    assert "004_add_hazard_status_history_changed_by.sql" in files
    sql = Path(
        MIGRATIONS_DIR / "004_add_hazard_status_history_changed_by.sql"
    ).read_text(encoding="utf-8")
    assert "ADD COLUMN IF NOT EXISTS changed_by UUID" in sql
    assert "REFERENCES" not in sql


class _FakeVoteSummaryConn:
    def __init__(self, report_row, counts_row, user_vote_row=None):
        self.report_row = report_row
        self.counts_row = counts_row
        self.user_vote_row = user_vote_row
        self.calls = []

    async def fetchrow(self, query, *args):
        self.calls.append((query, args))
        if "FROM hazard_reports" in query:
            return self.report_row
        if "COUNT(*)" in query:
            return self.counts_row
        if "FROM hazard_votes" in query:
            return self.user_vote_row
        return None


def test_get_hazard_votes_anonymous_returns_counts_without_user_vote():
    report_id = uuid4()
    conn = _FakeVoteSummaryConn(
        report_row={"id": report_id, "status": "active", "reporter_user_id": uuid4()},
        counts_row={"confirmation_count": 3, "clearing_count": 1},
        user_vote_row={"vote": 1},
    )
    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", True),
        mock.patch("app.api.routes.hazards.db_client._pool", object()),
        mock.patch("app.api.routes.hazards.db_client.acquire", lambda: _fake_acquire(conn)),
    ):
        resp = TestClient(app).get(f"/api/v1/hazards/{report_id}/votes")

    assert resp.status_code == 200
    assert resp.json() == {
        "report_id": str(report_id),
        "current_user_vote": None,
        "confirmation_count": 3,
        "clearing_count": 1,
        "status": "active",
        "is_owner": False,
    }
    assert "reporter_user_id" not in resp.json()
    assert len(conn.calls) == 2  # report status + aggregate counts only


def test_get_hazard_votes_authenticated_owner_returns_is_owner_true():
    report_id = uuid4()
    owner_id = uuid4()
    user = AuthenticatedUser(
        user_id=owner_id,
        email="owner@example.com",
        role="authenticated",
        audience="authenticated",
    )

    async def _override():
        return user

    conn = _FakeVoteSummaryConn(
        report_row={"id": report_id, "status": "active", "reporter_user_id": owner_id},
        counts_row={"confirmation_count": 4, "clearing_count": 0},
        user_vote_row={"vote": 1},
    )
    app.dependency_overrides[get_optional_current_user] = _override
    try:
        with (
            mock.patch("app.api.routes.hazards.db_client._is_available", True),
            mock.patch("app.api.routes.hazards.db_client._pool", object()),
            mock.patch("app.api.routes.hazards.db_client.acquire", lambda: _fake_acquire(conn)),
        ):
            resp = TestClient(app).get(f"/api/v1/hazards/{report_id}/votes")
    finally:
        app.dependency_overrides.pop(get_optional_current_user, None)

    assert resp.status_code == 200
    body = resp.json()
    assert body == {
        "report_id": str(report_id),
        "current_user_vote": "confirm",
        "confirmation_count": 4,
        "clearing_count": 0,
        "status": "active",
        "is_owner": True,
    }
    assert "reporter_user_id" not in body
    assert "voter_user_id" not in body
    assert "email" not in body


def test_get_hazard_votes_authenticated_returns_own_vote_only():
    report_id = uuid4()
    user = AuthenticatedUser(
        user_id=uuid4(),
        email="voter@example.com",
        role="authenticated",
        audience="authenticated",
    )

    async def _override():
        return user

    conn = _FakeVoteSummaryConn(
        report_row={"id": report_id, "status": "active", "reporter_user_id": uuid4()},
        counts_row={"confirmation_count": 2, "clearing_count": 4},
        user_vote_row={"vote": -1},
    )
    app.dependency_overrides[get_optional_current_user] = _override
    try:
        with (
            mock.patch("app.api.routes.hazards.db_client._is_available", True),
            mock.patch("app.api.routes.hazards.db_client._pool", object()),
            mock.patch("app.api.routes.hazards.db_client.acquire", lambda: _fake_acquire(conn)),
        ):
            resp = TestClient(app).get(f"/api/v1/hazards/{report_id}/votes")
    finally:
        app.dependency_overrides.pop(get_optional_current_user, None)

    assert resp.status_code == 200
    body = resp.json()
    assert body == {
        "report_id": str(report_id),
        "current_user_vote": "clear",
        "confirmation_count": 2,
        "clearing_count": 4,
        "status": "active",
        "is_owner": False,
    }
    assert "reporter_user_id" not in body
    assert "voter_user_id" not in body
    assert "email" not in body
    assert conn.calls[2][1] == (report_id, user.user_id)


def test_get_hazard_votes_authenticated_no_vote_returns_null():
    report_id = uuid4()
    user = AuthenticatedUser(
        user_id=uuid4(),
        email="viewer@example.com",
        role="authenticated",
        audience="authenticated",
    )

    async def _override():
        return user

    conn = _FakeVoteSummaryConn(
        report_row={"id": report_id, "status": "active", "reporter_user_id": uuid4()},
        counts_row={"confirmation_count": 5, "clearing_count": 0},
        user_vote_row=None,
    )
    app.dependency_overrides[get_optional_current_user] = _override
    try:
        with (
            mock.patch("app.api.routes.hazards.db_client._is_available", True),
            mock.patch("app.api.routes.hazards.db_client._pool", object()),
            mock.patch("app.api.routes.hazards.db_client.acquire", lambda: _fake_acquire(conn)),
        ):
            resp = TestClient(app).get(f"/api/v1/hazards/{report_id}/votes")
    finally:
        app.dependency_overrides.pop(get_optional_current_user, None)

    assert resp.status_code == 200
    assert resp.json()["current_user_vote"] is None
    assert resp.json()["confirmation_count"] == 5
    assert resp.json()["is_owner"] is False


def test_get_hazard_votes_not_found_returns_404():
    report_id = uuid4()
    conn = _FakeVoteSummaryConn(report_row=None, counts_row=None)
    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", True),
        mock.patch("app.api.routes.hazards.db_client._pool", object()),
        mock.patch("app.api.routes.hazards.db_client.acquire", lambda: _fake_acquire(conn)),
    ):
        resp = TestClient(app).get(f"/api/v1/hazards/{report_id}/votes")
    assert resp.status_code == 404


def test_get_hazard_votes_database_unavailable_returns_503():
    report_id = uuid4()
    with (
        mock.patch("app.api.routes.hazards.db_client._is_available", False),
        mock.patch("app.api.routes.hazards.db_client._pool", None),
    ):
        resp = TestClient(app).get(f"/api/v1/hazards/{report_id}/votes")
    assert resp.status_code == 503


def test_get_hazard_votes_invalid_auth_header_returns_401():
    resp = TestClient(app).get(
        f"/api/v1/hazards/{uuid4()}/votes",
        headers={"Authorization": "Basic not-a-bearer-token"},
    )
    assert resp.status_code == 401
