"""Molo persistent async ingestion queue & crash-safe recovery worker for yuyin_server.

Decouples HTTP chunk reception (`POST /v1/chunks`) from local ASR transcription
while guaranteeing strict durability, per-device FIFO ordering, zero silent
utterance loss, and zero duplicate transcription across crashes, ASR outages,
backfills, late arrivals, and transient SQLite lock failures.

Key invariants (hardened across two Codex high-reasoning fault-injection rounds):
1. One-time legacy migration (`ingest_meta.legacy_seeded`): new devices always
   initialize `safe_end_ms = 0` inside their first enqueue transaction.
2. Strict per-device FIFO head scheduling + self-healing stranded `processing`:
   a backing-off head chunk blocks later chunks on the SAME device while other
   devices proceed; if a recovery transaction itself failed due to a transient
   lock, the single worker self-heals stranded `processing` rows automatically.
3. Per-chunk persisted `committed_until_ms` (solves both live & multi-chunk
   backfill & late-arrival isolation): every chunk starts with
   `committed_until_ms = 0` and ONLY advances when utterances overlapping THAT
   chunk are committed in the same transaction. On replay, each chunk mutes
   strictly its own `[start_ms, committed_until_ms)` prefix -> 0 ms overlap,
   0 lost sentences, 0 duplicates for live, backfill, AND late-arriving chunks.
4. 1-chunk VAD pre-roll + `ses.rest` zero-padding on flush preserves Silero's
   pre-speech lead-in and final <512 samples across chunk boundaries.
5. Explicit chunk ownership & unified exception recovery: commits delete ONLY
   explicitly owned `(device, start_ms)` keys; recovery transactions commit
   BEFORE clearing in-memory ownership.
6. Strict SHA-256 dedup/repair (`chunk_hashes`), fail-closed parent-dir `fsync`
   (never swallows `EIO`/`ENOSPC`), `ENOSPC`/SQLite-full -> `507`, active-chunk
   repair preserves live ownership without double consumption, single-instance
   `flock` guard.
"""
from __future__ import annotations

import asyncio
import collections
import datetime
import errno
import fcntl
import hashlib
import json
import os
import re
import secrets
import shutil
import sqlite3
import struct
import time
from typing import Any, Optional

import numpy as np
from aiohttp import web

MIN_FREE_BYTES = int(os.environ.get("YUYIN_MIN_FREE_MB", "512")) * 1024 * 1024
BACKOFF_SCHEDULE_S = (5, 10, 20, 30, 60)
MAX_CHUNK_BYTES = 2 * 1024 * 1024
MAX_CHUNK_FRAMES = 6000
MAX_CLIENT_STATUS_BYTES = 8192
MAX_START_MS = 4_102_444_800_000  # 2100-01-01
VAD_KEEP_SECONDS = 70  # > Silero VAD buffer_size_in_seconds (60s)

_DEVICE_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
_RECORDING_STATES = frozenset({"recording", "paused", "disconnected", "storage_error", "initializing", "unknown"})
_READY_RECORDING_STATES = frozenset({"recording", "paused", "disconnected"})
_PENDANT_LINKS = frozenset({"off", "bluetoothOff", "denied", "unsupported", "scanning", "connecting", "connected", "unknown"})
_READY_PENDANT_LINKS = frozenset({"off", "bluetoothOff", "denied", "unsupported", "scanning", "connecting", "connected"})
_LOCATION_STATES = frozenset({"always", "whenInUse", "disabled", "denied", "unknown"})
MAX_CLOCK_SKEW_MS = 30_000
MAX_OFFSET_JUMP_MS = 15_000
CLOCK_SAFETY_MARGIN_MS = 5_000
MAX_READINESS_SPAN_MS = 7 * 86_400_000


def _validate_device(raw: Any) -> Optional[str]:
    if not isinstance(raw, str):
        return None
    s = raw.strip()
    if not s or ".." in s or not _DEVICE_RE.match(s):
        return None
    return s


def _strict_int(val: Any, lo: int, hi: int) -> Optional[int]:
    if type(val) is not int:
        return None
    if val < lo or val > hi:
        return None
    return val


def _opt_strict_int(val: Any, lo: int, hi: int) -> tuple[bool, Optional[int]]:
    if val is None:
        return True, None
    parsed = _strict_int(val, lo, hi)
    return (parsed is not None), parsed


def _opt_str(val: Any, max_len: int) -> tuple[bool, Optional[str]]:
    if val is None:
        return True, None
    if not isinstance(val, str):
        return False, None
    return True, val.strip()[:max_len]


def parse_frames_strict(body: bytes):
    """Parse `[uint16_le len][opus frame]...`; reject truncation or trailing garbage."""
    frames, i, total = [], 0, len(body)
    while i + 2 <= total:
        (n,) = struct.unpack_from("<H", body, i)
        i += 2
        if i + n > total:
            return None
        frames.append(body[i:i + n])
        i += n
    if i != total:
        return None
    return frames


def chunk_path(data_dir: str, device: str, start_ms: int) -> str:
    day = datetime.datetime.fromtimestamp(start_ms / 1000).strftime("%Y-%m-%d")
    return os.path.join(data_dir, "chunks", day, f"{device}-{start_ms}.opk")


