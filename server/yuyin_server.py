#!/usr/bin/env python3
"""Yuyin home server: receives Opus packets from the phone → decodes → splits sentences → transcribes → stores → serves the app.
余音的家里这一端：收手机传来的声音小包 → 解码 → 切句 → 转成文字 → 存库 → 给 App 查。

Runs on your own computer (macOS or Linux). Transcription goes to the local `asr` service (../asr, Qwen3-ASR + SenseVoice via
sherpa-onnx, also recognises which sentences are *you*). AI analysis is optional — see YUYIN_LLM_PROVIDER below and ../README.md.
Configuration: environment variables, or a `.env` file next to this script (written by ../setup.sh).

接口（除 /health 外都要 Authorization: Bearer <数据目录/token>；钥匙只认请求头，不认地址里的 ?token=）：
  POST /v1/chunks?device=<id>&start_ms=<第一帧的时间>&final=0|1   正文：一串 [2 字节长度][Opus 帧]，长度 0 表示丢了一帧
  GET  /v1/day?date=YYYY-MM-DD[&rev=上次的 rev]                    这一天的段落、句子、停留、轨迹、心率；带 rev 且没变过时只回 {"same":true}
  GET  /v1/days                                                   哪些天有数据（日历用）
  POST /v1/track          {"device","points":[{t,lat,lon,alt,hacc,vacc,speed,course,name}]}    轨迹单独传，每个点都留（重传不重复）
  GET  /v1/track?date=YYYY-MM-DD | ?from=&to=                     这段时间全部的轨迹点
  POST /v1/hr             {"device","samples":[{kind:"hr"|"hrv",t,end,v,motion,src}]}          心率单独传，每条样本都留
  GET  /v1/hr?date=YYYY-MM-DD | ?from=&to=                        这段时间全部的心率样本
  POST /v1/context                                                0.3 及更早的 App 用的老接口（位置和心率混着传），收下后放进上面两张表
  GET  /v1/status                                                 收到多少、最后一包什么时候、重转到哪了
  GET  /v1/config                                                 App 该知道的：能连的地址表、现在用的引擎、认不认得我的声音
  POST /v1/retranscribe?date=YYYY-MM-DD | ?all=1                  用留着的原始小包重转（在后台做）
  GET  /v1/voice                                                  认不认得我的声音、今天几句是我说的
  POST /v1/voice/enroll   {"start_ms","end_ms"} 或 {"ids":[句子 id]}，可加 "replace":true      这段时间 / 这几句是我说的：教给它
  POST /v1/voice/test     {"start_ms","end_ms"}                   这段是不是我
  DELETE /v1/voice                                                忘掉我的声音
  GET  /v1/audio?id=<句子 id> 或 ?start_ms=&end_ms=                听这一段原始声音（wav）
  POST /v1/settings       {"engine":"accurate|fast","retain_days":30|null}   转写用哪个引擎、原始声音留几天（null = 一直留）
  POST /v1/pair           {"code","name"}                          不要钥匙：拿一次性的配对码换这台手机自己的钥匙
  POST /v1/pair/new[?minutes=60]、GET /v1/devices、DELETE /v1/devices/<id>      只认主钥匙：出配对码、看有哪些手机、作废一台
  GET  /v1/ota/<一长串随机字符>/<文件>                              不要钥匙：给手机装 App 用的临时下载口（~/yuyin-data/ota/ 下，72 小时后失效）
数据后台（0.8）：
  GET  /admin                                                     网页。POST /admin/login {"password"}（setup.sh 时设的密码）→ 发 cookie，30 天；/admin/me、/admin/logout
  登录后的网页只能用：GET /v1/day、/v1/days、/v1/audio、/v1/status、/v1/track、/v1/hr，以及下面这几个（改东西的请求要带 X-Yuyin: 1）
  GET  /v1/overview[?days=30]                                     每天的汇总 + 占用 + 各服务好不好
  GET  /v1/labels[?date=]、POST /v1/labels、DELETE /v1/labels/<id>   我自己写的标注：一段时间是什么场景、和谁、在干什么、人声是真人还是视频
  GET  /v1/export                                                 全部标注连同那段时间的句子、声音类型、地点、心率、转写质量一起导出（JSON；私密的不带句子）
标注台（0.10）：
  GET  /v1/block?a=&b=                                            这段时间转写准不准、为什么（音乐 / 离得远 / 被捂住 / 吵 / 闷响），再抽几句给你核对
  POST /v1/checks {"id","verdict","fixed","fixed_who","pick"}      核对一句；POST /v1/lab {"id"} 同一句换别的办法（第二个模型、降噪）再听
  GET  /v1/suggest?date=                                          机器猜的这天在干什么；GET /v1/scenes 按场景 / 戴在哪 / 周围汇总
  POST /v1/teach                                                  用核对时确认「是我」的句子补教声音
"""
import asyncio, base64, bisect, ctypes, datetime, difflib, hashlib, hmac, json, math, os, re, secrets, shutil, sqlite3, struct, sys, time, unicodedata

import aiohttp
import numpy as np
import sherpa_onnx
from aiohttp import web

HERE = os.path.dirname(os.path.abspath(__file__))


def load_env(path):
    """KEY=VALUE lines (# comments allowed). Real environment variables win."""
    try:
        for line in open(path, encoding="utf-8"):
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))
    except OSError:
        pass


load_env(os.path.join(HERE, ".env"))
DATA = os.path.expanduser(os.environ.get("YUYIN_DATA", "~/yuyin-data"))
MODELS = os.path.expanduser(os.environ.get("YUYIN_MODELS", os.path.join(HERE, "..", "models")))
LANG = os.environ.get("YUYIN_LANG", "zh").strip().lower()[:2]       # zh | en：AI 写的文字和服务端的几句提示用什么语言
EN_TEXT = {"没连上": "wasn't connected", "暂停了": "was paused", "没电了": "ran out of battery", "离手机太远": "was too far from the phone",
           "断开了": "disconnected", "没传回来（手机没在跑余音）": "data never arrived (Yuyin wasn't running on the phone)",
           "手机没在跑余音": "the app wasn't running on the phone", "上午": "Morning", "午间": "Midday", "下午": "Afternoon", "晚间": "Evening",
           "今天": "Today", "昨天": "Yesterday", "吊坠、手表、手机这段都没有数据": "No data from the pendant, watch or phone here"}


def tr(zh):
    """服务端自己写的几句话：YUYIN_LANG=en 时换成英文（AI 写的另有 LANG_RULE）。"""
    return EN_TEXT.get(zh, zh) if LANG == "en" else zh
PORT = int(os.environ.get("YUYIN_PORT", "4450"))
ASR = os.environ.get("YUYIN_ASR", "http://127.0.0.1:4411")          # 更准的转写 + 认人
VOICE = os.environ.get("YUYIN_VOICE", "")                            # 可选：另一个转写服务（同样的 /v1/transcribe 接口），asr 不通时顶上
VERSION = "0.18"
ME = "me"                                                           # asr 服务里「我」的声音叫这个名字
VAD_MODEL = os.path.expanduser(os.environ.get("YUYIN_VAD", os.path.join(MODELS, "silero_vad.onnx")))
RATE, FRAME = 16000, 160          # 吊坠：16 kHz，每帧 10 毫秒
SEG_GAP_MS = 120_000              # 两句话隔了 2 分钟以上，就算新的一段
FLUSH_AFTER = 12                  # 这么多秒没有下一包，就把还没说完的那句收尾
CONTIG_MS = 1500                  # 下一包的开始时间和上一包的结束时间差得不多，才算连着
GAIN_TARGET, GAIN_MAX = 0.5, 20.0  # 切句和转写前把一包的音量拉大：最响处到满幅的一半，最多放大 20 倍
VAD_THRESHOLD = 0.35              # 切句模型「有人声」的门槛。调低了（原来 0.5）：多切出来的杂音由后面「是不是说话」那一步挡掉
TRUST = 0.8                       # 「像说话」到这个程度，就让转写服务别再拿 SenseVoice 否决 Qwen3（轻声、远处的话它常听不出来）
GATE = 0.5                        # 一句话（不到 4 秒的连前后凑够 4 秒）「像说话」到这个程度才转写。实测真对话 ≥0.95，歌词和杂音多在 0.2 以下
GATE_WIN_MS = 4000
QUIET_DB = -52.0                  # 既不是说话也不是音乐、又比这还轻：算安静
CONF_OK, CONF_HIDE = 0.7, 0.5     # 可信度：≥0.7 正常显示；0.5–0.7 拿不准（显示得淡）；<0.5 听不清（默认不显示）。
                                  # 依据（2026-11-26 实测 111 句）：和 SenseVoice 一致度 ≥0.7 的 34 句，没有一句和复核模型对不上；<0.5 的 51 句里 33 句对不上
FINAL_AFTER_MS = 150_000          # 一段对话停了这么久，就把边录边转的初稿整理成定稿（第二遍）
LONG_TALK_MS = 600_000            # 一直没停的长对话：攒够这么长就先把前面的整理掉

ADMIN_DIR = os.path.join(HERE, "admin")              # 数据后台的网页（index.html / app.js / app.css）
# 后台的登录密码：只存加盐的 scrypt 哈希（数据目录/admin_password，setup.sh 或 `python3 yuyin_server.py --set-password` 写）
PASS_FILE = os.path.join(DATA, "admin_password")
COOKIE, SESSION_DAYS = "yuyin_admin", 30

os.makedirs(os.path.join(DATA, "chunks"), exist_ok=True)
TOKEN_FILE = os.path.join(DATA, "token")
if not os.path.exists(TOKEN_FILE):
    with open(os.open(TOKEN_FILE, os.O_WRONLY | os.O_CREAT, 0o600), "w") as f:
        f.write(secrets.token_hex(24))
TOKEN = open(TOKEN_FILE).read().strip()


def log(*a):
    print(datetime.datetime.now().strftime("%m-%d %H:%M:%S"), *a, flush=True)


# ---------- 库 ----------
db = sqlite3.connect(os.path.join(DATA, "yuyin.db"), timeout=15.0)
db.execute("pragma journal_mode=WAL")
db.execute("pragma busy_timeout=15000")
db.executescript("""
create table if not exists chunks(device text, start_ms integer, end_ms integer, frames integer, lost integer,
                                  bytes integer, received_ms integer, primary key(device, start_ms));
create table if not exists utt(id integer primary key, device text, start_ms integer, end_ms integer, text text, lang text);
create index if not exists utt_t on utt(start_ms);
create table if not exists ctx(kind text, t_ms integer, a real, b real, c real, s text, primary key(kind, t_ms));
""")
for col in ("engine text", "flags text", "agree real", "alt text", "emotion text", "event text", "spk integer", "who text", "score real",
            "pass integer",                             # pass：1 = 边录边转的初稿，2 = 对话结束后整理过的定稿，空 = 0.7 之前的老数据
            "conf real", "alt2 text",                   # conf：这句有多可信（0–1，第二遍算的）；alt2：复核用的第二个模型听到的字
            "lvl real", "snr real", "hf real", "lf real",   # 这句的声音本身怎么样（featurizer 在后台算）：人声多响、比底噪高多少、高频少多少、闷响占多少；lvl=-200 表示算不了
            "ver text"):                                # 不可复用的记录版本，防止 SQLite ID 复用绕过定稿快照校验
    try:
        db.execute(f"alter table utt add column {col}")
    except sqlite3.OperationalError:
        pass                                            # 这一列已经有了
db.commit()

db.executescript("""
create table if not exists devices(id integer primary key, name text, token_hash text unique, created_ms integer, last_ms integer, revoked integer default 0);
create table if not exists pair_codes(code text primary key, expires_ms integer, used integer default 0);
""")
for dcol in ("role text not null default 'capture'", "bound_client_device text"):
    try:
        db.execute(f"alter table devices add column {dcol}")
    except sqlite3.OperationalError:
        pass
try:
    db.execute(
        "create unique index if not exists idx_devices_active_bound "
        "on devices(bound_client_device) where role='capture' and revoked=0 and bound_client_device is not null"
    )
except sqlite3.OperationalError:
    pass
db.commit()

# 轨迹和心率各有自己的表（0.5 起）。老的 ctx 表不再写，里面的数据启动时抄一份过来，原表留着当备份。
db.executescript("""
create table if not exists track(device text, t_ms integer, lat real, lon real, alt real, hacc real, vacc real, speed real, course real, name text,
                                 primary key(device, t_ms));
create index if not exists track_t on track(t_ms);
create table if not exists hr(kind text, t_ms integer, end_ms integer, v real, motion integer, src text, primary key(kind, t_ms, src));
create index if not exists hr_t on hr(t_ms);
create table if not exists ingest(day text, kind text, bytes integer, n integer, primary key(day, kind));
create table if not exists sound(device text, start_ms integer, end_ms integer, speech real, music real, top text, db real, primary key(device, start_ms));
create table if not exists rx(kind text primary key, ms integer);
create index if not exists sound_t on sound(start_ms);
insert or ignore into track(device, t_ms, lat, lon, hacc, name) select 'legacy', t_ms, a, b, c, nullif(s, '') from ctx where kind='loc';
insert or ignore into hr(kind, t_ms, end_ms, v, motion, src) select kind, t_ms, t_ms, a, null, '' from ctx where kind in ('hr', 'hrv')
    and not exists (select 1 from hr h where h.kind=ctx.kind and h.t_ms=ctx.t_ms);
""")
db.commit()


def keep_raw(kind: str, device: str, body: bytes, n: int):
    """手机发来的轨迹 / 心率原样追加到 raw/<kind>/<收到那天>.jsonl（一批一行），并记下今天收了多少字节。表坏了能从这里重建。"""
    day = datetime.date.today().isoformat()
    try:
        os.makedirs(os.path.join(DATA, "raw", kind), exist_ok=True)
        with open(os.path.join(DATA, "raw", kind, day + ".jsonl"), "ab") as f:
            f.write(json.dumps({"rx": int(time.time() * 1000), "device": device}).encode()[:-1] + b', "body": ' + body.strip().replace(b"\n", b" ") + b"}\n")
        db.execute("insert or replace into rx values(?,?)", (kind, int(time.time() * 1000)))      # 0.14.1：手机最后一次传这一样是什么时候
        db.execute("insert into ingest values(?,?,?,?) on conflict(day, kind) do update set bytes=bytes+excluded.bytes, n=n+excluded.n", (day, kind, len(body), n))
    except Exception:
        if db.in_transaction:
            db.rollback()
        raise


def km_between(a, b):
    """两个 (纬度, 经度) 之间多少公里。"""
    la1, lo1, la2, lo2 = map(math.radians, (a[0], a[1], b[0], b[1]))
    h = math.sin((la2 - la1) / 2) ** 2 + math.cos(la1) * math.cos(la2) * math.sin((lo2 - lo1) / 2) ** 2
    return 12742 * math.asin(math.sqrt(h))


# 数据后台：登录状态（只存指纹）和我自己写的标注（一段时间：什么场景、和谁、在干什么）
db.executescript("""
create table if not exists admin_sessions(token_hash text primary key, created_ms integer, seen_ms integer, expires_ms integer, ua text, ip text);
create table if not exists labels(id integer primary key, a_ms integer, b_ms integer, scene text, people text, activity text, source text, note text,
                                  created_ms integer, updated_ms integer);
create index if not exists labels_a on labels(a_ms);
create table if not exists checks(device text, start_ms integer, end_ms integer, orig text, verdict text, fixed text, fixed_who text, pick text,
                                  created_ms integer, updated_ms integer, primary key(device, start_ms));
create table if not exists variants(device text, start_ms integer, end_ms integer, method text, text text, ms integer, created_ms integer,
                                    primary key(device, start_ms, end_ms, method));
""")
# 0.11：每个场景的 AI 总结（按场景里句子的指纹缓存，句子变了才重写）
# 0.12：手机自带的移动方式（静止 / 走路 / 跑步 / 坐车 / 骑车），一条 = 从 t_ms 起是这种，直到下一条
db.execute("create table if not exists motion(device text, t_ms integer, kind text, conf integer, primary key(device, t_ms))")
db.execute("insert or ignore into rx select 'motion', max(t_ms) from motion")          # 0.14.1：第一次启动时，先拿最后一条移动方式的时间当「最后一次传」
db.execute("create table if not exists scene_sum(day text, a_ms integer, b_ms integer, sig text, body text, model text, created_ms integer, primary key(day, a_ms))")
for col in ("wear text", "env text", "private integer"):    # 0.10：吊坠戴在哪、周围有什么、私密（不导出文字、不给 AI）
    try:
        db.execute(f"alter table labels add column {col}")
    except sqlite3.OperationalError:
        pass
db.commit()

CONFIG_FILE = os.path.join(DATA, "config.json")       # 给 App 的地址表和几个设置，改了不用重启
def app_config():
    try:
        return json.load(open(CONFIG_FILE, encoding="utf8"))
    except (OSError, ValueError):
        return {"endpoints": [], "retain_days": 30}    # 新装的：原始声音默认留 30 天（设置里可改成一直留）


