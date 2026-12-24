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
