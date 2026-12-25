"""画面の取得と動画への圧縮。

ffmpegを子プロセスとして動かし、標準出力に出るH.264かH.265（HEVC）（Annex B形式）を
フレーム単位に切り分けて取り出す。
"""
from __future__ import annotations

import asyncio
import functools
import logging
import subprocess
import sys
from collections import deque
from typing import AsyncIterator

log = logging.getLogger(__name__)

_START3 = b"\x00\x00\x01"
NAL_IDR = 5
NAL_AUD = 9
# H.265（HEVC）の NAL タイプ
HEVC_AUD = 35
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


def is_keyframe(access_unit: bytes, codec: str = "h264") -> bool:
    keys = HEVC_KEY if codec == "hevc" else (NAL_IDR,)
    return any(t in keys for _, t in iter_nals(access_unit, codec))


class AccessUnitSplitter:
    """H.264 か H.265 のバイト列を、AUD（H.264 は NALタイプ9、H.265 は35）を目印に1フレームずつに切り分ける。"""

    def __init__(self, max_buffer: int = 16 * 1024 * 1024, codec: str = "h264") -> None:
        self._buf = b""
        self._max = max_buffer
        self._codec = codec
        self._aud = HEVC_AUD if codec == "hevc" else NAL_AUD

    def feed(self, data: bytes) -> list[bytes]:
        self._buf += data
        buf = self._buf
        starts: list[int] = []
        for off, nal_type in iter_nals(buf, self._codec):
            if nal_type == self._aud:
                s = off - 3
                if s > 0 and buf[s - 1] == 0:  # 4バイトの開始コード
                    s -= 1
                starts.append(s)
        if not starts:
            if len(buf) > self._max:
                self._buf = b""
            return []
        units = [buf[a:b] for a, b in zip(starts, starts[1:])]
        self._buf = buf[starts[-1]:]
        return units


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
    qsv_mode: str = "map",
) -> list[str]:
    """画面を撮ってH.264にするffmpegのコマンドを作る。
    short_gop が True なら、キーフレームの間隔を短くする（約0.5秒。UDP で送るとき。docs/protocol.md の「UDP での映像と音」）。
    regionは撮る範囲（モニターの左上からの x, y, 幅, 高さ。画素）。Noneなら画面全体。
    windowを渡すと、画面を切り抜くのではなく、そのウィンドウだけを撮る（Windows Graphics Capture。
    ほかのウィンドウが上に重なっても映らない）。このとき output_idx と region は使わない。
    codecが "hevc" なら H.265 にする（NVENC のときだけ。同じ画質で、通信量が H.264 の半分くらい）。
    encoder が "h264_qsv" なら、Intel の内蔵 GPU（Quick Sync）で圧縮する。撮った画面の渡し方は qsv_mode で選ぶ
    （QSV_MODES を参照。どれが動くかは PC によるので、choose_qsv_mode で、実際に撮って確かめてから選ぶ）。"""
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
    pre: list[str] = []  # 入力の前に置く、GPU の準備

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
    elif encoder == "h264_qsv":
        h = max_height - (max_height % 2)
        if qsv_mode == "map":
            # GPU の中だけで済ませる。D3D11 のまま NV12 にしてから（scale_d3d11。ffmpeg 8.0 以降）、Quick Sync に渡す。
            # BGRA のまま渡すと、Quick Sync 側で画面の形を作れずに止まる PC があった（ui-pc。80070057）
            d3d = "format=nv12" + (f":width=-2:height={h}" if scale else "")
            graph = f"{grab},scale_d3d11={d3d},hwmap=derive_device=qsv,format=qsv"
        elif qsv_mode == "upload":
            # CPU に一度下ろして、Quick Sync に上げ直す。色の形と大きさは、GPU（vpp_qsv）で変える
            pre = ["-init_hw_device", "qsv=qs", "-filter_hw_device", "qs"]
            vpp = "format=nv12" + (f":w=trunc(iw*{h}/ih/2)*2:h={h}" if scale else "")
            graph = f"{grab},hwdownload,format=bgra,hwupload=extra_hw_frames=8,vpp_qsv={vpp}"
        else:
            # いちばん確かな形。CPU に下ろして NV12 にし、圧縮だけを Quick Sync でする
            graph = f"{grab},hwdownload,format=bgra"
            if scale:
                graph += f",scale=-2:{h}:flags=fast_bilinear"
            graph += ",format=nv12"
        enc = [
            "-c:v", "h264_qsv", "-preset", "veryfast",
            # 溜めずに1フレームずつ出す（初期値は4フレーム先まで並べて処理する）
            "-async_depth", "1", "-look_ahead", "0",
            # 平均と上限を同じにすると、CBR になる
            "-b:v", f"{bitrate_kbps}k", "-maxrate", f"{bitrate_kbps}k",
            "-bf", "0", "-g", str(gop), "-forced_idr", "1", "-aud", "1",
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
        *pre, "-f", "lavfi", "-i", graph,
        *enc,
        *keyframes,
        "-bsf:v", "dump_extra=freq=keyframe",
        "-f", "hevc" if hevc else "h264", "pipe:1",
    ]


