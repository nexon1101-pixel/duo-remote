"""WebSocketサーバー。認証、映像の送信、入力の受け付けを行う。"""
from __future__ import annotations

import asyncio
import base64
import collections
import hmac
import json
import logging
import re
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Any, Callable, Protocol

from websockets.asyncio.server import ServerConnection
from websockets.exceptions import ConnectionClosed

from . import files, gamepad, observe, protocol, udp as udp_mod
from .audio import ALLOWED_CHANNELS, ALLOWED_CODECS, ALLOWED_RATES, OPUS_RATE, AudioError
from .capture import StreamError, output_size
from .input_win import AudioMuteError, ClipboardError, PowerError, from_windows_newlines, keyboard_layout, to_windows_newlines
from .udp import UdpEndpoint, UdpPeer
from .virtual_display import VirtualDisplayError, clamp_scale, monitor_of

log = logging.getLogger(__name__)

HELLO_TIMEOUT_SEC = 5
# 切断や引き継ぎの前に出す知らせの送信を待つ上限（秒）。相手が受け取らない接続では
# 送信が終わらないことがあり、知らせに引っかかって後片付け自体が止まるのを防ぐ
NOTICE_SEND_TIMEOUT_SEC = 5
IME_POLL_SEC = 0.5
# pad を反映する間隔の下限（秒）。1秒に120回まで。超えた分は、最後の状態だけ反映する
PAD_MIN_INTERVAL_SEC = 1 / gamepad.MAX_PAD_PER_SEC
WINDOW_POLL_SEC = 0.5
# 撮る範囲の最小の大きさ（画素）。これより小さいと、エンコーダーが受け付けないことがある
MIN_REGION = 160
# 通信が切れたとき、仮想ディスプレイを無効に戻し、持ってきたウィンドウを元に戻すまでの待ち時間（秒）。
# この間につなぎ直せば、そのまま続きができる。iPhone の「切断」ボタンのときは、待たずに戻す
RESTORE_GRACE_SEC = 120
# 仮想ディスプレイを撮り始めるときの、やり直しの回数、最初のフレームを待つ時間、やり直す前の待ち時間（秒）。
# 解像度を変えた直後などは、モニターの番号や位置が落ち着くまで、撮るのに失敗することがある
VIRTUAL_START_ATTEMPTS = 3
VIRTUAL_FIRST_FRAME_SEC = 8
VIRTUAL_RETRY_SEC = 1.5
# 撮影が途中で止まったとき（画面の設定が変わる、UAC の画面に切り替わる、など。DXGI_ERROR_ACCESS_LOST）の撮り直し。
# 待ち時間は、止まった回数 × RESTART_DELAY_SEC。RESTART_WINDOW_SEC のうちに RESTART_MAX 回を超えて止まったら、あきらめる
RESTART_DELAY_SEC = 1.0
RESTART_MAX = 5
RESTART_WINDOW_SEC = 30
# 送り待ちの映像がこれを超えたら、次のキーフレームまで映像を捨てる（遅れをためないため）
MAX_QUEUED_FRAMES = 4
MAX_BUFFERED_BYTES = 256 * 1024
# 音の送信バッファがこれを超えたら、音を捨てる（遅れをためないため）
MAX_AUDIO_BUFFERED_BYTES = 128 * 1024
# クライアントが選べるビットレートの範囲（kbps）
MIN_BITRATE_KBPS = 500
MAX_BITRATE_KBPS = 20000
MIN_FPS, MAX_FPS = 5, 120
# stats を送る間隔（秒）
STATS_INTERVAL_SEC = 2.0

# ウィンドウだけを撮るとき、最初の1枚が届くまで、描き直しを頼む間隔と回数
NUDGE_INTERVAL_SEC = 0.3
NUDGE_ATTEMPTS = 20

# UDP の KEEPALIVE が切れていないかを調べる間隔（秒）。切れる時間は udp.KEEPALIVE_TIMEOUT_SEC
UDP_WATCH_SEC = 0.5
TRANSPORTS = ("tcp", "udp", "auto")

# 操作の入力のメッセージ。数えて、ログに出す（タッチやキーが PC に届いているかを見分けるため）
INPUT_TYPES = frozenset({"move", "move_rel", "button", "scroll", "key", "text", "ime"})

# 視聴（role="view"）の接続でも受け付けるメッセージ。映像と音のほか、状態を変えない問い合わせだけ
VIEWER_ALLOWED = frozenset({
    "list_windows", "window_thumb", "list_monitors", "quality", "transport",
    "audio", "clip_get", "clip_pull", "takeover", "observe",
})
# 視聴の接続では受け付けない、PC の状態を変えるメッセージ。error で理由を返す
VIEWER_DENIED = frozenset({
    "mode", "bring", "restore", "power", "local_mute", "clip_set", "file_put", "file_end",
    "invoke",
})

VK_RETURN = 0x0D
_NEWLINE = re.compile(r"\r\n|\r|\n")


@dataclass
class Settings:
    token: str
    fps: int = 60
    bitrate_kbps: int = 8000
    max_height: int = 0
    # ウィンドウを表示するとき、画面を切り抜かず、ウィンドウだけを撮る（ffmpeg に gfxcapture があるとき）
    window_capture: bool = False
    # 映像の形（h264 か hevc）。接続ごとに、hello の codecs と、サーバーが作れるもので決める
    codec: str = "h264"
    # サーバーが H.265 を作れるか（NVENC の hevc_nvenc があるか）
    hevc_available: bool = False
    # キーフレームの間隔を短くする（約0.5秒）。hello の transport が udp か auto のときだけ。
    # ffmpeg の間隔は、撮り始めに決まるので、接続の途中では変えない（TCP に戻しても、短いまま）
    short_gop: bool = False
    # 接続と、操作の引き継ぎを知らせる Webhook（Discord）の URL。空なら知らせない
    notify_webhook_url: str = ""
    # 操作の接続が、この秒数ずっと無操作だったら、掴んだままの接続対策として切る（0 で無効）
    control_idle_timeout_sec: float = 600.0


class Stream(Protocol):
    async def start(self) -> None: ...
    def frames(self): ...
    async def stop(self) -> None: ...


# 引数: (周波数, チャンネル数) -> 音の取得元（start、frames、stop を持つ）
AudioFactory = Callable[[int, int], Any]

# 引数: (設定, 撮る大きさ, 撮る範囲（Noneなら、モニター全体。デスクトップ上の位置）, モニター（Noneなら主モニター）,
#        ウィンドウ（window_capture のときだけ。ウィンドウだけを撮る）) -> 映像の取得元
StreamFactory = Callable[
    [Settings, "tuple[int, int]", "tuple[int, int, int, int] | None", "dict | None", "int | None"], Stream
]


def _num(v: Any, default: float | None = None) -> float | None:
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return default
    return float(v)


def _unit(v: Any) -> float | None:
    n = _num(v)
    return None if n is None else min(max(n, 0.0), 1.0)


def _int(v: Any) -> int | None:
    return v if isinstance(v, int) and not isinstance(v, bool) else None


def clamp_fps(v: float) -> int:
    return min(max(int(v), MIN_FPS), MAX_FPS)


def clamp_bitrate(v: float) -> int:
    return min(max(int(v), MIN_BITRATE_KBPS), MAX_BITRATE_KBPS)


def monitor_info(m: dict) -> dict:
    """モニターを、クライアントに知らせる形にする。id は、Windows のデバイス名（接続し直しても変わらない）。"""
    x, y, w, h = m["rect"]
    return {
        "id": m["name"], "name": m["name"].removeprefix("\\\\.\\"), "w": w, "h": h,
        "primary": bool(m["primary"]), "virtual": bool(m.get("virtual")),
    }


def clamp_region(
    rect: tuple[int, int, int, int], bounds: tuple[int, ...]
) -> tuple[int, int, int, int] | None:
    """ウィンドウの範囲を、モニターの中に収まるよう切り詰める。幅と高さは偶数にそろえる。
    bounds は、モニターの (x, y, 幅, 高さ)。(幅, 高さ) だけのときは、左上が (0, 0) のモニター。
    モニターの外にあるときや、小さすぎるときはNone。"""
    x, y, w, h = rect
    bx, by, bw, bh = bounds if len(bounds) == 4 else (0, 0, *bounds)
    left, top = max(x, bx), max(y, by)
    right, bottom = min(x + w, bx + bw), min(y + h, by + bh)
    w, h = right - left, bottom - top
    w, h = w - (w % 2), h - (h % 2)
    if w < MIN_REGION or h < MIN_REGION:
        return None
    return left, top, w, h


def _reason(exc: BaseException) -> str:
    """エラーの文のうち、利用者に見せる1行（いちばん最後の、空でない行）。"""
    lines = [line.strip() for line in str(exc).splitlines() if line.strip()]
    text = lines[-1] if lines else type(exc).__name__
    return text if len(text) <= 160 else text[:157] + "…"


