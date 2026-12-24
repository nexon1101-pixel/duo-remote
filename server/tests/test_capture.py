import subprocess

import pytest

from duo_server.capture import (
    AccessUnitSplitter,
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


@pytest.mark.parametrize("chunk", [1, 3, 7, 64, 10_000])
def test_splitter_any_chunk_size(chunk):
    stream = AU_KEY + AU_P + AU_P + AU_KEY + AU_P
    sp = AccessUnitSplitter()
    got = []
    for i in range(0, len(stream), chunk):
        got += sp.feed(stream[i : i + chunk])
    # 最後の1つは、次のAUDが来るまで確定しない
    assert got == [AU_KEY, AU_P, AU_P, AU_KEY]
    assert sp.feed(AUD) == [AU_P]


def test_splitter_drops_leading_garbage():
    sp = AccessUnitSplitter()
    got = sp.feed(b"\xff\xfe\x00\x01" + AU_KEY + AU_P)
    assert got == [AU_KEY]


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
    # CPU に下ろさず、D3D11 から Quick Sync に渡す
    assert graph.startswith("ddagrab=") and "hwdownload" not in graph
    assert graph.endswith(",hwmap=derive_device=qsv,format=qsv,vpp_qsv=format=nv12")
    assert cmd[cmd.index("-c:v") + 1] == "h264_qsv"
    assert cmd[cmd.index("-async_depth") + 1] == "1" and cmd[cmd.index("-bf") + 1] == "0"
    assert cmd[cmd.index("-b:v") + 1] == cmd[cmd.index("-maxrate") + 1] == "8000k"  # CBR
    assert cmd[cmd.index("-aud") + 1] == "1" and cmd[cmd.index("-forced_idr") + 1] == "1"
    assert cmd[cmd.index("-g") + 1] == "120"


def test_ffmpeg_cmd_qsv_scale_and_window():
    cmd = build_ffmpeg_cmd(encoder="h264_qsv", max_height=721, src_height=1440)
    graph = cmd[cmd.index("-i") + 1]
    assert graph.endswith("vpp_qsv=format=nv12:w=trunc(iw*720/ih/2)*2:h=720")
    cmd = build_ffmpeg_cmd(encoder="h264_qsv", window=7, src_height=1080, short_gop=True, fps=60)
    graph = cmd[cmd.index("-i") + 1]
    assert graph.startswith("gfxcapture=hwnd=7:") and "hwmap=derive_device=qsv" in graph
    assert cmd[cmd.index("-g") + 1] == "30"
    # H.265 は、今は NVENC のときだけ。Quick Sync では H.264 のまま
    cmd = build_ffmpeg_cmd(encoder="h264_qsv", codec="hevc", src_height=1080)
    assert cmd[cmd.index("-c:v") + 1] == "h264_qsv" and "hevc" not in cmd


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

    def fake_run(cmd, **kw):
        if "-encoders" in cmd:
            return Done(listing)
        enc = cmd[cmd.index("-c:v") + 1]
        tried.append(enc)
        return Done(code=0 if enc in working else 1)

    monkeypatch.setattr(subprocess, "run", fake_run)
    # 一覧に名前があっても、動かなければ次を試す（Intel だけの PC）
    working = {"h264_qsv"}
    assert capture.detect_encoder() == "h264_qsv" and tried == ["h264_nvenc", "h264_qsv"]
    tried.clear()
    working = {"h264_nvenc", "h264_qsv"}
    assert capture.detect_encoder() == "h264_nvenc" and tried == ["h264_nvenc"]
    working = set()
    assert capture.detect_encoder() == "libx264"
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


def _real_x264_stream():
    imageio_ffmpeg = pytest.importorskip("imageio_ffmpeg")
    exe = imageio_ffmpeg.get_ffmpeg_exe()
    r = subprocess.run(
        [
            exe, "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc=size=320x240:rate=30", "-t", "2",
            "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", "15",
            "-x264-params", "aud=1:repeat-headers=1",
            "-bsf:v", "dump_extra=freq=keyframe", "-f", "h264", "pipe:1",
        ],
        capture_output=True,
    )
    assert r.returncode == 0, r.stderr.decode()
    return r.stdout


def test_splitter_with_real_x264_output():
    data = _real_x264_stream()
    sp = AccessUnitSplitter()
    units = []
    for i in range(0, len(data), 4096):
        units += sp.feed(data[i : i + 4096])
    units += sp.feed(b"\x00\x00\x00\x01\x09\xf0")  # 最後のフレームを確定させる
    assert len(units) == 60  # 30fps x 2秒
    keys = [i for i, u in enumerate(units) if is_keyframe(u)]
    assert keys == [0, 15, 30, 45]
    # キーフレームの先頭にSPS(7)とPPS(8)が付く
    from duo_server.capture import iter_nals

    types = [t for _, t in iter_nals(units[0])]
    assert types[:3] == [9, 7, 8] and 5 in types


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
    from duo_server.capture import AccessUnitSplitter, is_keyframe

    cmd = build_ffmpeg_cmd(encoder="h264_nvenc", codec="hevc", src_height=1080)
    assert "hevc_nvenc" in cmd and cmd[cmd.index("-f", cmd.index("-bsf:v")) + 1] == "hevc"
    # NVENC が使えないとき（libx264）は、H.265 にしない
    assert "-c:v" in (c := build_ffmpeg_cmd(encoder="libx264", codec="hevc")) and c[c.index("-c:v") + 1] == "libx264"

    # HEVC の NAL ヘッダーは2バイト。タイプは (1バイト目 >> 1) & 0x3F
    aud = b"\x00\x00\x00\x01" + bytes([35 << 1, 1]) + b"\x50"
    vps = b"\x00\x00\x00\x01" + bytes([32 << 1, 1]) + b"V"
    idr = b"\x00\x00\x01" + bytes([19 << 1, 1]) + b"I"
    trail = b"\x00\x00\x01" + bytes([1 << 1, 1]) + b"P"
    key_unit, p_unit = aud + vps + idr, aud + trail
    splitter = AccessUnitSplitter(codec="hevc")
    assert splitter.feed(key_unit + p_unit + aud) == [key_unit, p_unit]
    assert is_keyframe(key_unit, "hevc") and not is_keyframe(p_unit, "hevc")
    # H.264 として読むと、別のタイプになる（取り違えないこと）
    assert not is_keyframe(key_unit, "h264")
