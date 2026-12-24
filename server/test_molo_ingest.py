"""Comprehensive regression & fault-injection test suite for molo_ingest.py & yuyin_server.py.

Covers EVERY Codex P0/P1 finding plus real SIGKILL subprocess recovery and
3,600-chunk M1 WAL+fsync throughput benchmark:
- P0-1: New-device first crash before any sentence committed (no safe_end_ms jump)
- P0-2: Strict per-device FIFO (no overtaking on backoff) + isolated historical backfill
- P0-3: Persisted replay state across crash during ASR backoff (zero duplicate S1)
- P0-4: Unified unhandled-exception recovery (chunk + idle-flush) & explicit ownership
- P0-5: 1-chunk VAD pre-roll (last-220ms speech) + deterministic prefix-muting (0ms overlap)
- P0-6: SHA-256 content mismatch -> 409 (same byte length!), failed requeue, corrupt Opus frame
- P0-7: tidy() snapshot verification (no backfill deletion, no concurrent duplicate pass=2)
- P0-8: Single-instance flock guard & cross-midnight days_queue_summary overlap
- Real OS SIGKILL subprocess crash + WAL recovery test
- 3,600-chunk (~10h) M1 real WAL + fsync benchmark
"""
from __future__ import annotations

import asyncio
import json
import os
import shutil
import signal
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
import types
import unittest
from unittest import mock

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import molo_ingest  # noqa: E402


def pack_frames(frames: list[bytes]) -> bytes:
    return b"".join(struct.pack("<H", len(fr)) + fr for fr in frames)


class FakeRequest:
    def __init__(self, query: dict[str, str], body: bytes, headers: dict[str, str] | None = None):
        self.query = query
        self._body = body
        self.headers = headers or {}

    async def read(self) -> bytes:
        return self._body


class FakeVAD:
    """Deterministic fake VAD inspecting actual PCM amplitudes (verifies prefix-muting!)."""

    def __init__(self, script_fn):
        self._script_fn = script_fn
        self._speech_active = False
        self._queue: list[tuple[int, int, np.ndarray]] = []
        self._pending_tail: tuple[int, int] | None = None

    def is_speech_detected(self) -> bool:
        return self._speech_active

    def accept_chunk(self, start_ms: int, end_ms: int, pcm: np.ndarray):
        segs, active, tail = self._script_fn(start_ms, end_ms, self._pending_tail, pcm)
        self._speech_active = active
        self._pending_tail = tail
        for s_ms, e_ms in segs:
            self._queue.append((s_ms, e_ms, np.ones(16000, dtype=np.float32) * 0.1))

    def accept_waveform(self, _chunk):
        pass

    def flush(self):
        if self._pending_tail is not None:
            s_ms, e_ms = self._pending_tail
            self._queue.append((s_ms, e_ms, np.ones(16000, dtype=np.float32) * 0.1))
            self._pending_tail = None
        self._speech_active = False

    def pop_all(self):
        out = list(self._queue)
        self._queue.clear()
        return out


class FakeDecoder:
    def __init__(self, fail_magic: bytes | None = None):
        self.fail_magic = fail_magic

    def decode(self, frame: bytes) -> np.ndarray:
        return np.full(160, 1000, dtype=np.int16)

    def decode_checked(self, frame: bytes):
        if not frame:
            return np.zeros(160, dtype=np.int16)
        if self.fail_magic and frame == self.fail_magic:
            return None
        return np.full(160, 1000, dtype=np.int16)


class FakeSession:
    def __init__(self, device: str, script_fn, fail_magic: bytes | None = None):
        self.device = device
        self.end_ms = None
        self.timer = None
        self._script_fn = script_fn
        self._fail_magic = fail_magic
        self.rest = np.zeros(0, dtype=np.float32)
        self.fed = 0
        self.reset(0)

    def reset(self, start_ms: int):
        self.dec = FakeDecoder(self._fail_magic)
        self.vad = FakeVAD(self._script_fn)
        self.base_ms = start_ms
        self.rest = np.zeros(0, dtype=np.float32)
        self.fed = 0

    def feed(self, pcm: np.ndarray):
        dur_ms = len(pcm) * 1000 // 16000
        start_ms = self.end_ms if self.end_ms is not None else self.base_ms
        end_ms = start_ms + dur_ms
        self.vad.accept_chunk(start_ms, end_ms, pcm)

    def pop(self):
        return self.vad.pop_all()


