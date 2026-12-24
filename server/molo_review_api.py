#!/usr/bin/env python3
"""M1 服务端 Molo Phase 1B 复盘、Playbook 与提醒操作桥接模块。

严格并发与安全边界（phase1b_design.md v2.11）：
1. 独立有界线程池（max_workers=2），绝不阻塞 aiohttp 主事件循环；
2. 按次打开短连接访问 MOLO_DIY_DIR/state/molo_state.db，绝不跨线程复用 yuyin_server.py 的 SQLite 连接；
3. 所有外部入参严格白名单正则校验，写接口强制校验 idempotency_key 与乐观锁 version；
4. 鉴权由 yuyin_server.py 中间件与路由守卫强制限定为 Admin Cookie（POST 需 X-Yuyin: 1）或 Master Token。
"""
from __future__ import annotations

import asyncio
import concurrent.futures
import datetime as dt
import json
import os
import re
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Optional

from aiohttp import web

DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
ID_RE = re.compile(r"^[A-Za-z0-9._:-]{2,80}$")
IDEM_RE = re.compile(r"^[A-Za-z0-9._:-]{6,80}$")
SPEAKER_ID_RE = re.compile(r"^[A-Za-z0-9_-]{2,40}$")
ALLOWED_TAGS = frozenset({
    "meeting", "one_on_one", "social", "relationship",
    "entertainment", "idea", "travel", "custom",
})
ALLOWED_RELATIONS = frozenset({
    "self", "partner", "direct_boss", "exec_boss",
    "colleague", "client", "friend", "family", "other",
})

_JOBS_LOCK = threading.Lock()
_JOBS: dict[str, dict[str, Any]] = {}

_READ_EXEC = concurrent.futures.ThreadPoolExecutor(max_workers=4, thread_name_prefix="molo-rev-read")
_WRITE_EXEC = concurrent.futures.ThreadPoolExecutor(max_workers=2, thread_name_prefix="molo-rev-write")
_INFLIGHT_LOCK = threading.Lock()
_READ_INFLIGHT = 0
_WRITE_INFLIGHT = 0
_MAX_READ_INFLIGHT = 16
_MAX_WRITE_INFLIGHT = 4


def _release_inflight(kind: str) -> None:
    global _READ_INFLIGHT, _WRITE_INFLIGHT
    with _INFLIGHT_LOCK:
        if kind == "read":
            _READ_INFLIGHT = max(0, _READ_INFLIGHT - 1)
        else:
            _WRITE_INFLIGHT = max(0, _WRITE_INFLIGHT - 1)


async def _run_bounded(kind: str, fn, *args, timeout_sec: float = 45.0):
    """P2-02: Release inflight slot ONLY when the worker thread actually finishes (even after 504 timeout)."""
    global _READ_INFLIGHT, _WRITE_INFLIGHT
    with _INFLIGHT_LOCK:
        if kind == "read":
            if _READ_INFLIGHT >= _MAX_READ_INFLIGHT:
                return 503, {"error": "review_api_read_busy"}
            _READ_INFLIGHT += 1
            ex = _READ_EXEC
        else:
            if _WRITE_INFLIGHT >= _MAX_WRITE_INFLIGHT:
                return 503, {"error": "review_api_write_busy"}
            _WRITE_INFLIGHT += 1
            ex = _WRITE_EXEC

    def _wrapped():
        try:
            return fn(*args)
        finally:
            _release_inflight(kind)

    try:
        loop = asyncio.get_running_loop()
        fut = loop.run_in_executor(ex, _wrapped)
    except Exception as exc:  # noqa: BLE001
        _release_inflight(kind)
        return 500, {"error": f"review_api_error:{type(exc).__name__}"}

    try:
        res = await asyncio.wait_for(asyncio.shield(fut), timeout=timeout_sec)
        if isinstance(res, tuple) and len(res) == 2 and isinstance(res[0], int):
            return res[0], res[1]
        return 200, res
    except asyncio.TimeoutError:
        return 504, {"error": "review_api_timeout"}
    except Exception as exc:  # noqa: BLE001
        return 500, {"error": f"review_api_error:{type(exc).__name__}"}


def _diy_dir() -> Path:
    return Path(os.path.expanduser(os.environ.get("MOLO_DIY_DIR", "~/Documents/yuyin-diy"))).resolve()


