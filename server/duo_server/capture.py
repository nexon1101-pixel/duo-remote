"""画面の取得と動画への圧縮。

ffmpegを子プロセスとして動かし、H.264かH.265（HEVC）（Annex B形式）のフレームを取り出す。
ffmpeg には、フレームを NUT の入れ物（-f nut）に入れて標準出力に出させる。
NUT は、各フレームの大きさを先に書くので、1フレームが届いた時点で切り出せる。
"""
from __future__ import annotations

import asyncio
import logging
import subprocess
import sys
from collections import deque
from typing import AsyncIterator

log = logging.getLogger(__name__)

_START3 = b"\x00\x00\x01"
NAL_IDR = 5
# H.265（HEVC）の NAL タイプ
HEVC_KEY = (19, 20, 21)  # IDR_W_RADL、IDR_N_LP、CRA
HEVC_PARAMETER_SETS = (32, 33, 34)  # VPS、SPS、PPS

CODECS = ("h264", "hevc")


def iter_nals(data: bytes, codec: str = "h264"):
    """(NALヘッダーの位置, NALタイプ) を順に返す。HEVC のタイプは、ヘッダーの1バイト目の 1〜6 ビット目。"""
    hevc = codec == "hevc"
    i = 0
    while True:
        j = data.find(_START3, i)
        if j == -1 or j + 3 >= len(data):
            return
        header = data[j + 3]
        yield j + 3, (header >> 1) & 0x3F if hevc else header & 0x1F
        i = j + 3


def _nal_start(data: bytes, header_pos: int) -> int:
    """NAL ヘッダーの位置から、その開始コード（3バイトか4バイト）の先頭の位置を返す。"""
    s = header_pos - 3
    return s - 1 if s > 0 and data[s - 1] == 0 else s


def aud_first(access_unit: bytes, codec: str = "h264") -> bytes:
    """AUD（H.264 は NALタイプ9、H.265 は35）を先頭に移す。
    ffmpeg の dump_extra は、キーフレームの前に SPS と PPS を足すので、AUD が先頭でなくなる。
    取り決め（docs/protocol.md）では、各フレームの先頭は AUD なので、並べ直す。"""
    aud = 35 if codec == "hevc" else 9
    nals = list(iter_nals(access_unit, codec))
    if not nals or nals[0][1] == aud:
        return access_unit
    for k, (pos, nal_type) in enumerate(nals):
        if nal_type == aud:
            a = _nal_start(access_unit, pos)
            b = _nal_start(access_unit, nals[k + 1][0]) if k + 1 < len(nals) else len(access_unit)
            return access_unit[a:b] + access_unit[:a] + access_unit[b:]
    return access_unit


def is_keyframe(access_unit: bytes, codec: str = "h264") -> bool:
    keys = HEVC_KEY if codec == "hevc" else (NAL_IDR,)
    return any(t in keys for _, t in iter_nals(access_unit, codec))


class NutError(ValueError):
    """NUT として読めないデータ。"""


class _NeedMore(Exception):
    """まだ全部届いていない。続きが来てから読み直す。"""


# NUT の取り決め（ffmpeg の libavformat/nut.h と同じ値）
NUT_ID = b"nut/multimedia container\x00"
NUT_MAIN = 0x4E4D7A561F5F04AD
NUT_FLAG_CODED_PTS = 8
NUT_FLAG_STREAM_ID = 16
NUT_FLAG_SIZE_MSB = 32
NUT_FLAG_CHECKSUM = 64
NUT_FLAG_RESERVED = 128
NUT_FLAG_SM_DATA = 256
NUT_FLAG_HEADER_IDX = 1024
NUT_FLAG_MATCH_TIME = 2048
NUT_FLAG_CODED = 4096
NUT_FLAG_INVALID = 8192


class _Cursor:
    """バイト列を前から読む。足りなくなったら _NeedMore を投げる。"""

    def __init__(self, buf, pos: int = 0, end: int | None = None) -> None:
        self.buf = buf
        self.pos = pos
        self.end = len(buf) if end is None else end

    def byte(self) -> int:
        if self.pos >= self.end:
            raise _NeedMore
        b = self.buf[self.pos]
        self.pos += 1
        return b

    def take(self, n: int) -> bytes:
        if self.pos + n > self.end:
            raise _NeedMore
        data = bytes(self.buf[self.pos:self.pos + n])
        self.pos += n
        return data

    def v(self) -> int:
        """NUT の可変長の整数（7ビットずつ、上の桁から。最上位ビットが1なら続く）。"""
        value = 0
        for _ in range(10):
            b = self.byte()
            value = (value << 7) | (b & 0x7F)
            if not b & 0x80:
                return value
        raise NutError("整数が長すぎます")

    def s(self) -> int:
        """符号付きの整数。"""
        value = self.v() + 1
        return -(value >> 1) if value & 1 else value >> 1