def save_config(cfg):
    tmp = CONFIG_FILE + ".tmp"
    with open(tmp, "w", encoding="utf8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=1)
    os.replace(tmp, CONFIG_FILE)


DEVICES = {}                                          # 每台手机自己那把钥匙的指纹 → 手机编号（钥匙本身不存）
DEVICES_META = {}                                     # 指纹 → {"id", "role", "bound_client_device"}
def load_devices():
    DEVICES.clear()
    DEVICES_META.clear()
    for i, h, role, bound in db.execute(
        "select id, token_hash, coalesce(role, 'capture'), bound_client_device from devices where revoked=0"
    ).fetchall():
        DEVICES[h] = i
        DEVICES_META[h] = {"id": i, "role": role or "capture", "bound_client_device": bound}
load_devices()


# ---------- 解码 ----------
class Opus:
    def __init__(self):
        path = os.environ.get("YUYIN_LIBOPUS") or next((p for p in ("/opt/homebrew/lib/libopus.dylib", "/usr/local/lib/libopus.dylib", "/usr/lib/x86_64-linux-gnu/libopus.so.0",
                                                                     "/usr/lib/aarch64-linux-gnu/libopus.so.0", "/usr/lib/libopus.so.0") if os.path.exists(p)), None)
        if not path:
            sys.exit("libopus not found / 找不到 libopus：macOS `brew install opus`，Linux `apt install libopus0`")
        self.lib = ctypes.CDLL(path)
        self.lib.opus_decoder_create.restype = ctypes.c_void_p
        self.lib.opus_decoder_create.argtypes = [ctypes.c_int32, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
        self.lib.opus_decode.restype = ctypes.c_int
        self.lib.opus_decode.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32,
                                         ctypes.POINTER(ctypes.c_int16), ctypes.c_int, ctypes.c_int]
        self.lib.opus_decoder_destroy.restype = None
        self.lib.opus_decoder_destroy.argtypes = [ctypes.c_void_p]
        err = ctypes.c_int(0)
        self.dec = self.lib.opus_decoder_create(RATE, 1, ctypes.byref(err))
        self.buf = (ctypes.c_int16 * 1920)()

    def __del__(self):
        dec = getattr(self, "dec", None)
        if dec:
            self.dec = None
            try:
                self.lib.opus_decoder_destroy(dec)
            except Exception:
                pass

    def decode(self, frame: bytes) -> np.ndarray:
        """一帧进去，样本出来。空帧（丢包）让解码器猜一帧补上。"""
        n = self.lib.opus_decode(self.dec, frame or None, len(frame), self.buf, FRAME if not frame else 1920, 0)
        if n <= 0:
            return np.zeros(FRAME, dtype=np.int16)
        return np.frombuffer(ctypes.string_at(self.buf, n * 2), dtype=np.int16).copy()

    def decode_checked(self, frame: bytes):
        """区分协议允许的空帧 PLC 与非空坏帧：非空帧解码失败返回 None。"""
        n = self.lib.opus_decode(self.dec, frame or None, len(frame), self.buf, FRAME if not frame else 1920, 0)
        if n <= 0:
            return np.zeros(FRAME, dtype=np.int16) if not frame else None
        return np.frombuffer(ctypes.string_at(self.buf, n * 2), dtype=np.int16).copy()


def make_vad():
    c = sherpa_onnx.VadModelConfig()
    c.silero_vad.model = VAD_MODEL
    c.silero_vad.threshold = VAD_THRESHOLD
    c.silero_vad.min_silence_duration = 0.6
    c.silero_vad.min_speech_duration = 0.25
    c.silero_vad.max_speech_duration = 20
    c.sample_rate = RATE
    return sherpa_onnx.VoiceActivityDetector(c, buffer_size_in_seconds=60)


# ---------- 每个设备一条连续的流 ----------
class Session:
    def __init__(self, device):
        self.device, self.end_ms, self.timer = device, None, None
        self.reset(0)

    def reset(self, start_ms):
        self.dec, self.vad = Opus(), make_vad()
        self.base_ms, self.fed, self.rest, self.gain = start_ms, 0, np.zeros(0, dtype=np.float32), 1.0

    def feed(self, pcm: np.ndarray):
        # 先把音量拉到正常说话的大小再切句：吊坠离得远（比如手机外放的视频）时只有 -45 dB 左右，切句模型会当成没人说话。
        # 一包算一个放大倍数（让最响的地方到满幅的一半，最多 20 倍），和上一包之间用半秒过渡，免得音量突然跳一下。
        y = pcm.astype(np.float32) / 32768.0
        peak = float(np.quantile(np.abs(y), 0.999)) if len(y) else 0.0      # 按最响的地方算倍数：放大后不会破音
        g = min(GAIN_MAX, max(1.0, GAIN_TARGET / max(peak, 1e-6)))
        ramp = np.full(len(y), g, dtype=np.float32)
        k = min(len(y), RATE // 2)
        ramp[:k] = np.linspace(self.gain, g, k, dtype=np.float32)
        self.gain = g
        x = np.concatenate([self.rest, np.clip(y * ramp, -1, 1)])
        n = len(x) // 512 * 512                       # silero 一次吃 512 个样本
        for i in range(0, n, 512):
            self.vad.accept_waveform(x[i:i + 512])
        self.rest, self.fed = x[n:], self.fed + n

    def pop(self):
        out = []
        while not self.vad.empty():
            seg = self.vad.front
            s = np.array(seg.samples, dtype=np.float32)
            start = self.base_ms + seg.start * 1000 // RATE
            out.append((int(start), int(start + len(s) * 1000 // RATE), s))
            self.vad.pop()
        return out


SESSIONS, LOCK, STATS = {}, asyncio.Lock(), {"chunks": 0, "utt": 0, "skipped": 0, "final": 0, "started": time.time()}


STATE = {"me": False, "rebuild": None}             # 认不认得我；重转的进度


async def refresh_me(http):
    try:
        async with http.get(f"{ASR}/v1/speakers") as r:
            STATE["me"] = any(x["name"] == ME for x in (await r.json()).get("speakers", []))
    except (aiohttp.ClientError, asyncio.TimeoutError, ValueError):
        pass
    return STATE["me"]


def who_of(g):
    """asr 说的说话人 → me / <speaker_id> / other / None（支持多声纹与向后兼容）。"""
    sp = g.get("speaker")
    if sp == ME:
        return "me"
    if sp and isinstance(sp, str) and sp != "other":
        return sp
    return "other" if STATE["me"] and g.get("score") is not None else None


async def transcribe(http, samples: np.ndarray, trust=False):
    """一句话 → 几段（一句里换了人说会拆开）。每段的 start / end 是这句话里的秒数。两个转写服务都不通回 None。"""
    pcm = (np.clip(samples, -1, 1) * 32767).astype(np.int16).tobytes()
    head = {"Content-Type": "application/octet-stream"}
    try:
        engine = "fast" if app_config().get("engine") == "fast" else "auto"
        async with http.post(f"{ASR}/v1/transcribe?sr={RATE}&speakers=1&engine={engine}" + ("&trust=1" if trust else ""), data=pcm, headers=head) as r:
            if r.status == 200:
                o = await r.json()
                return o.get("segments") or [{**o, "start": 0, "end": o.get("duration", 0)}]
            log("asr 返回", r.status)
    except (aiohttp.ClientError, asyncio.TimeoutError) as e:
        log("asr 不通：", repr(e))
    if not VOICE:
        return None
    try:
        async with http.post(f"{VOICE}/v1/transcribe?sr={RATE}", data=pcm, headers=head) as r:
            if r.status == 200:
                o = await r.json()
                return [{"start": 0, "end": len(samples) / RATE, "text": o.get("text"), "lang": o.get("lang"), "engine": "fast", "flags": ["asr_down"]}]
            log("voice 返回", r.status)
    except (aiohttp.ClientError, asyncio.TimeoutError) as e:
        log("voice 也不通：", repr(e))
    return None                                       # 两个都不通：这句没转成（不是「没人说话」）


async def tag(http, pcm: np.ndarray):
    """这段声音是什么（asr 的 /v1/tag）：{"speech","music","top","db"}。asr 不通回 None。"""
    try:
        async with http.post(f"{ASR}/v1/tag?sr={RATE}", data=pcm.astype(np.int16).tobytes(), headers={"Content-Type": "application/octet-stream"},
                             timeout=aiohttp.ClientTimeout(total=8)) as r:
            return await r.json() if r.status == 200 else None
    except (aiohttp.ClientError, asyncio.TimeoutError, ValueError):
        return None


def kind_of(speech, music, top, dbv):
    """一个 10 秒小包算哪一种：speech 说话 / mixed 说话声里有音乐（多半是视频、电视）/ music 音乐 / quiet 安静 / other 别的声音。"""
    if speech is None:
        return None
    if speech >= 0.5:
        return "mixed" if (music or 0) >= 0.5 else "speech"
    if (music or 0) >= 0.5:
        return "music"
    return "quiet" if top == "Silence" or (dbv is not None and dbv < QUIET_DB) else "other"


async def gate(http, device, start, end, samples):
    """这句该不该转写。回 (转不转, 类型信息)。短句连上前后凑够 4 秒再判（1 秒的声音单独判不准）。判不了就照常转。"""
    x = (np.clip(samples, -1, 1) * 32767).astype(np.int16)
    if end - start < GATE_WIN_MS:
        pad = (GATE_WIN_MS - (end - start)) // 2
        wide = clip(start - pad, end + pad, device)
        if len(wide) > len(x):
            x = wide
    g = await tag(http, x)
    return (g is None or g["speech"] >= GATE), g


async def drain(app, ses: Session, pas=1, sink=None):
    """把已经切出来的句子拿去转写、入库。回入库了几条；转写服务全不通时回 None。
    pas：1 初稿、2 定稿。sink 给了就不入库，把要入库的行放进去（第二遍用：全转完再一次换掉）。"""
    n = 0
    for start, end, samples in ses.pop():
        ok, g = await gate(app["http"], ses.device, start, end, samples)
        if not ok:
            STATS["skipped"] += 1
            log("· 没转（不是说话）", datetime.datetime.fromtimestamp(start / 1000).strftime("%H:%M:%S"), f"{(end - start) / 1000:.1f}s", g.get("top"), f"说话 {g['speech']:.2f} 音乐 {g['music']:.2f}")
            continue
        parts = await transcribe(app["http"], samples, trust=bool(g and g["speech"] >= TRUST))
        if parts is None:
            return None
        for p in parts:
            text = (p.get("text") or "").strip()
            if not text:
                continue
            a, b = start + int(p["start"] * 1000), min(end, start + int(p["end"] * 1000))
            flags = list(p.get("flags") or []) + (["over_music"] if g and g["music"] >= 0.5 else [])
            row = (ses.device, a, b, text, p.get("lang"), p.get("engine"), ",".join(flags), p.get("agree"), p.get("alt"),
                   p.get("emotion"), p.get("event"), p.get("spk"), who_of(p), p.get("score"), pas, None, None, new_utt_ver())
            if sink is None:
                db.execute(INSERT_UTT, row)
                STATS["utt"] += 1
                log("»", datetime.datetime.fromtimestamp(a / 1000).strftime("%H:%M:%S"), {"me": "[我]", "other": "[别人]"}.get(who_of(p), ""), text)
            else:
                sink.append(row)
            n += 1
        if sink is None:
            db.commit()
    return n


def new_utt_ver() -> str:
    return secrets.token_hex(8)


INSERT_UTT = "insert into utt(device,start_ms,end_ms,text,lang,engine,flags,agree,alt,emotion,event,spk,who,score,pass,conf,alt2,ver) values(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)"


async def flush_later(app, ses: Session):
    await asyncio.sleep(FLUSH_AFTER)
    async with LOCK:
        ses.vad.flush()
        await drain(app, ses)
        ses.end_ms = None                             # 下一包来了算新的一条流


if HERE not in sys.path:
    sys.path.insert(0, HERE)
import molo_ingest  # noqa: E402
INGEST = None


def get_ingest():
    """延迟到真正启动 HTTP 服务时才初始化，避免 doctor/pair 等 CLI 写库或碰运行中的队列。"""
    global INGEST
    if INGEST is None:
        INGEST = molo_ingest.AsyncIngestManager(sys.modules[__name__])
    return INGEST


# ---------- 钥匙 ----------
FAILS = {}                                           # 哪个地址最近输错过几次
FAIL_MAX, FAIL_WINDOW = 10, 600                      # 10 分钟里错 10 次，就让它等 10 分钟


def client_ip(req):
    """从公网进来的请求是 Caddy 从本机转来的，真实来源在 Cloudflare 写的头里；直接连进来的就看对方地址。"""
    if req.remote in ("127.0.0.1", "::1"):
        return req.headers.get("CF-Connecting-IP") or req.headers.get("X-Real-IP") or req.remote
    return req.remote


def blocked(ip):
    now = time.time()
    FAILS[ip] = [t for t in FAILS.get(ip, []) if now - t < FAIL_WINDOW]
    return len(FAILS[ip]) >= FAIL_MAX


def note_fail(ip, what):
    FAILS.setdefault(ip, []).append(time.time())
    if len(FAILS) > 2000:                             # 别让这张表无限长
        now = time.time()
        for k in [k for k, v in FAILS.items() if not v or now - v[-1] > FAIL_WINDOW]:
            del FAILS[k]
    log(what, ip)


TOO_MANY = lambda: web.json_response({"error": "too many attempts"}, status=429, headers={"Retry-After": str(FAIL_WINDOW)})
MASTER_ONLY = ("/v1/pair/new", "/v1/devices")
MOLO_ADMIN_OR_MASTER_ONLY = frozenset({
    "/v1/molo/reviews",
    "/v1/molo/review",
    "/v1/molo/reviews/rerun",
    "/v1/molo/jobs",
    "/v1/molo/playbooks",
    "/v1/molo/playbooks/action",
    "/v1/molo/todos/action",
    "/v1/molo/marks",
    "/v1/molo/marks/delete",
    "/v1/molo/speakers",
    "/v1/molo/speakers/delete",
    "/v1/molo/speakers/enroll",
    "/v1/molo/periodic",
    "/v1/molo/periodic/generate",
})
READONLY_AGENT_ALLOWED = frozenset({
    ("GET", "/v1/day"),
    ("GET", "/v1/track"),
    ("GET", "/v1/overview"),
    ("GET", "/v1/status"),
    ("GET", "/v1/molo/readiness"),
})


@web.middleware
async def guard(req, handler):
    try:
        if req.path == "/health":
            return await handler(req)
        ip = client_ip(req)
        if blocked(ip):
            return TOO_MANY()
        if req.path == "/v1/pair" or req.path.startswith("/v1/ota/") or req.path in ADMIN_OPEN or req.path.startswith("/admin/vendor/"):     # 这几个口自己验：配对码 / 那串随机字符 / 后台密码
            return await handler(req)
        got = req.headers.get("Authorization", "")
        if not got and COOKIE in req.cookies:              # 后台网页：认登录后发的 cookie，只能用下面这几个接口；改东西的请求还要带 X-Yuyin: 1（别的网站伪造不了）
            allowed = (req.method, req.path) in ADMIN_API or (req.method == "DELETE" and req.path.startswith("/v1/labels/"))
            if allowed and admin_session(req) and (req.method == "GET" or req.headers.get("X-Yuyin") == "1"):
                req["admin"] = True
                req["principal_role"] = "admin"
                req["principal_bound_device"] = None
                return await handler(req)
            return web.json_response({"error": "unauthorized"}, status=401)
        master = hmac.compare_digest(got.encode(), f"Bearer {TOKEN}".encode())
        tok_hash = hashlib.sha256(got[7:].encode()).hexdigest() if (not master and got.startswith("Bearer ")) else ""
        meta = DEVICES_META.get(tok_hash) if tok_hash else None
        dev = meta["id"] if meta else None
        if not master and (dev is None or req.path.startswith(MASTER_ONLY)):
            note_fail(ip, f"钥匙不对：{req.method} {req.path}")
            return web.json_response({"error": "unauthorized"}, status=401)
        FAILS.pop(ip, None)
        req["device_id"] = dev
        if master:
            req["principal_role"] = "master"
            req["principal_bound_device"] = None
        else:
            role = str(meta["role"] or "")
            bound = meta["bound_client_device"]
            req["principal_role"] = role
            req["principal_bound_device"] = bound
            if role not in ("capture", "readonly_agent"):
                return web.json_response({"error": "invalid_principal_role"}, status=403)
            if req.path in MOLO_ADMIN_OR_MASTER_ONLY:
                # 隐私边界：仅允许本机 Master、密码登录的网页 Admin、以及明确绑定设备 ID 的主人 iPhone (capture) 访问；严禁 readonly_agent 或未绑定设备访问
                if not (role == "capture" and bool(bound)):
                    return web.json_response({"error": "forbidden_requires_admin_or_master"}, status=403)
            if role == "readonly_agent":
                if (req.method, req.path) not in READONLY_AGENT_ALLOWED:
                    return web.json_response({"error": "readonly_agent_forbidden"}, status=403)
            elif role == "capture":
                if req.path == "/v1/molo/readiness" and not bound:
                    return web.json_response({"error": "device_binding_required"}, status=403)
                if req.method == "DELETE" and req.path == "/v1/voice":
                    return web.json_response({"error": "forbidden_requires_admin_or_master"}, status=403)
        return await handler(req)
    except Exception:
        if db.in_transaction:
            db.rollback()
        raise


# ---------- 数据后台：登录 ----------
ADMIN_OPEN = ("/admin", "/admin/", "/admin/app.js", "/admin/app.css", "/admin/login", "/admin/logout", "/admin/me")
ADMIN_API = {("GET", "/v1/day"), ("GET", "/v1/days"), ("GET", "/v1/audio"), ("GET", "/v1/status"), ("GET", "/v1/track"), ("GET", "/v1/hr"),
             ("GET", "/v1/overview"), ("GET", "/v1/labels"), ("POST", "/v1/labels"), ("GET", "/v1/export"),
             ("GET", "/v1/block"), ("POST", "/v1/checks"), ("POST", "/v1/lab"), ("GET", "/v1/suggest"), ("GET", "/v1/scenes"), ("GET", "/v1/summary"), ("GET", "/v1/cards"), ("GET", "/v1/scene"), ("POST", "/v1/teach"),
             ("GET", "/v1/molo/readiness"), ("GET", "/v1/molo/reviews"), ("GET", "/v1/molo/review"), ("POST", "/v1/molo/reviews/rerun"),
             ("GET", "/v1/molo/jobs"), ("GET", "/v1/molo/playbooks"), ("POST", "/v1/molo/playbooks/action"), ("POST", "/v1/molo/todos/action"),
             ("GET", "/v1/molo/marks"), ("POST", "/v1/molo/marks"), ("POST", "/v1/molo/marks/delete"),
             ("GET", "/v1/molo/speakers"), ("POST", "/v1/molo/speakers"), ("POST", "/v1/molo/speakers/delete"), ("POST", "/v1/molo/speakers/enroll"),
             ("GET", "/v1/molo/periodic"), ("POST", "/v1/molo/periodic/generate")}
ADMIN_HEADERS = {"Cache-Control": "no-store", "X-Frame-Options": "DENY", "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff",
                 "X-Robots-Tag": "noindex", "Content-Security-Policy": "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; media-src 'self' blob:; frame-ancestors 'none'"}


def check_password(pw: str) -> bool:
    """和存着的 scrypt 哈希比（格式 scrypt$N$r$p$盐$哈希）。没设密码、读不到、格式不对都算不对。"""
    try:
        algo, n, r, p, salt, want = open(PASS_FILE).read().strip().split("$")
        if algo != "scrypt" or not pw:
            return False
        got = hashlib.scrypt(unicodedata.normalize("NFKC", pw).encode(), salt=base64.b64decode(salt), n=int(n), r=int(r), p=int(p), dklen=64, maxmem=128 * 1024 * 1024)
        return hmac.compare_digest(got, base64.b64decode(want))
    except Exception:                                   # noqa: BLE001
        return False


def set_password(pw: str):
    salt = secrets.token_bytes(16)
    h = hashlib.scrypt(unicodedata.normalize("NFKC", pw).encode(), salt=salt, n=2 ** 15, r=8, p=1, dklen=64, maxmem=128 * 1024 * 1024)
    with open(os.open(PASS_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.write(f"scrypt${2 ** 15}$8$1${base64.b64encode(salt).decode()}${base64.b64encode(h).decode()}")


def admin_session(req) -> bool:
    tok = req.cookies.get(COOKIE) or ""
    if len(tok) < 20:
        return False
    h, now = hashlib.sha256(tok.encode()).hexdigest(), int(time.time() * 1000)
    row = db.execute("select seen_ms from admin_sessions where token_hash=? and expires_ms>?", (h, now)).fetchone()
    if row and now - (row[0] or 0) > 300_000:
        try:
            db.execute("update admin_sessions set seen_ms=? where token_hash=?", (now, h))
            db.commit()
        except Exception:
            if db.in_transaction:
                db.rollback()
            raise
    return bool(row)


def session_cookie(req, token, max_age):
    secure = "; Secure" if req.headers.get("CF-Connecting-IP") or req.headers.get("X-Forwarded-Proto") == "https" else ""    # 从公网（https）来的才加；家里 Wi-Fi 直连是 http
    return f"{COOKIE}={token}; Path=/; HttpOnly; SameSite=Strict; Max-Age={max_age}{secure}"


async def admin_file(req: web.Request):
    name = {"/admin": "index.html", "/admin/": "index.html"}.get(req.path, req.path.rsplit("/", 1)[-1])
    try:
        body = open(os.path.join(ADMIN_DIR, name), "rb").read()
    except OSError:
        return web.Response(status=404, text="后台的网页文件不在")
    kind = "text/html" if name.endswith(".html") else "text/javascript" if name.endswith(".js") else "text/css"
    return web.Response(body=body, content_type=kind, charset="utf-8", headers=ADMIN_HEADERS)


VENDOR = re.compile(r"^[a-z0-9][a-z0-9.\-]*\.(js|txt|md)$")
async def admin_vendor(req: web.Request):
    """网页用到的第三方库（admin/vendor/，文件名里带版本号，所以可以让浏览器和 Cloudflare 缓存一周）。"""
    name = req.match_info["name"]
    if not VENDOR.match(name):
        return web.Response(status=404)
    try:
        body = open(os.path.join(ADMIN_DIR, "vendor", name), "rb").read()
    except OSError:
        return web.Response(status=404)
    kind = "text/javascript" if name.endswith(".js") else "text/plain"
    return web.Response(body=body, content_type=kind, charset="utf-8",
                        headers={"Cache-Control": "public, max-age=604800, immutable", "X-Content-Type-Options": "nosniff"})


async def admin_me(req: web.Request):
    return web.json_response({"authed": admin_session(req), "version": VERSION}, headers={"Cache-Control": "no-store"})


async def admin_login(req: web.Request):
    ip = client_ip(req)
    try:
        pw = str((await req.json()).get("password") or "")
    except (ValueError, AttributeError):
        pw = ""
    if not await asyncio.get_running_loop().run_in_executor(None, check_password, pw[:256]):
        note_fail(ip, "后台密码不对")
        return web.json_response({"error": "密码不对"}, status=401)
    FAILS.pop(ip, None)
    token, now = secrets.token_urlsafe(32), int(time.time() * 1000)
    db.execute("delete from admin_sessions where expires_ms<?", (now,))
    db.execute("insert into admin_sessions values(?,?,?,?,?,?)", (hashlib.sha256(token.encode()).hexdigest(), now, now, now + SESSION_DAYS * 86400_000,
                                                                (req.headers.get("User-Agent") or "")[:200], ip))
    db.commit()
    log("后台登录：", ip)
    return web.json_response({"ok": True}, headers={"Set-Cookie": session_cookie(req, token, SESSION_DAYS * 86400), "Cache-Control": "no-store"})


async def admin_logout(req: web.Request):
    tok = req.cookies.get(COOKIE) or ""
    db.execute("delete from admin_sessions where token_hash=?", (hashlib.sha256(tok.encode()).hexdigest(),))
    db.commit()
    return web.json_response({"ok": True}, headers={"Set-Cookie": session_cookie(req, "", 0)})


# ---------- 数据后台：标注、总览、导出 ----------
SOURCES = ("", "real", "media", "both")                # 这段人声是：没填 / 真人在说 / 视频或外放 / 都有
WEARS = ("", "outside", "inside", "pocket", "table", "off")   # 吊坠戴在：没填 / 衣服外 / 衣服里 / 口袋或包里 / 放桌上 / 没戴
LABEL_COLS = "id,a_ms,b_ms,scene,people,activity,source,note,created_ms,updated_ms,wear,env,private"
def label_out(r):
    return {"id": r[0], "a": r[1], "b": r[2], "scene": r[3] or "", "people": json.loads(r[4] or "[]"), "activity": r[5] or "", "source": r[6] or "",
            "note": r[7] or "", "created_ms": r[8], "updated_ms": r[9], "wear": r[10] or "", "env": json.loads(r[11] or "[]"), "private": bool(r[12])}


def vocab():
    """以前填过的场景 / 人 / 事 / 周围，按用得多少排，给后台做提示。"""
    out = {"scene": {}, "people": {}, "activity": {}, "env": {}}
    for scene, people, activity, env in db.execute("select scene,people,activity,env from labels").fetchall():
        for k, vals in (("scene", [scene]), ("people", json.loads(people or "[]")), ("activity", [activity]), ("env", json.loads(env or "[]"))):
            for v in vals:
                if v:
                    out[k][v] = out[k].get(v, 0) + 1
    return {k: sorted(v.items(), key=lambda t: -t[1]) for k, v in out.items()}


async def get_labels(req: web.Request):
    if "date" in req.query:
        try:
            a, b = day_bounds(req.query["date"])
        except ValueError:
            return web.json_response({"error": "date 要写成 YYYY-MM-DD"}, status=400)
        rows = db.execute(f"select {LABEL_COLS} from labels where b_ms>? and a_ms<? order by a_ms", (a, b)).fetchall()
    else:
        rows = db.execute(f"select {LABEL_COLS} from labels order by a_ms").fetchall()
    return web.json_response({"labels": [label_out(r) for r in rows], "vocab": vocab()}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def post_label(req: web.Request):
    """加一条标注，或者带 id 改一条：{"id"?, "a", "b", "scene", "people": [..], "activity", "source", "note", "wear", "env": [..], "private"}。"""
    try:
        o = await req.json()
        a, b = int(o["a"]), int(o["b"])
        text = lambda k, n: str(o.get(k) or "").strip()[:n]
        listed = lambda k: [str(x).strip()[:40] for x in (o.get(k) or []) if str(x).strip()][:12]
        if not (0 < a < b) or b - a > 86400_000 or text("source", 10) not in SOURCES or text("wear", 10) not in WEARS:
            raise ValueError
    except (KeyError, ValueError, TypeError, AttributeError):
        return web.json_response({"error": "格式不对"}, status=400)
    now = int(time.time() * 1000)
    vals = (a, b, text("scene", 60), json.dumps(listed("people"), ensure_ascii=False), text("activity", 120), text("source", 10), text("note", 1000),
            text("wear", 10), json.dumps(listed("env"), ensure_ascii=False), 1 if o.get("private") else 0)
    if o.get("id"):
        cur = db.execute("update labels set a_ms=?, b_ms=?, scene=?, people=?, activity=?, source=?, note=?, wear=?, env=?, private=?, updated_ms=? where id=?",
                         (*vals, now, int(o["id"])))
        if not cur.rowcount:
            db.rollback()
            return web.json_response({"error": "没有这条标注"}, status=404)
        lid = int(o["id"])
    else:
        lid = db.execute("insert into labels(a_ms,b_ms,scene,people,activity,source,note,wear,env,private,created_ms,updated_ms) values(?,?,?,?,?,?,?,?,?,?,?,?)",
                         (*vals, now, now)).lastrowid
    db.commit()
    return web.json_response({"ok": True, "label": label_out(db.execute(f"select {LABEL_COLS} from labels where id=?", (lid,)).fetchone())},
                             dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def delete_label(req: web.Request):
    try:
        cur = db.execute("delete from labels where id=?", (int(req.match_info["id"]),))
    except ValueError:
        return web.json_response({"error": "格式不对"}, status=400)
    db.commit()
    return web.json_response({"ok": True, "deleted": cur.rowcount})


async def get_overview(req: web.Request):
    """后台首页：最近 N 天每天录了多少、说了多少、各种声音多久、标了多少；再加占了多少地方、服务是不是都好着。"""
    n = max(1, min(366, int(req.query.get("days", 30)) if req.query.get("days", "30").isdigit() else 30))
    cut = int((datetime.datetime.combine(datetime.date.today(), datetime.time()) - datetime.timedelta(days=n - 1)).timestamp() * 1000)
    day = "date(%s/1000,'unixepoch','localtime')"
    days = {}
    def put(q, keys, args=(cut,)):
        for row in db.execute(q, args).fetchall():
            days.setdefault(row[0], {}).update({k: v for k, v in zip(keys, row[1:]) if v is not None})
    put(f"select {day % 'start_ms'}, count(*), sum(who='me'), sum(end_ms-start_ms), sum(pass=1), sum(conf<{CONF_HIDE}) from utt where start_ms>=? group by 1", ("sentences", "mine", "speech_ms", "drafts", "unclear"))
    put(f"select {day % 'start_ms'}, sum(end_ms-start_ms), sum(bytes), sum(lost) from chunks where start_ms>=? group by 1", ("recorded_ms", "audio_bytes", "lost"))
    put(f"select {day % 't_ms'}, count(*) from track where t_ms>=? group by 1", ("track",))
    put(f"select {day % 't_ms'}, count(*), round(avg(v)) from hr where kind='hr' and t_ms>=? group by 1", ("hr", "hr_avg"))
    put(f"select {day % 'a_ms'}, count(*), sum(b_ms-a_ms) from labels where a_ms>=? group by 1", ("labels", "labeled_ms"))
    for d, sp, mu, top, dbv, ms in db.execute(f"select {day % 'start_ms'}, speech, music, top, db, end_ms-start_ms from sound where start_ms>=?", (cut,)).fetchall():
        k = days.setdefault(d, {}).setdefault("sound_ms", {})
        kind = kind_of(sp, mu, top, dbv)
        k[kind] = k.get(kind, 0) + ms
    days = {d: v for d, v in days.items() if d}
    ing = get_ingest()
    q_days = ing.days_queue_summary(cut)
    for d, qv in q_days.items():
        days.setdefault(d, {}).update(qv)
    q_sum = ing.status_summary()
    ps = q_sum.get("phone_sync")
    phone_fresh = bool(ps and ps.get("freshness") == "fresh")
    for d, v in days.items():
        v.setdefault("pending_chunks", 0)
        v.setdefault("pending_ms", 0)
        v.setdefault("processing_chunks", 0)
        v.setdefault("buffered_chunks", 0)
        v.setdefault("failed_chunks", 0)
        v["mac_ready"] = (
            v["pending_chunks"] == 0
            and v["failed_chunks"] == 0
            and int(v.get("drafts") or 0) == 0
        )
        # P1-14: Distinguish mac_ready vs end-to-end review_ready (requires fresh phone_sync without pending overlap)
        day_a, day_b = day_bounds(d)
        ps_rec = (ps or {}).get("recording_state")
        phone_blocks_day = (
            not phone_fresh
            or ps_rec in ("initializing", "storage_error")
            or bool(ps and (ps.get("storage_error") or int(ps.get("failed_chunks") or 0) > 0))
        )
        if phone_fresh and ps and int(ps.get("pending_chunks") or 0) > 0:
            oldest_p = ps.get("oldest_pending_start_ms")
            if oldest_p is None or int(oldest_p) < day_b:
                phone_blocks_day = True
        v["review_ready"] = v["mac_ready"] and not phone_blocks_day
    keep = app_config().get("retain_days")
    kept = db.execute("select coalesce(sum(bytes),0) from chunks where start_ms>=?", (int((time.time() - keep * 86400) * 1000) if keep else 0,)).fetchone()[0]
    http_cli = req.app.get("http")
    if http_cli is None:
        asr_ok = False
    else:
        try:
            async with http_cli.get(f"{ASR}/health", timeout=aiohttp.ClientTimeout(total=2)) as r:
                asr_ok = r.status == 200
        except (aiohttp.ClientError, asyncio.TimeoutError):
            asr_ok = False
    if not asr_ok:
        q_sum["eta_min_low"] = None
        q_sum["eta_min_high"] = None
    disk = shutil.disk_usage(DATA)
    last = db.execute("select max(received_ms) from chunks").fetchone()[0]
    last_audio = db.execute("select max(end_ms) from chunks").fetchone()[0]
    last_rx_row = db.execute("select start_ms from chunks order by received_ms desc limit 1").fetchone()
    last_rx_audio_start = last_rx_row[0] if last_rx_row else None
    first = db.execute("select min(start_ms) from chunks").fetchone()[0]
    return web.json_response({
        "days": days, "today": datetime.date.today().isoformat(), "now_ms": int(time.time() * 1000),
        "total": {"sentences": db.execute("select count(*) from utt").fetchone()[0], "recorded_ms": db.execute("select coalesce(sum(end_ms-start_ms),0) from chunks").fetchone()[0],
                  "labels": db.execute("select count(*) from labels").fetchone()[0], "labeled_ms": db.execute("select coalesce(sum(b_ms-a_ms),0) from labels").fetchone()[0],
                  "track": db.execute("select count(*) from track").fetchone()[0], "hr": db.execute("select count(*) from hr").fetchone()[0], "first_ms": first},
        "status": {"version": VERSION, "last_received_ms": last, "last_audio_ms": last_audio, "last_received_audio_start_ms": last_rx_audio_start,
                   "asr_ok": asr_ok, "me": STATE["me"], "drafts": db.execute("select count(*) from utt where pass=1").fetchone()[0],
                   "skipped": STATS["skipped"], "uptime_s": int(time.time() - STATS["started"]), "retain_days": keep, "audio_bytes": kept,
                   "db_bytes": os.path.getsize(os.path.join(DATA, "yuyin.db")), "disk_free": disk.free, "devices": db.execute("select count(*) from devices where revoked=0").fetchone()[0],
                   **q_sum}},
        dumps=lambda o: json.dumps(o, ensure_ascii=False), headers={"Cache-Control": "no-store"})


async def get_export(req: web.Request):
    """把标注连同那段时间的数据一起导出来（给 AI 当例子、或者拿来对答案）：每条标注带上当时的句子、各种声音多久、去过哪、心率、走了多远。"""
    out = []
    for r in db.execute(f"select {LABEL_COLS} from labels order by a_ms").fetchall():
        lab = label_out(r)
        a, b = lab["a"], lab["b"]
        st = block_stats(a, b)
        lab["quality"] = {k: st[k] for k in ("n", "grades", "median", "causes", "checks", "verdict")}
        if lab["private"]:                              # 私密：只导出标注本身，不带当时说的话
            lab["data"] = {"lines": None, "sound_ms": st["sound_ms"]}
            out.append(lab)
            continue
        lines = [{"t": s, "end": e, "who": who, "text": text, "flags": flags or "", "draft": pas == 1, "conf": conf, "unclear": conf is not None and conf < CONF_HIDE}
                 for s, e, who, text, flags, pas, conf in db.execute("select start_ms,end_ms,who,text,flags,pass,conf from utt where start_ms>=? and start_ms<? order by start_ms,id", (a, b)).fetchall()]
        sound = {}
        for sp, mu, top, dbv, ms in db.execute("select speech,music,top,db,end_ms-start_ms from sound where start_ms>=? and start_ms<?", (a, b)).fetchall():
            k = kind_of(sp, mu, top, dbv)
            sound[k] = sound.get(k, 0) + ms
        pts = db.execute("select t_ms,lat,lon,name,hacc from track where t_ms>=? and t_ms<? order by t_ms", (a, b)).fetchall()
        good = [p for p in pts if p[4] is None or p[4] <= 65]
        places = []
        for p in pts:
            if p[3] and (not places or places[-1] != p[3]):
                places.append(p[3])
        if not places:                                  # 这段时间里没查到地名：用之前最近的那个
            before = db.execute("select name from track where t_ms<? and t_ms>=? and name is not null order by t_ms desc limit 1", (a, a - 6 * 3600_000)).fetchone()
            places = [before[0]] if before else []
        hrs = [v for (v,) in db.execute("select v from hr where kind='hr' and t_ms>=? and t_ms<?", (a, b)).fetchall()]
        lab["data"] = {"lines": lines, "sound_ms": sound, "places": places, "track_points": len(pts), "km": round(sum(km_between(p[1:3], q[1:3]) for p, q in zip(good, good[1:])), 2),
                       "hr": {"n": len(hrs), "avg": round(sum(hrs) / len(hrs)) if hrs else None, "min": round(min(hrs)) if hrs else None, "max": round(max(hrs)) if hrs else None}}
        out.append(lab)
    name = f"yuyin-labels-{datetime.date.today().isoformat()}.json"
    return web.Response(text=json.dumps({"exported_ms": int(time.time() * 1000), "tz": time.strftime("%z"), "labels": out}, ensure_ascii=False, indent=1),
                        content_type="application/json", charset="utf-8", headers={"Content-Disposition": f'attachment; filename="{name}"', "Cache-Control": "no-store"})


# ---------- 0.10：每句的声音本身怎么样 ----------
def frames_db(x, n=800):
    """每 50 毫秒一格的响度（dB）。"""
    k = len(x) // n
    return 10 * np.log10(np.mean(np.square(x[:k * n].reshape(k, n)), 1) + 1e-12) if k else np.zeros(0)


def voice_band(x):
    """只留人声最集中的 300–3400 Hz。"""
    X = np.fft.rfft(x)
    f = np.fft.rfftfreq(len(x), 1 / RATE)
    X[(f < 300) | (f > 3400)] = 0
    return np.fft.irfft(X, len(x))


def acoustic(dev, s, e):
    """一句话的声音：lvl 人声段多响（dB）；snr 比前后 15 秒里最安静的时候高多少；hf 3 kHz 以上比 300–3000 Hz 少多少（被捂住时很低）；
    lf 80 Hz 以下占全部能量多少（衣服摩擦、走动的闷响）。原始声音不在了回 None。"""
    x = clip(s, min(e, s + 30_000), dev).astype(np.float32) / 32768
    ctx = clip(s - 15_000, e + 15_000, dev).astype(np.float32) / 32768
    if len(x) < RATE // 4 or len(ctx) < RATE:
        return None
    fx, fc = frames_db(voice_band(x)), frames_db(voice_band(ctx))
    if not len(fx) or not len(fc):
        return None
    lvl, floor = float(np.percentile(fx, 85)), float(np.percentile(fc, 10))
    X = np.abs(np.fft.rfft(x)) ** 2
    f = np.fft.rfftfreq(len(x), 1 / RATE)
    mid = X[(f >= 300) & (f < 3000)].sum() + 1e-12
    hf = 10 * np.log10(X[f >= 3000].sum() / mid + 1e-12)
    lf = 10 * np.log10(X[f < 80].sum() / (X.sum() + 1e-12) + 1e-12)
    return round(lvl, 1), round(lvl - floor, 1), round(float(hf), 1), round(float(lf), 1)


async def featurizer(app):
    """后台慢慢给定稿的句子算声音特征（新的、整理后换了编号的都会被捡到）。"""
    while True:
        try:
            if get_ingest().runnable_pending_count() > 0:   # 仅在有可立即执行的转写任务时让路，不被退避设备饿死
                await asyncio.sleep(5)
                continue
            rows = db.execute("select id,device,start_ms,end_ms from utt where lvl is null and pass=2 order by start_ms desc limit 40").fetchall()
            for uid, dev, s, e in rows:
                f = acoustic(dev, s, e) or (-200, None, None, None)
                db.execute("update utt set lvl=?, snr=?, hf=?, lf=? where id=?", (*f, uid))
                db.commit()                             # 每次 await 前立刻提交，严禁跨协程持事务
                await asyncio.sleep(0)
            await asyncio.sleep(1 if rows else 30)
        except Exception as e:                          # noqa: BLE001
            db.rollback()
            log("算声音特征出错：", repr(e))
            await asyncio.sleep(60)


REF = {"at": 0.0}
def reference():
    """「你平时清楚的时候」是什么样：可信度很高的句子的中位数（不够 20 句时用 11-24 在家实测的值）。
    高频不从数据里取：可信度高的句子大多是你自己隔着衣服说的，本身高频就少，拿它当「正常」会看不出被捂住。用 11-24 吊坠敞开着、在家聊天时实测的 -20 dB。"""
    if time.time() - REF["at"] > 600:
        rows = db.execute("select lvl,snr from utt where conf>=0.85 and lvl>-150 and snr is not null").fetchall()
        med = lambda i, d: float(np.median([r[i] for r in rows])) if len(rows) >= 20 else d
        REF.update(lvl=med(0, -27.0), snr=med(1, 28.0), hf=-20.0, n=len(rows), at=time.time())
    return REF


def median_of(rows, i):
    v = [r[i] for r in rows if r[i] is not None and (i != 0 or r[i] > -150)]
    return round(float(np.median(v)), 1) if v else None


SING = ("sing", "choir", "rapping", "a capella", "humming", "mantra", "lullaby", "chant")
def block_stats(a, b):
    """一段时间里转写准不准、为什么。准不准先按可信度估（几个模型对不对得上），有你核对过的句子就用核对的结果。"""
    rows = db.execute("select lvl,snr,hf,lf,conf,end_ms-start_ms from utt where start_ms>=? and start_ms<?", (a, b)).fetchall()
    loud = [r for r in rows if r[1] is not None and r[1] >= 20]          # 人声明显盖过底噪的句子：只有它们的高频能说明有没有被捂住
    g = {"clear": 0, "low": 0, "unclear": 0, "pending": 0}
    for r in rows:
        g["pending" if r[4] is None else "clear" if r[4] >= CONF_OK else "low" if r[4] >= CONF_HIDE else "unclear"] += 1
    bad = [r for r in rows if r[4] is not None and r[4] < CONF_OK]
    med = {k: median_of(rows, i) for i, k in enumerate(("lvl", "snr", "hf", "lf"))}
    med_bad = {k: median_of(bad, i) for i, k in enumerate(("lvl", "snr", "hf", "lf"))}
    hf_loud = median_of(loud, 2) if len(loud) >= 3 else None
    sound, sing = {}, 0
    for sp, mu, top, dbv, ms in db.execute("select speech,music,top,db,end_ms-start_ms from sound where start_ms>=? and start_ms<?", (a, b)).fetchall():
        k = kind_of(sp, mu, top, dbv)
        sound[k] = sound.get(k, 0) + ms
        if k in ("music", "mixed") and any(w in (top or "").lower() for w in SING):
            sing += ms
    ref, n = reference(), len(rows)
    voiced = sound.get("speech", 0) + sound.get("mixed", 0) + sound.get("music", 0)
    look = med_bad if len(bad) >= 3 else med               # 看拿不准的句子；太少就看全部
    causes = []
    def add(key, title, detail, sev):
        causes.append({"key": key, "title": title, "detail": detail, "sev": round(sev, 2)})
    mus = sound.get("music", 0) + sound.get("mixed", 0)
    if voiced and mus >= 120_000 and mus / voiced >= 0.25:
        singing = sing >= 0.5 * mus
        add("music", "在唱歌或放歌" if singing else "背景有音乐", f"这段有 {round(sound.get('music', 0) / 60000)} 分钟是音乐、{round(sound.get('mixed', 0) / 60000)} 分钟是人声混着音乐。"
            "歌词、视频里的台词会被当成对话转出来。", mus / voiced)
    if look["lvl"] is not None and look["lvl"] <= ref["lvl"] - 12:
        add("far", "说话的人离得远，或者声音太轻", f"拿不准的句子里人声约 {look['lvl']:.0f} dB；你平时清楚的话约 {ref['lvl']:.0f} dB，差了 {ref['lvl'] - look['lvl']:.0f} dB。",
            (ref["lvl"] - look["lvl"]) / 20)
    judged = g["clear"] + g["low"] + g["unclear"]
    far = look["lvl"] is not None and look["lvl"] <= ref["lvl"] - 12
    if hf_loud is not None and hf_loud <= ref["hf"] - 12 and judged and (g["low"] + g["unclear"]) / judged >= 0.3:
        add("muffled", "高频偏少，吊坠可能被衣服盖住", f"连听得清的句子，3 kHz 以上也比 11-24 吊坠敞开时少 {ref['hf'] - hf_loud:.0f} dB，辅音会糊。"
            "这一条只是可能：在标注里填上「吊坠戴在哪」，分析页会直接比出戴在外面和里面差多少。", (ref["hf"] - hf_loud) / 30)
    if look["snr"] is not None and look["snr"] <= 12 and not far:
        add("noisy", "周围太吵", f"人声只比周围的底噪高 {look['snr']:.0f} dB（你平时清楚的时候约 {ref['snr']:.0f} dB）。", (ref["snr"] - look["snr"]) / 20)
    if look["lf"] is not None and look["lf"] >= -1.5:
        add("rumble", "有摩擦声或走动的闷响", "80 Hz 以下的声音占了大头，多半是衣服蹭到麦克风，或者在走路、坐车。", 0.4)
    if judged >= 5 and g["unclear"] / judged >= 0.3 and not causes:
        add("unknown", "声音本身不算差，原因不明", "可能是口音、专有名词、几个人抢着说。核对几句、写下哪里错了，能帮我找到原因。", 0.3)
    causes.sort(key=lambda c: -c["sev"])
    chk = checks_summary(a, b)
    if not n:
        verdict = "这段没有人声" if voiced < 30_000 else "有人声，但没有转出字"
    elif chk["n"] >= 3:
        verdict = f"你核对的 {chk['n']} 句里 {chk['ok']} 句全对" + (f"，改过的平均错 {chk['cer']:.0f}% 的字" if chk["cer"] is not None else "")
    elif judged and g["clear"] / judged >= 0.7:
        verdict = "大多听得清"
    elif judged and g["unclear"] / judged >= 0.4:
        verdict = "大多听不清"
    else:
        verdict = "一半一半"
    return {"n": n, "grades": g, "median": med, "median_unsure": med_bad, "hf_loud": hf_loud, "ref": {k: round(ref[k], 1) for k in ("lvl", "snr", "hf")},
            "sound_ms": sound, "sing_ms": sing, "causes": causes, "checks": chk, "verdict": verdict}


def edits(a, b):
    d = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        p, d[0] = d[0], i
        for j, cb in enumerate(b, 1):
            p, d[j] = d[j], min(d[j] + 1, d[j - 1] + 1, p + (ca != cb))
    return d[-1]


def check_out(r):
    """checks 的一行（device,start_ms,end_ms,orig,verdict,fixed,fixed_who,pick） → 给网页的样子，带字错率。"""
    dev, s, e, orig, verdict, fixed, who, pick = r
    cer = None
    if fixed:
        ref = bare(fixed)
        cer = round(edits(bare(orig), ref) / max(1, len(ref)) * 100, 1)
    elif verdict == "ok":
        cer = 0.0
    return {"verdict": verdict or "", "fixed": fixed or "", "fixed_who": who or "", "pick": pick or "", "orig": orig, "cer": cer}


def checks_summary(a, b):
    rows = [check_out(r) for r in db.execute("select device,start_ms,end_ms,orig,verdict,fixed,fixed_who,pick from checks where start_ms>=? and start_ms<?", (a, b)).fetchall()]
    rows = [r for r in rows if r["verdict"] or r["fixed"]]
    cers = [r["cer"] for r in rows if r["cer"] is not None]
    return {"n": len(rows), "ok": sum(1 for r in rows if r["cer"] == 0), "bad": sum(1 for r in rows if r["cer"] != 0),
            "cer": round(sum(cers) / len(cers), 1) if cers else None}


def samples(a, b, k=8):
    """抽几句给你核对：按可信度从低到高均匀地抽（听得清的、拿不准的、听不清的都有），再按时间排。"""
    rows = db.execute("""select id,device,start_ms,end_ms,text,who,conf,alt2,lvl,snr,hf from utt where start_ms>=? and start_ms<? and end_ms-start_ms>=1200
                         order by coalesce(conf, 0.6), start_ms""", (a, b)).fetchall()
    rows = [r for r in rows if not is_filler(r[4])]
    if len(rows) > k:
        rows = [rows[round(i * (len(rows) - 1) / (k - 1))] for i in range(k)]
    out = []
    for uid, dev, s, e, text, who, conf, alt2, lvl, snr, hf in sorted(rows, key=lambda r: r[2]):
        c = db.execute("select device,start_ms,end_ms,orig,verdict,fixed,fixed_who,pick from checks where device=? and start_ms=?", (dev, s)).fetchone()
        v = dict(db.execute("select method,text from variants where device=? and start_ms=? and end_ms=?", (dev, s, e)).fetchall())
        if alt2 and "firered" not in v:
            v["firered"] = alt2
        out.append({"id": uid, "t": s, "dur": e - s, "text": text, "who": who, "conf": conf, "lvl": lvl if (lvl or 0) > -150 else None, "snr": snr, "hf": hf,
                    "check": check_out(c) if c else None, "variants": v})
    return out


async def get_block(req: web.Request):
    """一段时间（通常是一条标注）：转写准不准、为什么、抽几句给你核对。"""
    try:
        a, b = int(req.query["a"]), int(req.query["b"])
    except (KeyError, ValueError):
        return web.json_response({"error": "要 a 和 b（毫秒）"}, status=400)
    return web.json_response({**block_stats(a, b), "samples": samples(a, b)}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def post_check(req: web.Request):
    """核对一句：{"id", "verdict": "ok"|"bad"|"", "fixed": 对的字, "fixed_who": "me"|"other"|"", "pick": "qwen"|"firered"|"denoise"|"none"|""}，只改给了的那几项；
    {"id", "clear": true} 删掉这句的核对。按「设备 + 开始时间」存，句子重转、换了编号也还在。"""
    try:
        o = await req.json()
        row = db.execute("select device,start_ms,end_ms,text from utt where id=?", (int(o["id"]),)).fetchone()
    except (KeyError, ValueError, TypeError, AttributeError):
        return web.json_response({"error": "格式不对"}, status=400)
    if not row:
        return web.json_response({"error": "没有这句（可能刚被重新整理过，刷新一下）"}, status=404)
    dev, s, e, text = row
    if o.get("clear"):
        db.execute("delete from checks where device=? and start_ms=?", (dev, s))
        db.commit()
        return web.json_response({"ok": True, "check": None})
    allowed = {"verdict": ("", "ok", "bad"), "fixed_who": ("", "me", "other"), "pick": ("", "qwen", "firered", "denoise", "none")}
    for k, ok in allowed.items():
        if k in o and str(o[k] or "") not in ok:
            return web.json_response({"error": f"{k} 不对"}, status=400)
    now = int(time.time() * 1000)
    db.execute("insert or ignore into checks values(?,?,?,?,?,?,?,?,?,?)", (dev, s, e, text, "", "", "", "", now, now))
    for k in ("verdict", "fixed", "fixed_who", "pick"):
        if k in o:
            db.execute(f"update checks set {k}=?, updated_ms=? where device=? and start_ms=?", (str(o[k] or "").strip()[:500], now, dev, s))
    db.commit()
    c = db.execute("select device,start_ms,end_ms,orig,verdict,fixed,fixed_who,pick from checks where device=? and start_ms=?", (dev, s)).fetchone()
    return web.json_response({"ok": True, "check": check_out(c)}, dumps=lambda x: json.dumps(x, ensure_ascii=False))


async def post_lab(req: web.Request):
    """同一句换别的办法再听：firered（第二个模型）、denoise（先降噪再用现在的模型）。算过的存着，不重算。"""
    try:
        o = await req.json()
        row = db.execute("select device,start_ms,end_ms,text,alt2 from utt where id=?", (int(o["id"]),)).fetchone()
    except (KeyError, ValueError, TypeError, AttributeError):
        return web.json_response({"error": "格式不对"}, status=400)
    if not row:
        return web.json_response({"error": "没有这句"}, status=404)
    dev, s, e, text, alt2 = row
    have = dict(db.execute("select method,text from variants where device=? and start_ms=? and end_ms=?", (dev, s, e)).fetchall())
    pcm = clip(s - 100, min(e + 100, s + 40_000), dev)
    if len(pcm) < RATE // 3:
        return web.json_response({"error": "这句的原始声音不在了"}, status=404)
    now, http = int(time.time() * 1000), req.app["http"]
    if "firered" not in have:
        t0 = time.time()
        t = alt2 if alt2 is not None else await second_opinion(http, pcm)
        if t is not None:
            have["firered"] = t
            db.execute("insert or replace into variants values(?,?,?,?,?,?,?)", (dev, s, e, "firered", t, int((time.time() - t0) * 1000), now))
            db.commit()                                 # await 下一个 120s 请求前必须先提交，禁止持事务跨 await
    if "denoise" not in have:
        t0 = time.time()
        try:
            async with http.post(f"{ASR}/v1/transcribe?sr={RATE}&engine=accurate&trust=1&denoise=1", data=pcm.astype(np.int16).tobytes(),
                                 headers={"Content-Type": "application/octet-stream"}, timeout=aiohttp.ClientTimeout(total=120)) as r:
                if r.status == 200:
                    have["denoise"] = (await r.json()).get("text", "")
                    db.execute("insert or replace into variants values(?,?,?,?,?,?,?)", (dev, s, e, "denoise", have["denoise"], int((time.time() - t0) * 1000), now))
                    db.commit()
        except (aiohttp.ClientError, asyncio.TimeoutError, ValueError):
            pass
    return web.json_response({"ok": True, "qwen": text, **have}, dumps=lambda x: json.dumps(x, ensure_ascii=False))


async def post_teach(req: web.Request):
    """用你核对时确认「是我」的句子补教声音（追加，不覆盖原来的）。"""
    rows = db.execute("select device,start_ms,end_ms from checks where fixed_who='me' order by start_ms").fetchall()
    parts = [clip(s, e, dev) for dev, s, e in rows]
    pcm = np.concatenate([p for p in parts if len(p)]) if parts else np.zeros(0, np.int16)
    if len(pcm) < RATE * 10:
        return web.json_response({"error": f"确认是你的句子一共只有 {len(pcm) / RATE:.0f} 秒，至少要 10 秒"}, status=400)
    async with req.app["http"].post(f"{ASR}/v1/speakers/{ME}?sr={RATE}", data=pcm[:RATE * 120].tobytes(), headers={"Content-Type": "application/octet-stream"}) as r:
        out = await r.json()
        if r.status != 200:
            return web.json_response(out, status=r.status, dumps=lambda x: json.dumps(x, ensure_ascii=False))
    STATE["me"] = True
    req.app["tasks"].add(t := asyncio.create_task(relabel(req.app, 0, int(time.time() * 1000))))
    t.add_done_callback(req.app["tasks"].discard)
    log(f"用核对过的 {len(rows)} 句补教了声音：{len(pcm) / RATE:.0f} 秒")
    return web.json_response({**out, "sentences": len(rows), "seconds": round(len(pcm) / RATE, 1)}, dumps=lambda x: json.dumps(x, ensure_ascii=False))


# ---------- 0.10：机器先猜一遍这天在干什么（你点一下就能采用；也用来算「机器猜得准不准」） ----------
def place_names(a, b):
    """这段时间里出现过的地名（按出现多少排）。"""
    c = {}
    for (n,) in db.execute("select name from track where t_ms>=? and t_ms<? and name is not null", (a, b)).fetchall():
        c[n] = c.get(n, 0) + 1
    return sorted(c, key=lambda k: -c[k])


LEARN = {"at": 0.0}
def learned():
    """从你的标注里学：在哪个地方你一般标成什么场景；另外猜出哪里是家（夜里最常在）、哪里是上班的地方（工作日白天最常在）。"""
    if time.time() - LEARN["at"] < 120:
        return LEARN
    place = {}
    for a, b, scene in db.execute("select a_ms,b_ms,scene from labels where scene!=''").fetchall():
        for n in place_names(a, b)[:2]:
            place.setdefault(n, {}).setdefault(scene, 0)
            place[n][scene] += b - a
    night, work = {}, {}
    cut = int((time.time() - 14 * 86400) * 1000)
    pts = db.execute("select t_ms,lat,lon,name,hacc from track where t_ms>=? and (hacc is null or hacc<=100) order by t_ms", (cut,)).fetchall()
    for s in stays_of(pts, cut, int(time.time() * 1000)):
        if not s["name"]:
            continue
        t = s["a"]
        while t < s["b"]:
            d = datetime.datetime.fromtimestamp(t / 1000)
            step = min(s["b"], t + 600_000) - t
            if d.hour < 6:
                night[s["name"]] = night.get(s["name"], 0) + step
            elif 10 <= d.hour < 18 and d.weekday() < 5:
                work[s["name"]] = work.get(s["name"], 0) + step
            t += 600_000
    home = max(night, key=night.get) if night else None
    office = max(work, key=work.get) if work else None
    LEARN.update(place={n: max(v, key=v.get) for n, v in place.items()}, home=home, office=office if office != home else None, at=time.time())
    return LEARN


def suggest(date):
    a, b = day_bounds(date)
    L = learned()
    pts = db.execute("select t_ms,lat,lon,name,hacc from track where t_ms>=? and t_ms<? and (hacc is null or hacc<=100) order by t_ms", (a - 6 * 3600_000, b)).fetchall()
    stays, out = stays_of(pts, a, b), []
    for s in stays:
        name = s["name"]
        scene, why = L["place"].get(name), None
        if scene:
            why = f"你以前在「{name}」标过「{scene}」"
        elif name and name == L["home"]:
            scene, why = "在家", f"夜里你最常在「{name}」"
        elif name and name == L["office"]:
            scene, why = "办公室", f"工作日白天你最常在「{name}」"
        out.append({"a": s["a"], "b": s["b"], "scene": scene, "place": name, "why": why or f"在「{name or '某处'}」待了 {round((s['b'] - s['a']) / 60000)} 分钟"})
    for p, q in zip(stays, stays[1:]):                  # 两次停留之间：在路上
        if q["a"] - p["b"] >= 180_000 and km_between((p["lat"], p["lon"]), (q["lat"], q["lon"])) >= 0.3:
            out.append({"a": p["b"], "b": q["a"], "scene": "路上", "place": None, "why": f"从「{p['name'] or '某处'}」到「{q['name'] or '某处'}」"})
    acts, _ = acts_of(a, b)
    for x in acts:                                      # 长时间的音乐 / 视频：猜「在干什么」
        if x["b"] - x["a"] >= 600_000 and x["kind"] in ("music", "mixed"):
            out.append({"a": x["a"], "b": x["b"], "activity": "听音乐" if x["kind"] == "music" else "看视频", "why": "这段一直是" + ("音乐" if x["kind"] == "music" else "人声混着音乐")})
    return sorted(out, key=lambda x: x["a"])


async def get_suggest(req: web.Request):
    try:
        return web.json_response({"suggestions": suggest(req.query.get("date") or datetime.date.today().isoformat())}, dumps=lambda o: json.dumps(o, ensure_ascii=False))
    except ValueError:
        return web.json_response({"error": "date 要写成 YYYY-MM-DD"}, status=400)


async def get_scenes(req: web.Request):
    """按场景（还有戴在哪、周围有什么）汇总：标了多久、转写准不准、主要原因；机器猜场景猜得准不准；换办法有没有用。"""
    groups = {"scene": {}, "wear": {}, "env": {}}
    cache_sug, agree = {}, {"same": 0, "diff": 0, "none": 0}
    for r in db.execute(f"select {LABEL_COLS} from labels order by a_ms").fetchall():
        lab = label_out(r)
        a, b = lab["a"], lab["b"]
        st = block_stats(a, b)
        for key, vals in (("scene", [lab["scene"] or "（没写场景）"]), ("wear", [lab["wear"] or ""]), ("env", lab["env"] or [])):
            for v in vals:
                g = groups[key].setdefault(v, {"ms": 0, "labels": 0, "n": 0, "clear": 0, "low": 0, "unclear": 0, "chk_n": 0, "chk_ok": 0, "cers": [], "causes": {}})
                g["ms"] += b - a; g["labels"] += 1; g["n"] += st["n"]
                for k in ("clear", "low", "unclear"):
                    g[k] += st["grades"][k]
                g["chk_n"] += st["checks"]["n"]; g["chk_ok"] += st["checks"]["ok"]
                if st["checks"]["cer"] is not None:
                    g["cers"].append((st["checks"]["cer"], st["checks"]["n"]))
                for c in st["causes"]:
                    g["causes"][c["title"]] = g["causes"].get(c["title"], 0) + (b - a)
        if lab["scene"]:                                # 机器猜的场景和你标的一不一样（按时间算）
            day = datetime.datetime.fromtimestamp(a / 1000).date().isoformat()
            if day not in cache_sug:
                cache_sug[day] = [x for x in suggest(day) if x.get("scene")]
            covered = 0
            for x in cache_sug[day]:
                o = min(b, x["b"]) - max(a, x["a"])
                if o > 0:
                    covered += o
                    agree["same" if x["scene"] == lab["scene"] else "diff"] += o
            agree["none"] += max(0, (b - a) - covered)
    def finish(g):
        judged = g["clear"] + g["low"] + g["unclear"]
        cer_n = sum(n for _, n in g["cers"])
        return {"ms": g["ms"], "labels": g["labels"], "n": g["n"], "clear": round(g["clear"] / judged * 100) if judged else None,
                "unclear": round(g["unclear"] / judged * 100) if judged else None, "chk_n": g["chk_n"], "chk_ok": g["chk_ok"],
                "cer": round(sum(c * n for c, n in g["cers"]) / cer_n, 1) if cer_n else None,
                "causes": [k for k, _ in sorted(g["causes"].items(), key=lambda t: -t[1])][:3]}
    picks = dict(db.execute("select pick, count(*) from checks where pick!='' group by pick").fetchall())
    me = db.execute("select count(*), coalesce(sum(end_ms-start_ms),0) from checks where fixed_who='me'").fetchone()
    voice = None
    try:
        async with req.app["http"].get(f"{ASR}/v1/speakers", timeout=aiohttp.ClientTimeout(total=3)) as r:
            voice = next((x["seconds"] for x in (await r.json()).get("speakers", []) if x["name"] == ME), None)
    except (aiohttp.ClientError, asyncio.TimeoutError, ValueError, KeyError):
        pass
    rec = db.execute("select coalesce(sum(end_ms-start_ms),0) from chunks").fetchone()[0]
    lab_ms = db.execute("select coalesce(sum(b_ms-a_ms),0) from labels").fetchone()[0]
    return web.json_response({"groups": {k: {name: finish(g) for name, g in v.items()} for k, v in groups.items()}, "agree": agree, "picks": picks,
                              "me_checked": {"n": me[0], "seconds": round(me[1] / 1000)}, "voice_seconds": voice, "recorded_ms": rec, "labeled_ms": lab_ms,
                              "checks": db.execute("select count(*) from checks where verdict!='' or fixed!=''").fetchone()[0], "ref": {k: round(reference()[k], 1) for k in ("lvl", "snr", "hf")},
                              "features": db.execute("select count(*), sum(lvl is null) from utt where pass=2").fetchone()}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


# ---------- 0.11：把一天切成场景（App 的时间轴、阅读、总结都按它分），每个场景让 AI 总结一遍 ----------
SCENE_JOIN_MS = 10 * 60_000        # 落在场景外面的对话：离最近的场景不到 10 分钟就并进去
SCENE_TALK_GAP = 20 * 60_000       # 场景外面、互相隔 20 分钟以上的对话，各算一个场景
# AI 分析（可选）。YUYIN_LLM_PROVIDER：
#   anthropic   Claude API：ANTHROPIC_API_KEY（pip install anthropic），模型 YUYIN_LLM_MODEL（默认 claude-opus-5-5）
#   claude-cli  本机已登录的 Claude Code（`claude -p`），适合有订阅的人；令牌可选 CLAUDE_CODE_OAUTH_TOKEN
#   openai      任何 OpenAI 兼容接口：YUYIN_LLM_URL（…/v1/chat/completions）+ YUYIN_LLM_KEY + YUYIN_LLM_MODEL（OpenAI、DeepSeek、本机 Ollama 都行）
#   none        不用 AI：只转写，不写判断、灵感、洞察（默认：什么都没配时）
LLM_PROVIDER = os.environ.get("YUYIN_LLM_PROVIDER", "").strip().lower() or ("anthropic" if os.environ.get("ANTHROPIC_API_KEY") else "none")
LLM_URL = os.environ.get("YUYIN_LLM_URL", "http://127.0.0.1:11434/v1/chat/completions")
CLAUDE_BIN = os.environ.get("YUYIN_CLAUDE_BIN") or shutil.which("claude") or os.path.expanduser("~/.local/bin/claude")
CLAUDE_MAX = int(os.environ.get("YUYIN_LLM_CONCURRENCY", "2"))      # 同时最多问几个
CLAUDE_SEM = None
LLM_MODEL = os.environ.get("YUYIN_LLM_MODEL") or {"anthropic": "claude-opus-5-5", "claude-cli": "sonnet", "openai": "llama3.1"}.get(LLM_PROVIDER, "")
LANG_RULE = ("\n\nWrite every human-readable text value in natural, concise English (keep the JSON keys exactly as specified). "
             "Where the instructions above say 简体中文 or give Chinese examples, write English instead.") if LANG == "en" else ""
SUM_BUSY = {}                      # 日期 → 正在写总结的任务
_ANTHROPIC = None


async def claude_cli_chat(system, user, timeout=300):
    """本机的 Claude Code（`claude -p`）问一次，回正文。提示从 stdin 进；令牌（有的话）只放进子进程的环境。"""
    global CLAUDE_SEM
    if CLAUDE_SEM is None:
        CLAUDE_SEM = asyncio.Semaphore(CLAUDE_MAX)
    env = {"PATH": f"{os.path.dirname(CLAUDE_BIN)}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "HOME": os.path.expanduser("~"),
           "LANG": "en_US.UTF-8", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"}
    if os.environ.get("CLAUDE_CODE_OAUTH_TOKEN"):
        env["CLAUDE_CODE_OAUTH_TOKEN"] = os.environ["CLAUDE_CODE_OAUTH_TOKEN"]
    args = [CLAUDE_BIN, "-p", "--safe-mode", "--setting-sources", "", "--strict-mcp-config", "--tools", "", "--no-session-persistence",
            "--output-format", "json", "--model", LLM_MODEL, "--system-prompt", system]
    async with CLAUDE_SEM:
        proc = await asyncio.create_subprocess_exec(*args, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                                                    stderr=asyncio.subprocess.PIPE, cwd="/tmp", env=env)
        try:
            out, err = await asyncio.wait_for(proc.communicate(user.encode()), timeout)
        except (asyncio.TimeoutError, asyncio.CancelledError):
            proc.kill()
            await proc.wait()
            raise
    try:
        o = json.loads(out)
    except ValueError:
        raise RuntimeError(f"claude exit {proc.returncode}: {(err or out).decode(errors='replace')[-200:]}") from None
    if o.get("is_error"):
        raise RuntimeError(f"claude error: {str(o.get('result'))[:200]}")
    return o.get("result") or ""


async def anthropic_chat(system, user, max_tokens, timeout):
    """Claude API（官方 SDK）。拒答时服务端自动换模型再试（fallbacks: default）。"""
    global _ANTHROPIC, CLAUDE_SEM
    import anthropic                                    # 只有用这个时才要装
    if _ANTHROPIC is None:
        _ANTHROPIC = anthropic.AsyncAnthropic()        # 读 ANTHROPIC_API_KEY
    if CLAUDE_SEM is None:
        CLAUDE_SEM = asyncio.Semaphore(CLAUDE_MAX)
    async with CLAUDE_SEM:
        r = await _ANTHROPIC.beta.messages.create(model=LLM_MODEL, max_tokens=max(max_tokens, 8000), system=system, timeout=timeout,
                                                  messages=[{"role": "user", "content": user}],
                                                  betas=["server-side-fallback-2026-07-01"], fallbacks="default")
    if r.stop_reason == "refusal":
        raise RuntimeError("Claude declined this request")
    return "".join(b.text for b in r.content if b.type == "text")


def llm_key():
    """有没有可用的 AI（名字沿用：以前是「有没有钥匙」）。"""
    if LLM_PROVIDER == "anthropic":
        return os.environ.get("ANTHROPIC_API_KEY") or None
    if LLM_PROVIDER == "claude-cli":
        return CLAUDE_BIN if os.path.exists(CLAUDE_BIN) else None
    if LLM_PROVIDER == "openai":
        return os.environ.get("YUYIN_LLM_KEY") or "local"
    return None


def scenes_of(date, segs=None):
    """一天的场景：先用你在后台标的；没标的地方用机器猜的（停留的地方 / 路上）；两样都没盖到的对话，自己成一个场景。
    回按时间排好、互不重叠的 [{a, b, scene, place, source: label|guess|talk, private}]。"""
    a, b = day_bounds(date)
    now = int(time.time() * 1000)
    out = []
    for r in db.execute(f"select {LABEL_COLS} from labels where b_ms>? and a_ms<? order by a_ms", (a, b)).fetchall():
        lab = label_out(r)
        if lab["scene"] or lab["activity"]:
            out.append({"a": max(a, lab["a"]), "b": min(b, lab["b"]), "scene": lab["scene"] or lab["activity"], "place": (place_names(lab["a"], lab["b"]) or [None])[0],
                        "source": "label", "private": lab["private"], "people": lab["people"], "filled": lab["note"] == "app 补"})
    def free(x, y):                                     # [x, y) 里还没被已有场景盖住的几段
        cut = [(x, y)]
        for s in out:
            nxt = []
            for p, q in cut:
                if s["b"] <= p or s["a"] >= q:
                    nxt.append((p, q))
                else:
                    if s["a"] > p: nxt.append((p, s["a"]))
                    if s["b"] < q: nxt.append((s["b"], q))
            cut = nxt
        return [(p, q) for p, q in cut if q - p >= 60_000]
    for g in suggest(date):
        if not (g.get("scene") or g.get("place")):
            continue                                    # 只猜了「在干什么」（听音乐）的不切场景
        for p, q in free(g["a"], min(g["b"], now)):
            out.append({"a": p, "b": q, "scene": g.get("scene") or "", "place": g.get("place"), "source": "guess", "private": False, "people": []})
        out.sort(key=lambda s: s["a"])
    runs = motion_runs(a, b)
    trips, cur = [], None                               # 0.12：轨迹没抓到的路上，靠移动方式补（连着动满 5 分钟；中间停不到 3 分钟算同一趟）
    for r in runs:
        if r["kind"] in MOVING:
            if cur and r["a"] - cur[1] <= 180_000:
                cur[1] = r["b"]
            else:
                cur = [r["a"], r["b"]]; trips.append(cur)
    rides, cur = [], None                               # 连续坐车 / 骑车（中间停不到 3 分钟算同一段，比如等红灯）
    for r in runs:
        if r["kind"] in ("automotive", "cycling"):
            if cur and r["a"] - cur[1] <= 180_000:
                cur[1] = r["b"]
            else:
                cur = [r["a"], r["b"]]; rides.append(cur)
    for x, y in rides:
        if y - x < 300_000:
            continue
        # 坐车、骑车不会发生在停留的地方里：满 5 分钟就从机器猜的场景里切出来（你标的不动）；走路不切，商场、公司里也会走
        cut = []
        for g in out:
            if g["source"] == "label" or g["b"] <= x or g["a"] >= y:
                cut.append(g); continue
            if g["a"] < x: cut.append({**g, "b": x})
            if g["b"] > y: cut.append({**g, "a": y})
        out[:] = [g for g in cut if g["b"] - g["a"] >= 60_000]
    for x, y in trips:
        if y - x < 300_000:
            continue
        for p, q in free(x, y):
            if q - p >= 180_000:
                out.append({"a": p, "b": q, "scene": "路上", "place": None, "source": "guess", "private": False, "people": []})
    for h in health_scenes(a, b):                       # 0.14：手表记的睡觉、锻炼：从机器猜的场景里切出来，自己成一段（你标的不动）
        x, y = max(a, h["a"]), min(b, h["b"], now)
        if y - x < 5 * 60_000:
            continue
        cut = []
        for g in out:
            if g["source"] == "label" or g["b"] <= x or g["a"] >= y:
                cut.append(g); continue
            if g["a"] < x: cut.append({**g, "b": x})
            if g["b"] > y: cut.append({**g, "a": y})
        out[:] = [g for g in cut if g["b"] - g["a"] >= 60_000]
        for p, q in free(x, y):
            out.append({"a": p, "b": q, "scene": h["scene"], "place": None, "source": "health", "private": False, "people": [], "health": h["kind"],
                        "guess": bool(h.get("guess")), "guess_why": h.get("why")})
    out.sort(key=lambda s: s["a"])
    if segs is None:
        segs = []
        for s, e in db.execute("select start_ms,end_ms from utt where start_ms>=? and start_ms<? order by start_ms", (a, b)).fetchall():
            if not segs or s - segs[-1][1] > SEG_GAP_MS:
                segs.append([s, e])
            segs[-1][1] = max(segs[-1][1], e)
    out.sort(key=lambda s: s["a"])
    for s, e in segs:                                   # 每段对话都要落在某个场景里
        if any(x["a"] <= s < x["b"] or x["a"] < e <= x["b"] for x in out):
            for x in out:                               # 跨出场景边界的一点点：把场景拉长盖住
                if x["a"] <= s < x["b"] and e > x["b"]:
                    nxt = next((y for y in out if y["a"] >= x["b"] and y is not x), None)
                    x["b"] = min(e, nxt["a"]) if nxt else e
            continue
        near = min(out, key=lambda x: min(abs(s - x["b"]), abs(x["a"] - e)), default=None)
        if near and min(abs(s - near["b"]), abs(near["a"] - e)) <= SCENE_JOIN_MS:
            near["a"], near["b"] = min(near["a"], s), max(near["b"], e)
            continue
        talk = next((x for x in out if x["source"] == "talk" and s - x["b"] <= SCENE_TALK_GAP and s >= x["b"]), None)
        if talk:
            talk["b"] = e
        else:
            out.append({"a": s, "b": e, "scene": "", "place": (place_names(s - 600_000, e) or [None])[0], "source": "talk", "private": False, "people": []})
        out.sort(key=lambda x: x["a"])
    i = 0
    while i < len(out) - 1:                             # 前后两个是同一个地方、同一个场景，中间又没隔多久：并成一个
        p, q = out[i], out[i + 1]
        if p["source"] == q["source"] != "label" and p["scene"] == q["scene"] and p["place"] == q["place"] and q["a"] - p["b"] <= SCENE_JOIN_MS:
            p["b"] = max(p["b"], q["b"]); del out[i + 1]
        else:
            if q["a"] < p["b"]:
                q["a"] = p["b"]
            i += 1
    out = [x for x in out if x["b"] > x["a"]]
    for x in out:                                       # 路上：主要是走路还是坐车
        if x["scene"] == "路上":
            x["mode"] = motion_mode(runs, x["a"], x["b"])
    return out


def scene_lines(s):
    return db.execute("select id,start_ms,end_ms,text,who,spk,conf from utt where start_ms>=? and start_ms<? order by start_ms, id", (s["a"], s["b"])).fetchall()


def scene_sig(rows):
    return hashlib.sha1("|".join(f"{r[0]}:{r[3]}:{r[4]}" for r in rows if r[6] is None or r[6] >= CONF_HIDE).encode()).hexdigest()[:16]


def scene_title(s):
    if s["scene"] == "路上" and s.get("mode"):
        return "路上 · " + MOVING[s["mode"]]
    return s["scene"] or s["place"] or "对话"


SUM_SYSTEM = """你在帮用户回顾他的一天。下面是他戴的录音吊坠在某一个场景里录到、再由语音识别转出来的文字。
注意：
- 识别有错字、断句乱，有些话可能是旁边视频或别人的声音，不要逐句复述，要读懂大意。
- 「我」是用户本人，「别人」「人1」「人2」是其他人；没标的不知道是谁。
- 场景写「驾乘」表示在车里，可能是他开车，也可能是坐车；文字里看不出来就不要断定是哪种。
- 只写文字里真有的内容，不编造；内容太少或只是零碎几句、看不出在干什么，就如实说「只录到零碎几句」。
- 用简体中文，口语、具体，不要套话，不用 Markdown。称呼用户为「你」，不要写「用户」。
只回一个 JSON：{"title": "一句话说这段在干什么，12 个字以内", "gist": "两三句话的总结", "points": ["要点，最多 4 条，每条 25 字以内"], "todos": ["文字里明确提到要做的事，没有就空数组"]}"""


async def summarize_scene(http, date, s, rows):
    who = {"me": "我", "other": "别人"}
    lines = []
    for _id, st, _e, text, w, spk, conf in rows:
        if conf is not None and conf < CONF_HIDE:
            continue
        name = who.get(w) or (f"人{spk + 1}" if isinstance(spk, int) else "")
        lines.append(f"{clock_of(st)} {name + '：' if name else ''}{text}")
    body = "\n".join(lines)
    if len(body) > 60_000:                              # 很长的场景：只留头尾，中间说明省略了多少
        body = body[:30_000] + f"\n……（中间省略 {len(body) - 60_000} 字）……\n" + body[-30_000:]
    head = f"场景：{scene_title(s)}" + (f"（地点：{s['place']}）" if s.get("place") and s["place"] != scene_title(s) else "") + f"\n时间：{clock_of(s['a'])}–{clock_of(s['b'])}\n"
    if s.get("people"):
        head += "在场的人：" + "、".join(s["people"]) + "\n"
    out = await llm_json(http, SUM_SYSTEM, head + "\n" + body, 8000, timeout=240)
    return {"title": str(out.get("title") or "")[:24], "gist": str(out.get("gist") or ""),
            "points": [str(x) for x in (out.get("points") or [])][:4], "todos": [str(x) for x in (out.get("todos") or [])][:5]}


def clock_of(ms):
    return datetime.datetime.fromtimestamp(ms / 1000).strftime("%H:%M")


def sum_rows(date):
    return {r[0]: {"b": r[1], "sig": r[2], "body": json.loads(r[3]), "model": r[4], "at": r[5]}
            for r in db.execute("select a_ms,b_ms,sig,body,model,created_ms from scene_sum where day=?", (date,)).fetchall()}


def scene_plan(date):
    """每个场景：句子、指纹、缓存的总结、要不要（重新）写。"""
    now = int(time.time() * 1000)
    cache, plan = sum_rows(date), []
    for s in scenes_of(date):
        rows = scene_lines(s)
        clear = [r for r in rows if r[6] is None or r[6] >= CONF_HIDE]
        chars = sum(len(r[3]) for r in clear)
        sig = scene_sig(rows)
        c = cache.get(s["a"])
        live = s["b"] > now - FINAL_AFTER_MS            # 场景还在进行（最后几分钟还有话）
        if s["private"]:
            state = "private"
        elif len(clear) < 3 or chars < 30:
            state = "few"
        elif c and (c["sig"] == sig or (live and now - c["at"] < 15 * 60_000)):
            state = "ok" if c["sig"] == sig else "stale"
        else:
            state = "todo"
        plan.append({"s": s, "rows": rows, "clear": len(clear), "chars": chars, "sig": sig, "cache": c, "state": state})
    return plan


async def write_summaries(app, date):
    try:
        plan = [p for p in scene_plan(date) if p["state"] == "todo"]
        sem = asyncio.Semaphore(3)
        async def one(p):
            async with sem:
                try:
                    body = await summarize_scene(app["http"], date, p["s"], p["rows"])
                except Exception as e:                  # noqa: BLE001  一个场景失败不影响别的
                    log(f"总结 {date} {clock_of(p['s']['a'])} 没写成：{e}")
                    return
                db.execute("insert or replace into scene_sum values(?,?,?,?,?,?,?)", (date, p["s"]["a"], p["s"]["b"], p["sig"], json.dumps(body, ensure_ascii=False), LLM_MODEL, int(time.time() * 1000)))
                db.commit()
        await asyncio.gather(*(one(p) for p in plan))
        if plan:
            log(f"总结 {date}：写了 {len(plan)} 个场景")
    finally:
        SUM_BUSY.pop(date, None)


def scene_out(p):
    s, c = p["s"], p["cache"]
    return {"a": s["a"], "b": s["b"], "scene": s["scene"], "place": s["place"], "title": scene_title(s), "source": s["source"], "mode": s.get("mode"),
            "n": len(p["rows"]), "clear": p["clear"], "mine": sum(1 for r in p["rows"] if r[4] == "me"), "state": p["state"],
            "sum": c["body"] if c and p["state"] in ("ok", "stale") else None}


async def get_summary(req: web.Request):
    """GET /v1/summary?date=：这一天每个场景的总结。没写过 / 内容变了的，在后台写（App 过几秒再问）。"""
    date = req.query.get("date") or datetime.date.today().isoformat()
    try:
        day_bounds(date)
    except ValueError:
        return web.json_response({"error": "date 要写成 YYYY-MM-DD"}, status=400)
    plan = scene_plan(date)
    if any(p["state"] == "todo" for p in plan) and date not in SUM_BUSY and llm_key():
        SUM_BUSY[date] = asyncio.create_task(write_summaries(req.app, date))
    return web.json_response({"date": date, "busy": date in SUM_BUSY, "model": LLM_MODEL, "scenes": [scene_out(p) for p in plan]},
                             dumps=lambda o: json.dumps(o, ensure_ascii=False))


# ---------- 0.13：大脑——每段结束后 AI 判断在干什么、发值得说的卡片、一天一句话；App 的「对 / 不对」和「标记这一刻」 ----------
# 用户 12-01 定的规则：每段结束就读；有价值才发（不到 3 分、空泛的不发）；忽略过的那类少发（忽略 1 次要 4 分，2 次以上要 5 分）；
# 要紧的（今天要做 / 压力很高）由 App 弹通知；当天的卡片第二天清空，只留收藏的；夜里吊坠不戴不算问题。
db.executescript("""
create table if not exists scene_ai(day text, a_ms integer, b_ms integer, sig text, body text, created_ms integer, primary key(day, a_ms));
create table if not exists day_ai(day text primary key, sig text, body text, created_ms integer);
create table if not exists cards(id integer primary key, day text, a_ms integer, b_ms integer, scene text, type text, title text, body text,
                                 quote text, better text, action text, score integer, urgent integer, urgent_why text, ctx text,
                                 state text default 'new', created_ms integer, updated_ms integer);
create index if not exists cards_day on cards(day);
create table if not exists card_runs(day text, a_ms integer, sig text, n integer, created_ms integer, primary key(day, a_ms));
create table if not exists card_prefs(type text primary key, ignores integer default 0);
create table if not exists scene_fb(day text, a_ms integer, b_ms integer, ok integer, fix text, created_ms integer, primary key(day, a_ms));
create table if not exists marks(device text, t_ms integer, note text, primary key(device, t_ms));
""")
AI_BUSY = {}                       # 日期 → 正在跑的大脑任务
SCENE_DONE_MS = 10 * 60_000        # 一段 10 分钟没有新东西，就算结束了
CARD_MIN_LINES = 30                # 少于这么多句听得清的，不生成卡片
V5_MIN_LINES = 8                   # 0.18：8 句起就写复盘和灵感（独白常常很短）
V5_SINCE = "2026-12-08"            # 用户 12-08 定的：以前的数据不补，这天之前的老规矩（30 句起）不变
CARD_TYPES = ("express", "stress", "todo", "followup", "care")
BASE = {"at": 0.0, "v": 65}


async def llm_json(http, system, user, max_tokens=8000, timeout=300):
    """问大模型（YUYIN_LLM_PROVIDER 选哪家），回 JSON；没回 JSON 再来一次。"""
    if not llm_key():
        raise RuntimeError("AI is off (YUYIN_LLM_PROVIDER)")
    system = system + LANG_RULE
    for _ in range(2):
        if LLM_PROVIDER == "claude-cli":
            text = await claude_cli_chat(system + "\n\n只输出 JSON 本身，不要代码块，也不要别的文字。", user, timeout=timeout)
        elif LLM_PROVIDER == "anthropic":
            text = await anthropic_chat(system + "\n\n只输出 JSON 本身，不要代码块，也不要别的文字。", user, max_tokens, timeout)
        else:
            req = {"model": LLM_MODEL, "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
                   "response_format": {"type": "json_object"}, "temperature": 0.3, "max_tokens": max_tokens}
            head = {"Authorization": f"Bearer {os.environ['YUYIN_LLM_KEY']}"} if os.environ.get("YUYIN_LLM_KEY") else {}
            async with http.post(LLM_URL, json=req, headers=head, timeout=aiohttp.ClientTimeout(total=timeout)) as r:
                if r.status != 200:
                    raise RuntimeError(f"LLM {r.status}: {(await r.text())[:160]}")
                o = await r.json()
            text = o["choices"][0]["message"].get("content") or ""
        m = re.search(r"\{.*\}", text, re.S)
        try:
            return json.loads(m.group(0) if m else text)
        except ValueError:
            log(f"{LLM_MODEL} 回来的不是 JSON（{len(text)} 字），再试一次")
            continue
    raise RuntimeError(f"{LLM_MODEL} 两次都没回 JSON")


def base_hr():
    """平时静坐的心率：过去 14 天心率的第 25 百分位（一小时算一次）。"""
    if time.time() - BASE["at"] > 3600:
        cut = int((time.time() - 14 * 86400) * 1000)
        vs = sorted(v for (v,) in db.execute("select v from hr where kind='hr' and t_ms>=?", (cut,)).fetchall())
        BASE.update(v=round(vs[len(vs) // 4]) if vs else 65, at=time.time())
    return BASE["v"]


def scene_signals(s, rows=None):
    """一段的客观信号：谁在说、心率（静坐时偏高的时刻）、HRV、移动方式、声音类型、走了多远、经过哪些地方、路线。"""
    a, b = s["a"], s["b"]
    rows = rows if rows is not None else scene_lines(s)
    clear = [r for r in rows if r[6] is None or r[6] >= CONF_HIDE]
    share = {}
    for r in clear:
        k = "我" if r[4] == "me" else (f"人{r[5] + 1}" if isinstance(r[5], int) else "有人")
        share[k] = share.get(k, 0) + max(500, r[2] - r[1])
    talk = sum(share.values())
    runs = motion_runs(a, b)
    def kind_at(t):
        for x in runs:
            if x["a"] <= t < x["b"]:
                return x["kind"]
        return None
    base = base_hr()
    hr = db.execute("select t_ms, v from hr where kind='hr' and t_ms>=? and t_ms<? order by t_ms", (a, b)).fetchall()
    high = [(t, v) for t, v in hr if kind_at(t) in ("stationary", None) and v - base >= 15]
    hrv = db.execute("select t_ms, v from hr where kind='hrv' and t_ms>=? and t_ms<? order by t_ms", (a, b)).fetchall()
    move = {}
    for x in runs:
        move[x["kind"]] = move.get(x["kind"], 0) + x["b"] - x["a"]
    acts, _ = acts_of(a, b)
    sound = {}
    for x in acts:
        sound[x["kind"]] = sound.get(x["kind"], 0) + min(b, x["b"]) - max(a, x["a"])
    trk = db.execute("select t_ms, lat, lon, name from track where t_ms>=? and t_ms<? and (hacc is null or hacc<=65) order by t_ms", (a, b)).fetchall()
    km = sum(km_between(p[1:3], q[1:3]) for p, q in zip(trk, trk[1:]))
    places = []
    for t, _la, _lo, n in trk:
        if n and (not places or places[-1][1] != n):
            places.append((clock_of(t), n))
    mins = lambda d: {k: round(v / 60000) for k, v in d.items() if v >= 30_000}
    return {"talk": {"n": len(clear), "unclear": len(rows) - len(clear), "min": round(talk / 60000),
                     "share": {k: round(v / talk * 100) for k, v in sorted(share.items(), key=lambda x: -x[1])} if talk else {}},
            "hr": {"pts": [[round((t - a) / 60000, 1), round(v)] for t, v in hr], "avg": round(sum(v for _, v in hr) / len(hr)) if hr else None,
                   "min": round(min(v for _, v in hr)) if hr else None, "max": round(max(v for _, v in hr)) if hr else None,
                   "high": [[clock_of(t), round(v)] for t, v in high]},
            "hrv": [[clock_of(t), round(v)] for t, v in hrv], "base_hr": base,
            "move": mins(move), "sound": mins(sound), "km": round(km, 1), "places": places[:8],
            "route": [[round(r[1], 5), round(r[2], 5)] for r in trk[:: max(1, len(trk) // 80)]], **extra_signals(a, b)}


JUDGE_SYSTEM = """你在帮用户回顾他一天里的某一段时间。给你的是这段时间的客观信号（地点、移动方式、声音类型、谁在说话、心率）和录音总结。
判断他「可能在干什么」，说清依据，再给一条建议。只根据给的信号，不编。称呼用户为「你」。简体中文，口语。
建议要针对这段里真实发生的事（聊到的事、去的地方、心率的变化），是能马上做的一小步；不写注意安全、多喝水、休息一下、别看手机这类放之四海皆准的话。实在没有就写 null。
「驾乘」表示在车里：可能是他开车，也可能是坐车；信号里看不出来就说「在车上」，不要断定是开车还是坐车。
心率说明：「平时静坐心率」是他过去两周的第 25 百分位；静坐时比它高 15 以上，可能是紧张、兴奋、刚吃完饭或喝了咖啡，不要直接断定是压力。
其他信号：日历上的事不一定真去了，要和地点、声音、谁在说话对得上才算，对得上就直接用日历标题；Wi-Fi 名字能看出在哪（家里、公司、店里）；连着车载蓝牙或 CarPlay 多半在车里；环境噪音是手表量的分贝（70 以上算吵）。
睡觉的段：用睡眠阶段说睡了多久、睡得怎么样（深睡多少、醒了几次、血氧），不编录音内容；锻炼的段：说练了什么、多久、心率。
「数据覆盖」说明这段每样数据有多少：录音没有或很少，就不许说没人说话、安静、独自、专注、没说话，doing 要写成推测（「多半在…」），sure 最多写「中」；心率没有，就不说身体和压力，body 写 null。不知道的就不写。
只回 JSON：{"doing": "可能在干什么，15 字以内", "short": "2–4 个字的动作，如 开会 / 午饭 / 写文档 / 开车", "sure": "高|中|低", "why": ["依据，每条 20 字以内，最多 3 条"], "body": "这段身体状态一句话，25 字以内，没有心率就写 null", "tip": "建议，30 字以内，或 null"}"""

CARD_SYSTEM = """你是用户的私人教练。下面是他戴的录音吊坠在某一段时间录到的对话（语音识别转写，有错字，可能混着旁边视频的声音），加上那段时间的心率信号。
从里面挑出最值得他注意的 0–3 件事，写成卡片。宁缺毋滥：
- 重要程度只有 1–2 分的不要写；一段里没有值得说的就回空数组，这很正常。
- 不写空泛的话（注意安全、多喝水、早点休息、保持心情），每张卡都要具体到这段里真实发生的事。
称呼他为「你」，简体中文，口语、具体。
卡片类型：
- express 表达（他最想要的一类）：「我」说的话里，真能说得更清楚、更有分寸或更有说服力的地方。只要有一句真值得改，就写这一类。必须引用「我」的一句原话（带时间），说清问题，给一句「可以这样说」。不挑口头禅、不吹毛求疵。
- stress 压力：给你的「静坐时心率偏高」时刻，结合当时在聊什么，说可能为什么（也可能是咖啡、刚吃完饭，要说）。不给呼吸法、冥想这类通用办法；action 写和这件事本身有关的一步，没有就 null。没有偏高时刻就不写这类。
- todo 要做的事：他答应别人或自己说要做的事：做什么、什么时候。
- followup 跟进：别人提到、需要他之后回应或值得再聊的事。
（作息、饮食这类「照顾自己」的提醒不要写成卡片。）
todo 和 followup 要写 due：说了什么时候就写成「YYYY-MM-DD HH:MM」（只说了哪天就写那天 20:00；「明早」写 09:00；「今晚」写 21:00），没说就写 null。「今天」是信息里给的日期。
只回 JSON：{"cards":[{"type":"express|stress|todo|followup","title":"16 字以内","body":"60 字以内，说清为什么值得注意","quote":{"t":"HH:MM","who":"我|别人","text":"原话，40 字以内"} 或 null,"better":"可以这样说的一句，或 null","action":"现在就能做的一步，30 字以内，或 null","due":"YYYY-MM-DD HH:MM 或 null","score":3到5的重要程度,"urgent":true或false,"urgent_why":"为什么要马上推送到手机，20 字以内，或 null"}]}
「urgent」只在这两种情况为 true：今天之内就要做、错过就晚了的事；或压力很高、现在就该停下来缓一缓。其余都是 false。

不管有没有卡片，再写这段的复盘和灵感（v5）：
- good：这段里「我」做得好的一件具体的事，20–40 字；没有就 null。
- improve：真值得改的一处，20–40 字；没有明显问题就 null，不要硬凑。
- line：这段最有代表性的一句原话 {"t":"HH:MM","who":"我|别人","text":"40 字以内"}，或 null。
- sparks：「我」说出（独白，或和人聊出来）的想法、点子、观点、决定，0–3 条。只是闲聊、事务安排、复述别人的话不算。
  每条 {"t":"HH:MM","title":"一句话概括，24 字以内","quote":"原话，60 字以内","topic":"从「关注主题」里选一个，都不贴就写 其他","conf":0到1}。
  conf 是「这真是一个值得留下的想法」的把握：随口一句、听不清、拿不准是不是视频或播客的声音，都要低于 0.6。
完整的 JSON 是：{"cards":[...], "good": ..., "improve": ..., "line": ..., "sparks": [...]}"""

DAY_SYSTEM = """根据用户一天里各段的判断（可能还有全天的睡眠、锻炼、日照、日历），写这一天的回顾。简体中文，口语，称呼「你」，不编。「驾乘」是在车里，分不出开车还是坐车。
每段的「数据」说明那段有什么：写着没有录音的段，判断只是推测，不要说那段在聊什么、安静不安静；headline 写成一句话概括一天（上午…下午…晚上…），不加感叹，不评价。
只回 JSON：{"headline": "这一天一句话，20 字以内", "highlights": ["三件值得记住的事，每条 20 字以内"], "body": "一天的身体状态一句话，30 字以内", "tip": "明天的一条建议，30 字以内"}"""


def ai_rows(date):
    return {r[0]: {"b": r[1], "sig": r[2], "body": json.loads(r[3]), "at": r[4]}
            for r in db.execute("select a_ms,b_ms,sig,body,created_ms from scene_ai where day=?", (date,)).fetchall()}


def fb_rows(date):
    return {r[0]: {"ok": bool(r[1]), "fix": r[2]} for r in db.execute("select a_ms, ok, fix from scene_fb where day=?", (date,)).fetchall()}


def card_threshold(t):
    c = ai_conf()
    if not c["gate"]:
        return 1                                        # 设置里关了「有价值才发」：模型写的都发
    ig = (db.execute("select ignores from card_prefs where type=?", (t,)).fetchone() or (0,))[0] if c["learn"] else 0
    return 3 + min(2, ig)


BANNED_NO_AUDIO = re.compile(r"安静|独自|独处|没人|没有人|无人|专注|没说话|不说话|沉默|quiet|alone|silen|focus|no one|nobody|not talking", re.I)


async def judge_scene(http, date, s, rows, summ, cv=None, trust="full"):
    sig = scene_signals(s, rows)
    head = {"时间": f'{clock_of(s["a"])}–{clock_of(s["b"])}', "分钟": round((s["b"] - s["a"]) / 60000),
            ("手表记的" if s["source"] == "health" else "地方"): scene_title(s), "地名": s.get("place"),
            "谁在说": sig["talk"], "移动方式（分钟）": sig["move"], "声音类型（分钟）": sig["sound"], "走了多少公里": sig["km"], "经过": sig["places"],
            "心率": {k: sig["hr"][k] for k in ("avg", "min", "max", "high")}, "平时静坐心率": sig["base_hr"], "HRV": sig["hrv"],
            "录音总结": summ}
    if cv is not None:
        pc = lambda v: "没有" if v < 0.1 else f"{round(v * 100)}%"
        head["数据覆盖"] = {"录音": pc(cv["audio"]) + ("（吊坠不在线）" if trust == "nopend" else ""), "心率": pc(cv["hr"]), "手机": pc(cv["phone"])}
    names = {"sleep": "睡眠", "workout": "锻炼", "noise": "环境噪音（dB）", "sun_min": "日照（分钟）", "spo2": "血氧（%）", "temp": "睡觉时手腕温度（℃）",
             "wifi": "连的 Wi-Fi（分钟）", "audio": "连着的耳机 / 音箱 / 车（分钟）", "charging_min": "手机在充电（分钟）", "cal": "日历上的事"}
    head.update({names[k]: sig[k] for k in names if k in sig})
    out = await llm_json(http, JUDGE_SYSTEM, json.dumps(head, ensure_ascii=False), 6000)
    j = {"doing": str(out.get("doing") or "")[:24], "short": str(out.get("short") or "")[:6] or None, "sure": str(out.get("sure") or ""),
         "why": [str(x) for x in (out.get("why") or [])][:3], "body": out.get("body") or None, "tip": out.get("tip") or None}
    if trust in ("nopend", "none"):                      # 写完再查：没录音的段不许说「安静、没人说话」
        if BANNED_NO_AUDIO.search(j["doing"]):
            j["doing"] = ("Probably at " if LANG == "en" else "多半在") + (s.get("place") or scene_title(s))
        j["why"] = [w for w in j["why"] if not BANNED_NO_AUDIO.search(w)]
        if j["sure"] == "高":
            j["sure"] = "中"
    if cv is not None and cv["hr"] < 0.1:
        j["body"] = None
    return j


async def cards_for_scene(http, date, s, rows, judge, summ, cards=True):
    """一段的卡片：问一次，按门槛（3 分起，忽略过的类更高）筛，存进 cards 表。"""
    who = lambda r: "我" if r[4] == "me" else (f"人{r[5] + 1}" if isinstance(r[5], int) else "有人")
    clear = [r for r in rows if r[6] is None or r[6] >= CONF_HIDE]
    text = [f"{clock_of(r[1])} {who(r)}：{r[3]}" for r in clear]
    if len("\n".join(text)) > 40000:
        text = text[:300] + ["……"] + text[-200:]
    sig = scene_signals(s, rows)
    head = {"今天": f'{date} 周{"一二三四五六日"[datetime.date.fromisoformat(date).weekday()]}', "时间": f'{clock_of(s["a"])}–{clock_of(s["b"])}', "地方": scene_title(s), "AI 判断在干什么": (judge or {}).get("doing"),
            "录音总结": (summ or {}).get("gist"), "平时静坐心率": sig["base_hr"], "静坐时心率偏高的时刻": sig["hr"]["high"]}
    fp = focus_prefs()
    head["关注主题"] = [t["label"] for t in fp["topics"] if t.get("on")] or ["其他"]
    if fp["filter_media"]:
        head["注意"] = "视频、播客、外放的声音不算「我」的想法，不要写成灵感"
    out = await llm_json(http, CARD_SYSTEM, json.dumps(head, ensure_ascii=False) + "\n\n对话：\n" + "\n".join(text))
    save_v5(date, s, clear, out, sig)
    if not cards:                                       # 0.18：句子不够 30 句只写复盘和灵感，不出卡片（和以前一样）
        return 0
    now, n = int(time.time() * 1000), 0
    db.execute("delete from cards where day=? and a_ms=? and state='new'", (date, s["a"]))      # 同一段重写：没动过的旧卡换掉
    for c in out.get("cards") or []:
        t = c.get("type") if c.get("type") in CARD_TYPES else "care"
        score = int(c.get("score") or 0)
        if score < card_threshold(t) and not (c.get("urgent") and score >= 3):
            continue
        q = c.get("quote") or None
        ctx = []
        if q and q.get("text"):                         # 原话前后几句：按文字最像的那句找（时间差 2 分钟以内优先）
            def close(r): return q.get("t") and abs(int(clock_of(r[1]).replace(":", "")) - int(str(q["t"]).replace(":", "") or 0)) <= 2
            cand = [(difflib.SequenceMatcher(None, q["text"], r[3]).ratio() + (1 if close(r) else 0), i) for i, r in enumerate(clear)]
            if cand:
                i = max(cand)[1]
                ctx = [{"t": clock_of(r[1]), "who": "我" if r[4] == "me" else "别人", "text": r[3], "hit": k == i} for k, r in enumerate(clear) if i - 4 <= k <= i + 4]
        due = None
        if t in ("todo", "followup") and c.get("due"):
            try:
                due = int(datetime.datetime.strptime(str(c["due"])[:16], "%Y-%m-%d %H:%M").timestamp() * 1000)
            except ValueError:
                due = None
        db.execute("insert into cards(day,a_ms,b_ms,scene,type,title,body,quote,better,action,score,urgent,urgent_why,ctx,state,created_ms,updated_ms,due_ms) values(?,?,?,?,?,?,?,?,?,?,?,?,?,?,'new',?,?,?)",
                   (date, s["a"], s["b"], scene_title(s), t, str(c.get("title") or "")[:30], str(c.get("body") or ""), json.dumps(q, ensure_ascii=False) if q else None,
                    c.get("better") or None, c.get("action") or None, score, 1 if c.get("urgent") else 0, c.get("urgent_why") or None,
                    json.dumps(ctx, ensure_ascii=False), now, now, due))
        n += 1
    return n


async def think(app, date, force=False):
    """一天里结束了的段：补总结 → AI 判断 → 卡片；最后一天一句话。内容变了才重做（还在变的段 15 分钟内不重做）。"""
    http = app["http"]
    try:
        now = int(time.time() * 1000)
        plan = scene_plan(date)
        judged, runs = ai_rows(date), {r[0]: r[1] for r in db.execute("select a_ms, sig from card_runs where day=?", (date,)).fetchall()}
        sem = asyncio.Semaphore(3)
        is_today = date == datetime.date.today().isoformat()
        cd = cov_data(*day_bounds(date))
        hab = active_habit()                            # 0.17：在练的那个习惯，每段结束也数一数
        hruns = {r[0]: r[1] for r in db.execute("select a_ms, sig from habit_runs where habit_id=? and day=?", (hab["id"], date)).fetchall()} if hab else {}
        async def one(i, p):
            s = p["s"]
            if s["private"] or s["b"] - s["a"] < 3 * 60_000:
                return
            cv = scene_cov(s, cd)
            trust = trust_of(s, cv)
            p["trust"] = trust
            if trust == "none":
                return
            ended = not is_today or i < len(plan) - 1 or s["b"] < now - SCENE_DONE_MS
            if not ended and not force:
                return
            async with sem:
                summ = (p["cache"] or {}).get("body")
                if p["state"] == "todo":
                    try:
                        summ = await summarize_scene(http, date, s, p["rows"])
                        db.execute("insert or replace into scene_sum values(?,?,?,?,?,?,?)", (date, s["a"], s["b"], p["sig"], json.dumps(summ, ensure_ascii=False), LLM_MODEL, int(time.time() * 1000)))
                        db.commit()
                    except Exception as e:              # noqa: BLE001
                        log(f"大脑 {date} {clock_of(s['a'])} 总结没写成：{e}")
                jsig = f'{p["sig"]}|{s["b"] // 600_000}|{scene_title(s)}|{trust}'
                j = judged.get(s["a"])
                if not j or (j["sig"] != jsig and now - j["at"] > 15 * 60_000):
                    try:
                        body = await judge_scene(http, date, s, p["rows"], summ, cv, trust)
                        db.execute("insert or replace into scene_ai values(?,?,?,?,?,?)", (date, s["a"], s["b"], jsig, json.dumps(body, ensure_ascii=False), int(time.time() * 1000)))
                        db.commit()
                        j = {"body": body}
                    except Exception as e:              # noqa: BLE001
                        log(f"大脑 {date} {clock_of(s['a'])} 判断没写成：{e}")
                if p["clear"] >= (V5_MIN_LINES if date >= V5_SINCE else CARD_MIN_LINES) and runs.get(s["a"]) != p["sig"]:
                    try:
                        n = await cards_for_scene(http, date, s, p["rows"], (j or {}).get("body"), summ, cards=p["clear"] >= CARD_MIN_LINES)
                        db.execute("insert or replace into card_runs values(?,?,?,?,?)", (date, s["a"], p["sig"], n, int(time.time() * 1000)))
                        db.commit()
                        if n:
                            log(f"大脑 {date} {clock_of(s['a'])} {scene_title(s)}：{n} 张卡片")
                    except Exception as e:              # noqa: BLE001
                        log(f"大脑 {date} {clock_of(s['a'])} 卡片没写成：{e}")
                if hab and p["clear"] >= 5 and hruns.get(s["a"]) != p["sig"]:
                    try:
                        await count_habit(http, hab, date, s, p["rows"], p["sig"])
                    except Exception as e:              # noqa: BLE001
                        log(f"大脑 {date} {clock_of(s['a'])} 习惯没数成：{e}")
        await asyncio.gather(*(one(i, p) for i, p in enumerate(plan)))
        # 一天一句话
        judged = ai_rows(date)
        TN = {"full": "录音、心率都有", "nopend": "没有录音（吊坠不在线），判断只是推测", "nowatch": "没有心率", "none": "没有数据"}
        items = [{"时间": f'{clock_of(p["s"]["a"])}–{clock_of(p["s"]["b"])}', "场景": scene_title(p["s"]), "判断": judged[p["s"]["a"]]["body"].get("doing"),
                  "总结": ((p["cache"] or {}).get("body") or {}).get("title"), "数据": TN.get(p.get("trust"), "")} for p in plan if p["s"]["a"] in judged]
        if items:
            da, db_ = day_bounds(date)
            ex = extra_signals(da, db_)
            whole = {k: ex[k] for k in ("sleep", "workout", "sun_min", "cal") if k in ex}
            if whole:
                items = {"各段": items, "全天": whole}
            dsig = hashlib.sha1(json.dumps(items, ensure_ascii=False).encode()).hexdigest()[:16]
            old = db.execute("select sig, created_ms from day_ai where day=?", (date,)).fetchone()
            if not old or (old[0] != dsig and now - old[1] > 30 * 60_000):
                try:
                    out = await llm_json(http, DAY_SYSTEM, json.dumps(items, ensure_ascii=False), 4000)
                    body = {"headline": str(out.get("headline") or ""), "highlights": [str(x) for x in (out.get("highlights") or [])][:3],
                            "body": out.get("body") or None, "tip": out.get("tip") or None}
                    db.execute("insert or replace into day_ai values(?,?,?,?)", (date, dsig, json.dumps(body, ensure_ascii=False), int(time.time() * 1000)))
                    db.commit()
                except Exception as e:                  # noqa: BLE001
                    log(f"大脑 {date} 一天一句话没写成：{e}")
    finally:
        AI_BUSY.pop(date, None)


def kick_think(app, date):
    if date not in AI_BUSY and llm_key():
        AI_BUSY[date] = asyncio.create_task(think(app, date))


async def analyst(app):
    """每分钟看一眼今天（凌晨 3 点前也看昨天）：有段结束了就读。"""
    await asyncio.sleep(20)
    while True:
        try:
            today = datetime.date.today()
            if not ai_conf()["every"]:                  # 设置里关了「每段结束就读」：只在打开 App 看的时候读
                await asyncio.sleep(60)
                continue
            kick_think(app, today.isoformat())
            kick_insights(app)
            if datetime.datetime.now().hour < 3:
                kick_think(app, (today - datetime.timedelta(days=1)).isoformat())
        except Exception as e:                          # noqa: BLE001
            log("大脑出错：", repr(e))
        await asyncio.sleep(60)


def card_out(r):
    keys = ("id", "day", "a_ms", "b_ms", "scene", "type", "title", "body", "quote", "better", "action", "score", "urgent", "urgent_why", "ctx", "state", "created_ms", "updated_ms")
    c = dict(zip(keys, r))
    c["quote"] = json.loads(c["quote"]) if c["quote"] else None
    c["ctx"] = json.loads(c["ctx"] or "[]")
    c["urgent"] = bool(c["urgent"])
    c["from"], c["to"] = clock_of(c["a_ms"]), clock_of(c["b_ms"])
    return c


async def get_cards(req: web.Request):
    """GET /v1/cards?date=：这一天的卡片（新的 / 收藏 / 已处理 / 忽略都给，App 分栏），加上以前收藏的。当天的第二天就不给了，只留收藏的。"""
    date = req.query.get("date") or datetime.date.today().isoformat()
    cols = "id,day,a_ms,b_ms,scene,type,title,body,quote,better,action,score,urgent,urgent_why,ctx,state,created_ms,updated_ms"
    week = (datetime.date.fromisoformat(date) - datetime.timedelta(days=7)).isoformat()
    keep = "" if ai_conf()["clear"] else " or (state='new' and day<?2 and day>=?3)"     # 关了「第二天清空」：一周内没处理的也留着
    rows = db.execute(f"select {cols} from cards where day=?1 or (state='saved' and day<?2){keep} order by day desc, a_ms desc, score desc",
                      (date, date, week) if keep else (date, date)).fetchall()
    read = db.execute("select count(*), sum(n>0) from card_runs where day=?", (date,)).fetchone()
    kick_think(req.app, date)
    return web.json_response({"date": date, "cards": [card_out(r) for r in rows], "busy": date in AI_BUSY,
                              "scenes": len(scenes_of(date)), "read": read[0] or 0, "said": read[1] or 0,
                              "prefs": dict(db.execute("select type, ignores from card_prefs").fetchall())},
                             dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def post_card(req: web.Request):
    """POST /v1/cards/{id} {"state": "new|saved|done|skip"}。忽略一次，这一类以后门槛高一分（最多到 5）；撤销忽略就减回去。"""
    try:
        cid = int(req.match_info["id"])
        state = (await req.json()).get("state")
        assert state in ("new", "saved", "done", "skip")
    except (ValueError, AssertionError, KeyError, TypeError):
        return web.json_response({"error": "state 只能是 new / saved / done / skip"}, status=400)
    row = db.execute("select type, state from cards where id=?", (cid,)).fetchone()
    if not row:
        return web.json_response({"error": "没有这张卡"}, status=404)
    t, old = row
    if state == "skip" and old != "skip":
        db.execute("insert into card_prefs values(?,1) on conflict(type) do update set ignores=ignores+1", (t,))
    if old == "skip" and state != "skip":
        db.execute("update card_prefs set ignores=max(0, ignores-1) where type=?", (t,))
    db.execute("update cards set state=?, updated_ms=? where id=?", (state, int(time.time() * 1000), cid))
    db.commit()
    # 0.17（用户 12-03 定的）：练哪个习惯由你确认——收藏一张「表达」卡，就归成一个习惯；还没有在练的，它就是在练的
    if t == "express" and state == "saved" and old != "saved":
        asyncio.create_task(assign_habit(req.app, cid))
    elif t == "express" and old == "saved" and state in ("new", "skip"):
        unassign_card(cid)
    return web.json_response({"ok": True})


async def post_feedback(req: web.Request):
    """POST /v1/feedback {"date","a","ok": true} 或 {"date","a","fix": "吃饭"}：记录页的「对 / 不对」。同时写一条标注（标注台能看到，以后猜得更准）。"""
    try:
        o = await req.json()
        date, a = o["date"], int(o["a"])
        day_bounds(date)
    except (KeyError, ValueError, TypeError):
        return web.json_response({"error": "要 date 和 a"}, status=400)
    s = next((x for x in scenes_of(date) if x["a"] == a), None)
    if not s:
        return web.json_response({"error": "这一段找不到了（可能刚重新切过）"}, status=404)
    ok, fix = bool(o.get("ok")), (str(o.get("fix") or "").strip() or None)
    now = int(time.time() * 1000)
    if o.get("clear"):
        db.execute("delete from scene_fb where day=? and a_ms=?", (date, a))
    else:
        db.execute("insert or replace into scene_fb values(?,?,?,?,?,?)", (date, a, s["b"], 1 if ok and not fix else 0, fix, now))
        j = (ai_rows(date).get(a) or {}).get("body") or {}
        act = fix or j.get("doing") or ""
        db.execute("delete from labels where a_ms=? and b_ms=? and note like 'app %'", (s["a"], s["b"]))
        db.execute(f"insert into labels(a_ms,b_ms,scene,people,activity,source,note,created_ms,updated_ms,wear,env,private) values(?,?,?,?,?,?,?,?,?,?,?,?)",
                   (s["a"], s["b"], s["scene"] or s["place"] or "", "[]", act, "", "app " + ("改成" if fix else "对"), now, now, "", "[]", 0))
    db.commit()
    return web.json_response({"ok": True})


async def post_mark(req: web.Request):
    """POST /v1/marks {"device","t"}：设备页「标记这一刻」。"""
    try:
        o = await req.json()
        db.execute("insert or replace into marks values(?,?,?)", (str(o.get("device") or req.get("device_id") or "phone"), int(o["t"]), str(o.get("note") or "")))
        db.commit()
    except (KeyError, ValueError, TypeError):
        return web.json_response({"error": "要 t"}, status=400)
    return web.json_response({"ok": True})


async def get_scene(req: web.Request):
    """GET /v1/scene?date=&a=：一段的详情（信号 + 判断 + 总结 + 你点过的对 / 不对），记录页点进一段时用。"""
    try:
        date, a = req.query["date"], int(req.query["a"])
        day_bounds(date)
    except (KeyError, ValueError):
        return web.json_response({"error": "要 date 和 a"}, status=400)
    s = next((x for x in scenes_of(date) if x["a"] == a), None)
    if not s:
        return web.json_response({"error": "这一段找不到了"}, status=404)
    rows = scene_lines(s)
    summ = sum_rows(date).get(a)
    cd = cov_data(*day_bounds(date))
    cv = scene_cov(s, cd)
    tr = trust_of(s, cv)
    cols = "id,day,a_ms,b_ms,scene,type,title,body,quote,better,action,score,urgent,urgent_why,ctx,state,created_ms,updated_ms"
    cards = [card_out(r) for r in db.execute(f"select {cols} from cards where day=? and a_ms=? and state in ('new','saved','done') order by urgent desc, score desc", (date, a)).fetchall()]
    sig = scene_signals(s, rows)
    if isinstance(sig.get("sleep"), list):
        # 过滤掉无手表/HealthKit 时 guess_sleep 产生的简略条目，避免 iOS SceneDetail.Sleep 解码缺字段报错
        valid_sleep = [x for x in sig["sleep"] if isinstance(x, dict) and {"from", "to", "asleep_min", "stages"} <= x.keys()]
        if valid_sleep:
            sig["sleep"] = valid_sleep
        else:
            sig.pop("sleep", None)
    return web.json_response({"cov": cv, "trust": tr, "why": guess_note(s) or why_missing(s, cv, tr, cd), "cards": cards, "filled": bool(s.get("filled")), "guess": bool(s.get("guess")),
                              "a": s["a"], "b": s["b"], "title": scene_title(s), "scene": s["scene"], "place": s["place"], "source": s["source"], "mode": s.get("mode"),
                              "signals": sig, "judge": honest((ai_rows(date).get(a) or {}).get("body"), tr, s), "summ": summ["body"] if summ else None,
                              "fb": fb_rows(date).get(a)}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


# ---------- 0.14：下一批数据（用户 12-01 定的「全接」）----------
# 手表（Apple Watch S9，经苹果健康）：睡眠、锻炼、环境噪音、睡觉时手腕温度、日照、血氧；手机：连的 Wi-Fi、连着什么（耳机 / 车载 / 充电）；日历（连标题）。
# 睡觉、锻炼从机器猜的场景里切出来，自己成一段；其余的进每段的信号，给 AI 判断用。
db.executescript("""
create table if not exists health(device text, kind text, t_ms integer, end_ms integer, v real, s text, src text, primary key(kind, t_ms, end_ms, src));
create index if not exists health_t on health(t_ms);
create table if not exists phone(device text, kind text, t_ms integer, s text, primary key(device, kind, t_ms));
create table if not exists cal(device text, id text, a_ms integer, b_ms integer, title text, place text, people text, allday integer, cal text, primary key(device, id, a_ms));
create index if not exists cal_a on cal(a_ms);
""")
db.commit()
HEALTH_KINDS = ("sleep", "workout", "noise", "temp", "sun", "spo2")
SLEEP_STAGE = {0: "在床上", 1: "睡着", 2: "醒着", 3: "核心", 4: "深睡", 5: "快速眼动"}
PHONE_KINDS = ("wifi", "conn", "pendant")              # pendant（0.14.2）：吊坠连上 / 断开（带断开前的信号、苹果给的原因）和每次电量


def ai_conf():
    """设置页「AI 总结」的四个开关（都默认开）：every 每段结束就读、gate 有价值才发、learn 忽略过的那类少发、clear 第二天清空。"""
    c = app_config().get("ai") or {}
    return {k: bool(c.get(k, True)) for k in ("every", "gate", "learn", "clear")}


async def post_health(req: web.Request):
    """手表的其他数据：{"device", "samples": [{"kind", "t", "end", "v", "s", "src"}]}，重传不会重复。
    kind：sleep（v 是阶段：0 在床上 1 睡着 2 醒着 3 核心 4 深睡 5 快速眼动）、workout（v 是苹果的锻炼类型编号，s 是 {"name","kcal","km"}）、
    noise（环境噪音 dB）、temp（睡觉时手腕温度 ℃）、sun（日照分钟）、spo2（血氧 %）。"""
    body = await req.read()
    try:
        o = json.loads(body)
        device = str(o.get("device") or "phone")
        rows = []
        for x in o["samples"]:
            if x["kind"] not in HEALTH_KINDS:
                raise ValueError("kind")
            v, sx = x.get("v"), x.get("s")
            rows.append((device, x["kind"], int(x["t"]), int(x.get("end") or x["t"]), None if v is None else float(v),
                         json.dumps(sx, ensure_ascii=False) if isinstance(sx, (dict, list)) else sx, str(x.get("src") or "")))
        db.executemany("insert or replace into health values(?,?,?,?,?,?,?)", rows)
    except (KeyError, ValueError, TypeError):
        db.rollback()
        return web.json_response({"error": "格式不对"}, status=400)
    keep_raw("health", device, body, len(rows))
    db.commit()
    return web.json_response({"ok": True, "n": len(rows)})


async def post_phone(req: web.Request):
    """手机的状态变化：{"device", "events": [{"kind": "wifi", "t", "s": "Wi-Fi 名字，没连是空"} | {"kind": "conn", "t", "s": {"out","type","power","bat"}}]}。
    一条从 t 起算，到同一种的下一条为止。"""
    body = await req.read()
    try:
        o = json.loads(body)
        device = str(o.get("device") or "phone")
        rows = []
        for x in o["events"]:
            if x["kind"] not in PHONE_KINDS:
                raise ValueError("kind")
            sx = x.get("s")
            rows.append((device, x["kind"], int(x["t"]), json.dumps(sx, ensure_ascii=False) if isinstance(sx, (dict, list)) else str(sx or "")))
        db.executemany("insert or replace into phone values(?,?,?,?)", rows)
    except (KeyError, ValueError, TypeError):
        db.rollback()
        return web.json_response({"error": "格式不对"}, status=400)
    keep_raw("phone", device, body, len(rows))
    db.commit()
    return web.json_response({"ok": True, "n": len(rows)})


async def post_calendar(req: web.Request):
    """日历：{"device", "snaps": [{"a", "b", "events": [{"id","a","b","title","place","people":[...],"allday","cal"}]}]}。
    每份是手机在 [a, b) 里看到的全部日程：先删掉这台手机在这段时间里的旧日程，再放进新的（手机上删了、改了时间的也跟着变）。"""
    body = await req.read()
    try:
        o = json.loads(body)
        device = str(o.get("device") or "phone")
        n = 0
        for sn in o["snaps"]:
            a, b = int(sn["a"]), int(sn["b"])
            db.execute("delete from cal where device=? and a_ms<? and b_ms>?", (device, b, a))
            rows = [(device, str(e["id"]), int(e["a"]), int(e["b"]), str(e.get("title") or ""), e.get("place") or None,
                     json.dumps([str(x) for x in (e.get("people") or [])][:30], ensure_ascii=False), 1 if e.get("allday") else 0, e.get("cal") or None)
                    for e in sn["events"]]
            db.executemany("insert or replace into cal values(?,?,?,?,?,?,?,?,?)", rows)
            n += len(rows)
    except (KeyError, ValueError, TypeError):
        db.rollback()
        return web.json_response({"error": "格式不对"}, status=400)
    keep_raw("calendar", device, body, n)
    db.commit()
    return web.json_response({"ok": True, "n": n})


def sleep_runs(a, b):
    """和 [a, b) 有交叠的一觉一觉：睡着的样本连起来，中间醒着不到 30 分钟算同一觉，满 20 分钟才算。
    回 [{a, b, asleep_min, stages: {深睡: 分钟…}, wake_n}]（a、b 是整觉的起止，不裁到这一天）。手表的阶段（核心 / 深睡 / 快速眼动）优先，没有才用手机的「睡着」。"""
    rows = db.execute("select t_ms, end_ms, v from health where kind='sleep' and end_ms>? and t_ms<? order by t_ms", (a - 16 * 3600_000, b + 16 * 3600_000)).fetchall()
    staged = any(int(v) in (3, 4, 5) for _, _, v in rows)
    asleep = (3, 4, 5) if staged else (1, 3, 4, 5)
    runs = []
    for t, e, v in rows:
        if int(v) not in asleep:
            continue
        if runs and t - runs[-1]["b"] <= 30 * 60_000:
            runs[-1]["b"] = max(runs[-1]["b"], e)
        else:
            runs.append({"a": t, "b": e})
    out = []
    for r in runs:
        if r["b"] - r["a"] < 20 * 60_000 or r["b"] <= a or r["a"] >= b:
            continue
        st, wake = {}, 0
        for t, e, v in rows:
            v = int(v)
            if v == 0 or (staged and v == 1) or (not staged and v in (3, 4, 5)):
                continue
            o = min(e, r["b"]) - max(t, r["a"])
            if o > 0:
                st[SLEEP_STAGE[v]] = st.get(SLEEP_STAGE[v], 0) + o
                wake += v == 2
        out.append({"a": r["a"], "b": r["b"], "asleep_min": round(sum(x for k, x in st.items() if k != "醒着") / 60000),
                    "stages": {k: round(x / 60000) for k, x in st.items()}, "wake_n": wake})
    return out


def workouts(a, b):
    out = []
    for t, e, v, sx in db.execute("select t_ms, end_ms, v, s from health where kind='workout' and end_ms>? and t_ms<? order by t_ms", (a, b)).fetchall():
        try:
            info = json.loads(sx) if sx else {}
        except ValueError:
            info = {}
        out.append({"a": t, "b": e, "name": info.get("name") or "锻炼", "kcal": info.get("kcal"), "km": info.get("km")})
    return out


def health_scenes(a, b):
    """手表记的睡觉和锻炼，当成场景（满 5 分钟）。白天 10–19 点开始、不到 3 小时的觉叫「午睡」。"""
    out = []
    for r in sleep_runs(a, b):
        h = datetime.datetime.fromtimestamp(r["a"] / 1000).hour
        out.append({"a": r["a"], "b": r["b"], "scene": "午睡" if 10 <= h < 19 and r["b"] - r["a"] < 3 * 3600_000 else "睡觉", "kind": "sleep"})
    d0 = datetime.date.fromtimestamp(a / 1000)
    for d in (d0, d0 + datetime.timedelta(days=1)):     # 0.17：没戴手表的夜里，按手机推算（这天早上醒的那一觉、这天晚上开始的那一觉）
        if watch_night(d.isoformat()):
            continue
        g = guess_sleep(d.isoformat())
        if g and not g.get("start_unknown") and g["b"] > a and g["a"] < b and not any(x["kind"] == "sleep" and x["a"] < g["b"] and g["a"] < x["b"] for x in out):
            out.append({"a": g["a"], "b": g["b"], "scene": "睡觉", "kind": "sleep", "guess": True, "why": g["why"]})
    for w in workouts(a, b):
        out.append({"a": w["a"], "b": w["b"], "scene": w["name"], "kind": "workout"})
    return [x for x in out if x["b"] - x["a"] >= 5 * 60_000]


def phone_runs(kind, a, b):
    """Wi-Fi / 连着什么：从 a 之前最后一条算起，连成一段一段 [{a, b, s}]（wifi 的 s 是名字，空 = 没连 Wi-Fi；conn 的 s 是 dict）。"""
    prev = db.execute("select t_ms, s from phone where kind=? and t_ms<? order by t_ms desc limit 1", (kind, a)).fetchone()
    ev = ([prev] if prev else []) + db.execute("select t_ms, s from phone where kind=? and t_ms>=? and t_ms<? order by t_ms", (kind, a, b)).fetchall()
    now, out = int(time.time() * 1000), []
    for i, (t, sx) in enumerate(ev):
        end = ev[i + 1][0] if i + 1 < len(ev) else min(b, now)
        lo, hi = max(a, t), min(b, end)
        if hi <= lo:
            continue
        try:
            v = json.loads(sx) if kind == "conn" and sx else sx
        except ValueError:
            v = {}
        if out and out[-1]["s"] == v and lo - out[-1]["b"] <= 60_000:
            out[-1]["b"] = hi
        else:
            out.append({"a": lo, "b": hi, "s": v})
    return out


def cal_events(a, b, allday=True):
    seen, out = set(), []
    for x, y, t, pl, pp, ad, c in db.execute("select a_ms, b_ms, title, place, people, allday, cal from cal where b_ms>? and a_ms<? order by a_ms", (a, b)).fetchall():
        if (t, x) in seen or (ad and not allday):
            continue
        seen.add((t, x))
        out.append({"a": x, "b": y, "title": t, "place": pl, "people": json.loads(pp or "[]"), "allday": bool(ad), "cal": c})
    return out


def overlap_avg(rows, a, b):
    """[(t, end, v)] 在 [a, b) 里按时长加权的平均（点样本算 1 分钟）。"""
    tot = w = 0.0
    for t, e, v in rows:
        o = min(b, max(e, t + 60_000)) - max(a, t)
        if o > 0 and v is not None:
            tot += v * o; w += o
    return tot / w if w else None


def extra_signals(a, b):
    """0.14 加的信号：睡眠、锻炼、环境噪音、日照、血氧、手腕温度、Wi-Fi、连着什么、日历。没有的不给。"""
    out = {}
    sl = sleep_runs(a, b)
    if sl:
        out["sleep"] = [{"from": clock_of(r["a"]), "to": clock_of(r["b"]), "asleep_min": r["asleep_min"], "stages": r["stages"], "wake_n": r["wake_n"]} for r in sl]
    else:
        g = guess_sleep(datetime.date.fromtimestamp(a / 1000).isoformat())
        if g and g.get("start_unknown"):
            out["sleep"] = [{"to": clock_of(g["b"]), "说明": "没戴手表；几点睡的看不出来，" + "，".join(g["why"][1:])}]
        elif g:
            out["sleep"] = [{"from": clock_of(g["a"]), "to": clock_of(g["b"]), "说明": "没戴手表，按手机推算的在床上时间：" + "，".join(g["why"])}]
    wk = workouts(a, b)
    if wk:
        out["workout"] = [{"name": w["name"], "from": clock_of(w["a"]), "to": clock_of(w["b"]), "min": round((w["b"] - w["a"]) / 60000),
                           "kcal": w["kcal"], "km": w["km"]} for w in wk]
    q = lambda k: db.execute("select t_ms, end_ms, v from health where kind=? and end_ms>? and t_ms<? order by t_ms", (k, a, b)).fetchall()
    noise = q("noise")
    if noise:
        out["noise"] = {"avg": round(overlap_avg(noise, a, b) or 0), "max": round(max(v for _, _, v in noise))}
    sun = sum(v * max(0, min(b, e) - max(a, t)) / max(1, e - t) for t, e, v in q("sun") if v)
    if sun >= 1:
        out["sun_min"] = round(sun)
    spo2 = q("spo2")
    if spo2:
        out["spo2"] = {"avg": round(sum(v for _, _, v in spo2) / len(spo2), 1), "min": round(min(v for _, _, v in spo2), 1)}
    temp = q("temp")
    if temp:
        out["temp"] = round(temp[-1][2], 2)
    wifi = [w for w in phone_runs("wifi", a, b) if w["b"] - w["a"] >= 60_000]
    if wifi:
        mins = {}
        for w in wifi:
            k = w["s"] or "没连 Wi-Fi"
            mins[k] = mins.get(k, 0) + w["b"] - w["a"]
        out["wifi"] = {k: round(v / 60000) for k, v in sorted(mins.items(), key=lambda x: -x[1])}
    conn = [c for c in phone_runs("conn", a, b) if c["b"] - c["a"] >= 60_000 and isinstance(c["s"], dict)]
    if conn:
        outs, power = {}, {}
        for c in conn:
            o, d = c["s"].get("out"), c["b"] - c["a"]
            if o and c["s"].get("type") not in ("speaker", "receiver"):
                k = ("车载 " if c["s"].get("type") == "car" else "") + o
                outs[k] = outs.get(k, 0) + d
            if c["s"].get("power") in ("charging", "full"):
                power["在充电"] = power.get("在充电", 0) + d
        if outs:
            out["audio"] = {k: round(v / 60000) for k, v in outs.items()}
        if power:
            out["charging_min"] = round(power["在充电"] / 60000)
    cal = cal_events(a, b, allday=False)
    if cal:
        out["cal"] = [{"title": e["title"], "from": clock_of(e["a"]), "to": clock_of(e["b"]), "people": len(e["people"]), "place": e["place"]} for e in cal[:6]]
    return out


async def delete_card_prefs(_req):
    """设置页「重新学忽略过的」：清掉每类卡片被忽略的次数。"""
    db.execute("delete from card_prefs")
    db.commit()
    return web.json_response({"ok": True})


# ---------- 0.15：记录页精简版（用户 12-03 定的：每行都是结论；设备不在线时不猜，说「没记录」）----------
# 每段算三样覆盖（吊坠录音 / 手表心率 / 手机）→ 贴一个标签：full 依据齐全 / nopend 没录音（推测）/ nowatch 没心率 / none 没数据；
# 缺的原因从 App 传回的吊坠诊断里找；一天给三条设备在线的线；「和平时比」一句话（自己过去 14 天，至少 7 天才比）；空白段「补一句」。
CELL = 600_000
VS_CACHE = {}


def cov_data(a, b):
    """[a, b) 到现在为止：吊坠的声音片段、每 10 分钟一格手表 / 手机有没有数据。"""
    end = min(b, int(time.time() * 1000))
    n = max(0, (end - a + CELL - 1) // CELL)
    chunks = db.execute("select start_ms, end_ms from chunks where end_ms>? and start_ms<? order by start_ms", (a, end)).fetchall()
    pend = [0] * n
    for s0, e0 in chunks:
        x = max(a, s0)
        while x < min(end, e0):
            k = (x - a) // CELL
            y = min(e0, end, a + (k + 1) * CELL)
            pend[k] += y - x
            x = y
    watch, phone = [False] * n, [False] * n
    for (t,) in db.execute("select t_ms from hr where kind='hr' and t_ms>=? and t_ms<?", (a, end)):
        watch[(t - a) // CELL] = True
    for q in ("select t_ms from track where t_ms>=? and t_ms<?", "select t_ms from phone where t_ms>=? and t_ms<?"):
        for (t,) in db.execute(q, (a, end)):
            phone[(t - a) // CELL] = True
    for r in motion_runs(a, end):
        for k in range(max(0, (r["a"] - a) // CELL), min(n, (r["b"] - a - 1) // CELL + 1)):
            phone[k] = True
    return {"a": a, "end": end, "n": n, "chunks": chunks, "pend": pend, "watch": watch, "phone": phone}


def scene_cov(s, cd):
    """一段的覆盖：audio = 有声音的时间占比；hr / phone = 有数据的 10 分钟格占比。"""
    a, b = max(s["a"], cd["a"]), min(s["b"], cd["end"])
    if b <= a:
        return {"audio": 0.0, "hr": 0.0, "phone": 0.0}
    audio = sum(max(0, min(b, e0) - max(a, s0)) for s0, e0 in cd["chunks"]) / (b - a)
    ks = range((a - cd["a"]) // CELL, min(cd["n"], (b - 1 - cd["a"]) // CELL + 1))
    f = lambda arr: sum(1 for k in ks if arr[k]) / max(1, len(ks))
    return {"audio": round(min(1, audio), 2), "hr": round(f(cd["watch"]), 2), "phone": round(f(cd["phone"]), 2)}


def trust_of(s, cv):
    if cv["audio"] < 0.1 and cv["hr"] < 0.1 and cv["phone"] < 0.1:
        return "none"
    mid = datetime.datetime.fromtimestamp((s["a"] + s["b"]) / 2000).hour
    asleep = s.get("health") == "sleep" or s["scene"] in ("睡觉", "午睡") or mid >= 23 or mid < 7     # 睡觉不戴吊坠，不算缺
    if not asleep and cv["audio"] < 0.3:
        return "nopend"
    if cv["hr"] < 0.3:
        return "nowatch"
    return "full"


def gap_in(cd, a, b, arr=None):
    """[a, b) 里最长的一段没数据：吊坠看声音片段，手表看 10 分钟格。回 (从, 到)。"""
    if arr is None:
        spans, t = [], a
        for s0, e0 in cd["chunks"]:
            if e0 <= a or s0 >= b:
                continue
            if s0 - t > 60_000:
                spans.append((t, s0))
            t = max(t, e0)
        if b - t > 60_000:
            spans.append((t, b))
    else:
        spans, cur = [], None
        for k in range(max(0, (a - cd["a"]) // CELL), min(cd["n"], (b - 1 - cd["a"]) // CELL + 1)):
            x = cd["a"] + k * CELL
            if not arr[k]:
                cur = [max(a, x), min(b, x + CELL)] if cur is None else [cur[0], min(b, x + CELL)]
            elif cur:
                spans.append(tuple(cur)); cur = None
        if cur:
            spans.append(tuple(cur))
    return max(spans, key=lambda x: x[1] - x[0]) if spans else (a, b)


def why_missing(s, cv, trust, cd):
    """缺了的那样为什么缺，一句话：「吊坠 13:02 没电，15:38 才回来」。原因来自 App 12-01 起传回的吊坠诊断，以前的日子只能说「没连上」。"""
    if trust == "none":
        return tr("吊坠、手表、手机这段都没有数据")
    if trust == "nowatch":
        x, y = gap_in(cd, s["a"], s["b"], cd["watch"])
        return f"{clock_of(x)}–{clock_of(y)} no heart rate (watch off or flat)" if LANG == "en" else f"{clock_of(x)}–{clock_of(y)} 没有心率（手表没戴或没电）"
    if trust != "nopend":
        return None
    x, y = gap_in(cd, s["a"], s["b"])
    reason = "没连上"
    ev = [(t, json.loads(v)) for t, v in db.execute("select t_ms, s from phone where kind='pendant' and t_ms>=? and t_ms<? order by t_ms", (x - 15 * 60_000, x + 5 * 60_000)).fetchall()]
    downs = [d for t, d in ev if d.get("ev") == "down"]
    if any(d.get("ev") == "pause" for t, d in ev) and not any(d.get("ev") == "resume" and t > x for t, d in ev):
        reason = "暂停了"
    elif downs and (downs[-1].get("bat") or 100) <= 5:
        reason = "没电了"
    elif downs and (downs[-1].get("rssi") or 0) <= -88:
        reason = "离手机太远"
    elif downs:
        reason = "断开了"
    elif cv["phone"] < 0.3:
        reason = "没传回来（手机没在跑余音）"
    back = next((s0 for s0, e0 in cd["chunks"] if s0 >= y - 60_000), None)
    ok_back = back and back <= s["b"] + 3 * 3600_000 and y < s["b"]
    if LANG == "en":
        return f"No recording from {clock_of(x)} (pendant {tr(reason)})" + (f", back at {clock_of(back)}" if ok_back else "")
    tail = f"，{clock_of(back)} 才回来" if ok_back else ""
    return f"吊坠 {clock_of(x)} {reason}{tail}"


def lanes_of(cd, wake):
    """三条设备线：每样一串 [从, 到] 有数据的时间（毫秒）。吊坠一格里有两成以上的时间有声音才算。"""
    def merge(flags):
        out = []
        for k, on in enumerate(flags):
            if not on:
                continue
            x = cd["a"] + k * CELL
            if out and out[-1][1] == x:
                out[-1][1] = min(cd["end"], x + CELL)
            else:
                out.append([x, min(cd["end"], x + CELL)])
        return out
    return {"pend": merge([v >= CELL * 0.2 for v in cd["pend"]]), "watch": merge(cd["watch"]), "phone": merge(cd["phone"]), "wake": wake, "end": cd["end"]}


def wake_of(a, b):
    """这一天几点起的：手表记的、在 3–14 点结束的那一觉；没有手表按手机推算（0.17）；都没有就算 7 点。"""
    n = night_of(datetime.date.fromtimestamp(a / 1000).isoformat())
    return n["b"] if n else a + 7 * 3600_000


def day_metrics(date, cut_min):
    """「和平时比」用的几个数（7 点到 cut_min 这一段）：睡了多久、坐着多久、走了多久、手机覆盖。过去的日子缓存起来。"""
    key = (date, cut_min)
    if key in VS_CACHE:
        return VS_CACHE[key]
    a, b = day_bounds(date)
    night = night_of(date)                              # 0.17：没戴手表的夜里用推算（在床上的时间，比真睡着的长一点）
    sleep = night["asleep_min"] if night else None
    # 从起床（没有手表的睡眠就算 7 点）算到 cut：睡懒觉的那几个小时不能算成「坐着」。存的是占醒着时间的比例，比的时候再乘回今天醒着多久
    w0, w1 = max(a + 7 * 3600_000, wake_of(a, b)), a + cut_min * 60_000
    sit = walk = covered = 0
    for r in motion_runs(w0, w1) if w1 > w0 else []:
        d = r["b"] - r["a"]
        covered += d
        if r["kind"] == "stationary":
            sit += d
        elif r["kind"] in ("walking", "running"):
            walk += d
    span = max(1, w1 - w0)
    ok = w1 - w0 >= 3 * 3600_000 and covered / span >= 0.6
    out = {"sleep": sleep, "sleep_guess": bool(night and night.get("guess")), "sit": sit / span if ok else None, "walk": walk / span if ok else None, "awake": span / 60000}
    if date != datetime.date.today().isoformat():
        VS_CACHE[key] = out
    return out


def vs_usual(date):
    """「比平时少睡 40 分钟，多坐了 2 小时」：和自己过去 14 天的中位数比，一项至少 7 天才比，最多说两样；都差不多 → items 为空。"""
    d = datetime.date.fromisoformat(date)
    today = d == datetime.date.today()
    now = datetime.datetime.now()
    cut = min(22 * 60, now.hour * 60 + now.minute) if today else 22 * 60
    if cut <= 7 * 60 + 30:
        cut = None                                       # 早上 7:30 前今天的活动还不够比，只比睡眠
    me = day_metrics(date, cut or 22 * 60)
    past = [day_metrics((d - datetime.timedelta(days=i)).isoformat(), cut or 22 * 60) for i in range(1, 15)]
    def med(k):
        v = sorted(x[k] for x in past if x[k] is not None)
        return v[len(v) // 2] if len(v) >= 7 else None
    def amount(m):
        m = abs(m)
        if m < 60:
            return f"{max(5, round(m / 5) * 5)} 分钟"
        h = round(m / 30) / 2
        return f"{int(h)} 小时" if h == int(h) else f"{int(h)} 个半小时"
    found, have = [], 0
    for k, thr, rel, more, less in (("sleep", 30, 0, "多睡 ", "少睡 "), ("sit", 60, 0.25, "多坐了 ", "少坐了 "), ("walk", 20, 0.4, "多走了 ", "少走了 ")):
        if k != "sleep" and cut is None:
            continue
        m = med(k)
        if m is None or me[k] is None:
            continue
        have += 1
        if k != "sleep":                                 # 比例 → 按今天醒着的时间换回分钟
            m, mine = m * me["awake"], me[k] * me["awake"]
        else:
            mine = me[k]
        diff = mine - m
        if abs(diff) >= thr and abs(diff) >= rel * max(1, m):
            found.append((abs(diff) / thr, (more if diff > 0 else less) + amount(diff) + ("（推算）" if k == "sleep" and me.get("sleep_guess") else "")))
    if not have:
        return None
    return {"items": [t for _, t in sorted(found, reverse=True)[:2]]}


def honest(j, trust, s):
    """以前写的判断（0.15 之前没告诉模型缺什么）：没录音的段里「安静、没人说话」这类说法，显示时换掉。"""
    if not j or trust not in ("nopend", "none"):
        return j
    j = dict(j)
    if BANNED_NO_AUDIO.search(j.get("doing") or ""):
        j["doing"] = ("Probably at " if LANG == "en" else "多半在") + (s.get("place") or scene_title(s))
    j["why"] = [w for w in (j.get("why") or []) if not BANNED_NO_AUDIO.search(w)]
    if j.get("sure") == "高":
        j["sure"] = "中"
    return j


# ---------- 0.17：没戴手表的夜里按手机推算睡觉（用户 12-03：「尽可能戴，一定要做好不戴的数据兜底」）----------
NIGHT_CACHE = {}


def watch_night(date):
    """date 那天早上醒的那一觉（手表记的、3–14 点结束的最长一觉）。"""
    a, b = day_bounds(date)
    runs = [r for r in sleep_runs(a, b) if a + 3 * 3600_000 <= r["b"] <= a + 14 * 3600_000]
    return max(runs, key=lambda r: r["b"] - r["a"]) if runs else None


def guess_sleep(date):
    """没戴手表的那一夜：按手机推算 date 那天早上醒的那一觉。回 {a, b, asleep_min, guess: True, why: [..]} 或 None。
    醒着的证据：手机在走路 / 跑步 / 骑车 / 坐车，或吊坠录到我在说话。前一天 20 点到当天 14 点里，证据之间最长的空白
    （盖住凌晨 4 点、满 3 小时、后面真的等到了醒来）就是在床上的时间；夜里不到 6 分钟的走动（上厕所）不算醒。
    开头：之后 3 小时内手机插上了充电，从插上算；结尾：5 点后、醒来前 2 小时内拔了充电，从拔下算。
    这一夜手机一条移动记录都没有（没电、关机、App 被杀），不猜。算的是在床上的时间，比真睡着的长一点。"""
    if date in NIGHT_CACHE:
        return NIGHT_CACHE[date]
    a, _ = day_bounds(date)
    w0, w1 = a - 4 * 3600_000, a + 14 * 3600_000
    now = int(time.time() * 1000)
    if now < a + 4 * 3600_000:
        return None
    hi = min(w1, now)
    if not db.execute("select 1 from motion where t_ms>=? and t_ms<? limit 1", (w0 - 6 * 3600_000, hi)).fetchone():
        return None
    acts = [(r["a"], r["b"], MOVING[r["kind"]]) for r in motion_runs(w0, hi) if r["kind"] in MOVING]
    acts += [(x, y, "说话") for x, y in db.execute("select start_ms, end_ms from utt where who='me' and start_ms>=? and start_ms<?", (w0, hi)).fetchall()]
    acts.sort()
    blocks = []                                          # [从, 到, 第一件是什么, 最后一件是什么]
    for x, y, k in acts:
        if blocks and x - blocks[-1][1] <= 10 * 60_000:
            if y >= blocks[-1][1]:
                blocks[-1][1], blocks[-1][3] = y, k
        else:
            blocks.append([x, y, k, k])
    blocks = [bk for bk in blocks if not (bk[1] - bk[0] < 6 * 60_000 and a + 1800_000 <= bk[0] <= a + 7 * 3600_000)]
    best = None
    prev_end, prev_kind = w0, None
    for bk in blocks + [[hi, hi, None, None]]:
        g0, g1 = prev_end, bk[0]
        if bk[2] is not None and g1 - g0 >= 3 * 3600_000 and g0 <= a + 4 * 3600_000 <= g1:
            if not best or g1 - g0 > best[1] - best[0]:
                best = (g0, g1, bk[2], prev_kind)
        if bk[1] >= prev_end:
            prev_end, prev_kind = bk[1], bk[3]
    if not best:
        out = None
    else:
        g0, g1, wake_by, last_by = best
        why = [f"{clock_of(g0)} 最后一次{last_by}" if last_by else "晚上 8 点后没看到走动"]
        # 软一点的「还醒着」：之后吊坠还录到有人说话、手表还有心率（之后 2 小时以上没心率 = 摘了）。取最晚的，但不晚于凌晨 4 点、留够 3 小时
        soft = []
        t = db.execute("select max(end_ms) from utt where end_ms>? and end_ms<? and (conf is null or conf>=?)", (g0, a + 4 * 3600_000, CONF_HIDE)).fetchone()[0]
        if t:
            soft.append((t, "吊坠最后一次录到有人说话"))
        hrs = [t for (t,) in db.execute("select t_ms from hr where kind='hr' and t_ms>? and t_ms<? order by t_ms", (g0, g1)).fetchall()]
        for i, t in enumerate(hrs):
            if (hrs[i + 1] if i + 1 < len(hrs) else g1) - t >= 2 * 3600_000:
                if t <= a + 4 * 3600_000:
                    soft.append((t, "手表摘了（之后没心率）"))
                break
        soft = [x for x in soft if g1 - x[0] >= 3 * 3600_000]
        if soft:
            t, why_s = max(soft)
            g0 = t
            why.append(f"{clock_of(t)} {why_s}")
        conn = db.execute("select t_ms, s from phone where kind='conn' and t_ms>=? and t_ms<? order by t_ms", (g0, g1)).fetchall()
        plug = next((t for t, sx in conn if '"charging"' in (sx or "") and t <= g0 + 3 * 3600_000 and t < a + 4 * 3600_000), None)
        if plug:
            g0 = plug
            why.append(f"{clock_of(plug)} 手机插上充电")
        unplug = [t for t, sx in conn if '"unplugged"' in (sx or "") and t >= max(g0, a + 5 * 3600_000) and g1 - t <= 2 * 3600_000]
        if unplug:
            g1 = unplug[-1]
            why.append(f"{clock_of(g1)} 拔下充电")
        else:
            why.append(f"{clock_of(g1)} 第一次{'说话' if wake_by == '说话' else wake_by}")
        out = {"a": g0, "b": g1, "asleep_min": round((g1 - g0) / 60000), "stages": {}, "wake_n": None, "guess": True, "why": why}
        if not last_by and not soft and not plug:           # 晚上一点「还醒着」的证据都没有：几点睡的不知道，只留几点起的，不编
            out.update(asleep_min=None, start_unknown=True, why=["几点睡的看不出来（晚上手机一直没动，也没有心率、没人说话）"] + why[1:])
    if now >= w1 + 3600_000:                             # 那一夜早就过完了：记住，不再算
        NIGHT_CACHE[date] = out
    return out


def night_of(date):
    """date 那天早上醒的那一觉：手表记的优先，没有就按手机推算（带 guess: True）。"""
    w = watch_night(date)
    return {**w, "guess": False} if w else guess_sleep(date)


def guessed_runs(a, b):
    """/v1/day 的 sleep：手表一觉都没记到时，给和这天有交叠的推算的觉（App 显示成「推算」）。"""
    d0 = datetime.date.fromtimestamp(a / 1000)
    out = []
    for d in (d0, d0 + datetime.timedelta(days=1)):
        g = guess_sleep(d.isoformat())
        if g and not g.get("start_unknown") and g["b"] > a and g["a"] < b:
            out.append(g)
    return out


def guess_note(s):
    if not s.get("guess"):
        return None
    if LANG == "en":
        return "No watch overnight — estimated from the phone"
    return "没戴手表，按手机推算：" + "，".join(s.get("guess_why") or [])


# ---------- 0.17：本周在练（用户 12-03 定的：收藏了才算确认，一次只练一件）----------
db.executescript("""
create table if not exists habits(id integer primary key autoincrement, name text, rule text, tip text, state text, created_ms integer, started_ms integer, updated_ms integer);
create table if not exists habit_cards(card_id integer primary key, habit_id integer);
create table if not exists habit_hits(habit_id integer, day text, a_ms integer, t_ms integer, text text, scene text, primary key(habit_id, t_ms));
create table if not exists habit_runs(habit_id integer, day text, a_ms integer, sig text, n integer, primary key(habit_id, day, a_ms));
create table if not exists habit_skip(habit_id integer, t_ms integer, primary key(habit_id, t_ms));
""")
try:
    db.execute("alter table cards add column due_ms integer")          # 答应的事：什么时候要做
except sqlite3.OperationalError:
    pass
db.commit()
HABIT_BUSY = {}
HABIT_SYSTEM = """用户收藏了一张「表达」卡片，说明他想改这个说话习惯。把它归成一个可以练的习惯。
「已有的习惯」里如果有和它是同一件事的，match 写那个 id；否则 match 写 null，起一个新的。
name：12 字以内，说成要做到的样子（如「少用反问，直接说想法」）。rule：哪些话算犯了这个习惯，60 字以内，举 1–2 个典型说法。tip：下次可以怎么说，30 字以内。简体中文。
只回 JSON：{"match": 已有习惯的 id 或 null, "name": "...", "rule": "...", "tip": "..."}"""
COUNT_SYSTEM = """用户在练一个说话习惯。下面给你习惯的名字、哪些话算犯了，和一段对话（语音识别转写，有错字，可能混着旁边视频的声音）。
只看「我」说的话，找出犯了这个习惯的句子。要结合前一句别人说了什么来判断：
- 习惯说的是怎么回应对方的，就只算「我」在回应对方那句话、那个想法或做法时犯的；
- 在陈述事实、指路、说不在场的人或别的东西、回答对方的问题、开玩笑时用了类似字眼的，不算；
- 别人说的不算；拿不准的不算；宁少勿多，一句话只算一次。
只回 JSON：{"hits": [{"t": "HH:MM:SS", "text": "我的原话，40 字以内"}]}，没有就回 {"hits": []}。"""


def habit_row(hid):
    r = db.execute("select id, name, rule, tip, state, created_ms, started_ms from habits where id=?", (hid,)).fetchone()
    return dict(zip(("id", "name", "rule", "tip", "state", "created_ms", "started_ms"), r)) if r else None


def active_habit():
    r = db.execute("select id from habits where state='active' order by started_ms desc limit 1").fetchone()
    return habit_row(r[0]) if r else None


def hms_of(ms):
    return datetime.datetime.fromtimestamp(ms / 1000).strftime("%H:%M:%S")


async def count_habit(http, h, date, s, rows, sig):
    """在这一段里数一数犯了几次（只看我说的）。结果存 habit_hits，数过的段记在 habit_runs。"""
    clear = [r for r in rows if r[6] is None or r[6] >= CONF_HIDE]
    me = [r for r in clear if r[4] == "me"]
    found = []
    if len(me) >= 3:
        # 只给「我」说的每一句 + 它前面那句别人的话（上下文），80 句一批：整段两小时的车上对话一次给，推理会把输出吃光、回不出 JSON
        items, prev = [], None
        for r in clear:
            if r[4] == "me":
                items.append(([f"{hms_of(prev[1])} 别人：{prev[3]}"] if prev is not None else []) + [f"{hms_of(r[1])} 我：{r[3]}"])
                prev = None
            else:
                prev = r
        hits = []
        for k in range(0, len(items), 80):
            chunk = [ln for it in items[k:k + 80] for ln in it]
            out = await llm_json(http, COUNT_SYSTEM, json.dumps({"习惯": h["name"], "哪些算": h["rule"]}, ensure_ascii=False) + "\n\n对话（只摘了我说的话和前一句）：\n" + "\n".join(chunk), 12000)
            hits += out.get("hits") or []
        for x in hits:
            t, tx = str(x.get("t") or ""), str(x.get("text") or "")
            same = [r for r in me if hms_of(r[1]) == t]
            r = same[0] if same else max(me, key=lambda r: difflib.SequenceMatcher(None, tx, r[3]).ratio())
            if same or difflib.SequenceMatcher(None, tx, r[3]).ratio() >= 0.5:
                found.append((r[1], r[3][:80]))
    db.execute("delete from habit_hits where habit_id=? and day=? and a_ms=?", (h["id"], date, s["a"]))
    skip = {t for (t,) in db.execute("select t_ms from habit_skip where habit_id=?", (h["id"],)).fetchall()}      # 你点过「不算」的，重数也不算
    found = [(t, tx) for t, tx in found if t not in skip]
    for t, tx in dict(found).items():
        db.execute("insert or replace into habit_hits values(?,?,?,?,?,?)", (h["id"], date, s["a"], t, tx, scene_title(s)))
    db.execute("insert or replace into habit_runs values(?,?,?,?,?)", (h["id"], date, s["a"], sig, len(found)))
    db.commit()
    return len(found)


async def habit_backfill(app, hid):
    """刚开始练（或换成它）：把过去 14 天结束了的段都数一遍，这周、上周才有得比。"""
    try:
        h = habit_row(hid)
        if not h:
            return
        http, sem, now = app["http"], asyncio.Semaphore(3), int(time.time() * 1000)
        jobs = []
        for i in range(14):
            d = (datetime.date.today() - datetime.timedelta(days=i)).isoformat()
            done = {a: sg for a, sg in db.execute("select a_ms, sig from habit_runs where habit_id=? and day=?", (hid, d)).fetchall()}
            for p in scene_plan(d):
                sc = p["s"]
                if sc["private"] or p["clear"] < 5 or done.get(sc["a"]) == p["sig"] or sc["b"] > now - SCENE_DONE_MS:
                    continue
                jobs.append((d, p))
        async def one(d, p):
            async with sem:
                try:
                    await count_habit(http, h, d, p["s"], p["rows"], p["sig"])
                except Exception as e:                  # noqa: BLE001
                    log(f"习惯 {h['name']} {d} {clock_of(p['s']['a'])} 没数成：{e}")
        await asyncio.gather(*(one(d, p) for d, p in jobs))
        n = db.execute("select count(*) from habit_hits where habit_id=?", (hid,)).fetchone()[0]
        log(f"习惯「{h['name']}」补数完了：{len(jobs)} 段，一共 {n} 次")
    finally:
        HABIT_BUSY.pop(hid, None)


def kick_backfill(app, hid):
    if hid not in HABIT_BUSY and llm_key():
        HABIT_BUSY[hid] = asyncio.create_task(habit_backfill(app, hid))


async def assign_habit(app, cid):
    """收藏的「表达」卡 → 归到一个习惯（同一件事就并进去）。还没有在练的，新习惯直接开始练。"""
    try:
        if db.execute("select 1 from habit_cards where card_id=?", (cid,)).fetchone():
            return
        row = db.execute("select type, title, body, quote, better from cards where id=?", (cid,)).fetchone()
        if not row or row[0] != "express":
            return
        hs = db.execute("select id, name, rule from habits where state in ('active','queued')").fetchall()
        card = {"标题": row[1], "说明": row[2], "原话": (json.loads(row[3]) or {}).get("text") if row[3] else None, "可以这样说": row[4]}
        try:
            out = await llm_json(app["http"], HABIT_SYSTEM, json.dumps({"卡片": card, "已有的习惯": [{"id": i, "name": n, "说明": r} for i, n, r in hs]}, ensure_ascii=False), 1500)
        except Exception as e:                          # noqa: BLE001
            log(f"习惯归类没成：{e}，先用卡片标题")
            out = {}
        now = int(time.time() * 1000)
        hid = out.get("match") if out.get("match") in {i for i, _, _ in hs} else None
        if hid is None:
            st = "queued" if active_habit() else "active"
            cur = db.execute("insert into habits(name, rule, tip, state, created_ms, started_ms, updated_ms) values(?,?,?,?,?,?,?)",
                             (str(out.get("name") or row[1])[:20], str(out.get("rule") or row[2] or ""), out.get("tip") or row[4], st, now, now if st == "active" else None, now))
            hid = cur.lastrowid
            log(f"新习惯「{out.get('name') or row[1]}」（{'开始练' if st == 'active' else '排队'}）")
        db.execute("insert or replace into habit_cards values(?,?)", (cid, hid))
        db.commit()
        if habit_row(hid)["state"] == "active":
            kick_backfill(app, hid)
    except Exception as e:                              # noqa: BLE001
        log(f"习惯归类出错：{e!r}")


def unassign_card(cid):
    """取消收藏：这张卡不再算进习惯；习惯一张卡都不剩了就不练了（不自动换下一个，等你点）。"""
    r = db.execute("select habit_id from habit_cards where card_id=?", (cid,)).fetchone()
    if not r:
        return
    db.execute("delete from habit_cards where card_id=?", (cid,))
    if not db.execute("select 1 from habit_cards where habit_id=?", (r[0],)).fetchone():
        db.execute("update habits set state='dropped', updated_ms=? where id=?", (int(time.time() * 1000), r[0]))
    db.commit()


def recorded_hours(a, b):
    v = db.execute("select coalesce(sum(min(end_ms, ?2) - max(start_ms, ?1)), 0) from chunks where end_ms>?1 and start_ms<?2", (a, b)).fetchone()[0]
    return v / 3600_000


def habit_week(hid, a, b):
    """[a, b) 里犯了几次、录了多久、每 10 小时几次、多半在哪。"""
    hits = db.execute("select t_ms, text, scene from habit_hits where habit_id=? and t_ms>=? and t_ms<? order by t_ms", (hid, a, b)).fetchall()
    hours = recorded_hours(a, b)
    where = None
    if len(hits) >= 2:
        names = ["车上" if "驾乘" in (sc or "") else (sc or "").removeprefix("在").split(" · ")[0] for _, _, sc in hits]
        top = max(set(names), key=names.count)
        k = names.count(top)
        if top and k >= 2 and k / len(hits) >= 0.4:
            where = f"{k} 次在{top}"
    return {"n": len(hits), "hours": round(hours, 1), "per10": round(len(hits) / hours * 10, 1) if hours >= 1 else None, "where": where}


def habit_out(h, today):
    """在练那块：这周（最近 7 天）、上周（再往前 7 天，那几天数过才给）、最近一次原话。"""
    now = int(time.time() * 1000)
    wa, wb = day_bounds((today - datetime.timedelta(days=6)).isoformat())[0], min(now, day_bounds(today.isoformat())[1])
    pa = day_bounds((today - datetime.timedelta(days=13)).isoformat())[0]
    prev_days = db.execute("select count(distinct day) from habit_runs where habit_id=? and day>=? and day<?",
                           (h["id"], (today - datetime.timedelta(days=13)).isoformat(), (today - datetime.timedelta(days=6)).isoformat())).fetchone()[0]
    last = db.execute("select t_ms, text, day from habit_hits where habit_id=? order by t_ms desc limit 1", (h["id"],)).fetchone()
    return {"id": h["id"], "name": h["name"], "rule": h["rule"], "tip": h["tip"], "busy": h["id"] in HABIT_BUSY,
            "weeks": max(1, (now - (h["started_ms"] or now)) // (7 * 86400_000) + 1),
            "week": habit_week(h["id"], wa, wb), "prev": habit_week(h["id"], pa, wa) if prev_days >= 3 else None,
            "last": {"t": clock_of(last[0]), "day": last[2], "text": last[1]} if last else None}


def due_label(due, now):
    dt, nd = datetime.datetime.fromtimestamp(due / 1000), datetime.datetime.fromtimestamp(now / 1000)
    dd = (dt.date() - nd.date()).days
    if due < now:
        return "过期了" if dd == 0 else f"过期 {-dd} 天"
    if dd == 0:
        return "今晚" if dt.hour >= 18 else f"今天 {dt:%H:%M}"
    if dd == 1:
        return "明早" if dt.hour < 12 else "明天下午" if dt.hour < 18 else "明晚"
    if dd < 7:
        return "周" + "一二三四五六日"[dt.weekday()]
    return f"{dt.month}-{dt.day}"


TENSE_CACHE = {}


def tense_of_day(date):
    """这一天醒着、手机静止时心率最高的那一刻（比平时静坐高 20 以上才算）：(心率, 时刻) 或 None。"""
    if date in TENSE_CACHE:
        return TENSE_CACHE[date]
    a, b = day_bounds(date)
    base = base_hr()
    still = [(r["a"], r["b"]) for r in motion_runs(a + 7 * 3600_000, b) if r["kind"] == "stationary"]
    best = None
    for t, v in db.execute("select t_ms, v from hr where kind='hr' and t_ms>=? and t_ms<?", (a + 7 * 3600_000, b)).fetchall():
        if v - base >= 20 and any(x <= t < y for x, y in still) and (not best or v > best[0]):
            best = (v, t)
    if date != datetime.date.today().isoformat():
        TENSE_CACHE[date] = best
    return best


def body_week(today):
    """身体一周一句：最紧张的一刻（静坐心率最高）+ 起床时间中位数（手表的和推算的分开数）。"""
    tense = None
    for i in range(7):
        d = (today - datetime.timedelta(days=i)).isoformat()
        x = tense_of_day(d)
        if x and (not tense or x[0] > tense[0]):
            tense = (x[0], x[1], d)
    t_out = None
    if tense:
        v, t, d = tense
        sc = next((x for x in scenes_of(d) if x["a"] <= t < x["b"]), None)
        what = None
        if sc:
            j = ai_rows(d).get(sc["a"])
            what = re.split(r"[，,；;。]", (j or {}).get("body", {}).get("doing") or scene_title(sc))[0][:14]
        t_out = {"day": d, "t": clock_of(t), "hr": round(v), "base": base_hr(), "what": what}
    ends, mins, watch, guess = [], [], 0, 0
    for i in range(7):
        d = today - datetime.timedelta(days=i)
        n = night_of(d.isoformat())
        if not n:
            continue
        a = day_bounds(d.isoformat())[0]
        ends.append((n["b"] - a) // 60000)
        if n["asleep_min"] is not None:
            mins.append(n["asleep_min"])
        watch += not n["guess"]
        guess += bool(n["guess"])
    wake = None
    if ends:
        ends.sort(); mins.sort()
        m = ends[len(ends) // 2]
        wake = {"median": f"{m // 60:02d}:{m % 60:02d}", "sleep_min": mins[len(mins) // 2] if mins else None, "watch": watch, "guess": guess, "none": 7 - watch - guess}
    return {"tense": t_out, "wake": wake}


async def get_digest(req: web.Request):
    """GET /v1/digest?date=（0.17）：精炼后的总结页——本周在练 · 答应过的事 · 今天最值得看的 1 张 · 身体一周一句。"""
    date = req.query.get("date") or datetime.date.today().isoformat()
    try:
        today = datetime.date.fromisoformat(date)
    except ValueError:
        return web.json_response({"error": "date 要写成 YYYY-MM-DD"}, status=400)
    now = int(time.time() * 1000)
    h = active_habit()
    queue = [{"id": i, "name": n} for i, n in db.execute("select id, name from habits where state='queued' order by created_ms").fetchall()]
    cols = "id,day,a_ms,b_ms,scene,type,title,body,quote,better,action,score,urgent,urgent_why,ctx,state,created_ms,updated_ms"
    promises = []
    for r in db.execute(f"select {cols}, due_ms from cards where type in ('todo','followup') and state in ('new','saved') and day>=? order by coalesce(due_ms, 9e15), created_ms desc",
                        ((today - datetime.timedelta(days=14)).isoformat(),)).fetchall():
        c, due = card_out(r[:-1]), r[-1]
        if due and due < now - 3 * 86400_000:
            continue                                    # 过期 3 天还没勾：不再占地方（卡片还在，记录页能找到）
        if not due and c["day"] < (today - datetime.timedelta(days=7)).isoformat():
            continue
        c["due_ms"], c["due"] = due, due_label(due, now) if due else ("今天说的" if c["day"] == date else f'{c["day"][5:].replace("-", "-")} 说的')
        c["late"] = bool(due and due < now)
        promises.append(c)
    todays = [card_out(r) for r in db.execute(f"select {cols} from cards where day=? and state in ('new','saved') order by urgent desc, score desc, created_ms desc", (date,)).fetchall()]
    in_habit = {i for (i,) in db.execute("select card_id from habit_cards").fetchall()}       # 已经收进「在练」的卡不再当今天最值得看
    top = next((c for c in todays if c["type"] not in ("todo", "followup") and c["id"] not in in_habit), None)
    kick_think(req.app, date)
    return web.json_response({"date": date, "busy": date in AI_BUSY,
                              "practice": habit_out(h, today) if h else None, "queue": queue,
                              "saved_express": db.execute("select count(*) from cards where type='express' and state='saved'").fetchone()[0],
                              "promises": promises, "top": top, "rest": len([c for c in todays if c is not top]),
                              "body": body_week(today)}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def get_habit(req: web.Request):
    """GET /v1/habit?id=：一个习惯的详情：这周 / 上周、最近 14 天犯的每一句、来自哪几张收藏的卡。"""
    try:
        h = habit_row(int(req.query["id"]))
        assert h
    except (KeyError, ValueError, AssertionError):
        return web.json_response({"error": "没有这个习惯"}, status=404)
    out = habit_out(h, datetime.date.today())
    out["state"] = h["state"]
    out["hits"] = [{"day": d, "t": clock_of(t), "t_ms": t, "text": tx, "scene": sc} for d, t, tx, sc in
                   db.execute("select day, t_ms, text, scene from habit_hits where habit_id=? order by t_ms desc limit 40", (h["id"],)).fetchall()]
    out["cards"] = [{"id": i, "title": t, "day": d} for i, t, d in
                    db.execute("select c.id, c.title, c.day from cards c join habit_cards hc on hc.card_id=c.id where hc.habit_id=? order by c.created_ms desc", (h["id"],)).fetchall()]
    return web.json_response(out, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def post_habit_hit(req: web.Request):
    """POST /v1/habit_hit {"habit": id, "t_ms": ms}：这句不算（数错了）。删掉，以后重数也跳过它。"""
    try:
        o = await req.json()
        hid, t = int(o["habit"]), int(o["t_ms"])
    except (KeyError, ValueError, TypeError):
        return web.json_response({"error": "要 habit 和 t_ms"}, status=400)
    db.execute("delete from habit_hits where habit_id=? and t_ms=?", (hid, t))
    db.execute("insert or ignore into habit_skip values(?,?)", (hid, t))
    db.commit()
    return web.json_response({"ok": True})


async def post_habit(req: web.Request):
    """POST /v1/habits/{id} {"state": "active|queued|done|dropped"}：换成练这个（原来在练的回到排队）、练完了、不练了。"""
    try:
        hid = int(req.match_info["id"])
        st = (await req.json()).get("state")
        assert st in ("active", "queued", "done", "dropped") and habit_row(hid)
    except (ValueError, AssertionError, KeyError, TypeError):
        return web.json_response({"error": "state 只能是 active / queued / done / dropped"}, status=400)
    now = int(time.time() * 1000)
    if st == "active":
        db.execute("update habits set state='queued', updated_ms=? where state='active' and id!=?", (now, hid))
        db.execute("update habits set state='active', started_ms=?, updated_ms=? where id=?", (now, now, hid))
    else:
        db.execute("update habits set state=?, updated_ms=? where id=?", (st, now, hid))
    db.commit()
    if st == "active":
        kick_backfill(req.app, hid)
    return web.json_response({"ok": True})


async def post_fill(req: web.Request):
    """POST /v1/fill {"date","a","b","what"}：记录页「补一句」——没有记录（或推测）的那段你在干什么。存成一条标注（note = app 补），
    这段就成了你标的场景；{"date","a","clear": true} 撤掉。"""
    try:
        o = await req.json()
        day_bounds(o["date"])
        a = int(o["a"])
        if o.get("clear"):
            db.execute("delete from labels where a_ms=? and note='app 补'", (a,))
            db.commit()
            return web.json_response({"ok": True})
        b, what = int(o["b"]), str(o.get("what") or "").strip()[:30]
        assert what and 0 < a < b and b - a <= 86400_000
    except (KeyError, ValueError, TypeError, AssertionError):
        return web.json_response({"error": "要 date、a、b、what"}, status=400)
    now = int(time.time() * 1000)
    db.execute("delete from labels where a_ms=? and note='app 补'", (a,))
    db.execute("insert into labels(a_ms,b_ms,scene,people,activity,source,note,created_ms,updated_ms,wear,env,private) values(?,?,?,?,?,?,?,?,?,?,?,?)",
               (a, b, what, "[]", what, "", "app 补", now, now, "", "[]", 0))
    db.commit()
    return web.json_response({"ok": True})


def parse_frames(body: bytes):
    """[2 字节长度][Opus 帧]… → 帧的列表；包不完整回 None。"""
    frames, i = [], 0
    while i + 2 <= len(body):
        (n,) = struct.unpack_from("<H", body, i)
        i += 2
        if i + n > len(body):
            return None
        frames.append(body[i:i + n])
        i += n
    return frames


async def post_chunk(req: web.Request):
    return await get_ingest().handle_post_chunk(req)


def day_bounds(date: str):
    d = datetime.datetime.strptime(date, "%Y-%m-%d")
    return int(d.timestamp() * 1000), int((d + datetime.timedelta(days=1)).timestamp() * 1000)


def line_out(r):
    """utt 表的一行 → App 用的一句。兼容 11 列旧查询与 13 列（含 device, ver），始终输出 end_ms/device/ver。"""
    uid, s, e, text, lang, who, spk, engine, pas, flags, conf = r[:11]
    dev = r[11] if len(r) > 11 else None
    ver = r[12] if len(r) > 12 else None
    return {
        "id": uid, "t": s, "end_ms": e, "dur": e - s, "text": text, "lang": lang, "who": who, "spk": spk,
        "engine": engine, "draft": pas == 1,
        # low：这句拿不准（显示得淡）；hide：听不清（默认不显示）。定稿按可信度，初稿还没算，先按转写时的标记
        "low": conf < CONF_OK if conf is not None else any(f in (flags or "") for f in ("low_agree", "fallback", "runaway", "asr_down")),
        "hide": conf is not None and conf < CONF_HIDE, "conf": conf,
        "device": str(dev) if dev else "default",
        "ver": str(ver) if ver is not None else "0",
    }


async def get_lines(req: web.Request):
    """GET /v1/lines?from=&to=&after=&limit=（0.16）：一段时间里的原文，分页给。
    after = 上一页最后一句的「t:id」；回 next（还有就给下一页的 after，没了是 null）。
    desc=1&min_dur=：倒着取最近的几句（设置页教声音用），不分页。"""
    q = req.query
    try:
        a, b = int(q["from"]), int(q["to"])
        limit = max(1, min(1000, int(q.get("limit", 150))))
        min_dur = int(q.get("min_dur", 0))
        at, aid = (int(x) for x in q["after"].split(":")) if q.get("after") else (None, None)
    except (KeyError, ValueError):
        return web.json_response({"error": "要 from 和 to（毫秒）"}, status=400)
    cols = "id,start_ms,end_ms,text,lang,who,spk,engine,pass,flags,conf,device,ver"
    if q.get("desc") == "1":
        rows = db.execute(f"select {cols} from utt where start_ms>=? and start_ms<? and end_ms-start_ms>=? order by start_ms desc, id desc limit ?", (a, b, min_dur, limit)).fetchall()
        return web.json_response({"lines": [line_out(r) for r in rows], "next": None}, dumps=lambda o: json.dumps(o, ensure_ascii=False))
    if at is None:
        rows = db.execute(f"select {cols} from utt where start_ms>=? and start_ms<? order by start_ms, id limit ?", (a, b, limit + 1)).fetchall()
    else:
        rows = db.execute(f"select {cols} from utt where (start_ms>? or (start_ms=? and id>?)) and start_ms>=? and start_ms<? order by start_ms, id limit ?",
                          (at, at, aid, a, b, limit + 1)).fetchall()
    more = len(rows) > limit
    rows = rows[:limit]
    return web.json_response({"lines": [line_out(r) for r in rows], "next": f"{rows[-1][1]}:{rows[-1][0]}" if more and rows else None},
                             dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def get_day(req: web.Request):
    date = req.query.get("date") or datetime.date.today().isoformat()
    try:
        a, b = day_bounds(date)
    except ValueError:
        return web.json_response({"error": "date 要写成 YYYY-MM-DD"}, status=400)
    # 这一天的数据有没有变过：App 每几秒问一次，带着上次的 rev，没变就只回一句「一样」，省流量
    # rev 只给一个短指纹（0.15）：拼起来的原串已经两百多字节，0.12 及以前的 App 按「不到 200 字节」认「一样」，会误报连不上
    rev = hashlib.sha1("-".join(str(x) for x in db.execute("""select
        (select count(*)||'.'||coalesce(max(id),0)||'.'||coalesce(sum(who='me'),0)||'.'||coalesce(sum(length(text)),0) from utt where start_ms>=?1 and start_ms<?2),
        (select count(*)||'.'||coalesce(max(t_ms),0)||'.'||count(name) from track where t_ms>=?1 and t_ms<?2),
        (select count(*) from hr where t_ms>=?1 and t_ms<?2),
        (select count(*)||'.'||coalesce(sum(pass=1),0)||'.'||coalesce(sum(conf<0.5),0)||'.'||coalesce(sum(conf<0.7),0) from utt where start_ms>=?1 and start_ms<?2),
        (select count(*) from sound where start_ms>=?1 and start_ms<?2),
        (select coalesce(max(end_ms),0) from chunks where start_ms>=?1 and start_ms<?2),
        (select count(*)||'.'||coalesce(max(t_ms),0) from motion where t_ms>=?1 and t_ms<?2),
        (select count(*)||'.'||coalesce(max(created_ms),0) from scene_ai where day=?3),
        (select count(*)||'.'||coalesce(max(created_ms),0) from scene_sum where day=?3),
        (select count(*)||'.'||coalesce(max(created_ms),0) from scene_fb where day=?3),
        (select coalesce(max(created_ms),0) from day_ai where day=?3),
        (select count(*) from marks where t_ms>=?1 and t_ms<?2),
        (select count(*)||'.'||coalesce(max(t_ms),0) from health where end_ms>=?1 - 57600000 and t_ms<?2),
        (select count(*)||'.'||coalesce(max(t_ms),0) from phone where t_ms>=?1 and t_ms<?2),
        (select count(*)||'.'||coalesce(sum(length(title)),0) from cal where b_ms>?1 and a_ms<?2),
        (select count(*)||'.'||coalesce(max(updated_ms),0) from cards where day=?3),
        (select count(*)||'.'||coalesce(max(updated_ms),0) from labels where b_ms>?1 and a_ms<?2),
        (select count(*)||'.'||coalesce(max(created_ms),0) from scene_v5 where day=?3),
        (select count(*)||'.'||coalesce(max(updated_ms),0) from sparks where day=?3)""", (a, b, date)).fetchone() + (get_ingest().day_queue_rev(a, b),)).encode()).hexdigest()[:20]
    if req.query.get("rev") == rev:
        return web.json_response({"same": True, "rev": rev})
    rows = db.execute("select id,start_ms,end_ms,text,lang,who,spk,engine,pass,flags,conf,device,ver from utt where start_ms>=? and start_ms<? order by start_ms, id", (a, b)).fetchall()
    # 0.16：lite=1 时每段只给句数，不带原文（一天的原文占了九成流量：12-02 是 374 KB 里的 302 KB）；原文由 /v1/lines 分页取
    lite = req.query.get("lite") == "1"
    segs = []
    for r in rows:
        uid, s, e, who, spk, conf = r[0], r[1], r[2], r[5], r[6], r[10]
        if not segs or s - segs[-1]["end_ms"] > SEG_GAP_MS:
            segs.append({"start_ms": s, "end_ms": e, "lines": [], "n": 0, "n_clear": 0, "n_mine": 0, "talk_ms": 0, "_spk": set()})
        g = segs[-1]
        g["end_ms"] = e
        hide = conf is not None and conf < CONF_HIDE
        g["n"] += 1
        if not hide:
            g["n_clear"] += 1
            g["talk_ms"] += e - s
            g["n_mine"] += who == "me"
            if who != "me":
                g["_spk"].add(spk or 0)
        if not lite:
            g["lines"].append(line_out(r))
    for g in segs:
        g["n_others"] = len(g.pop("_spk"))
    loc = db.execute("select t_ms,lat,lon,name,hacc from track where t_ms>=? and t_ms<? order by t_ms", (a - 6 * 3600_000, b)).fetchall()
    hr = db.execute("select t_ms,v from hr where kind='hr' and t_ms>=? and t_ms<? order by t_ms", (a, b)).fetchall()
    hrv = db.execute("select t_ms,v from hr where kind='hrv' and t_ms>=? and t_ms<? order by t_ms", (a - 1800_000, b + 1800_000)).fetchall()
    loc_t, named = [x[0] for x in loc], [x for x in loc if x[3]]
    named_t, hr_t, hrv_t = [x[0] for x in named], [x[0] for x in hr], [x[0] for x in hrv]
    for g in segs:                                   # 每一段：当时在哪、心率多少
        i, j = bisect.bisect_right(loc_t, g["end_ms"]), bisect.bisect_right(named_t, g["end_ms"])
        g["place"] = named[j - 1][3] if j else None
        g["lat"], g["lon"] = (loc[i - 1][1], loc[i - 1][2]) if i else (None, None)
        near = [v for _, v in hr[bisect.bisect_left(hr_t, g["start_ms"] - 120_000):bisect.bisect_right(hr_t, g["end_ms"] + 120_000)]]
        g["hr"] = round(sum(near) / len(near)) if near else None
        g["hrs"] = [round(v) for v in near[::max(1, len(near) // 60)]]
        nv = [v for _, v in hrv[bisect.bisect_left(hrv_t, g["start_ms"] - 1800_000):bisect.bisect_right(hrv_t, g["end_ms"] + 1800_000)]]
        g["hrv"] = round(sum(nv) / len(nv)) if nv else None
    places = []
    for t, la, lo, name, _acc in loc:
        if not name:                                    # 地名没查到的那一次，算作还在原地
            continue
        if t >= a and (not places or places[-1]["name"] != name):
            places.append({"t": t, "lat": la, "lon": lo, "name": name})
    ch = db.execute("select count(*), coalesce(sum(end_ms-start_ms),0), coalesce(sum(lost),0), max(end_ms), coalesce(sum(bytes),0) from chunks where start_ms>=? and start_ms<?", (a, b)).fetchone()
    today = [x for x in loc if x[0] >= a]
    good = [x for x in today if x[4] is None or x[4] <= 65]                # 误差太大的点不算进路程
    km = sum(km_between(p[1:3], q[1:3]) for p, q in zip(good, good[1:]))
    sent = {"audio": ch[4], "track": 0, "hr": 0}
    sent.update({k: v for k, v in db.execute("select kind, bytes from ingest where day=?", (date,)).fetchall()})
    acts, sound_ms = acts_of(a, b)
    cache, judged, fbs = sum_rows(date), ai_rows(date), fb_rows(date)
    cd = cov_data(a, b)
    ncards = dict(db.execute("select a_ms, count(*) from cards where day=? and state in ('new','saved') group by a_ms", (date,)).fetchall())
    v5rows = {r[0]: json.loads(r[1]) for r in db.execute("select a_ms, body from scene_v5 where day=?", (date,)).fetchall()}
    nsp = dict(db.execute("select a_ms, count(*) from sparks where day=? and status in ('recent','rescued') group by a_ms", (date,)).fetchall())
    scenes = []
    for x in scenes_of(date, [[g["start_ms"], g["end_ms"]] for g in segs]):
        c = cache.get(x["a"])
        cv = scene_cov(x, cd)
        tr = trust_of(x, cv)
        scenes.append({"a": x["a"], "b": x["b"], "scene": x["scene"], "place": x["place"], "title": scene_title(x), "source": x["source"], "mode": x.get("mode"),
                       "ai": c["body"]["title"] if c and not x["private"] else None,
                       # 0.13：AI 判断、总结、你点过的对 / 不对（旧 App 不认这几个字段，不影响）
                       "judge": honest((judged.get(x["a"]) or {}).get("body"), tr, x) if not x["private"] else None,
                       "summ": c["body"] if c and not x["private"] else None, "fb": fbs.get(x["a"]),
                       # 0.15：覆盖、标签、缺了的原因、这段有几张卡片、是不是你补的
                       "cov": cv, "trust": tr, "why": guess_note(x) or why_missing(x, cv, tr, cd), "cards": ncards.get(x["a"], 0), "filled": bool(x.get("filled")),
                       "guess": bool(x.get("guess")),
                       # 0.18（v5 今日页）：做得好 / 可改进 / 代表性原话 / 压力分 / 这段出了几条灵感（旧 App 不认，不影响）
                       "v5": v5_of(v5rows.get(x["a"]), x, hr, hr_t, nsp.get(x["a"], 0)) if not x["private"] else None})
    dayai = db.execute("select body from day_ai where day=?", (date,)).fetchone()
    if date != datetime.date.today().isoformat() and (any(x["judge"] is None and x["b"] - x["a"] >= 3 * 60_000 for x in scenes) or (not dayai and any(x["judge"] for x in scenes))):
        kick_think(req.app, date)                       # 翻看以前的一天：还没分析过的段在后台补上
    mruns = motion_runs(a, b)
    motion_ms = {}
    for r in mruns:
        motion_ms[r["kind"]] = motion_ms.get(r["kind"], 0) + r["b"] - r["a"]
    return web.json_response({"date": date, "rev": rev, "acts": acts, "scenes": scenes, "day_ai": json.loads(dayai[0]) if dayai else None, "base_hr": base_hr(),
                              "marks": [t for (t,) in db.execute("select t_ms from marks where t_ms>=? and t_ms<? order by t_ms", (a, b)).fetchall()], "motion": mruns,
                              # 0.14：手表的睡眠 / 锻炼、日历、Wi-Fi、全天的日照和噪音（旧 App 不认，不影响）
                              "sleep": sleep_runs(a, b) or guessed_runs(a, b), "workouts": workouts(a, b), "cal": cal_events(a, b), "wifi": phone_runs("wifi", a, b), "extra": extra_signals(a, b),
                              "lanes": lanes_of(cd, wake_of(a, b)), "vs_usual": vs_usual(date), "gaps": day_gaps(date, cd),
                              "cards_new": db.execute("select count(*) from cards where day=? and state='new'", (date,)).fetchone()[0], "motion_ms": motion_ms, "sound_ms": sound_ms, "stays": stays_of([x for x in loc if x[4] is None or x[4] <= 100], a, b), "segments": segs, "sentences": len(rows), "unclear": sum(1 for r in rows if r[10] is not None and r[10] < CONF_HIDE),
                              "recorded_ms": ch[1], "speech_ms": sum(r[2] - r[1] for r in rows), "mine": sum(1 for r in rows if r[5] == "me"),
                              "chunks": ch[0], "lost_frames": ch[2], "last_ms": ch[3], "places": places,
                              "sent": sent, "sent_bytes": sum(sent.values()), "track_n": len(today), "track_km": round(km, 2),
                              "track": [{"t": x[0], "lat": x[1], "lon": x[2]} for x in thin(good or today, 800)],
                              "hr_avg": round(sum(v for _, v in hr) / len(hr)) if hr else None, "hr_n": len(hr),
                              "hr": [{"t": t, "bpm": v} for t, v in thin(hr, 300)]}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


OTHER_NAMES = (("vehicle", "车里"), ("car", "车里"), ("bus", "车里"), ("train", "车里"), ("subway", "地铁"), ("aircraft", "飞机"), ("typing", "打字"), ("keyboard", "打字"),
               ("water", "水声"), ("dishes", "锅碗"), ("cutlery", "锅碗"), ("frying", "做饭"), ("chopping", "做饭"), ("television", "电视"), ("wind", "风声"),
               ("walk", "走路"), ("footsteps", "走路"), ("run", "走路"), ("cat", "猫"), ("purr", "猫"), ("meow", "猫"), ("dog", "狗"), ("snoring", "打呼"), ("breathing", "呼吸声"),
               ("laughter", "笑声"), ("cough", "咳嗽"), ("door", "开关门"), ("rain", "雨声"), ("applause", "掌声"), ("crowd", "人群"), ("chewing", "吃东西"), ("toilet", "卫生间"))
def acts_of(a, b):
    """这一天「在干什么」：把 10 秒一包的声音类型连成一段一段。回 (段落, 每种一共多少毫秒)。"""
    runs, total = [], {}
    for s, e, sp, mu, top, dbv in db.execute("select start_ms,end_ms,speech,music,top,db from sound where start_ms>=? and start_ms<? order by start_ms", (a, b)).fetchall():
        k = kind_of(sp, mu, top, dbv)
        total[k] = total.get(k, 0) + e - s
        if runs and runs[-1]["kind"] == k and s - runs[-1]["b"] <= 15_000:
            runs[-1]["b"] = e
            runs[-1]["tops"].append(top)
        else:
            runs.append({"a": s, "b": e, "kind": k, "tops": [top]})
    i = 1
    while i < len(runs) - 1:                            # 夹在两段同类中间的一小包（不到 15 秒）：并进去
        p, c, n = runs[i - 1], runs[i], runs[i + 1]
        if c["b"] - c["a"] < 15_000 and p["kind"] == n["kind"] and c["a"] - p["b"] <= 2000 and n["a"] - c["b"] <= 2000:
            p["b"], p["tops"] = n["b"], p["tops"] + n["tops"]
            del runs[i:i + 2]
        else:
            i += 1
    for r in runs:
        tops = r.pop("tops")
        if r["kind"] == "other":
            top = max(set(tops), key=tops.count).lower() if tops else ""
            r["label"] = next((zh for en, zh in OTHER_NAMES if en in top), None)
    return runs, total


def thin(rows, n):
    """最多留 n 条，均匀地抽；最后一条一定留着（那是「现在」）。"""
    if len(rows) <= n:
        return rows
    out = rows[::len(rows) // n + 1]
    return out if out[-1] is rows[-1] else out + [rows[-1]]


def stays_of(pts, a, b):
    """从轨迹里找出「停留」：在 120 米内待满 5 分钟算一次。pts 是按时间排好的 (时间, 纬度, 经度, 地名, 误差)。
    停下后手机不再报点，所以一次停留常常只有头尾几个点；下一个点离得不远（500 米内）时，认为是那时才离开的。"""
    out, i, n = [], 0, len(pts)
    while i < n:
        j = i + 1
        while j < n and km_between(pts[i][1:3], pts[j][1:3]) < 0.12:
            j += 1
        end = pts[j - 1][0]
        if j < n and km_between(pts[j - 1][1:3], pts[j][1:3]) < 0.5:
            end = pts[j][0]
        if end - pts[i][0] >= 300_000:
            inside = pts[i:j]
            names = [p[3] for p in inside if p[3]]
            if not names:                               # 这次停留里没查到地名：借附近 150 米内别的点的
                near = [(km_between(pts[i][1:3], p[1:3]), p[3]) for p in pts if p[3]]
                names = [min(near)[1]] if near and min(near)[0] < 0.15 else []
            if end > a and pts[i][0] < b:
                out.append({"a": max(a, pts[i][0]), "b": min(b, end), "lat": sum(p[1] for p in inside) / len(inside), "lon": sum(p[2] for p in inside) / len(inside),
                            "name": max(set(names), key=names.count) if names else None, "open": j >= n})
            i = j
        else:
            i += 1
    return out


async def get_days(_req):
    """哪些天有数据（日历用）：每天几句话、录了多久、多少个轨迹点、多少条心率。"""
    out, day = {}, "date(%s/1000,'unixepoch','localtime')"
    for key, q in (("sentences", f"select {day % 'start_ms'}, count(*) from utt group by 1"),
                   ("recorded_ms", f"select {day % 'start_ms'}, sum(end_ms-start_ms) from chunks group by 1"),
                   ("track", f"select {day % 't_ms'}, count(*) from track group by 1"),
                   ("hr", f"select {day % 't_ms'}, count(*) from hr where kind='hr' group by 1")):
        for d, n in db.execute(q).fetchall():
            out.setdefault(d, {})[key] = n
    return web.json_response({"days": out})


def num(x, k):
    v = x.get(k)
    return None if v is None else float(v)


def put_track(device, pts):
    rows = [(device, int(x["t"]), float(x["lat"]), float(x["lon"]), num(x, "alt"), num(x, "hacc") if "hacc" in x else num(x, "acc"), num(x, "vacc"),
             num(x, "speed"), num(x, "course"), x.get("name") or None) for x in pts]
    db.executemany("insert or replace into track values(?,?,?,?,?,?,?,?,?,?)", rows)
    return len(rows)


def put_hr(samples):
    rows = [(x.get("kind", "hr"), int(x["t"]), int(x.get("end") or x["t"]), float(x["v"]), x.get("motion"), x.get("src") or "") for x in samples]
    if any(r[0] not in ("hr", "hrv") for r in rows):
        raise ValueError("kind")
    db.executemany("delete from hr where kind=? and t_ms=? and src=''", [(r[0], r[1]) for r in rows if r[5]])     # 老版本传过的同一条，换成带来源的
    db.executemany("insert or replace into hr values(?,?,?,?,?,?)", rows)
    return len(rows)


async def post_track(req: web.Request):
    """轨迹单独传：{"device", "points": [{"t","lat","lon","alt","hacc","vacc","speed","course","name"}]}，重传不会重复。"""
    body = await req.read()
    try:
        o = json.loads(body)
        device = str(o.get("device") or "phone")
        n = put_track(device, o["points"])
    except (KeyError, ValueError, TypeError):
        db.rollback()
        return web.json_response({"error": "格式不对"}, status=400)
    keep_raw("track", device, body, n)
    db.commit()
    return web.json_response({"ok": True, "n": n})


MOTION_KINDS = ("stationary", "walking", "running", "cycling", "automotive", "unknown")
MOVING = {"walking": "走路", "running": "跑步", "cycling": "骑车", "automotive": "驾乘"}     # 驾乘：在车里，分不出是开车还是坐车


async def post_motion(req: web.Request):
    """移动方式单独传：{"device", "events": [{"t", "kind", "conf"}]}，kind 是 stationary / walking / running / cycling / automotive / unknown，
    conf 0–2（苹果的低 / 中 / 高）。一条从 t 起算，到下一条为止。重传不会重复（同一时刻的换成新的）。"""
    body = await req.read()
    try:
        o = json.loads(body)
        device = str(o.get("device") or "phone")
        rows = [(device, int(e["t"]), e["kind"] if e["kind"] in MOTION_KINDS else "unknown", int(e.get("conf") or 0)) for e in o["events"]]
        db.executemany("insert or replace into motion values(?,?,?,?)", rows)
    except (KeyError, ValueError, TypeError):
        db.rollback()
        return web.json_response({"error": "格式不对"}, status=400)
    keep_raw("motion", device, body, len(rows))
    db.commit()
    return web.json_response({"ok": True, "n": len(rows)})


def motion_runs(a, b):
    """[a, b) 里的移动方式，连成一段一段：[{a, b, kind}]。一条最多算到下一条或 6 小时（手机关机、没电时不会一直拖着）。
    不到 1 分钟、夹在两段同类中间的并进去；unknown 和把握度低的静止不要。"""
    ev = db.execute("select t_ms, kind, conf from motion where t_ms<? and t_ms>=? order by t_ms", (b, a - 6 * 3600_000)).fetchall()
    # 0.14.1：最后一条只算到手机最后一次传来东西后 10 分钟。以前一直拖到现在：App 11 点后没再传，「驾乘」就被算成了 6 小时。
    # 0.11 起的 App 每 10 分钟补一条「还是这样」，所以 App 活着时这里不会断。
    alive = (db.execute("select max(ms) from rx where kind in ('motion','track','hr','health','phone')").fetchone() or (None,))[0]
    tail = min(b, int(time.time() * 1000), (alive or int(time.time() * 1000)) + 10 * 60_000)
    runs = []
    for i, (t, k, c) in enumerate(ev):
        end = min(ev[i + 1][0] if i + 1 < len(ev) else tail, t + 6 * 3600_000)
        lo, hi = max(a, t), min(b, end)
        if hi <= lo or k == "unknown":
            continue
        if runs and runs[-1]["kind"] == k and lo - runs[-1]["b"] <= 60_000:
            runs[-1]["b"] = hi
        else:
            runs.append({"a": lo, "b": hi, "kind": k})
    i = 1
    while i < len(runs) - 1:                            # 走路中间夹了 20 秒的静止（等红灯）：并掉
        p, c, n = runs[i - 1], runs[i], runs[i + 1]
        if c["b"] - c["a"] < 60_000 and p["kind"] == n["kind"]:
            p["b"] = n["b"]; del runs[i:i + 2]
        else:
            i += 1
    return runs


def motion_mode(runs, a, b):
    """这段时间主要是怎么在动：走路 / 跑步 / 骑车 / 坐车 里最多的那种（至少 2 分钟）。"""
    ms = {}
    for r in runs:
        if r["kind"] in MOVING:
            o = min(b, r["b"]) - max(a, r["a"])
            if o > 0:
                ms[r["kind"]] = ms.get(r["kind"], 0) + o
    k = max(ms, key=ms.get) if ms else None
    return k if k and ms[k] >= 120_000 else None


async def post_hr(req: web.Request):
    """心率单独传：{"device", "samples": [{"kind": "hr"|"hrv", "t", "end", "v", "motion", "src"}]}，重传不会重复。"""
    body = await req.read()
    try:
        o = json.loads(body)
        n = put_hr(o["samples"])
    except (KeyError, ValueError, TypeError):
        db.rollback()
        return web.json_response({"error": "格式不对"}, status=400)
    keep_raw("hr", str(o.get("device") or "phone"), body, n)
    db.commit()
    return web.json_response({"ok": True, "n": n})


def span(req):
    """?date=YYYY-MM-DD（一天）或 ?from=&to=（毫秒）。"""
    if "from" in req.query:
        return int(req.query["from"]), int(req.query.get("to") or time.time() * 1000)
    return day_bounds(req.query.get("date") or datetime.date.today().isoformat())


async def get_track(req: web.Request):
    """一段时间里全部的轨迹点，一个不少（分析、导出用）。"""
    try:
        a, b = span(req)
    except ValueError:
        return web.json_response({"error": "date 要写成 YYYY-MM-DD"}, status=400)
    keys = ("t", "lat", "lon", "alt", "hacc", "vacc", "speed", "course", "name", "device")
    rows = db.execute("select t_ms,lat,lon,alt,hacc,vacc,speed,course,name,device from track where t_ms>=? and t_ms<? order by t_ms", (a, b)).fetchall()
    return web.json_response({"n": len(rows), "points": [dict(zip(keys, r)) for r in rows]}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def get_hr(req: web.Request):
    """一段时间里全部的心率 / 心率变异样本。"""
    try:
        a, b = span(req)
    except ValueError:
        return web.json_response({"error": "date 要写成 YYYY-MM-DD"}, status=400)
    keys = ("kind", "t", "end", "v", "motion", "src")
    rows = db.execute("select kind,t_ms,end_ms,v,motion,src from hr where t_ms>=? and t_ms<? order by t_ms", (a, b)).fetchall()
    return web.json_response({"n": len(rows), "samples": [dict(zip(keys, r)) for r in rows]}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def post_context(req: web.Request):
    """0.3 及更早的 App 用的老接口：位置和心率混在一起传。收下后放进新的两张表。"""
    body = await req.read()
    try:
        o = json.loads(body)
        n = put_track("legacy", o.get("loc", []))
        m = put_hr([{"kind": "hr", "t": x["t"], "v": x["bpm"]} for x in o.get("hr", [])] + [{"kind": "hrv", "t": x["t"], "v": x["ms"]} for x in o.get("hrv", [])])
    except (KeyError, ValueError, TypeError):
        db.rollback()
        return web.json_response({"error": "格式不对"}, status=400)
    if n:
        keep_raw("track", "legacy", body, n)
    if m:
        keep_raw("hr", "legacy", body, m)
    db.commit()
    return web.json_response({"ok": True, "n": n + m})


async def post_molo_client_status(req: web.Request):
    return await get_ingest().handle_post_client_status(req)


async def get_molo_readiness(req: web.Request):
    q = req.query
    raw_from = q.get("from", "")
    raw_to = q.get("to", "")
    if not (
        0 < len(raw_from) <= 16
        and raw_from.isascii()
        and raw_from.isdigit()
        and 0 < len(raw_to) <= 16
        and raw_to.isascii()
        and raw_to.isdigit()
    ):
        return web.json_response({"error": "invalid_from_to"}, status=400)
    from_ms = int(raw_from)
    to_ms = int(raw_to)
    stage = str(q.get("stage") or "").strip()
    date_str = str(q.get("date") or "").strip()
    if stage and stage not in ("work_base", "evening_base", "late_delta", "correction_delta"):
        return web.json_response({"error": "invalid_stage"}, status=400)
    if date_str:
        if len(date_str) != 10:
            return web.json_response({"error": "invalid_date"}, status=400)
        try:
            datetime.date.fromisoformat(date_str)
        except ValueError:
            return web.json_response({"error": "invalid_date"}, status=400)
    if from_ms < 0 or to_ms <= from_ms or to_ms > molo_ingest.MAX_START_MS or (to_ms - from_ms) > molo_ingest.MAX_READINESS_SPAN_MS:
        return web.json_response({"error": "invalid_interval_bounds"}, status=400)
    if date_str:
        start_d = datetime.datetime.fromtimestamp(from_ms / 1000).astimezone().date().isoformat()
        end_d = datetime.datetime.fromtimestamp(max(from_ms, to_ms - 1) / 1000).astimezone().date().isoformat()
        if start_d != date_str or end_d != date_str:
            return web.json_response({"error": "date_interval_mismatch"}, status=400)
    dev_param = q.get("device")
    dev_clean = None
    if dev_param is not None and dev_param != "":
        dev_clean = molo_ingest._validate_device(dev_param)
        if not dev_clean:
            return web.json_response({"error": "invalid_device"}, status=400)
    http_cli = req.app.get("http")
    if http_cli is None:
        asr_ok = False
    else:
        try:
            async with http_cli.get(f"{ASR}/health", timeout=aiohttp.ClientTimeout(total=2)) as r:
                asr_ok = r.status == 200
        except (aiohttp.ClientError, asyncio.TimeoutError):
            asr_ok = False
    rebuild = STATE.get("rebuild")
    rebuilding = isinstance(rebuild, dict) and bool(rebuild.get("running"))
    # P0-01: HTTP API NEVER trusts client-supplied hard_fallback=1; server enforces stage + date wall-clock eligibility!
    res = get_ingest().get_interval_readiness(
        from_ms,
        to_ms,
        asr_ok=asr_ok,
        rebuild_running=rebuilding,
        device=dev_clean,
        stage=stage,
        date_str=date_str,
        enforce_server_fallback=True,
    )
    return web.json_response(res, dumps=lambda o: json.dumps(o, ensure_ascii=False), headers={"Cache-Control": "no-store"})


async def get_molo_reviews(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_list_reviews(req)


async def get_molo_review(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_get_review(req)


async def get_molo_playbooks(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_get_playbooks(req)


async def post_molo_playbook_action(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_playbook_action(req)


async def post_molo_todo_action(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_todo_action(req)


async def post_molo_review_rerun(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_rerun_review(req)


async def get_molo_jobs(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_list_jobs(req)


async def get_molo_marks(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_list_marks(req)


async def post_molo_marks(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_upsert_mark(req)


async def post_molo_marks_delete(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_delete_mark(req)


async def get_molo_speakers(req: web.Request):
    import molo_review_api
    asr_sp = None
    try:
        async with req.app["http"].get(f"{ASR}/v1/speakers", timeout=aiohttp.ClientTimeout(total=3)) as r:
            if r.status == 200:
                asr_sp = (await r.json()).get("speakers", [])
    except Exception:
        asr_sp = None
    return await molo_review_api.handle_list_speakers(req, asr_speakers=asr_sp)


async def post_molo_speakers(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_upsert_speaker(req)


async def post_molo_speakers_delete(req: web.Request):
    import molo_review_api

    async def _del_asr(speaker_id: str):
        async with req.app["http"].delete(f"{ASR}/v1/speakers/{speaker_id}") as r:
            txt = await r.text()
            if r.status not in (200, 404):
                return False, f"asr_status_{r.status}:{txt[:120]}"
        db.execute("update utt set who='other', score=null, ver=? where who=?", (new_utt_ver(), speaker_id))
        db.commit()
        return True, "ok"

    return await molo_review_api.handle_delete_speaker(req, delete_asr_fn=_del_asr)


async def post_molo_speaker_enroll(req: web.Request):
    import molo_review_api
    try:
        o = await req.json()
        speaker_id = str(o.get("speaker_id") or "").strip()
        if not molo_review_api.SPEAKER_ID_RE.match(speaker_id):
            return web.json_response({"error": "invalid_speaker_id"}, status=400)
        pcm = voice_audio(o)
    except (KeyError, ValueError, TypeError):
        return web.json_response({"error": "要 speaker_id 与 start_ms+end_ms 或 ids"}, status=400)
    if len(pcm) < RATE * 2:
        return web.json_response({"error": "这段语音不到 2 秒，建议多选几句清晰原声"}, status=400)
    async with req.app["http"].post(
        f"{ASR}/v1/speakers/{speaker_id}?sr={RATE}" + ("&replace=1" if o.get("replace") else ""),
        data=pcm.tobytes(),
        headers={"Content-Type": "application/octet-stream"},
    ) as r:
        out = await r.json()
        if r.status != 200:
            return web.json_response(out, status=r.status, dumps=lambda x: json.dumps(x, ensure_ascii=False))
    if speaker_id == ME:
        STATE["me"] = True
    display_name = str(o.get("display_name") or "").strip()
    if display_name:
        await molo_review_api._run_bounded(
            "write",
            molo_review_api._sync_upsert_speaker,
            {
                "speaker_id": speaker_id,
                "display_name": display_name[:40],
                "relation": str(o.get("relation") or "other"),
                "persona_note": str(o.get("persona_note") or "")[:600],
                "voice_enrolled": True,
            },
            timeout_sec=15.0,
        )
    now_t = int(time.time() * 1000)
    req.app["tasks"].add(t := asyncio.create_task(relabel(req.app, max(0, now_t - 7 * 86400_000), now_t)))
    t.add_done_callback(req.app["tasks"].discard)
    return web.json_response({"ok": True, "speaker_id": speaker_id, **out}, dumps=lambda x: json.dumps(x, ensure_ascii=False))


async def get_molo_periodic(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_list_periodic(req)


async def post_molo_periodic_generate(req: web.Request):
    import molo_review_api
    return await molo_review_api.handle_generate_periodic(req)


async def get_status(req: web.Request):
    last = db.execute("select max(end_ms) from chunks").fetchone()[0]
    last_rx_row = db.execute("select start_ms from chunks order by received_ms desc limit 1").fetchone()
    last_rx_audio_start = last_rx_row[0] if last_rx_row else None
    q = get_ingest().status_summary()
    return web.json_response({"ok": True, "version": VERSION, "uptime_s": int(time.time() - STATS["started"]), "chunks": STATS["chunks"],
                              "sentences": STATS["utt"], "skipped": STATS["skipped"], "final": STATS["final"], "last_ms": last,
                              "last_audio_ms": last, "last_received_audio_start_ms": last_rx_audio_start,
                              "now_ms": int(time.time() * 1000), "rebuild": STATE["rebuild"],
                              **q, "ingest": q})


async def health(_req):
    return web.json_response({"ok": True, "service": "yuyin", "version": VERSION})


async def get_config(req: web.Request):
    cfg = app_config()
    return web.json_response({"service": "yuyin", "version": VERSION, "endpoints": cfg.get("endpoints", []), "engine": cfg.get("engine", "accurate"),
                              "retain_days": cfg.get("retain_days"), "voice": {"enrolled": await refresh_me(req.app["http"])},
                              "ai": ai_conf(), "focus": focus_prefs(), "model": LLM_MODEL, "card_prefs": dict(db.execute("select type, ignores from card_prefs").fetchall())},
                             dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def post_settings(req: web.Request):
    try:
        o = await req.json()
        cfg = app_config()
        if "engine" in o:
            if o["engine"] not in ("accurate", "fast"):
                raise ValueError
            cfg["engine"] = o["engine"]
        if "retain_days" in o:
            cfg["retain_days"] = max(1, int(o["retain_days"])) if o["retain_days"] else None
        if "ai" in o:
            cfg["ai"] = {**(cfg.get("ai") or {}), **{k: bool(v) for k, v in dict(o["ai"]).items() if k in ("every", "gate", "learn", "clear")}}
    except (ValueError, TypeError):
        return web.json_response({"error": "engine 是 accurate / fast；retain_days 是天数或 null"}, status=400)
    save_config(cfg)
    log("设置改了：", {k: cfg.get(k) for k in ("engine", "retain_days", "ai")})
    return web.json_response({"ok": True, "engine": cfg.get("engine", "accurate"), "retain_days": cfg.get("retain_days"), "ai": ai_conf()})


# ---------- 配对：一次性的码换这台手机自己的钥匙 ----------
async def post_pair_new(req: web.Request):
    minutes = min(1440, max(1, int(req.query.get("minutes", 60))))
    code = secrets.token_urlsafe(18)
    db.execute("insert into pair_codes(code, expires_ms) values(?,?)", (code, int((time.time() + minutes * 60) * 1000)))
    db.commit()
    return web.json_response({"code": code, "minutes": minutes})


async def post_pair(req: web.Request):
    ip = client_ip(req)
    try:
        o = await req.json()
        code, name = str(o["code"]), str(o.get("name") or "iPhone")[:60]
    except (KeyError, ValueError, TypeError):
        return web.json_response({"error": "要 code"}, status=400)
    row = db.execute("select expires_ms, used from pair_codes where code=?", (code,)).fetchone()
    if not row or row[1] or row[0] < time.time() * 1000:
        note_fail(ip, "配对码不对或过期：")
        return web.json_response({"error": "配对码不对，或者过期了"}, status=403)
    token = secrets.token_hex(24)
    db.execute("update pair_codes set used=1 where code=?", (code,))
    cur = db.execute("insert into devices(name, token_hash, created_ms) values(?,?,?)", (name, hashlib.sha256(token.encode()).hexdigest(), int(time.time() * 1000)))
    db.commit()
    load_devices()
    log(f"配对了一台手机：{name}（编号 {cur.lastrowid}）", ip)
    return web.json_response({"token": token, "device_id": cur.lastrowid, "endpoints": app_config().get("endpoints", [])}, dumps=lambda x: json.dumps(x, ensure_ascii=False))


async def get_devices(_req):
    rows = db.execute("select id, name, created_ms, revoked, coalesce(role, 'capture'), bound_client_device from devices order by id").fetchall()
    return web.json_response(
        {"devices": [{"id": i, "name": n, "created_ms": c, "revoked": bool(r), "role": role, "bound_client_device": bound}
                     for i, n, c, r, role, bound in rows]},
        dumps=lambda x: json.dumps(x, ensure_ascii=False),
    )


async def post_bind_device(req: web.Request):
    """Master-only explicit device role & client_device binding (P0-10)."""
    try:
        o = await req.json()
        dev_token_id = int(o["device_token_id"])
        role = str(o.get("role") or "capture").strip()
        raw_client = o.get("client_device")
    except (KeyError, ValueError, TypeError):
        return web.json_response({"error": "invalid_params"}, status=400)
    if role not in ("capture", "readonly_agent"):
        return web.json_response({"error": "invalid_role"}, status=400)
    client_dev = None
    if role == "capture":
        client_dev = molo_ingest._validate_device(raw_client)
        if not client_dev:
            return web.json_response({"error": "capture_requires_valid_client_device"}, status=400)
    try:
        db.execute("begin immediate")
        if role == "capture":
            conflict = db.execute(
                "select id from devices where revoked=0 and role='capture' and bound_client_device=? and id!=?",
                (client_dev, dev_token_id),
            ).fetchone()
            if conflict:
                db.rollback()
                return web.json_response({"error": "client_device_already_bound", "owner_id": conflict[0]}, status=409)
        row = db.execute("select id from devices where id=? and revoked=0", (dev_token_id,)).fetchone()
        if not row:
            db.rollback()
            return web.json_response({"error": "device_token_not_found"}, status=404)
        db.execute("update devices set role=?, bound_client_device=? where id=?", (role, client_dev, dev_token_id))
        db.commit()
    except sqlite3.IntegrityError:
        if db.in_transaction:
            db.rollback()
        return web.json_response({"error": "client_device_already_bound"}, status=409)
    load_devices()
    log(f"显式绑定设备令牌：id={dev_token_id} role={role} client_device={client_dev}")
    return web.json_response({"ok": True, "device_token_id": dev_token_id, "role": role, "bound_client_device": client_dev})


async def delete_device(req: web.Request):
    db.execute("update devices set revoked=1 where id=?", (int(req.match_info["id"]),))
    db.commit()
    load_devices()
    return web.json_response({"ok": True})


# ---------- 给手机装 App 用的临时下载口 ----------
OTA = os.path.join(DATA, "ota")
OTA_TYPES = {".html": "text/html; charset=utf-8", ".plist": "text/xml", ".ipa": "application/octet-stream", ".png": "image/png"}


async def get_ota(req: web.Request):
    secret, name = req.match_info["secret"], req.match_info["name"]
    folder = os.path.join(OTA, secret)
    path = os.path.join(folder, name)
    ext = os.path.splitext(name)[1]
    if (not re.fullmatch(r"[A-Za-z0-9_-]{24,80}", secret) or not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}", name) or ext not in OTA_TYPES
            or not os.path.isfile(path) or time.time() - os.path.getmtime(folder) > 72 * 3600):
        note_fail(client_ip(req), "下载口：地址不对或过期：")
        return web.Response(status=404)
    return web.FileResponse(path, headers={"Content-Type": OTA_TYPES[ext], "Cache-Control": "no-store"})


# ---------- 听一段原始声音 ----------
async def get_audio(req: web.Request):
    try:
        if "id" in req.query:
            dev, a, b = db.execute("select device,start_ms,end_ms from utt where id=?", (int(req.query["id"]),)).fetchone()
            a, b = a - 150, b + 150
        else:
            dev, a, b = req.query.get("device"), int(req.query["start_ms"]), int(req.query["end_ms"])
    except (KeyError, ValueError, TypeError):
        return web.json_response({"error": "要 id，或 start_ms + end_ms"}, status=400)
    pcm = clip(a, min(b, a + 120_000), dev)
    if not len(pcm):
        return web.json_response({"error": "这段的原始声音不在了"}, status=404)
    raw = pcm.tobytes()
    head = b"RIFF" + struct.pack("<I", 36 + len(raw)) + b"WAVEfmt " + struct.pack("<IHHIIHH", 16, 1, 1, RATE, RATE * 2, 2, 16) + b"data" + struct.pack("<I", len(raw))
    return web.Response(body=head + raw, content_type="audio/wav", headers={"Cache-Control": "no-store"})


async def retention(app):
    """设置了「原始声音留几天」才动：到期的小包文件删掉（文字和记录都留着）。"""
    while True:
        days = app_config().get("retain_days")
        if days:
            cut, n = (time.time() - days * 86400) * 1000, 0
            root = os.path.join(DATA, "chunks")
            for day in sorted(os.listdir(root)):
                day_dir = os.path.join(root, day)
                if not os.path.isdir(day_dir):
                    continue
                for f in os.listdir(day_dir):
                    m = re.match(r"^(.*)-(\d+)\.opk$", f)
                    if m and int(m.group(2)) < cut:
                        if get_ingest().is_chunk_protected(m.group(1), int(m.group(2))):
                            continue                    # 仍在异步队列、初稿复核或重转窗口内，禁止删除
                        os.remove(os.path.join(day_dir, f))
                        get_ingest().mark_chunk_purged(m.group(1), int(m.group(2)))
                        n += 1
                if not os.listdir(day_dir):
                    os.rmdir(day_dir)
                    get_ingest()._synced_day_dirs.discard(day_dir)
            if n:
                log(f"原始声音只留 {days} 天：删了 {n} 个到期的小包")
        await asyncio.sleep(6 * 3600)


# ---------- 留着的原始声音：重听、重转、教声音都从这里取 ----------
def load_streams(a_ms: int, b_ms: int, device=None, strict: bool = False):
    """这段时间里留着的小包 → [(设备, 开始时间, 16 位样本)]，连着的小包接成一条。
    strict=True（重转专用）：严格校验字节数、帧数、时长、SHA-256 与 Opus 解码，发现缺失或损坏直接回 None，避免覆盖已有定稿。"""
    q, args = "select device,start_ms,end_ms,frames,bytes from chunks where end_ms>? and start_ms<?", [a_ms, b_ms]
    if device:
        q, args = q + " and device=?", args + [device]
    out, dec, end = [], None, None
    ing = get_ingest() if strict else None
    for dev, start, exp_end, exp_frames, exp_bytes in db.execute(q + " order by device,start_ms", args).fetchall():
        day = datetime.datetime.fromtimestamp(start / 1000).strftime("%Y-%m-%d")
        path = os.path.join(DATA, "chunks", day, f"{dev}-{start}.opk")
        try:
            with open(path, "rb") as f:
                raw = f.read()
        except OSError:
            if strict:
                log(f"严格重转中止：缺失原始音频 {dev}-{start}.opk")
                return None
            continue                                    # 这一包的原始声音已经不在了
        if strict:
            if len(raw) != int(exp_bytes):
                log(f"严格重转中止：字节数不符 {dev}-{start}.opk ({len(raw)} != {exp_bytes})")
                return None
            exp_sha = ing.get_expected_sha256(dev, start)
            if exp_sha and hashlib.sha256(raw).hexdigest() != exp_sha:
                log(f"严格重转中止：原始音频摘要损坏 {dev}-{start}.opk")
                return None
            frames = molo_ingest.parse_frames_strict(raw)
            if not frames or len(frames) != int(exp_frames) or start + len(frames) * 10 != int(exp_end):
                log(f"严格重转中止：帧数或时长不符 {dev}-{start}.opk")
                return None
        else:
            frames = parse_frames(raw)
        if not frames:
            continue
        if not out or out[-1][0] != dev or abs(start - end) > CONTIG_MS:
            dec = Opus()
            out.append([dev, start, []])
        if strict:
            parts = []
            for fr in frames:
                part = dec.decode_checked(fr)
                if part is None:
                    log(f"严格重转中止：Opus 帧解码失败 {dev}-{start}.opk")
                    return None
                parts.append(part)
            out[-1][2].append(np.concatenate(parts))
        else:
            out[-1][2].append(np.concatenate([dec.decode(fr) for fr in frames]))
        end = start + len(frames) * 10
    return [(dev, start, np.concatenate(parts)) for dev, start, parts in out]


def clip(a_ms: int, b_ms: int, device=None) -> np.ndarray:
    """[a, b) 这段时间的声音（16 位样本），没有就是空的。"""
    parts = []
    for _dev, start, pcm in load_streams(a_ms, b_ms, device):
        i, j = max(0, (a_ms - start) * RATE // 1000), min(len(pcm), (b_ms - start) * RATE // 1000)
        if j > i:
            parts.append(pcm[i:j])
    return np.concatenate(parts) if parts else np.zeros(0, np.int16)


FILLERS = set("嗯啊哦呃喂哈嘿唉额欸噢呵哎诶哼呀哇唔")
def is_filler(text):
    """整句只有一两个语气词（嗯 / 啊啊 / 呵呵）。"""
    t = re.sub(r"[\W_]+", "", text or "")
    return 0 < len(t) <= 3 and all(c in FILLERS for c in t)


def join_text(a, b):
    return a + (" " if re.search(r"[A-Za-z0-9]$", a) and re.match(r"[A-Za-z0-9]", b) else "") + b


def bare(text):
    return re.sub(r"[\W_]+", "", text or "").lower()


async def second_opinion(http, pcm: np.ndarray):
    """请复核用的第二个模型（asr 的 /v1/check，FireRedASR）再听一遍，回它听到的字；不通回 None。"""
    try:
        async with http.post(f"{ASR}/v1/check?sr={RATE}", data=pcm.astype(np.int16).tobytes(), headers={"Content-Type": "application/octet-stream"},
                             timeout=aiohttp.ClientTimeout(total=90)) as r:
            return (await r.json()).get("text", "") if r.status == 200 else None
    except (aiohttp.ClientError, asyncio.TimeoutError, ValueError):
        return None


async def _tidy_in_memory(app, dev, rows: list[dict]) -> list[dict]:
    """在内存中完成初稿整理（补转 asr_down → 去孤立语气词 → 算可信度 → 同人并句），不直接改库。"""
    for r in rows:                                      # 1. 补转
        if "asr_down" not in (r["flags"] or ""):
            continue
        pcm = clip(r["start_ms"], r["end_ms"], dev)
        parts = await transcribe(app["http"], pcm.astype(np.float32) / 32768.0) if len(pcm) >= RATE // 4 else None
        if parts and len(parts) == 1 and "asr_down" not in (parts[0].get("flags") or []) and (parts[0].get("text") or "").strip():
            p = parts[0]
            r.update(text=p["text"].strip(), lang=p.get("lang"), engine=p.get("engine"), flags=",".join(p.get("flags") or []), agree=p.get("agree"),
                     alt=p.get("alt"), spk=p.get("spk"), who=who_of(p), score=p.get("score"))
    kept = []
    for r in rows:                                      # 2. 语气词
        if is_filler(r["text"]):
            prev = kept[-1] if kept else None
            reply = prev and r["who"] and prev["who"] and prev["who"] != r["who"] and r["start_ms"] - prev["end_ms"] <= 4000 and not is_filler(prev["text"])
            if not reply:
                continue
        kept.append(r)
    for r in kept:                                      # 3. 可信度
        if r["conf"] is not None:
            continue                                    # 以前算过（重新整理时不用再问一遍）
        agree = r["agree"]
        if agree is not None and agree >= CONF_OK:
            r["conf"] = agree
            continue
        pcm = clip(r["start_ms"] - 100, min(r["end_ms"] + 100, r["start_ms"] + 40_000), dev)
        heard = await second_opinion(app["http"], pcm) if len(pcm) >= RATE // 3 else None
        if heard is None:                               # 复核不了（服务不通、原始声音不在了）：只按前两个模型的一致度
            r["conf"] = agree
            continue
        r["alt2"] = heard
        sim = difflib.SequenceMatcher(None, bare(r["text"]), bare(heard)).ratio() if bare(heard) else 0.0
        r["conf"] = round(max(sim, agree or 0.0), 2)
    grade = lambda r: 0 if r["conf"] is None else 2 if r["conf"] < CONF_HIDE else 1 if r["conf"] < CONF_OK else 0
    out = []
    for r in kept:                                      # 4. 并句
        p = out[-1] if out else None
        if p and p["who"] and p["who"] == r["who"] and grade(p) == grade(r) and r["start_ms"] - p["end_ms"] <= 1200 and r["end_ms"] - p["start_ms"] <= 30_000:
            p["text"], p["end_ms"] = join_text(p["text"], r["text"]), max(p["end_ms"], r["end_ms"])
            p["flags"] = ",".join(sorted(set(filter(None, (p["flags"] or "").split(",") + (r["flags"] or "").split(",")))))
            p["agree"] = min((v for v in (p["agree"], r["agree"]) if v is not None), default=None)
            p["score"] = max((v for v in (p["score"], r["score"]) if v is not None), default=None)
            p["engine"] = p["engine"] if p["engine"] == r["engine"] else "mixed"
            p["conf"] = min((v for v in (p["conf"], r["conf"]) if v is not None), default=None)
            p["alt"], p["alt2"] = None, join_text(p["alt2"] or "", r["alt2"] or "") or None
        else:
            out.append(dict(r))
    return out


async def tidy(app, dev, a_ms: int, b_ms: int):
    """第二遍：一段对话停下来之后，把边录边转的初稿整理成定稿。不重转文字，做四件事：
      1. 当时转写服务不通、用老服务顶上的句子（asr_down），拿留着的原始声音补转一次；
      2. 孤零零的语气词删掉（别人刚说完、换了个人接的那声「嗯」算回应，留着）；
      3. 算每句有多可信：两个模型（Qwen3 和 SenseVoice）听到的差不多就可信；差得多的，请第三个模型（FireRedASR）复核，
         和它也对不上的就是「听不清」——多半是远处的人在说话，字是模型凑出来的，不该当内容显示；
      4. 同一个人连着说的几句（中间停不到 1.2 秒，合起来不超过 30 秒，可信程度是同一档）并成一段。
    （试过「按停顿切成大片整段重转」：文字好坏参半，谁说的反而认错更多，所以没用。）"""
    cols = "id,start_ms,end_ms,text,lang,engine,flags,agree,alt,emotion,event,spk,who,score,conf,alt2,ver"
    rows = [dict(zip(cols.split(","), r)) for r in db.execute(f"select {cols} from utt where device=? and start_ms>=? and start_ms<=? and pass=1 order by start_ms,id", (dev, a_ms, b_ms)).fetchall()]
    orig_snapshot = sorted((r["id"], dev, r["start_ms"], r["end_ms"], r["text"], 1, r["ver"]) for r in rows)
    out = await _tidy_in_memory(app, dev, rows)
    orig_ids = [r["id"] for r in rows]
    if not orig_ids:
        return 0, 0
    marks = ",".join("?" * len(orig_ids))
    async with LOCK:
        try:
            cur_snap = sorted(
                db.execute(
                    f"select id,device,start_ms,end_ms,text,pass,ver from utt where id in ({marks})",
                    orig_ids,
                ).fetchall()
            )
            if cur_snap != orig_snapshot:
                return 0, 0                             # 快照已被并发定稿或重转（含 ID 复用）修改，放弃提交避免覆盖或重复
            db.execute(f"delete from utt where pass=1 and id in ({marks})", orig_ids)
            db.executemany(INSERT_UTT, [(dev, r["start_ms"], r["end_ms"], r["text"], r["lang"], r["engine"], r["flags"], r["agree"], r["alt"], r["emotion"], r["event"],
                                         r["spk"], r["who"], r["score"], 2, r["conf"], r["alt2"], new_utt_ver()) for r in out])
            db.commit()
        except Exception:
            if db.in_transaction:
                db.rollback()
            raise
    STATS["final"] += 1
    return len(rows), len(out)


async def finalizer(app):
    """每半分钟看一眼：哪段对话停够久了，就做第二遍。"""
    while True:
        await asyncio.sleep(30)
        try:
            now, groups = int(time.time() * 1000), []
            for dev, s, e in db.execute("select device,start_ms,end_ms from utt where pass=1 order by device,start_ms").fetchall():
                if groups and groups[-1][0] == dev and s - groups[-1][1][-1][1] <= SEG_GAP_MS:
                    groups[-1][1].append((s, e))
                else:
                    groups.append((dev, [(s, e)]))
            for dev, utts in groups:
                limit_ms = get_ingest().finalizable_until_ms(dev)
                if limit_ms is not None:
                    utts = [u for u in utts if u[1] <= limit_ms]
                    if not utts:
                        continue
                a, b = utts[0][0], utts[-1][0]
                if get_ingest().has_failed_overlap(a - SEG_GAP_MS, utts[-1][1] + SEG_GAP_MS, dev):
                    continue
                if utts[-1][1] > now - FINAL_AFTER_MS:  # 还在说：只有说了很久的才先把前面的做掉（在一处停顿上切开）
                    old = [i for i in range(len(utts) - 1) if utts[i][1] < now - FINAL_AFTER_MS and utts[i + 1][0] - utts[i][1] >= 1500]
                    if not old or utts[old[-1]][1] - a < LONG_TALK_MS:
                        continue
                    b = utts[old[-1]][0]
                before, after = await tidy(app, dev, a, b)
                t = lambda ms: datetime.datetime.fromtimestamp(ms / 1000).strftime("%H:%M:%S")
                log(f"第二遍：{t(a)}–{t(b)} 初稿 {before} 句 → 定稿 {after} 句")
        except Exception as e:                          # noqa: BLE001  后台任务不能因为一次出错就停
            log("第二遍出错：", repr(e))


async def redo(app, dev, a_ms: int, b_ms: int):
    """用留着的原始声音把 [a, b] 重新转一遍（走现在的整套流程：拉音量 → 切句 → 判是不是说话 → 转写），转完一次换掉原来的，再整理成定稿。
    回新的句子数；原始声音不在了或损坏回 0（原来的文字不动）；转写服务不通回 None。"""
    streams = load_streams(a_ms, b_ms, dev, strict=True)
    if streams is None:
        return 0
    covered = sum(max(0, min(start + len(pcm) * 1000 // RATE, b_ms) - max(start, a_ms)) for _d, start, pcm in streams)
    if covered < 0.5 * (b_ms - a_ms):
        return 0
    rows = []
    for _dev, start, pcm in streams:
        ses = Session(dev)
        ses.reset(start)
        for i in range(0, len(pcm), RATE * 10):
            ses.feed(pcm[i:i + RATE * 10])
            if await drain(app, ses, pas=1, sink=rows) is None:
                return None
        molo_ingest._flush_session_vad(ses)
        if await drain(app, ses, pas=1, sink=rows) is None:
            return None
    rows = [r for r in rows if a_ms <= r[1] < b_ms]
    # P0-E: 先在内存中完成定稿整理（含语气词过滤与复核），确认最终非空后再原子替换旧稿，避免原定稿被空结果清空
    row_keys = ("device", "start_ms", "end_ms", "text", "lang", "engine", "flags", "agree", "alt",
                "emotion", "event", "spk", "who", "score", "pass", "conf", "alt2", "ver")
    draft_dicts = [dict(zip(row_keys, r)) for r in rows]
    out = await _tidy_in_memory(app, dev, draft_dicts) if draft_dicts else []
    async with LOCK:
        try:
            existing_n = db.execute("select count(*) from utt where device=? and start_ms>=? and start_ms<?", (dev, a_ms, b_ms)).fetchone()[0]
            if not out and existing_n > 0:
                log(f"严格重转保底：[{a_ms}, {b_ms}) 整理后最终结果为空，保留原有 {existing_n} 条记录不覆盖")
                return 0
            db.execute("delete from utt where device=? and start_ms>=? and start_ms<?", (dev, a_ms, b_ms))
            db.executemany(INSERT_UTT, [(dev, r["start_ms"], r["end_ms"], r["text"], r["lang"], r["engine"], r["flags"], r["agree"], r["alt"], r["emotion"], r["event"],
                                         r["spk"], r["who"], r["score"], 2, r["conf"], r["alt2"], new_utt_ver()) for r in out])
            db.commit()
        except Exception:
            if db.in_transaction:
                db.rollback()
            raise
    STATS["final"] += 1
    return len(out)


async def tag_missing(app, a_ms: int, b_ms: int):
    """给还没判过类型的小包补上（0.7 之前收的声音）。"""
    n = 0
    for dev, start, end in db.execute("""select c.device,c.start_ms,c.end_ms from chunks c left join sound s on s.device=c.device and s.start_ms=c.start_ms
                                         where s.start_ms is null and c.start_ms>=? and c.start_ms<? order by c.start_ms""", (a_ms, b_ms)).fetchall():
        pcm = clip(start, end, dev)
        g = await tag(app["http"], pcm) if len(pcm) >= RATE * 2 else None
        if g:
            try:
                db.execute("insert or replace into sound values(?,?,?,?,?,?,?)", (dev, start, end, g["speech"], g["music"], g["top"], g["db"]))
                db.commit()
            except Exception:
                if db.in_transaction:
                    db.rollback()
                raise
            n += 1
            if n % 30 == 0:
                await asyncio.sleep(0)
    return n


async def rebuild(app, a_ms: int, b_ms: int):
    """把这段时间重转一遍：先补声音类型，再一条流一条流地转，转完一条换一条的文字。"""
    STATE["rebuild"] = {"running": True, "done": 0, "total": 0, "sentences": 0, "started_ms": int(time.time() * 1000)}
    try:
        streams = [(dev, start, start + len(pcm) * 1000 // RATE) for dev, start, pcm in load_streams(a_ms, b_ms)]
        STATE["rebuild"]["total"] = len(streams)
        tagged = await tag_missing(app, a_ms, b_ms)
        for dev, start, end in streams:
            live = SESSIONS.get(dev)
            if (live and live.end_ms is not None and end >= live.base_ms) or get_ingest().has_overlap(start, end, dev):
                continue                                # 这条还在录或仍在异步队列中，不动它
            n = await redo(app, dev, start, end)
            if n is None:
                raise RuntimeError("转写服务不通")
            STATE["rebuild"]["sentences"] += n
            STATE["rebuild"]["done"] += 1
        log(f"重转完了：{len(streams)} 条流，{STATE['rebuild']['sentences']} 句，补了 {tagged} 包的声音类型")
    except Exception as e:                              # noqa: BLE001  后台任务，出了错要留下话
        log("重转出错：", repr(e))
        STATE["rebuild"]["error"] = repr(e)
    finally:
        STATE["rebuild"]["running"] = False


async def post_retranscribe(req: web.Request):
    if STATE["rebuild"] and STATE["rebuild"]["running"]:
        return web.json_response({"error": "上一次还没转完", "rebuild": STATE["rebuild"]}, status=409)
    if req.query.get("all") == "1":
        a, b = 0, int(time.time() * 1000)
    else:
        try:
            a, b = day_bounds(req.query["date"])
        except (KeyError, ValueError):
            return web.json_response({"error": "要 date=YYYY-MM-DD 或 all=1"}, status=400)
    if get_ingest().has_overlap(a, b):
        return web.json_response({"error": "该时间段仍有音频排队转写中，请稍后再重转"}, status=409)
    STATE["rebuild"] = {"running": True, "done": 0, "total": 0, "sentences": 0, "started_ms": int(time.time() * 1000)}
    req.app["tasks"].add(t := asyncio.create_task(rebuild(req.app, a, b)))
    t.add_done_callback(req.app["tasks"].discard)
    return web.json_response({"ok": True})


# ---------- 我的声音 ----------
async def relabel(app, a_ms: int, b_ms: int):
    """教过（或忘掉）声音之后，把这段时间的句子重新认一遍是谁说的。仅在识别成功且身份真正变化时更新 ver，避免误伤待办/经验卡！"""
    rows = db.execute("select id,device,start_ms,end_ms,who,ver from utt where start_ms>=? and start_ms<? order by start_ms", (a_ms, b_ms)).fetchall()
    n = 0
    changed = 0
    for uid, dev, s, e, old_who, old_ver in rows:
        pcm = clip(s, e, dev)
        if len(pcm) < RATE:
            continue
        try:
            async with app["http"].post(f"{ASR}/v1/speakers/identify?sr={RATE}", data=pcm.tobytes(), headers={"Content-Type": "application/octet-stream"}) as r:
                if r.status != 200:
                    continue
                g = await r.json()
        except (aiohttp.ClientError, asyncio.TimeoutError):
            break
        new_who = who_of(g)
        if new_who != old_who:
            try:
                db.execute(
                    "update utt set who=?, score=?, ver=? where id=? and coalesce(ver,'')=coalesce(?, '')",
                    (new_who, g.get("score"), new_utt_ver(), uid, old_ver),
                )
                db.commit()
                changed += 1
            except Exception:
                if db.in_transaction:
                    db.rollback()
                raise
        n += 1
        if n % 50 == 0:
            await asyncio.sleep(0)
    log(f"重新认了一遍人：扫描 {n} 句，身份变更 {changed} 句")


def voice_audio(o) -> np.ndarray:
    if o.get("ids"):
        marks = ",".join("?" * len(o["ids"]))
        rows = db.execute(f"select device,start_ms,end_ms from utt where id in ({marks}) order by start_ms", [int(i) for i in o["ids"]]).fetchall()
        parts = [clip(s, e, dev) for dev, s, e in rows]
        return np.concatenate(parts) if parts else np.zeros(0, np.int16)
    return clip(int(o["start_ms"]), int(o["end_ms"]), o.get("device"))


async def get_voice(req: web.Request):
    me = None
    try:
        async with req.app["http"].get(f"{ASR}/v1/speakers") as r:
            me = next((x for x in (await r.json()).get("speakers", []) if x["name"] == ME), None)
    except (aiohttp.ClientError, asyncio.TimeoutError, ValueError):
        return web.json_response({"error": "asr 服务不通"}, status=502)
    STATE["me"] = me is not None
    a, b = day_bounds(datetime.date.today().isoformat())
    today = dict(db.execute("select coalesce(who,'unknown'), count(*) from utt where start_ms>=? and start_ms<? group by 1", (a, b)).fetchall())
    return web.json_response({"enrolled": me is not None, **({k: me[k] for k in ("samples", "seconds", "updated")} if me else {}), "today": today})


async def post_voice_enroll(req: web.Request):
    try:
        o = await req.json()
        pcm = voice_audio(o)
    except (KeyError, ValueError, TypeError):
        return web.json_response({"error": "要 start_ms + end_ms，或 ids"}, status=400)
    if len(pcm) < RATE * 2:
        return web.json_response({"error": "这段时间里留着的声音不到 2 秒"}, status=400)
    async with req.app["http"].post(f"{ASR}/v1/speakers/{ME}?sr={RATE}" + ("&replace=1" if o.get("replace") else ""), data=pcm.tobytes(),
                                    headers={"Content-Type": "application/octet-stream"}) as r:
        out = await r.json()
        if r.status != 200:
            return web.json_response(out, status=r.status, dumps=lambda x: json.dumps(x, ensure_ascii=False))
    STATE["me"] = True
    req.app["tasks"].add(t := asyncio.create_task(relabel(req.app, 0, int(time.time() * 1000))))
    t.add_done_callback(req.app["tasks"].discard)
    return web.json_response(out, dumps=lambda x: json.dumps(x, ensure_ascii=False))


async def post_voice_test(req: web.Request):
    try:
        pcm = voice_audio(await req.json())
    except (KeyError, ValueError, TypeError):
        return web.json_response({"error": "要 start_ms + end_ms，或 ids"}, status=400)
    if len(pcm) < RATE:
        return web.json_response({"error": "这段时间里留着的声音不到 1 秒"}, status=400)
    async with req.app["http"].post(f"{ASR}/v1/speakers/identify?sr={RATE}&who={ME}", data=pcm.tobytes(), headers={"Content-Type": "application/octet-stream"}) as r:
        g = await r.json()
    return web.json_response({"me": g.get("speaker") == ME, "score": g.get("score"), "seconds": round(len(pcm) / RATE, 1)})


async def delete_voice(req: web.Request):
    async with req.app["http"].delete(f"{ASR}/v1/speakers/{ME}") as r:
        if r.status not in (200, 404):
            return web.json_response({"error": "asr 服务出错"}, status=502)
    STATE["me"] = False
    # P0 FIX: Only clear 'me' speaker labels; NEVER wipe other enrolled speakers (partner/boss/colleague)!
    db.execute("update utt set who=null, score=null, ver=? where who=?", (new_utt_ver(), ME))
    db.commit()
    return web.json_response({"ok": True})


# ---------- 0.18：v5 四页（用户 12-08 定稿：设备 · 今日 · 总结 · 设置）----------
# 灵感：每段的大模型调用里顺带挑出来；把握 ≥ 0.75 进前台（48 小时，收藏永久），0.45–0.75 进「打捞池」（设置页能捞回），更低的不留。
# 洞察：近 14 天跨天，最多 3 条，大模型自己挑；问 AI：本地按字找原话 → 大模型答，带引用。
db.executescript("""
create table if not exists scene_v5(day text, a_ms integer, b_ms integer, body text, created_ms integer, primary key(day, a_ms));
create table if not exists sparks(id integer primary key, created_ms integer, day text, a_ms integer, t_ms integer, dur_ms integer, who text,
                                  source text, place text, topic text, title text, quote text, conf real, status text, saved integer default 0,
                                  origin text, updated_ms integer);
create index if not exists sparks_c on sparks(created_ms);
create index if not exists sparks_day on sparks(day, a_ms);
create table if not exists insights(id integer primary key, gen integer, created_ms integer, sig text, tag text, span text, short text, title text,
                                    sub text, evidence text, tip text, card_id integer, done integer default 0);
""")
db.commit()

SPARK_HI, SPARK_LO = 0.75, 0.45
FOCUS_DEFAULT = {"topics": [{"label": "余音产品", "on": True}, {"label": "内容选题", "on": True}, {"label": "生活思考", "on": True},
                            {"label": "健康与体态", "on": False}, {"label": "独立开发", "on": False}],
                 "insight_cap": 3, "spark_ttl_h": 48, "filter_media": True, "today_focus_only": False, "default_xray": False}


def focus_prefs():
    f = dict(FOCUS_DEFAULT)
    f.update(app_config().get("focus") or {})
    f["insight_cap"] = max(1, min(3, int(f.get("insight_cap") or 3)))
    f["spark_ttl_h"] = int(f.get("spark_ttl_h") or 48) if int(f.get("spark_ttl_h") or 48) in (24, 48, 72) else 48
    return f


def stress_of(avg, base):
    """压力分 0–100：这段平均心率比平时静坐高多少（高 35 以上算满）。没心率回 None。"""
    if avg is None or base is None:
        return None
    return max(0, min(100, round((avg - base) * 100 / 35)))


def match_line(clear, t, text):
    """大模型给的「HH:MM + 原话」→ 最像的那一句（时间差 2 分钟以内优先）。回 utt 行或 None。"""
    if not clear or not text:
        return None
    def close(r):
        try:
            return t and abs(int(clock_of(r[1]).replace(":", "")) - int(str(t).replace(":", ""))) <= 2
        except ValueError:
            return False
    return max(clear, key=lambda r: difflib.SequenceMatcher(None, text, r[3]).ratio() + (1 if close(r) else 0))


def save_v5(date, s, clear, out, sig):
    """cards_for_scene 那一次调用里的 v5 部分：复盘（做得好 / 可改进 / 代表性原话 / 压力分）存 scene_v5，灵感进 sparks。"""
    now = int(time.time() * 1000)
    line = out.get("line") if isinstance(out.get("line"), dict) else None
    if line and line.get("text"):
        r = match_line(clear, line.get("t"), str(line["text"]))
        line = {"t": r[1] if r else None, "who": line.get("who") or ("我" if r and r[4] == "me" else "别人"), "text": str(line["text"])[:60], "id": r[0] if r else None}
    else:
        line = None
    body = {"good": (str(out["good"])[:60] if out.get("good") else None), "improve": (str(out["improve"])[:60] if out.get("improve") else None),
            "quote": line, "stress": stress_of(sig["hr"]["avg"], sig["base_hr"])}
    db.execute("insert or replace into scene_v5 values(?,?,?,?,?)", (date, s["a"], s["b"], json.dumps(body, ensure_ascii=False), now))
    others = sum(1 for r in clear if r[4] != "me")
    source = "solo" if others <= max(2, len(clear) // 10) else "chat"
    db.execute("delete from sparks where day=? and a_ms=? and origin='auto' and saved=0 and status in ('recent','filtered')", (date, s["a"]))
    for sp in (out.get("sparks") or [])[:3]:
        try:
            conf = float(sp.get("conf") or 0)
        except (TypeError, ValueError):
            conf = 0
        if conf < SPARK_LO or not sp.get("quote"):
            continue
        r = match_line(clear, sp.get("t"), str(sp["quote"]))
        db.execute("insert into sparks(created_ms,day,a_ms,t_ms,dur_ms,who,source,place,topic,title,quote,conf,status,saved,origin,updated_ms) values(?,?,?,?,?,?,?,?,?,?,?,?,?,0,'auto',?)",
                   (now, date, s["a"], r[1] if r else s["a"], (r[2] - r[1]) if r else None, "me" if not r or r[4] == "me" else "other", source,
                    scene_title(s), str(sp.get("topic") or "其他")[:12], str(sp.get("title") or sp["quote"])[:40], str(sp["quote"])[:120], round(conf, 2),
                    "recent" if conf >= SPARK_HI else "filtered", now))
    db.commit()


def v5_of(body, s, hr, hr_t, nsp):
    """/v1/day 每段的 v5：有大模型写的复盘就带上；压力分没写过的（老数据）用当天心率现算，不调大模型。"""
    out = dict(body or {})
    if out.get("stress") is None:
        near = [v for _, v in hr[bisect.bisect_left(hr_t, s["a"]):bisect.bisect_left(hr_t, s["b"])]]
        out["stress"] = stress_of(sum(near) / len(near), base_hr()) if near else None
    out["sparks"] = nsp
    return out


def gap_reason(x, y, cv_phone=1.0):
    ev = [(t, json.loads(v)) for t, v in db.execute("select t_ms, s from phone where kind='pendant' and t_ms>=? and t_ms<? order by t_ms", (x - 15 * 60_000, x + 5 * 60_000)).fetchall()]
    downs = [d for t, d in ev if d.get("ev") == "down"]
    if any(d.get("ev") == "pause" for t, d in ev) and not any(d.get("ev") == "resume" and t > x for t, d in ev):
        return "暂停了"
    if downs and (downs[-1].get("bat") or 100) <= 5:
        return "没电了"
    if downs and (downs[-1].get("rssi") or 0) <= -88:
        return "离手机太远"
    if downs:
        return "断开了"
    if cv_phone < 0.3:
        return "手机没在跑余音"
    return "没连上"


def day_gaps(date, cd, min_ms=15 * 60_000):
    """醒着的时候吊坠没录到的空窗（15 分钟以上）：[{a, b, why}]。夜里（23 点后）和起床前不算。"""
    a, b = day_bounds(date)
    x0, x1 = max(a + 7 * 3600_000, wake_of(a, b)), min(cd["end"], a + 23 * 3600_000)
    if x1 - x0 < min_ms:
        return []
    out, t = [], x0
    for s0, e0 in cd["chunks"]:
        if e0 <= x0 or s0 >= x1:
            continue
        if s0 - t >= min_ms:
            out.append((t, s0))
        t = max(t, e0)
    if x1 - t >= min_ms:
        out.append((t, x1))
    def phone_cov(p, q):
        ks = range(max(0, (p - cd["a"]) // CELL), min(cd["n"], (q - 1 - cd["a"]) // CELL + 1))
        return sum(1 for k in ks if cd["phone"][k]) / max(1, len(ks))
    return [{"a": p, "b": q, "min": round((q - p) / 60000), "why": (("No recording — " + tr(gap_reason(p, q, phone_cov(p, q)))) if LANG == "en" else gap_reason(p, q, phone_cov(p, q))),
             "open": q >= cd["end"] - 60_000} for p, q in out]


# ---------- 灵感 ----------
SPARK_COLS = "id,created_ms,day,a_ms,t_ms,dur_ms,who,source,place,topic,title,quote,conf,status,saved,origin"


def when_label(t, now):
    d, today = datetime.date.fromtimestamp(t / 1000), datetime.date.fromtimestamp(now / 1000)
    pre = tr("今天") if d == today else tr("昨天") if d == today - datetime.timedelta(days=1) else f"{d.month}-{d.day}"
    return f"{pre} {clock_of(t)}"


def spark_out(r, now, ttl):
    o = dict(zip(SPARK_COLS.split(","), r))
    o["saved"] = bool(o["saved"])
    o["left_h"] = None if o["saved"] else max(0, round((o["created_ms"] + ttl * 3600_000 - now) / 3600_000, 1))
    o["when"] = when_label(o["t_ms"] or o["created_ms"], now)
    return o


async def get_sparks(req: web.Request):
    """GET /v1/sparks?view=recent|saved|filtered。recent：近 ttl 小时（默认 48）的，收藏过的也在；saved：所有收藏（永久）；filtered：打捞池（48 小时）。"""
    view = req.query.get("view", "recent")
    now, ttl = int(time.time() * 1000), focus_prefs()["spark_ttl_h"]
    cut = now - ttl * 3600_000
    q = {"recent": ("status in ('recent','rescued') and (created_ms>? or saved=1 and created_ms>?)", (cut, cut)),
         "saved": ("saved=1 and status!='dismissed'", ()),
         "filtered": ("status='filtered' and created_ms>?", (now - 48 * 3600_000,))}
    if view not in q:
        return web.json_response({"error": "view 是 recent / saved / filtered"}, status=400)
    where, args = q[view]
    rows = db.execute(f"select {SPARK_COLS} from sparks where {where} order by coalesce(t_ms, created_ms) desc limit 300", args).fetchall()
    counts = {k: db.execute(f"select count(*) from sparks where {w}", a).fetchone()[0] for k, (w, a) in q.items()}
    return web.json_response({"view": view, "ttl_h": ttl, "sparks": [spark_out(r, now, ttl) for r in rows], "counts": counts},
                             dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def post_spark(req: web.Request):
    """POST /v1/sparks {"quote", "title"?, "t"?(毫秒), "utt"?(句子 id), "saved"?, "origin": manual|ask}：手动摘一句 / 把问 AI 的回答存进来。"""
    try:
        o = await req.json()
        quote = str(o.get("quote") or "").strip()
        assert quote
    except (ValueError, AssertionError, AttributeError):
        return web.json_response({"error": "要 quote"}, status=400)
    now = int(time.time() * 1000)
    t, dur, who = o.get("t"), None, "me"
    if o.get("utt"):
        r = db.execute("select start_ms, end_ms, who from utt where id=?", (int(o["utt"]),)).fetchone()
        if r:
            t, dur, who = r[0], r[1] - r[0], ("me" if r[2] == "me" else "other")
    t = int(t) if t else now
    day = datetime.date.fromtimestamp(t / 1000).isoformat()
    sc = next((x for x in scenes_of(day) if x["a"] <= t < x["b"]), None)
    origin = o.get("origin") if o.get("origin") in ("manual", "ask") else "manual"
    cur = db.execute("insert into sparks(created_ms,day,a_ms,t_ms,dur_ms,who,source,place,topic,title,quote,conf,status,saved,origin,updated_ms) values(?,?,?,?,?,?,?,?,?,?,?,1,'recent',?,?,?)",
                     (now, day, sc["a"] if sc else None, t, dur, who, "ask" if origin == "ask" else ("solo" if who == "me" else "chat"),
                      scene_title(sc) if sc else None, str(o.get("topic") or "其他")[:12], str(o.get("title") or quote)[:40], quote[:400],
                      1 if o.get("saved") else 0, origin, now))
    db.commit()
    r = db.execute(f"select {SPARK_COLS} from sparks where id=?", (cur.lastrowid,)).fetchone()
    return web.json_response({"ok": True, "spark": spark_out(r, now, focus_prefs()["spark_ttl_h"])}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def post_spark_update(req: web.Request):
    """POST /v1/sparks/{id} {"saved": true|false} 或 {"dismiss": true}。"""
    try:
        sid = int(req.match_info["id"])
        o = await req.json()
    except (ValueError, KeyError):
        return web.json_response({"error": "要 id"}, status=400)
    now = int(time.time() * 1000)
    if o.get("dismiss"):
        db.execute("update sparks set status='dismissed', updated_ms=? where id=?", (now, sid))
    elif "saved" in o:
        db.execute("update sparks set saved=?, updated_ms=? where id=?", (1 if o["saved"] else 0, now, sid))
    db.commit()
    return web.json_response({"ok": True})


async def post_spark_rescue(req: web.Request):
    """POST /v1/sparks/rescue/{id}：打捞池里的一条捞回前台（重新算 48 小时）。"""
    try:
        sid = int(req.match_info["id"])
    except ValueError:
        return web.json_response({"error": "要 id"}, status=400)
    now = int(time.time() * 1000)
    n = db.execute("update sparks set status='rescued', created_ms=?, updated_ms=? where id=? and status='filtered'", (now, now, sid)).rowcount
    db.commit()
    return web.json_response({"ok": bool(n)}, status=200 if n else 404)


SYNTH_SYSTEM = """下面是用户收藏的灵感（他自己说过的想法和原话）。把它们汇总成一段他能直接拿去用的文字：先一句话说这些想法连起来指向什么，再分 2–5 点把相近的合并，每点后面用（MM-DD）标出处。
不编没说过的东西。简体中文，口语，称呼「你」。只回 JSON：{"title": "16 字以内", "text": "正文，300 字以内，可以用换行和「· 」开头的要点"}"""


async def post_sparks_synthesize(req: web.Request):
    """POST /v1/sparks/synthesize {"ids"?: [...]}：把收藏的灵感汇总成一段。默认全部收藏。"""
    try:
        o = await req.json() if req.can_read_body else {}
    except ValueError:
        o = {}
    ids = [int(x) for x in (o.get("ids") or []) if str(x).isdigit()]
    rows = db.execute(f"select day, t_ms, topic, title, quote from sparks where " + (f"id in ({','.join('?' * len(ids))})" if ids else "saved=1 and status!='dismissed'") +
                      " order by t_ms limit 80", ids).fetchall()
    if not rows:
        return web.json_response({"error": "还没有收藏的灵感"}, status=404)
    items = [{"日期": d, "时间": clock_of(t) if t else None, "主题": tp, "想法": ti, "原话": q} for d, t, tp, ti, q in rows]
    try:
        out = await llm_json(req.app["http"], SYNTH_SYSTEM, json.dumps(items, ensure_ascii=False), 4000, timeout=180)
    except Exception as e:                              # noqa: BLE001
        return web.json_response({"error": f"汇总没写成：{e}"}, status=502)
    return web.json_response({"title": str(out.get("title") or "灵感汇总"), "text": str(out.get("text") or ""), "n": len(rows)},
                             dumps=lambda o: json.dumps(o, ensure_ascii=False))


# ---------- 洞察（≤ 3 条，跨天）----------
INSIGHT_SYSTEM = """你在帮用户看最近两周的自己。给你的是近 14 天每段的判断（在干什么、做得好、可改进、压力分 0–100）、他说出的想法、还没做完的答应过的事。
挑出现在最值得他看的至多 {cap} 条洞察，宁缺毋滥：没有真发现就少写，甚至一条不写。三类：
- 规律：跨天重复出现的状态规律（什么时候专注、什么情况下压力高、什么时候说话最清楚），至少要有 2 天的证据。
- 汇聚：他在不同时候反复提到、正在打磨的同一个想法（至少 2 次）。
- 跟进：答应过、还没做完、快到期的事（只从「答应过的事」里挑，带上它的 card_id）。
不按今天 / 本周 / 本月切，时间跨度你自己判断。evidence 每条写成「MM-DD HH:MM 发生了什么或原话」，只用给你的材料，不编。称呼「你」，简体中文，口语，不说空话。
只回 JSON：{{"insights":[{{"tag":"规律|汇聚|跟进","span":"时间跨度一句，如 近 14 天 / 近 5 天 3 次提及 / 还剩 2 天","short":"一行，24 字以内","title":"一句结论，40 字以内","sub":"补一句依据，40 字以内","evidence":["最多 3 条"],"tip":"下一步一句话，40 字以内，或 null","card_id":跟进类写对应的 card_id，其余 null}}]}}"""
INS_BUSY = {"task": None, "checked": 0.0}


def insight_material(today):
    lines, ideas, promises = [], [], []
    d0 = (today - datetime.timedelta(days=13)).isoformat()
    ai = {(d, a): json.loads(b) for d, a, b in db.execute("select day, a_ms, body from scene_ai where day>=?", (d0,)).fetchall()}
    v5 = {(d, a): json.loads(b) for d, a, b in db.execute("select day, a_ms, body from scene_v5 where day>=?", (d0,)).fetchall()}
    for (d, a), j in sorted(ai.items()):
        x = v5.get((d, a)) or {}
        item = f"{d[5:]} {clock_of(a)} {j.get('doing') or ''}"
        if x.get("stress") is not None:
            item += f" · 压力 {x['stress']}"
        if x.get("good"):
            item += f" · 做得好：{x['good']}"
        if x.get("improve"):
            item += f" · 可改进：{x['improve']}"
        lines.append(item)
    for d, t, ti, q in db.execute("select day, t_ms, title, quote from sparks where day>=? and status in ('recent','rescued') order by t_ms", (d0,)).fetchall():
        ideas.append(f"{d[5:]} {clock_of(t) if t else ''} {ti}：{q[:60]}")
    now = int(time.time() * 1000)
    for cid, d, a, title, body, due in db.execute("select id, day, a_ms, title, body, due_ms from cards where type in ('todo','followup') and state in ('new','saved') and day>=? order by created_ms",
                                                  (d0,)).fetchall():
        if due and due < now - 3 * 86400_000:
            continue
        promises.append({"card_id": cid, "说的时候": f"{d[5:]} {clock_of(a)}", "事": title, "细节": body, "到期": due_label(due, now) if due else None})
    return {"今天": today.isoformat(), "各段": lines[-260:], "想法": ideas[-80:], "答应过的事": promises[-30:]}


async def make_insights(app, force=False):
    try:
        today = datetime.date.today()
        m = insight_material(today)
        if not m["各段"] and not m["想法"] and not m["答应过的事"]:
            return
        cap = focus_prefs()["insight_cap"]
        sig = hashlib.sha1((json.dumps(m, ensure_ascii=False) + str(cap)).encode()).hexdigest()[:16]
        last = db.execute("select sig, created_ms from insights order by gen desc limit 1").fetchone()
        if last and not force and (last[0] == sig or time.time() * 1000 - last[1] < 3 * 3600_000):
            return
        out = await llm_json(app["http"], INSIGHT_SYSTEM.format(cap=cap), json.dumps(m, ensure_ascii=False), 6000, timeout=300)
        gen, now = int(time.time()), int(time.time() * 1000)
        ok_cards = {p["card_id"] for p in m["答应过的事"]}
        for it in (out.get("insights") or [])[:cap]:
            tag = it.get("tag") if it.get("tag") in ("规律", "汇聚", "跟进") else "规律"
            cid = it.get("card_id") if tag == "跟进" and it.get("card_id") in ok_cards else None
            db.execute("insert into insights(gen,created_ms,sig,tag,span,short,title,sub,evidence,tip,card_id) values(?,?,?,?,?,?,?,?,?,?,?)",
                       (gen, now, sig, tag, str(it.get("span") or "")[:24], str(it.get("short") or it.get("title") or "")[:40], str(it.get("title") or "")[:80],
                        str(it.get("sub") or "")[:80], json.dumps([str(x)[:80] for x in (it.get("evidence") or [])][:3], ensure_ascii=False),
                        (str(it["tip"])[:80] if it.get("tip") else None), cid))
        if not (out.get("insights") or []):           # 一条都没有也记一笔，免得马上又问
            db.execute("insert into insights(gen,created_ms,sig,tag,title,done) values(?,?,?,'',null,1)", (gen, now, sig))
        db.commit()
        log(f"洞察：{len(out.get('insights') or [])} 条")
    except Exception as e:                              # noqa: BLE001
        log(f"洞察没写成：{e}")


def kick_insights(app, force=False):
    """每 10 分钟看一次：材料变了、离上次超过 3 小时就重写（夜里 0–7 点不写）。"""
    t = INS_BUSY["task"]
    if t and not t.done():
        return
    if not force and (time.time() - INS_BUSY["checked"] < 600 or datetime.datetime.now().hour < 7):
        return
    INS_BUSY["checked"] = time.time()
    if llm_key():
        INS_BUSY["task"] = asyncio.create_task(make_insights(app, force))


async def get_insights(req: web.Request):
    """GET /v1/insights：最新一批洞察里没勾掉的（≤ 设置里的上限）。"""
    gen = db.execute("select max(gen) from insights").fetchone()[0]
    rows = db.execute("select id, created_ms, tag, span, short, title, sub, evidence, tip, card_id from insights where gen=? and done=0 and title is not null order by id",
                      (gen,)).fetchall() if gen else []
    if not gen:
        kick_insights(req.app, force=True)
    else:
        kick_insights(req.app)
    keys = ("id", "created_ms", "tag", "span", "short", "title", "sub", "evidence", "tip", "card_id")
    items = []
    for r in rows[:focus_prefs()["insight_cap"]]:
        o = dict(zip(keys, r))
        o["evidence"] = json.loads(o["evidence"] or "[]")
        o["can_done"] = o["card_id"] is not None
        items.append(o)
    t = INS_BUSY["task"]
    return web.json_response({"insights": items, "at": rows[0][1] if rows else (db.execute("select max(created_ms) from insights").fetchone()[0]),
                              "busy": bool(t and not t.done())}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def post_insight_done(req: web.Request):
    """POST /v1/insights/{id}/done：勾掉一条（跟进类连那件答应过的事一起勾掉）。"""
    try:
        iid = int(req.match_info["id"])
    except ValueError:
        return web.json_response({"error": "要 id"}, status=400)
    r = db.execute("select card_id from insights where id=?", (iid,)).fetchone()
    if not r:
        return web.json_response({"error": "没有这条"}, status=404)
    now = int(time.time() * 1000)
    db.execute("update insights set done=1 where id=?", (iid,))
    if r[0]:
        db.execute("update cards set state='done', updated_ms=? where id=?", (now, r[0]))
    db.commit()
    return web.json_response({"ok": True})


# ---------- 问 AI ----------
ASK_STOP = set("的了是我你他她它们在和与就都也还又吧吗呢啊呀么什怎这那哪个一有没不要想说看查找下上过给把被对为从到些么样时候")
ASK_SYSTEM = """你是用户的记忆助手。他戴着录音吊坠，下面是从他的记录里找到的材料：编号的原话（时间 + 谁说的 + 原文，语音识别转写，有错字）、各段的判断、他存过的灵感。
回答他的问题：只根据材料，不编；材料里没有就直说没找到，并说可以怎么问。用到的原话在句末标 [编号]。简体中文，口语，称呼「你」，200 字以内，先给结论。
只回 JSON：{"answer": "回答", "cites": [用到的原话编号], "spark": "回答里如果有值得存成灵感的一句，写出来，30 字以内；没有就 null"}"""


def ask_terms(q):
    words = [w.lower() for w in re.findall(r"[A-Za-z0-9]{2,}", q)]
    cjk = re.findall(r"[一-鿿]+", q)
    grams = []
    for run in cjk:
        for i in range(len(run) - 1):
            g = run[i:i + 2]
            if not (g[0] in ASK_STOP and g[1] in ASK_STOP) and g not in grams:
                grams.append(g)
    return (words + grams)[:16]


def ask_window(q):
    today = datetime.date.today()
    if "今天" in q:
        return today, today
    if "昨天" in q:
        return today - datetime.timedelta(days=1), today - datetime.timedelta(days=1)
    if "前天" in q:
        return today - datetime.timedelta(days=2), today - datetime.timedelta(days=2)
    if "这周" in q or "本周" in q or "这几天" in q or "最近" in q:
        return today - datetime.timedelta(days=6), today
    if "上周" in q:
        return today - datetime.timedelta(days=13), today - datetime.timedelta(days=6)
    return today - datetime.timedelta(days=29), today


async def post_ask(req: web.Request):
    """POST /v1/ask {"q"}：近 30 天（问题里说了今天 / 昨天 / 这周就只看那几天）找原话 → 大模型答，带引用。"""
    try:
        q = str((await req.json()).get("q") or "").strip()
        assert q
    except (ValueError, AssertionError, AttributeError):
        return web.json_response({"error": "要 q"}, status=400)
    d0, d1 = ask_window(q)
    a, b = day_bounds(d0.isoformat())[0], day_bounds(d1.isoformat())[1]
    terms = ask_terms(q)
    rows = []
    if terms:
        cond = " or ".join("text like ?" for _ in terms)
        cand = db.execute(f"select id, start_ms, text, who from utt where start_ms>=? and start_ms<? and (conf is null or conf>=?) and ({cond}) limit 4000",
                          (a, b, CONF_HIDE, *[f"%{t}%" for t in terms])).fetchall()
        rows = sorted(cand, key=lambda r: (-sum(1 for t in terms if t in r[2].lower()), -r[1]))[:30]
    if len(rows) < 8:                                   # 按字找不到几句：补上最近一段的原话
        rows += [r for r in db.execute("select id, start_ms, text, who from utt where start_ms>=? and start_ms<? and (conf is null or conf>=?) and who='me' order by start_ms desc limit 20",
                                       (a, b, CONF_HIDE)).fetchall() if r not in rows]
    rows = sorted(rows[:40], key=lambda r: r[1])
    numbered = [f"[{i + 1}] {datetime.date.fromtimestamp(r[1] / 1000).isoformat()[5:]} {clock_of(r[1])} {'我' if r[3] == 'me' else '别人'}：{r[2]}" for i, r in enumerate(rows)]
    judged = [f"{d[5:]} {clock_of(x)} {json.loads(bd).get('doing') or ''}" for d, x, bd in
              db.execute("select day, a_ms, body from scene_ai where day>=? and day<=? order by day, a_ms", (d0.isoformat(), d1.isoformat())).fetchall()][-150:]
    ideas = [f"{d[5:]} {ti}：{qq[:50]}" for d, ti, qq in db.execute("select day, title, quote from sparks where day>=? and day<=? and status in ('recent','rescued') order by t_ms",
                                                                     (d0.isoformat(), d1.isoformat())).fetchall()][-40:]
    user = f"今天是 {datetime.date.today().isoformat()}。问题：{q}\n\n原话：\n" + "\n".join(numbered) + "\n\n各段判断：\n" + "\n".join(judged) + "\n\n存过的灵感：\n" + "\n".join(ideas)
    try:
        out = await llm_json(req.app["http"], ASK_SYSTEM, user, 3000, timeout=150)
    except Exception as e:                              # noqa: BLE001
        return web.json_response({"error": f"没问成：{e}"}, status=502)
    cites = sorted({int(c) for c in (out.get("cites") or []) if str(c).isdigit() and 1 <= int(c) <= len(rows)})
    quotes = [{"n": c, "id": rows[c - 1][0], "t": rows[c - 1][1], "when": when_label(rows[c - 1][1], int(time.time() * 1000)),
               "who": "我" if rows[c - 1][3] == "me" else "别人", "text": rows[c - 1][2]} for c in cites]
    return web.json_response({"q": q, "answer": str(out.get("answer") or ""), "quotes": quotes, "spark": out.get("spark") or None,
                              "window": [d0.isoformat(), d1.isoformat()], "found": len(rows)}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


# ---------- 设备页：今日曲线 + 14 天专注窗口 ----------
WINDOWS = (("am", "上午", 9, 12), ("md", "午间", 12, 14), ("pm", "下午", 14, 18), ("ev", "晚间", 18, 22))
RHY_CACHE = {}


def day_cells(date):
    """一天 9–22 点每 10 分钟一格：(心率均值或 None, 动没动, 我说了多少毫秒)。过去的日子缓存。"""
    if date in RHY_CACHE:
        return RHY_CACHE[date]
    a, _ = day_bounds(date)
    x0, n = a + 9 * 3600_000, 13 * 6
    hr = [[] for _ in range(n)]
    for t, v in db.execute("select t_ms, v from hr where kind='hr' and t_ms>=? and t_ms<?", (x0, x0 + n * CELL)):
        hr[(t - x0) // CELL].append(v)
    moving = [False] * n
    for r in motion_runs(x0, x0 + n * CELL):
        if r["kind"] in ("walking", "running", "cycling", "automotive"):
            for k in range(max(0, (r["a"] - x0) // CELL), min(n, (r["b"] - x0 - 1) // CELL + 1)):
                moving[k] = True
    talk = [0] * n
    for s0, e0 in db.execute("select start_ms, end_ms from utt where start_ms>=? and start_ms<? and who='me'", (x0, x0 + n * CELL)):
        talk[(s0 - x0) // CELL] += e0 - s0
    out = [(sum(h) / len(h) if h else None, moving[k], talk[k]) for k, h in enumerate(hr)]
    if date != datetime.date.today().isoformat():
        RHY_CACHE[date] = out
    return out


def focus_windows(days):
    """近 N 天每个时段的「专注度」：有心率的格里，坐着、心率不比平时高 10 以上、自己没怎么说话（< 3 分钟）的占多少。一天这时段有心率的格不到一半就不算。"""
    base, today = base_hr(), datetime.date.today()
    out = []
    for wid, label, h0, h1 in WINDOWS:
        pcts, deltas = [], []
        for i in range(days):
            cells = day_cells((today - datetime.timedelta(days=i)).isoformat())[(h0 - 9) * 6:(h1 - 9) * 6]
            have = [c for c in cells if c[0] is not None]
            if len(have) < len(cells) / 2:
                continue
            calm = [c for c in have if not c[1] and c[0] - base < 10 and c[2] < 180_000]
            pcts.append(len(calm) / len(have))
            deltas.append(sum(c[0] for c in have) / len(have) - base)
        out.append({"id": wid, "label": tr(label), "from": f"{h0:02d}:00", "to": f"{h1:02d}:00", "days": len(pcts),
                    "pct": round(sum(pcts) / len(pcts) * 100) if pcts else None, "hr_delta": round(sum(deltas) / len(deltas)) if deltas else None})
    return out


def today_pulse(date):
    """今天 8–20 点 24 个半小时桶：心率比平时静坐高多少（平滑）；心率不够就用「自己说话的密度」，mode 写 talk。外加 3 个关键段和标记。"""
    a, b = day_bounds(date)
    x0, x1, now, base = a + 8 * 3600_000, a + 20 * 3600_000, int(time.time() * 1000), base_hr()
    end = min(now, x1)
    nb = 24
    hr = [[] for _ in range(nb)]
    for t, v in db.execute("select t_ms, v from hr where kind='hr' and t_ms>=? and t_ms<?", (x0, x1)):
        hr[(t - x0) // 1800_000].append(v)
    talk = [0] * nb
    for s0, e0 in db.execute("select start_ms, end_ms from utt where start_ms>=? and start_ms<? and (conf is null or conf>=?)", (x0, x1, CONF_HIDE)):
        talk[(s0 - x0) // 1800_000] += e0 - s0
    done = max(1, min(nb, (end - x0 + 1799_999) // 1800_000)) if end > x0 else 0
    have = sum(1 for k in range(done) if hr[k])
    mode = "hr" if done and have >= done * 0.4 else ("talk" if any(talk) else "none")
    raw = []
    for k in range(nb):
        if k >= done:
            raw.append(None)
        elif mode == "hr":
            raw.append(sum(hr[k]) / len(hr[k]) - base if hr[k] else None)
        else:
            raw.append(min(1.0, talk[k] / 900_000))
    pts = []
    for k in range(nb):                                 # 三点平滑；没数据的桶留空
        near = [raw[j] for j in (k - 1, k, k + 1) if 0 <= j < nb and raw[j] is not None]
        pts.append({"t": x0 + k * 1800_000, "v": round(sum(near) / len(near), 1) if raw[k] is not None and near else None})
    # 关键段：专注（坐得久、心率平、没人说话）· 社交（和人聊、心率不高）· 峰值（压力最高）
    judged, v5 = ai_rows(date), {r[0]: json.loads(r[1]) for r in db.execute("select a_ms, body from scene_v5 where day=?", (date,)).fetchall()}
    nsp = dict(db.execute("select a_ms, count(*) from sparks where day=? and status in ('recent','rescued') group by a_ms", (date,)).fetchall())
    cand = []
    for s in scenes_of(date):
        if s["private"] or s["b"] <= x0 or s["a"] >= end or s["b"] - s["a"] < 10 * 60_000:
            continue
        if s.get("health") == "sleep" or s["scene"] in ("睡觉", "午睡"):
            continue
        hv = [v for (v,) in db.execute("select v from hr where kind='hr' and t_ms>=? and t_ms<?", (s["a"], s["b"]))]
        avg = sum(hv) / len(hv) if hv else None
        rows = db.execute("select who, end_ms-start_ms from utt where start_ms>=? and start_ms<? and (conf is null or conf>=?)", (s["a"], s["b"], CONF_HIDE)).fetchall()
        others = sum(d for w, d in rows if w != "me")
        st = (v5.get(s["a"]) or {}).get("stress")
        st = st if st is not None else stress_of(avg, base)
        j = (judged.get(s["a"]) or {}).get("body") or {}
        cand.append({"a": s["a"], "b": s["b"], "dur": s["b"] - s["a"], "hr": round(avg) if avg else None, "stress": st, "others": others,
                     "label": j.get("doing") or scene_title(s), "sparks": nsp.get(s["a"], 0), "improve": bool((v5.get(s["a"]) or {}).get("improve"))})
    nodes, used = [], set()
    def pick(kind, pool, key):
        pool = [c for c in pool if c["a"] not in used]
        if pool:
            c = max(pool, key=key)
            used.add(c["a"])
            bits = [f"心率 {c['hr']}" if c["hr"] else None, f"✦ {c['sparks']} 想法" if c["sparks"] else None, "1 处可改进" if kind == "peak" and c["improve"] else None]
            nodes.append({"kind": kind, "a": c["a"], "b": c["b"], "t": (c["a"] + c["b"]) // 2, "label": c["label"], "stress": c["stress"],
                          "metric": " · ".join(x for x in bits if x) or None})
    pick("peak", [c for c in cand if c["stress"] is not None and c["stress"] >= 40], lambda c: c["stress"])
    pick("focus", [c for c in cand if c["dur"] >= 30 * 60_000 and c["others"] < 120_000 and (c["stress"] is None or c["stress"] <= 25)], lambda c: c["dur"])
    pick("social", [c for c in cand if c["others"] >= 180_000 and (c["stress"] is None or c["stress"] < 40)], lambda c: c["others"])
    nodes.sort(key=lambda x: x["t"])
    marks = [t for (t,) in db.execute("select t_ms from marks where t_ms>=? and t_ms<? order by t_ms", (a, b)).fetchall()]
    return {"from": x0, "to": x1, "now": now, "mode": mode, "base_hr": base, "pts": pts, "nodes": nodes, "marks": marks}


async def get_rhythm(req: web.Request):
    """GET /v1/rhythm?days=14：设备页 Smart Stack——today（今日曲线 + 关键段 + 标记）和 windows（近 N 天 4 个时段的专注度）。只用现有数据算，不调大模型。"""
    try:
        days = max(3, min(30, int(req.query.get("days", 14))))
    except ValueError:
        days = 14
    date = datetime.date.today().isoformat()
    return web.json_response({"date": date, "today": today_pulse(date), "windows": focus_windows(days), "days": days},
                             dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def get_marks(req: web.Request):
    """GET /v1/marks?date=：这一天的标记（设备页「标记这一刻」的清单），带当时在哪一段。"""
    date = req.query.get("date") or datetime.date.today().isoformat()
    try:
        a, b = day_bounds(date)
    except ValueError:
        return web.json_response({"error": "date 要写成 YYYY-MM-DD"}, status=400)
    sc, judged = scenes_of(date), ai_rows(date)
    out = []
    for t, note in db.execute("select t_ms, note from marks where t_ms>=? and t_ms<? order by t_ms desc", (a, b)).fetchall():
        s = next((x for x in sc if x["a"] <= t < x["b"]), None)
        out.append({"t": t, "note": note or None, "scene": scene_title(s) if s else None, "a": s["a"] if s else None,
                    "doing": ((judged.get(s["a"]) or {}).get("body") or {}).get("doing") if s else None})
    return web.json_response({"date": date, "marks": out}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


# ---------- 设置页：全链路观测 ----------
async def get_observability(req: web.Request):
    """GET /v1/observability/today：醒着以来各路数据的覆盖、空窗、AI 漏斗（录了多久 → 有人声 → 几段 → 前台几条）、48 小时打捞池、家里电脑。"""
    date = datetime.date.today().isoformat()
    a, b = day_bounds(date)
    cd = cov_data(a, b)
    wake = wake_of(a, b)
    x0 = max(a + 7 * 3600_000, wake)
    x1 = cd["end"]
    span = max(1, x1 - x0)
    pend = sum(max(0, min(x1, e0) - max(x0, s0)) for s0, e0 in cd["chunks"]) / span if x1 > x0 else 0
    ks = range(max(0, (x0 - a) // CELL), cd["n"])
    frac = lambda arr: sum(1 for k in ks if arr[k]) / max(1, len(ks))
    cal = cal_events(a, b, allday=False)
    rec = db.execute("select coalesce(sum(end_ms-start_ms),0) from chunks where start_ms>=? and start_ms<?", (a, b)).fetchone()[0]
    speech = db.execute("select coalesce(sum(end_ms-start_ms),0) from utt where start_ms>=? and start_ms<? and (conf is null or conf>=?)", (a, b, CONF_HIDE)).fetchone()[0]
    nsc = sum(1 for s in scenes_of(date) if not s["private"])
    now = int(time.time() * 1000)
    ttl = focus_prefs()["spark_ttl_h"]
    shown = db.execute("select count(*) from sparks where day=? and status in ('recent','rescued')", (date,)).fetchone()[0]
    gen = db.execute("select max(gen) from insights").fetchone()[0]
    nins = db.execute("select count(*) from insights where gen=? and done=0 and title is not null", (gen,)).fetchone()[0] if gen else 0
    pool = [spark_out(r, now, ttl) for r in db.execute(f"select {SPARK_COLS} from sparks where status='filtered' and created_ms>? order by created_ms desc limit 50",
                                                         (now - 48 * 3600_000,)).fetchall()]
    cov = lambda v: round(min(1, v) * 100)
    return web.json_response({
        "date": date, "from": x0, "to": x1,
        "coverage": {"pend": cov(pend), "watch": cov(frac(cd["watch"])), "phone": cov(frac(cd["phone"])), "cal": len(cal)},
        "lanes": lanes_of(cd, wake), "cal": [{"a": e["a"], "b": e["b"], "title": e.get("title")} for e in cal] if cal and isinstance(cal[0], dict) else [],
        "gaps": day_gaps(date, cd),
        "funnel": {"recorded_ms": rec, "speech_ms": speech, "scenes": nsc, "sparks": shown, "insights": nins,
                   "noise_pct": round((1 - speech / rec) * 100) if rec else None},
        "rescue": pool,
        "server": {"version": VERSION, "engine": app_config().get("engine", "accurate"), "model": LLM_MODEL, "retain_days": app_config().get("retain_days"),
                   "asr": ASR}}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def get_focus(_req):
    return web.json_response(focus_prefs(), dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def put_focus(req: web.Request):
    """PUT /v1/prefs/focus {topics?:[{label,on}], insight_cap?, spark_ttl_h?, filter_media?, today_focus_only?, default_xray?}"""
    try:
        o = await req.json()
        cfg = app_config()
        f = dict(cfg.get("focus") or {})
        if "topics" in o:
            f["topics"] = [{"label": str(t["label"]).lstrip("#")[:12], "on": bool(t.get("on", True))} for t in o["topics"] if str(t.get("label") or "").strip()][:12]
        if "insight_cap" in o:
            f["insight_cap"] = max(1, min(3, int(o["insight_cap"])))
        if "spark_ttl_h" in o:
            assert int(o["spark_ttl_h"]) in (24, 48, 72)
            f["spark_ttl_h"] = int(o["spark_ttl_h"])
        for k in ("filter_media", "today_focus_only", "default_xray"):
            if k in o:
                f[k] = bool(o[k])
    except (ValueError, TypeError, KeyError, AssertionError, AttributeError):
        return web.json_response({"error": "topics / insight_cap(1–3) / spark_ttl_h(24|48|72) / 三个开关"}, status=400)
    cfg["focus"] = f
    save_config(cfg)
    log("专注规则改了：", f)
    return web.json_response(focus_prefs(), dumps=lambda o: json.dumps(o, ensure_ascii=False))


async def on_start(app):
    app["http"] = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=120))
    app["tasks"] = {
        get_ingest().start(app),
        asyncio.create_task(retention(app)),
        asyncio.create_task(finalizer(app)),
        asyncio.create_task(featurizer(app)),
        asyncio.create_task(analyst(app)),
    }
    await refresh_me(app["http"])


async def on_stop(app):
    if INGEST is not None:
        await INGEST.stop()
    await app["http"].close()


def lan_ip():
    import socket, subprocess
    if sys.platform == "darwin":                       # 有 VPN / 代理网卡时，Wi-Fi 的地址更靠谱
        for nic in ("en0", "en1"):
            try:
                ip = subprocess.run(["ipconfig", "getifaddr", nic], capture_output=True, text=True, timeout=2).stdout.strip()
                if ip:
                    return ip
            except (OSError, subprocess.SubprocessError):
                pass
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as so:
            so.connect(("10.255.255.255", 1))          # 不会真的发包，只是让系统选出走局域网的那个地址
            return so.getsockname()[0]
    except OSError:
        return "127.0.0.1"


def cli(argv):
    """命令行：set-password · pair [地址] · doctor。服务本身不带参数运行。"""
    cmd = argv[0]
    if cmd == "set-password":
        import getpass
        pw = argv[1] if len(argv) > 1 else getpass.getpass("Admin password / 后台密码: ")
        if len(pw) < 8:
            sys.exit("At least 8 characters / 至少 8 个字符")
        set_password(pw)
        print("Saved (only a salted hash is stored). / 已保存（只存加盐哈希）。")
    elif cmd == "pair":
        url = (argv[1] if len(argv) > 1 else os.environ.get("YUYIN_PUBLIC_URL") or f"http://{lan_ip()}:{PORT}").rstrip("/")
        cfg = app_config()
        eps = cfg.get("endpoints") or []
        if url not in [e.get("url") if isinstance(e, dict) else e for e in eps]:
            eps.append({"url": url, "name": "LAN" if url.startswith("http://") else "Internet"})
            cfg["endpoints"] = eps
            save_config(cfg)
        code = secrets.token_urlsafe(18)
        db.execute("insert into pair_codes(code, expires_ms) values(?,?)", (code, int((time.time() + 3600) * 1000)))
        db.commit()
        from urllib.parse import quote
        link = f"yuyin://pair?u={quote(url, safe='')}&c={code}"
        print(f"\nPairing link (valid 60 min, one phone) / 配对链接（60 分钟内有效，只能配一台）：\n{link}\n")
        try:
            import qrcode
            q = qrcode.QRCode(border=1)
            q.add_data(link)
            q.print_ascii(invert=True)
            print("Scan with the iPhone camera, then tap “Open in Yuyin”. / 用 iPhone 相机扫码，点「在余音中打开」。")
        except ImportError:
            print("(pip install qrcode to show a QR code here / 装了 qrcode 就能在这里显示二维码)")
    elif cmd == "doctor":
        ok = lambda b: "✓" if b else "✗"
        print(f"Yuyin server {VERSION}")
        print(f"{ok(os.path.exists(VAD_MODEL))} VAD model: {VAD_MODEL}")
        try:
            Opus()
            print("✓ libopus")
        except SystemExit as e:
            print(f"✗ {e}")
        import urllib.request
        try:
            urllib.request.build_opener(urllib.request.ProxyHandler({})).open(f"{ASR}/health", timeout=3)   # 不走系统代理：设了 http_proxy 时连本机会被代理挡成 502
            print(f"✓ asr service: {ASR}")
        except Exception as e:                          # noqa: BLE001
            print(f"✗ asr service not reachable ({ASR}): {e}")
        print(f"{ok(llm_key())} AI provider: {LLM_PROVIDER or 'none'} {LLM_MODEL}")
        print(f"{ok(os.path.exists(PASS_FILE))} admin password set")
        print(f"  data: {DATA}  ·  port: {PORT}  ·  language: {LANG}  ·  LAN address: http://{lan_ip()}:{PORT}")
    elif cmd == "bind-device":
        if len(argv) < 3:
            sys.exit("usage: yuyin_server.py bind-device <token_id> <capture|readonly_agent> [client_device]")
        tid = int(argv[1])
        role = argv[2].strip()
        cdev = argv[3].strip() if len(argv) > 3 else None
        if role not in ("capture", "readonly_agent"):
            sys.exit("role must be capture or readonly_agent")
        if role == "capture":
            cdev = molo_ingest._validate_device(cdev)
            if not cdev:
                sys.exit("capture role requires a valid client_device")
        else:
            cdev = None
        try:
            db.execute("begin immediate")
            if role == "capture":
                conflict = db.execute("select id from devices where revoked=0 and role='capture' and bound_client_device=? and id!=?", (cdev, tid)).fetchone()
                if conflict:
                    db.rollback()
                    sys.exit(f"client_device {cdev} already bound to token id {conflict[0]}")
            if not db.execute("select 1 from devices where id=? and revoked=0", (tid,)).fetchone():
                db.rollback()
                sys.exit(f"active device token id {tid} not found")
            db.execute("update devices set role=?, bound_client_device=? where id=?", (role, cdev, tid))
            db.commit()
        except sqlite3.IntegrityError:
            if db.in_transaction:
                db.rollback()
            sys.exit(f"client_device {cdev} already bound concurrently")
        print(f"Bound token id={tid} role={role} client_device={cdev}")
    elif cmd == "list-devices":
        for i, n, r, role, bound in db.execute(
            "select id, name, revoked, coalesce(role, 'capture'), bound_client_device from devices order by id"
        ).fetchall():
            print(f"id={i} name={n} revoked={r} role={role} bound_client_device={bound}")
    else:
        sys.exit("usage: yuyin_server.py [set-password | pair [url] | doctor | list-devices | bind-device <id> <role> [client_device]]")


def main():
    if len(sys.argv) > 1:
        return cli(sys.argv[1:])
    app = web.Application(client_max_size=8 * 1024 * 1024, middlewares=[guard])
    app.on_startup.append(on_start)
    app.on_cleanup.append(on_stop)
    app.add_routes([web.post("/v1/chunks", post_chunk), web.get("/v1/day", get_day), web.get("/v1/lines", get_lines), web.get("/v1/digest", get_digest), web.get("/v1/habit", get_habit), web.post("/v1/habits/{id}", post_habit), web.post("/v1/habit_hit", post_habit_hit),
                    web.post("/v1/context", post_context), web.post("/v1/track", post_track), web.get("/v1/track", get_track),
                    web.post("/v1/hr", post_hr), web.post("/v1/motion", post_motion), web.get("/v1/hr", get_hr), web.get("/v1/days", get_days), web.get("/v1/status", get_status), web.get("/health", health),
                    web.get("/v1/config", get_config), web.post("/v1/retranscribe", post_retranscribe),
                    web.get("/v1/voice", get_voice), web.post("/v1/voice/enroll", post_voice_enroll),
                    web.post("/v1/voice/test", post_voice_test), web.delete("/v1/voice", delete_voice),
                    web.get("/v1/audio", get_audio), web.post("/v1/settings", post_settings),
                    web.post("/v1/pair", post_pair), web.post("/v1/pair/new", post_pair_new),
                    web.get("/v1/devices", get_devices), web.post("/v1/devices/bind", post_bind_device), web.delete("/v1/devices/{id}", delete_device),
                    web.get("/v1/ota/{secret}/{name}", get_ota),
                    web.get("/admin", admin_file), web.get("/admin/", admin_file), web.get("/admin/app.js", admin_file), web.get("/admin/app.css", admin_file),
                    web.get("/admin/me", admin_me), web.get("/admin/vendor/{name}", admin_vendor), web.post("/admin/login", admin_login), web.post("/admin/logout", admin_logout),
                    web.get("/v1/labels", get_labels), web.post("/v1/labels", post_label), web.delete("/v1/labels/{id}", delete_label),
                    web.get("/v1/overview", get_overview), web.get("/v1/export", get_export),
                    web.get("/v1/block", get_block), web.post("/v1/checks", post_check), web.post("/v1/lab", post_lab), web.post("/v1/teach", post_teach),
                    web.get("/v1/suggest", get_suggest), web.get("/v1/scenes", get_scenes), web.get("/v1/summary", get_summary),
                    web.get("/v1/cards", get_cards), web.post("/v1/cards/{id}", post_card), web.post("/v1/feedback", post_feedback),
                    web.post("/v1/marks", post_mark), web.get("/v1/scene", get_scene),
                    web.post("/v1/health", post_health), web.post("/v1/phone", post_phone), web.post("/v1/calendar", post_calendar),
                    web.delete("/v1/card_prefs", delete_card_prefs), web.post("/v1/fill", post_fill),
                    # 0.18：v5 四页
                    web.get("/v1/rhythm", get_rhythm), web.get("/v1/insights", get_insights), web.post("/v1/insights/{id}/done", post_insight_done),
                    web.get("/v1/sparks", get_sparks), web.post("/v1/sparks", post_spark), web.post("/v1/sparks/synthesize", post_sparks_synthesize),
                    web.post("/v1/sparks/rescue/{id}", post_spark_rescue), web.post("/v1/sparks/{id}", post_spark_update),
                    web.post("/v1/ask", post_ask), web.get("/v1/observability/today", get_observability),
                    web.get("/v1/prefs/focus", get_focus), web.put("/v1/prefs/focus", put_focus), web.get("/v1/marks", get_marks),
                    web.post("/v1/molo/client_status", post_molo_client_status),
                    web.get("/v1/molo/readiness", get_molo_readiness),
                    web.get("/v1/molo/reviews", get_molo_reviews),
                    web.get("/v1/molo/review", get_molo_review),
                    web.post("/v1/molo/reviews/rerun", post_molo_review_rerun),
                    web.get("/v1/molo/jobs", get_molo_jobs),
                    web.get("/v1/molo/playbooks", get_molo_playbooks),
                    web.post("/v1/molo/playbooks/action", post_molo_playbook_action),
                    web.post("/v1/molo/todos/action", post_molo_todo_action),
                    web.get("/v1/molo/marks", get_molo_marks),
                    web.post("/v1/molo/marks", post_molo_marks),
                    web.post("/v1/molo/marks/delete", post_molo_marks_delete),
                    web.get("/v1/molo/speakers", get_molo_speakers),
                    web.post("/v1/molo/speakers", post_molo_speakers),
                    web.post("/v1/molo/speakers/delete", post_molo_speakers_delete),
                    web.post("/v1/molo/speakers/enroll", post_molo_speaker_enroll),
                    web.get("/v1/molo/periodic", get_molo_periodic),
                    web.post("/v1/molo/periodic/generate", post_molo_periodic_generate)])
    log(f"余音服务 {VERSION} 启动：0.0.0.0:{PORT}，数据在 {DATA}，转写走 {ASR}（备用 {VOICE}）")
    web.run_app(app, host="0.0.0.0", port=PORT, print=None)


if __name__ == "__main__":
    main()