def _load_scripts():
    scripts_dir = str(_diy_dir() / "scripts")
    if scripts_dir not in sys.path:
        sys.path.insert(0, scripts_dir)
    import molo_state  # type: ignore[import-not-found]
    import review_engine  # type: ignore[import-not-found]

    return molo_state, review_engine


def _resolve_paths_and_cfg():
    _, re_mod = _load_scripts()
    scripts_dir = _diy_dir() / "scripts"
    cfg_path = scripts_dir / "config.json"
    if not cfg_path.exists():
        cfg_path = scripts_dir / "config.example.json"
    cfg = re_mod.load_json(cfg_path, {})
    paths = cfg.get("paths") or {}
    state_dir = (cfg_path.parent / str(paths.get("state_dir", "../state"))).resolve()
    output_dir = (cfg_path.parent / str(paths.get("output_dir", "../output"))).resolve()
    return cfg, state_dir, output_dir


def _validate_date(raw: str) -> Optional[str]:
    if not raw or not DATE_RE.match(raw):
        return None
    try:
        dt.date.fromisoformat(raw)
        return raw
    except ValueError:
        return None


def _sync_list_reviews(limit: int = 30) -> dict[str, Any]:
    molo_state, re_mod = _load_scripts()
    cfg, state_dir, output_dir = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)

    dates_map: dict[str, dict[str, Any]] = {}
    with store.read_tx() as conn:
        for row in conn.execute("select * from day_plans order by date desc limit ?", (limit,)).fetchall():
            d = row["date"]
            dates_map[d] = {
                "date": d,
                "schema_version": 2,
                "cutoff_frozen": bool(row["cutoff_frozen"]),
                "classification_quality": row["classification_quality"],
                "tail_confidence": row["tail_confidence"],
                "work_status": "pending",
                "evening_status": "pending",
                "has_gemini": False,
                "synced_todos": 0,
                "candidate_todos": 0,
                "conflict_todos": 0,
                "pending_inbox": 0,
                "updated_ms": int(row["updated_ms"] or 0),
            }
        for row in conn.execute(
            "select date, stage, status, primary_hash, second_opinion_json, updated_ms from stage_runs order by date desc"
        ).fetchall():
            d = row["date"]
            item = dates_map.setdefault(
                d,
                {
                    "date": d,
                    "schema_version": 2,
                    "cutoff_frozen": False,
                    "classification_quality": "gps_complete",
                    "tail_confidence": "provisional_tail",
                    "work_status": "pending",
                    "evening_status": "pending",
                    "has_gemini": False,
                    "synced_todos": 0,
                    "candidate_todos": 0,
                    "conflict_todos": 0,
                    "pending_inbox": 0,
                    "updated_ms": int(row["updated_ms"] or 0),
                },
            )
            if row["stage"] == "work_base":
                item["work_status"] = row["status"]
            elif row["stage"] == "evening_base":
                item["evening_status"] = row["status"]
            if row["second_opinion_json"]:
                try:
                    so = json.loads(row["second_opinion_json"])
                    if (
                        isinstance(so, dict)
                        and so.get("status") == "done"
                        and str(so.get("_based_on_primary_hash") or "") == str(row["primary_hash"] or "")
                        and str(row["primary_hash"] or "")
                    ):
                        item["has_gemini"] = True
                except ValueError:
                    pass
            item["updated_ms"] = max(item["updated_ms"], int(row["updated_ms"] or 0))

        for row in conn.execute("select date, status, count(*) as c from todos group by date, status").fetchall():
            d = row["date"]
            if d not in dates_map:
                continue
            st = row["status"]
            if st == "synced":
                dates_map[d]["synced_todos"] += int(row["c"])
            elif st == "candidate":
                dates_map[d]["candidate_todos"] += int(row["c"])
            elif st.startswith("conflict_") or st == "needs_recheck_source_changed":
                dates_map[d]["conflict_todos"] += int(row["c"])

        inbox_total = int(
            conn.execute("select count(*) from playbook_cards where status='pending'").fetchone()[0] or 0
        )
        for row in conn.execute("select date, count(*) as c from playbook_cards where status='pending' group by date").fetchall():
            if row["date"] in dates_map:
                dates_map[row["date"]]["pending_inbox"] = int(row["c"])

        # Quota snapshot for today
        tz = re_mod.tz_from_cfg(cfg)
        today_str = dt.datetime.now(tz).date().isoformat()
        quotas = {
            "codex": store.get_quota_snapshot("codex", today_str),
            "gemini": store.get_quota_snapshot("gemini", today_str),
            "codex_health": store.get_provider_health("codex"),
            "gemini_health": store.get_provider_health("gemini"),
        }

    # Also surface legacy v1 output/*.review.json files if not already in v2 DB
    if output_dir.exists():
        for p in sorted(output_dir.glob("*.review.json"), reverse=True):
            d = p.name.replace(".review.json", "")
            if _validate_date(d) and d not in dates_map:
                dates_map[d] = {
                    "date": d,
                    "schema_version": 1,
                    "cutoff_frozen": True,
                    "classification_quality": "legacy",
                    "tail_confidence": "legacy",
                    "work_status": "done",
                    "evening_status": "done",
                    "has_gemini": False,
                    "synced_todos": 0,
                    "candidate_todos": 0,
                    "conflict_todos": 0,
                    "pending_inbox": 0,
                    "updated_ms": int(p.stat().st_mtime * 1000),
                }

    items = sorted(dates_map.values(), key=lambda x: x["date"], reverse=True)[:limit]
    return {"ok": True, "reviews": items, "pending_inbox_total": inbox_total, "quotas": quotas}


