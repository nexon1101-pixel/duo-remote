import subprocess

import pytest

from duo_server.capture import (
    NutError,
    NutReader,
    aud_first,
    build_ffmpeg_cmd,
    capture_target,
    is_keyframe,
    output_size,
)

AUD = b"\x00\x00\x00\x01\x09\xf0"
IDR = b"\x00\x00\x00\x01\x65" + b"\x11" * 20
SPS_PPS = b"\x00\x00\x00\x01\x67\x42\x00\x1f" + b"\x00\x00\x00\x01\x68\xce\x3c\x80"
P = b"\x00\x00\x01\x41" + b"\x22" * 15  # 3バイトの開始コード

AU_KEY = AUD + SPS_PPS + IDR
AU_P = AUD + P


def test_is_keyframe():
    assert is_keyframe(AU_KEY)
    assert not is_keyframe(AU_P)


def test_aud_first():
    # dump_extra は、キーフレームの前に SPS と PPS を足す。AUD を先頭に戻す
    assert aud_first(SPS_PPS + AUD + IDR) == AUD + SPS_PPS + IDR
    assert aud_first(AU_KEY) == AU_KEY
    assert aud_first(AU_P) == AU_P
    assert aud_first(P) == P  # AUD がなければ、そのまま


def test_nut_reader_rejects_other_data():
    with pytest.raises(NutError):
        NutReader().feed(b"\x00\x00\x00\x01\x09\xf0" * 10)


def test_output_size():
    assert output_size(1920, 1080, 0) == (1920, 1080)
    assert output_size(2560, 1440, 720) == (1280, 720)
    assert output_size(1920, 1080, 1440) == (1920, 1080)  # 拡大はしない
    assert output_size(1921, 1081, 0) == (1920, 1080)  # 偶数にそろえる


def test_ffmpeg_cmd_nvenc_no_scale_stays_on_gpu():
    cmd = build_ffmpeg_cmd(encoder="h264_nvenc", fps=60, src_height=1080)
    graph = cmd[cmd.index("-i") + 1]
    assert "ddagrab" in graph and "hwdownload" not in graph
    assert "h264_nvenc" in cmd and "-aud" in cmd
    assert cmd[cmd.index("-zerolatency") + 1] == "1" and cmd[cmd.index("-delay") + 1] == "0"


def test_ffmpeg_cmd_output_idx():
    cmd = build_ffmpeg_cmd(encoder="h264_nvenc", output_idx=1)
    assert "ddagrab=output_idx=1:" in cmd[cmd.index("-i") + 1]


def test_ffmpeg_cmd_qsv_stays_on_gpu():
    cmd = build_ffmpeg_cmd(encoder="h264_qsv", fps=60, src_height=1080)
    graph = cmd[cmd.index("-i") + 1]
    # 初期値（map）は、CPU に下ろさず、D3D11 のまま NV12 にしてから Quick Sync に渡す
    assert graph.startswith("ddagrab=") and "hwdownload" not in graph
    assert graph.endswith(",scale_d3d11=format=nv12,hwmap=derive_device=qsv,format=qsv")
    assert "-init_hw_device" not in cmd
    assert cmd[cmd.index("-c:v") + 1] == "h264_qsv"
    assert cmd[cmd.index("-async_depth") + 1] == "1" and cmd[cmd.index("-bf") + 1] == "0"
    assert cmd[cmd.index("-b:v") + 1] == cmd[cmd.index("-maxrate") + 1] == "8000k"  # CBR
    assert cmd[cmd.index("-aud") + 1] == "1" and cmd[cmd.index("-forced_idr") + 1] == "1"
    assert cmd[cmd.index("-g") + 1] == "120"