def dispatch_input(msg: dict[str, Any], backend, held: set | None = None) -> dict[str, Any] | None:
    """入力のメッセージを処理する。返事が要るときだけ、その内容を返す。
    heldには、押したままのボタンとキーを入れておく（切断のときに離すため）。"""
    held = held if held is not None else set()
    t = msg.get("t")
    if t == "move":
        x, y = _unit(msg.get("x")), _unit(msg.get("y"))
        if x is not None and y is not None:
            backend.move(x, y)
    elif t == "move_rel":
        dx, dy = _num(msg.get("dx"), 0.0), _num(msg.get("dy"), 0.0)
        dx, dy = min(max(dx, -1.0), 1.0), min(max(dy, -1.0), 1.0)
        if dx or dy:
            backend.move_rel(dx, dy)
    elif t == "button":
        b, d = msg.get("b"), msg.get("d")
        if b in ("left", "right", "middle") and d in ("down", "up"):
            backend.button(b, d == "down", _unit(msg.get("x")), _unit(msg.get("y")))
            (held.add if d == "down" else held.discard)(("button", b))
    elif t == "scroll":
        dx, dy = _num(msg.get("dx"), 0.0), _num(msg.get("dy"), 0.0)
        if dx or dy:
            backend.scroll(dx, dy)
    elif t == "key":
        vk, sc, d = _int(msg.get("vk")), _int(msg.get("sc")), msg.get("d")
        if d not in ("down", "up"):
            return None
        mark = held.add if d == "down" else held.discard
        if sc is not None:
            # 1バイトのスキャンコードか、拡張キー（0xE0 が付くもの）
            if 1 <= sc <= 0xFF or 0xE001 <= sc <= 0xE0FF:
                backend.key_scan(sc, d == "down")
                mark(("scan", sc))
        elif vk is not None and 1 <= vk <= 254:
            backend.key(vk, d == "down")
            mark(("key", vk))
    elif t == "text":
        s = msg.get("s")
        if isinstance(s, str) and s:
            # 改行は、文字のままだと多くのアプリで改行にならないので、Enter として押す
            lines = _NEWLINE.split(s[: protocol.MAX_TEXT_LENGTH])
            for i, line in enumerate(lines):
                if i > 0:
                    backend.key(VK_RETURN, True)
                    backend.key(VK_RETURN, False)
                if line:
                    backend.text(line)
    elif t == "ime":
        on = msg.get("on")
        if isinstance(on, bool):
            backend.ime_set(on)
    elif t == "ping":
        return {"t": "pong", "n": msg.get("n")}
    else:
        log.debug("未対応のメッセージを無視します: %r", t)
    return None


def _input_summary(session: "Session") -> str:
    """この接続で受け取った操作の数。「move 120、button 4」のように。1つもなければ「なし」。"""
    counts = session.input_counts
    return "、".join(f"{k} {v}" for k, v in sorted(counts.items())) if counts else "なし"


def choose_codec(wanted: Any, hevc_available: bool) -> str:
    """hello の codecs（使いたい順）から、サーバーが作れる最初のものを選ぶ。なければ h264。"""
    if isinstance(wanted, list):
        for codec in wanted:
            if codec == "hevc" and hevc_available:
                return "hevc"
            if codec == "h264":
                return "h264"
    return "h264"


# Windows set-1 make codes. A stored binding is exactly one chord, never arbitrary events.
_MOD_GROUPS = ({0x1D, 0xE01D}, {0x2A, 0x36}, {0x38, 0xE038}, {0xE05B, 0xE05C})
_SHORTCUT_MODS = set().union(*_MOD_GROUPS)


def shortcut_chord(mods, sc):
    if (not isinstance(mods, list) or len(mods) > 4
            or any(type(m) is not int or m not in _SHORTCUT_MODS for m in mods)
            or len(set(mods)) != len(mods) or type(sc) is not int or sc in _SHORTCUT_MODS
            or not (1 <= sc <= 0x7F or 0xE001 <= sc <= 0xE07F)):
        return None
    if any(len(group.intersection(mods)) > 1 for group in _MOD_GROUPS):
        return None
    if sc == 0x26 and set(mods) & {0xE05B, 0xE05C}:  # Win+L must not strand the session.
        return None
    if sc == 0xE053 and set(mods) & {0x1D, 0xE01D} and set(mods) & {0x38, 0xE038}:
        return None
    return (*mods, sc)


def release_held(backend, held: set) -> None:
    """押したままのボタンとキーを、すべて離す。"""
    for kind, value in sorted(held, key=repr):
        try:
            if kind == "button":
                backend.button(value, False)
            elif kind == "scan":
                backend.key_scan(value, False)
            else:
                backend.key(value, False)
        except Exception:  # 離せなくても、残りは続ける
            log.exception("離す操作でエラーが出ました: %s %s", kind, value)
    held.clear()