def _sync_get_review(date_str: str) -> tuple[int, dict[str, Any]]:
    molo_state, re_mod = _load_scripts()
    cfg, state_dir, output_dir = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)
    data = re_mod.load_review_for_api(date_str, store, output_dir, cfg)
    if data is None:
        return 404, {"error": "review_not_found", "date": date_str}
    return 200, {"ok": True, **data}


def _sync_get_playbooks() -> dict[str, Any]:
    molo_state, _ = _load_scripts()
    _, state_dir, _ = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)
    with store.read_tx() as conn:
        rows = [
            dict(r)
            for r in conn.execute(
                "select card_id, source_identity, initial_category, display_category, date, topic, "
                "title, insight, actionable_rule, source_quote, model, status, version, source_changed_note, "
                "created_ms, decided_ms from playbook_cards order by date desc, created_ms desc"
            ).fetchall()
        ]
    buckets: dict[str, list[dict[str, Any]]] = {
        "work": [],
        "social": [],
        "relationship": [],
        "relationship_inbox": [],
    }
    for r in rows:
        st = r["status"]
        cat = r["display_category"]
        if st == "pending":
            buckets["relationship_inbox"].append(r)
        elif st == "approved" and cat == "relationship":
            buckets["relationship"].append(r)
        elif st == "active" and cat in ("work", "social"):
            buckets[cat].append(r)
    return {"ok": True, "playbooks": buckets}


def _sync_playbook_action(
    card_id: str, action: str, version: int, idem_key: str, edits: Optional[dict[str, Any]] = None
) -> tuple[int, dict[str, Any]]:
    molo_state, re_mod = _load_scripts()
    cfg, state_dir, output_dir = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)
    return re_mod.apply_playbook_card_action(
        store=store,
        cfg=cfg,
        output_dir=output_dir,
        card_id=card_id,
        action=action,
        expected_version=version,
        idem_key=idem_key,
        edits=edits,
    )


def _sync_todo_action(todo_id: str, action: str, version: int, idem_key: str) -> tuple[int, dict[str, Any]]:
    molo_state, re_mod = _load_scripts()
    cfg, state_dir, output_dir = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)
    return re_mod.apply_todo_action(
        store=store,
        cfg=cfg,
        output_dir=output_dir,
        todo_id=todo_id,
        action=action,
        expected_version=version,
        idem_key=idem_key,
    )