def test_ffmpeg_cmd_qsv_modes_and_scale():
    graph = lambda c: c[c.index("-i") + 1]  # noqa: E731
    cmd = build_ffmpeg_cmd(encoder="h264_qsv", max_height=721, src_height=1440)
    assert graph(cmd).endswith(",scale_d3d11=format=nv12:width=-2:height=720,hwmap=derive_device=qsv,format=qsv")
    # upload: CPU に下ろして、Quick Sync に上げ直す。GPU の準備を、入力の前に置く
    cmd = build_ffmpeg_cmd(encoder="h264_qsv", qsv_mode="upload", max_height=721, src_height=1440)
    assert cmd.index("-init_hw_device") < cmd.index("-i")
    assert cmd[cmd.index("-init_hw_device") + 1] == "qsv=qs" and cmd[cmd.index("-filter_hw_device") + 1] == "qs"
    assert graph(cmd).endswith(
        ",hwdownload,format=bgra,hwupload=extra_hw_frames=8,vpp_qsv=format=nv12:w=trunc(iw*720/ih/2)*2:h=720"
    )
    # sw: CPU で NV12 にして、圧縮だけ Quick Sync
    cmd = build_ffmpeg_cmd(encoder="h264_qsv", qsv_mode="sw", max_height=721, src_height=1440)
    assert graph(cmd).endswith(",hwdownload,format=bgra,scale=-2:720:flags=fast_bilinear,format=nv12")
    assert "-init_hw_device" not in cmd and cmd[cmd.index("-c:v") + 1] == "h264_qsv"
    cmd = build_ffmpeg_cmd(encoder="h264_qsv", window=7, src_height=1080, short_gop=True, fps=60)
    assert graph(cmd).startswith("gfxcapture=hwnd=7:") and "hwmap=derive_device=qsv" in graph(cmd)
    assert cmd[cmd.index("-g") + 1] == "30"
    # H.265 は、今は NVENC のときだけ。Quick Sync では H.264 のまま
    cmd = build_ffmpeg_cmd(encoder="h264_qsv", codec="hevc", src_height=1080)
    assert cmd[cmd.index("-c:v") + 1] == "h264_qsv" and "hevc" not in cmd


def test_probe_capture_cmd_uses_the_real_capture_path():
    from duo_server.capture import probe_capture_cmd

    cmd = probe_capture_cmd("h264_qsv", "ffmpeg", "upload")
    # 本物の撮影（ddagrab）と、サーバーと同じ組み立てで、数枚だけ圧縮して捨てる
    assert cmd[cmd.index("-i") + 1].startswith("ddagrab=output_idx=0:framerate=30:")
    assert "hwupload=extra_hw_frames=8" in cmd[cmd.index("-i") + 1] and "-init_hw_device" in cmd
    assert cmd[-5:] == ["-frames:v", "5", "-f", "null", "-"] and "-bsf:v" not in cmd
    assert cmd[cmd.index("-loglevel") + 1] == "error"


def test_choose_qsv_mode_tries_modes_in_order(monkeypatch):
    import subprocess

    from duo_server import capture

    class Done:
        def __init__(self, code):
            self.returncode = code
            self.stdout = ""
            self.stderr = "" if code == 0 else "Could not create the texture (80070057)"

    tried = []
    working = set()

    def fake_run(cmd, **kw):
        graph = cmd[cmd.index("-i") + 1]
        mode = "map" if "scale_d3d11" in graph else "upload" if "hwupload" in graph else "sw"
        tried.append(mode)
        return Done(0 if mode in working else 1)

    monkeypatch.setattr(subprocess, "run", fake_run)
    capture.choose_qsv_mode.cache_clear()
    working = {"sw"}
    assert capture.choose_qsv_mode("ffmpeg-a") == "sw" and tried == ["map", "upload", "sw"]
    tried.clear()
    working = {"map", "upload", "sw"}
    assert capture.choose_qsv_mode("ffmpeg-b") == "map" and tried == ["map"]
    working = set()
    assert capture.choose_qsv_mode("ffmpeg-c") is None
    capture.choose_qsv_mode.cache_clear()


