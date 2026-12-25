"""Regression tests for the 2026-12-09 frameio-mirror audit fixes:
1. Public Swagger / Redoc / OpenAPI schema endpoints disabled while /health works.
2. Transient 403 / 502 / 429 retries in folder listing without alerting.
3. HTTP 401 token-cache invalidation + refresh + retry (reconcile & delete).
4. Consecutive reconcile failure threshold before firing Telegram alert + reset.
5. Cloud_Devices recent-date folder discovery for missed webhooks on new days.
"""
import asyncio
import json
import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

from fastapi.testclient import TestClient

import app


class _MockResponse:
    def __init__(self, status_code=200, body=None, text="", headers=None):
        self.status_code = status_code
        self._body = {} if body is None else body
        self.text = text
        self.headers = headers or {}

    def json(self):
        return self._body

    def raise_for_status(self):
        if self.status_code >= 400:
            raise RuntimeError(f"HTTP {self.status_code}")


class _QueuedClient:
    def __init__(self, handler):
        self._handler = handler
        self.calls: list[tuple[str, str, dict | None, dict | None]] = []

    async def __aenter__(self):
        return self

    async def __aexit__(self, *_args):
        return False

    async def get(self, url, params=None, headers=None, **_kwargs):
        self.calls.append(("GET", str(url), params, headers))
        return self._handler("GET", str(url), params, headers)

    async def delete(self, url, headers=None, **_kwargs):
        self.calls.append(("DELETE", str(url), None, headers))
        return self._handler("DELETE", str(url), None, headers)


class AuditFixesTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.original_cfg = dict(app.CFG)
        self.original_retry_base = app._TRANSIENT_RETRY_BASE_SECONDS
        self.original_pace = app._RECONCILE_PACE_SECONDS
        self.original_streak = app._RECONCILE_LIST_FAILURE_STREAK
        self.original_rotation = app._RECONCILE_ROTATION
        self.original_token_cache = dict(app._TOKEN_CACHE)
        self.original_tg = app._TG

        app._TRANSIENT_RETRY_BASE_SECONDS = 0.0
        app._RECONCILE_PACE_SECONDS = 0.0
        app._RECONCILE_LIST_FAILURE_STREAK = 0
        app._RECONCILE_ROTATION = 0
        app._TG = None

        self._tmp = tempfile.TemporaryDirectory()
        root = Path(os.path.realpath(self._tmp.name))
        self.incoming = root / "incoming"
        self.staging = root / "staging"
        self.incoming.mkdir()
        self.staging.mkdir(mode=0o700)
        self.staging.chmod(0o700)
        self.state = root / "state.json"
        self.state.write_text("{}")
        self.state.chmod(0o600)

        app.CFG.update(
            refresh_token_file=str(self.state),
            incoming_dir=str(self.incoming),
            staging_dir=str(self.staging),
            webhook_secret="secret",
            adobe_client_id="client",
            adobe_client_secret="secret",
            c2c_folder_id="",
            c2c_root_folder_id="",
            c2c_account_id="acct-1",
            reconcile_recent_dates=3,
            reconcile_alert_after_failures=3,
        )
        app._HEALTH_CACHE["expires_at"] = 0.0
        self.mount_patcher = patch.object(
            app, "_require_private_staging_mount", return_value=None
        )
        self.mount_patcher.start()

    def tearDown(self):
        self.mount_patcher.stop()
        app.CFG.update(self.original_cfg)
        app._TRANSIENT_RETRY_BASE_SECONDS = self.original_retry_base
        app._RECONCILE_PACE_SECONDS = self.original_pace
        app._RECONCILE_LIST_FAILURE_STREAK = self.original_streak
        app._RECONCILE_ROTATION = self.original_rotation
        app._TOKEN_CACHE.update(self.original_token_cache)
        app._TG = self.original_tg
        app._HEALTH_CACHE["expires_at"] = 0.0
        self._tmp.cleanup()

    def test_docs_and_openapi_are_disabled_while_health_is_ok(self):
        with patch.object(app, "reconcile_loop", AsyncMock(return_value=None)):
            client = TestClient(app.app)
            for path in ("/docs", "/redoc", "/openapi.json"):
                resp = client.get(path)
                self.assertEqual(resp.status_code, 404, msg=path)
            health = client.get("/health")
            self.assertEqual(health.status_code, 200)
            self.assertEqual(health.json()["status"], "ok")

    async def test_transient_403_and_502_retry_and_succeed_without_alert(self):
        app._save_state({
            "c2c_account_id": "acct-1",
            "c2c_folder_ids": ["folder-1"],
        })
        responses = [
            _MockResponse(status_code=403, text='{"errors":[{"detail":"Forbidden"}]}'),
            _MockResponse(status_code=502, text="<html>502 Bad Gateway</html>"),
            _MockResponse(status_code=200, body={"data": [], "links": {}}),
        ]
        client = _QueuedClient(lambda *_args: responses.pop(0))
        notify = AsyncMock()
        with (
            patch.object(app.httpx, "AsyncClient", return_value=client),
            patch.object(app, "get_token", AsyncMock(return_value="tok")),
            patch.object(app, "notify_failure", notify),
        ):
            queued = await app.reconcile_once()

        self.assertEqual(queued, 0)
        self.assertEqual(len(client.calls), 3)
        self.assertEqual(app._RECONCILE_LIST_FAILURE_STREAK, 0)
        notify.assert_not_awaited()

    async def test_429_with_retry_after_retries_and_succeeds(self):
        app._TRANSIENT_RETRY_BASE_SECONDS = 0.01
        app._save_state({
            "c2c_account_id": "acct-1",
            "c2c_folder_ids": ["folder-1"],
        })
        responses = [
            _MockResponse(status_code=429, text="rate limit", headers={"Retry-After": "1"}),
            _MockResponse(status_code=200, body={"data": [], "links": {}}),
        ]
        client = _QueuedClient(lambda *_args: responses.pop(0))
        sleep_calls: list[float] = []

        async def fake_sleep(delay):
            sleep_calls.append(delay)

        with (
            patch.object(app.httpx, "AsyncClient", return_value=client),
            patch.object(app, "get_token", AsyncMock(return_value="tok")),
            patch.object(app.asyncio, "sleep", side_effect=fake_sleep),
            patch.object(app, "notify_failure", AsyncMock()),
        ):
            await app.reconcile_once()

        self.assertEqual(len(client.calls), 2)
        self.assertEqual(sleep_calls, [1.0])

    async def test_401_invalidates_token_cache_and_retries_in_reconcile_and_delete(self):
        app._save_state({
            "c2c_account_id": "acct-1",
            "c2c_folder_ids": ["folder-1"],
        })
        app._TOKEN_CACHE["token"] = "stale-token"
        app._TOKEN_CACHE["expires_at"] = time.monotonic() + 3600

        refresh_calls = 0

        async def fake_fetch_token(_client):
            nonlocal refresh_calls
            refresh_calls += 1
            tok = f"fresh-token-{refresh_calls}"
            app._TOKEN_CACHE["token"] = tok
            app._TOKEN_CACHE["expires_at"] = time.monotonic() + 3600
            return tok

        def reconcile_handler(_method, _url, _params, headers):
            if headers["Authorization"] == "Bearer stale-token":
                return _MockResponse(status_code=401, text="unauthorized")
            return _MockResponse(status_code=200, body={"data": [], "links": {}})

        reconcile_client = _QueuedClient(reconcile_handler)
        with (
            patch.object(app.httpx, "AsyncClient", return_value=reconcile_client),
            patch.object(app, "_fetch_token", side_effect=fake_fetch_token),
            patch.object(app, "notify_failure", AsyncMock()),
        ):
            await app.reconcile_once()

        self.assertEqual(refresh_calls, 1)
        self.assertEqual(
            [c[3]["Authorization"] for c in reconcile_client.calls],
            ["Bearer stale-token", "Bearer fresh-token-1"],
        )

        # Now verify _delete_upstream invalidates a bad cached token on 401
        app._TOKEN_CACHE["token"] = "stale-delete-token"
        app._TOKEN_CACHE["expires_at"] = time.monotonic() + 3600

        def delete_handler(_method, _url, _params, headers):
            if headers["Authorization"] == "Bearer stale-delete-token":
                return _MockResponse(status_code=401, text="unauthorized")
            return _MockResponse(status_code=204)

        delete_client = _QueuedClient(delete_handler)
        with patch.object(app, "_fetch_token", side_effect=fake_fetch_token):
            ok = await app._delete_upstream(delete_client, "acct-1", "asset-1")

        self.assertTrue(ok)
        self.assertEqual(refresh_calls, 2)
        self.assertEqual(
            [c[3]["Authorization"] for c in delete_client.calls],
            ["Bearer stale-delete-token", "Bearer fresh-token-2"],
        )

    async def test_persistent_403_alerts_only_at_threshold_and_resets_on_recovery(self):
        app._save_state({
            "c2c_account_id": "acct-1",
            "c2c_folder_ids": ["folder-1"],
        })

        def always_403(*_args):
            return _MockResponse(status_code=403, text='{"errors":[{"detail":"Forbidden"}]}')

        notify = AsyncMock()
        with (
            patch.object(app.httpx, "AsyncClient", return_value=_QueuedClient(always_403)),
            patch.object(app, "get_token", AsyncMock(return_value="tok")),
            patch.object(app, "notify_failure", notify),
        ):
            await app.reconcile_once()
            self.assertEqual(app._RECONCILE_LIST_FAILURE_STREAK, 1)
            notify.assert_not_awaited()

            await app.reconcile_once()
            self.assertEqual(app._RECONCILE_LIST_FAILURE_STREAK, 2)
            notify.assert_not_awaited()

            await app.reconcile_once()
            self.assertEqual(app._RECONCILE_LIST_FAILURE_STREAK, 3)
            notify.assert_awaited_once()
            self.assertEqual(notify.await_args.args[0], "reconcile_list_failed")

        # Recovery sweep resets the streak
        ok_client = _QueuedClient(
            lambda *_args: _MockResponse(status_code=200, body={"data": [], "links": {}})
        )
        with (
            patch.object(app.httpx, "AsyncClient", return_value=ok_client),
            patch.object(app, "get_token", AsyncMock(return_value="tok")),
            patch.object(app, "notify_failure", notify),
        ):
            await app.reconcile_once()

        self.assertEqual(app._RECONCILE_LIST_FAILURE_STREAK, 0)

    async def test_root_folder_discovery_sweeps_newest_dates_and_falls_back(self):
        app.CFG.update(
            c2c_root_folder_id="cloud-devices",
            reconcile_recent_dates=2,
        )
        app._save_state({
            "c2c_account_id": "acct-1",
            "c2c_folder_ids": ["legacy-old-folder", "legacy-recent-folder"],
        })

        tree = {
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/cloud-devices/children": {
                "data": [
                    {"type": "folder", "id": "d-oldest", "name": "2026_05_17", "updated_at": "2026-05-17T10:00:00Z"},
                    {"type": "folder", "id": "d-mid", "name": "2026_08_21", "updated_at": "2026-08-21T10:00:00Z"},
                    {"type": "folder", "id": "d-newest", "name": "2026_12_10", "updated_at": "2026-12-10T10:00:00Z"},
                ],
                "links": {},
            },
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/d-newest/children": {
                "data": [{"type": "folder", "id": "stills-newest", "name": "Stills"}],
                "links": {},
            },
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/stills-newest/children": {
                "data": [{"type": "folder", "id": "cam-newest", "name": "FUJIFILM-X100VI"}],
                "links": {},
            },
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/d-mid/children": {
                "data": [{"type": "folder", "id": "stills-mid", "name": "Stills"}],
                "links": {},
            },
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/stills-mid/children": {
                "data": [{"type": "folder", "id": "cam-mid", "name": "FUJIFILM-X100VI"}],
                "links": {},
            },
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/cam-newest/files": {
                "data": [{"type": "file", "id": "orphan-new-day"}],
                "links": {},
            },
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/cam-mid/files": {
                "data": [],
                "links": {},
            },
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/legacy-old-folder/files": {
                "data": [],
                "links": {},
            },
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/legacy-recent-folder/files": {
                "data": [],
                "links": {},
            },
        }

        client = _QueuedClient(
            lambda _m, url, *_args: _MockResponse(status_code=200, body=tree[url])
        )
        enqueued: list[tuple[str, str]] = []

        async def fake_enqueue(acct, asset):
            enqueued.append((acct, asset))
            return True

        with (
            patch.object(app.httpx, "AsyncClient", return_value=client),
            patch.object(app, "get_token", AsyncMock(return_value="tok")),
            patch.object(app, "_enqueue_asset_job", side_effect=fake_enqueue),
            patch.object(app, "notify_failure", AsyncMock()),
        ):
            queued = await app.reconcile_once()

        self.assertEqual(queued, 1)
        self.assertEqual(enqueued, [("acct-1", "orphan-new-day")])
        called_urls = [c[1] for c in client.calls]
        # d-oldest was excluded by reconcile_recent_dates=2
        self.assertNotIn(f"{app.FRAMEIO_API}/accounts/acct-1/folders/d-oldest/children", called_urls)

        # Fallback when root listing fails: still sweeps stored c2c_folder_ids
        def fallback_handler(_method, url, *_args):
            if url.endswith("/cloud-devices/children"):
                return _MockResponse(status_code=500, text="upstream error")
            return _MockResponse(status_code=200, body={"data": [], "links": {}})

        fallback_client = _QueuedClient(fallback_handler)
        with (
            patch.object(app.httpx, "AsyncClient", return_value=fallback_client),
            patch.object(app, "get_token", AsyncMock(return_value="tok")),
            patch.object(app, "notify_failure", AsyncMock()),
        ):
            await app.reconcile_once()

        fallback_urls = [c[1] for c in fallback_client.calls]
        self.assertIn(f"{app.FRAMEIO_API}/accounts/acct-1/folders/legacy-old-folder/files", fallback_urls)
        self.assertIn(f"{app.FRAMEIO_API}/accounts/acct-1/folders/legacy-recent-folder/files", fallback_urls)

    async def test_401_delete_retry_reruns_local_guard_and_aborts_on_failure(self):
        app._TOKEN_CACHE["token"] = "stale"
        app._TOKEN_CACHE["expires_at"] = time.monotonic() + 3600
        guards = [True, False]
        delete_attempts = 0

        def fake_guard():
            return guards.pop(0)

        def handler(_method, _url, _params, headers):
            nonlocal delete_attempts
            delete_attempts += 1
            return _MockResponse(status_code=401, text="unauthorized")

        async def fake_fetch_token(_client):
            app._TOKEN_CACHE["token"] = "fresh"
            app._TOKEN_CACHE["expires_at"] = time.monotonic() + 3600
            return "fresh"

        client = _QueuedClient(handler)
        with (
            patch.object(app, "_fetch_token", side_effect=fake_fetch_token),
            patch.object(app, "notify_failure", AsyncMock()),
        ):
            result = await app._delete_upstream(client, "acct-1", "asset-99", local_guard=fake_guard)

        self.assertIsNone(result)
        self.assertEqual(delete_attempts, 1)
        self.assertEqual(guards, [])

    async def test_per_folder_reconcile_cursors_do_not_clobber(self):
        ep1 = f"{app.FRAMEIO_API}/accounts/acct-1/folders/folder-a/files"
        ep2 = f"{app.FRAMEIO_API}/accounts/acct-1/folders/folder-b/files"
        app._save_reconcile_cursor(f"{ep1}?page=2", "acct-1", "folder-a")
        app._save_reconcile_cursor(f"{ep2}?page=3", "acct-1", "folder-b")
        self.assertEqual(app._load_reconcile_cursor("acct-1", "folder-a", ep1), f"{ep1}?page=2")
        self.assertEqual(app._load_reconcile_cursor("acct-1", "folder-b", ep2), f"{ep2}?page=3")
        app._save_reconcile_cursor(None, "acct-1", "folder-a")
        self.assertIsNone(app._load_reconcile_cursor("acct-1", "folder-a", ep1))
        self.assertEqual(app._load_reconcile_cursor("acct-1", "folder-b", ep2), f"{ep2}?page=3")

    async def test_partial_recent_date_sweep_marks_incomplete_and_preserves_receipts(self):
        app.CFG["reconcile_recent_dates"] = 2
        app._save_state({"retained_assets": ["old-asset"]})
        tree = {
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/root/children": {
                "data": [
                    {"id": "d1", "type": "folder", "name": "2026_12_25", "updated_at": "2026-12-25T10:00:00Z"},
                    {"id": "d2", "type": "folder", "name": "2026_12_24", "updated_at": "2026-12-24T10:00:00Z"},
                    {"id": "d3", "type": "folder", "name": "2026_12_23", "updated_at": "2026-12-23T10:00:00Z"},
                ],
                "links": {},
            },
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/d1/children": {"data": [], "links": {}},
            f"{app.FRAMEIO_API}/accounts/acct-1/folders/d2/children": {"data": [], "links": {}},
        }
        client = _QueuedClient(lambda _m, url, *_args: _MockResponse(status_code=200, body=tree[url]))
        with patch.object(app, "get_token", AsyncMock(return_value="tok")):
            _direct, _leaves, complete, err = await app._discover_recent_c2c_folders(client, "acct-1", "root")
        self.assertFalse(complete)
        self.assertIsNone(err)

    async def test_reconcile_backlog_refills_workers_immediately(self):
        app.CFG["frameio_workers"] = 2
        app._RECONCILE_BACKLOG.clear()
        app._REFILL_BACKOFF.clear()
        app._QUEUED_ASSETS.clear()
        while not app._JOB_QUEUE.empty():
            app._JOB_QUEUE.get_nowait()
            app._JOB_QUEUE.task_done()
        try:
            admitted = await app._process_reconcile_jobs([(f"a-{i}", "acct-1") for i in range(5)])
            self.assertEqual(admitted, 2)
            self.assertEqual(len(app._RECONCILE_BACKLOG), 3)
            # Simulate one worker finishing
            _, finished = app._JOB_QUEUE.get_nowait()
            app._QUEUED_ASSETS.discard(finished)
            app._JOB_QUEUE.task_done()
            refilled = await app._maybe_refill_workers()
            self.assertEqual(refilled, 1)
            self.assertEqual(len(app._RECONCILE_BACKLOG), 2)
        finally:
            app._RECONCILE_BACKLOG.clear()
            app._REFILL_BACKOFF.clear()
            app._QUEUED_ASSETS.clear()
            while not app._JOB_QUEUE.empty():
                app._JOB_QUEUE.get_nowait()
                app._JOB_QUEUE.task_done()


    def test_sqlite_state_migrates_and_skips_json_rewrites(self):
        legacy = {
            "refresh_token": "tok-keep",
            "c2c_account_id": "acct-1",
            "retained_assets": ["a1", "a2"],
            "pending_downloads": {"a3": "acct-1"},
            "completed_deletes": {"a1": 1700000000},
        }
        self.state.write_text(json.dumps(legacy))
        self.state.chmod(0o600)
        app.CFG["state_backend"] = "sqlite"
        try:
            loaded = app._load_state(strict=True)
            self.assertEqual(loaded["refresh_token"], "tok-keep")
            self.assertEqual(loaded["retained_assets"], ["a1", "a2"])
            self.assertEqual(loaded["pending_downloads"], {"a3": "acct-1"})
            self.assertEqual(loaded["completed_deletes"], {"a1": 1700000000})

            # OAuth token stays in state.json; high-churn buckets were stripped.
            on_disk_json = json.loads(self.state.read_text())
            self.assertEqual(on_disk_json, {"refresh_token": "tok-keep", "c2c_account_id": "acct-1"})

            db_path = self.state.with_suffix(".sqlite3")
            self.assertTrue(db_path.exists())
            self.assertEqual(db_path.stat().st_mode & 0o777, 0o600)

            before_mtime = self.state.stat().st_mtime_ns
            before_ino = self.state.stat().st_ino
            app._save_state({"pending_downloads": {"a3": "acct-1", "a4": "acct-1"}})
            self.assertEqual(self.state.stat().st_mtime_ns, before_mtime)
            self.assertEqual(self.state.stat().st_ino, before_ino)

            reloaded = app._load_state(strict=True)
            self.assertEqual(reloaded["pending_downloads"], {"a3": "acct-1", "a4": "acct-1"})
            self.assertEqual(reloaded["retained_assets"], ["a1", "a2"])
        finally:
            app._close_sqlite_state()

    def test_sqlite_state_token_update_preserves_buckets(self):
        app.CFG["state_backend"] = "sqlite"
        try:
            app._save_state({"retained_assets": ["r1"], "refresh_token": "old"})
            app._save_state({"refresh_token": "new"})
            loaded = app._load_state(strict=True)
            self.assertEqual(loaded["refresh_token"], "new")
            self.assertEqual(loaded["retained_assets"], ["r1"])
        finally:
            app._close_sqlite_state()


if __name__ == "__main__":
    unittest.main()