async def handle_list_reviews(req: web.Request) -> web.Response:
    try:
        limit = max(1, min(90, int(req.query.get("limit", "30"))))
    except ValueError:
        return web.json_response({"error": "invalid_limit"}, status=400)
    status, body = await _run_bounded("read", _sync_list_reviews, limit, timeout_sec=15.0)
    return web.json_response(body, status=status, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def handle_get_review(req: web.Request) -> web.Response:
    date_str = _validate_date(req.query.get("date", ""))
    if not date_str:
        return web.json_response({"error": "invalid_date"}, status=400)
    status, body = await _run_bounded("read", _sync_get_review, date_str, timeout_sec=15.0)
    return web.json_response(body, status=status, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def handle_get_playbooks(req: web.Request) -> web.Response:
    status, body = await _run_bounded("read", _sync_get_playbooks, timeout_sec=15.0)
    return web.json_response(body, status=status, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def handle_playbook_action(req: web.Request) -> web.Response:
    try:
        o = await req.json()
        if not isinstance(o, dict):
            raise ValueError
    except Exception:
        return web.json_response({"error": "invalid_json"}, status=400)

    card_id = str(o.get("card_id") or "").strip()
    action = str(o.get("action") or "").strip()
    idem_key = str(o.get("idempotency_key") or req.headers.get("X-Idempotency-Key") or "").strip()
    raw_ver = o.get("version")
    edits = o.get("edits") if isinstance(o.get("edits"), dict) else None
    if (
        not ID_RE.match(card_id)
        or action not in ("approve", "dismiss", "delete", "edit")
        or not IDEM_RE.match(idem_key)
        or isinstance(raw_ver, bool)
        or not isinstance(raw_ver, int)
        or raw_ver < 1
    ):
        return web.json_response({"error": "invalid_params"}, status=400)

    status, body = await _run_bounded(
        "write", _sync_playbook_action, card_id, action, raw_ver, idem_key, edits, timeout_sec=30.0
    )
    return web.json_response(body, status=status, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def handle_todo_action(req: web.Request) -> web.Response:
    try:
        o = await req.json()
        if not isinstance(o, dict):
            raise ValueError
    except Exception:
        return web.json_response({"error": "invalid_json"}, status=400)

    todo_id = str(o.get("todo_id") or "").strip()
    action = str(o.get("action") or "").strip()
    idem_key = str(o.get("idempotency_key") or req.headers.get("X-Idempotency-Key") or "").strip()
    raw_ver = o.get("version")
    if (
        not ID_RE.match(todo_id)
        or action not in ("promote", "revoke")
        or not IDEM_RE.match(idem_key)
        or isinstance(raw_ver, bool)
        or not isinstance(raw_ver, int)
        or raw_ver < 1
    ):
        return web.json_response({"error": "invalid_params"}, status=400)

    status, body = await _run_bounded("write", _sync_todo_action, todo_id, action, raw_ver, idem_key, timeout_sec=45.0)
    return web.json_response(body, status=status, dumps=lambda o: json.dumps(o, ensure_ascii=False))


# ---------- Phase 1C: Background Rerun / Periodic Jobs ----------

def _spawn_engine_job(kind: str, label: str, args: list[str], meta: dict[str, Any]) -> tuple[int, dict[str, Any]]:
    dedup = f"{kind}:{label}"
    now_t = int(time.time() * 1000)
    with _JOBS_LOCK:
        for j in _JOBS.values():
            if j.get("dedup") == dedup and j.get("status") == "running":
                return 202, {"ok": True, "already_running": True, "job": dict(j)}
        job_id = f"job-{uuid.uuid4().hex[:10]}"
        rec = {
            "job_id": job_id,
            "dedup": dedup,
            "kind": kind,
            "label": label,
            "status": "running",
            "started_ms": now_t,
            "finished_ms": None,
            "error": None,
            "result": None,
            **meta,
        }
        _JOBS[job_id] = rec
        # Prune old finished jobs (>30)
        if len(_JOBS) > 40:
            done_ids = sorted(
                (k for k, v in _JOBS.items() if v.get("status") != "running"),
                key=lambda k: int(_JOBS[k].get("started_ms") or 0),
            )
            for old_k in done_ids[:-25]:
                _JOBS.pop(old_k, None)

    scripts_dir = _diy_dir() / "scripts"
    cfg_path = scripts_dir / "config.json"
    if not cfg_path.exists():
        cfg_path = scripts_dir / "config.example.json"
    cmd = [sys.executable, "-u", str(scripts_dir / "review_engine.py"), "--config", str(cfg_path), *args]

    def _worker():
        env = os.environ.copy()
        home = str(Path.home())
        env.setdefault("HOME", home)
        env.setdefault("CODEX_HOME", str(Path(home) / ".codex"))
        extra = (
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS:"
            f"{home}/.local/antigravity-cli/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        )
        env["PATH"] = f"{extra}:{env.get('PATH', '')}"
        try:
            p = subprocess.run(cmd, text=True, capture_output=True, timeout=600, env=env)
            ok = p.returncode == 0
            parsed = None
            if p.stdout.strip():
                try:
                    parsed = json.loads(p.stdout)
                except ValueError:
                    parsed = {"raw": p.stdout.strip()[-500:]}
            err = None if ok else (p.stderr.strip() or p.stdout.strip() or f"exit_{p.returncode}")[-400:]
        except subprocess.TimeoutExpired:
            ok, parsed, err = False, None, "rerun_timeout_600s"
        except Exception as exc:  # noqa: BLE001
            ok, parsed, err = False, None, f"rerun_error:{type(exc).__name__}:{exc}"[:300]
        with _JOBS_LOCK:
            if job_id in _JOBS:
                _JOBS[job_id]["status"] = "done" if ok else "failed"
                _JOBS[job_id]["finished_ms"] = int(time.time() * 1000)
                _JOBS[job_id]["result"] = parsed
                _JOBS[job_id]["error"] = err

    threading.Thread(target=_worker, name=f"molo-{job_id}", daemon=True).start()
    return 202, {"ok": True, "already_running": False, "job": rec}


async def handle_rerun_review(req: web.Request) -> web.Response:
    try:
        o = await req.json()
        if not isinstance(o, dict):
            raise ValueError
    except Exception:
        return web.json_response({"error": "invalid_json"}, status=400)
    date_str = _validate_date(str(o.get("date") or "").strip())
    stage = str(o.get("stage") or "both").strip()
    if not date_str or stage not in ("both", "work_base", "evening_base", "late_delta", "correction_delta"):
        return web.json_response({"error": "invalid_date_or_stage"}, status=400)
    cli_args = ["--date", date_str, "--stage", stage]
    # Phase 1C FIX #7: Only pass --force for historical dates; today MUST keep readiness gate!
    if date_str < dt.date.today().isoformat():
        cli_args.append("--force")
    status, body = _spawn_engine_job(
        "daily_rerun",
        f"{date_str}:{stage}",
        cli_args,
        {"date": date_str, "stage": stage},
    )
    return web.json_response(body, status=status, dumps=lambda x: json.dumps(x, ensure_ascii=False))


async def handle_list_jobs(req: web.Request) -> web.Response:
    with _JOBS_LOCK:
        jobs = sorted((dict(v) for v in _JOBS.values()), key=lambda x: int(x.get("started_ms") or 0), reverse=True)[:20]
    return web.json_response({"ok": True, "jobs": jobs}, dumps=lambda x: json.dumps(x, ensure_ascii=False))


# ---------- Phase 1C: Structured Context Marks ----------

def _sync_list_marks(date_str: Optional[str], limit: int) -> dict[str, Any]:
    molo_state, _ = _load_scripts()
    _, state_dir, _ = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)
    return {"ok": True, "marks": store.list_context_marks(date_str=date_str, limit=limit)}


def _sync_upsert_mark(payload: dict[str, Any]) -> tuple[int, dict[str, Any]]:
    molo_state, _ = _load_scripts()
    _, state_dir, _ = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)
    rec = store.upsert_context_mark(
        mark_id=payload.get("mark_id"),
        date_str=payload["date"],
        start_ms=payload["start_ms"],
        end_ms=payload.get("end_ms"),
        tag=payload["tag"],
        location=payload.get("location", ""),
        title=payload["title"],
        note=payload["note"],
        exclude_from_review=payload["exclude_from_review"],
        source=payload.get("source", "web"),
    )
    return 200, {"ok": True, "mark": rec}


def _sync_delete_mark(mark_id: str) -> tuple[int, dict[str, Any]]:
    molo_state, _ = _load_scripts()
    _, state_dir, _ = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)
    deleted = store.delete_context_mark(mark_id)
    if not deleted:
        return 404, {"error": "mark_not_found"}
    return 200, {"ok": True, "mark_id": mark_id}


async def handle_list_marks(req: web.Request) -> web.Response:
    raw_d = str(req.query.get("date") or "").strip()
    date_str = _validate_date(raw_d) if raw_d else None
    if raw_d and not date_str:
        return web.json_response({"error": "invalid_date"}, status=400)
    try:
        limit = max(1, min(200, int(req.query.get("limit", "60"))))
    except ValueError:
        return web.json_response({"error": "invalid_limit"}, status=400)
    status, body = await _run_bounded("read", _sync_list_marks, date_str, limit, timeout_sec=15.0)
    return web.json_response(body, status=status, dumps=lambda x: json.dumps(x, ensure_ascii=False))


async def handle_upsert_mark(req: web.Request) -> web.Response:
    try:
        o = await req.json()
        if not isinstance(o, dict):
            raise ValueError
    except Exception:
        return web.json_response({"error": "invalid_json"}, status=400)
    date_str = _validate_date(str(o.get("date") or "").strip())
    tag = str(o.get("tag") or "meeting").strip()
    if not date_str or tag not in ALLOWED_TAGS:
        return web.json_response({"error": "invalid_date_or_tag"}, status=400)
    try:
        start_ms = int(o["start_ms"])
        end_ms = int(o["end_ms"]) if o.get("end_ms") not in (None, "") else None
        if end_ms is not None and end_ms < start_ms:
            start_ms, end_ms = end_ms, start_ms
    except (KeyError, ValueError, TypeError):
        return web.json_response({"error": "invalid_time_ms"}, status=400)
    mark_id = str(o.get("mark_id") or "").strip() or None
    if mark_id and not ID_RE.match(mark_id):
        return web.json_response({"error": "invalid_mark_id"}, status=400)
    excl = bool(o.get("exclude_from_review")) if "exclude_from_review" in o else (tag == "entertainment")
    payload = {
        "mark_id": mark_id,
        "date": date_str,
        "start_ms": start_ms,
        "end_ms": end_ms,
        "tag": tag,
        "location": str(o.get("location") or "").strip()[:60],
        "title": str(o.get("title") or "").strip()[:120],
        "note": str(o.get("note") or "").strip()[:800],
        "exclude_from_review": excl,
        "source": str(o.get("source") or "web")[:24],
    }
    status, body = await _run_bounded("write", _sync_upsert_mark, payload, timeout_sec=15.0)
    return web.json_response(body, status=status, dumps=lambda x: json.dumps(x, ensure_ascii=False))


async def handle_delete_mark(req: web.Request) -> web.Response:
    try:
        o = await req.json()
        mark_id = str(o.get("mark_id") or "").strip()
    except Exception:
        return web.json_response({"error": "invalid_json"}, status=400)
    if not ID_RE.match(mark_id):
        return web.json_response({"error": "invalid_mark_id"}, status=400)
    status, body = await _run_bounded("write", _sync_delete_mark, mark_id, timeout_sec=15.0)
    return web.json_response(body, status=status, dumps=lambda x: json.dumps(x, ensure_ascii=False))


# ---------- Phase 1C: Speaker Personas ----------

def _sync_list_speakers() -> dict[str, Any]:
    molo_state, _ = _load_scripts()
    _, state_dir, _ = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)
    return {"ok": True, "personas": store.list_speaker_personas()}


def _sync_upsert_speaker(payload: dict[str, Any]) -> tuple[int, dict[str, Any]]:
    molo_state, _ = _load_scripts()
    _, state_dir, _ = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)
    rec = store.upsert_speaker_persona(
        speaker_id=payload["speaker_id"],
        display_name=payload["display_name"],
        relation=payload["relation"],
        persona_note=payload["persona_note"],
        voice_enrolled=payload.get("voice_enrolled"),
    )
    return 200, {"ok": True, "persona": rec}