# auto のときに試す順。前ほど速い（NVIDIA の NVENC、Intel の Quick Sync、CPU）
ENCODER_ORDER = ("h264_nvenc", "h264_qsv")

# Quick Sync に撮った画面を渡す方法。前ほど CPU を使わない。どれが動くかは、PC と ffmpeg の版による
# map: GPU の中だけ（scale_d3d11 で NV12 にして、Quick Sync に渡す。ffmpeg 8.0 以降）
# upload: CPU に下ろして、Quick Sync に上げ直す（色の形は GPU で変える）
# sw: CPU に下ろして、CPU で NV12 にする（圧縮だけ Quick Sync）
QSV_MODES = ("map", "upload", "sw")


def _run_probe(cmd: list[str], what: str, timeout: float) -> bool:
    try:
        r = subprocess.run(
            cmd, capture_output=True, text=True, timeout=timeout,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if sys.platform == "win32" else 0,
        )
    except (OSError, subprocess.SubprocessError) as e:
        log.info("%s は使えません: %s", what, e)
        return False
    if r.returncode != 0:
        tail = (r.stderr.strip().splitlines() or [""])[-1]
        log.info("%s は使えません: %s", what, tail)
    return r.returncode == 0


def probe_encoder(encoder: str, ffmpeg: str = "ffmpeg") -> bool:
    """その圧縮が、この PC で動くかを、小さな映像を数枚圧縮して確かめる。
    ffmpeg の一覧（-encoders）に名前があっても、GPU がなければ動かない（配布されている ffmpeg には、
    NVENC も Quick Sync も入っている）。"""
    cmd = [
        ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin",
        "-f", "lavfi", "-i", "color=c=black:s=320x240:r=30",
        "-frames:v", "3", "-pix_fmt", "nv12", "-c:v", encoder, "-f", "null", "-",
    ]
    return _run_probe(cmd, encoder, 20)


def probe_capture_cmd(encoder: str, ffmpeg: str = "ffmpeg", qsv_mode: str = "map") -> list[str]:
    """本物の撮影（主モニターの ddagrab）から、サーバーと同じ組み立てで数枚圧縮して捨てるコマンド。"""
    cmd = build_ffmpeg_cmd(ffmpeg=ffmpeg, fps=30, encoder=encoder, qsv_mode=qsv_mode)
    cmd = cmd[:cmd.index("-bsf:v")]  # 書き出しの代わりに、数枚で捨てる
    cmd[cmd.index("-loglevel") + 1] = "error"
    return cmd + ["-frames:v", "5", "-f", "null", "-"]


@functools.lru_cache(maxsize=None)
def choose_qsv_mode(ffmpeg: str = "ffmpeg") -> str | None:
    """Quick Sync に画面を渡す方法を、QSV_MODES の順に、本物の撮影で試し、最初に動いたものを返す。
    小さな映像の確認（probe_encoder）が通っても、撮った画面を渡す所で止まる PC があるため。
    どれも動かなければ None。"""
    for mode in QSV_MODES:
        if _run_probe(probe_capture_cmd("h264_qsv", ffmpeg, mode), f"h264_qsv（{mode}）", 20):
            log.info("Quick Sync には %s の方法で画面を渡します", mode)
            return mode
    return None