class Session:
    """1つの接続。表示する範囲（画面全体か、ウィンドウ1つ）と、その映像を受け持つ。"""

    def __init__(
        self, ws: ServerConnection, settings: Settings, backend, stream_factory: StreamFactory,
        audio_factory: AudioFactory | None = None, udp: UdpEndpoint | None = None,
        pad_factory: Callable[[], gamepad.VirtualPad] | None = None, pad_reason: str | None = "未対応です",
        role: str = "control",
    ) -> None:
        self.ws = ws
        # 接続の役割。"control" は操作できる（同時に1つだけ）。"view" は視聴だけ
        self.role = role
        # 操作の引き継ぎを頼まれたときに呼ぶ（make_handler が入れる。視聴の接続だけが使う）
        self.on_takeover: "Callable[[Session], Any] | None" = None
        # 別の接続に操作を引き継いで、この接続が終わるところか
        self.taken_over = False
        # 引き継いだのが、同じ端末からのつなぎ直しか
        self.taken_over_same_device = False
        # hello で名乗ったクライアント名（通知に出す。なければ空）
        self.client_name = ""
        # hello で名乗った端末の識別子（なければ空）。同じ端末からのつなぎ直しを、
        # 前の接続と置き換えるために使う。認証には使わない
        self.device_id = ""
        # 最後にクライアントから何か届いた時刻（操作の接続の、無操作タイムアウトの判定に使う）
        self.last_activity = time.monotonic()
        self._idle_warned = False  # 無操作の警告（切断の約1分前）を、すでに送ったか
        # 仮想のゲームパッド。pad_reason は、使えないときの理由（使えるときは None）
        self.pad_factory = pad_factory
        self.pad_reason = pad_reason
        self._pad: gamepad.VirtualPad | None = None
        self._pad_given_up = False  # 使えないと返した。以後の pad は、静かに捨てる
        self._pad_pending: tuple | None = None  # 間隔の下限のために、まだ反映していない最後の状態
        self._pad_last = 0.0  # 最後に反映した時刻
        self._pad_timer: asyncio.TimerHandle | None = None
        self._pad_tasks: set[asyncio.Task] = set()
        self.udp = udp
        self.peer: UdpPeer | None = None  # UDP を使えるときだけ（welcome に udp_key を付けた接続）
        self.use_udp = False  # 映像と音を、UDP で送っている
        self._need_key = False  # WebSocket に戻した直後は、次のキーフレームから送る
        self._audio_codec = "pcm"
        self.audio_factory = audio_factory
        self._audio = None
        self._audio_task: asyncio.Task | None = None
        self._thumb_task: asyncio.Task | None = None
        self.files = files.FileTransfer(self.send, ws.send, backend)
        # 直前の observe で取った部品の記録（タグ→記録）。invoke が使う
        self._uia_records: dict | None = None
        self.settings = settings
        self.backend = backend
        self.stream_factory = stream_factory
        self.held: set = set()
        self.shortcuts = False
        self._context_epoch = 0
        self._changing_target = False
        self.window: int | None = None  # 表示しているウィンドウ。Noneなら、ウィンドウ1つではない
        self.region: tuple[int, int, int, int] | None = None
        # 撮っているモニター。Noneなら主モニター。仮想ディスプレイのデスクトップを映すときは、そのモニター
        self.monitor: dict | None = None
        self.size = (0, 0)
        self._vscale = 1.0  # 最後の mode で指定された、仮想ディスプレイの解像度の倍率（1.0〜2.0）
        loop = asyncio.get_running_loop()
        self.failed: asyncio.Future = loop.create_future()
        self._stream: Stream | None = None
        self._video: asyncio.Task | None = None
        self._first_frame = asyncio.Event()  # 今の映像の、最初のフレームが届いた
        self._verifying = False  # 撮り始めを確認している間は、失敗しても、接続を切らない（やり直す）
        self._paused = False  # 画面の設定を変える間、撮影を止めている
        self._restarts: list[float] = []  # 撮影が止まって、撮り直した時刻
        self._recovery: asyncio.Task | None = None
        self.input_counts: collections.Counter = collections.Counter()  # 受け取った操作の数（種類ごと）
        self._nudge: asyncio.Task | None = None  # ウィンドウに描き直しを頼む（最初の1枚が届くまで）
        self._lock = asyncio.Lock()
        self._t0 = time.monotonic()
        # stats 用の数え上げ（送ったフレーム数、捨てたフレーム数、送った映像のバイト数）
        self._sent = self._dropped = self._bytes = 0
        self._stats_mark = (0, 0, 0, time.monotonic())

    async def send(self, obj: dict[str, Any]) -> None:
        await self.ws.send(protocol.dumps(obj))

    async def send_notice(self, message: str) -> None:
        """切断や引き継ぎの前に出す知らせ。届かなくても、呼び出し側の後片付けは止めない。

        相手が受け取らなくなった接続では送信が終わらないことがあるため、待ち時間に
        上限を付ける。失敗は静かに捨てる（知らせ自体が目的ではないため）。"""
        try:
            await asyncio.wait_for(
                self.send({"t": "notice", "message": message}), NOTICE_SEND_TIMEOUT_SEC
            )
        except Exception:
            pass

    # --- 映像

    async def open_stream(self) -> None:
        """今の範囲で撮り始める（まだ送らない）。"""
        if self.region is not None:
            src = self.region[2], self.region[3]
        elif self.monitor is not None:
            src = self.monitor["rect"][2], self.monitor["rect"][3]
        else:
            src = self.backend.screen_size()
        self.size = output_size(src[0], src[1], self.settings.max_height)
        window = self.window if self.settings.window_capture else None
        self._stream = self.stream_factory(self.settings, src, self.region, self.monitor, window)
        await self._stream.start()

    def start_video(self) -> None:
        stream = self._stream
        assert stream is not None
        self._first_frame = asyncio.Event()
        self._video = asyncio.create_task(self._send_video(stream, self._first_frame))
        self._video.add_done_callback(self._video_done)
        if self.settings.window_capture and self.window is not None:
            self._nudge = asyncio.create_task(self._nudge_window(self.window, self._first_frame, self._video))

    async def _nudge_window(self, wid: int, first_frame: asyncio.Event, video: asyncio.Task) -> None:
        """ウィンドウだけを撮るとき、最初の1枚が届くまで、ウィンドウに描き直しを頼む。
        ffmpeg 8.1 の gfxcapture は、ウィンドウの中身が変わるまで、1枚も出さないため。"""
        for _ in range(NUDGE_ATTEMPTS):
            await asyncio.sleep(NUDGE_INTERVAL_SEC)
            if first_frame.is_set() or video.done() or self.window != wid:
                return
            await asyncio.to_thread(self.backend.repaint_window, wid)

    async def _send_video(self, stream: Stream, first_frame: asyncio.Event) -> None:
        """映像を送る。ffmpegからの読み取りは別に動かし、送るのが追いつかないときは古いフレームを捨てる。"""
        queue: asyncio.Queue = asyncio.Queue()
        reader = asyncio.create_task(self._read_frames(stream, queue, first_frame))
        try:
            while True:
                item = await queue.get()
                if isinstance(item, BaseException):
                    raise item
                keyframe, unit, ts = item
                if self._need_key:
                    if not keyframe:
                        self._dropped += 1
                        continue
                    self._need_key = False
                if self.use_udp and self.udp is not None and self.peer is not None:
                    self.udp.send_frame(self.peer, udp_mod.KIND_VIDEO, ts, keyframe, unit)
                else:
                    await self.ws.send(protocol.pack_frame(unit, keyframe, ts))
                self._sent += 1
                self._bytes += len(unit)
        finally:
            reader.cancel()
            await asyncio.gather(reader, return_exceptions=True)

    async def _read_frames(self, stream: Stream, queue: asyncio.Queue, first_frame: asyncio.Event) -> None:
        dropping = False
        dropped = 0
        try:
            async for keyframe, unit in stream.frames():
                first_frame.set()
                ts = int((time.monotonic() - self._t0) * 1000)
                if queue.qsize() >= MAX_QUEUED_FRAMES or self._buffered_bytes() > MAX_BUFFERED_BYTES:
                    if not dropping:
                        log.info("通信が追いつかないため、次のキーフレームまで映像を捨てます")
                    dropping = True
                    while not queue.empty():
                        queue.get_nowait()
                        dropped += 1
                        self._dropped += 1
                if dropping:
                    # キーフレームの途中からは表示できないので、次のキーフレームまで待つ
                    if not keyframe:
                        dropped += 1
                        self._dropped += 1
                        continue
                    dropping = False
                    log.info("映像を %d フレーム捨てました", dropped)
                    dropped = 0
                queue.put_nowait((keyframe, unit, ts))
        except Exception as e:  # ffmpegが止まったときなど。送る側で投げ直す
            queue.put_nowait(e)

    def take_stats(self) -> dict[str, Any]:
        """前に呼んでからの、送ったフレーム数、捨てたフレーム数、送った映像の量（kbps）。"""
        sent0, dropped0, bytes0, t0 = self._stats_mark
        now = time.monotonic()
        self._stats_mark = (self._sent, self._dropped, self._bytes, now)
        elapsed = max(now - t0, 1e-3)
        return {
            "t": "stats", "sent": self._sent - sent0, "dropped": self._dropped - dropped0,
            "kbps": round((self._bytes - bytes0) * 8 / 1000 / elapsed),
        }

    async def send_stats(self) -> None:
        """約2秒ごとに stats を送る（映像を止めている間も送る）。"""
        while True:
            await asyncio.sleep(STATS_INTERVAL_SEC)
            await self.send(self.take_stats())

    def _buffered_bytes(self) -> int:
        if self.use_udp and self.udp is not None:
            return self.udp.buffered_bytes()
        transport = getattr(self.ws, "transport", None)
        try:
            return transport.get_write_buffer_size() if transport is not None else 0
        except (AttributeError, RuntimeError):
            return 0

    # --- 音

    async def set_audio(self, msg: dict[str, Any]) -> None:
        """音を送る・止める。取り始めたら、先に audio_state で形を知らせてから、音を送る。"""
        await self.stop_audio()
        if msg.get("on") is not True:
            await self.send({"t": "audio_state", "on": False})
            return
        rate, channels = _int(msg.get("rate")) or 48000, _int(msg.get("channels")) or 2
        codec = msg.get("codec") or "pcm"
        if codec not in ALLOWED_CODECS or (codec == "opus" and rate != OPUS_RATE):
            await self.send({"t": "audio_state", "on": False, "reason": "その音の形は使えません"})
            return
        if rate not in ALLOWED_RATES or channels not in ALLOWED_CHANNELS:
            await self.send({"t": "audio_state", "on": False, "reason": "その音の形は使えません"})
            return
        if self.audio_factory is None:
            await self.send({"t": "audio_state", "on": False, "reason": "このサーバーでは音を送れません"})
            return
        stream = self.audio_factory(rate, channels, "opus") if codec == "opus" else self.audio_factory(rate, channels)
        try:
            await stream.start()
        except AudioError as e:
            log.warning("音を始められませんでした: %s", e)
            await self.send({"t": "audio_state", "on": False, "reason": str(e)})
            return
        self._audio = stream
        self._audio_codec = codec
        await self.send({"t": "audio_state", "on": True, "rate": rate, "channels": channels, "codec": codec})
        self._audio_task = asyncio.create_task(self._send_audio(stream))

    async def _send_audio(self, stream) -> None:
        try:
            async for chunk in stream.frames():
                if self._buffered_bytes() > MAX_AUDIO_BUFFERED_BYTES:
                    continue  # 通信が追いつかないので、この音は捨てる
                ts = int((time.monotonic() - self._t0) * 1000)
                # 音は分けない。Opus の1パケットが入るときだけ UDP で送る（PCM は大きいので WebSocket のまま）
                if (
                    self.use_udp and self.udp is not None and self.peer is not None
                    and self._audio_codec == "opus" and len(chunk) <= udp_mod.MAX_CHUNK
                ):
                    self.udp.send_frame(self.peer, udp_mod.KIND_AUDIO, ts, False, chunk)
                else:
                    await self.ws.send(protocol.pack_audio(chunk, ts))
        except asyncio.CancelledError:
            raise
        except ConnectionClosed:
            pass
        except Exception as e:  # ffmpeg が止まったときなど。映像は続ける
            log.warning("音が止まりました: %s", e)
            try:
                await self.send({"t": "audio_state", "on": False, "reason": "音が止まりました"})
            except ConnectionClosed:
                pass

    async def stop_audio(self) -> None:
        task, stream = self._audio_task, self._audio
        self._audio_task = self._audio = None
        if task is not None:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
        if stream is not None:
            await stream.stop()

    # --- UDP

    async def set_transport(self, msg: dict[str, Any]) -> None:
        """クライアントが頼む、映像と音の送り方の切り替え。udp は、BIND が合って、ACK を返したあとだけ。"""
        mode = msg.get("mode")
        if mode == "udp":
            if self.peer is None or not self.peer.bound:
                await self.send({"t": "error", "message": "UDP がつながっていないため、WebSocket のままにします"})
                return
            self.peer.last_seen = max(self.peer.last_seen, time.monotonic())
            self.use_udp = True
            log.info("映像と音を UDP で送ります")
        elif mode == "tcp":
            if self.use_udp:
                self.use_udp = False
                self._need_key = True
                log.info("映像と音を WebSocket に戻します")

    async def watch_udp(self) -> None:
        """UDP で送っている間、KEEPALIVE が切れたら、WebSocket に戻して、クライアントに知らせる。"""
        peer = self.peer
        assert peer is not None
        while True:
            await asyncio.sleep(UDP_WATCH_SEC)
            if self.use_udp and peer.expired():
                log.warning("UDP の KEEPALIVE が %d 秒なかったので、WebSocket に戻します", udp_mod.KEEPALIVE_TIMEOUT_SEC)
                self.use_udp = False
                self._need_key = True  # 戻した映像は、キーフレームから始める
                await self.send({"t": "transport", "mode": "tcp"})

    # --- ゲームパッド

    async def handle_pad(self, msg: dict[str, Any]) -> None:
        if self._pad_given_up:
            return
        if self._pad is None:
            # 作るのは、イベントループの上で直接行う（待っている間に切れて、取り外し損ねるのを防ぐため）
            reason = self.pad_reason
            pad = None
            if self.pad_factory is not None and reason is None:
                try:
                    pad = self.pad_factory()
                    pad.connect()
                except gamepad.PadUnavailable as e:
                    pad, reason = None, str(e)
                except Exception as e:
                    log.exception("仮想のゲームパッドを作れませんでした")
                    pad, reason = None, f"作れませんでした（{type(e).__name__}）"
            if pad is None:
                self._pad_given_up = True
                await self.send({"t": "pad_state", "available": False, "reason": reason or "使えません"})
                return
            loop = asyncio.get_running_loop()

            def on_rumble(large: float, small: float) -> None:
                # ドライバーのスレッドから呼ばれる。ループに渡す
                try:
                    loop.call_soon_threadsafe(self._rumble, large, small)
                except RuntimeError:  # ループが閉じている
                    pass

            pad.set_rumble_callback(on_rumble)
            self._pad = pad
            log.info("仮想のゲームパッドを作りました")
            await self.send({"t": "pad_state", "available": True})
        state = gamepad.clean_state(msg)
        wait = self._pad_last + PAD_MIN_INTERVAL_SEC - time.monotonic()
        if wait > 0:
            # 速すぎる。最後の状態だけ、間隔が空いてから反映する
            self._pad_pending = state
            if self._pad_timer is None:
                self._pad_timer = asyncio.get_running_loop().call_later(wait, self._flush_pad)
            return
        self._pad_pending = None
        self._apply_pad(state)

    def _flush_pad(self) -> None:
        self._pad_timer = None
        state, self._pad_pending = self._pad_pending, None
        if state is not None:
            self._apply_pad(state)

    def _apply_pad(self, state: tuple) -> None:
        if self._pad is None:
            return
        self._pad_last = time.monotonic()
        try:
            self._pad.update(*state)
        except Exception:
            log.exception("仮想のゲームパッドに反映できませんでした")

    def _rumble(self, large: float, small: float) -> None:
        if self._pad is None or self.failed.done():
            return
        task = asyncio.create_task(self._send_rumble(large, small))
        self._pad_tasks.add(task)
        task.add_done_callback(self._pad_tasks.discard)

    async def _send_rumble(self, large: float, small: float) -> None:
        try:
            await self.send({"t": "rumble", "l": large, "r": small})
        except Exception:  # 切れかけている
            pass

    def clear_pad_pending(self) -> None:
        if self._pad_timer is not None:
            self._pad_timer.cancel()
            self._pad_timer = None
        self._pad_pending = None
        self._pad_last = 0.0

    def neutral_pad(self) -> None:
        """姿勢・入力面の変更。既存のコントローラーを保ち、押下と遅延更新だけを解除する。"""
        self.clear_pad_pending()
        if self._pad is not None:
            try:
                self._pad.reset()
            except Exception:
                log.exception("仮想のゲームパッドの中立化に失敗しました")

    def stop_pad(self) -> None:
        """状態を全部 0 にして、取り外す。何度呼んでもよい。"""
        self.clear_pad_pending()
        pad, self._pad = self._pad, None
        for task in list(self._pad_tasks):
            task.cancel()
        if pad is None:
            return
        pad.set_rumble_callback(None)
        for step in (pad.reset, pad.close):  # 片方が失敗しても、もう片方は行う
            try:
                step()
            except Exception:
                log.exception("仮想のゲームパッドを取り外せませんでした")
        log.info("仮想のゲームパッドを取り外しました")

    def _video_done(self, task: asyncio.Task) -> None:
        if task.cancelled() or self.failed.done() or self._verifying:
            return
        exc = task.exception()
        if exc is None:
            return
        if isinstance(exc, StreamError):
            # 撮影が止まった。画面の設定が変わると、動いている撮影は、すべて一度無効になる（DXGI_ERROR_ACCESS_LOST）。
            # 接続を切らずに、撮り直す
            self._recovery = asyncio.create_task(self._recover(task, exc))
            return
        self.failed.set_exception(exc)

    async def _recover(self, task: asyncio.Task, exc: BaseException) -> None:
        async with self._lock:
            if self._video is not task or self.failed.done():
                return  # もう別の映像に替わっている
            now = time.monotonic()
            self._restarts = [t for t in self._restarts if now - t < RESTART_WINDOW_SEC] + [now]
            try:
                if len(self._restarts) > RESTART_MAX:
                    raise exc
                log.warning("映像が止まりました。撮り直します（%d/%d回目）: %s", len(self._restarts), RESTART_MAX, _reason(exc))
                await asyncio.sleep(RESTART_DELAY_SEC * len(self._restarts))
                await self._switch(*self._current_target())
            except ConnectionClosed:
                pass
            except StreamError as e:
                if self.window is None and self.monitor is None:
                    # 本物の画面も撮れない。接続を閉じる
                    if not self.failed.done():
                        self.failed.set_exception(e)
                    return
                log.error("映像が止まり続けるため、メイン画面に戻します: %s", e)
                try:
                    await self.send({
                        "t": "error", "message": f"映像が止まり続けたので、メイン画面に戻します（{_reason(e)}）",
                    })
                    await self.send({"t": "mode", "mode": "screen"})
                    self._restarts.clear()
                    await self._switch(None, None)
                except ConnectionClosed:
                    pass
                except Exception as e2:
                    if not self.failed.done():
                        self.failed.set_exception(e2)
            except Exception as e:
                if not self.failed.done():
                    self.failed.set_exception(e)

    def _current_target(self) -> tuple[int | None, tuple[int, int, int, int] | None, dict | None]:
        """今の表示を、撮り直すための (ウィンドウ, 範囲, モニター)。ウィンドウの位置や、仮想モニターの番号は、調べ直す。
        ウィンドウや仮想モニターが、なくなっていたら、本物の画面。"""
        if self.window is not None:
            info = self.backend.window_info(self.window)
            if info is not None:
                monitor, region = self._locate(info["rect"])
                if region is not None:
                    return self.window, region, monitor
            return None, None, None
        if self.monitor is not None:
            if self.monitor.get("virtual"):
                found = self._find_virtual()
            else:
                found = next((m for m in self.backend.monitors() if m["name"] == self.monitor["name"]), None)
            return (None, None, found) if found is not None else (None, None, None)
        return None, None, None

    async def _pause_video(self) -> None:
        """画面の設定を変える間、撮影を止める（変わった瞬間に、撮影が無効になって、止まるため）。"""
        await self.stop_stream()
        self._paused = True

    async def _resume_video(self) -> None:
        """止めていた撮影を、今の表示で撮り直す（切り替えのほうが先に済んでいれば、何もしない）。"""
        if not self._paused:
            return
        async with self._lock:
            if self._paused:
                await self._switch_with_fallback(*self._current_target(), "映像")

    async def stop_stream(self) -> None:
        if self._nudge is not None:
            self._nudge.cancel()
            self._nudge = None
        if self._video is not None:
            self._video.cancel()
            await asyncio.gather(self._video, return_exceptions=True)
            self._video = None
        if self._stream is not None:
            await self._stream.stop()
            self._stream = None

    async def _switch(
        self, window: int | None, region: tuple[int, int, int, int] | None, monitor: dict | None = None
    ) -> None:
        """表示する範囲を変えて、撮り直す。大きさが変わるときは、先に resize を送る。
        仮想ディスプレイを撮るときは、最初のフレームが届くまで確認し、失敗したら、モニターの情報を取り直して、やり直す。"""
        self._paused = False
        verify = monitor is not None and bool(monitor.get("virtual"))
        attempts = VIRTUAL_START_ATTEMPTS if verify else 1
        failure: BaseException | None = None
        for attempt in range(attempts):
            await self.stop_stream()
            self.window, self.region, self.monitor = window, region, monitor
            # 入力の座標は、撮っている範囲が基準。範囲がなければ、モニター全体（主モニターなら、Noneのまま）
            self.backend.set_region(region or (monitor["rect"] if monitor else None))
            old = self.size
            try:
                await self.open_stream()
            except StreamError as e:
                if not verify:
                    raise
                failure = e
            else:
                if self.size != old:
                    await self.send({"t": "resize", "w": self.size[0], "h": self.size[1]})
                self._verifying = verify
                self.start_video()
                if not verify:
                    return
                try:
                    failure = await self._wait_first_frame()
                finally:
                    self._verifying = False
                if failure is None:
                    return
            log.warning("仮想ディスプレイを撮れませんでした（%d/%d回目）: %s", attempt + 1, attempts, _reason(failure))
            await self.stop_stream()
            if attempt < attempts - 1:
                await asyncio.sleep(VIRTUAL_RETRY_SEC)
                monitor = self._refresh_virtual(monitor)  # 番号や位置が変わっていることがある
        raise StreamError(str(failure))

    async def _wait_first_frame(self) -> BaseException | None:
        """今の映像の最初のフレームが届くまで待つ。届いたら None、止まった・間に合わなかったときは、その理由。"""
        video, first = self._video, self._first_frame
        assert video is not None
        waiter = asyncio.create_task(first.wait())
        try:
            await asyncio.wait({video, waiter}, timeout=VIRTUAL_FIRST_FRAME_SEC, return_when=asyncio.FIRST_COMPLETED)
        finally:
            waiter.cancel()
        if first.is_set():
            return None
        if video.done() and not video.cancelled() and video.exception() is not None:
            return video.exception()
        return StreamError(f"映像が{VIRTUAL_FIRST_FRAME_SEC}秒たっても始まりませんでした")

    def _find_virtual(self) -> dict | None:
        for m in self.backend.monitors():
            if m.get("virtual"):
                return m
        return None

    def _refresh_virtual(self, monitor: dict | None) -> dict | None:
        return self._find_virtual() or monitor

    async def _switch_with_fallback(
        self, window: int | None, region: tuple[int, int, int, int] | None, monitor: dict | None, what: str
    ) -> None:
        """切り替える。撮れなかったときは、理由を知らせて、本物の画面に戻す（それも撮れなければ、接続を閉じる）。"""
        try:
            await self._switch(window, region, monitor)
        except StreamError as e:
            log.error("%sを映せませんでした: %s", what, e)
            await self.send({"t": "error", "message": f"{what}を映せませんでした（{_reason(e)}）。メイン画面に戻します"})
            await self.send({"t": "mode", "mode": "screen"})
            await self._switch(None, None)

    async def _switch_to_window(
        self, wid: int, region: tuple[int, int, int, int], monitor: dict | None
    ) -> None:
        await self._switch_with_fallback(wid, region, monitor, "このウィンドウ")

    # --- モニターとウィンドウの位置

    def _locate(self, rect: tuple[int, int, int, int]) -> tuple[dict | None, tuple[int, int, int, int] | None]:
        """ウィンドウの範囲が出ているモニター（主モニターなら None）と、撮る範囲を返す。
        どのモニターにも出ていないときや、小さすぎるときは、撮る範囲が None。"""
        found = monitor_of(rect, self.backend.monitors())
        if found is None:
            return None, None
        monitor = None if found["primary"] else found
        if self.settings.window_capture:
            # ウィンドウだけを撮るときは、モニターからはみ出した部分も撮れるので、切り詰めない
            x, y, w, h = rect
            w, h = w - (w % 2), h - (h % 2)
            return monitor, ((x, y, w, h) if w >= MIN_REGION and h >= MIN_REGION else None)
        return monitor, clamp_region(rect, found["rect"])

    def _where(self, rect: tuple[int, int, int, int], monitors: list[dict]) -> str:
        found = monitor_of(rect, monitors)
        if found is None:
            return "none"
        return "virtual" if found["virtual"] else "main" if found["primary"] else "other"

    async def _ensure_virtual(self, fit_w: float | None = None, fit_h: float | None = None) -> dict | None:
        """仮想ディスプレイを出して、そのモニターを返す。出せないときは、理由を知らせて None。
        fit_w、fit_h があれば、その縦横比に近い解像度にする（高さは self._vscale に合わせる）。"""
        if not self.backend.virtual_available():
            await self.send({"t": "error", "message": "仮想ディスプレイのドライバーが入っていません"})
            return None
        present = any(m["virtual"] for m in self.backend.monitors())
        if not present:
            await self.send({"t": "notice", "message": "仮想ディスプレイを起動中…"})
        if (not present or (fit_w and fit_h)) and self._stream is not None:
            await self._pause_video()  # モニターを足す・解像度を変えると、動いている撮影が止まるので、先に止める
        try:
            monitor = await asyncio.to_thread(self.backend.virtual_on)
            if fit_w and fit_h and fit_w > 0 and fit_h > 0:
                monitor = await asyncio.to_thread(self.backend.virtual_set_aspect, fit_w / fit_h, self._vscale)
        except VirtualDisplayError as e:
            log.warning("仮想ディスプレイを出せませんでした: %s", e)
            await self.send({"t": "error", "message": str(e)})
            return None
        return monitor

    # --- 制御メッセージ

    async def _viewer_gate(self, msg: dict[str, Any], t: Any) -> bool:
        """視聴の接続からのメッセージを振り分ける。True なら処理済み（通常の処理には進まない）。

        許可されたものだけ通常の処理に進める。入力は静かに捨て（高頻度なので error を返すと
        洪水になる）、状態を変える操作には error で理由を返す。"""
        if t in VIEWER_ALLOWED:
            return False
        if t == "ping":
            await self.send({"t": "pong", "n": msg.get("n")})
        elif t in VIEWER_DENIED:
            await self.send({"t": "error", "message": "視聴モードでは、この操作はできません"})
        # 入力（INPUT_TYPES、pad、pad_off）と、知らない形式は、静かに捨てる
        return True

    def release_inputs(self, *, disconnect=False):
        release_held(self.backend, self.held)
        if disconnect:
            self.stop_pad()
        else:
            self.neutral_pad()

    def context_args(self):
        return self.window, self.monitor["name"] if self.monitor else None

    async def apply_shortcut(self, msg):
        if not self.shortcuts:
            return
        app_id, wid = msg.get("app_id"), msg.get("window_id")
        chord = shortcut_chord(msg.get("mods"), msg.get("sc"))
        if (isinstance(app_id, str) and 0 < len(app_id) <= 260 and type(wid) is int and wid > 0 and chord
                and not self._changing_target and not self.held
                and self.backend.app_shortcut((app_id, wid), *self.context_args(), chord)):
            return
        await self.send_notice("ショートカットは送りませんでした。前面の対象と押したままのキーを確認してください")

    async def request_takeover(self) -> None:
        """視聴の接続が、操作を引き継ぐ。今の操作側は切られ、状態（仮想ディスプレイなど）は引き継ぐ。"""
        if self.role == "control":
            await self.send({"t": "role", "role": "control"})  # すでに操作側。その旨だけ返す
            return
        if self.on_takeover is not None:
            await self.on_takeover(self)

    async def handle(self, msg: dict[str, Any]) -> None:
        t = msg.get("t")
        if self.taken_over:
            return
        if self.role == "view" and await self._viewer_gate(msg, t):
            return
        if t == "takeover":
            await self.request_takeover()
        elif t == "list_windows":
            await self.send({"t": "windows", "list": await self._window_list()})
        elif t == "window_thumb":
            await self.window_thumbs(msg)
        elif t == "mode":
            self._changing_target = True
            try:
                await self.set_mode(msg)
            finally:
                try:
                    await self._resume_video()
                finally:
                    self._changing_target = False
                    self._context_epoch += 1  # resend after the mode reply, even for the same app
        elif t == "release_inputs":
            self.release_inputs()
        elif t == "app_shortcut":
            await self.apply_shortcut(msg)
        elif t == "list_monitors":
            monitors = await asyncio.to_thread(self.backend.monitors)
            await self.send({"t": "monitors", "list": [monitor_info(m) for m in monitors]})
        elif t == "quality":
            await self.set_quality(msg)
        elif t == "bring":
            try:
                await self.bring(msg)
            finally:
                await self._resume_video()
        elif t == "power":
            await self.power(msg)
        elif t == "local_mute":
            await self.local_mute(msg)
        elif t == "restore":
            restored = await asyncio.to_thread(self.backend.restore_brought)
            await self.send({"t": "notice", "message": f"ウィンドウを元に戻しました（{len(restored)}個）"})
        elif t == "audio":
            await self.set_audio(msg)
        elif t == "transport":
            await self.set_transport(msg)
        elif t in files.MESSAGES:
            await self.files.handle(msg)
        elif t == "pad":
            await self.handle_pad(msg)
        elif t == "pad_off":
            self.stop_pad()
        elif t == "clip_get":
            await self.clip_get()
        elif t == "clip_set":
            await self.clip_set(msg)
        elif t == "observe":
            await self.observe_ui()
        elif t == "invoke":
            await self.invoke_ui(msg)
        else:
            if t in INPUT_TYPES:
                if not self.input_counts:
                    log.info("最初の操作を受け取りました: %s", t)
                self.input_counts[t] += 1
            reply = dispatch_input(msg, self.backend, self.held)
            if reply:
                await self.send(reply)

    async def local_mute(self, msg: dict[str, Any]) -> None:
        """PC のスピーカーを、消音にする・戻す。接続が終わると、サーバーが戻す。"""
        on = msg.get("on") is True
        try:
            await asyncio.to_thread(self.backend.mute_output, on)
        except AudioMuteError as e:
            log.warning("PC のスピーカーの消音を切り替えられませんでした: %s", e)
            await self.send({"t": "error", "message": f"PC の音を消せませんでした（{e}）"})

    POWER_LABELS = {"shutdown": "シャットダウン", "restart": "再起動", "sleep": "スリープ"}

    async def power(self, msg: dict[str, Any]) -> None:
        """PC のシャットダウン、再起動、スリープ。先に、持ってきたウィンドウを戻し、仮想ディスプレイを
        無効に戻してから、電源を操作する。force が真なら、開いているアプリを強制的に閉じる。"""
        action = msg.get("action")
        if action not in self.POWER_LABELS:
            await self.send({"t": "error", "message": "この操作は使えません"})
            return
        force = msg.get("force") is True and action != "sleep"
        label = self.POWER_LABELS[action]
        log.info("PC を%sします（強制: %s）", label, force)
        await self.send({"t": "notice", "message": f"PC を{label}します"})
        await self._pause_video()
        await asyncio.to_thread(self.backend.shutdown)
        try:
            await asyncio.to_thread(self.backend.power, action, force)
        except PowerError as e:
            log.warning("電源を操作できませんでした: %s", e)
            await self.send({"t": "error", "message": f"{label}できませんでした（{e}）"})

    async def clip_get(self) -> None:
        """PCのクリップボードの文字を、iPhoneに送る。"""
        try:
            text = from_windows_newlines(await asyncio.to_thread(self.backend.clip_get))
        except ClipboardError as e:
            await self.send({"t": "error", "message": str(e)})
            return
        if len(text) > protocol.MAX_CLIP_LENGTH:
            await self.send({"t": "error", "message": f"PCのクリップボードの文字が長すぎます（{protocol.MAX_CLIP_LENGTH}文字まで）"})
            return
        await self.send({"t": "clip", "s": text})

    async def clip_set(self, msg: dict[str, Any]) -> None:
        """iPhoneから届いた文字を、PCのクリップボードに入れる。"""
        s = msg.get("s")
        if not isinstance(s, str):
            return
        if len(s) > protocol.MAX_CLIP_LENGTH:
            await self.send({"t": "error", "message": f"文字が長すぎます（{protocol.MAX_CLIP_LENGTH}文字まで）"})
            return
        try:
            await asyncio.to_thread(self.backend.clip_set, to_windows_newlines(s))
        except ClipboardError as e:
            await self.send({"t": "error", "message": str(e)})
            return
        await self.send({"t": "notice", "message": "PC のクリップボードにコピーしました"})

    async def observe_ui(self) -> None:
        """画面の部品の一覧を、文章で返す（observe への返事）。記録は、この接続に残す。"""
        try:
            snap = await asyncio.to_thread(observe.take_snapshot)
        except observe.ObserveError as e:
            await self.send({"t": "error", "message": str(e)})
            return
        self._uia_records = snap.records
        await self.send({
            "t": "observed", "text": snap.text, "count": len(snap.records),
            "bytes": len(snap.text.encode("utf-8")), "truncated": snap.truncated,
            "window": snap.title,
        })

    async def invoke_ui(self, msg: dict[str, Any]) -> None:
        """observe のタグの部品を動かす（invoke への返事）。実行前の照合は observe 側が行う。"""
        tag = msg.get("tag")
        record = (self._uia_records or {}).get(tag) if isinstance(tag, str) else None
        if record is None:
            await self.send({"t": "error", "message": "そのタグの部品がありません。先に observe で画面を見てください"})
            return

        def click_at(px: int, py: int) -> None:
            w, h = self.backend.screen_size()
            if w <= 0 or h <= 0:
                raise observe.ObserveError("画面の大きさが取れないため、クリックできません")
            self.backend.button("left", True, px / w, py / h)
            self.backend.button("left", False, px / w, py / h)

        try:
            via = await asyncio.to_thread(observe.invoke_element, record, click_at)
        except observe.ObserveError as e:
            await self.send({"t": "error", "message": str(e)})
            return
        await self.send({"t": "invoked", "tag": tag, "via": via})

    async def _window_list(self) -> list[dict]:
        monitors = await asyncio.to_thread(self.backend.monitors)
        windows = await asyncio.to_thread(self.backend.list_windows)
        return [
            {"id": w["id"], "title": w["title"], "app": w["app"], "where": self._where(w["rect"], monitors)}
            for w in windows
        ]

    async def window_thumbs(self, msg: dict[str, Any]) -> None:
        """ウィンドウの小さい絵を、頼まれた順に1つずつ送る。取れなかったものは、`none` を付けて知らせる。
        一覧は先に出せるように、1つ取れるたびに送る（映像を止めないよう、取るのは別のスレッドで行う）。"""
        ids = msg.get("ids")
        if not isinstance(ids, list):
            return
        width = _int(msg.get("w"))
        width = protocol.THUMB_DEFAULT_WIDTH if width is None else min(max(width, protocol.THUMB_MIN_WIDTH), protocol.THUMB_MAX_WIDTH)
        # 取るのに時間がかかるので、操作の受け取りを止めないよう、別の仕事として動かす。新しく頼まれたら、前のは止める
        await self.stop_thumbs()
        wanted = [wid for wid in (_int(item) for item in ids[: protocol.THUMB_MAX_IDS]) if wid is not None]
        self._thumb_task = asyncio.create_task(self._send_thumbs(wanted, width))

    async def stop_thumbs(self) -> None:
        task, self._thumb_task = self._thumb_task, None
        if task is not None and not task.done():
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    async def _send_thumbs(self, wanted: list[int], width: int) -> None:
        for wid in wanted:
            jpeg = None
            size = (0, 0)
            try:
                raw = await asyncio.to_thread(self.backend.window_thumb_raw, wid, width)
                if raw is not None:
                    jpeg = await asyncio.to_thread(files.bgra_to_jpeg, raw[0], raw[1], raw[2])
                    size = (raw[0], raw[1])
            except Exception:  # 1つ取れなくても、ほかのウィンドウは続ける
                log.exception("ウィンドウの絵を取れませんでした: %s", wid)
            if jpeg is None:
                await self.send({"t": "window_thumb", "id": wid, "none": True})
            else:
                await self.send({
                    "t": "window_thumb", "id": wid, "w": size[0], "h": size[1],
                    "jpeg": base64.b64encode(jpeg).decode("ascii"),
                })

    async def bring(self, msg: dict[str, Any]) -> None:
        """ウィンドウを、仮想モニターに持ってくる（表示は、今のまま）。切断したら、元に戻す。"""
        wid = _int(msg.get("id"))
        info = self.backend.window_info(wid) if wid is not None else None
        if info is None:
            await self.send({"t": "error", "message": "そのウィンドウは見つかりません。一覧を更新してください"})
            return
        monitor = await self._ensure_virtual()
        if monitor is None:
            return
        if not await asyncio.to_thread(self.backend.bring_window, wid, monitor["work"]):
            await self.send({"t": "error", "message": "そのウィンドウは仮想ディスプレイに移せませんでした"})
            return
        await asyncio.to_thread(self.backend.focus_window, wid)
        await self.send({"t": "brought", "id": wid, "title": info["title"]})

    async def set_quality(self, msg: dict[str, Any]) -> None:
        """接続したまま、画質を変える。省略したものは今のまま。変わったときだけ、今の表示で撮り直す。"""
        s = self.settings
        fps, height, bitrate = _num(msg.get("fps")), _num(msg.get("max_height")), _num(msg.get("bitrate"))
        new = (
            s.fps if fps is None else clamp_fps(fps),
            s.max_height if height is None else max(int(height), 0),
            s.bitrate_kbps if bitrate is None else clamp_bitrate(bitrate),
        )
        if new == (s.fps, s.max_height, s.bitrate_kbps):
            return
        s.fps, s.max_height, s.bitrate_kbps = new
        async with self._lock:
            await self._switch_with_fallback(*self._current_target(), "映像")

    async def set_mode(self, msg: dict[str, Any]) -> None:
        mode = msg.get("mode")
        if mode == "monitor":
            mid = msg.get("id")
            monitor = next((m for m in self.backend.monitors() if m["name"] == mid), None)
            if monitor is None:
                await self.send({"t": "error", "message": "そのモニターは見つかりません。一覧を更新してください"})
                return
            info = monitor_info(monitor)
            async with self._lock:
                await self.send({"t": "mode", "mode": "monitor", "id": info["id"], "name": info["name"]})
                if monitor["primary"]:
                    await self._switch(None, None)  # 主モニターは、screen と同じ
                else:
                    await self._switch_with_fallback(None, None, monitor, "このモニター")
            return
        if mode == "screen":
            async with self._lock:
                await self.send({"t": "mode", "mode": "screen"})
                await self._switch(None, None)
            return
        if mode in ("desktop", "window"):
            # 省略したときは 1.0（前の値は引き継がない）。範囲の外は収め、数でない値は 1.0
            self._vscale = clamp_scale(msg.get("vscale"))
        if mode == "desktop":
            monitor = await self._ensure_virtual(_num(msg.get("fit_w")), _num(msg.get("fit_h")))
            if monitor is None:
                return
            async with self._lock:
                await self.send({"t": "mode", "mode": "desktop"})
                await self._switch_with_fallback(None, None, monitor, "仮想画面")
            return
        if mode != "window":
            await self.send({"t": "error", "message": f"使えない表示の範囲です: {mode!r}"})
            return

        wid = _int(msg.get("id"))
        if wid is None or self.backend.window_info(wid) is None:
            await self.send({"t": "error", "message": "そのウィンドウは見つかりません。一覧を更新してください"})
            return
        fit_w, fit_h = _num(msg.get("fit_w")), _num(msg.get("fit_h"))
        # 相手のアプリが固まっていると戻ってこないことがあるので、ウィンドウの操作は、別のスレッドで呼ぶ
        if msg.get("to_virtual") is True:
            # 仮想モニターを、iPhoneの画面の縦横比にして、そこにウィンドウを移す（作業領域いっぱいに広げる）
            monitor = await self._ensure_virtual(fit_w, fit_h)
            if monitor is None:
                return
            if not await asyncio.to_thread(self.backend.bring_window, wid, monitor["work"]):
                await self.send({"t": "error", "message": "そのウィンドウは仮想ディスプレイに移せませんでした"})
                return
        elif fit_w and fit_h and fit_w > 0 and fit_h > 0:
            # ウィンドウが出ているモニターの作業領域に、大きさを合わせる
            row = self.backend.window_info(wid)
            found = monitor_of(row["rect"], self.backend.monitors()) if row else None
            if not found or not await asyncio.to_thread(self.backend.fit_and_remember, wid, fit_w, fit_h, found["work"]):
                await self.send({"t": "error", "message": "元のウィンドウ配置を保存してサイズを変更できませんでした"})
                return
        # 上に他のウィンドウが重なると映像にも映るので、前に出す
        if not await asyncio.to_thread(self.backend.focus_window, wid):
            log.warning("ウィンドウを前に出せませんでした: %s", wid)
        await asyncio.sleep(0.2)  # 元の大きさに戻すときの動きが終わるのを待つ

        info = self.backend.window_info(wid)
        monitor, region = self._locate(info["rect"]) if info else (None, None)
        if info is None or region is None:
            await self.send({"t": "error", "message": "そのウィンドウはモニターに出ていないので、映せません"})
            return
        async with self._lock:
            await self.send({"t": "mode", "mode": "window", "id": wid, "title": info["title"]})
            await self._switch_to_window(wid, region, monitor)

    def _showing_virtual(self) -> bool:
        """仮想画面か、仮想画面に移したウィンドウを映しているか。"""
        if self.monitor is not None and self.monitor.get("virtual"):
            return True
        if self.window is None:
            return False
        if self.window in self.backend.brought_windows():
            return True
        info = self.backend.window_info(self.window)
        found = monitor_of(info["rect"], self.backend.monitors()) if info else None
        return bool(found and found.get("virtual"))

    async def leave_virtual(self) -> None:
        """仮想画面（かそこのウィンドウ）を映していたら、画面全体の表示に戻し、お知らせを送る。"""
        if not self._showing_virtual():
            return
        try:
            await self.set_mode({"mode": "screen"})
            await self.send({"t": "notice", "message": "仮想ディスプレイを無効にしました"})
        except ConnectionClosed:
            pass
        except Exception:
            log.exception("画面全体の表示に戻せませんでした")

    async def watch_window(self) -> None:
        """表示しているウィンドウが動いたら撮り直す。閉じたら画面全体に戻す。"""
        pending: tuple | None = None
        while True:
            await asyncio.sleep(WINDOW_POLL_SEC)
            wid = self.window
            if wid is None:
                pending = None
                continue
            info = self.backend.window_info(wid)
            if info is None:
                async with self._lock:
                    if self.window != wid:
                        continue
                    await self.send({"t": "error", "message": "ウィンドウが閉じられたので、画面全体に戻しました"})
                    await self.send({"t": "mode", "mode": "screen"})
                    await self._switch(None, None)
                continue
            if info["minimized"]:
                continue  # 最小化している間は、前の範囲のまま
            monitor, region = self._locate(info["rect"])
            target = (monitor["name"] if monitor else None, region)
            current = (self.monitor["name"] if self.monitor else None, self.region)
            if region is None or target == current:
                pending = None
                continue
            if self.settings.window_capture and self.region is not None and region[2:] == self.region[2:]:
                # ウィンドウだけを撮っているときは、動かしただけなら撮り直さず、操作の座標だけを合わせる
                async with self._lock:
                    if self.window == wid:
                        self.region, self.monitor = region, monitor
                        self.backend.set_region(region)
                pending = None
                continue
            # 動かしている途中で何度も撮り直さないよう、同じ位置が2回続いたら撮り直す
            if target != pending:
                pending = target
                continue
            pending = None
            async with self._lock:
                if self.window == wid:
                    await self._switch_to_window(wid, region, monitor)