def test_detect_encoder_tries_each_and_falls_back(monkeypatch):
    import subprocess

    from duo_server import capture

    class Done:
        def __init__(self, out="", code=0):
            self.stdout = out
            self.stderr = "" if code == 0 else "Cannot load nvcuda.dll"
            self.returncode = code

    listing = " V..... h264_nvenc   NVIDIA\n V..... h264_qsv   Intel\n V....D libx264   x264\n"
    tried = []

    capture_ok = True

    def fake_run(cmd, **kw):
        if "-encoders" in cmd:
            return Done(listing)
        if cmd[cmd.index("-i") + 1].startswith("ddagrab"):
            return Done(code=0 if capture_ok else 1)  # 本物の撮影での確かめ
        enc = cmd[cmd.index("-c:v") + 1]
        tried.append(enc)
        return Done(code=0 if enc in working else 1)

    monkeypatch.setattr(subprocess, "run", fake_run)
    capture.choose_qsv_mode.cache_clear()
    # 一覧に名前があっても、動かなければ次を試す（Intel だけの PC）
    working = {"h264_qsv"}
    assert capture.detect_encoder() == "h264_qsv" and tried == ["h264_nvenc", "h264_qsv"]
    tried.clear()
    working = {"h264_nvenc", "h264_qsv"}
    assert capture.detect_encoder() == "h264_nvenc" and tried == ["h264_nvenc"]
    working = set()
    assert capture.detect_encoder() == "libx264"
    # 小さな映像は圧縮できても、本物の撮影から渡せなければ、Quick Sync は選ばない（ui-pc で起きた）
    working = {"h264_qsv"}
    capture_ok = False
    capture.choose_qsv_mode.cache_clear()
    assert capture.detect_encoder() == "libx264"
    capture.choose_qsv_mode.cache_clear()
    # 一覧にないものは、試さない
    tried.clear()
    listing = " V....D libx264   x264\n"
    assert capture.detect_encoder() == "libx264" and tried == []


def test_probe_encoder_with_real_ffmpeg():
    imageio_ffmpeg = pytest.importorskip("imageio_ffmpeg")
    from duo_server.capture import probe_encoder

    exe = imageio_ffmpeg.get_ffmpeg_exe()
    assert probe_encoder("libx264", exe)
    assert not probe_encoder("no_such_encoder", exe)



class _FakeStream:
    """FallbackStream の確かめ用。frames は、items を順に出す（例外なら投げる。"hang" なら止まったまま）。"""

    def __init__(self, items):
        self.items = items
        self.started = self.stopped = False

    async def start(self):
        self.started = True

    async def frames(self):
        import asyncio

        for item in self.items:
            if item == "hang":
                await asyncio.sleep(3600)
            if isinstance(item, BaseException):
                raise item
            yield item

    async def stop(self):
        self.stopped = True


def _collect(stream, limit=10, timeout=5.0):
    import asyncio

    async def run():
        got = []
        await stream.start()

        async def read():
            async for item in stream.frames():
                got.append(item)
                if len(got) >= limit:
                    return

        try:
            await asyncio.wait_for(read(), timeout)
        except asyncio.TimeoutError:
            pass
        await stream.stop()
        return got

    return asyncio.run(run())


def test_fallback_stream_switches_to_x264_when_hw_fails_before_first_frame():
    from duo_server.capture import EncoderState, FallbackStream, StreamError

    state = EncoderState("h264_qsv", "map")
    primary = _FakeStream([StreamError("ffmpeg が終了しました（コード -22）\nCould not create the texture (80070057)")])
    fallback = _FakeStream([(True, b"k"), (False, b"p")])
    stream = FallbackStream(primary, lambda: fallback, state, first_frame_sec=1.0)
    assert _collect(stream) == [(True, b"k"), (False, b"p")]
    assert primary.stopped and fallback.started and fallback.stopped
    # 次からの撮影は、初めから libx264
    assert state.encoder == "libx264" and state.qsv_mode is None
    assert state.fell_back_reason == "Could not create the texture (80070057)"


def test_fallback_stream_switches_when_no_frame_arrives_in_time():
    from duo_server.capture import EncoderState, FallbackStream

    state = EncoderState("h264_qsv", "sw")
    primary = _FakeStream(["hang"])
    fallback = _FakeStream([(True, b"k")])
    stream = FallbackStream(primary, lambda: fallback, state, first_frame_sec=0.1)
    assert _collect(stream) == [(True, b"k")]
    assert state.encoder == "libx264" and "0.1秒" in state.fell_back_reason