def detect_encoder(ffmpeg: str = "ffmpeg") -> str:
    """使える圧縮を選ぶ。NVENC、Quick Sync の順に試して、どちらも動かなければlibx264にする。
    Quick Sync は、本物の撮影から圧縮できる方法が見つかったときだけ選ぶ。"""
    try:
        out = subprocess.run(
            [ffmpeg, "-hide_banner", "-encoders"],
            capture_output=True, text=True, timeout=15,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return "libx264"
    for encoder in ENCODER_ORDER:
        if encoder not in out or not probe_encoder(encoder, ffmpeg):
            continue
        if encoder == "h264_qsv" and choose_qsv_mode(ffmpeg) is None:
            continue
        return encoder
    return "libx264"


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
        splitter = AccessUnitSplitter(codec=self._codec)
        while True:
            chunk = await self._proc.stdout.read(65536)
            if not chunk:
                break
            for unit in splitter.feed(chunk):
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


class EncoderState:
    """今使っている圧縮。GPU の圧縮で映像が出なかったら、give_up_hardware で、以後は libx264 にする。"""

    def __init__(self, encoder: str, qsv_mode: str | None = None) -> None:
        self.encoder = encoder
        self.qsv_mode = qsv_mode
        self.fell_back_reason: str | None = None

    def give_up_hardware(self, reason: str) -> None:
        log.warning("%s で映像が出ないので、libx264（CPU）で圧縮します: %s", self.encoder, reason)
        self._saved = (self.encoder, self.qsv_mode)
        self.fell_back_reason = reason
        self.encoder = "libx264"
        self.qsv_mode = None

    def restore_hardware(self) -> None:
        """libx264 でも撮れなかった。止まった理由は圧縮ではない（画面のロック、UAC の画面など）ので、元に戻す。"""
        saved = getattr(self, "_saved", None)
        if saved is not None:
            log.warning("libx264 でも撮れないので、圧縮のせいではありません。%s に戻します", saved[0])
            self.encoder, self.qsv_mode = saved
            self.fell_back_reason = None
            self._saved = None


# GPU の圧縮で撮り始めてから、最初の1枚を待つ時間（秒）。過ぎたら libx264 に替える。
# 仮想ディスプレイの確認（server.py の VIRTUAL_FIRST_FRAME_SEC、8秒）より短くして、その間に替え終える
HW_FIRST_FRAME_SEC = 4.0


class FallbackStream:
    """GPU の圧縮で撮り始め、最初の1枚が届く前に ffmpeg が止まるか、first_frame_sec 秒たっても届かなければ、
    libx264 の撮影に替えて続ける。替えたことは state に残すので、次からの撮影は、初めから libx264 になる。
    libx264 でも1枚も撮れなければ、圧縮のせいではない（画面のロックなど）ので、state を戻して、止まったことを伝える。
    first_frame_sec が None なら、時間では替えない（ウィンドウだけを撮るときは、中身が変わるまで1枚も来ないため）。"""

    def __init__(
        self,
        primary: "FfmpegStream",
        make_fallback,
        state: EncoderState,
        first_frame_sec: float | None = HW_FIRST_FRAME_SEC,
    ) -> None:
        self._current = primary
        self._make_fallback = make_fallback
        self._state = state
        self._first_frame_sec = first_frame_sec
        self._fell_back = False

    async def start(self) -> None:
        await self._current.start()

    async def frames(self) -> AsyncIterator[tuple[bool, bytes]]:
        got_any = False
        frames = self._current.frames().__aiter__()
        while True:
            try:
                if got_any or self._fell_back or self._first_frame_sec is None:
                    item = await frames.__anext__()
                else:
                    item = await asyncio.wait_for(frames.__anext__(), self._first_frame_sec)
            except StopAsyncIteration:
                return
            except (StreamError, asyncio.TimeoutError) as e:
                if got_any:
                    raise
                if self._fell_back:
                    # libx264 でも1枚も撮れなかった。GPU の圧縮のせいではないので、次からは GPU に戻す
                    self._state.restore_hardware()
                    raise
                if isinstance(e, StreamError):
                    lines = [line for line in str(e).splitlines() if line.strip()]
                    reason = lines[-1] if lines else "ffmpeg が止まりました"
                else:
                    reason = f"{self._first_frame_sec:g}秒たっても映像が届きません"
                await self._current.stop()
                self._state.give_up_hardware(reason)
                self._fell_back = True
                self._current = self._make_fallback()
                await self._current.start()
                frames = self._current.frames().__aiter__()
                continue
            got_any = True
            yield item

    async def stop(self) -> None:
        await self._current.stop()