async def _close_quietly(ws: ServerConnection, code: int, reason: str) -> None:
    try:
        await ws.close(code, reason)
    except ConnectionClosed:
        pass


def _post_webhook(url: str, payload: dict) -> None:
    """Discord の Webhook に、1件の通知を送る（同期。呼ぶ側はスレッドで動かす）。"""
    import urllib.request
    body = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=body,
        headers={
            "Content-Type": "application/json",
            # Discord（Cloudflare）は urllib の既定 UA を 403 で弾くため、明示する。
            "User-Agent": "DuoRemote-Server (https://github.com/nexon1101-pixel/duo-remote)",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=5):
        pass


def _addr_text(ws: ServerConnection) -> str:
    addr = ws.remote_address
    return f"{addr[0]}:{addr[1]}" if addr else "不明"


# クライアントの自己申告を、通知などで見せる名前に対応付ける。
# 内部の識別子はそのままで、表示だけ分かりやすくする（agent＝ういのヘッドレスクライアント）
_CLIENT_LABELS = {"agent": "うい"}


def _client_label(name: str) -> str:
    if not name:
        return "不明"
    return _CLIENT_LABELS.get(name, name)


def make_handler(
    settings: Settings, backend, stream_factory: StreamFactory, audio_factory: AudioFactory | None = None,
    udp: UdpEndpoint | None = None,
    pad_factory: Callable[[], gamepad.VirtualPad] | None = None, pad_probe: tuple[bool, str] | None = None,
    webhook_post: Callable[[str, dict], None] | None = None,
):
    # 仮想のゲームパッドを使えるかは、起動のときに1回だけ調べる（pad_probe は調べた結果。なければここで調べる）
    if pad_factory is None:
        pad_ok, pad_reason = False, "未対応です"
    else:
        pad_ok, pad_reason = pad_probe if pad_probe is not None else gamepad.probe(pad_factory)
    if not pad_ok:
        log.info("仮想のゲームパッドは使えません: %s", pad_reason)
    active: dict[str, Session | None] = {"control": None}
    background: set[asyncio.Task] = set()
    cleanup: dict[str, asyncio.Task | None] = {"task": None}
    sessions: set[Session] = set()  # つながっている接続の全部（強制切断のため）

    # 通知の色（Discord の埋め込みの左帯）。出来事の種類を、色で見分けられるようにする
    COLOR_CONNECT_CONTROL = 0x2ECC71  # 接続（操作）: 緑
    COLOR_CONNECT_VIEW = 0x3498DB  # 接続（視聴）: 青
    COLOR_TAKEOVER = 0xE67E22  # 操作の引き継ぎ: オレンジ

    def notify(title: str, fields: list[tuple[str, str]], color: int) -> None:
        """接続などの出来事を、設定された Webhook（Discord）に知らせる。失敗しても、接続には影響させない。

        Discord の埋め込み（embed）で送る。1件がカード状に区切られ、左帯の色で
        種類が分かるので、チャンネルで通知同士の切り替わりが見分けやすい。
        """
        url = settings.notify_webhook_url.strip()
        if not url:
            return
        post = webhook_post or _post_webhook
        payload = {
            "embeds": [
                {
                    "title": title,
                    "color": color,
                    "fields": [
                        {"name": name, "value": value, "inline": False}
                        for name, value in fields
                    ],
                    "timestamp": datetime.now(timezone.utc).isoformat(),
                }
            ]
        }

        async def run() -> None:
            try:
                await asyncio.to_thread(post, url, payload)
            except Exception:
                log.warning("接続の通知を送れませんでした", exc_info=True)

        task = asyncio.create_task(run())
        background.add(task)
        task.add_done_callback(background.discard)

    async def run_cleanup() -> tuple[int, str | None]:
        """持ってきたウィンドウを元に戻し、仮想ディスプレイを無効に戻す。
        戻したウィンドウの数と、仮想ディスプレイを無効にできなかったときの理由（できたら None）を返す。"""
        log.info("後片付けをします（ウィンドウを戻し、仮想ディスプレイを無効にします）")
        restored = 0
        off_error: str | None = None
        try:
            restored = len(await asyncio.to_thread(backend.restore_brought) or [])
        except Exception:
            log.exception("ウィンドウを元に戻せませんでした")
        try:
            await asyncio.to_thread(backend.virtual_off)
        except VirtualDisplayError as e:
            log.exception("仮想ディスプレイを無効に戻せませんでした")
            off_error = str(e) or "仮想ディスプレイを無効にできませんでした"
        except Exception as e:
            log.exception("仮想ディスプレイを無効に戻せませんでした")
            off_error = f"仮想ディスプレイを無効にできませんでした（{type(e).__name__}）"
        return restored, off_error

    cleanup_lock = asyncio.Lock()

    def virtual_present() -> bool:
        return any(m.get("virtual") for m in backend.monitors())

    async def cleanup_now() -> dict[str, Any]:
        """今すぐ、ウィンドウを戻し、仮想ディスプレイを無効にする（管理画面のボタン）。サーバーは止めない。"""
        async with cleanup_lock:
            cancel_cleanup()  # 予定していた後片付けは、ここで済ませる
            try:
                was_on = bool(await asyncio.to_thread(virtual_present))
                session = active["control"]
                if session is not None:
                    await session.leave_virtual()
                restored, off_error = await run_cleanup()
            except Exception as e:
                log.exception("今すぐの後片付けに失敗しました")
                return {"ok": False, "error": f"後片付けに失敗しました（{type(e).__name__}）"}
            result: dict[str, Any] = {
                "ok": True, "restored": restored, "virtual_off": off_error is None, "was_on": was_on,
            }
            if off_error is not None:
                result["error"] = off_error
            return result

    def status_now() -> dict[str, Any]:
        try:
            return {"ok": True, "virtual_on": bool(virtual_present()), "brought": len(backend.brought_windows())}
        except Exception as e:
            log.exception("状態を調べられませんでした")
            return {"ok": False, "error": f"状態を調べられませんでした（{type(e).__name__}）"}

    def cancel_cleanup() -> None:
        task = cleanup["task"]
        cleanup["task"] = None
        if task is not None and not task.done():
            task.cancel()

    def schedule_cleanup(delay: float) -> None:
        cancel_cleanup()

        async def later() -> None:
            await asyncio.sleep(delay)
            async with cleanup_lock:
                if active["control"] is not None or cleanup["task"] is not asyncio.current_task():
                    return
                # Native restore is already starting. Rejoining can cancel the timer but cannot
                # cancel work already running in a thread; finish it BEFORE accepting new input.
                cleanup["task"] = None
                await run_cleanup()

        task = asyncio.create_task(later())
        cleanup["task"] = task
        background.add(task)
        task.add_done_callback(background.discard)

    async def reject(ws: ServerConnection, message: str) -> None:
        try:
            await ws.send(protocol.dumps({"t": "error", "message": message}))
            await ws.close(1008, message)
        except ConnectionClosed:
            pass

    async def authenticate(ws: ServerConnection) -> dict[str, Any] | None:
        try:
            raw = await asyncio.wait_for(ws.recv(), HELLO_TIMEOUT_SEC)
        except (asyncio.TimeoutError, ConnectionClosed):
            return None
        hello = protocol.loads(raw)
        if not hello or hello.get("t") != "hello":
            await reject(ws, "最初のメッセージは hello にしてください")
            return None
        if hello.get("v") != protocol.VERSION:
            await reject(ws, f"通信の版が合いません（サーバーは {protocol.VERSION}）")
            return None
        token = hello.get("token")
        if not isinstance(token, str) or not hmac.compare_digest(
            token.encode(), settings.token.encode()
        ):
            log.warning("トークンが違う接続を断りました: %s", ws.remote_address)
            await reject(ws, "トークンが違います")
            return None
        return hello

    async def receive(session: Session) -> None:
        async for raw in session.ws:
            session.last_activity = time.monotonic()
            session._idle_warned = False
            if isinstance(raw, bytes):
                # バイナリはファイルの受け渡しの中身だけ。視聴の接続からは受け付けない
                if session.role != "view":
                    await session.files.handle_binary(raw)
                continue
            msg = protocol.loads(raw)
            if msg is not None:
                await session.handle(msg)

    async def watch_ime(session: Session) -> None:
        ws = session.ws
        last: bool | None = None
        last_context = None
        while True:
            # 前面のアプリが固まっていても止まらないよう、別のスレッドで問い合わせる
            state = await asyncio.to_thread(backend.ime_state)
            if state is not None and state != last:
                last = state
                await ws.send(protocol.dumps({"t": "ime_state", "on": state}))
            if session.shortcuts and session.role == "control" and not session.taken_over and not session._changing_target:
                epoch, target = session._context_epoch, session.context_args()
                app, wid = await asyncio.to_thread(backend.foreground_context, *target)
                context = epoch, target, app, wid
                if (context != last_context and epoch == session._context_epoch and target == session.context_args()
                        and not session.taken_over and not session._changing_target):
                    # Never include a document title, full path, typed text, or foreground history.
                    await session.send({"t": "foreground_app", "app_id": app, "label": app, "window_id": wid})
                    last_context = context
            await asyncio.sleep(IME_POLL_SEC)

    # つながっている接続の数。1つ以上の間、PCがスリープしないようにする。
    # SetThreadExecutionState は、呼んだスレッドに結びつくので、必ず、イベントループのスレッド（ここ）で直接呼ぶ
    connections = {"n": 0}

    def connection_opened() -> None:
        connections["n"] += 1
        if connections["n"] == 1:
            try:
                backend.keep_awake(True)
            except Exception:
                log.exception("スリープを防げませんでした")

    def connection_closed() -> None:
        connections["n"] -= 1
        if connections["n"] == 0:
            try:
                backend.keep_awake(False)
            except Exception:
                log.exception("スリープを防ぐ設定を戻せませんでした")
            try:
                backend.mute_output(False)  # 消音にしていたスピーカーを戻す
            except Exception:
                log.exception("PC のスピーカーの消音を戻せませんでした")

    async def takeover(requester: Session, same_device: bool = False) -> None:
        """視聴の接続に、操作を引き継がせる。今の操作側は閉じ、状態は引き継ぎ先がそのまま使う。

        same_device は、同じ端末からのつなぎ直しで、前の接続と置き換えるとき。
        別端末への引き継ぎではないので、Webhook には知らせない。"""
        old = active["control"]
        if old is requester:
            return
        if old is not None:
            old.taken_over = True
            old.taken_over_same_device = same_device
            old.release_inputs(disconnect=True)  # before the new controller can press a key
        active["control"] = requester
        requester.role = "control"
        cancel_cleanup()  # 戻す予定があったら、引き継ぎ先が続きから使う
        backend.set_region(None)  # 引き継ぎ先は画面全体の表示。入力の座標も、そこに合わせる
        await requester.send({"t": "role", "role": "control", "pad": pad_ok})
        if same_device:
            log.info("同じ端末からのつなぎ直しで、前の接続と置き換えました: %s", requester.ws.remote_address)
        else:
            log.info("操作を引き継ぎました: %s", requester.ws.remote_address)
            notify(
                "DuoRemote の操作が引き継がれました",
                [
                    ("新しい操作側", _addr_text(requester.ws)),
                    ("クライアント", _client_label(requester.client_name)),
                ],
                COLOR_TAKEOVER,
            )
        if old is not None:
            await old.send_notice("同じ端末がつなぎ直しました" if same_device else "別の端末が操作を引き継ぎました")
            # 閉じるのは裏で行う（この接続の応答を待たせないため）
            task = asyncio.create_task(_close_quietly(old.ws, 1000, "同じ端末がつなぎ直しました" if same_device else "別の端末が操作を引き継ぎました"))
            background.add(task)
            task.add_done_callback(background.discard)

    async def handler(ws: ServerConnection) -> None:
        hello = await authenticate(ws)
        if hello is None:
            return
        connection_opened()
        try:
            await serve_session(ws, hello)
        finally:
            connection_closed()

    async def serve_session(ws: ServerConnection, hello: dict[str, Any]) -> None:
        wanted = hello.get("transport")
        wanted = wanted if wanted in TRANSPORTS else "tcp"
        if wanted == "udp" and udp is None:
            await reject(ws, "このサーバーでは UDP を使えません")
            return
        use_udp_offer = wanted in ("udp", "auto") and udp is not None
        fps = int(_num(hello.get("fps"), settings.fps) or settings.fps)
        max_height = int(_num(hello.get("max_height"), settings.max_height) or 0)
        bitrate = int(_num(hello.get("bitrate"), settings.bitrate_kbps) or settings.bitrate_kbps)
        per_conn = Settings(
            settings.token,
            clamp_fps(fps),
            clamp_bitrate(bitrate),
            max(max_height, 0),
            settings.window_capture,
            choose_codec(hello.get("codecs"), settings.hevc_available),
            settings.hevc_available,
            short_gop=use_udp_offer,
        )
        # 役割の決定。操作できる接続は同時に1つだけ。操作を希望しても、枠が埋まっていれば視聴になる。
        # 枠の確認から確保までは await を挟まないので、2つの接続が同時に枠を取り合うことはない
        wants_control = hello.get("role") != "view"
        is_control = wants_control and active["control"] is None
        session = Session(
            ws, per_conn, backend, stream_factory, audio_factory, udp,
            pad_factory if pad_ok else None, None if pad_ok else (pad_reason or "使えません"),
            role="control" if is_control else "view",
        )
        session.on_takeover = takeover
        session.shortcuts = hello.get("shortcuts") is True
        client_name = hello.get("client")
        session.client_name = client_name[:64] if isinstance(client_name, str) else ""
        device = hello.get("device")
        session.device_id = device[:64] if isinstance(device, str) else ""
        sessions.add(session)
        if wants_control and not is_control:
            old = active["control"]
            if old is not None and session.device_id and old.device_id == session.device_id:
                # 同じ端末からのつなぎ直し。前の接続が切れたのにサーバー側に残っている
                # （アプリが落とされた、電波が切り替わった、など）と、その端末自身が
                # 視聴に回されてしまう。別の端末の操作は奪わないが、同じ端末なら、
                # 前の接続と置き換えて、最初から操作にする
                await takeover(session, same_device=True)
                is_control = True
        demoted = wants_control and not is_control
        if is_control:
            cancel_cleanup()  # 切れていた間に、戻す予定だったものは、続きから使う
            active["control"] = session
            backend.set_region(None)
        tasks: list[asyncio.Task] = []
        try:
            if is_control:
                async with cleanup_lock:
                    pass  # wait for an expired session's already-started native restoration
            await session.open_stream()
            w, h = session.size
            welcome = {
                "t": "welcome", "v": protocol.VERSION, "w": w, "h": h, "codec": session.settings.codec, "mode": "screen",
                "virtual": bool(backend.virtual_available()), "pad": pad_ok and is_control, "role": session.role,
                "kbd": keyboard_layout(),
            }
            if session.shortcuts:
                welcome["shortcuts"] = True
            if hello.get("neutral_release") is True:
                welcome["neutral_release"] = True
            if use_udp_offer:
                session.peer = udp.new_peer()
                welcome["udp_port"] = udp.port
                welcome["udp_key"] = session.peer.key
            await ws.send(protocol.dumps(welcome))
            if demoted:
                await session.send({"t": "notice", "message": "操作中の接続があるため、視聴モードで接続しました"})
            log.info("接続しました: %s（%dx%d, %dfps、%s、クライアント: %s）", ws.remote_address, w, h, per_conn.fps, session.role, _client_label(session.client_name))
            if is_control:
                role_text = "操作"
            elif demoted:
                role_text = "視聴（操作中の接続があるため）"
            else:
                role_text = "視聴"
            notify(
                "DuoRemote に接続がありました",
                [
                    ("役割", role_text),
                    ("接続元", _addr_text(ws)),
                    ("クライアント", _client_label(session.client_name)),
                ],
                COLOR_CONNECT_CONTROL if is_control else COLOR_CONNECT_VIEW,
            )
            async def watch_idle() -> None:
                """操作の接続が、ずっと無操作だったら切る（掴んだままの接続対策）。

                視聴の接続は対象にしない（見ているだけで触らないのが普通なので）。
                切る約1分前に、クライアントへ予告を送る（何か送れば、タイマーは戻る）。
                """
                timeout = settings.control_idle_timeout_sec
                if timeout <= 0:
                    return
                interval = max(0.05, min(10.0, timeout / 6))
                while True:
                    await asyncio.sleep(interval)
                    idle = time.monotonic() - session.last_activity
                    if idle >= timeout:
                        log.info("無操作が続いたので切断します: %s（%.0f秒、クライアント: %s）", ws.remote_address, idle, _client_label(session.client_name))
                        notify(
                            "DuoRemote の接続を、無操作タイムアウトで切りました",
                            [
                                ("クライアント", _client_label(session.client_name)),
                                ("接続元", _addr_text(ws)),
                                ("無操作の時間", f"約{max(1, round(idle / 60))}分"),
                            ],
                            COLOR_TAKEOVER,
                        )
                        await session.send_notice("操作がないため、タイムアウトで切断します")
                        await ws.close(code=1000, reason="idle timeout")
                        return
                    if timeout > 120 and idle >= timeout - 60 and not session._idle_warned:
                        session._idle_warned = True
                        await session.send_notice("あと約1分、操作がなければタイムアウトで切断します")

            session.start_video()
            tasks = [
                asyncio.create_task(receive(session)),
                asyncio.create_task(watch_ime(session)),
                asyncio.create_task(session.watch_window()),
                asyncio.create_task(session.send_stats()),
            ]
            if session.role == "control":
                tasks.append(asyncio.create_task(watch_idle()))
            if session.peer is not None:
                tasks.append(asyncio.create_task(session.watch_udp()))
            done, _ = await asyncio.wait(
                [*tasks, session.failed], return_when=asyncio.FIRST_COMPLETED
            )
            for task in done:
                exc = task.exception()
                if isinstance(exc, StreamError):
                    log.error("%s", exc)
                    await reject(ws, "映像の取得が止まりました。サーバーのログを確認してください")
                elif exc and not isinstance(exc, ConnectionClosed):
                    log.exception("接続の処理でエラーが出ました", exc_info=exc)
        except StreamError as e:
            log.error("%s", e)
            await reject(ws, "映像を始められませんでした。サーバーのログを確認してください")
        finally:
            sessions.discard(session)
            # 操作の枠は、後片付け（映像の停止など）の前に空ける。後片付けに時間がかかると、
            # その間に同じ端末がつなぎ直しても、枠が埋まったままで視聴に回されてしまうため
            was_control = active["control"] is session
            if was_control:
                session.release_inputs(disconnect=True)  # release before opening the slot to a new controller
                active["control"] = None
                backend.set_region(None)
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            await session.stop_thumbs()
            await session.stop_audio()
            if session.peer is not None:
                udp.drop_peer(session.peer)
            await session.files.close()
            await session.stop_stream()
            if was_control and active["control"] is None:
                if ws.close_code == 1000:
                    # iPhone の「切断」ボタン。すぐ元に戻す
                    async with cleanup_lock:
                        if active["control"] is None:
                            await run_cleanup()
                    log.info("切断しました（受け取った操作: %s）", _input_summary(session))
                else:
                    # 通信が切れた、アプリが裏に回った、など。少し待ってから戻す
                    schedule_cleanup(RESTORE_GRACE_SEC)
                    log.info(
                        "切れました（%d秒以内につなぎ直せば、続きから使えます。受け取った操作: %s）",
                        RESTORE_GRACE_SEC, _input_summary(session),
                    )
            elif session.taken_over:
                # 別の接続が操作を引き継いだ。仮想ディスプレイなどの状態は、引き継ぎ先がそのまま使う
                if session.taken_over_same_device:
                    log.info("同じ端末のつなぎ直しに置き換わりました（受け取った操作: %s）", _input_summary(session))
                else:
                    log.info("操作を別の端末に引き継ぎました（受け取った操作: %s）", _input_summary(session))
            else:
                # 視聴の接続は PC の状態を持たないので、後片付け（仮想ディスプレイの復帰など）はしない
                log.info("視聴の接続が切れました: %s", ws.remote_address)

    async def disconnect_now() -> dict[str, Any]:
        """つながっている接続を全部切る（PC 側の強制切断）。操作側の後片付けは、各接続の終了処理が行う。"""
        targets = list(sessions)
        for s in targets:
            await s.send_notice("PC側から切断されました")
            task = asyncio.create_task(_close_quietly(s.ws, 1000, "PC側から切断されました"))
            background.add(task)
            task.add_done_callback(background.discard)
        log.info("PC側の操作で、接続を %d 件切りました", len(targets))
        return {"ok": True, "disconnected": len(targets)}

    # 管理画面から、動いているサーバーに頼むための入り口（localctl.py が使う）
    handler.cleanup_now = cleanup_now
    handler.status_now = status_now
    handler.disconnect_now = disconnect_now
    return handler