class NutReader:
    """ffmpeg が出す NUT から、映像のパケット（1つが1フレーム）を順に取り出す。

    生の H.264 のままだと、フレームの終わりは次のフレームの先頭（AUD）が届くまで分からず、
    1フレーム分（60fps で約17ミリ秒）遅れる。ウィンドウだけを撮るときは、画面が変わらないと
    次のフレームが来ないので、最後の1枚がもっと長く止まる。NUT は大きさを先に書くので、
    そのフレームが届いた時点で返せる。

    読むのは ffmpeg の NUT の書き方に要る範囲だけ（版3。横の情報（FLAG_SM_DATA）は使わない）。
    メインヘッダーで、フレームの書き方の表と、省いた先頭のバイト（elision header）を覚える。
    """

    def __init__(self, max_buffer: int = 16 * 1024 * 1024) -> None:
        self._buf = bytearray()
        self._max = max_buffer
        self._started = False
        self._codes: list[tuple[int, int, int, int, int, int]] | None = None
        self._headers: list[bytes] = [b""]

    def feed(self, data: bytes) -> list[bytes]:
        self._buf += data
        out: list[bytes] = []
        pos = 0
        while True:
            cur = _Cursor(self._buf, pos)
            try:
                packet = self._next(cur)
            except _NeedMore:
                break
            pos = cur.pos
            if packet is not None:
                out.append(packet)
        if pos:
            del self._buf[:pos]
        if len(self._buf) > self._max:
            raise NutError("フレームが大きすぎるか、NUT として読めません")
        return out

    def _next(self, cur: _Cursor) -> bytes | None:
        if not self._started:
            if cur.take(len(NUT_ID)) != NUT_ID:
                raise NutError("NUT の始まりではありません")
            self._started = True
            return None
        if cur.pos >= cur.end:
            raise _NeedMore
        if cur.buf[cur.pos] == ord("N"):
            # 開始コードで始まるヘッダー（メイン、ストリーム、同期点、索引、情報）
            code = int.from_bytes(cur.take(8), "big")
            size = cur.v()
            if size > 4096:
                cur.take(4)  # ヘッダーのチェックサム
            body = cur.take(size)  # 最後の4バイトは、中身のチェックサム
            if code == NUT_MAIN:
                self._read_main(body[:-4])
            return None
        return self._frame(cur)

    def _read_main(self, body: bytes) -> None:
        c = _Cursor(body)
        try:
            version = c.v()
            if version > 3:
                c.v()  # 小さい版の番号
            c.v()  # ストリームの数
            c.v()  # 同期点の間隔
            for _ in range(c.v()):  # 時間の単位
                c.v()
                c.v()
            codes: list[tuple[int, int, int, int, int, int]] = []
            pts, mul, stream, head = 0, 1, 0, 0
            while len(codes) < 256:
                flags = c.v()
                fields = c.v()
                if fields > 0:
                    pts = c.s()
                if fields > 1:
                    mul = c.v()
                if fields > 2:
                    stream = c.v()
                size = c.v() if fields > 3 else 0
                res = c.v() if fields > 4 else 0
                count = c.v() if fields > 5 else mul - size
                if fields > 6:
                    c.s()
                if fields > 7:
                    head = c.v()
                for _ in range(8, fields):
                    c.v()
                if count <= 0:
                    raise NutError("フレームの書き方の表が読めません")
                j = 0
                while j < count and len(codes) < 256:
                    if len(codes) == ord("N"):
                        codes.append((NUT_FLAG_INVALID, 0, 0, 0, 0, 0))
                        continue
                    codes.append((flags, stream, mul, size + j, res, head))
                    j += 1
            headers = [b""]
            if c.end - c.pos > 0:
                for _ in range(c.v()):
                    headers.append(c.take(c.v()))
        except _NeedMore:
            raise NutError("メインヘッダーが短すぎます") from None
        self._codes = codes
        self._headers = headers

    def _frame(self, cur: _Cursor) -> bytes | None:
        if self._codes is None:
            raise NutError("メインヘッダーの前にフレームがあります")
        flags, stream, mul, size, res, head = self._codes[cur.byte()]
        if flags & NUT_FLAG_INVALID:
            raise NutError("使えないフレームの番号です")
        if flags & NUT_FLAG_CODED:
            flags ^= cur.v()
        if flags & NUT_FLAG_SM_DATA:
            raise NutError("横の情報の付いたフレームには対応していません")
        if flags & NUT_FLAG_STREAM_ID:
            stream = cur.v()
        if flags & NUT_FLAG_CODED_PTS:
            cur.v()
        if flags & NUT_FLAG_SIZE_MSB:
            size += mul * cur.v()
        if flags & NUT_FLAG_MATCH_TIME:
            cur.s()
        if flags & NUT_FLAG_HEADER_IDX:
            head = cur.v()
        if flags & NUT_FLAG_RESERVED:
            res = cur.v()
        for _ in range(res):
            cur.v()
        if head >= len(self._headers):
            raise NutError("省いた先頭の番号が範囲の外です")
        if size > 4096:
            head = 0
        prefix = self._headers[head]
        size -= len(prefix)
        if size < 0:
            raise NutError("フレームの大きさが読めません")
        if flags & NUT_FLAG_CHECKSUM:
            cur.take(4)
        data = cur.take(size)
        if stream != 0:
            return None  # 映像は1本だけ。ほかは使わない
        return prefix + data