def _sync_delete_speaker(speaker_id: str) -> tuple[int, dict[str, Any]]:
    molo_state, _ = _load_scripts()
    _, state_dir, _ = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)
    store.delete_speaker_persona(speaker_id)
    return 200, {"ok": True, "speaker_id": speaker_id}


async def handle_list_speakers(req: web.Request, asr_speakers: Optional[list[dict[str, Any]]] = None) -> web.Response:
    status, body = await _run_bounded("read", _sync_list_speakers, timeout_sec=15.0)
    if status == 200 and asr_speakers is not None:
        by_name = {str(x.get("name") or ""): x for x in asr_speakers if isinstance(x, dict)}
        seen = set()
        for p in body.get("personas", []):
            sid = str(p["speaker_id"])
            seen.add(sid)
            info = by_name.get(sid)
            p["voice_enrolled"] = bool(info)
            p["voice_samples"] = int(info.get("samples", 0)) if info else 0
            p["voice_seconds"] = float(info.get("seconds", 0.0)) if info else 0.0
        for name, info in by_name.items():
            if name and name not in seen:
                body.setdefault("personas", []).append({
                    "speaker_id": name,
                    "display_name": "我" if name == "me" else name,
                    "relation": "self" if name == "me" else "other",
                    "persona_note": "",
                    "voice_enrolled": True,
                    "voice_samples": int(info.get("samples", 0)),
                    "voice_seconds": float(info.get("seconds", 0.0)),
                })
    return web.json_response(body, status=status, dumps=lambda x: json.dumps(x, ensure_ascii=False))