def test_fallback_stream_keeps_hw_after_first_frame_and_waits_for_windows():
    from duo_server.capture import EncoderState, FallbackStream, StreamError

    # 1枚でも届いたあとに止まったら、替えずに、そのまま止まったことを伝える（撮り直しは server.py がする）
    state = EncoderState("h264_qsv", "map")
    stream = FallbackStream(_FakeStream([(True, b"k"), StreamError("x")]), lambda: _FakeStream([]), state)
    with pytest.raises(StreamError):
        _collect(stream)
    assert state.encoder == "h264_qsv"
    # ウィンドウだけを撮るときは、時間では替えない（中身が変わるまで1枚も来ないため）
    made = []
    stream = FallbackStream(_FakeStream(["hang"]), lambda: made.append(1), state, first_frame_sec=None)
    assert _collect(stream, timeout=0.3) == [] and made == [] and state.encoder == "h264_qsv"



def test_fallback_stream_restores_hw_when_x264_also_fails():
    """libx264 でも撮れなければ、止まった理由は圧縮ではない（画面のロックなど）。GPU に戻して、止まったことを伝える。"""
    from duo_server.capture import EncoderState, FallbackStream, StreamError

    state = EncoderState("h264_qsv", "map")
    stream = FallbackStream(
        _FakeStream([StreamError("DXGI_ERROR_ACCESS_LOST")]),
        lambda: _FakeStream([StreamError("DXGI_ERROR_ACCESS_LOST")]),
        state, first_frame_sec=1.0,
    )
    with pytest.raises(StreamError):
        _collect(stream)
    assert state.encoder == "h264_qsv" and state.qsv_mode == "map" and state.fell_back_reason is None

def test_fallback_stream_with_real_ffmpeg():
    """GPU の圧縮が動かない ffmpeg のかわりに、ない圧縮を指定して、本物の libx264 に替わることを確かめる。"""
    from duo_server.capture import EncoderState, FallbackStream, FfmpegStream

    imageio_ffmpeg = pytest.importorskip("imageio_ffmpeg")
    exe = imageio_ffmpeg.get_ffmpeg_exe()
    out = build_ffmpeg_cmd(encoder="libx264")
    out = out[out.index("-bsf:v"):]
    src = [exe, "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc=size=320x240:rate=30", "-t", "1"]
    bad = FfmpegStream(src + ["-c:v", "no_such_encoder", *out])
    good = lambda: FfmpegStream(  # noqa: E731
        src + ["-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", "15",
               "-x264-params", "aud=1:repeat-headers=1", *out]
    )
    state = EncoderState("h264_qsv", "map")
    got = _collect(FallbackStream(bad, good, state, first_frame_sec=3.0), limit=5)
    assert len(got) == 5 and got[0][0] is True
    assert state.encoder == "libx264"

def test_ffmpeg_cmd_region():
    cmd = build_ffmpeg_cmd(encoder="h264_nvenc", region=(100, 50, 800, 600), src_height=600)
    graph = cmd[cmd.index("-i") + 1]
    assert ":offset_x=100:offset_y=50:video_size=800x600" in graph
    full = build_ffmpeg_cmd(encoder="h264_nvenc")
    assert "offset_x" not in full[full.index("-i") + 1]


def test_ffmpeg_cmd_scale_and_x264():
    cmd = build_ffmpeg_cmd(encoder="libx264", max_height=720, src_height=1440)
    graph = cmd[cmd.index("-i") + 1]
    assert "scale=-2:720" in graph and graph.endswith("format=yuv420p")
    assert "aud=1" in cmd[cmd.index("-x264-params") + 1]