def capture_target(
    monitor: dict | None, region: tuple[int, int, int, int] | None, default_output: int = 0
) -> tuple[int, tuple[int, int, int, int] | None]:
    """ddagrab に渡す (モニターの番号, 撮る範囲) を決める。
    monitor が None なら主モニター（番号は default_output）。それ以外は、調べた DXGI の番号を使う。
    region は、デスクトップ上の位置。ddagrab の範囲は、そのモニターの左上が基準なので、引いて直す。"""
    if monitor is not None and monitor.get("output") is not None:
        output_idx, (ox, oy) = monitor["output"], monitor["rect"][:2]
    else:
        output_idx, (ox, oy) = default_output, (0, 0)
    if region is None:
        return output_idx, None
    return output_idx, (region[0] - ox, region[1] - oy, region[2], region[3])


def output_size(src_w: int, src_h: int, max_height: int) -> tuple[int, int]:
    """送る映像の大きさ。max_heightが0なら元の大きさのまま（偶数にそろえる）。"""
    if max_height and src_h > max_height:
        h = max_height - (max_height % 2)
        w = round(src_w * h / src_h)
    else:
        w, h = src_w, src_h
    return w - (w % 2), h - (h % 2)


def build_ffmpeg_cmd(
    *,
    ffmpeg: str = "ffmpeg",
    fps: int = 60,
    bitrate_kbps: int = 8000,
    encoder: str = "h264_nvenc",
    output_idx: int = 0,
    max_height: int = 0,
    src_height: int = 0,
    region: tuple[int, int, int, int] | None = None,
    window: int | None = None,
    codec: str = "h264",
    short_gop: bool = False,
) -> list[str]:
    """画面を撮ってH.264にするffmpegのコマンドを作る。
    short_gop が True なら、キーフレームの間隔を短くする（約0.5秒。UDP で送るとき。docs/protocol.md の「UDP での映像と音」）。
    regionは撮る範囲（モニターの左上からの x, y, 幅, 高さ。画素）。Noneなら画面全体。
    windowを渡すと、画面を切り抜くのではなく、そのウィンドウだけを撮る（Windows Graphics Capture。
    ほかのウィンドウが上に重なっても映らない）。このとき output_idx と region は使わない。
    codecが "hevc" なら H.265 にする（NVENC のときだけ。同じ画質で、通信量が H.264 の半分くらい）。"""
    hevc = codec == "hevc" and encoder == "h264_nvenc"
    gop = max(fps // 2, 1) if short_gop else max(fps * 2, 1)
    gop_sec = "0.5" if short_gop else "2"
    if window is not None:
        # width=-2、height=-2: 幅と高さを偶数に切り下げる（圧縮に偶数が要る）
        grab = f"gfxcapture=hwnd={window}:max_framerate={fps}:capture_cursor=1:width=-2:height=-2"
    else:
        grab = f"ddagrab=output_idx={output_idx}:framerate={fps}:draw_mouse=1"
        if region is not None:
            x, y, w, h = region
            grab += f":offset_x={x}:offset_y={y}:video_size={w}x{h}"
    scale = bool(max_height and src_height and src_height > max_height)

    # ウィンドウだけを撮るときは、中身が変わったときにしか映像が来ない（ffmpeg 8.1）。
    # 枚数でキーフレームを入れると、止まったウィンドウでは何分も来ないので、時間で入れる（前から2秒たった次の1枚）
    keyframes = ["-force_key_frames", f"expr:gte(t,n_forced*{gop_sec})"] if window is not None else []

    if encoder == "h264_nvenc":
        # 拡大縮小がなければ、GPUのまま圧縮に渡す
        graph = grab
        if scale:
            h = max_height - (max_height % 2)
            graph += f",hwdownload,format=bgra,scale=-2:{h}:flags=fast_bilinear,format=nv12"
        enc = [
            "-c:v", "hevc_nvenc" if hevc else "h264_nvenc", "-preset", "p1", "-tune", "ll",
            # フレームを溜めずに、すぐ出す
            "-delay", "0", "-zerolatency", "1",
            "-rc", "cbr", "-b:v", f"{bitrate_kbps}k",
            "-bf", "0", "-g", str(gop), "-forced-idr", "1", "-aud", "1",
        ]
    else:
        graph = f"{grab},hwdownload,format=bgra"
        if scale:
            h = max_height - (max_height % 2)
            graph += f",scale=-2:{h}:flags=fast_bilinear"
        graph += ",format=yuv420p"
        enc = [
            "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency",
            "-b:v", f"{bitrate_kbps}k", "-bf", "0", "-g", str(gop),
            "-x264-params", "aud=1:repeat-headers=1",
        ]

    return [
        ffmpeg, "-hide_banner", "-loglevel", "warning", "-nostdin",
        "-f", "lavfi", "-i", graph,
        *enc,
        *keyframes,
        "-bsf:v", "dump_extra=freq=keyframe",
        # NUT に入れて、1フレームずつすぐ書き出す（NutReader を参照）。
        # 索引は使わないので、溜めないようにする
        "-f", "nut", "-write_index", "0", "-flush_packets", "1", "pipe:1",
    ]


def detect_encoder(ffmpeg: str = "ffmpeg") -> str:
    """ffmpegがNVENCを使えるか調べる。使えなければlibx264にする。"""
    try:
        out = subprocess.run(
            [ffmpeg, "-hide_banner", "-encoders"],
            capture_output=True, text=True, timeout=15,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return "libx264"
    return "h264_nvenc" if "h264_nvenc" in out else "libx264"


def detect_hevc(ffmpeg: str = "ffmpeg") -> bool:
    """ffmpeg に、NVENC の H.265（hevc_nvenc）があるか調べる。CPU の H.265（libx265）は、その場で圧縮するには重いので使わない。"""
    try:
        out = subprocess.run(
            [ffmpeg, "-hide_banner", "-encoders"],
            capture_output=True, text=True, timeout=15,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return False
    return "hevc_nvenc" in out


def detect_window_capture(ffmpeg: str = "ffmpeg") -> bool:
    """ffmpeg に、ウィンドウだけを撮る gfxcapture（Windows Graphics Capture。ffmpeg 8.1 以降）があるか調べる。"""
    try:
        out = subprocess.run(
            [ffmpeg, "-hide_banner", "-filters"],
            capture_output=True, text=True, timeout=15,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return False
    return any(line.split()[1:2] == ["gfxcapture"] for line in out.splitlines())


class StreamError(RuntimeError):
    pass


class FfmpegStream:
    """ffmpegを動かし、フレームを (キーフレームか, データ) の形で順に返す。"""

    def __init__(self, cmd: list[str], codec: str = "h264") -> None:
        self._cmd = cmd
        self._codec = codec
        self._proc: asyncio.subprocess.Process | None = None
        self._stderr_tail: deque[str] = deque(maxlen=20)
        self._stderr_task: asyncio.Task | None = None

    async def start(self) -> None:
        log.info("ffmpeg を起動します: %s", " ".join(self._cmd))
        try:
            self._proc = await asyncio.create_subprocess_exec(
                *self._cmd,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if sys.platform == "win32" else 0,
            )
        except OSError as e:
            raise StreamError(
                f"ffmpeg を起動できません（{e}）。ffmpegを入れて、PATHに通すか --ffmpeg でパスを指定してください"
            ) from e
        self._stderr_task = asyncio.create_task(self._drain_stderr())

    async def _drain_stderr(self) -> None:
        assert self._proc and self._proc.stderr
        while True:
            line = await self._proc.stderr.readline()
            if not line:
                return
            text = line.decode(errors="replace").rstrip()
            self._stderr_tail.append(text)
            log.warning("ffmpeg: %s", text)

    async def frames(self) -> AsyncIterator[tuple[bool, bytes]]:
        assert self._proc and self._proc.stdout
        reader = NutReader()
        while True:
            chunk = await self._proc.stdout.read(65536)
            if not chunk:
                break
            try:
                units = reader.feed(chunk)
            except NutError as e:
                raise StreamError(f"ffmpeg の出力が読めません（{e}）") from e
            for unit in units:
                unit = aud_first(unit, self._codec)
                yield is_keyframe(unit, self._codec), unit
        code = await self._proc.wait()
        tail = "\n".join(self._stderr_tail)
        raise StreamError(f"ffmpeg が終了しました（コード {code}）\n{tail}")

    async def stop(self) -> None:
        proc = self._proc
        if proc and proc.returncode is None:
            proc.terminate()
            try:
                await asyncio.wait_for(proc.wait(), 3)
            except asyncio.TimeoutError:
                proc.kill()
                await proc.wait()
        if self._stderr_task:
            self._stderr_task.cancel()