def _fsync_dir(dir_path: str) -> None:
    """Fail-closed directory fsync: NEVER swallow EIO / ENOSPC / EDQUOT."""
    fd = os.open(dir_path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _is_disk_full_error(exc: BaseException) -> bool:
    if isinstance(exc, OSError) and exc.errno in (errno.ENOSPC, errno.EDQUOT):
        return True
    if isinstance(exc, sqlite3.OperationalError):
        msg = str(exc).lower()
        if "full" in msg or "no space" in msg:
            return True
    return False


def _flush_session_vad(ses: Any) -> None:
    """Pad any trailing <512 samples in `ses.rest` before calling `ses.vad.flush()`."""
    rest = getattr(ses, "rest", None)
    if rest is not None and len(rest) > 0:
        pad = 512 - (len(rest) % 512)
        if pad < 512:
            padded = np.concatenate([rest, np.zeros(pad, dtype=np.float32)])
        else:
            padded = rest
        for i in range(0, len(padded), 512):
            ses.vad.accept_waveform(padded[i:i + 512])
        ses.rest = np.zeros(0, dtype=np.float32)
        if hasattr(ses, "fed"):
            ses.fed += len(padded)
    ses.vad.flush()


class AsyncIngestManager:
    """Owns persistent chunk queue, fast HTTP ingest handler, and serial worker."""

    def __init__(self, srv: Any):
        self.srv = srv
        self.data_dir: str = srv.DATA
        self.db_path: str = os.path.join(self.data_dir, "yuyin.db")
        self.conn: sqlite3.Connection = self._open_db(self.db_path)
        self._init_schema()

        self._http_lock: Optional[asyncio.Lock] = None
        self._wake_event: Optional[asyncio.Event] = None
        self._worker_task: Optional[asyncio.Task] = None
        self._lock_fd: Optional[int] = None
        self._stopping = False

        # In-memory ownership & VAD sample-span tracking for active sessions
        # Each entry: (start_ms, vad_start_sample, vad_end_sample)
        self._session_owned_spans: dict[str, list[tuple[int, int, int]]] = {}
        self._session_vad_samples: dict[str, int] = {}
        self._last_fed_mono: dict[str, float] = {}
        self._active_device: Optional[str] = None

        # Track day directories whose creation has been durably fsync'd in their grandparent
        self._synced_day_dirs: set[str] = set()

        # Rolling speed samples (audio_ms, wall_sec, mono_ts) for honest ETA interval estimation
        self._speed_samples: collections.deque[tuple[int, float, float]] = collections.deque(maxlen=30)

        # Observability
        self._worker_last_ok_ms: Optional[int] = None
        self._worker_heartbeat_ms: Optional[int] = None
        self._worker_last_error: Optional[str] = None
        self._worker_last_error_ms: Optional[int] = None

    @staticmethod
    def _open_db(path: str) -> sqlite3.Connection:
        conn = sqlite3.connect(path, timeout=15.0, isolation_level=None)
        conn.execute("pragma journal_mode=WAL")
        conn.execute("pragma synchronous=FULL")
        conn.execute("pragma busy_timeout=15000")
        return conn

    def _begin_write(self) -> None:
        self.conn.execute("BEGIN IMMEDIATE")

    def _commit(self) -> None:
        self.conn.execute("COMMIT")

    def _rollback(self) -> None:
        if self.conn.in_transaction:
            self.conn.execute("ROLLBACK")

    def _bump_rev_in_tx(self) -> None:
        self.conn.execute(
            "insert into ingest_meta(key, val) values('rev_ver', '1') "
            "on conflict(key) do update set val=cast(cast(val as integer) + 1 as text)"
        )

    def _init_schema(self) -> None:
        self._begin_write()
        try:
            self.conn.execute(
                """
                create table if not exists ingest_meta (
                    key text primary key,
                    val text not null
                )
                """
            )
            self.conn.execute(
                """
                create table if not exists chunk_hashes (
                    device text not null,
                    start_ms integer not null,
                    sha256 text not null,
                    frames integer not null,
                    final integer not null default 0,
                    dir_synced integer not null default 1,
                    primary key (device, start_ms)
                )
                """
            )
            try:
                self.conn.execute(
                    "alter table chunk_hashes add column dir_synced integer not null default 1"
                )
            except sqlite3.OperationalError:
                pass
            try:
                self.conn.execute(
                    "alter table chunk_hashes add column purged integer not null default 0"
                )
            except sqlite3.OperationalError:
                pass
            self.conn.execute(
                """
                create table if not exists chunk_queue (
                    device text not null,
                    start_ms integer not null,
                    end_ms integer not null,
                    frames integer not null,
                    lost integer not null,
                    bytes integer not null,
                    final integer not null default 0,
                    sha256 text not null default '',
                    committed_samples integer not null default 0,
                    replaying integer not null default 0,
                    enqueued_ms integer not null,
                    state text not null default 'pending',
                    attempts integer not null default 0,
                    next_retry_ms integer not null default 0,
                    last_error text,
                    primary key (device, start_ms)
                )
                """
            )
            for col_def in (
                "sha256 text not null default ''",
                "committed_samples integer not null default 0",
                "replaying integer not null default 0",
            ):
                try:
                    self.conn.execute(f"alter table chunk_queue add column {col_def}")
                except sqlite3.OperationalError:
                    pass

            self.conn.execute(
                "create index if not exists chunk_queue_order "
                "on chunk_queue(device, state, start_ms)"
            )
            self.conn.execute(
                "create index if not exists chunk_queue_span "
                "on chunk_queue(start_ms, end_ms, state)"
            )
            self.conn.execute(
                """
                create table if not exists ingest_state (
                    device text primary key,
                    safe_end_ms integer not null default 0,
                    updated_ms integer not null default 0
                )
                """
            )
            self.conn.execute(
                """
                create table if not exists client_sync_status (
                    device text primary key,
                    schema_version integer not null default 1,
                    status_epoch text not null default '',
                    status_seq integer not null default 0,
                    observed_ms integer not null default 0,
                    latest_observed_ms integer not null default 0,
                    reported_ms integer not null default 0,
                    progress_reported_ms integer not null default 0,
                    pending_chunks integer not null default 0,
                    pending_ms integer not null default 0,
                    oldest_pending_start_ms integer,
                    newest_pending_end_ms integer,
                    uploading_start_ms integer,
                    last_acked_end_ms integer,
                    last_audio_packet_ms integer,
                    last_persisted_end_ms integer,
                    recording_state text not null default 'unknown',
                    pendant_link text not null default 'unknown',
                    pendant_battery integer,
                    storage_error text,
                    failed_chunks integer not null default 0,
                    track_pending integer not null default 0,
                    location_state text not null default 'unknown',
                    app_version text not null default '',
                    app_build text not null default ''
                )
                """
            )
            for col_def in (
                "progress_reported_ms integer not null default 0",
                "latest_observed_ms integer not null default 0",
                "full_status_epoch text not null default ''",
                "full_status_seq integer not null default 0",
                "full_observed_ms integer not null default 0",
                "prev_offset_ms integer",
                "offset_jump_flagged integer not null default 0",
                "progress_epoch text not null default ''",
                "progress_seq integer not null default 0",
                "progress_observed_ms integer not null default 0",
                "progress_pending_chunks integer",
                "progress_pending_ms integer",
                "progress_oldest_pending_start_ms integer",
            ):
                try:
                    self.conn.execute(f"alter table client_sync_status add column {col_def}")
                except sqlite3.OperationalError:
                    pass
            # Backfill separated full_* columns for rows created before Phase 1B
            self.conn.execute(
                "update client_sync_status set full_status_epoch=status_epoch, full_status_seq=status_seq, "
                "full_observed_ms=observed_ms where full_status_epoch='' and reported_ms>0"
            )
            self.conn.execute(
                """
                create table if not exists client_retired_epochs (
                    device text not null,
                    status_epoch text not null,
                    retired_ms integer not null,
                    primary key (device, status_epoch)
                )
                """
            )
            self.conn.execute(
                """
                create table if not exists client_confirmed_coverage (
                    device text not null,
                    day_str text not null,
                    candidate_to_ms integer not null default 0,
                    c1_epoch text not null default '',
                    c1_seq integer not null default 0,
                    c1_reported_ms integer not null default 0,
                    c2_epoch text not null default '',
                    c2_seq integer not null default 0,
                    c2_reported_ms integer not null default 0,
                    covered_until_ms integer not null default 0,
                    invalidation_ver integer not null default 0,
                    updated_ms integer not null default 0,
                    primary key (device, day_str)
                )
                """
            )

            # One-time migration for pre-existing synchronously processed chunks.
            seeded = self.conn.execute(
                "select val from ingest_meta where key='legacy_seeded'"
            ).fetchone()
            if seeded is None:
                has_queue = self.conn.execute("select 1 from chunk_queue limit 1").fetchone()
                if not has_queue:
                    now_ms = int(time.time() * 1000)
                    self.conn.execute(
                        """
                        insert or ignore into ingest_state(device, safe_end_ms, updated_ms)
                        select device, coalesce(max(end_ms), 0), ?
                        from chunks
                        group by device
                        """,
                        (now_ms,),
                    )
                self.conn.execute(
                    "insert or replace into ingest_meta(key, val) values('legacy_seeded', '1')"
                )
            self.conn.execute(
                "insert or ignore into ingest_meta(key, val) values('rev_ver', '1')"
            )
            self._commit()
        except Exception:
            self._rollback()
            raise

    def acquire_instance_lock(self) -> None:
        """Process-level single-instance flock so two servers never race on recovery."""
        if self._lock_fd is not None:
            return
        os.makedirs(self.data_dir, exist_ok=True)
        lock_path = os.path.join(self.data_dir, "molo_ingest.lock")
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            os.close(fd)
            raise RuntimeError(f"另一个 Molo/yuyin 服务实例正在运行（锁冲突：{lock_path}）") from exc
        os.ftruncate(fd, 0)
        os.write(fd, f"{os.getpid()}\n".encode("ascii"))
        self._lock_fd = fd

    def release_instance_lock(self) -> None:
        if self._lock_fd is not None:
            try:
                fcntl.flock(self._lock_fd, fcntl.LOCK_UN)
            except OSError:
                pass
            try:
                os.close(self._lock_fd)
            except OSError:
                pass
            self._lock_fd = None

    def close(self) -> None:
        self._stopping = True
        try:
            self.conn.close()
        except Exception:
            pass
        self.release_instance_lock()

    def wake(self) -> None:
        if self._wake_event is not None:
            self._wake_event.set()

    def _ensure_async_primitives(self) -> None:
        if self._http_lock is None:
            self._http_lock = asyncio.Lock()
        if self._wake_event is None:
            self._wake_event = asyncio.Event()

    # ---------- Startup recovery & consistency ----------

    def startup_recover(self) -> dict[str, int]:
        """Recover interrupted queue items, clean temp files, and verify .opk files."""
        cleaned_tmp = 0
        chunks_root = os.path.join(self.data_dir, "chunks")
        if os.path.isdir(chunks_root):
            for day in os.listdir(chunks_root):
                day_dir = os.path.join(chunks_root, day)
                if not os.path.isdir(day_dir):
                    continue
                for fname in os.listdir(day_dir):
                    if fname.startswith(".") and fname.endswith(".tmp"):
                        try:
                            os.remove(os.path.join(day_dir, fname))
                            cleaned_tmp += 1
                        except OSError:
                            pass

        recovered = 0
        missing = 0
        now_ms = int(time.time() * 1000)

        self._begin_write()
        try:
            cur = self.conn.execute(
                "update chunk_queue set state='pending', replaying=1, next_retry_ms=0 "
                "where state in ('processing', 'buffered')"
            )
            recovered = cur.rowcount or 0

            rows = self.conn.execute(
                "select device, start_ms, sha256 from chunk_queue where state='pending'"
            ).fetchall()
            for dev, start_ms, expected_sha in rows:
                path = chunk_path(self.data_dir, dev, start_ms)
                if not os.path.isfile(path):
                    self.conn.execute(
                        "update chunk_queue set state='failed', last_error=?, next_retry_ms=? "
                        "where device=? and start_ms=?",
                        ("missing_opk_file", now_ms, dev, start_ms),
                    )
                    missing += 1
                elif expected_sha:
                    actual_sha = self._file_sha256(path) or ""
                    if actual_sha != expected_sha:
                        self.conn.execute(
                            "update chunk_queue set state='failed', last_error=?, next_retry_ms=? "
                            "where device=? and start_ms=?",
                            ("opk_sha256_mismatch", now_ms, dev, start_ms),
                        )
                        missing += 1
            if recovered or missing:
                self._bump_rev_in_tx()
            self._commit()
        except Exception:
            self._rollback()
            raise

        self._session_owned_spans.clear()
        self._session_vad_samples.clear()
        self._last_fed_mono.clear()
        self.srv.SESSIONS.clear()

        if recovered or missing or cleaned_tmp:
            self.srv.log(
                f"异步队列启动巡检：恢复待转 {recovered} 包，异常/缺失文件 {missing} 包，清理临时文件 {cleaned_tmp} 个"
            )
        return {"recovered": recovered, "missing": missing, "cleaned_tmp": cleaned_tmp}

    def start(self, app: web.Application) -> asyncio.Task:
        self._ensure_async_primitives()
        self.acquire_instance_lock()
        self._stopping = False
        self.startup_recover()
        self._worker_heartbeat_ms = int(time.time() * 1000)
        self._worker_task = asyncio.create_task(self._worker_loop(app))
        return self._worker_task

    async def stop(self) -> None:
        self._stopping = True
        self.wake()
        if self._worker_task is not None and not self._worker_task.done():
            self._worker_task.cancel()
            try:
                await self._worker_task
            except asyncio.CancelledError:
                pass
        self._worker_task = None
        self.close()

    # ---------- Fast HTTP ingest path ----------

    def _write_atomic(self, final_path: str, body: bytes) -> None:
        parent = os.path.dirname(final_path)
        if not os.path.isdir(parent):
            self._synced_day_dirs.discard(parent)
        os.makedirs(parent, exist_ok=True)
        # P0-G: If this day directory hasn't been confirmed synced in its grandparent yet
        # (including after rmdir + recreate), sync grandparent BEFORE marking it synced.
        if parent not in self._synced_day_dirs:
            grandparent = os.path.dirname(parent)
            if os.path.isdir(grandparent):
                _fsync_dir(grandparent)
        tmp_name = f".{os.path.basename(final_path)}.{os.getpid()}.{secrets.token_hex(4)}.tmp"
        tmp_path = os.path.join(parent, tmp_name)
        replaced = False
        try:
            with open(tmp_path, "wb") as f:
                f.write(body)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp_path, final_path)
            replaced = True
            _fsync_dir(parent)
            self._synced_day_dirs.add(parent)
        except Exception:
            try:
                if os.path.exists(tmp_path):
                    os.remove(tmp_path)
            except OSError:
                pass
            if replaced:
                try:
                    if os.path.exists(final_path):
                        os.remove(final_path)
                except OSError:
                    pass
            raise

    @staticmethod
    def _file_sha256(path: str) -> Optional[str]:
        try:
            with open(path, "rb") as f:
                return hashlib.sha256(f.read()).hexdigest()
        except OSError:
            return None

    def get_expected_sha256(self, device: str, start_ms: int) -> Optional[str]:
        row = self.conn.execute(
            "select sha256 from chunk_hashes where device=? and start_ms=?",
            (device, start_ms),
        ).fetchone()
        return row[0] if row and row[0] else None

    def _check_principal_device_binding(self, req: web.Request, device: str) -> Optional[web.Response]:
        """P0-10: Enforce role & bound_client_device for paired device tokens."""
        role = req.get("principal_role") if hasattr(req, "get") else getattr(req, "principal_role", None)
        if role is None or role == "master":
            return None
        if role == "readonly_agent":
            return web.json_response({"error": "readonly_agent_forbidden"}, status=403)
        bound = req.get("principal_bound_device") if hasattr(req, "get") else getattr(req, "principal_bound_device", None)
        if not bound:
            return web.json_response({"error": "device_binding_required"}, status=403)
        if bound != device:
            return web.json_response({"error": "device_token_mismatch"}, status=403)
        return None

    def _invalidate_coverage_in_tx(self, device: str, start_ms: int, now_ms: int) -> None:
        """P1-04: Invalidate both confirmed and in-progress candidate coverage on late chunk arrival."""
        self.conn.execute(
            "update client_confirmed_coverage set "
            "covered_until_ms = min(covered_until_ms, ?), "
            "candidate_to_ms = min(candidate_to_ms, ?), "
            "c1_epoch='', c1_seq=0, c1_reported_ms=0, "
            "c2_epoch='', c2_seq=0, c2_reported_ms=0, "
            "invalidation_ver = invalidation_ver + 1, "
            "updated_ms = ? "
            "where device=? and max(covered_until_ms, candidate_to_ms) > ?",
            (start_ms, start_ms, now_ms, device, start_ms),
        )

    async def handle_post_chunk(self, req: web.Request) -> web.Response:
        self._ensure_async_primitives()
        try:
            device = _validate_device(req.query.get("device", "phone"))
            if not device:
                return web.json_response({"error": "invalid device"}, status=400)
            start_ms = int(req.query["start_ms"])
            if start_ms < 0 or start_ms > MAX_START_MS:
                return web.json_response({"error": "invalid start_ms"}, status=400)
        except (KeyError, ValueError):
            return web.json_response({"error": "需要 start_ms"}, status=400)

        bind_err = self._check_principal_device_binding(req, device)
        if bind_err is not None:
            return bind_err

        body = await req.read()
        if len(body) > MAX_CHUNK_BYTES:
            return web.json_response({"error": "包过大"}, status=400)
        frames = parse_frames_strict(body)
        if frames is None:
            return web.json_response({"error": "包不完整"}, status=400)
        if not frames:
            return web.json_response({"error": "空的"}, status=400)
        if len(frames) > MAX_CHUNK_FRAMES:
            return web.json_response({"error": "帧数超限"}, status=400)

        end_ms = start_ms + len(frames) * 10
        lost = sum(1 for fr in frames if not fr)
        is_final = 1 if req.query.get("final") == "1" else 0
        digest = hashlib.sha256(body).hexdigest()
        final_path = chunk_path(self.data_dir, device, start_ms)
        ack_base = {"ok": True, "device": device, "start_ms": start_ms, "sha256": digest}
        req_headers = getattr(req, "headers", None)

        async with self._http_lock:
            existing = self.conn.execute(
                "select end_ms, frames, bytes from chunks where device=? and start_ms=?",
                (device, start_ms),
            ).fetchone()
            if existing is not None:
                exp_end, exp_frames, exp_bytes = int(existing[0]), int(existing[1]), int(existing[2])
                hrow = self.conn.execute(
                    "select sha256, frames, final, dir_synced, purged from chunk_hashes where device=? and start_ms=?",
                    (device, start_ms),
                ).fetchone()
                qrow = self.conn.execute(
                    "select state from chunk_queue where device=? and start_ms=?",
                    (device, start_ms),
                ).fetchone()

                if os.path.isfile(final_path):
                    disk_sha = self._file_sha256(final_path)
                    expected_sha = hrow[0] if hrow else disk_sha
                    if (
                        disk_sha != digest
                        or expected_sha != digest
                        or exp_bytes != len(body)
                        or exp_frames != len(frames)
                        or (hrow is not None and int(hrow[2]) != is_final)
                    ):
                        self.srv.log(
                            f"重复包内容不一致（拒绝返回 200）：{device}-{start_ms} "
                            f"req={len(body)}B/{digest[:8]} db={exp_bytes}B disk={(disk_sha or '')[:8]}"
                        )
                        return web.json_response({"error": "duplicate chunk content mismatch"}, status=409)

                    # P0-G: If prior directory fsync failed (dir_synced == 0), MUST re-confirm dir fsync before 200!
                    if hrow is not None and int(hrow[3] or 0) == 0:
                        try:
                            parent = os.path.dirname(final_path)
                            _fsync_dir(parent)
                            grandparent = os.path.dirname(parent)
                            if os.path.isdir(grandparent):
                                _fsync_dir(grandparent)
                            self._begin_write()
                            self.conn.execute(
                                "update chunk_hashes set dir_synced=1 where device=? and start_ms=?",
                                (device, start_ms),
                            )
                            self._commit()
                        except Exception as exc:
                            self._rollback()
                            if _is_disk_full_error(exc):
                                return web.json_response({"error": "disk space full"}, status=507)
                            return web.json_response({"error": f"storage sync failed: {exc}"}, status=500)

                    if qrow is not None and qrow[0] == "failed":
                        self._begin_write()
                        try:
                            self.conn.execute(
                                "update chunk_queue set state='pending', next_retry_ms=0, last_error=null "
                                "where device=? and start_ms=?",
                                (device, start_ms),
                            )
                            self._invalidate_coverage_in_tx(device, start_ms, int(time.time() * 1000))
                            self._bump_rev_in_tx()
                            self._commit()
                        except Exception:
                            self._rollback()
                            raise
                        self.wake()
                        self._maybe_merge_progress_headers(device, req_headers)
                        return web.json_response({**ack_base, "duplicate": True, "requeued": True})
                    self._maybe_merge_progress_headers(device, req_headers)
                    return web.json_response({**ack_base, "duplicate": True})

                # File missing on disk
                needs_dir_sync = hrow is not None and int(hrow[3] or 0) == 0
                was_purged = hrow is not None and int(hrow[4] or 0) == 1
                # P0-03: ONLY return duplicate ACK without rewriting if retention explicitly purged this chunk AND SHA-256 matches!
                if qrow is None and not needs_dir_sync and was_purged:
                    if (
                        exp_bytes != len(body)
                        or exp_frames != len(frames)
                        or hrow[0] != digest
                        or int(hrow[2]) != is_final
                    ):
                        return web.json_response({"error": "duplicate chunk metadata mismatch"}, status=409)
                    self._maybe_merge_progress_headers(device, req_headers)
                    return web.json_response({**ack_base, "duplicate": True, "purged": True})

                if (
                    exp_bytes != len(body)
                    or exp_frames != len(frames)
                    or exp_end != end_ms
                    or (hrow is not None and (hrow[0] != digest or int(hrow[2]) != is_final))
                ):
                    return web.json_response({"error": "repair chunk content mismatch"}, status=409)
                if shutil.disk_usage(self.data_dir).free < MIN_FREE_BYTES:
                    return web.json_response({"error": "disk space low"}, status=507)
                try:
                    # Mark dir_synced=0 before writing so any fsync failure forces re-sync on retry
                    self._begin_write()
                    self.conn.execute(
                        "insert or replace into chunk_hashes(device,start_ms,sha256,frames,final,dir_synced,purged) "
                        "values(?,?,?,?,?,0,0)",
                        (device, start_ms, digest, len(frames), is_final),
                    )
                    self._commit()
                    self._write_atomic(final_path, body)
                    self._begin_write()
                    q_state = qrow[0] if qrow is not None else None
                    if q_state == "failed":
                        self.conn.execute(
                            "update chunk_queue set state='pending', sha256=?, next_retry_ms=0, last_error=null "
                            "where device=? and start_ms=?",
                            (digest, device, start_ms),
                        )
                        self._invalidate_coverage_in_tx(device, start_ms, int(time.time() * 1000))
                    elif q_state is not None:
                        self.conn.execute(
                            "update chunk_queue set sha256=? where device=? and start_ms=?",
                            (digest, device, start_ms),
                        )
                    self.conn.execute(
                        "update chunk_hashes set dir_synced=1, purged=0 where device=? and start_ms=?",
                        (device, start_ms),
                    )
                    self._bump_rev_in_tx()
                    self._commit()
                except Exception as exc:
                    self._rollback()
                    if _is_disk_full_error(exc):
                        return web.json_response({"error": "disk space full"}, status=507)
                    return web.json_response({"error": f"storage persistence failed: {exc}"}, status=500)
                if q_state == "failed":
                    self.wake()
                self._maybe_merge_progress_headers(device, req_headers)
                return web.json_response({**ack_base, "repaired": True})

            # Low-disk space guard (507 keeps file safely on iPhone)
            if shutil.disk_usage(self.data_dir).free < MIN_FREE_BYTES:
                self.srv.log(
                    f"磁盘剩余空间低于 {MIN_FREE_BYTES // (1024 * 1024)} MB，拒收新音频包以保护手机副本"
                )
                return web.json_response({"error": "disk space low"}, status=507)

            # Fail-closed atomic disk write + parent-dir fsync
            try:
                self._write_atomic(final_path, body)
            except Exception as exc:
                if _is_disk_full_error(exc):
                    return web.json_response({"error": "disk space full"}, status=507)
                self.srv.log(f"写盘/目录同步失败（拒绝返回 200）：{device}-{start_ms} {exc!r}")
                return web.json_response({"error": f"storage persistence failed: {exc}"}, status=500)

            # Atomic SQLite commit: every newly enqueued chunk starts with committed_until_ms = 0
            now_ms = int(time.time() * 1000)
            try:
                self._begin_write()
                self.conn.execute(
                    "insert or ignore into ingest_state(device, safe_end_ms, updated_ms) values(?, 0, ?)",
                    (device, now_ms),
                )
                self.conn.execute(
                    "insert into chunks(device,start_ms,end_ms,frames,lost,bytes,received_ms) "
                    "values(?,?,?,?,?,?,?)",
                    (device, start_ms, end_ms, len(frames), lost, len(body), now_ms),
                )
                self.conn.execute(
                    "insert into chunk_hashes(device,start_ms,sha256,frames,final,dir_synced,purged) values(?,?,?,?,?,1,0)",
                    (device, start_ms, digest, len(frames), is_final),
                )
                self.conn.execute(
                    "insert into chunk_queue("
                    "device,start_ms,end_ms,frames,lost,bytes,final,sha256,committed_samples,replaying,"
                    "enqueued_ms,state,attempts,next_retry_ms,last_error"
                    ") values(?,?,?,?,?,?,?,?,0,0,?,'pending',0,0,null)",
                    (device, start_ms, end_ms, len(frames), lost, len(body), is_final, digest, now_ms),
                )
                self._invalidate_coverage_in_tx(device, start_ms, now_ms)
                self._bump_rev_in_tx()
                self._commit()
            except Exception as exc:
                self._rollback()
                try:
                    if os.path.exists(final_path):
                        os.remove(final_path)
                        _fsync_dir(os.path.dirname(final_path))
                except OSError:
                    pass
                if _is_disk_full_error(exc):
                    return web.json_response({"error": "disk space full"}, status=507)
                if isinstance(exc, sqlite3.IntegrityError):
                    return web.json_response({"error": "chunk insert conflict"}, status=409)
                raise

        self.srv.STATS["chunks"] += 1
        self._maybe_merge_progress_headers(device, req_headers)
        self.wake()
        return web.json_response({**ack_base, "frames": len(frames), "lost": lost, "queued": True})

    def mark_chunk_purged(self, device: str, start_ms: int) -> None:
        """Record that raw .opk audio was legitimately deleted by retention policy (P0-03)."""
        self._begin_write()
        try:
            self.conn.execute(
                "update chunk_hashes set purged=1 where device=? and start_ms=?",
                (device, start_ms),
            )
            self._commit()
        except Exception:
            self._rollback()
            raise

    # ---------- Client sync status (monotonically versioned, crash-persistent) ----------

    def _check_and_retire_epoch_in_tx(
        self, device: str, prev_epoch: str, prev_seq: int, prev_obs: int,
        new_epoch: str, new_seq: int, new_obs: int, now_ms: int
    ) -> bool:
        """P1-12: Strict cross-epoch monotonicity with retired-epoch tombstones (old epoch can NEVER resurrect)."""
        if not prev_epoch:
            return True
        if new_epoch == prev_epoch:
            return new_seq > prev_seq
        # Reject any epoch that was already retired earlier!
        if self.conn.execute(
            "select 1 from client_retired_epochs where device=? and status_epoch=?",
            (device, new_epoch),
        ).fetchone():
            return False
        if new_obs <= prev_obs:
            return False
        self.conn.execute(
            "insert or replace into client_retired_epochs(device, status_epoch, retired_ms) values(?,?,?)",
            (device, prev_epoch, now_ms),
        )
        return True

    def _maybe_merge_progress_headers(self, device: str, headers: Any) -> None:
        """P1-02: Write X-Molo-* headers strictly to separated progress_* columns; never clobber full heartbeat state."""
        if not headers:
            return
        try:
            raw_chunks = headers.get("X-Molo-Pending-Chunks")
            raw_ms = headers.get("X-Molo-Pending-Ms")
            raw_epoch = headers.get("X-Molo-Status-Epoch")
            raw_seq = headers.get("X-Molo-Status-Seq")
            if raw_chunks is None or raw_ms is None or raw_epoch is None or raw_seq is None:
                return
            pend_chunks = int(raw_chunks)
            pend_ms = int(raw_ms)
            seq = int(raw_seq)
            epoch = str(raw_epoch).strip()[:64]
            if not epoch or pend_chunks < 0 or pend_chunks > 1_000_000 or pend_ms < 0 or pend_ms > 365 * 86_400_000 or seq < 0:
                return
            raw_obs = headers.get("X-Molo-Observed-Ms")
            now_ms = int(time.time() * 1000)
            obs_ms = int(raw_obs) if raw_obs is not None else now_ms
            if obs_ms < 0 or obs_ms > MAX_START_MS or abs(obs_ms - now_ms) > MAX_CLOCK_SKEW_MS:
                return
            raw_oldest = headers.get("X-Molo-Oldest-Pending-Ms")
            oldest_ms = int(raw_oldest) if raw_oldest not in (None, "") else None
            if oldest_ms is not None and (oldest_ms < 0 or oldest_ms > MAX_START_MS):
                oldest_ms = None
            raw_up = headers.get("X-Molo-Uploading-Ms")
            up_ms = int(raw_up) if raw_up not in (None, "") else None
            if up_ms is not None and (up_ms < 0 or up_ms > MAX_START_MS):
                up_ms = None

            self._begin_write()
            try:
                prev = self.conn.execute(
                    "select full_status_epoch, full_status_seq, progress_epoch, progress_seq, "
                    "max(observed_ms, latest_observed_ms), progress_observed_ms, prev_offset_ms, reported_ms "
                    "from client_sync_status where device=?",
                    (device,),
                ).fetchone()
                if prev is not None:
                    # P1-01: Reject progress header with suspicious adjacent clock offset jump!
                    if prev[6] is not None:
                        p_rep_ms = int(prev[7] or 0)
                        if p_rep_ms <= 0 or abs(now_ms - p_rep_ms) <= 3600_000:
                            if abs((obs_ms - now_ms) - int(prev[6])) > MAX_OFFSET_JUMP_MS:
                                self._rollback()
                                return
                    full_ep = str(prev[0] or "")
                    cur_prog_ep = str(prev[2] or full_ep)
                    cur_prog_seq = int(prev[3] or prev[1] or 0)
                    cur_prog_obs = int(prev[5] or 0)
                    if cur_prog_ep == epoch and seq <= cur_prog_seq:
                        self._rollback()
                        return
                    if cur_prog_ep and cur_prog_ep != epoch:
                        # P0-02 FIX: NEVER let a late progress header from an old epoch (including current full_status_epoch)
                        # or an older observation overwrite a newer unconfirmed progress_epoch!
                        if full_ep and epoch == full_ep and cur_prog_ep != full_ep:
                            self._rollback()
                            return
                        if obs_ms <= cur_prog_obs:
                            self._rollback()
                            return
                        if self.conn.execute(
                            "select 1 from client_retired_epochs where device=? and status_epoch=?",
                            (device, epoch),
                        ).fetchone():
                            self._rollback()
                            return
                if prev is None:
                    self.conn.execute(
                        "insert into client_sync_status("
                        "device, status_epoch, status_seq, observed_ms, latest_observed_ms, reported_ms, "
                        "progress_epoch, progress_seq, progress_observed_ms, progress_reported_ms, "
                        "progress_pending_chunks, progress_pending_ms, progress_oldest_pending_start_ms, "
                        "pending_chunks, pending_ms, oldest_pending_start_ms, uploading_start_ms"
                        ") values(?,?,?,?,?,0,?,?,?,?,?,?,?,?,?,?,?)",
                        (
                            device, "", 0, 0, 0,
                            epoch, seq, obs_ms, now_ms, pend_chunks, pend_ms, oldest_ms,
                            0, 0, None, up_ms,
                        ),
                    )
                else:
                    # P0-02: Progress headers ONLY update progress_* columns; NEVER mutate full_* / authoritative pending_*!
                    self.conn.execute(
                        "update client_sync_status set "
                        "progress_epoch=?, progress_seq=?, progress_observed_ms=?, progress_reported_ms=?, "
                        "progress_pending_chunks=?, progress_pending_ms=?, progress_oldest_pending_start_ms=?, uploading_start_ms=? "
                        "where device=?",
                        (epoch, seq, obs_ms, now_ms, pend_chunks, pend_ms, oldest_ms, up_ms, device),
                    )
                self._commit()
            except Exception:
                self._rollback()
                raise
        except Exception as exc:  # noqa: BLE001
            self.srv.log(f"忽略异常进度请求头：{device} {exc}")

    async def handle_post_client_status(self, req: web.Request) -> web.Response:
        self._ensure_async_primitives()
        raw = await req.read()
        if len(raw) > MAX_CLIENT_STATUS_BYTES:
            return web.json_response({"error": "payload too large"}, status=400)
        try:
            body = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            return web.json_response({"error": "invalid json"}, status=400)
        if not isinstance(body, dict):
            return web.json_response({"error": "json object required"}, status=400)

        device = _validate_device(body.get("device"))
        if not device:
            return web.json_response({"error": "invalid device"}, status=400)
        bind_err = self._check_principal_device_binding(req, device)
        if bind_err is not None:
            return bind_err
        schema_ver = _strict_int(body.get("schema_version", 1), 1, 10)
        ok_ep, epoch = _opt_str(body.get("status_epoch"), 64)
        seq = _strict_int(body.get("status_seq"), 0, 2**62)
        obs_ms = _strict_int(body.get("observed_ms"), 0, MAX_START_MS)
        pend_chunks = _strict_int(body.get("pending_chunks"), 0, 1_000_000)
        pend_ms = _strict_int(body.get("pending_ms"), 0, 365 * 86_400_000)
        failed_chunks = _strict_int(body.get("failed_chunks", 0), 0, 1_000_000)
        track_pending = _strict_int(body.get("track_pending", 0), 0, 1_000_000)
        if (
            schema_ver is None
            or not ok_ep
            or not epoch
            or seq is None
            or obs_ms is None
            or pend_chunks is None
            or pend_ms is None
            or failed_chunks is None
            or track_pending is None
        ):
            return web.json_response({"error": "invalid required fields"}, status=400)

        ok_o1, oldest_ms = _opt_strict_int(body.get("oldest_pending_start_ms"), 0, MAX_START_MS)
        ok_o2, newest_ms = _opt_strict_int(body.get("newest_pending_end_ms"), 0, MAX_START_MS)
        ok_o3, uploading_ms = _opt_strict_int(body.get("uploading_start_ms"), 0, MAX_START_MS)
        ok_o4, acked_ms = _opt_strict_int(body.get("last_acked_end_ms"), 0, MAX_START_MS)
        ok_o5, pkt_ms = _opt_strict_int(body.get("last_audio_packet_ms"), 0, MAX_START_MS)
        ok_o6, pers_ms = _opt_strict_int(body.get("last_persisted_end_ms"), 0, MAX_START_MS)
        ok_bat, battery = _opt_strict_int(body.get("pendant_battery"), 0, 100)
        ok_err, storage_err = _opt_str(body.get("storage_error"), 200)
        ok_ver, app_ver = _opt_str(body.get("app_version", ""), 32)
        ok_bld, app_bld = _opt_str(body.get("app_build", ""), 32)
        if not all((ok_o1, ok_o2, ok_o3, ok_o4, ok_o5, ok_o6, ok_bat, ok_err, ok_ver, ok_bld)):
            return web.json_response({"error": "invalid optional fields"}, status=400)

        rec_state = str(body.get("recording_state") or "unknown").strip()
        link_state = str(body.get("pendant_link") or "unknown").strip()
        loc_state = str(body.get("location_state") or "unknown").strip()
        if rec_state not in _RECORDING_STATES or link_state not in _PENDANT_LINKS or loc_state not in _LOCATION_STATES:
            return web.json_response({"error": "invalid state enum"}, status=400)

        now_ms = int(time.time() * 1000)
        # P0-01 / P1-01: Extreme future clock skew flags untrusted on existing row & rejects without advancing watermarks!
        if obs_ms > now_ms + MAX_CLOCK_SKEW_MS:
            async with self._http_lock:
                self._begin_write()
                try:
                    self.conn.execute(
                        "update client_sync_status set offset_jump_flagged=1 where device=?",
                        (device,),
                    )
                    self._commit()
                except Exception:
                    self._rollback()
            return web.json_response({"ok": False, "error": "clock_skew_rejected", "reported_ms": now_ms}, status=400)

        cur_offset_ms = obs_ms - now_ms
        async with self._http_lock:
            self._begin_write()
            try:
                prev = self.conn.execute(
                    "select full_status_epoch, full_status_seq, "
                    "case when coalesce(offset_jump_flagged, 0) = 0 "
                    "then max(observed_ms, latest_observed_ms) "
                    "else latest_observed_ms end, "
                    "prev_offset_ms, reported_ms, progress_epoch, progress_seq, progress_observed_ms, progress_reported_ms, "
                    "progress_pending_chunks, progress_pending_ms, progress_oldest_pending_start_ms "
                    "from client_sync_status where device=?",
                    (device,),
                ).fetchone()
                prev_trusted_latest = int(prev[2] or 0) if prev is not None else 0
                prev_prog_obs = int(prev[7] or 0) if prev is not None else 0

                # P1-01 FIX: Evaluate clock trustworthiness BEFORE retiring any trusted epoch!
                clock_bad = abs(cur_offset_ms) > MAX_CLOCK_SKEW_MS
                offset_jump = 0
                if prev is not None and prev[3] is not None:
                    prev_rep = int(prev[4] or 0)
                    if prev_rep <= 0 or abs(now_ms - prev_rep) <= 3600_000:
                        if abs(cur_offset_ms - int(prev[3])) > MAX_OFFSET_JUMP_MS:
                            offset_jump = 1
                is_untrusted = clock_bad or (offset_jump == 1)

                if is_untrusted and prev is not None:
                    # Same-epoch stale check still applies; cross-epoch untrusted MUST NOT retire trusted prev epoch!
                    if str(prev[0] or "") == epoch and seq <= int(prev[1] or 0):
                        self._rollback()
                        return web.json_response({"ok": True, "stale": True, "reported_ms": now_ms})
                    self.conn.execute(
                        "update client_sync_status set offset_jump_flagged=1 where device=?",
                        (device,),
                    )
                    self._commit()
                    return web.json_response({"ok": True, "stale": False, "clock_untrusted": True, "reported_ms": now_ms})

                # Trusted heartbeat: check epoch retirement against max(trusted_full_watermark, verified_progress_obs)
                epoch_check_obs = max(prev_trusted_latest, prev_prog_obs) if (prev is not None and str(prev[5] or "") != epoch) else prev_trusted_latest
                if prev is not None and not self._check_and_retire_epoch_in_tx(
                    device, str(prev[0] or ""), int(prev[1] or 0), epoch_check_obs, epoch, seq, obs_ms, now_ms
                ):
                    self._rollback()
                    return web.json_response({"ok": True, "stale": True, "reported_ms": now_ms})

                # P1-01: Trusted watermark is strictly advanced ONLY by clock-verified full heartbeats (NEVER progress_observed_ms)!
                new_latest_obs = prev_trusted_latest if is_untrusted else max(prev_trusted_latest, obs_ms)
                saved_offset = (int(prev[3]) if (prev is not None and prev[3] is not None) else None) if is_untrusted else cur_offset_ms
                # P0-02: Preserve newer progress_* columns both within same epoch AND when a newer unretired epoch's progress arrived first!
                p_ep, p_seq, p_obs, p_rep, p_pc, p_pm, p_old = (
                    (str(prev[5] or ""), int(prev[6] or 0), int(prev[7] or 0), int(prev[8] or 0), prev[9], prev[10], prev[11])
                    if prev is not None else ("", 0, 0, 0, None, None, None)
                )
                p_ep_retired = False
                if p_ep and p_ep != epoch:
                    p_ep_retired = (
                        self.conn.execute(
                            "select 1 from client_retired_epochs where device=? and status_epoch=?",
                            (device, p_ep),
                        ).fetchone()
                        is not None
                    )
                keep_prev_prog = (
                    is_untrusted
                    or (bool(p_ep) and p_ep == epoch and p_seq > seq)
                    or (bool(p_ep) and p_ep != epoch and not p_ep_retired)
                )
                if not keep_prev_prog:
                    p_ep, p_seq, p_obs, p_rep, p_pc, p_pm, p_old = epoch, seq, obs_ms, now_ms, pend_chunks, pend_ms, oldest_ms

                self.conn.execute(
                    "insert into client_sync_status("
                    "device, schema_version, status_epoch, status_seq, observed_ms, latest_observed_ms, reported_ms, progress_reported_ms, "
                    "full_status_epoch, full_status_seq, full_observed_ms, prev_offset_ms, offset_jump_flagged, "
                    "progress_epoch, progress_seq, progress_observed_ms, progress_pending_chunks, progress_pending_ms, progress_oldest_pending_start_ms, "
                    "pending_chunks, pending_ms, oldest_pending_start_ms, newest_pending_end_ms, "
                    "uploading_start_ms, last_acked_end_ms, last_audio_packet_ms, last_persisted_end_ms, "
                    "recording_state, pendant_link, pendant_battery, storage_error, failed_chunks, "
                    "track_pending, location_state, app_version, app_build"
                    ") values(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) "
                    "on conflict(device) do update set "
                    "schema_version=excluded.schema_version, status_epoch=excluded.status_epoch, status_seq=excluded.status_seq, "
                    "observed_ms=excluded.observed_ms, latest_observed_ms=excluded.latest_observed_ms, reported_ms=excluded.reported_ms, "
                    "progress_reported_ms=excluded.progress_reported_ms, full_status_epoch=excluded.full_status_epoch, "
                    "full_status_seq=excluded.full_status_seq, full_observed_ms=excluded.full_observed_ms, "
                    "prev_offset_ms=excluded.prev_offset_ms, offset_jump_flagged=excluded.offset_jump_flagged, "
                    "progress_epoch=excluded.progress_epoch, progress_seq=excluded.progress_seq, "
                    "progress_observed_ms=excluded.progress_observed_ms, progress_pending_chunks=excluded.progress_pending_chunks, "
                    "progress_pending_ms=excluded.progress_pending_ms, progress_oldest_pending_start_ms=excluded.progress_oldest_pending_start_ms, "
                    "pending_chunks=excluded.pending_chunks, pending_ms=excluded.pending_ms, "
                    "oldest_pending_start_ms=excluded.oldest_pending_start_ms, newest_pending_end_ms=excluded.newest_pending_end_ms, "
                    "uploading_start_ms=excluded.uploading_start_ms, last_acked_end_ms=excluded.last_acked_end_ms, "
                    "last_audio_packet_ms=excluded.last_audio_packet_ms, last_persisted_end_ms=excluded.last_persisted_end_ms, "
                    "recording_state=excluded.recording_state, pendant_link=excluded.pendant_link, "
                    "pendant_battery=excluded.pendant_battery, storage_error=excluded.storage_error, "
                    "failed_chunks=excluded.failed_chunks, track_pending=excluded.track_pending, "
                    "location_state=excluded.location_state, app_version=excluded.app_version, app_build=excluded.app_build",
                    (
                        device, schema_ver, epoch, seq, obs_ms, new_latest_obs, now_ms, p_rep,
                        epoch, seq, obs_ms, saved_offset, 1 if is_untrusted else 0,
                        p_ep, p_seq, p_obs, p_pc, p_pm, p_old,
                        pend_chunks, pend_ms, oldest_ms, newest_ms,
                        uploading_ms, acked_ms, pkt_ms, pers_ms,
                        rec_state, link_state, battery, storage_err, failed_chunks,
                        track_pending, loc_state, app_ver or "", app_bld or "",
                    ),
                )
                self._commit()
            except Exception:
                self._rollback()
                raise
        return web.json_response({"ok": True, "stale": False, "clock_untrusted": is_untrusted, "reported_ms": now_ms})

    def _row_to_phone_sync(self, row: Any, now_ms: int) -> dict[str, Any]:
        reported_ms = int(row[5] or 0)
        prog_ms = int(row[6] or 0)
        full_ep = str(row[24] or row[2] or "")
        full_seq = int(row[25] or row[3] or 0)
        full_obs = int(row[26] or row[4] or 0)
        offset_jump = bool(row[27])
        prog_ep = str(row[28] or "")
        prog_seq = int(row[29] or 0)

        # P0-01 / P1-01: Exact millisecond freshness bounds [0, 120_000] (never truncate 120,999ms to 120s!)
        raw_full_age_ms = (now_ms - reported_ms) if reported_ms > 0 else 999_999_000
        full_age = int(raw_full_age_ms // 1000)
        clock_untrusted = (
            reported_ms <= 0
            or full_obs <= 0
            or reported_ms > now_ms + MAX_CLOCK_SKEW_MS
            or full_obs > now_ms + MAX_CLOCK_SKEW_MS
            or abs(full_obs - reported_ms) > MAX_CLOCK_SKEW_MS
            or offset_jump
        )
        same_ep_prog = bool(full_ep) and prog_ep == full_ep and prog_seq > full_seq
        prog_ref = max(reported_ms, prog_ms) if (bool(full_ep) and prog_ep == full_ep and prog_seq >= full_seq) else reported_ms
        raw_prog_age_ms = (now_ms - prog_ref) if prog_ref > 0 else 999_999_000
        prog_age = int(raw_prog_age_ms // 1000)

        if raw_full_age_ms < 0:
            full_fresh = "untrusted"
        elif raw_full_age_ms > 300_000:
            full_fresh = "offline"
        elif raw_full_age_ms > 120_000:
            full_fresh = "stale"
        elif clock_untrusted:
            full_fresh = "untrusted"
        else:
            full_fresh = "fresh"

        if raw_prog_age_ms < 0:
            prog_fresh = "untrusted"
        elif raw_prog_age_ms <= 120_000:
            prog_fresh = "fresh"
        elif raw_prog_age_ms <= 300_000:
            prog_fresh = "stale"
        else:
            prog_fresh = "offline"

        # Display fields (for UI dashboard) vs independent authoritative full-heartbeat fields (for readiness!)
        full_pending_chunks = int(row[7])
        full_pending_ms = int(row[8])
        full_oldest_ms = row[9]
        eff_pending_chunks = int(row[30]) if (same_ep_prog and row[30] is not None) else full_pending_chunks
        eff_pending_ms = int(row[31]) if (same_ep_prog and row[31] is not None) else full_pending_ms
        eff_oldest_ms = row[32] if same_ep_prog else full_oldest_ms

        return {
            "device": row[0],
            "schema_version": int(row[1]),
            "status_epoch": full_ep,
            "status_seq": full_seq,
            "observed_ms": full_obs,
            "full_observed_ms": full_obs,
            "reported_ms": reported_ms,
            "progress_reported_ms": prog_ms,
            "age_sec": full_age,
            "age_ms": raw_full_age_ms,
            "progress_age_sec": prog_age,
            "freshness": full_fresh,
            "upload_freshness": prog_fresh,
            "clock_untrusted": clock_untrusted,
            "offset_jump_flagged": offset_jump,
            "progress_epoch_mismatch": bool(prog_ep) and prog_ep != full_ep,
            "pending_chunks": eff_pending_chunks,
            "pending_ms": eff_pending_ms,
            "oldest_pending_start_ms": eff_oldest_ms,
            "full_pending_chunks": full_pending_chunks,
            "full_pending_ms": full_pending_ms,
            "full_oldest_pending_start_ms": full_oldest_ms,
            "newest_pending_end_ms": row[10],
            "uploading_start_ms": row[11],
            "last_acked_end_ms": row[12],
            "last_audio_packet_ms": row[13],
            "last_persisted_end_ms": row[14],
            "recording_state": row[15],
            "pendant_link": row[16],
            "pendant_battery": row[17],
            "storage_error": row[18],
            "failed_chunks": int(row[19]),
            "track_pending": int(row[20]),
            "location_state": row[21],
            "app_version": row[22],
            "app_build": row[23],
        }

    def get_phone_sync(self, device: Optional[str] = None) -> Optional[dict[str, Any]]:
        cols = (
            "device, schema_version, status_epoch, status_seq, observed_ms, reported_ms, progress_reported_ms, "
            "pending_chunks, pending_ms, oldest_pending_start_ms, newest_pending_end_ms, "
            "uploading_start_ms, last_acked_end_ms, last_audio_packet_ms, last_persisted_end_ms, "
            "recording_state, pendant_link, pendant_battery, storage_error, failed_chunks, "
            "track_pending, location_state, app_version, app_build, "
            "full_status_epoch, full_status_seq, full_observed_ms, offset_jump_flagged, "
            "progress_epoch, progress_seq, progress_pending_chunks, progress_pending_ms, progress_oldest_pending_start_ms "
        )
        if device is not None:
            row = self.conn.execute(f"select {cols} from client_sync_status where device=?", (device,)).fetchone()
        else:
            row = self.conn.execute(
                f"select {cols} from client_sync_status order by reported_ms desc, progress_reported_ms desc limit 1"
            ).fetchone()
        if not row:
            return None
        return self._row_to_phone_sync(row, int(time.time() * 1000))

    # ---------- Queue & coordination queries ----------

    def _get_safe_end_ms(self, device: str) -> int:
        row = self.conn.execute(
            "select safe_end_ms from ingest_state where device=?", (device,)
        ).fetchone()
        return int(row[0] or 0) if row else 0

    def pending_count(self) -> int:
        row = self.conn.execute(
            "select count(*) from chunk_queue where state in ('pending', 'processing', 'buffered')"
        ).fetchone()
        return int(row[0]) if row else 0

    def runnable_pending_count(self) -> int:
        now_ms = int(time.time() * 1000)
        row = self.conn.execute(
            "select count(*) from chunk_queue "
            "where state='processing' or (state='pending' and next_retry_ms<=?)",
            (now_ms,),
        ).fetchone()
        return int(row[0]) if row else 0

    def is_chunk_protected(self, device: str, start_ms: int) -> bool:
        """True if retention must NOT delete this .opk file."""
        if self.srv.STATE.get("rebuild") and self.srv.STATE["rebuild"].get("running"):
            return True
        if self.conn.execute(
            "select 1 from chunk_queue where device=? and start_ms=?",
            (device, start_ms),
        ).fetchone():
            return True
        safe_end = self._get_safe_end_ms(device)
        row = self.conn.execute(
            "select end_ms from chunks where device=? and start_ms=?",
            (device, start_ms),
        ).fetchone()
        if row:
            end_ms = int(row[0])
            if end_ms > safe_end:
                return True
            if self.conn.execute(
                "select 1 from utt where device=? and pass=1 and end_ms>? and start_ms<? limit 1",
                (device, start_ms - 500, end_ms + 500),
            ).fetchone():
                return True
        return False

    def has_overlap(self, a_ms: int, b_ms: int, device: Optional[str] = None) -> bool:
        if device is not None:
            row = self.conn.execute(
                "select 1 from chunk_queue where device=? and end_ms>? and start_ms<? limit 1",
                (device, a_ms, b_ms),
            ).fetchone()
        else:
            row = self.conn.execute(
                "select 1 from chunk_queue where end_ms>? and start_ms<? limit 1",
                (a_ms, b_ms),
            ).fetchone()
        return row is not None

    def has_failed_overlap(self, a_ms: int, b_ms: int, device: Optional[str] = None) -> bool:
        """P1-05: Check if a permanent failed chunk overlaps [a_ms, b_ms) so isolated failure gaps never stall later days."""
        if device is not None:
            row = self.conn.execute(
                "select 1 from chunk_queue where device=? and state='failed' and end_ms>? and start_ms<? limit 1",
                (device, a_ms, b_ms),
            ).fetchone()
        else:
            row = self.conn.execute(
                "select 1 from chunk_queue where state='failed' and end_ms>? and start_ms<? limit 1",
                (a_ms, b_ms),
            ).fetchone()
        return row is not None

    def finalizable_until_ms(self, device: str) -> Optional[int]:
        """P1-05: Only active non-failed queue rows & live session cap tail finalization; failed chunks are isolated per-segment."""
        row = self.conn.execute(
            "select min(start_ms) from chunk_queue where device=? and state in ('pending','processing','buffered')",
            (device,),
        ).fetchone()
        bounds = []
        if row and row[0] is not None:
            bounds.append(int(row[0]) - self.srv.SEG_GAP_MS)
        ses = self.srv.SESSIONS.get(device)
        if ses is not None and ses.end_ms is not None:
            bounds.append(self._get_safe_end_ms(device))
        return min(bounds) if bounds else None

    def _has_in_flight_session_overlap(self, device: str, from_ms: int, to_ms: int) -> bool:
        """P0-03: Convert _session_owned_spans (start_ms, vad_start_sample, vad_end_sample) + committed_samples to real uncommitted ms."""
        rate = int(getattr(self.srv, "RATE", 16000)) or 16000
        spans = list(self._session_owned_spans.get(device) or [])
        if spans:
            starts = [int(s[0]) for s in spans]
            marks = ",".join("?" * len(starts))
            comm_map = {
                int(r[0]): (int(r[1]), int(r[2] or 0))
                for r in self.conn.execute(
                    f"select start_ms, end_ms, committed_samples from chunk_queue where device=? and start_ms in ({marks})",
                    (device, *starts),
                ).fetchall()
            }
            for chunk_start_ms, v_start, v_end in spans:
                c_end, c_comm = comm_map.get(int(chunk_start_ms), (int(chunk_start_ms) + max(0, int(v_end) - int(v_start)) * 1000 // rate, 0))
                uncommitted_start_ms = int(chunk_start_ms) + (c_comm * 1000 // rate)
                uncommitted_end_ms = max(uncommitted_start_ms, c_end)
                if uncommitted_end_ms > from_ms and uncommitted_start_ms < to_ms:
                    return True
            return False
        ses = self.srv.SESSIONS.get(device)
        if ses is not None and ses.end_ms is not None:
            safe_end = self._get_safe_end_ms(device)
            if int(ses.end_ms) > from_ms and safe_end < to_ms:
                return True
        return False

    @staticmethod
    def _server_hard_fallback_eligible(stage: str, date_str: str, from_ms: int, to_ms: int, cur_now_ms: int) -> bool:
        """P0-01: Server-authoritative wall-clock eligibility strictly derived from [from_ms, to_ms) interval date."""
        if not stage:
            return False
        start_d = datetime.datetime.fromtimestamp(from_ms / 1000).astimezone().date().isoformat()
        end_d = datetime.datetime.fromtimestamp(max(from_ms, to_ms - 1) / 1000).astimezone().date().isoformat()
        if start_d != end_d:
            return False
        # Caller CANNOT spoof a historical date for a current-day interval!
        if date_str and date_str != start_d:
            return False
        now_dt = datetime.datetime.fromtimestamp(cur_now_ms / 1000).astimezone()
        today_iso = now_dt.date().isoformat()
        if start_d < today_iso:
            return True
        if start_d > today_iso:
            return False
        hm = (now_dt.hour, now_dt.minute)
        if stage == "work_base":
            return hm >= (21, 0)
        if stage == "evening_base":
            return hm >= (22, 20)
        if stage == "late_delta":
            return hm >= (23, 45)
        if stage == "correction_delta":
            return to_ms <= cur_now_ms - 600_000
        return False

    def get_interval_readiness(
        self,
        from_ms: int,
        to_ms: int,
        *,
        asr_ok: bool,
        rebuild_running: bool,
        device: Optional[str] = None,
        now_ms: Optional[int] = None,
        hard_fallback: bool = False,
        stage: str = "",
        date_str: str = "",
        enforce_server_fallback: bool = False,
    ) -> dict[str, Any]:
        """Phase 1B v2.11 interval readiness gate (event-loop synchronous indexed snapshot with rev_ver check)."""
        cur_now = int(now_ms if now_ms is not None else time.time() * 1000)
        if enforce_server_fallback or (stage and date_str):
            eff_hard_fallback = self._server_hard_fallback_eligible(stage, date_str, from_ms, to_ms, cur_now)
        else:
            eff_hard_fallback = bool(hard_fallback)

        def _snapshot() -> tuple[str, dict[str, Any]]:
            rv1 = self.conn.execute("select val from ingest_meta where key='rev_ver'").fetchone()
            rev_before = str(rv1[0]) if rv1 else "0"

            if device is not None:
                devices = [device]
            else:
                dev_set: set[str] = set()
                for sql, params in (
                    ("select distinct device from chunks where end_ms>? and start_ms<?", (from_ms, to_ms)),
                    ("select distinct device from chunk_queue where end_ms>? and start_ms<?", (from_ms, to_ms)),
                    ("select distinct device from utt where start_ms>=? and start_ms<?", (from_ms, to_ms)),
                ):
                    for (d,) in self.conn.execute(sql, params).fetchall():
                        if d:
                            dev_set.add(str(d))
                # Prefer explicitly bound active capture devices so retired test devices never permanently block readiness!
                bound_active: set[str] = set()
                try:
                    for (bd,) in self.conn.execute(
                        "select distinct bound_client_device from devices where revoked=0 and role='capture' and bound_client_device is not null"
                    ).fetchall():
                        if bd:
                            bound_active.add(str(bd))
                except sqlite3.OperationalError:
                    pass
                if bound_active:
                    dev_set.update(bound_active)
                else:
                    for (d,) in self.conn.execute("select distinct device from client_sync_status").fetchall():
                        if d:
                            dev_set.add(str(d))
                devices = sorted(dev_set)

            tot_q_pending = 0
            tot_q_failed = 0
            tot_drafts = 0
            tot_sentences = 0
            tot_pending_ms = 0
            any_inflight_overlap = False
            all_mac_ready = asr_ok and (not rebuild_running)
            all_phone_queue_ready = bool(devices)
            all_track_ready = bool(devices)
            all_confirmed_tail = bool(devices)
            blocking_reasons: list[str] = []
            if not asr_ok:
                blocking_reasons.append("asr_down")
            if rebuild_running:
                blocking_reasons.append("rebuild_running")
            if not devices:
                blocking_reasons.append("no_registered_devices")

            per_device: list[dict[str, Any]] = []
            for dev in devices:
                d_reasons: list[str] = []
                qrow = self.conn.execute(
                    "select "
                    "coalesce(sum(state in ('pending','processing','buffered')), 0), "
                    "coalesce(sum(state='failed'), 0), "
                    "coalesce(sum(case when state in ('pending','processing','buffered') then max(0, min(end_ms, ?)-max(start_ms, ?)) else 0 end), 0) "
                    "from chunk_queue where device=? and end_ms>? and start_ms<?",
                    (to_ms, from_ms, dev, from_ms, to_ms),
                ).fetchone()
                q_pend, q_fail, q_pend_ms = int(qrow[0] or 0), int(qrow[1] or 0), int(qrow[2] or 0)
                urow = self.conn.execute(
                    "select count(*), coalesce(sum(pass=1), 0) from utt where device=? and start_ms>=? and start_ms<?",
                    (dev, from_ms, to_ms),
                ).fetchone()
                sents, drafts = int(urow[0] or 0), int(urow[1] or 0)
                inflight_ov = self._has_in_flight_session_overlap(dev, from_ms, to_ms)

                tot_q_pending += q_pend
                tot_q_failed += q_fail
                tot_drafts += drafts
                tot_sentences += sents
                tot_pending_ms += q_pend_ms
                any_inflight_overlap = any_inflight_overlap or inflight_ov

                if q_pend > 0:
                    d_reasons.append("queue_pending")
                if q_fail > 0:
                    d_reasons.append("queue_failed")
                if drafts > 0:
                    d_reasons.append("drafts_pending")
                if inflight_ov:
                    d_reasons.append("in_flight_session_overlap")
                d_mac_ready = asr_ok and (not rebuild_running) and q_pend == 0 and q_fail == 0 and drafts == 0 and (not inflight_ov)
                all_mac_ready = all_mac_ready and d_mac_ready

                # Phone sync check
                ps = self.get_phone_sync(dev)
                d_phone_queue_ready = False
                d_track_ready = False
                d_tail_conf = "provisional_tail"
                d_phone_proof = "none"

                # Check persisted coverage (only populated by future schema_version >= 2!)
                day_str = datetime.datetime.fromtimestamp(from_ms / 1000).date().isoformat()
                cov = self.conn.execute(
                    "select covered_until_ms from client_confirmed_coverage where device=? and day_str=?",
                    (dev, day_str),
                ).fetchone()
                has_persisted_cov = bool(cov and int(cov[0] or 0) >= to_ms)

                if ps is None:
                    if has_persisted_cov:
                        d_phone_queue_ready = True
                        d_track_ready = True
                        d_tail_conf = "confirmed_complete"
                        d_phone_proof = "persisted_coverage"
                    else:
                        d_reasons.append("phone_never_reported")
                else:
                    if int(ps.get("pending_ms") or 0) > 0:
                        old_p = ps.get("oldest_pending_start_ms")
                        if old_p is None or int(old_p) < to_ms:
                            tot_pending_ms += int(ps.get("pending_ms") or 0)
                    if ps.get("clock_untrusted") or ps.get("freshness") == "untrusted":
                        d_reasons.append("phone_clock_untrusted")
                    elif ps.get("freshness") != "fresh":
                        if has_persisted_cov:
                            d_phone_queue_ready = True
                            d_track_ready = True
                            d_tail_conf = "confirmed_complete"
                            d_phone_proof = "persisted_coverage"
                        else:
                            d_reasons.append("phone_offline_or_stale")
                    else:
                        # P0-02: Readiness MUST use independent full-heartbeat fields, NEVER header-merged progress!
                        sv = int(ps.get("schema_version") or 0)
                        rec_st = str(ps.get("recording_state") or "unknown")
                        lnk_st = str(ps.get("pendant_link") or "unknown")
                        p_chunks = int(ps.get("full_pending_chunks") or 0)
                        p_oldest = ps.get("full_oldest_pending_start_ms")
                        f_obs = int(ps.get("full_observed_ms") or 0)
                        rep_ms = int(ps.get("reported_ms") or 0)
                        if sv != 1 or not ps.get("status_epoch") or f_obs <= 0:
                            d_reasons.append("phone_status_unsupported_schema" if sv != 1 else "phone_status_incomplete")
                        if ps.get("storage_error"):
                            d_reasons.append("phone_storage_error")
                        if int(ps.get("failed_chunks") or 0) > 0:
                            d_reasons.append("phone_failed_chunks")
                        if rec_st not in _READY_RECORDING_STATES:
                            d_reasons.append(f"phone_recording_{rec_st}")
                        if lnk_st not in _READY_PENDANT_LINKS:
                            d_reasons.append("phone_link_unknown")
                        if ps.get("progress_epoch_mismatch"):
                            d_reasons.append("phone_progress_epoch_mismatch")
                        if (p_chunks > 0 and p_oldest is None) or (p_chunks == 0 and p_oldest is not None):
                            d_reasons.append("phone_status_inconsistent")
                        if min(f_obs, rep_ms) < to_ms + MAX_CLOCK_SKEW_MS + CLOCK_SAFETY_MARGIN_MS:
                            d_reasons.append("phone_observed_before_interval_end")
                        if p_chunks > 0 and (p_oldest is None or int(p_oldest) < to_ms):
                            d_reasons.append("phone_pending_in_interval")

                        has_post_chunk = (
                            self.conn.execute(
                                "select 1 from chunks where device=? and start_ms>=? limit 1",
                                (dev, to_ms),
                            ).fetchone()
                            is not None
                        )
                        # P0-01 / P0-02: Hard provisional tail gate! Must have post-interval chunk OR (server-verified hard_fallback and sentences > 0)
                        tail_allowed = has_post_chunk or (eff_hard_fallback and sents > 0)
                        if not tail_allowed:
                            d_reasons.append("phone_tail_uncertain")

                        d_track_ready = int(ps.get("track_pending") or 0) == 0
                        if not d_track_ready:
                            d_reasons.append("phone_track_pending")

                        hard_phone_blocks = [
                            r for r in d_reasons
                            if r.startswith("phone_") and r != "phone_track_pending"
                        ]
                        if not hard_phone_blocks:
                            d_phone_queue_ready = True
                            d_phone_proof = "live_queue_clear_post_chunk" if has_post_chunk else "live_queue_clear_fallback"
                            # P0-02 v2.11: schema_version==1 (Phase 2A IPA) NEVER claims confirmed_complete!
                            d_tail_conf = "provisional_tail"

                all_phone_queue_ready = all_phone_queue_ready and d_phone_queue_ready
                all_track_ready = all_track_ready and d_track_ready
                all_confirmed_tail = all_confirmed_tail and (d_tail_conf == "confirmed_complete")
                for r in d_reasons:
                    if r not in blocking_reasons:
                        blocking_reasons.append(r)

                per_device.append({
                    "device": dev,
                    "mac_ready": d_mac_ready,
                    "phone_queue_ready": d_phone_queue_ready,
                    "track_ready": d_track_ready,
                    "tail_confidence": d_tail_conf,
                    "phone_proof": d_phone_proof,
                    "queue_pending": q_pend,
                    "queue_failed": q_fail,
                    "drafts": drafts,
                    "sentences": sents,
                    "in_flight_session_overlap": inflight_ov,
                    "blocking_reasons": d_reasons,
                })

            rv2 = self.conn.execute("select val from ingest_meta where key='rev_ver'").fetchone()
            rev_after = str(rv2[0]) if rv2 else "0"
            audio_ready = all_mac_ready and all_phone_queue_ready
            tail_confidence = "confirmed_complete" if all_confirmed_tail else "provisional_tail"
            classification_quality = "gps_complete" if all_track_ready else "provisional"
            return (
                rev_before == rev_after,
                {
                    "from_ms": from_ms,
                    "to_ms": to_ms,
                    "rev_ver": rev_after,
                    "asr_ok": asr_ok,
                    "rebuild_running": rebuild_running,
                    "clock_trust": "ntp_assumed",
                    "queue_pending": tot_q_pending,
                    "queue_failed": tot_q_failed,
                    "drafts": tot_drafts,
                    "sentences": tot_sentences,
                    "in_flight_session_overlap": any_inflight_overlap,
                    "mac_ready": all_mac_ready,
                    "phone_queue_ready": all_phone_queue_ready,
                    "audio_ready": audio_ready,
                    "track_ready": all_track_ready,
                    "classification_quality": classification_quality,
                    "tail_confidence": tail_confidence,
                    "interval_ready": audio_ready and all_track_ready,
                    "pending_audio_min": round(tot_pending_ms / 60_000.0, 1),
                    "blocking_reasons": blocking_reasons,
                    "devices": per_device,
                },
            )

        consistent, snap = _snapshot()
        if not consistent:
            _, snap = _snapshot()
        return snap

    def day_queue_rev(self, a_ms: int, b_ms: int) -> str:
        row = self.conn.execute(
            "select count(*), coalesce(sum(state='pending'),0), coalesce(sum(state='processing'),0), "
            "coalesce(sum(state='buffered'),0), coalesce(sum(state='failed'),0), "
            "coalesce(max(enqueued_ms),0), coalesce(max(end_ms),0), coalesce(sum(attempts),0) "
            "from chunk_queue where end_ms>? and start_ms<?",
            (a_ms, b_ms),
        ).fetchone()
        return ".".join(str(int(x or 0)) for x in row) if row else "0.0.0.0.0.0.0.0"

    def status_summary(self) -> dict[str, Any]:
        row = self.conn.execute(
            """
            select
                coalesce(sum(state='pending'), 0),
                coalesce(sum(case when state in ('pending','processing','buffered') then end_ms - start_ms else 0 end), 0),
                coalesce(sum(state='processing'), 0),
                coalesce(sum(state='buffered'), 0),
                coalesce(sum(state='failed'), 0),
                coalesce(sum(state='pending' and attempts>0), 0),
                min(case when state in ('pending','processing','buffered') then start_ms end)
            from chunk_queue
            """
        ).fetchone()
        pending, pending_ms, processing, buffered, failed, retrying, oldest_pending_ms = (
            int(row[0] or 0),
            int(row[1] or 0),
            int(row[2] or 0),
            int(row[3] or 0),
            int(row[4] or 0),
            int(row[5] or 0),
            int(row[6]) if row[6] is not None else None,
        )
        dev_rows = self.conn.execute(
            "select device, safe_end_ms from ingest_state order by device"
        ).fetchall()
        watermarks = {d: {"safe_end_ms": int(s or 0)} for d, s in dev_rows}
        processed_until_ms = (
            min(v["safe_end_ms"] for v in watermarks.values()) if watermarks else None
        )
        drafts = int(self.conn.execute("select count(*) from utt where pass=1").fetchone()[0])
        active_inflight = pending + processing + buffered
        rebuild = self.srv.STATE.get("rebuild")
        rebuilding = isinstance(rebuild, dict) and bool(rebuild.get("running"))
        now_ms = int(time.time() * 1000)
        hb_stale = (
            self._worker_heartbeat_ms is None
            or (now_ms - self._worker_heartbeat_ms) > 30_000
        )
        eta_low = None
        eta_high = None
        realtime_x = None
        now_mono = time.monotonic()
        fresh_samples = [(a, w) for a, w, ts in self._speed_samples if (now_mono - ts) <= 900.0]
        if len(fresh_samples) >= 3:
            tot_audio_s = sum(a for a, _ in fresh_samples) / 1000.0
            tot_wall_s = sum(w for _, w in fresh_samples)
            if tot_audio_s > 0 and tot_wall_s > 0.05:
                realtime_x = round(tot_audio_s / tot_wall_s, 1)
                if (
                    pending_ms > 0
                    and failed == 0
                    and retrying == 0
                    and self._worker_last_error is None
                    and not rebuilding
                    and not hb_stale
                ):
                    est_min = (pending_ms / 1000.0) / (tot_audio_s / tot_wall_s) / 60.0
                    eta_low = max(1, int(round(est_min * 0.8)))
                    eta_high = max(eta_low, int(round(est_min * 1.25)))
        ps = self.get_phone_sync()
        mac_ready = active_inflight == 0 and failed == 0 and drafts == 0 and not rebuilding
        phone_ready = bool(
            ps
            and ps.get("freshness") == "fresh"
            and ps.get("recording_state") not in ("initializing", "storage_error")
            and int(ps.get("pending_chunks") or 0) == 0
            and int(ps.get("failed_chunks") or 0) == 0
            and not ps.get("storage_error")
        )
        return {
            "pending_chunks": active_inflight,
            "queued_chunks": pending,
            "processing_chunks": processing,
            "buffered_chunks": buffered,
            "failed_chunks": failed,
            "retrying_chunks": retrying,
            "pending_ms": pending_ms,
            "oldest_pending_ms": oldest_pending_ms,
            "processed_until_ms": processed_until_ms,
            "watermarks": watermarks,
            "worker_heartbeat_ms": self._worker_heartbeat_ms,
            "worker_last_ok_ms": self._worker_last_ok_ms,
            "worker_last_error": self._worker_last_error,
            "worker_last_error_ms": self._worker_last_error_ms,
            "drafts": drafts,
            "rebuild_running": rebuilding,
            "realtime_x": realtime_x,
            "eta_min_low": eta_low,
            "eta_min_high": eta_high,
            "phone_sync": ps,
            "mac_ready": mac_ready,
            "phone_ready": phone_ready,
            "review_ready": mac_ready and phone_ready,
        }

    def days_queue_summary(self, cut_ms: int) -> dict[str, dict[str, Any]]:
        """Per-day queue counts overlapping each calendar day (handles cross-midnight chunks)."""
        rows = self.conn.execute(
            "select start_ms, end_ms, state from chunk_queue where end_ms > ?",
            (cut_ms,),
        ).fetchall()
        out: dict[str, dict[str, Any]] = {}
        for s_ms, e_ms, state in rows:
            s_ms, e_ms = int(s_ms), int(e_ms)
            d_start = datetime.datetime.fromtimestamp(s_ms / 1000).date()
            d_end = datetime.datetime.fromtimestamp(max(s_ms, e_ms - 1) / 1000).date()
            cur = d_start
            while cur <= d_end:
                day_str = cur.isoformat()
                day_a = int(datetime.datetime.combine(cur, datetime.time()).timestamp() * 1000)
                day_b = int(
                    datetime.datetime.combine(cur + datetime.timedelta(days=1), datetime.time()).timestamp()
                    * 1000
                )
                overlap_ms = max(0, min(e_ms, day_b) - max(s_ms, day_a))
                bucket = out.setdefault(
                    day_str,
                    {
                        "pending_chunks": 0,
                        "pending_ms": 0,
                        "processing_chunks": 0,
                        "buffered_chunks": 0,
                        "failed_chunks": 0,
                    },
                )
                if state in ("pending", "processing", "buffered"):
                    bucket["pending_chunks"] += 1
                    bucket["pending_ms"] += overlap_ms
                if state == "processing":
                    bucket["processing_chunks"] += 1
                elif state == "buffered":
                    bucket["buffered_chunks"] += 1
                elif state == "failed":
                    bucket["failed_chunks"] += 1
                cur += datetime.timedelta(days=1)
        return out

    # ---------- Background serial transcription worker ----------

    async def _drain_to_rows(self, app: web.Application, ses: Any) -> Optional[tuple[list[tuple], Optional[int]]]:
        """Pop all ready VAD segments and transcribe into in-memory rows (no DB writes).

        Returns `(rows, max_popped_vad_sample)` where `max_popped_vad_sample` is the
        exact sample offset in `ses`'s VAD stream (independent of CONTIG_MS clock gaps).
        """
        srv = self.srv
        rows: list[tuple] = []
        max_popped_sample: Optional[int] = None
        # Inspect exact sample positions when using real sherpa_onnx VAD; fall back to
        # ms->sample conversion for test fakes without `vad.front`.
        segments: list[tuple[int, int, np.ndarray, int]] = []
        vad = getattr(ses, "vad", None)
        if vad is not None and hasattr(type(vad), "front") and callable(getattr(vad, "empty", None)):
            while not vad.empty():
                seg = vad.front
                s = np.array(seg.samples, dtype=np.float32)
                start_ms = int(ses.base_ms + seg.start * 1000 // srv.RATE)
                end_ms = int(start_ms + len(s) * 1000 // srv.RATE)
                end_sample = int(seg.start + len(s))
                vad.pop()
                segments.append((start_ms, end_ms, s, end_sample))
        else:
            for start_ms, end_ms, s in ses.pop():
                end_sample = int(round((end_ms - ses.base_ms) * srv.RATE / 1000.0))
                segments.append((start_ms, end_ms, s, end_sample))

        for start, end, samples, end_sample in segments:
            max_popped_sample = max(max_popped_sample or 0, end_sample)
            ok, g = await srv.gate(app["http"], ses.device, start, end, samples)
            if not ok:
                srv.STATS["skipped"] += 1
                srv.log(
                    "· 没转（不是说话）",
                    datetime.datetime.fromtimestamp(start / 1000).strftime("%H:%M:%S"),
                    f"{(end - start) / 1000:.1f}s",
                    g.get("top") if g else None,
                    f"说话 {g['speech']:.2f} 音乐 {g['music']:.2f}" if g else "",
                )
                continue
            parts = await srv.transcribe(app["http"], samples, trust=bool(g and g["speech"] >= srv.TRUST))
            if parts is None:
                return None
            for p in parts:
                text = (p.get("text") or "").strip()
                if not text:
                    continue
                a = start + int(p["start"] * 1000)
                b = min(end, start + int(p["end"] * 1000))
                flags = list(p.get("flags") or []) + (["over_music"] if g and g["music"] >= 0.5 else [])
                ver_fn = getattr(srv, "new_utt_ver", None)
                row_base = (
                    ses.device,
                    a,
                    b,
                    text,
                    p.get("lang"),
                    p.get("engine"),
                    ",".join(flags),
                    p.get("agree"),
                    p.get("alt"),
                    p.get("emotion"),
                    p.get("event"),
                    p.get("spk"),
                    srv.who_of(p),
                    p.get("score"),
                    1,
                    None,
                    None,
                )
                rows.append((*row_base, ver_fn()) if ver_fn is not None else row_base)
        return rows, max_popped_sample

    def _delete_owned_starts_in_tx(self, device: str, starts: list[int]) -> None:
        if not starts:
            return
        marks = ",".join("?" * len(starts))
        self.conn.execute(
            f"delete from chunk_queue where device=? and start_ms in ({marks})",
            (device, *starts),
        )

    def _advance_safe_end_in_tx(self, device: str, candidate_end_ms: int, now_ms: int) -> None:
        """Advance `safe_end_ms` only when no earlier unfinished chunk remains for `device`."""
        safe_end = self._get_safe_end_ms(device)
        if candidate_end_ms <= safe_end:
            return
        earlier = self.conn.execute(
            "select 1 from chunk_queue where device=? and state in ('pending','processing','buffered') and start_ms<? limit 1",
            (device, candidate_end_ms),
        ).fetchone()
        if earlier is None:
            self.conn.execute(
                "insert into ingest_state(device, safe_end_ms, updated_ms) values(?,?,?) "
                "on conflict(device) do update set safe_end_ms=excluded.safe_end_ms, updated_ms=excluded.updated_ms",
                (device, candidate_end_ms, now_ms),
            )

    def _commit_chunk_result(
        self,
        device: str,
        start_ms: int,
        end_ms: int,
        vad_start_sample: int,
        vad_end_sample: int,
        sound_g: Optional[dict[str, Any]],
        rows: list[tuple],
        *,
        flushed: bool,
        max_popped_sample: Optional[int],
    ) -> None:
        """Atomically commit sound tag, utterances, sample-exact committed_samples, and owned cleanup."""
        srv = self.srv
        now_ms = int(time.time() * 1000)
        owned_spans = list(self._session_owned_spans.get(device, []))
        if not any(s == start_ms for s, _, _ in owned_spans):
            owned_spans.append((start_ms, vad_start_sample, vad_end_sample))

        self._begin_write()
        try:
            if sound_g is not None:
                self.conn.execute(
                    "insert or replace into sound values(?,?,?,?,?,?,?)",
                    (
                        device,
                        start_ms,
                        end_ms,
                        sound_g["speech"],
                        sound_g["music"],
                        sound_g["top"],
                        sound_g["db"],
                    ),
                )

            for row in rows:
                self.conn.execute(srv.INSERT_UTT, row)

            if flushed:
                to_delete = [s for s, _, _ in owned_spans]
                self._delete_owned_starts_in_tx(device, to_delete)
                remaining_spans: list[tuple[int, int, int]] = []
                self._advance_safe_end_in_tx(device, end_ms, now_ms)
            else:
                self.conn.execute(
                    "update chunk_queue set state='buffered', replaying=0, attempts=0, "
                    "next_retry_ms=0, last_error=null where device=? and start_ms=?",
                    (device, start_ms),
                )
                # P1-7: Single batched lookup + bounded VAD window (prevents O(n^2) queries during long silence)
                span_keys = [s_key for s_key, _, _ in owned_spans]
                span_meta: dict[int, tuple[int, int]] = {}
                for idx in range(0, len(span_keys), 200):
                    batch = span_keys[idx:idx + 200]
                    marks = ",".join("?" * len(batch))
                    for r_s, r_end, r_comm in self.conn.execute(
                        f"select start_ms, end_ms, committed_samples from chunk_queue "
                        f"where device=? and start_ms in ({marks})",
                        (device, *batch),
                    ).fetchall():
                        span_meta[int(r_s)] = (int(r_end), int(r_comm or 0))

                vad_keep_samples = VAD_KEEP_SECONDS * int(getattr(srv, "RATE", 16000))
                silence_cutoff = vad_end_sample - vad_keep_samples
                to_delete = []
                remaining_spans = []
                deleted_max_end = 0
                for s_key, v_start, v_end in owned_spans:
                    meta = span_meta.get(s_key)
                    if meta is None:
                        continue
                    c_end, c_comm = meta
                    chunk_len_samples = max(0, v_end - v_start)
                    # P0-A: Exact sample progress within THIS chunk (immune to CONTIG_MS clock drift!)
                    if max_popped_sample is not None and max_popped_sample > v_start:
                        rel_samples = min(chunk_len_samples, max_popped_sample - v_start)
                        if rel_samples > c_comm:
                            self.conn.execute(
                                "update chunk_queue set committed_samples=? where device=? and start_ms=?",
                                (rel_samples, device, s_key),
                            )
                            c_comm = rel_samples
                    # Span exited the 60s Silero VAD ring buffer completely without speech -> safe to commit & prune
                    exited_vad_window = s_key != start_ms and silence_cutoff > 0 and v_end <= silence_cutoff
                    if (s_key != start_ms and chunk_len_samples > 0 and c_comm >= chunk_len_samples) or exited_vad_window:
                        to_delete.append(s_key)
                        deleted_max_end = max(deleted_max_end, c_end)
                    else:
                        remaining_spans.append((s_key, v_start, v_end))

                for idx in range(0, len(to_delete), 200):
                    self._delete_owned_starts_in_tx(device, to_delete[idx:idx + 200])
                if deleted_max_end > 0:
                    self._advance_safe_end_in_tx(device, deleted_max_end, now_ms)

            self._bump_rev_in_tx()
            self._commit()
        except Exception:
            self._rollback()
            raise

        # Update in-memory ownership ONLY AFTER DB COMMIT succeeded
        if remaining_spans:
            self._session_owned_spans[device] = remaining_spans
        else:
            self._session_owned_spans.pop(device, None)
            self._session_vad_samples.pop(device, None)

        for row in rows:
            srv.STATS["utt"] += 1
            srv.log(
                "»",
                datetime.datetime.fromtimestamp(row[1] / 1000).strftime("%H:%M:%S"),
                {"me": "[我]", "other": "[别人]"}.get(row[12], ""),
                row[3],
            )
        self._worker_last_ok_ms = now_ms
        self._worker_last_error = None
        self._worker_last_error_ms = None

    def _commit_flush_result(self, device: str, flush_end_ms: int, rows: list[tuple]) -> None:
        """Atomically commit a stream-gap or idle-timeout VAD flush."""
        srv = self.srv
        now_ms = int(time.time() * 1000)
        owned = [s for s, _, _ in self._session_owned_spans.get(device, [])]

        self._begin_write()
        try:
            for row in rows:
                self.conn.execute(srv.INSERT_UTT, row)
            self._delete_owned_starts_in_tx(device, owned)
            self._advance_safe_end_in_tx(device, flush_end_ms, now_ms)
            self._bump_rev_in_tx()
            self._commit()
        except Exception:
            self._rollback()
            raise

        self._session_owned_spans.pop(device, None)
        self._session_vad_samples.pop(device, None)
        for row in rows:
            srv.STATS["utt"] += 1
            srv.log(
                "»",
                datetime.datetime.fromtimestamp(row[1] / 1000).strftime("%H:%M:%S"),
                {"me": "[我]", "other": "[别人]"}.get(row[12], ""),
                row[3],
            )
        self._worker_last_ok_ms = now_ms
        self._worker_last_error = None
        self._worker_last_error_ms = None

    def _schedule_retry(self, device: str, start_ms: Optional[int], attempts: int, err_msg: str) -> None:
        """P0-C: Persist retry/replaying state FIRST; clear in-memory ownership ONLY after COMMIT."""
        now_ms = int(time.time() * 1000)
        delay_s = BACKOFF_SCHEDULE_S[min(attempts, len(BACKOFF_SCHEDULE_S) - 1)]
        next_retry_ms = now_ms + delay_s * 1000

        # Always drop the in-memory VAD Session (unsafe to reuse after partial failure)
        self.srv.SESSIONS.pop(device, None)
        self._last_fed_mono.pop(device, None)

        owned = [s for s, _, _ in self._session_owned_spans.get(device, [])]
        if start_ms is not None and start_ms not in owned:
            owned.append(start_ms)

        self._begin_write()
        try:
            self.conn.execute(
                "update chunk_queue set state='pending', replaying=1, next_retry_ms=?, last_error=? "
                "where device=? and state in ('buffered', 'processing')",
                (next_retry_ms, err_msg, device),
            )
            if start_ms is not None:
                self.conn.execute(
                    "update chunk_queue set state='pending', replaying=1, attempts=attempts+1, "
                    "next_retry_ms=?, last_error=? where device=? and start_ms=?",
                    (next_retry_ms, err_msg, device, start_ms),
                )
            elif owned:
                marks = ",".join("?" * len(owned))
                self.conn.execute(
                    f"update chunk_queue set state='pending', replaying=1, attempts=attempts+1, "
                    f"next_retry_ms=?, last_error=? where device=? and start_ms in ({marks})",
                    (next_retry_ms, err_msg, device, *owned),
                )
            self._bump_rev_in_tx()
            self._commit()
        except Exception:
            self._rollback()
            raise

        self._session_owned_spans.pop(device, None)
        self._session_vad_samples.pop(device, None)
        self._worker_last_error = err_msg
        self._worker_last_error_ms = now_ms
        self.srv.log(
            f"转写队列退避重试：{device}-{start_ms}（第 {attempts + 1} 次，{delay_s}s 后）原因：{err_msg}"
        )

    def _self_heal_stranded(self, now_ms: int) -> None:
        """P0-C: Self-heal BOTH stranded `processing` rows AND orphaned `buffered` rows
        whose live in-memory Session was lost (e.g., idle flush recovery tx hit a DB lock)."""
        proc_devs = {
            r[0]
            for r in self.conn.execute(
                "select distinct device from chunk_queue where state='processing'"
            ).fetchall()
        }
        buf_devs = {
            r[0]
            for r in self.conn.execute(
                "select distinct device from chunk_queue where state='buffered'"
            ).fetchall()
        }
        orphan_buf_devs = {
            d
            for d in buf_devs
            if d not in self.srv.SESSIONS or self.srv.SESSIONS[d].end_ms is None
        }
        stranded_devs = sorted(proc_devs | orphan_buf_devs)
        if not stranded_devs:
            return
        self._begin_write()
        try:
            for dev in stranded_devs:
                self.conn.execute(
                    "update chunk_queue set state='pending', replaying=1, next_retry_ms=? "
                    "where device=? and state in ('processing', 'buffered')",
                    (now_ms, dev),
                )
            self._bump_rev_in_tx()
            self._commit()
        except Exception:
            self._rollback()
            raise
        for dev in stranded_devs:
            self.srv.SESSIONS.pop(dev, None)
            self._session_owned_spans.pop(dev, None)
            self._session_vad_samples.pop(dev, None)
            self._last_fed_mono.pop(dev, None)
        self.srv.log(f"异步队列自动自愈遗留/孤立设备：{stranded_devs}")

    def _mark_failed(self, device: str, start_ms: int, err_msg: str) -> None:
        now_ms = int(time.time() * 1000)
        self._begin_write()
        try:
            self.conn.execute(
                "update chunk_queue set state='failed', last_error=?, next_retry_ms=? "
                "where device=? and start_ms=?",
                (err_msg, now_ms, device, start_ms),
            )
            self._bump_rev_in_tx()
            self._commit()
        except Exception:
            self._rollback()
            raise
        spans = self._session_owned_spans.get(device)
        if spans:
            self._session_owned_spans[device] = [x for x in spans if x[0] != start_ms]
        self._worker_last_error = err_msg
        self._worker_last_error_ms = now_ms
        self.srv.log(f"转写队列标记永久失败：{device}-{start_ms} 原因：{err_msg}")

    def _pick_next_chunk(self, now_ms: int):
        """Strict per-device FIFO head selection with automatic stranded/orphan self-heal."""
        self._self_heal_stranded(now_ms)
        heads = self.conn.execute(
            """
            select q.device, q.start_ms, q.end_ms, q.final, q.attempts, q.committed_samples, q.replaying, q.state, q.next_retry_ms
            from chunk_queue q
            join (
                select device, min(start_ms) as head_ms
                from chunk_queue
                where state in ('pending', 'processing')
                group by device
            ) h on q.device = h.device and q.start_ms = h.head_ms
            order by q.start_ms asc, q.device asc
            """
        ).fetchall()

        ready = [r for r in heads if r[7] == "pending" and int(r[8]) <= now_ms]
        if not ready:
            return None
        if self._active_device:
            for r in ready:
                if r[0] == self._active_device:
                    return r[:7]
        return ready[0][:7]

    def _next_retry_delay_s(self, now_ms: int) -> float:
        row = self.conn.execute(
            "select min(next_retry_ms) from chunk_queue where state='pending' and next_retry_ms>?",
            (now_ms,),
        ).fetchone()
        if row and row[0]:
            return max(0.2, min(5.0, (int(row[0]) - now_ms) / 1000.0))
        return 5.0

    def _safe_schedule_retry(self, device: str, start_ms: Optional[int], attempts: int, err_msg: str) -> None:
        try:
            self._schedule_retry(device, start_ms, attempts, err_msg)
        except Exception as rec_exc:  # noqa: BLE001
            self._worker_last_error = f"{err_msg} (recovery_tx_failed:{type(rec_exc).__name__})"
            self._worker_last_error_ms = int(time.time() * 1000)
            self.srv.log(f"转写恢复事务暂失败（将在下轮自动自愈）：{device}-{start_ms} {rec_exc!r}")

    async def _flush_idle_sessions(self, app: web.Application) -> float:
        """Flush any live-edge session idle >= FLUSH_AFTER; unified recovery on any error."""
        srv = self.srv
        self._self_heal_stranded(int(time.time() * 1000))
        now_mono = time.monotonic()
        min_wait = 5.0
        for dev, ses in list(srv.SESSIONS.items()):
            if ses.end_ms is None:
                continue
            has_more = self.conn.execute(
                "select 1 from chunk_queue where device=? and state in ('pending','processing') limit 1",
                (dev,),
            ).fetchone()
            if has_more:
                continue
            last_t = self._last_fed_mono.get(dev, now_mono)
            elapsed = now_mono - last_t
            if elapsed >= srv.FLUSH_AFTER:
                flush_end_ms = ses.end_ms
                try:
                    _flush_session_vad(ses)
                    res = await self._drain_to_rows(app, ses)
                    if res is None:
                        self._safe_schedule_retry(dev, None, 0, "asr_unreachable_on_idle_flush")
                        min_wait = min(min_wait, 5.0)
                        continue
                    rows, _ = res
                    self._commit_flush_result(dev, flush_end_ms, rows)
                    ses.end_ms = None
                    self._last_fed_mono.pop(dev, None)
                except asyncio.CancelledError:
                    raise
                except Exception as exc:  # noqa: BLE001
                    self._safe_schedule_retry(dev, None, 0, f"idle_flush_exception:{type(exc).__name__}")
                    min_wait = min(min_wait, 5.0)
            else:
                min_wait = min(min_wait, max(0.2, srv.FLUSH_AFTER - elapsed))
        return min_wait

    async def process_one(self, app: web.Application) -> bool:
        """Process at most one ready head chunk with unified exception recovery."""
        srv = self.srv
        self._worker_heartbeat_ms = int(time.time() * 1000)
        if srv.STATE.get("rebuild") and srv.STATE["rebuild"].get("running"):
            return False

        now_ms = int(time.time() * 1000)
        item = self._pick_next_chunk(now_ms)
        if item is None:
            return False

        dev, start_ms, end_ms, is_final, attempts, committed_samples, is_replaying = item
        self._active_device = dev
        t_chunk_start = time.monotonic()

        # Mark processing
        self._begin_write()
        try:
            self.conn.execute(
                "update chunk_queue set state='processing' where device=? and start_ms=?",
                (dev, start_ms),
            )
            self._commit()
        except Exception:
            self._rollback()
            raise

        try:
            path = chunk_path(self.data_dir, dev, start_ms)
            try:
                with open(path, "rb") as f:
                    raw = f.read()
            except OSError:
                self._mark_failed(dev, start_ms, "missing_opk_file")
                return True

            frames = parse_frames_strict(raw)
            if not frames:
                self._mark_failed(dev, start_ms, "corrupt_opk_file")
                return True

            hrow = self.conn.execute(
                "select sha256 from chunk_hashes where device=? and start_ms=?",
                (dev, start_ms),
            ).fetchone()
            if hrow and hrow[0] and hashlib.sha256(raw).hexdigest() != hrow[0]:
                self._mark_failed(dev, start_ms, "opk_sha256_mismatch")
                return True

            ses = srv.SESSIONS.get(dev)
            if ses is None:
                ses = srv.Session(dev)
                srv.SESSIONS[dev] = ses

            if ses.end_ms is not None and abs(start_ms - ses.end_ms) > srv.CONTIG_MS:
                prev_end_ms = ses.end_ms
                _flush_session_vad(ses)
                flush_res = await self._drain_to_rows(app, ses)
                if flush_res is None:
                    self._safe_schedule_retry(dev, start_ms, attempts, "asr_unreachable_on_gap_flush")
                    return True
                self._commit_flush_result(dev, prev_end_ms, flush_res[0])
                ses.reset(start_ms)
                self._session_vad_samples[dev] = 0
            elif ses.end_ms is None:
                ses.reset(start_ms)
                self._session_vad_samples[dev] = 0

            decode_fn = getattr(ses.dec, "decode_checked", None) or ses.dec.decode
            decoded_parts = []
            for fr in frames:
                part = decode_fn(fr)
                if part is None:
                    self._mark_failed(dev, start_ms, "corrupt_opus_frame")
                    return True
                decoded_parts.append(part)
            pcm = np.concatenate(decoded_parts)

            # Sound tagging on unmuted audio (skip redundant call if sound row already exists on replay)
            sound_g = None
            if len(pcm) >= srv.RATE * 2:
                has_sound = bool(is_replaying) and (
                    self.conn.execute(
                        "select 1 from sound where device=? and start_ms=?",
                        (dev, start_ms),
                    ).fetchone()
                    is not None
                )
                if not has_sound:
                    sound_g = await srv.tag(app["http"], pcm)
                    if sound_g is None:
                        self._safe_schedule_retry(dev, start_ms, attempts, "asr_tag_unreachable")
                        return True

            # P0-A / P0-B / P0-5: Sample-exact per-chunk prefix-muting (immune to CONTIG_MS clock drift)
            pcm_for_vad = pcm
            if committed_samples and int(committed_samples) > 0:
                cut_samples = min(len(pcm), int(committed_samples))
                if cut_samples > 0:
                    pcm_for_vad = pcm.copy()
                    pcm_for_vad[:cut_samples] = 0

            vad_start_sample = self._session_vad_samples.get(dev, 0)
            vad_end_sample = vad_start_sample + len(pcm_for_vad)
            ses.feed(pcm_for_vad)
            self._session_vad_samples[dev] = vad_end_sample
            ses.end_ms = end_ms

            next_row = self.conn.execute(
                "select start_ms from chunk_queue where device=? and state='pending' and start_ms>? "
                "order by start_ms asc limit 1",
                (dev, start_ms),
            ).fetchone()
            should_flush = bool(is_final) or (
                next_row is not None and abs(int(next_row[0]) - end_ms) > srv.CONTIG_MS
            )

            res = await self._drain_to_rows(app, ses)
            if res is None:
                self._safe_schedule_retry(dev, start_ms, attempts, "asr_transcribe_unreachable")
                return True
            rows, max_popped_sample = res

            if should_flush:
                _flush_session_vad(ses)
                res2 = await self._drain_to_rows(app, ses)
                if res2 is None:
                    self._safe_schedule_retry(dev, start_ms, attempts, "asr_flush_unreachable")
                    return True
                rows.extend(res2[0])
                if res2[1] is not None:
                    max_popped_sample = max(max_popped_sample or 0, res2[1])
                ses.end_ms = None
                self._last_fed_mono.pop(dev, None)
            else:
                self._last_fed_mono[dev] = time.monotonic()

            self._commit_chunk_result(
                dev,
                start_ms,
                end_ms,
                vad_start_sample,
                vad_end_sample,
                sound_g,
                rows,
                flushed=should_flush,
                max_popped_sample=max_popped_sample,
            )
            wall_s = max(0.001, time.monotonic() - t_chunk_start)
            audio_ms = end_ms - start_ms
            if audio_ms >= 2000:
                self._speed_samples.append((audio_ms, wall_s, time.monotonic()))
            return True
        except asyncio.CancelledError:
            raise
        except Exception as exc:  # noqa: BLE001
            self._safe_schedule_retry(dev, start_ms, attempts, f"worker_exception:{type(exc).__name__}:{exc}")
            return True

    async def _worker_loop(self, app: web.Application) -> None:
        self._ensure_async_primitives()
        while not self._stopping:
            try:
                self._worker_heartbeat_ms = int(time.time() * 1000)
                did_work = await self.process_one(app)
                if did_work:
                    await asyncio.sleep(0)
                    continue
                flush_wait = await self._flush_idle_sessions(app)
                retry_wait = self._next_retry_delay_s(int(time.time() * 1000))
                wait_s = min(flush_wait, retry_wait)
                if self.srv.STATE.get("rebuild") and self.srv.STATE["rebuild"].get("running"):
                    wait_s = min(wait_s, 1.0)
                self._wake_event.clear()
                try:
                    await asyncio.wait_for(self._wake_event.wait(), timeout=wait_s)
                except asyncio.TimeoutError:
                    pass
            except asyncio.CancelledError:
                raise
            except Exception as exc:  # noqa: BLE001
                self._worker_last_error = repr(exc)
                self._worker_last_error_ms = int(time.time() * 1000)
                self.srv.log("异步转写 Worker 异常：", repr(exc))
                await asyncio.sleep(2.0)