def make_fake_srv(tmp_dir: str, vad_script_fn, tag_fn, transcribe_fn, fail_magic: bytes | None = None):
    db_path = os.path.join(tmp_dir, "yuyin.db")
    db = sqlite3.connect(db_path, timeout=15.0)
    db.execute("pragma journal_mode=WAL")
    db.executescript(
        """
        create table if not exists chunks(
            device text, start_ms integer, end_ms integer, frames integer,
            lost integer, bytes integer, received_ms integer,
            primary key(device, start_ms)
        );
        create table if not exists utt(
            id integer primary key, device text, start_ms integer, end_ms integer,
            text text, lang text, engine text, flags text, agree real, alt text,
            emotion text, event text, spk integer, who text, score real,
            pass integer, conf real, alt2 text
        );
        create table if not exists sound(
            device text, start_ms integer, end_ms integer,
            speech real, music real, top text, db real,
            primary key(device, start_ms)
        );
        """
    )
    db.commit()

    srv = types.SimpleNamespace()
    srv.DATA = tmp_dir
    srv.RATE = 16000
    srv.CONTIG_MS = 1500
    srv.FLUSH_AFTER = 12
    srv.SEG_GAP_MS = 120_000
    srv.TRUST = 0.8
    srv.SESSIONS = {}
    srv.STATE = {"me": True, "rebuild": None}
    srv.STATS = {"chunks": 0, "utt": 0, "skipped": 0, "final": 0, "started": time.time()}
    srv.INSERT_UTT = (
        "insert into utt(device,start_ms,end_ms,text,lang,engine,flags,agree,alt,"
        "emotion,event,spk,who,score,pass,conf,alt2) values(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)"
    )
    srv.db = db
    srv.log = lambda *a: None
    srv.Session = lambda dev: FakeSession(dev, vad_script_fn, fail_magic)
    srv.who_of = lambda p: p.get("who", "me")

    async def gate(http, device, start, end, samples):
        return True, {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

    srv.gate = gate
    srv.tag = tag_fn
    srv.transcribe = transcribe_fn
    return srv


class TestMoloIngestHardened(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="molo_ingest_test_")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_p0_1_first_crash_before_any_sentence_preserves_cross_chunk_speech(self):
        """P0-1: New device receives C1(buffered, 0 utt) + C2(pending), crashes, restarts -> 1 sentence!"""
        async def run():
            t0 = 1700000100000

            def vad_script(start_ms, end_ms, pending_tail, pcm):
                if start_ms == t0:
                    # Speech starts at 9.78s (last 220ms) — even is_speech_detected=False!
                    return ([], False, (t0 + 9780, t0 + 10000))
                if start_ms == t0 + 10000:
                    assert pending_tail is not None, "P0-1/P0-5 failed: pre-roll tail lost!"
                    return ([(pending_tail[0], t0 + 13000)], False, None)
                return ([], False, None)

            async def ok_tag(_h, _p):
                return {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

            async def ok_tr(_h, _s, trust=False):
                return [{"start": 0.0, "end": 3.0, "text": "跨包句子"}]

            body = pack_frames([b"\x11\x22"] * 1000)
            srv1 = make_fake_srv(self.tmp, vad_script, ok_tag, ok_tr)
            mgr1 = molo_ingest.AsyncIngestManager(srv1)
            try:
                await mgr1.handle_post_chunk(FakeRequest({"device": "newdev", "start_ms": str(t0)}, body))
                await mgr1.handle_post_chunk(FakeRequest({"device": "newdev", "start_ms": str(t0 + 10000), "final": "1"}, body))
                self.assertTrue(await mgr1.process_one({"http": None}))
                # C1 must remain buffered as 1-chunk pre-roll even with is_speech_detected=False!
                self.assertEqual(mgr1.status_summary()["buffered_chunks"], 1)
                self.assertEqual(mgr1._get_safe_end_ms("newdev"), 0)
            finally:
                mgr1.close()
                srv1.db.close()

            # Restart brand-new instance (simulate crash)
            srv2 = make_fake_srv(self.tmp, vad_script, ok_tag, ok_tr)
            mgr2 = molo_ingest.AsyncIngestManager(srv2)
            try:
                rec = mgr2.startup_recover()
                self.assertEqual(rec["recovered"], 1)
                # safe_end_ms MUST still be 0 (NOT 20s!)
                self.assertEqual(mgr2._get_safe_end_ms("newdev"), 0)
                self.assertTrue(await mgr2.process_one({"http": None}))
                self.assertTrue(await mgr2.process_one({"http": None}))
                utts = srv2.db.execute("select start_ms, text from utt").fetchall()
                self.assertEqual(utts, [(t0 + 9780, "跨包句子")])
                self.assertEqual(mgr2.status_summary()["pending_chunks"], 0)
            finally:
                mgr2.close()
                srv2.db.close()

        asyncio.run(run())


    def test_p0_2_strict_fifo_no_overtake_and_isolated_historical_backfill(self):
        """P0-2: Backoff on C1 blocks C2 (same dev), allows dev3; historical backfill survives retry."""
        async def run():
            t0 = 1700000200000
            fail_target = {"start_ms": t0, "remaining": 1}

            def vad_script(start_ms, end_ms, pending_tail, pcm):
                return ([(start_ms + 1000, start_ms + 3000)], False, None)

            async def ok_tag(_h, _p):
                return {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

            async def flaky_tr(_h, _s, trust=False):
                if fail_target["remaining"] > 0:
                    fail_target["remaining"] -= 1
                    return None
                return [{"start": 0.0, "end": 2.0, "text": "正常转写"}]

            body = pack_frames([b"\x22\x33"] * 1000)
            srv = make_fake_srv(self.tmp, vad_script, ok_tag, flaky_tr)
            mgr = molo_ingest.AsyncIngestManager(srv)
            try:
                await mgr.handle_post_chunk(FakeRequest({"device": "d1", "start_ms": str(t0)}, body))
                await mgr.handle_post_chunk(FakeRequest({"device": "d1", "start_ms": str(t0 + 10000), "final": "1"}, body))
                await mgr.handle_post_chunk(FakeRequest({"device": "d2", "start_ms": str(t0 + 20000), "final": "1"}, body))

                # d1 C1 fails and enters backoff
                self.assertTrue(await mgr.process_one({"http": None}))
                # Next pick MUST switch to d2, NEVER overtake with d1 C2!
                self.assertTrue(await mgr.process_one({"http": None}))
                utts = srv.db.execute("select device, start_ms from utt").fetchall()
                self.assertEqual(utts, [("d2", t0 + 21000)])
                # d1 C2 must still be blocked while d1 C1 is backing off
                self.assertFalse(await mgr.process_one({"http": None}))

                # Clear backoff -> d1 C1 then C2 process cleanly
                mgr.conn.execute("update chunk_queue set next_retry_ms=0")
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertEqual(mgr._get_safe_end_ms("d1"), t0 + 20000)

                # Now arrive a historical backfill chunk [t0 - 30s, t0 - 20s) on d1
                fail_target["remaining"] = 1
                await mgr.handle_post_chunk(
                    FakeRequest({"device": "d1", "start_ms": str(t0 - 30000), "final": "1"}, body)
                )
                # First try fails -> backoff
                self.assertTrue(await mgr.process_one({"http": None}))
                # Second try succeeds -> backfill MUST NOT be muted by safe_end_ms!
                mgr.conn.execute("update chunk_queue set next_retry_ms=0")
                self.assertTrue(await mgr.process_one({"http": None}))
                bf = srv.db.execute(
                    "select start_ms, text from utt where device='d1' and start_ms<?", (t0,)
                ).fetchall()
                self.assertEqual(bf, [(t0 - 29000, "正常转写")])
            finally:
                mgr.close()
                srv.db.close()

        asyncio.run(run())


    def test_p0_3_and_p0_5_restart_during_backoff_zero_duplicate_via_prefix_muting(self):
        """P0-3/P0-5: C1 emits S1[1s,5s), tail at 8s; C2 fails ASR -> restart -> prefix-muted replay -> ZERO dup."""
        async def run():
            t0 = 1700000300000
            tr_fail = {"on_c2": True}

            def vad_script(start_ms, end_ms, pending_tail, pcm):
                if start_ms == t0:
                    # Only emit S1[1s, 5s) if samples in [1s, 5s) are NON-ZERO (proving prefix-muting works!)
                    s1_energy = int(np.abs(pcm[16000:80000]).sum())
                    tail_energy = int(np.abs(pcm[128000:160000]).sum())
                    segs = [(t0 + 1000, t0 + 5000)] if s1_energy > 0 else []
                    tail = (t0 + 8000, t0 + 10000) if tail_energy > 0 else None
                    return (segs, tail is not None, tail)
                if start_ms == t0 + 10000:
                    assert pending_tail is not None
                    return ([(pending_tail[0], t0 + 13000)], False, None)
                return ([], False, None)

            async def ok_tag(_h, _p):
                return {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

            async def tr_fn(_h, _s, trust=False):
                if tr_fail["on_c2"] and srv_box["cur"].STATS["utt"] >= 1:
                    return None
                return [{"start": 0.0, "end": 4.0, "text": "一句"}]

            body = pack_frames([b"\x44\x55"] * 1000)
            srv1 = make_fake_srv(self.tmp, vad_script, ok_tag, tr_fn)
            srv_box = {"cur": srv1}
            mgr1 = molo_ingest.AsyncIngestManager(srv1)
            try:
                await mgr1.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                await mgr1.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0 + 10000), "final": "1"}, body))

                # C1 commits S1 [1s,5s) and stays buffered with per-chunk committed_samples = 5 * 16000 = 80000
                self.assertTrue(await mgr1.process_one({"http": None}))
                c1_comm = mgr1.conn.execute(
                    "select committed_samples from chunk_queue where device='2' and start_ms=?",
                    (t0,),
                ).fetchone()[0]
                self.assertEqual(c1_comm, 80000)

                # C2 fails ASR -> C1+C2 both requeued as pending with persisted replaying=1
                self.assertTrue(await mgr1.process_one({"http": None}))
            finally:
                # Crash & restart WHILE IN BACKOFF!
                mgr1.close()
                srv1.db.close()

            tr_fail["on_c2"] = False
            srv2 = make_fake_srv(self.tmp, vad_script, ok_tag, tr_fn)
            srv_box["cur"] = srv2
            mgr2 = molo_ingest.AsyncIngestManager(srv2)
            try:
                mgr2.startup_recover()
                mgr2.conn.execute("update chunk_queue set next_retry_ms=0")
                self.assertTrue(await mgr2.process_one({"http": None}))
                self.assertTrue(await mgr2.process_one({"http": None}))
                utts = srv2.db.execute("select start_ms from utt order by start_ms").fetchall()
                # Strictly [t0+1000, t0+8000] — S1 NEVER duplicated, S2 NEVER lost!
                self.assertEqual([u[0] for u in utts], [t0 + 1000, t0 + 8000])
                self.assertEqual(mgr2.status_summary()["pending_chunks"], 0)
            finally:
                mgr2.close()
                srv2.db.close()

        asyncio.run(run())


    def test_p0_4_unhandled_exceptions_in_worker_and_idle_flush_recover_cleanly(self):
        """P0-4: Unexpected ValueError on C1 or RuntimeError on idle flush must NEVER lose chunks."""
        async def run():
            t0 = 1700000400000
            boom = {"chunk1": True, "idle": True}

            def vad_script(start_ms, end_ms, pending_tail, pcm):
                if start_ms == t0:
                    # Only emit S1 if prefix [1s, 4s) has non-zero energy (proves prefix-muting on replay!)
                    s1_energy = int(np.abs(pcm[16000:64000]).sum())
                    return ([(t0 + 1000, t0 + 4000)] if s1_energy > 0 else [], False, None)
                if start_ms == t0 + 10000:
                    return ([], True, (t0 + 18000, t0 + 20000))
                return ([], False, None)

            async def ok_tag(_h, _p):
                return {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

            async def boom_tr(_h, _s, trust=False):
                if boom["chunk1"]:
                    boom["chunk1"] = False
                    raise ValueError("malformed JSON payload")
                if boom["idle"] and srv.STATS["utt"] >= 1:
                    boom["idle"] = False
                    raise RuntimeError("transient socket boom")
                return [{"start": 0.0, "end": 2.0, "text": "恢复成功"}]

            body = pack_frames([b"\x55\x66"] * 1000)
            srv = make_fake_srv(self.tmp, vad_script, ok_tag, boom_tr)
            srv.FLUSH_AFTER = 0.01
            mgr = molo_ingest.AsyncIngestManager(srv)
            try:
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0 + 10000)}, body))

                # C1 raises ValueError -> requeued with backoff, C2 cannot overtake or delete C1!
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertFalse(await mgr.process_one({"http": None}))
                self.assertIn("ValueError", mgr.status_summary()["worker_last_error"])

                # Retry succeeds for C1 & C2 (C2 leaves tail for idle flush)
                mgr.conn.execute("update chunk_queue set next_retry_ms=0")
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertTrue(await mgr.process_one({"http": None}))
                await asyncio.sleep(0.02)

                # Idle flush raises RuntimeError -> uncommitted buffered tail (C1+C2) requeued, NOT lost!
                await mgr._flush_idle_sessions({"http": None})
                self.assertEqual(mgr.status_summary()["queued_chunks"], 2)

                # Retry C1 (prefix-muted up to t0+4000 -> S1 not duplicated!) + C2 + idle flush succeeds
                mgr.conn.execute("update chunk_queue set next_retry_ms=0")
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertTrue(await mgr.process_one({"http": None}))
                await asyncio.sleep(0.02)
                await mgr._flush_idle_sessions({"http": None})

                utts = srv.db.execute("select start_ms from utt order by start_ms").fetchall()
                self.assertEqual([u[0] for u in utts], [t0 + 1000, t0 + 18000])
                self.assertEqual(mgr.status_summary()["pending_chunks"], 0)
            finally:
                mgr.close()
                srv.db.close()

        asyncio.run(run())


    def test_p0_6_sha256_same_length_mismatch_409_failed_requeue_and_corrupt_opus(self):
        """P0-6: Same byte length + different content -> 409; failed chunk requeues on matching resend; corrupt Opus -> failed."""
        async def run():
            t0 = 1700000500000

            async def ok_tag(_h, _p):
                return {"speech": 0.9, "music": 0.0, "top": "Speech", "db": -30.0}

            async def ok_tr(_h, _s, trust=False):
                return []

            srv = make_fake_srv(self.tmp, lambda s, e, t, p: ([], False, None), ok_tag, ok_tr, fail_magic=b"\xde\xad")
            mgr = molo_ingest.AsyncIngestManager(srv)
            try:
                body_a = pack_frames([b"\xaa\xbb"] * 1000)
                body_b = pack_frames([b"\xcc\xdd"] * 1000)  # EXACT SAME byte length as body_a!
                self.assertEqual(len(body_a), len(body_b))

                r1 = await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body_a))
                self.assertEqual(r1.status, 200)

                # Same length, different content -> MUST return 409!
                r_conflict = await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body_b))
                self.assertEqual(r_conflict.status, 409)

                # Mark failed -> exact matching resend requeues it cleanly
                mgr._mark_failed("2", t0, "simulated_failure")
                r_requeue = await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body_a))
                self.assertEqual(r_requeue.status, 200)
                self.assertTrue(json.loads(r_requeue.text)["requeued"])
                self.assertEqual(mgr.status_summary()["failed_chunks"], 0)

                # Corrupt Opus frame -> fails with corrupt_opus_frame instead of silent zeros
                bad_opus = pack_frames([b"\xde\xad"] * 1000)
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0 + 20000)}, bad_opus))
                mgr.conn.execute("delete from chunk_queue where start_ms=?", (t0,))
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertEqual(mgr.status_summary()["failed_chunks"], 1)
                self.assertEqual(mgr.status_summary()["worker_last_error"], "corrupt_opus_frame")

                # Single-instance lock blocks second instance
                mgr.acquire_instance_lock()
                mgr_dup = molo_ingest.AsyncIngestManager(srv)
                try:
                    with self.assertRaises(RuntimeError):
                        mgr_dup.acquire_instance_lock()
                finally:
                    mgr_dup.close()
            finally:
                mgr.close()
                srv.db.close()

        asyncio.run(run())


    def test_p0_7_tidy_snapshot_id_reuse_corrupt_redo_rebuild_and_keep_raw_tx(self):
        """P0-D, P0-E, P0-F, P0-7, P0-8: Real yuyin_server tidy/redo/rebuild/keep_raw fault injection."""
        code = r"""
import asyncio, errno, json, os, sys, tempfile
from unittest import mock
tmp = tempfile.mkdtemp(prefix="yuyin_v2_test_")
os.environ["YUYIN_DATA"] = tmp
sys.path.insert(0, os.path.abspath("/Users/fengjianfa/Projects/yuyin/server"))
import yuyin_server as ys

async def main():
    t0 = 1700000600000
    # 1. Backfill B inserted during tidy() second_opinion must NOT be deleted
    for s, e, txt in [(t0, t0+2000, "A"), (t0+6000, t0+8000, "C")]:
        ys.db.execute(ys.INSERT_UTT, ("D", s, e, txt, "zh", "qwen", "", 0.4, None, None, None, 0, "me", 0.9, 1, None, None, ys.new_utt_ver()))
    ys.db.commit()

    inserted = {"done": False}
    async def fake_second(_http, _pcm):
        if not inserted["done"]:
            inserted["done"] = True
            ys.db.execute(ys.INSERT_UTT, ("D", t0+3000, t0+5000, "B", "zh", "qwen", "", 0.9, None, None, None, 0, "me", 0.9, 1, None, None, ys.new_utt_ver()))
            ys.db.commit()
        return "A"

    ys.clip = lambda a, b, dev=None: ys.np.ones(16000, dtype=ys.np.int16) * 100
    ys.second_opinion = fake_second
    await ys.tidy({"http": None}, "D", t0, t0 + 6000)
    rows = ys.db.execute("select text, pass from utt where device='D' order by start_ms").fetchall()
    assert ("B", 1) in rows, f"Backfill B was deleted by tidy! rows={rows}"

    # 2. P0-D: SQLite ID reuse between tidy() snapshot and commit must NOT overwrite NEW with OLD!
    ys.db.execute("delete from utt")
    ys.db.execute(ys.INSERT_UTT, ("DR", t0, t0+2000, "OLD", "zh", "qwen", "", 0.4, None, None, None, 0, "me", 0.9, 1, None, None, ys.new_utt_ver()))
    ys.db.commit()
    old_id = ys.db.execute("select id from utt where device='DR'").fetchone()[0]

    async def reuse_id_second(_http, _pcm):
        # Simulate redo() deleting id=old_id and inserting NEW reusing the EXACT same id!
        ys.db.execute("delete from utt where id=?", (old_id,))
        ys.db.execute(
            "insert into utt(id,device,start_ms,end_ms,text,lang,engine,flags,agree,alt,emotion,event,spk,who,score,pass,conf,alt2,ver) "
            "values(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (old_id, "DR", t0, t0+2000, "NEW", "zh", "qwen", "", 0.4, None, None, None, 0, "me", 0.9, 1, None, None, ys.new_utt_ver()),
        )
        ys.db.commit()
        return "OLD"

    ys.second_opinion = reuse_id_second
    await ys.tidy({"http": None}, "DR", t0, t0)
    dr_rows = ys.db.execute("select id, text, pass from utt where device='DR'").fetchall()
    assert dr_rows == [(old_id, "NEW", 1)], f"P0-D failed: tidy overwrote NEW on ID reuse! {dr_rows}"

    # 3. P0-E: Corrupt .opk during redo() preserves existing pass=2 transcript; rebuild exception resets running=False
    ys.db.execute("delete from utt")
    ys.db.execute(ys.INSERT_UTT, ("DC", t0, t0+2000, "ORIGINAL", "zh", "qwen", "", 0.9, None, None, None, 0, "me", 0.9, 2, 0.95, None, ys.new_utt_ver()))
    ys.db.execute("insert into chunks values('DC', ?, ?, 1000, 0, 100, ?)", (t0, t0+10000, t0))
    ys.db.commit()
    p = ys.molo_ingest.chunk_path(tmp, "DC", t0)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "wb") as f:
        f.write(b"\x04\x00\xff\xff\xff\xff" * 1000)  # bad opus frames or truncated
    n_redo = await ys.redo({"http": None}, "DC", t0, t0 + 10000)
    assert n_redo == 0, f"Corrupt redo should return 0, got {n_redo}"
    dc_rows = ys.db.execute("select text, pass from utt where device='DC'").fetchall()
    assert dc_rows == [("ORIGINAL", 2)], f"P0-E failed: original deleted! {dc_rows}"

    with mock.patch.object(ys, "load_streams", side_effect=RuntimeError("boom")):
        await ys.rebuild({"http": None}, t0, t0 + 10000)
    assert ys.STATE["rebuild"]["running"] is False, "P0-E failed: rebuild running stuck True!"

    # 4. P0-F: keep_raw() raising ENOSPC inside post_track() MUST roll back db.in_transaction
    class TrackReq:
        async def read(self):
            return json.dumps({"device": "DT", "points": [{"t": t0, "lat": 31.2, "lon": 121.4}]}).encode()
    with mock.patch("builtins.open", side_effect=OSError(errno.ENOSPC, "No space left")):
        try:
            await ys.post_track(TrackReq())
            raise AssertionError("Expected ENOSPC")
        except OSError:
            pass
    assert not ys.db.in_transaction, "P0-F failed: db.in_transaction leaked after keep_raw ENOSPC!"
    assert ys.db.execute("select count(*) from track where device='DT'").fetchone()[0] == 0

    # 5. P0-8: post_label 404 leaves db.in_transaction == False
    class LabelReq:
        async def json(self):
            return {"id": 999999, "a": t0, "b": t0 + 5000, "source": "real", "wear": "outside"}
    resp = await ys.post_label(LabelReq())
    assert resp.status == 404 and not ys.db.in_transaction

    # 6. P0-E v3/v4: Half-open [a, b) boundary AND filler-only redo preserves original pass=2!
    ys.db.execute("delete from utt")
    ys.db.execute("delete from chunks")
    ys.db.execute(ys.INSERT_UTT, ("DB", t0 + 10000, t0 + 12000, "BOUNDARY_KEEP", "zh", "qwen", "", 0.9, None, None, None, 0, "me", 0.9, 2, 0.95, None, ys.new_utt_ver()))
    ys.db.execute(ys.INSERT_UTT, ("DF", t0 + 1000, t0 + 3000, "ORIG_FINAL", "zh", "qwen", "", 0.9, None, None, None, 0, "me", 0.9, 2, 0.95, None, ys.new_utt_ver()))
    ys.db.commit()
    await ys.redo({"http": None}, "DB", t0, t0 + 10000)
    b_rows = ys.db.execute("select text from utt where device='DB'").fetchall()
    assert b_rows == [("BOUNDARY_KEEP",)], f"Boundary utterance lost: {b_rows}"

    # Filler-only ("嗯") redo must NOT delete ORIG_FINAL!
    orig_load = ys.load_streams
    orig_drain = ys.drain
    async def filler_drain(_app, _ses, pas=1, sink=None):
        if sink is not None and not sink:
            sink.append(("DF", t0 + 1000, t0 + 2000, "嗯", "zh", "qwen", "", 0.9, None, None, None, 0, "me", 0.9, pas, None, None, ys.new_utt_ver()))
        return 1
    ys.load_streams = lambda a, b, dev=None, strict=False: [("DF", t0, ys.np.zeros(160000, dtype=ys.np.int16))]
    ys.drain = filler_drain
    try:
        n_f = await ys.redo({"http": None}, "DF", t0, t0 + 10000)
        assert n_f == 0, f"Filler-only redo should return 0, got {n_f}"
        df_rows = ys.db.execute("select text, pass from utt where device='DF'").fetchall()
        assert df_rows == [("ORIG_FINAL", 2)], f"P0-E v4 failed: filler redo wiped ORIG_FINAL! {df_rows}"
    finally:
        ys.load_streams = orig_load
        ys.drain = orig_drain

    # 7. P0-F v3: Real aiohttp middleware dispatch through guard()!
    from aiohttp import web
    from aiohttp.test_utils import TestClient, TestServer
    app = web.Application(middlewares=[ys.guard])
    app.add_routes([
        web.get("/health", ys.health),
        web.get("/v1/status", ys.get_status),
        web.post("/v1/chunks", ys.post_chunk),
    ])
    async with TestClient(TestServer(app)) as cli:
        r_h = await cli.get("/health")
        assert r_h.status == 200, f"/health failed: {r_h.status}"
        r_u = await cli.post("/v1/chunks")
        assert r_u.status == 401, f"unauth /v1/chunks expected 401, got {r_u.status}"
        r_s = await cli.get("/v1/status", headers={"Authorization": f"Bearer {ys.TOKEN}"})
        assert r_s.status == 200, f"auth /v1/status failed: {r_s.status}"
    print("ALL_SERVER_P0_OK")

asyncio.run(main())
"""
        proc = subprocess.run(
            [sys.executable, "-c", code],
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(proc.returncode, 0, f"stdout={proc.stdout}\nstderr={proc.stderr}")
        self.assertIn("ALL_SERVER_P0_OK", proc.stdout)

    def test_p0_a_multi_chunk_backfill_retry_zero_duplicates(self):
        """P0-A: Live at 60s; backfill C1[0,10)+C2[10,20); C1 commits S1, C2 fails -> replay -> ZERO dup."""
        async def run():
            t0 = 1700000800000
            fail_c2 = {"flag": True}

            def vad_script(start_ms, end_ms, pending_tail, pcm):
                # Emit at start_ms + 1000 ONLY if [1s, 3s) has non-zero energy
                energy = int(np.abs(pcm[16000:48000]).sum())
                if energy > 0:
                    return ([(start_ms + 1000, start_ms + 3000)], False, None)
                return ([], False, None)

            async def ok_tag(_h, _p):
                return {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

            async def tr_fn(_h, _s, trust=False):
                # Fail on backfill C2 first attempt
                if fail_c2["flag"] and srv.STATS["utt"] == 2:
                    fail_c2["flag"] = False
                    return None
                return [{"start": 0.0, "end": 2.0, "text": "句子"}]

            body = pack_frames([b"\x12\x34"] * 1000)
            srv = make_fake_srv(self.tmp, vad_script, ok_tag, tr_fn)
            mgr = molo_ingest.AsyncIngestManager(srv)
            try:
                # 1. Live chunk at 50s–60s finishes
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0 + 50000), "final": "1"}, body))
                self.assertTrue(await mgr.process_one({"http": None}))

                # 2. Multi-chunk backfill C1[0,10) + C2[10,20) arrives
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0 + 10000), "final": "1"}, body))

                # C1 commits S1[1000] and stays buffered with committed_until_ms = t0 + 3000
                self.assertTrue(await mgr.process_one({"http": None}))
                # C2 fails ASR -> C1+C2 requeued
                self.assertTrue(await mgr.process_one({"http": None}))

                # Replay C1 (prefix-muted -> S1 NOT duplicated!) + C2
                mgr.conn.execute("update chunk_queue set next_retry_ms=0")
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertTrue(await mgr.process_one({"http": None}))

                starts = [r[0] - t0 for r in srv.db.execute("select start_ms from utt order by start_ms").fetchall()]
                self.assertEqual(starts, [1000, 11000, 51000])
                self.assertEqual(mgr.status_summary()["pending_chunks"], 0)
            finally:
                mgr.close()
                srv.db.close()

        asyncio.run(run())


    def test_p0_b_late_arrival_before_live_flush_survives_retry_without_muting(self):
        """P0-B: Live C2[50,60) buffered; late C1[0,10) arrives; C2 flushes; C1 fails once -> retries cleanly!"""
        async def run():
            t0 = 1700000900000
            fail_c1 = {"flag": True}

            def vad_script(start_ms, end_ms, pending_tail, pcm):
                energy = int(np.abs(pcm[16000:48000]).sum())
                return ([(start_ms + 1000, start_ms + 3000)], False, None) if energy > 0 else ([], False, None)

            async def ok_tag(_h, _p):
                return {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

            async def tr_fn(_h, _s, trust=False):
                if fail_c1["flag"] and srv.STATS["utt"] >= 1:
                    fail_c1["flag"] = False
                    return None
                return [{"start": 0.0, "end": 2.0, "text": "迟到句"}]

            body = pack_frames([b"\x56\x78"] * 1000)
            srv = make_fake_srv(self.tmp, vad_script, ok_tag, tr_fn)
            mgr = molo_ingest.AsyncIngestManager(srv)
            try:
                # Live C2[50,60) processed but NOT flushed yet (safe_end_ms still 0!)
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0 + 50000)}, body))
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertEqual(mgr._get_safe_end_ms("2"), 0)

                # Late C1[0,10) arrives -> worker flushes C2 (gap!) then tries C1 (fails once)
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0), "final": "1"}, body))
                self.assertTrue(await mgr.process_one({"http": None}))

                # Retry C1 -> MUST NOT be muted by C2's live watermark!
                mgr.conn.execute("update chunk_queue set next_retry_ms=0")
                self.assertTrue(await mgr.process_one({"http": None}))

                starts = [r[0] - t0 for r in srv.db.execute("select start_ms from utt order by start_ms").fetchall()]
                self.assertEqual(starts, [1000, 51000])
                self.assertEqual(mgr.status_summary()["pending_chunks"], 0)
            finally:
                mgr.close()
                srv.db.close()

        asyncio.run(run())


    def test_p0_c_recovery_tx_failure_self_heals_without_restart(self):
        """P0-C: If _schedule_retry DB tx fails leaving C1 in 'processing', next process_one self-heals!"""
        async def run():
            t0 = 1700000950000
            fail_once = {"tr": True}

            def vad_script(start_ms, end_ms, pending_tail, pcm):
                return ([(start_ms + 1000, start_ms + 3000)], False, None)

            async def ok_tag(_h, _p):
                return {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

            async def tr_fn(_h, _s, trust=False):
                if fail_once["tr"]:
                    fail_once["tr"] = False
                    return None
                return [{"start": 0.0, "end": 2.0, "text": "自愈成功"}]

            body = pack_frames([b"\x78\x9a"] * 1000)
            srv = make_fake_srv(self.tmp, vad_script, ok_tag, tr_fn)
            mgr = molo_ingest.AsyncIngestManager(srv)
            try:
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0 + 10000), "final": "1"}, body))

                # Inject transient lock failure INSIDE _schedule_retry -> leaves C1 stranded in 'processing'!
                with mock.patch.object(mgr, "_schedule_retry", side_effect=sqlite3.OperationalError("database is locked")):
                    self.assertTrue(await mgr.process_one({"http": None}))

                st_mid = mgr.status_summary()
                self.assertEqual(st_mid["processing_chunks"], 1)

                # Once lock clears, WITHOUT restarting server, worker self-heals and drains both chunks!
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertTrue(await mgr.process_one({"http": None}))
                starts = [r[0] - t0 for r in srv.db.execute("select start_ms from utt order by start_ms").fetchall()]
                self.assertEqual(starts, [1000, 11000])
                self.assertEqual(mgr.status_summary()["pending_chunks"], 0)
            finally:
                mgr.close()
                srv.db.close()

        asyncio.run(run())


    def test_p0_c_v3_orphan_buffered_idle_flush_lock_self_heals(self):
        """P0-C v3: Idle flush recovery tx hits DB lock leaving orphan `buffered` -> self-heals without losing tail!"""
        async def run():
            t0 = 1700000960000
            fail_idle = {"flag": True}

            def vad_script(start_ms, end_ms, pending_tail, pcm):
                if start_ms == t0:
                    return ([], True, (t0 + 8000, t0 + 10000))
                if start_ms == t0 + 10000:
                    segs = [(pending_tail[0], t0 + 13000)] if pending_tail else []
                    segs.append((t0 + 18000, t0 + 20000))
                    return (segs, False, None)
                return ([], False, None)

            async def ok_tag(_h, _p):
                return {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

            async def tr_fn(_h, _s, trust=False):
                if fail_idle["flag"]:
                    fail_idle["flag"] = False
                    return None
                return [{"start": 0.0, "end": 2.0, "text": "保住尾句"}]

            body = pack_frames([b"\x78\x9a"] * 1000)
            srv = make_fake_srv(self.tmp, vad_script, ok_tag, tr_fn)
            srv.FLUSH_AFTER = 0.01
            mgr = molo_ingest.AsyncIngestManager(srv)
            try:
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                self.assertTrue(await mgr.process_one({"http": None}))  # C1 -> buffered
                await asyncio.sleep(0.02)

                # Idle flush fails ASR AND recovery tx hits DB lock -> Session destroyed while C1 remains `buffered`!
                with mock.patch.object(mgr, "_schedule_retry", side_effect=sqlite3.OperationalError("locked")):
                    srv.SESSIONS.pop("2", None)  # Simulate _schedule_retry popping Session before failing DB tx
                    # Re-create session to enter idle flush, then destroy inside side_effect
                    srv.SESSIONS["2"] = FakeSession("2", vad_script)
                    srv.SESSIONS["2"].end_ms = t0 + 10000
                    srv.SESSIONS["2"].vad._pending_tail = (t0 + 8000, t0 + 10000)
                    def pop_and_fail(*_a, **_kw):
                        srv.SESSIONS.pop("2", None)
                        raise sqlite3.OperationalError("database is locked")
                    with mock.patch.object(mgr, "_schedule_retry", side_effect=pop_and_fail):
                        await mgr._flush_idle_sessions({"http": None})

                self.assertEqual(mgr.status_summary()["buffered_chunks"], 1)
                self.assertNotIn("2", srv.SESSIONS)

                # Now C2 arrives; lock is cleared -> _self_heal_stranded MUST recover C1 BEFORE C2!
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0 + 10000), "final": "1"}, body))
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertTrue(await mgr.process_one({"http": None}))
                starts = [r[0] - t0 for r in srv.db.execute("select start_ms from utt order by start_ms").fetchall()]
                self.assertEqual(starts, [8000, 18000])
                self.assertEqual(mgr.status_summary()["pending_chunks"], 0)
            finally:
                mgr.close()
                srv.db.close()

        asyncio.run(run())


    def test_p0_a_v3_contig_clock_drift_sample_exact_commit(self):
        """P0-A v3: Chunks at 0s, 11s, 21s (1s CONTIG_MS gap) -> sample-exact committed_samples prevents duplicate."""
        async def run():
            t0 = 1700000970000
            fail_c3 = {"flag": True}

            # Simulate real Session VAD timeline: base_ms + cumulative samples (ignoring 1s gap between 0s and 11s!)
            class DriftSession:
                def __init__(self, device):
                    self.device = device
                    self.end_ms = None
                    self.base_ms = 0
                    self.dec = FakeDecoder()
                    self.rest = np.zeros(0, dtype=np.float32)
                    self.fed = 0
                    self._q = []

                def reset(self, start_ms):
                    self.base_ms = start_ms
                    self.fed = 0
                    self._q = []

                def feed(self, pcm):
                    # Chunk fed at VAD sample offset self.fed .. self.fed + len(pcm)
                    chunk_idx = self.fed // 160000
                    # Emit speech at [1s, 3s) within chunk 0, [1s, 3s) within chunk 1, [2s, 4s) within chunk 2
                    # ONLY if those samples in pcm are non-zero!
                    if chunk_idx == 0 and int(np.abs(pcm[16000:48000]).sum()) > 0:
                        self._q.append((self.base_ms + 1000, self.base_ms + 3000, np.ones(32000, dtype=np.float32)))
                    elif chunk_idx == 1:
                        # Notice: chunk 1 starts at 11s wall-clock, but VAD sample offset is 10s!
                        # Its [0..3s) in chunk 1 = VAD [10s..13s) = wall [10s..13s) in Session timeline!
                        if int(np.abs(pcm[16000:48000]).sum()) > 0:
                            self._q.append((self.base_ms + 11000, self.base_ms + 13000, np.ones(32000, dtype=np.float32)))
                    elif chunk_idx == 2 and int(np.abs(pcm[32000:64000]).sum()) > 0:
                        self._q.append((self.base_ms + 22000, self.base_ms + 24000, np.ones(32000, dtype=np.float32)))
                    self.fed += len(pcm)

                def pop(self):
                    out = list(self._q)
                    self._q.clear()
                    return out

                class _V:
                    def flush(self): pass
                vad = _V()

            async def ok_tag(_h, _p):
                return {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

            async def tr_fn(_h, _s, trust=False):
                if fail_c3["flag"] and srv.STATS["utt"] == 2:
                    fail_c3["flag"] = False
                    return None
                return [{"start": 0.0, "end": 2.0, "text": "漂移测试"}]

            body = pack_frames([b"\xab\xcd"] * 1000)
            srv = make_fake_srv(self.tmp, None, ok_tag, tr_fn)
            srv.Session = lambda dev: DriftSession(dev)
            mgr = molo_ingest.AsyncIngestManager(srv)
            try:
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0 + 11000)}, body))
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0 + 21000), "final": "1"}, body))

                self.assertTrue(await mgr.process_one({"http": None}))  # C1
                self.assertTrue(await mgr.process_one({"http": None}))  # C2 (committed_samples MUST be 3*16000=48000!)
                c2_comm = mgr.conn.execute(
                    "select committed_samples from chunk_queue where device='2' and start_ms=?",
                    (t0 + 11000,),
                ).fetchone()[0]
                self.assertEqual(c2_comm, 48000, f"Expected 48000 samples (3s), got {c2_comm}")

                # C3 fails once -> replays C2 (muted 0..3s -> NO duplicate!) + C3
                self.assertTrue(await mgr.process_one({"http": None}))
                mgr.conn.execute("update chunk_queue set next_retry_ms=0")
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertTrue(await mgr.process_one({"http": None}))

                utts = srv.db.execute("select start_ms - ? from utt order by start_ms", (t0,)).fetchall()
                self.assertEqual([u[0] for u in utts], [1000, 11000, 22000])
                self.assertEqual(mgr.status_summary()["pending_chunks"], 0)
            finally:
                mgr.close()
                srv.db.close()

        asyncio.run(run())


    def test_p0_g_dir_fsync_failure_never_returns_200_and_active_repair_no_double_consume(self):
        """P0-G: _fsync_dir EIO -> 500, ENOSPC -> 507; repairing missing buffered file does NOT double-consume."""
        async def run():
            t0 = 1700000980000

            def vad_script(start_ms, end_ms, pending_tail, pcm):
                return ([(start_ms + 1000, start_ms + 3000)], False, None)

            async def ok_tag(_h, _p):
                return {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

            async def ok_tr(_h, _s, trust=False):
                return [{"start": 0.0, "end": 2.0, "text": "唯一消费"}]

            body = pack_frames([b"\x9a\xbc"] * 1000)
            srv = make_fake_srv(self.tmp, vad_script, ok_tag, ok_tr)
            mgr = molo_ingest.AsyncIngestManager(srv)
            try:
                # 1. Directory fsync EIO on grandparent (new day dir) -> BOTH consecutive attempts MUST return 500!
                chunks_root = os.path.join(self.tmp, "chunks")
                def fail_grandparent(d):
                    if os.path.normpath(d) == os.path.normpath(chunks_root):
                        raise OSError(5, "grandparent EIO")
                with mock.patch.object(molo_ingest, "_fsync_dir", side_effect=fail_grandparent):
                    r_gp1 = await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                    r_gp2 = await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                self.assertEqual(r_gp1.status, 500)
                self.assertEqual(r_gp2.status, 500)
                self.assertEqual(mgr.pending_count(), 0)

                # 2. Directory fsync ENOSPC -> MUST return 507!
                with mock.patch.object(molo_ingest, "_fsync_dir", side_effect=OSError(28, "No space left")):
                    r_sp = await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                self.assertEqual(r_sp.status, 507)

                # 3. Normal enqueue C1 -> buffered; delete C1 .opk and re-upload -> repaired WITHOUT resetting to pending!
                r_ok = await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                self.assertEqual(r_ok.status, 200)
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertEqual(mgr.status_summary()["buffered_chunks"], 1)

                p = molo_ingest.chunk_path(self.tmp, "2", t0)
                os.remove(p)
                # Persistent EIO on repeated repair MUST keep returning 500 (even if queue later empties!)
                with mock.patch.object(molo_ingest, "_fsync_dir", side_effect=OSError(5, "persistent EIO")):
                    r_rep_eio1 = await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                    r_rep_eio2 = await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                self.assertEqual(r_rep_eio1.status, 500)
                self.assertEqual(r_rep_eio2.status, 500)
                # Even if chunk_queue row was drained while dir_synced=0 & file missing, retry still enforces sync!
                mgr.conn.execute("delete from chunk_queue where device='2' and start_ms=?", (t0,))
                with mock.patch.object(molo_ingest, "_fsync_dir", side_effect=OSError(5, "persistent EIO")):
                    r_rep_eio3 = await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                self.assertEqual(r_rep_eio3.status, 500)
                # Re-insert buffered row to test normal active repair path
                mgr.conn.execute(
                    "insert into chunk_queue(device,start_ms,end_ms,frames,lost,bytes,final,sha256,committed_samples,replaying,enqueued_ms,state,attempts,next_retry_ms,last_error) "
                    "values('2', ?, ?, 1000, 0, ?, 0, '', 0, 0, ?, 'buffered', 0, 0, null)",
                    (t0, t0 + 10000, len(body), t0),
                )

                r_rep = await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0)}, body))
                self.assertEqual(r_rep.status, 200)
                self.assertTrue(os.path.isfile(p))
                # Must STILL be buffered (NOT pending) so active Session never double-consumes!
                self.assertEqual(mgr.status_summary()["buffered_chunks"], 1)
                self.assertEqual(mgr.status_summary()["queued_chunks"], 0)
                # Next chunk C2 finishes stream -> strictly 2 utterances (no duplicate C1!)
                await mgr.handle_post_chunk(FakeRequest({"device": "2", "start_ms": str(t0 + 10000), "final": "1"}, body))
                self.assertTrue(await mgr.process_one({"http": None}))
                starts = [r[0] - t0 for r in srv.db.execute("select start_ms from utt order by start_ms").fetchall()]
                self.assertEqual(starts, [1000, 11000])

                # 4. Recreated day dir after rmdir MUST re-sync grandparent (never return 200 on grandparent EIO!)
                day_dir = os.path.dirname(p)
                shutil.rmtree(day_dir)
                with mock.patch.object(molo_ingest, "_fsync_dir", side_effect=fail_grandparent):
                    r_recreate = await mgr.handle_post_chunk(
                        FakeRequest({"device": "2", "start_ms": str(t0 + 20000), "final": "1"}, body)
                    )
                self.assertEqual(r_recreate.status, 500)
            finally:
                mgr.close()
                srv.db.close()

        asyncio.run(run())


    def test_real_sigkill_subprocess_recovery(self):
        """Real OS SIGKILL mid-processing on real disk WAL DB -> restart recovers 100% cleanly."""
        worker_script = f"""
import asyncio, os, signal, sqlite3, struct, sys, time, types
import numpy as np
sys.path.insert(0, {HERE!r})
import molo_ingest, test_molo_ingest as tmi

tmp = {self.tmp!r}
t0 = 1700000700000
def vad_script(start_ms, end_ms, pending_tail, pcm):
    if start_ms == t0:
        return ([], True, (t0 + 8000, t0 + 10000))
    if start_ms == t0 + 10000:
        assert pending_tail is not None
        return ([(pending_tail[0], t0 + 13000)], False, None)
    return ([], False, None)

async def ok_tag(_h, _p):
    return {{"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}}

async def slow_tr(_h, _s, trust=False):
    await asyncio.sleep(5)
    return [{{"start": 0.0, "end": 4.0, "text": "sigkill测试"}}]

async def main():
    srv = tmi.make_fake_srv(tmp, vad_script, ok_tag, slow_tr)
    mgr = molo_ingest.AsyncIngestManager(srv)
    mgr.acquire_instance_lock()
    body = tmi.pack_frames([b"\\x77\\x88"] * 1000)
    await mgr.handle_post_chunk(tmi.FakeRequest({{"device": "2", "start_ms": str(t0)}}, body))
    await mgr.handle_post_chunk(tmi.FakeRequest({{"device": "2", "start_ms": str(t0 + 10000), "final": "1"}}, body))
    await mgr.process_one({{"http": None}})  # C1 -> buffered
    print("READY_TO_KILL", flush=True)
    await mgr.process_one({{"http": None}})  # Blocks inside slow_tr on C2 (state='processing')

asyncio.run(main())
"""
        proc = subprocess.Popen(
            [sys.executable, "-u", "-c", worker_script],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            line = proc.stdout.readline().strip()
            if line != "READY_TO_KILL":
                self.fail(f"Expected READY_TO_KILL, got {line!r}, stderr={proc.stderr.read()}")
            time.sleep(0.15)  # Ensure C2 entered 'processing'
            os.kill(proc.pid, signal.SIGKILL)
            proc.wait(timeout=5)
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.stdout.close()
            proc.stderr.close()

        # Recover in a fresh process/manager on the exact same WAL database
        async def recover_and_verify():
            t0 = 1700000700000

            def vad_script(start_ms, end_ms, pending_tail, pcm):
                if start_ms == t0:
                    return ([], True, (t0 + 8000, t0 + 10000))
                if start_ms == t0 + 10000:
                    assert pending_tail is not None
                    return ([(pending_tail[0], t0 + 13000)], False, None)
                return ([], False, None)

            async def ok_tag(_h, _p):
                return {"speech": 0.95, "music": 0.0, "top": "Speech", "db": -25.0}

            async def ok_tr(_h, _s, trust=False):
                return [{"start": 0.0, "end": 4.0, "text": "sigkill恢复成功"}]

            srv = make_fake_srv(self.tmp, vad_script, ok_tag, ok_tr)
            mgr = molo_ingest.AsyncIngestManager(srv)
            try:
                mgr.acquire_instance_lock()
                rec = mgr.startup_recover()
                self.assertGreaterEqual(rec["recovered"], 1)
                self.assertTrue(await mgr.process_one({"http": None}))
                self.assertTrue(await mgr.process_one({"http": None}))
                utts = srv.db.execute("select start_ms, text from utt").fetchall()
                self.assertEqual(utts, [(t0 + 8000, "sigkill恢复成功")])
                self.assertEqual(mgr.status_summary()["pending_chunks"], 0)
            finally:
                mgr.close()
                srv.db.close()

        asyncio.run(recover_and_verify())

    def test_3600_chunk_m1_concurrent_ingest_and_worker_benchmark(self):
        """3,600 realistic ~40 KB chunks (~10h) with real event-loop yielding & full worker drain."""
        async def run():
            async def ok_tag(_h, _p):
                await asyncio.sleep(0)
                return {"speech": 0.1, "music": 0.0, "top": "Silence", "db": -60.0}

            async def ok_tr(_h, _s, trust=False):
                return []

            srv = make_fake_srv(self.tmp, lambda s, e, t, p: ([], False, None), ok_tag, ok_tr)
            mgr = molo_ingest.AsyncIngestManager(srv)
            app = {"http": None}
            body = pack_frames([b"\xaa" * 38] * 1000)
            base = 1700001000000
            n_chunks = 3600
            try:
                worker_task = mgr.start(app)
                t_start = time.perf_counter()
                max_single_ms = 0.0
                for i in range(n_chunks):
                    t_req = time.perf_counter()
                    req = FakeRequest(
                        {"device": "2", "start_ms": str(base + i * 10_000), "final": "1" if i == n_chunks - 1 else "0"},
                        body,
                    )
                    resp = await mgr.handle_post_chunk(req)
                    dt_ms = (time.perf_counter() - t_req) * 1000.0
                    if dt_ms > max_single_ms:
                        max_single_ms = dt_ms
                    self.assertEqual(resp.status, 200)
                    if i % 20 == 0:
                        await asyncio.sleep(0)  # Yield so concurrent worker actively drains in parallel!
                ingest_elapsed = time.perf_counter() - t_start
                # Wait for concurrent worker to drain ALL 3,600 chunks to 0
                deadline = time.perf_counter() + 60.0
                while mgr.pending_count() > 0 and time.perf_counter() < deadline:
                    await asyncio.sleep(0.05)
                drain_elapsed = time.perf_counter() - t_start
                self.assertEqual(mgr.pending_count(), 0, "Worker failed to drain all 3,600 chunks!")
                self.assertEqual(srv.db.execute("select count(*) from chunks").fetchone()[0], n_chunks)
                self.assertEqual(mgr.status_summary()["failed_chunks"], 0)
                print(
                    f"\n[BENCH+FULL_DRAIN] 3,600 chunks (~{len(body) * n_chunks / (1024 * 1024):.1f} MB): "
                    f"ingest={ingest_elapsed:.2f}s (avg {ingest_elapsed/n_chunks*1000:.2f}ms, max {max_single_ms:.2f}ms), "
                    f"full_drain={drain_elapsed:.2f}s"
                )
                await mgr.stop()
                self.assertTrue(worker_task.done())
            finally:
                srv.db.close()

        asyncio.run(run())



    def test_p1_7_long_silence_bounded_and_client_sync_status(self):
        """P1-7 + P0-8/P0-9/P1-5: Long silence bounds owned_spans/buffered; client_status monotonic & strict."""

        async def run():
            t0 = 1700005000000
            speech_chunk = t0 + 120 * 10_000

            def vad_script(start_ms, end_ms, pending_tail, pcm):
                if start_ms == speech_chunk:
                    return ([(start_ms + 1000, start_ms + 4000)], False, None)
                return ([], False, None)

            async def ok_tag(_h, _p):
                return {"speech": 0.9, "music": 0.0, "top": "Speech", "db": -25.0}

            async def ok_tr(_h, _s, trust=False):
                return [{"start": 0.0, "end": 3.0, "text": "安静二十分钟后的第一句话", "who": "me"}]

            srv = make_fake_srv(self.tmp, vad_script, ok_tag, ok_tr)
            mgr = molo_ingest.AsyncIngestManager(srv)
            app = {"http": None}
            body = pack_frames([b"\xaa" * 30] * 1000)
            try:
                # 1. Invalid device traversal rejected with 400
                r_bad = await mgr.handle_post_chunk(FakeRequest({"device": "../evil", "start_ms": str(t0)}, body))
                self.assertEqual(r_bad.status, 400)

                # 2. Client status strict validation + monotonic seq + header partial merge
                now_ms = int(time.time() * 1000)
                st_bad = await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "device": "iphone-abc", "status_epoch": "e1", "status_seq": True,
                        "observed_ms": now_ms, "pending_chunks": 5, "pending_ms": 50000,
                    }).encode())
                )
                self.assertEqual(st_bad.status, 400)

                st_ok = await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-abc", "status_epoch": "e1", "status_seq": 10,
                        "observed_ms": now_ms, "pending_chunks": 20, "pending_ms": 200000,
                        "recording_state": "recording", "pendant_link": "connected", "pendant_battery": 76,
                        "track_pending": 3, "location_state": "always", "app_version": "0.19.0", "app_build": "46",
                    }).encode())
                )
                self.assertEqual(st_ok.status, 200)

                # Delayed older seq=8 must NOT overwrite seq=10
                st_old = await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-abc", "status_epoch": "e1", "status_seq": 8,
                        "observed_ms": now_ms - 1000, "pending_chunks": 99, "pending_ms": 990000,
                        "recording_state": "recording", "pendant_link": "connected",
                    }).encode())
                )
                self.assertEqual(st_old.status, 200)
                self.assertTrue(json.loads(st_old.text)["stale"])
                ps = mgr.get_phone_sync()
                self.assertEqual(ps["pending_chunks"], 20)
                self.assertEqual(ps["pendant_battery"], 76)

                # P1-12: Cross-epoch tombstone + latest_observed_ms (header advances latest_observed_ms so unseen older epoch B cannot beat newer C!)
                st_e2 = await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-abc", "status_epoch": "e2", "status_seq": 1,
                        "observed_ms": now_ms + 1000, "pending_chunks": 20, "pending_ms": 200000,
                        "recording_state": "recording", "pendant_link": "connected", "pendant_battery": 76,
                    }).encode())
                )
                self.assertFalse(json.loads(st_e2.text)["stale"])
                st_e1_zombie = await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-abc", "status_epoch": "e1", "status_seq": 99,
                        "observed_ms": now_ms + 5000, "pending_chunks": 99, "pending_ms": 990000,
                        "recording_state": "recording", "pendant_link": "connected",
                    }).encode())
                )
                self.assertTrue(json.loads(st_e1_zombie.text)["stale"])

                # P1-13 + P1-12: Progress header from e3 at T+3s advances latest_observed_ms WITHOUT faking reported_ms
                mgr.conn.execute(
                    "update client_sync_status set reported_ms=? where device='iphone-abc'",
                    (now_ms - 7200_000,),
                )
                r0 = await mgr.handle_post_chunk(
                    FakeRequest(
                        {"device": "iphone-abc", "start_ms": str(t0)},
                        body,
                        headers={
                            "X-Molo-Status-Epoch": "e3",
                            "X-Molo-Status-Seq": "1",
                            "X-Molo-Observed-Ms": str(now_ms + 3000),
                            "X-Molo-Pending-Chunks": "19",
                            "X-Molo-Pending-Ms": "190000",
                            "X-Molo-Uploading-Ms": str(t0),
                        },
                    )
                )
                self.assertEqual(r0.status, 200)
                # Unseen older epoch e_old at T+2s MUST be rejected against e3's latest_observed_ms=T+3s!
                st_unseen_old = await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-abc", "status_epoch": "e_old", "status_seq": 1,
                        "observed_ms": now_ms + 2000, "pending_chunks": 0, "pending_ms": 0,
                        "recording_state": "recording", "pendant_link": "connected",
                    }).encode())
                )
                self.assertTrue(json.loads(st_unseen_old.text)["stale"])
                # P1-14: initializing / storage_error recording_state MUST NOT be phone_ready!
                st_init = await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-abc", "status_epoch": "e3", "status_seq": 2,
                        "observed_ms": now_ms + 4000, "pending_chunks": 0, "pending_ms": 0,
                        "recording_state": "initializing", "pendant_link": "connected",
                    }).encode())
                )
                self.assertFalse(json.loads(st_init.text)["stale"])
                self.assertFalse(mgr.status_summary()["phone_ready"])
                self.assertFalse(mgr.status_summary()["review_ready"])
                # Restore e3 seq=3 pending=19 with 2h old reported_ms to verify header freshness separation
                mgr.conn.execute(
                    "update client_sync_status set reported_ms=?, pending_chunks=19, pending_ms=190000, "
                    "recording_state='recording', pendant_battery=76 where device='iphone-abc'",
                    (now_ms - 7200_000,),
                )
                ack = json.loads(r0.text)
                self.assertEqual(ack["device"], "iphone-abc")
                self.assertEqual(ack["start_ms"], t0)
                self.assertEqual(len(ack["sha256"]), 64)
                ps2 = mgr.get_phone_sync()
                self.assertEqual(ps2["pending_chunks"], 19)
                self.assertEqual(ps2["pendant_battery"], 76)
                self.assertEqual(ps2["recording_state"], "recording")
                self.assertEqual(ps2["freshness"], "offline")  # 2h-old full status stays offline!
                self.assertEqual(ps2["upload_freshness"], "fresh")  # upload progress is fresh!

                # P1-14: status_summary review_ready MUST be False while phone_sync has pending or offline!
                self.assertFalse(mgr.status_summary()["review_ready"])

                # P0-03: Missing file on disk NOT marked purged MUST be repaired back to disk before returning 200!
                p0_path = molo_ingest.chunk_path(self.tmp, "iphone-abc", t0)
                os.remove(p0_path)
                self.assertFalse(os.path.isfile(p0_path))
                r0_rep = await mgr.handle_post_chunk(
                    FakeRequest({"device": "iphone-abc", "start_ms": str(t0)}, body)
                )
                self.assertEqual(r0_rep.status, 200)
                self.assertTrue(json.loads(r0_rep.text).get("repaired"))
                self.assertTrue(os.path.isfile(p0_path))

                # 3. Feed 120 consecutive silent chunks (20 min) + 1 speech chunk -> owned_spans stays bounded!
                for i in range(1, 120):
                    resp = await mgr.handle_post_chunk(
                        FakeRequest({"device": "iphone-abc", "start_ms": str(t0 + i * 10_000)}, body)
                    )
                    self.assertEqual(resp.status, 200)
                while await mgr.process_one(app):
                    pass
                spans_after_silence = len(mgr._session_owned_spans.get("iphone-abc", []))
                buf_rows = srv.db.execute("select count(*) from chunk_queue where state='buffered'").fetchone()[0]
                self.assertLessEqual(spans_after_silence, 10, f"owned_spans leaked: {spans_after_silence}")
                self.assertLessEqual(buf_rows, 10, f"buffered rows leaked: {buf_rows}")
                self.assertGreater(mgr._get_safe_end_ms("iphone-abc"), t0 + 100 * 10_000)

                # Speech right after 20 min of silence still transcribes cleanly!
                resp_sp = await mgr.handle_post_chunk(
                    FakeRequest({"device": "iphone-abc", "start_ms": str(speech_chunk), "final": "1"}, body)
                )
                self.assertEqual(resp_sp.status, 200)
                while await mgr.process_one(app):
                    pass
                utts = srv.db.execute("select text from utt where device='iphone-abc'").fetchall()
                self.assertEqual([u[0] for u in utts], ["安静二十分钟后的第一句话"])
                self.assertEqual(mgr.pending_count(), 0)
            finally:
                srv.db.close()

        asyncio.run(run())

    def test_phase1b_interval_readiness_clock_skew_failed_isolation_and_multidevice(self):
        """Phase 1B: clock skew/jump, provisional_tail, track separation, failed chunk isolation, multi-device intersection, coverage invalidation."""
        async def run():
            now_ms = int(time.time() * 1000)
            from_ms = now_ms - 3600_000
            to_ms = now_ms - 60_000  # 60s before now -> satisfies min(obs, rep) >= to + 35s

            async def ok_tag(_h, _p):
                return {"speech": 0.9, "music": 0.0, "top": "Speech", "db": -25.0}

            async def ok_tr(_h, _s, trust=False):
                return [{"start": 0.0, "end": 2.0, "text": "工作句子", "who": "me"}]

            srv = make_fake_srv(self.tmp, lambda s, e, t, p: ([], False, None), ok_tag, ok_tr)
            mgr = molo_ingest.AsyncIngestManager(srv)
            body = pack_frames([b"\xaa" * 20] * 1000)
            try:
                # 1a. Extreme future clock skew > 30s -> 400 clock_skew_rejected (never poisons latest_observed_ms!)
                r_fut = await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-a", "status_epoch": "ep1", "status_seq": 1,
                        "observed_ms": now_ms + 90_000, "pending_chunks": 0, "pending_ms": 0,
                        "recording_state": "recording", "pendant_link": "connected",
                    }).encode())
                )
                self.assertEqual(r_fut.status, 400)
                # 1b. Backward clock skew (-45s) -> accepted with clock_untrusted flag & hard blocks readiness!
                r_skew = await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-a", "status_epoch": "ep1", "status_seq": 1,
                        "observed_ms": now_ms - 45_000, "pending_chunks": 0, "pending_ms": 0,
                        "recording_state": "recording", "pendant_link": "connected",
                    }).encode())
                )
                self.assertEqual(r_skew.status, 200)
                rd_skew = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertFalse(rd_skew["audio_ready"])
                self.assertIn("phone_clock_untrusted", rd_skew["blocking_reasons"])

                # R04: +20s offset jump MUST NOT advance latest_observed_ms!
                await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-a", "status_epoch": "ep_j", "status_seq": 1,
                        "observed_ms": now_ms - 5000, "pending_chunks": 0, "pending_ms": 0,
                        "recording_state": "recording", "pendant_link": "connected",
                    }).encode())
                )
                prev_latest = mgr.conn.execute("select latest_observed_ms from client_sync_status where device='iphone-a'").fetchone()[0]
                await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-a", "status_epoch": "ep_j", "status_seq": 2,
                        "observed_ms": now_ms + 18_000, "pending_chunks": 0, "pending_ms": 0,
                        "recording_state": "recording", "pendant_link": "connected",
                    }).encode())
                )
                after_latest = mgr.conn.execute("select latest_observed_ms from client_sync_status where device='iphone-a'").fetchone()[0]
                self.assertEqual(after_latest, prev_latest, "R04 failed: +20s jump advanced latest_observed_ms!")
                rd_jump = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertFalse(rd_jump["audio_ready"])
                self.assertIn("phone_clock_untrusted", rd_jump["blocking_reasons"])

                # R01 & R02: No post-interval chunk -> rejected without fallback AND rejected with fallback when sentences==0!
                await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-a", "status_epoch": "ep2", "status_seq": 1,
                        "observed_ms": now_ms - 1000, "pending_chunks": 0, "pending_ms": 0,
                        "recording_state": "disconnected", "pendant_link": "off", "track_pending": 0,
                    }).encode())
                )
                rd_no_post = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False, hard_fallback=False)
                self.assertFalse(rd_no_post["audio_ready"], "R01 failed: allowed without post-chunk or fallback!")
                self.assertIn("phone_tail_uncertain", rd_no_post["blocking_reasons"])
                rd_fb_zero = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False, hard_fallback=True)
                self.assertFalse(rd_fb_zero["audio_ready"], "R02 failed: allowed with hard_fallback=True but 0 sentences!")

                # R03: Progress header MUST NOT mutate authoritative full_pending_chunks or readiness!
                await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-a", "status_epoch": "ep2", "status_seq": 2,
                        "observed_ms": now_ms - 900, "pending_chunks": 1, "pending_ms": 10000,
                        "oldest_pending_start_ms": from_ms + 1000,
                        "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                    }).encode())
                )
                await mgr.handle_post_chunk(
                    FakeRequest(
                        {"device": "iphone-a", "start_ms": str(to_ms + 1000), "final": "1"},
                        body,
                        headers={
                            "X-Molo-Status-Epoch": "ep2", "X-Molo-Status-Seq": "5",
                            "X-Molo-Observed-Ms": str(now_ms - 500), "X-Molo-Pending-Chunks": "0",
                            "X-Molo-Pending-Ms": "0",
                        },
                    )
                )
                while await mgr.process_one({"http": None}):
                    pass
                rd_prog_iso = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertFalse(rd_prog_iso["audio_ready"], "R03 failed: progress header bypassed full heartbeat pending_chunks!")

                # 2. Valid fresh heartbeat with pendant_link='off' & track_pending=2 + chunk >= to_ms
                r_ok = await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-a", "status_epoch": "ep2", "status_seq": 6,
                        "observed_ms": now_ms - 400, "pending_chunks": 0, "pending_ms": 0,
                        "recording_state": "disconnected", "pendant_link": "off", "track_pending": 2,
                    }).encode())
                )
                self.assertEqual(r_ok.status, 200)
                rd_track = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertTrue(rd_track["audio_ready"])
                self.assertFalse(rd_track["track_ready"])
                self.assertEqual(rd_track["classification_quality"], "provisional")
                self.assertEqual(rd_track["tail_confidence"], "provisional_tail")
                # schema_version==1 MUST NOT write client_confirmed_coverage!
                cov_cnt = mgr.conn.execute("select count(*) from client_confirmed_coverage where covered_until_ms > 0").fetchone()[0]
                self.assertEqual(cov_cnt, 0)

                # 3. pending_chunks > 0 without oldest_pending_start_ms -> phone_status_inconsistent
                await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-a", "status_epoch": "ep2", "status_seq": 7,
                        "observed_ms": now_ms - 300, "pending_chunks": 3, "pending_ms": 30000,
                        "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                    }).encode())
                )
                rd_inc = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertFalse(rd_inc["audio_ready"])
                self.assertIn("phone_status_inconsistent", rd_inc["blocking_reasons"])

                # Restore iphone-a clean & track_pending=0
                await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-a", "status_epoch": "ep2", "status_seq": 8,
                        "observed_ms": now_ms - 200, "pending_chunks": 0, "pending_ms": 0,
                        "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                    }).encode())
                )
                rd_clean = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertTrue(rd_clean["interval_ready"])

                # 4. Multi-device intersection: adding offline iphone-b blocks overall readiness!
                await mgr.handle_post_client_status(
                    FakeRequest({}, json.dumps({
                        "schema_version": 1, "device": "iphone-b", "status_epoch": "eb1", "status_seq": 1,
                        "observed_ms": now_ms - 500, "pending_chunks": 5, "pending_ms": 50000,
                        "oldest_pending_start_ms": from_ms + 1000,
                        "recording_state": "recording", "pendant_link": "connected",
                    }).encode())
                )
                rd_multi = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertFalse(rd_multi["audio_ready"])
                # Explicit device filter still succeeds for iphone-a
                rd_only_a = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False, device="iphone-a")
                self.assertTrue(rd_only_a["audio_ready"])

                # 5. P0-03: Uncommitted _session_owned_spans overlapping [from_ms, to_ms) blocks mac_ready!
                mgr._session_owned_spans["iphone-a"] = [(from_ms + 5000, 0, 160000)]
                rd_span = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False, device="iphone-a")
                self.assertFalse(rd_span["mac_ready"])
                self.assertTrue(rd_span["in_flight_session_overlap"])
                mgr._session_owned_spans.pop("iphone-a", None)

                # 6. P1-05: Historical failed chunk yesterday does NOT block today's finalizable_until_ms!
                hist_ts = from_ms - 86_400_000
                mgr.conn.execute(
                    "insert into chunk_queue(device,start_ms,end_ms,frames,lost,bytes,final,sha256,committed_samples,replaying,enqueued_ms,state,attempts,next_retry_ms,last_error) "
                    "values('iphone-a', ?, ?, 1000, 0, 100, 1, 'abc', 0, 0, ?, 'failed', 5, 0, 'corrupt')",
                    (hist_ts, hist_ts + 10000, hist_ts),
                )
                self.assertTrue(mgr.has_failed_overlap(hist_ts - 5000, hist_ts + 15000, "iphone-a"))
                self.assertFalse(mgr.has_failed_overlap(from_ms, to_ms, "iphone-a"))
                self.assertIsNone(mgr.finalizable_until_ms("iphone-a"))

                # 7. P1-04: Late chunk arrival invalidates client_confirmed_coverage!
                mgr.conn.execute(
                    "insert into client_confirmed_coverage(device, day_str, candidate_to_ms, c1_epoch, c1_seq, c1_reported_ms, covered_until_ms, invalidation_ver, updated_ms) "
                    "values('iphone-a', '2026-12-22', ?, 'e1', 1, ?, ?, 0, ?)",
                    (to_ms, now_ms, to_ms, now_ms),
                )
                await mgr.handle_post_chunk(FakeRequest({"device": "iphone-a", "start_ms": str(from_ms + 2000), "final": "1"}, body))
                cov_row = mgr.conn.execute(
                    "select covered_until_ms, candidate_to_ms, c1_epoch, invalidation_ver from client_confirmed_coverage where device='iphone-a'"
                ).fetchone()
                self.assertEqual(cov_row[0], from_ms + 2000)
                self.assertEqual(cov_row[1], from_ms + 2000)
                self.assertEqual(cov_row[2], "")
                self.assertEqual(cov_row[3], 1)
            finally:
                mgr.close()
                srv.db.close()

        asyncio.run(run())

    def test_phase1b_auth_matrix_device_binding_and_review_api_guard(self):
        """Phase 1B P0-10: Capture/readonly_agent role enforcement, explicit bind-device, 403 matrix."""
        code = r"""
import asyncio, json, os, sys, tempfile
tmp = tempfile.mkdtemp(prefix="yuyin_p1b_auth_")
diy_tmp = tempfile.mkdtemp(prefix="molo_diy_p1b_")
os.makedirs(os.path.join(diy_tmp, "scripts"), exist_ok=True)
os.makedirs(os.path.join(diy_tmp, "state"), exist_ok=True)
os.makedirs(os.path.join(diy_tmp, "output"), exist_ok=True)
os.environ["YUYIN_DATA"] = tmp
os.environ["MOLO_DIY_DIR"] = diy_tmp
import shutil
for fn in ("molo_state.py", "molo_llm.py", "molo_reminders.py", "review_engine.py", "config.example.json"):
    shutil.copyfile(os.path.join("/Users/fengjianfa/Documents/yuyin-diy/scripts", fn), os.path.join(diy_tmp, "scripts", fn))
sys.path.insert(0, "/Users/fengjianfa/Projects/yuyin/server")
import yuyin_server as ys
import molo_review_api
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

async def main():
    # Insert 2 paired tokens: one capture (unbound initially), one readonly_agent
    import hashlib
    cap_tok = "tok-capture-111"
    ro_tok = "tok-readonly-222"
    cap_hash = hashlib.sha256(cap_tok.encode()).hexdigest()
    ro_hash = hashlib.sha256(ro_tok.encode()).hexdigest()
    cur1 = ys.db.execute("insert into devices(name, token_hash, created_ms, role, bound_client_device) values(?,?,?,?,?)",
                         ("iPhone", cap_hash, 1000, "capture", None))
    cap_id = cur1.lastrowid
    ys.db.execute("insert into devices(name, token_hash, created_ms, role, bound_client_device) values(?,?,?,?,?)",
                  ("ReviewAgent", ro_hash, 1000, "readonly_agent", None))
    ys.db.commit()
    ys.load_devices()

    app = web.Application(middlewares=[ys.guard])
    app.add_routes([
        web.post("/v1/chunks", ys.post_chunk),
        web.post("/v1/molo/client_status", ys.post_molo_client_status),
        web.get("/v1/molo/readiness", ys.get_molo_readiness),
        web.get("/v1/molo/reviews", molo_review_api.handle_list_reviews),
        web.get("/v1/molo/playbooks", molo_review_api.handle_get_playbooks),
        web.post("/v1/molo/todos/action", molo_review_api.handle_todo_action),
        web.post("/v1/devices/bind", ys.post_bind_device),
        web.get("/v1/audio", lambda _r: web.json_response({"ok": True})),
        web.get("/v1/export", lambda _r: web.json_response({"ok": True})),
        web.get("/v1/hr", lambda _r: web.json_response({"ok": True})),
    ])
    t0 = 1700001000000
    async with TestClient(TestServer(app)) as cli:
        # 1. Unbound capture token -> 403 on chunks, client_status, readiness, reviews
        r1 = await cli.post(f"/v1/chunks?device=iphone-a&start_ms={t0}", headers={"Authorization": f"Bearer {cap_tok}"}, data=b"")
        assert r1.status == 403, f"unbound capture chunks expected 403, got {r1.status}"
        r2 = await cli.get(f"/v1/molo/readiness?from={t0}&to={t0+60000}", headers={"Authorization": f"Bearer {cap_tok}"})
        assert r2.status == 403, f"unbound capture readiness expected 403, got {r2.status}"
        r3 = await cli.get("/v1/molo/reviews", headers={"Authorization": f"Bearer {cap_tok}"})
        assert r3.status == 403, f"capture reviews expected 403, got {r3.status}"

        # 2. readonly_agent token -> 200 on readiness, 403 on chunks & reviews & actions
        r4 = await cli.get(f"/v1/molo/readiness?from={t0}&to={t0+60000}", headers={"Authorization": f"Bearer {ro_tok}"})
        assert r4.status == 200, f"readonly readiness expected 200, got {r4.status}"
        r5 = await cli.post(f"/v1/chunks?device=iphone-a&start_ms={t0}", headers={"Authorization": f"Bearer {ro_tok}"}, data=b"")
        assert r5.status == 403, f"readonly chunks expected 403, got {r5.status}"
        r6 = await cli.get("/v1/molo/reviews", headers={"Authorization": f"Bearer {ro_tok}"})
        assert r6.status == 403, f"readonly reviews expected 403, got {r6.status}"
        r7 = await cli.post("/v1/molo/todos/action", headers={"Authorization": f"Bearer {ro_tok}"}, json={"todo_id": "td-1", "action": "promote", "version": 1, "idempotency_key": "k123456"})
        assert r7.status == 403, f"readonly todo action expected 403, got {r7.status}"
        # R05: readonly_agent MUST be rejected (403) on ALL GET routes outside the 5-route whitelist!
        for extra_path in ("/v1/audio", "/v1/export", "/v1/hr"):
            rx = await cli.get(extra_path, headers={"Authorization": f"Bearer {ro_tok}"})
            assert rx.status == 403, f"R05 failed: readonly_agent accessed {extra_path} with {rx.status}"

        # 3. Non-master cannot bind-device (yuyin MASTER_ONLY rejects with 401/403)
        r8 = await cli.post("/v1/devices/bind", headers={"Authorization": f"Bearer {cap_tok}"}, json={"device_token_id": cap_id, "role": "capture", "client_device": "iphone-a"})
        assert r8.status in (401, 403), f"non-master bind expected 401/403, got {r8.status}"

        # 4. Master binds dev-cap -> iphone-a
        r9 = await cli.post("/v1/devices/bind", headers={"Authorization": f"Bearer {ys.TOKEN}"}, json={"device_token_id": cap_id, "role": "capture", "client_device": "iphone-a"})
        assert r9.status == 200, f"master bind expected 200, got {r9.status}"

        # Bound capture token succeeds on iphone-a client_status, blocked on iphone-b
        r10 = await cli.post("/v1/molo/client_status", headers={"Authorization": f"Bearer {cap_tok}"}, json={
            "schema_version": 1, "device": "iphone-a", "status_epoch": "e1", "status_seq": 1,
            "observed_ms": t0, "pending_chunks": 0, "pending_ms": 0,
            "recording_state": "recording", "pendant_link": "connected",
        })
        assert r10.status == 200, f"bound iphone-a status expected 200, got {r10.status}"
        r11 = await cli.post("/v1/molo/client_status", headers={"Authorization": f"Bearer {cap_tok}"}, json={
            "schema_version": 1, "device": "iphone-b", "status_epoch": "e1", "status_seq": 1,
            "observed_ms": t0, "pending_chunks": 0, "pending_ms": 0,
            "recording_state": "recording", "pendant_link": "connected",
        })
        assert r11.status == 403, f"cross-device iphone-b status expected 403, got {r11.status}"

        # 5. Master can read /v1/molo/reviews & /v1/molo/playbooks
        r12 = await cli.get("/v1/molo/reviews", headers={"Authorization": f"Bearer {ys.TOKEN}"})
        assert r12.status == 200, f"master reviews expected 200, got {r12.status}"
        r13 = await cli.get("/v1/molo/playbooks", headers={"Authorization": f"Bearer {ys.TOKEN}"})
        assert r13.status == 200, f"master playbooks expected 200, got {r13.status}"

        # 6. P2-03: 4301-digit query param -> 400 (NEVER ValueError 500!)
        r_big = await cli.get(f"/v1/molo/readiness?from={'9'*4301}&to={t0+60000}", headers={"Authorization": f"Bearer {ro_tok}"})
        assert r_big.status == 400, f"P2-03 failed: expected 400, got {r_big.status}"

        # 7. P0-01: Client cannot spoof mismatched date_str against [from, to) via HTTP -> 400 date_interval_mismatch!
        r_fb = await cli.get(
            f"/v1/molo/readiness?from={t0}&to={t0+60000}&stage=work_base&date=2099-01-01&hard_fallback=1",
            headers={"Authorization": f"Bearer {ro_tok}"},
        )
        assert r_fb.status == 400, f"P0-01 failed: mismatched date expected 400, got {r_fb.status}"
    print("ALL_P1B_AUTH_OK")

asyncio.run(main())
"""
        proc = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=30)
        self.assertEqual(proc.returncode, 0, f"stdout={proc.stdout}\nstderr={proc.stderr}")
        self.assertIn("ALL_P1B_AUTH_OK", proc.stdout)

    def test_round2_cross_epoch_progress_clock_watermark_schema_and_bounded_timeout(self) -> None:
        """Round 2 Codex fault-injection regressions: P0-01 schema!=1, P0-02 cross-epoch progress, P1-01 clock watermark, P2-02 504 inflight release."""
        import datetime
        import threading
        import molo_review_api

        async def run():
            now_ms = int(time.time() * 1000)
            from_ms = now_ms - 600_000
            to_ms = now_ms - 120_000

            async def ok_tag(_h, _p):
                return {"speech": 0.9, "music": 0.0, "top": "Speech", "db": -25.0}

            async def ok_tr(_h, _s, trust=False):
                return [{"start": 0.0, "end": 2.0, "text": "工作句子", "who": "me"}]

            srv = make_fake_srv(self.tmp, lambda s, e, t, p: ([], False, None), ok_tag, ok_tr)
            mgr = molo_ingest.AsyncIngestManager(srv)
            body = pack_frames([b"\xaa" * 20] * 1000)
            try:
                await mgr.handle_post_chunk(FakeRequest({"device": "iphone-a", "start_ms": str(to_ms + 1000), "final": "1"}, body))
                while await mgr.process_one({"http": None}):
                    pass

                # 1. P0-02: Full heartbeat A(seq=1, pending=0) -> Progress header B(seq=1, pending=2) -> Late Full A(seq=2, pending=0) MUST STAY BLOCKED!
                await mgr.handle_post_client_status(FakeRequest({}, json.dumps({
                    "schema_version": 1, "device": "iphone-a", "status_epoch": "epA", "status_seq": 1,
                    "observed_ms": now_ms - 4000, "pending_chunks": 0, "pending_ms": 0,
                    "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                }).encode()))
                rd1 = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertTrue(rd1["audio_ready"])

                # New epoch B progress header with pending=2
                await mgr.handle_post_chunk(FakeRequest(
                    {"device": "iphone-a", "start_ms": str(to_ms + 2000), "final": "1"}, body,
                    headers={
                        "X-Molo-Status-Epoch": "epB", "X-Molo-Status-Seq": "1",
                        "X-Molo-Observed-Ms": str(now_ms - 3000), "X-Molo-Pending-Chunks": "2",
                        "X-Molo-Pending-Ms": "20000",
                    },
                ))
                while await mgr.process_one({"http": None}):
                    pass
                rd2 = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertFalse(rd2["audio_ready"])
                self.assertIn("phone_progress_epoch_mismatch", rd2["blocking_reasons"])

                # Late old-epoch A full heartbeat seq=2 MUST NOT erase epB pending state!
                await mgr.handle_post_client_status(FakeRequest({}, json.dumps({
                    "schema_version": 1, "device": "iphone-a", "status_epoch": "epA", "status_seq": 2,
                    "observed_ms": now_ms - 2500, "pending_chunks": 0, "pending_ms": 0,
                    "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                }).encode()))
                rd3 = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertFalse(rd3["audio_ready"], "P0-02 failed: late old-epoch A heartbeat cleared epB progress mismatch!")
                self.assertIn("phone_progress_epoch_mismatch", rd3["blocking_reasons"])

                # Trusted epB full heartbeat cleanly retires epA and unblocks!
                await mgr.handle_post_client_status(FakeRequest({}, json.dumps({
                    "schema_version": 1, "device": "iphone-a", "status_epoch": "epB", "status_seq": 2,
                    "observed_ms": now_ms - 2000, "pending_chunks": 0, "pending_ms": 0,
                    "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                }).encode()))
                rd4 = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertTrue(rd4["audio_ready"])

                # 2. P1-01: +20s jumped progress header + cross-epoch +20s jump MUST NOT advance latest_observed_ms!
                prev_latest = mgr.conn.execute("select latest_observed_ms from client_sync_status where device='iphone-a'").fetchone()[0]
                await mgr.handle_post_chunk(FakeRequest(
                    {"device": "iphone-a", "start_ms": str(to_ms + 3000), "final": "1"}, body,
                    headers={
                        "X-Molo-Status-Epoch": "epB", "X-Molo-Status-Seq": "3",
                        "X-Molo-Observed-Ms": str(now_ms + 18_000), "X-Molo-Pending-Chunks": "0", "X-Molo-Pending-Ms": "0",
                    },
                ))
                # Cross-epoch +20s jump on full heartbeat -> flagged untrusted, latest_observed_ms NOT advanced!
                r_jmp = await mgr.handle_post_client_status(FakeRequest({}, json.dumps({
                    "schema_version": 1, "device": "iphone-a", "status_epoch": "epC", "status_seq": 1,
                    "observed_ms": now_ms + 18_000, "pending_chunks": 0, "pending_ms": 0,
                    "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                }).encode()))
                after_latest = mgr.conn.execute("select latest_observed_ms from client_sync_status where device='iphone-a'").fetchone()[0]
                self.assertEqual(after_latest, prev_latest, "P1-01 failed: jumped progress/cross-epoch heartbeat advanced trusted watermark!")
                rd_jmp = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertFalse(rd_jmp["audio_ready"])
                self.assertIn("phone_clock_untrusted", rd_jmp["blocking_reasons"])

                # 3. P0-01: Unsupported schema_version=2 MUST block readiness!
                await mgr.handle_post_client_status(FakeRequest({}, json.dumps({
                    "schema_version": 2, "device": "iphone-a", "status_epoch": "epD", "status_seq": 1,
                    "observed_ms": now_ms - 500, "pending_chunks": 0, "pending_ms": 0,
                    "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                }).encode()))
                rd_s2 = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertFalse(rd_s2["audio_ready"], "P0-01 failed: unsupported schema_version=2 allowed!")
                self.assertIn("phone_status_unsupported_schema", rd_s2["blocking_reasons"])

                # 4. P2-02: _run_bounded MUST keep inflight count > 0 after 504 until worker thread actually finishes!
                gate_ev = threading.Event()
                started_ev = threading.Event()

                def slow_job():
                    started_ev.set()
                    gate_ev.wait(timeout=3.0)
                    return 200, {"ok": True}

                sc, body_to = await molo_review_api._run_bounded("read", slow_job, timeout_sec=0.05)
                self.assertEqual(sc, 504)
                started_ev.wait(timeout=1.0)
                self.assertGreaterEqual(molo_review_api._READ_INFLIGHT, 1, "P2-02 failed: inflight released before worker exited!")
                gate_ev.set()
                await asyncio.sleep(0.1)
                self.assertEqual(molo_review_api._READ_INFLIGHT, 0)

                # 5. Round 3 P0-01: Spoofing historical date for current-day interval MUST NOT enable fallback; evening fallback is 22:20!
                cur_d = datetime.datetime.fromtimestamp(now_ms / 1000).astimezone()
                ev_2225 = cur_d.replace(hour=22, minute=25, second=0, microsecond=0)
                ev_from = int(cur_d.replace(hour=18, minute=0, second=0, microsecond=0).timestamp() * 1000)
                ev_to = int(cur_d.replace(hour=22, minute=20, second=0, microsecond=0).timestamp() * 1000)
                self.assertTrue(
                    molo_ingest.AsyncIngestManager._server_hard_fallback_eligible(
                        "evening_base", cur_d.date().isoformat(), ev_from, ev_to, int(ev_2225.timestamp() * 1000)
                    ),
                    "P0-01 failed: evening_base fallback should be eligible at 22:25!",
                )
                self.assertFalse(
                    molo_ingest.AsyncIngestManager._server_hard_fallback_eligible(
                        "work_base", "2020-01-01", ev_from, ev_to, int(ev_2225.timestamp() * 1000)
                    ),
                    "P0-01 failed: spoofed historical date_str allowed fallback on current-day interval!",
                )

                # 6. Round 3 P0-02: B progress header followed by late OLDER A progress header MUST STAY BLOCKED!
                await mgr.handle_post_client_status(FakeRequest({}, json.dumps({
                    "schema_version": 1, "device": "iphone-a", "status_epoch": "epR3A", "status_seq": 1,
                    "observed_ms": now_ms - 400, "pending_chunks": 0, "pending_ms": 0,
                    "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                }).encode()))
                self.assertTrue(mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)["audio_ready"])
                await mgr.handle_post_chunk(FakeRequest(
                    {"device": "iphone-a", "start_ms": str(to_ms + 4000), "final": "1"}, body,
                    headers={
                        "X-Molo-Status-Epoch": "epR3B", "X-Molo-Status-Seq": "1",
                        "X-Molo-Observed-Ms": str(now_ms - 300), "X-Molo-Pending-Chunks": "2", "X-Molo-Pending-Ms": "20000",
                    },
                ))
                # Late older epR3A progress header arrives -> MUST NOT overwrite epR3B!
                await mgr.handle_post_chunk(FakeRequest(
                    {"device": "iphone-a", "start_ms": str(to_ms + 4500), "final": "1"}, body,
                    headers={
                        "X-Molo-Status-Epoch": "epR3A", "X-Molo-Status-Seq": "9",
                        "X-Molo-Observed-Ms": str(now_ms - 350), "X-Molo-Pending-Chunks": "0", "X-Molo-Pending-Ms": "0",
                    },
                ))
                while await mgr.process_one({"http": None}):
                    pass
                rd_p02 = mgr.get_interval_readiness(from_ms, to_ms, asr_ok=True, rebuild_running=False)
                self.assertFalse(rd_p02["audio_ready"], "Round 3 P0-02 failed: late A progress header cleared B mismatch!")
                self.assertIn("phone_progress_epoch_mismatch", rd_p02["blocking_reasons"])

                # 7. Round 3 P1-01: Untrusted +20s epoch MUST NOT retire trusted epR3B!
                await mgr.handle_post_client_status(FakeRequest({}, json.dumps({
                    "schema_version": 1, "device": "iphone-a", "status_epoch": "epR3B", "status_seq": 2,
                    "observed_ms": now_ms - 200, "pending_chunks": 0, "pending_ms": 0,
                    "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                }).encode()))
                await mgr.handle_post_client_status(FakeRequest({}, json.dumps({
                    "schema_version": 1, "device": "iphone-a", "status_epoch": "epR3Bad", "status_seq": 1,
                    "observed_ms": now_ms + 19_000, "pending_chunks": 0, "pending_ms": 0,
                    "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                }).encode()))
                r_resume = await mgr.handle_post_client_status(FakeRequest({}, json.dumps({
                    "schema_version": 1, "device": "iphone-a", "status_epoch": "epR3B", "status_seq": 3,
                    "observed_ms": now_ms - 100, "pending_chunks": 0, "pending_ms": 0,
                    "recording_state": "recording", "pendant_link": "connected", "track_pending": 0,
                }).encode()))
                self.assertFalse(json.loads(r_resume.text)["stale"], "Round 3 P1-01 failed: untrusted epoch retired trusted epR3B!")
            finally:
                srv.db.close()

        asyncio.run(run())

if __name__ == "__main__":
    unittest.main(verbosity=2)
