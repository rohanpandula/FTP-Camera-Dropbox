"""Offline coverage for interrupted, paginated camera discovery."""

import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch
from urllib.parse import urlsplit

import app


def folder(name):
    return {"type": "folder", "id": name, "name": name}


def asset(name):
    return {"type": "file", "id": name}


class DiscoveryTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        state = Path(td.name).resolve() / "state.json"
        incoming = state.parent / "incoming"
        staging = state.parent / "staging"
        incoming.mkdir()
        staging.mkdir(mode=0o700)
        self.enterContext(patch.object(app, "_require_private_staging_mount", return_value=None))
        state.write_text("{}")
        state.chmod(0o600)
        self.addCleanup(app._close_sqlite_state)
        self.enterContext(patch.dict(
            app.CFG, refresh_token_file=str(state), state_backend="json",
            incoming_dir=str(incoming), staging_dir=str(staging),
            c2c_account_id="acct", c2c_root_folder_id="root", c2c_folder_id="",
            adobe_client_id="fixture", adobe_client_secret="fixture",
            reconcile_recent_dates=2, reconcile_max_pages=1, delete_upstream=False
        ))
        self.calls = []
        self.jobs = []
        self.tree = {}
        for name, value in {
            "_PENDING_DOWNLOADS": {}, "_RETAINED_ASSETS": set(),
            "_RECONCILE_PACE_SECONDS": 0, "_RECONCILE_LIST_FAILURE_STREAK": 0,
            "_IN_FLIGHT": set(), "_TG": None,
            "get_token": AsyncMock(return_value="local"),
            "notify_failure": AsyncMock(),
            "_frameio_get_with_retry": self.request,
            "_process_reconcile_jobs": self.admit,
        }.items():
            self.enterContext(patch.object(app, name, value))
        self.enterContext(patch.object(app.httpx, "AsyncClient", return_value=AsyncMock()))

    async def request(self, _client, url, **_kwargs):
        parsed = urlsplit(url)
        self.assertEqual(parsed.hostname, "api.frame.io")
        key = parsed.path.split("/folders/", 1)[1]
        if parsed.query:
            key += "?" + parsed.query
        self.calls.append(key)
        value = self.tree[key]
        if isinstance(value, int):
            return app.httpx.Response(value)
        if isinstance(value, list):
            value = {"data": value}
        return app.httpx.Response(200, json=value)

    async def admit(self, jobs):
        self.jobs.extend(jobs)
        return len(jobs)

    def setup_cameras(self, count, *, branches=False):
        self.tree["root/children"] = [folder("day")]
        cams = [folder(f"cam-{i}") for i in range(1, count + 1)]
        if branches:
            self.tree["day/children"] = cams
            for cam in cams:
                self.tree[cam["id"] + "/children"] = []
        else:
            self.tree["day/children"] = [folder("stills")]
            self.tree["stills/children"] = cams
        for cam in cams:
            self.tree[cam["id"] + "/files"] = []
        self.tree[f"cam-{count}/files"] = [asset("retained"), asset("new")]
        app._save_state({"retained_assets": ["retained", "other"]})

    async def check_seventeenth(self, *, branches=False):
        self.setup_cameras(17, branches=branches)
        self.assertEqual(await app.reconcile_once(), 0)
        self.assertNotIn("cam-17/files", self.calls)
        self.assertEqual(app._retained_assets(strict=True), {"retained", "other"})
        app._close_sqlite_state()
        app._RETAINED_ASSETS.clear()
        self.assertEqual(await app.reconcile_once(), 1)
        self.assertIn("cam-17/files", self.calls)
        self.assertEqual(self.jobs, [("new", "acct")])
        self.assertEqual(app._retained_assets(strict=True), {"retained", "other"})

    async def test_seventeenth_camera_resumes_without_repeating_retained(self):
        await self.check_seventeenth()

    async def test_seventeenth_branch_resumes_with_sqlite_state(self):
        app.CFG["state_backend"] = "sqlite"
        await self.check_seventeenth(branches=True)

    async def test_exact_capacity_is_complete_and_can_prune(self):
        self.setup_cameras(16)
        self.assertEqual(await app.reconcile_once(), 1)
        self.assertEqual(self.jobs, [("new", "acct")])
        self.assertEqual(app._retained_assets(strict=True), {"retained"})

    def pages(self, parent):
        for i in range(1, 22):
            key = parent + "/children" + (f"?page={i}" if i > 1 else "")
            self.tree[key] = (
                {"data": [], "links": {"next": f"?page={i+1}"}}
                if i < 21 else [asset("retained"), asset("new")]
            )
        app._save_state({"retained_assets": ["retained", "other"]})

    async def test_twenty_first_root_page_resumes_without_pruning(self):
        self.pages("root")
        self.assertEqual(await app.reconcile_once(), 0)
        self.assertEqual(len(self.calls), 20)
        self.assertEqual(app._retained_assets(strict=True), {"retained", "other"})
        self.assertEqual(await app.reconcile_once(), 1)
        self.assertEqual(self.jobs, [("new", "acct")])
        self.assertEqual(app._retained_assets(strict=True), {"retained", "other"})

    async def test_nested_camera_children_resume(self):
        self.tree["root/children"] = [folder("day")]
        self.tree["day/children"] = [folder("stills")]
        self.pages("stills")
        self.tree["stills/files"] = []
        await app.reconcile_once()
        self.assertEqual(await app.reconcile_once(), 1)
        self.assertEqual(self.jobs, [("new", "acct")])
        self.assertEqual(app._retained_assets(strict=True), {"retained", "other"})

    async def test_durable_jobs_precede_discovery_cursor_even_before_admission(self):
        self.pages("root")
        self.tree["root/children"]["data"] = [asset("early"), asset("retained")]
        with patch.object(app, "_process_reconcile_jobs", side_effect=InterruptedError):
            with self.assertRaises(InterruptedError):
                await app.reconcile_once()
        app._PENDING_DOWNLOADS.clear()
        self.assertEqual(app._pending_downloads(strict=True), {"early": "acct"})
        self.assertEqual(await app.reconcile_once(), 2)
        self.assertCountEqual(self.jobs, [("early", "acct"), ("new", "acct")])

    async def test_durable_jobs_precede_file_cursor(self):
        self.setup_cameras(1)
        self.tree["cam-1/files"] = {
            "data": [asset("early"), asset("retained")],
            "links": {"next": "?next=2"},
        }
        self.tree["cam-1/files?next=2"] = [asset("new")]
        with patch.object(app, "_process_reconcile_jobs", side_effect=InterruptedError):
            with self.assertRaises(InterruptedError):
                await app.reconcile_once()
        app._PENDING_DOWNLOADS.clear()
        self.assertEqual(app._pending_downloads(strict=True), {"early": "acct"})
        self.assertEqual(await app.reconcile_once(), 2)
        self.assertCountEqual(self.jobs, [("early", "acct"), ("new", "acct")])

    async def test_bad_discovery_entry_cannot_authorize_cleanup(self):
        self.tree["root/children"] = [{"type": "folder", "id": ""}]
        app._save_state({"retained_assets": ["retained"]})
        await app.reconcile_once()
        self.assertEqual(app._retained_assets(strict=True), {"retained"})

    async def test_expired_continuation_resets_and_retries_from_root(self):
        self.pages("root")
        self.tree["root/children?page=21"] = 410
        await app.reconcile_once()
        await app.reconcile_once()
        self.assertIn("root/children?page=21", self.calls)
        self.assertEqual(app._retained_assets(strict=True), {"retained", "other"})
        self.tree["root/children"] = [asset("retained"), asset("new")]
        self.assertEqual(await app.reconcile_once(), 1)
        self.assertEqual(self.jobs, [("new", "acct")])
        self.assertEqual(app._retained_assets(strict=True), {"retained"})

    async def test_newest_date_limit_applies_across_page_windows(self):
        self.pages("root")
        app.CFG["reconcile_recent_dates"] = 1
        self.tree["root/children"]["data"] = [folder("2026_01_01")]
        self.tree["root/children?page=21"] = [folder("2026_12_31")]
        self.tree["2026_01_01/children"] = [asset("old")]
        self.tree["2026_12_31/children"] = [asset("new")]
        self.tree["2026_01_01/files"] = []
        self.tree["2026_12_31/files"] = []
        await app.reconcile_once()
        await app.reconcile_once()
        self.assertNotIn("2026_01_01/children", self.calls)
        self.assertEqual(self.jobs, [("new", "acct")])

    async def test_mid_page_continues_through_leaf_limit(self):
        self.tree["root/children"] = [folder("day")]
        self.pages("day")
        self.tree["day/children?page=21"] = [folder("branch")]
        self.tree["branch/children"] = [folder(f"cam-{i}") for i in range(17)]
        for i in range(17):
            self.tree[f"cam-{i}/files"] = []
        self.tree["cam-16/files"] = [asset("new"), asset("retained")]
        self.tree["day/files"] = []
        for _ in range(3):
            await app.reconcile_once()
        self.assertEqual(self.jobs, [("new", "acct")])
        self.assertEqual(app._retained_assets(strict=True), {"retained", "other"})

    async def test_unsafe_saved_link_resets_without_requests_or_pruning(self):
        app._save_state({
            "retained_assets": ["retained"],
            "discovery_cursor": {
                "account": "acct", "root": "root", "dates": [],
                "root_url": "https://invalid.test/other",
            },
        })
        self.tree["root/children"] = [asset("new")]
        await app.reconcile_once()
        self.assertEqual(self.calls, [])
        self.assertEqual(app._retained_assets(strict=True), {"retained"})
        self.assertEqual(await app.reconcile_once(), 1)

    async def test_storage_failure_replays_same_page_and_keeps_receipt(self):
        self.pages("root")
        self.tree["root/children"]["data"] = [asset("early")]
        with patch.object(app, "_save_state", side_effect=OSError("synthetic disk full")):
            await app.reconcile_once()
        self.assertFalse(app._load_state(strict=True).get("discovery_cursor"))
        self.assertEqual(app._retained_assets(strict=True), {"retained", "other"})
        self.calls.clear()
        await app.reconcile_once()
        self.assertEqual(self.calls[0], "root/children")
        self.assertEqual(app._pending_downloads(strict=True), {"early": "acct"})

    async def test_failed_prune_does_not_consume_memory_only_receipt(self):
        app._RETAINED_ASSETS.add("memory-only")
        with patch.object(app, "_save_state", side_effect=OSError("synthetic disk full")):
            await app._prune_retained_assets(set(), True)
        self.assertIn("memory-only", app._RETAINED_ASSETS)

    async def test_failed_file_page_checkpoint_cannot_claim_resume(self):
        self.setup_cameras(17)
        self.tree["cam-1/files"] = {
            "data": [asset("early")],
            "links": {"next": "?page=2"},
        }
        self.tree["cam-1/files?page=2"] = []
        with patch.object(app, "_save_state", side_effect=OSError("synthetic disk full")):
            await app.reconcile_once()
        self.assertFalse(app._load_state(strict=True).get("discovery_cursor"))
        self.assertNotIn(
            "reconcile_budget",
            [call.args[0] for call in app.notify_failure.await_args_list],
        )
        self.assertEqual(app._retained_assets(strict=True), {"retained", "other"})
        self.calls.clear()
        await app.reconcile_once()
        self.assertIn("cam-1/files", self.calls)
        self.assertEqual(app._pending_downloads(strict=True), {"early": "acct"})

    async def test_resumed_visit_revalidates_child_identity(self):
        self.setup_cameras(17)
        await app.reconcile_once()
        self.tree["stills/children"] = [folder("other-camera")]
        self.tree["other-camera/files"] = [asset("fresh")]
        await app.reconcile_once()
        self.assertEqual(app._retained_assets(strict=True), {"retained", "other"})
        self.assertNotIn("cam-17/files", self.calls)
        self.assertEqual(await app.reconcile_once(), 1)
        self.assertEqual(self.jobs, [("fresh", "acct")])