async def handle_upsert_speaker(req: web.Request) -> web.Response:
    try:
        o = await req.json()
        if not isinstance(o, dict):
            raise ValueError
    except Exception:
        return web.json_response({"error": "invalid_json"}, status=400)
    display_name = str(o.get("display_name") or "").strip()[:40]
    speaker_id = str(o.get("speaker_id") or "").strip()
    if not speaker_id:
        speaker_id = f"spk_{uuid.uuid4().hex[:8]}"
    relation = str(o.get("relation") or "other").strip()
    if not display_name or not SPEAKER_ID_RE.match(speaker_id) or relation not in ALLOWED_RELATIONS:
        return web.json_response({"error": "invalid_speaker_params"}, status=400)
    payload = {
        "speaker_id": speaker_id,
        "display_name": display_name,
        "relation": relation,
        "persona_note": str(o.get("persona_note") or "").strip()[:600],
    }
    status, body = await _run_bounded("write", _sync_upsert_speaker, payload, timeout_sec=15.0)
    return web.json_response(body, status=status, dumps=lambda x: json.dumps(x, ensure_ascii=False))


async def handle_delete_speaker(req: web.Request, delete_asr_fn=None) -> web.Response:
    try:
        o = await req.json()
        speaker_id = str(o.get("speaker_id") or "").strip()
    except Exception:
        return web.json_response({"error": "invalid_json"}, status=400)
    if not SPEAKER_ID_RE.match(speaker_id) or speaker_id == "me":
        return web.json_response({"error": "invalid_or_protected_speaker_id"}, status=400)
    if delete_asr_fn is not None:
        try:
            ok_asr, asr_err = await delete_asr_fn(speaker_id)
        except Exception as exc:  # noqa: BLE001
            ok_asr, asr_err = False, f"asr_delete_exception:{type(exc).__name__}"
        if not ok_asr:
            return web.json_response(
                {"error": "asr_delete_failed", "detail": asr_err},
                status=502,
                dumps=lambda x: json.dumps(x, ensure_ascii=False),
            )
    status, body = await _run_bounded("write", _sync_delete_speaker, speaker_id, timeout_sec=15.0)
    return web.json_response(body, status=status, dumps=lambda x: json.dumps(x, ensure_ascii=False))