def _real_stream(codec: str = "h264", fps: int = 30) -> bytes:
    """本物の ffmpeg で、サーバーと同じ出力の形（NUT）を作る。"""
    imageio_ffmpeg = pytest.importorskip("imageio_ffmpeg")
    exe = imageio_ffmpeg.get_ffmpeg_exe()
    if codec == "hevc":
        enc = ["-c:v", "libx265", "-x265-params", "aud=1:repeat-headers=1:log-level=error"]
        if "libx265" not in subprocess.run([exe, "-hide_banner", "-encoders"], capture_output=True, text=True).stdout:
            pytest.skip("この ffmpeg には libx265 がない")
    else:
        enc = ["-c:v", "libx264", "-x264-params", "aud=1:repeat-headers=1"]
    cmd = build_ffmpeg_cmd(encoder="libx264")
    out = cmd[cmd.index("-bsf:v"):]  # サーバーと同じ書き出し方
    r = subprocess.run(
        [
            exe, "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", f"testsrc=size=320x240:rate={fps}", "-t", "2",
            *enc, "-preset", "ultrafast", "-bf", "0", "-g", "15",
            *out,
        ],
        capture_output=True,
    )
    assert r.returncode == 0, r.stderr.decode()
    return r.stdout


@pytest.mark.parametrize("chunk", [1, 7, 4096, 1 << 20])
def test_nut_reader_with_real_x264_output(chunk):
    data = _real_stream()
    reader = NutReader()
    units = []
    for i in range(0, len(data), chunk):
        units += reader.feed(data[i : i + chunk])
    # 最後のフレームも、次を待たずに出る
    assert len(units) == 60  # 30fps x 2秒
    units = [aud_first(u) for u in units]
    keys = [i for i, u in enumerate(units) if is_keyframe(u)]
    assert keys == [0, 15, 30, 45]
    from duo_server.capture import iter_nals

    types = [t for _, t in iter_nals(units[0])]
    # 先頭は AUD。キーフレームには SPS(7) と PPS(8) が付く
    assert types[0] == 9 and 7 in types and 8 in types and 5 in types
    assert all(next(iter_nals(u))[1] == 9 for u in units)


def test_nut_reader_returns_each_frame_without_waiting():
    """フレームの最後のバイトが届いた時点で、そのフレームが返る（次のフレームを待たない）。"""
    data = _real_stream()
    whole = NutReader()
    sizes = [len(u) for u in whole.feed(data)]
    reader = NutReader()
    got = []
    for i in range(len(data)):
        for unit in reader.feed(data[i : i + 1]):
            got.append((i, len(unit)))
    assert [n for _, n in got] == sizes
    # 返ったときに読み終えていたバイト数は、そのフレームの終わりちょうど（溜めていない）
    ends = [i + 1 for i, _ in got]
    for k, end in enumerate(ends):
        rest = NutReader()
        assert len(rest.feed(data[:end])) == k + 1


def test_nut_reader_with_real_hevc_output():
    data = _real_stream("hevc")
    units = [aud_first(u, "hevc") for u in NutReader().feed(data)]
    assert len(units) == 60
    keys = [i for i, u in enumerate(units) if is_keyframe(u, "hevc")]
    assert keys == [0, 15, 30, 45]
    from duo_server.capture import iter_nals

    assert all(next(iter_nals(u, "hevc"))[1] == 35 for u in units)


def test_capture_target():
    primary_window = (100, 50, 800, 600)
    assert capture_target(None, None) == (0, None)
    assert capture_target(None, primary_window, default_output=2) == (2, primary_window)
    virtual = {"output": 1, "rect": (3840, 0, 1536, 1080)}
    assert capture_target(virtual, None) == (1, None)  # モニター全体
    # 仮想モニター上のウィンドウ: そのモニターの左上が基準になる
    assert capture_target(virtual, (3940, 40, 800, 600)) == (1, (100, 40, 800, 600))
    # 番号が分からないモニターは、主モニターの番号で撮る
    assert capture_target({"output": None, "rect": (0, 0, 1, 1)}, None, default_output=3) == (3, None)