# ---------- Phase 1C: Periodic Reviews (Weekly / Monthly) ----------

def _sync_list_periodic(period_type: Optional[str]) -> dict[str, Any]:
    molo_state, _ = _load_scripts()
    _, state_dir, _ = _resolve_paths_and_cfg()
    store = molo_state.MoloStateStore(state_dir)
    return {"ok": True, "periodic": store.list_periodic_reviews(period_type=period_type, limit=36)}


async def handle_list_periodic(req: web.Request) -> web.Response:
    pt = str(req.query.get("type") or "").strip() or None
    if pt not in (None, "weekly", "monthly"):
        return web.json_response({"error": "invalid_period_type"}, status=400)
    status, body = await _run_bounded("read", _sync_list_periodic, pt, timeout_sec=15.0)
    return web.json_response(body, status=status, dumps=lambda x: json.dumps(x, ensure_ascii=False))


async def handle_generate_periodic(req: web.Request) -> web.Response:
    try:
        o = await req.json()
        if not isinstance(o, dict):
            raise ValueError
    except Exception:
        return web.json_response({"error": "invalid_json"}, status=400)
    pt = str(o.get("period_type") or "weekly").strip()
    date_str = _validate_date(str(o.get("date") or dt.date.today().isoformat()).strip())
    if pt not in ("weekly", "monthly") or not date_str:
        return web.json_response({"error": "invalid_period_or_date"}, status=400)
    status, body = _spawn_engine_job(
        f"periodic_{pt}",
        f"{pt}:{date_str}",
        ["--period", pt, "--date", date_str],
        {"period_type": pt, "date": date_str},
    )
    return web.json_response(body, status=status, dumps=lambda x: json.dumps(x, ensure_ascii=False))