def test_ffmpeg_cmd_window_capture():
    cmd = build_ffmpeg_cmd(encoder="h264_nvenc", fps=30, window=0x1234, region=(1, 2, 3, 4), src_height=600)
    graph = cmd[cmd.index("-i") + 1]
    assert graph.startswith("gfxcapture=hwnd=4660:max_framerate=30:")
    assert "ddagrab" not in graph and "offset_x" not in graph and "width=-2" in graph
    # 止まったウィンドウでもキーフレームが来るよう、時間で入れる
    assert cmd[cmd.index("-force_key_frames") + 1] == "expr:gte(t,n_forced*2)"
    assert "-force_key_frames" not in build_ffmpeg_cmd(encoder="h264_nvenc", src_height=1080)
    cmd = build_ffmpeg_cmd(encoder="libx264", window=7, src_height=1080, max_height=720)
    graph = cmd[cmd.index("-i") + 1]
    assert graph.startswith("gfxcapture=hwnd=7:") and "hwdownload" in graph and "scale=-2:720" in graph


def test_detect_window_capture(monkeypatch):
    import subprocess

    from duo_server import capture

    class Done:
        def __init__(self, out):
            self.stdout = out

    monkeypatch.setattr(subprocess, "run", lambda *a, **k: Done(" ... ddagrab    |->V  Grab Windows Desktop\n"))
    assert capture.detect_window_capture() is False
    monkeypatch.setattr(subprocess, "run", lambda *a, **k: Done(" ... gfxcapture   |->V  Capture graphics\n"))
    assert capture.detect_window_capture() is True


def test_hevc_cmd_and_splitting():
    cmd = build_ffmpeg_cmd(encoder="h264_nvenc", codec="hevc", src_height=1080)
    assert "hevc_nvenc" in cmd and cmd[cmd.index("-f", cmd.index("-bsf:v")) + 1] == "nut"
    # NVENC が使えないとき（libx264）は、H.265 にしない
    assert "-c:v" in (c := build_ffmpeg_cmd(encoder="libx264", codec="hevc")) and c[c.index("-c:v") + 1] == "libx264"

    # HEVC の NAL ヘッダーは2バイト。タイプは (1バイト目 >> 1) & 0x3F
    aud = b"\x00\x00\x00\x01" + bytes([35 << 1, 1]) + b"\x50"
    vps = b"\x00\x00\x00\x01" + bytes([32 << 1, 1]) + b"V"
    idr = b"\x00\x00\x01" + bytes([19 << 1, 1]) + b"I"
    trail = b"\x00\x00\x01" + bytes([1 << 1, 1]) + b"P"
    key_unit, p_unit = aud + vps + idr, aud + trail
    assert aud_first(vps + aud + idr, "hevc") == key_unit
    assert is_keyframe(key_unit, "hevc") and not is_keyframe(p_unit, "hevc")
    # H.264 として読むと、別のタイプになる（取り違えないこと）
    assert not is_keyframe(key_unit, "h264")


def test_ffmpeg_stream_reads_nut_from_real_ffmpeg():
    """FfmpegStream が、本物の ffmpeg の NUT の出力から、AUD が先頭のフレームを順に返す。"""
    import asyncio

    from duo_server.capture import FfmpegStream, StreamError, iter_nals

    imageio_ffmpeg = pytest.importorskip("imageio_ffmpeg")
    exe = imageio_ffmpeg.get_ffmpeg_exe()
    out = build_ffmpeg_cmd(encoder="libx264")
    out = out[out.index("-bsf:v"):]
    cmd = [
        exe, "-hide_banner", "-loglevel", "error",
        "-f", "lavfi", "-i", "testsrc=size=320x240:rate=30", "-t", "1",
        "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency", "-bf", "0", "-g", "15",
        "-x264-params", "aud=1:repeat-headers=1", *out,
    ]

    async def run():
        stream = FfmpegStream(cmd)
        await stream.start()
        got = []
        try:
            async for key, unit in stream.frames():
                got.append((key, unit))
        except StreamError as e:
            assert "コード 0" in str(e)  # 最後まで出して、普通に終わった
        await stream.stop()
        return got

    got = asyncio.run(run())
    assert len(got) == 30
    assert [i for i, (key, _) in enumerate(got) if key] == [0, 15]
    assert all(next(iter_nals(unit))[1] == 9 for _, unit in got)
