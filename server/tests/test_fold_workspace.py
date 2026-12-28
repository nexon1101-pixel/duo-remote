"""Opt-in foreground shortcuts, input boundaries, and write-ahead fit recovery."""
import asyncio
import json
import sys
import threading

import pytest
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve

from duo_server import gamepad, server as server_mod
from duo_server.input_win import NullInput
from duo_server.server import Settings, make_handler, shortcut_chord
from test_session import FakeStream, TOKEN, hello, recv_until


def widget(app="Editor.exe", x=20):
    return {"app": app, "title": "private-document", "rect": (x, 40, 800, 600), "minimized": False}


class Fitting(NullInput):
    def fit_window(self, wid, w, h, area):
        self.windows[wid].update(rect=(60, 80, int(w), int(h)), minimized=False)
        return True


def test_durable_first_fit_recovery_and_handle_reuse(tmp_path):
    path = tmp_path / "state.json"
    desktop = {1: widget(), 2: widget(), 3: widget()}
    desktop[1]["minimized"] = True
    a = Fitting(placement_path=path)
    a.windows = desktop
    assert a.fit_and_remember(1, 500, 600, None)
    assert a.fit_and_remember(1, 700, 900, None)
    assert a.fit_and_remember(2, 400, 600, None)
    assert a.brought_windows() == []
    assert a.bring_window(1, (1920, 0, 800, 500))
    assert a.brought_windows() == [1]
    assert "private-document" not in path.read_text()
    desktop[2] = widget(x=300)  # HWND recycled by another window, even in the same app
    assert a.fit_and_remember(3, 550, 400, None)
    del desktop[3]  # closed while disconnected
    a.placements.close()  # simulated crash: journal remains, OS releases the lock

    b = Fitting(placement_path=path)
    b.windows = desktop
    assert b.restore_brought() == [1]
    assert desktop[1] == {**widget(), "minimized": True}
    assert desktop[2] == widget(x=300)
    assert b.restore_brought() == [] and not path.exists()
    b.placements.close()


def test_foreign_journal_owner_cannot_move_or_restore(tmp_path):
    path = tmp_path / "state.json"
    a, b = (Fitting(placement_path=path) for _ in range(2))
    a.windows = b.windows = {1: widget()}
    assert a.fit_and_remember(1, 500, 600, None)
    assert not b.fit_and_remember(1, 800, 800, None)
    assert b.restore_brought() == []
    assert a.windows[1]["rect"] == (60, 80, 500, 600)
    a.placements.close()
    assert b.restore_brought() == [1]
    b.placements.close()


def test_corrupt_or_unwritable_journal_never_moves_window(tmp_path, monkeypatch):
    path = tmp_path / "state.json"
    path.write_text("damaged")
    a = Fitting(placement_path=path)
    a.windows = {1: widget()}
    assert not a.fit_and_remember(1, 500, 800, None)
    assert a.windows[1] == widget() and path.read_text() == "damaged"
    path.unlink()
    def fail(*args):
        raise OSError("disk full")
    monkeypatch.setattr("duo_server.placements.os.replace", fail)
    assert not a.fit_and_remember(1, 500, 800, None)
    assert a.windows[1] == widget()
    a.placements.close()


def test_transient_restore_failure_keeps_receipt(tmp_path, monkeypatch):
    path = tmp_path / "state.json"
    a = Fitting(placement_path=path)
    a.windows = {1: widget()}
    assert a.fit_and_remember(1, 500, 800, None)
    with monkeypatch.context() as m:
        m.setattr(a, "restore_window", lambda *args: False)
        assert a.restore_brought() == [] and path.exists()
    assert a.restore_brought() == [1] and not path.exists()
    a.placements.close()


@pytest.mark.parametrize("mods,code", [([0xe05b], 0x26), ([0x1d, 0x38], 0xe053), ([0x1d, 0x1d], 4),
                                     ([0x31], 4), ([0x1d], True), ([], 0xe080), ([], 0x38)])
def test_refuse_invalid_or_system_chords(mods, code):
    assert shortcut_chord(mods, code) is None


async def send(ws, typ, **fields):
    await ws.send(json.dumps({"t": typ, **fields}))


async def synchronized(ws):
    await send(ws, "ping", n=1)
    await recv_until(ws, "pong")


def test_real_control_channel_app_target_mode_refresh_and_input_release(monkeypatch):
    monkeypatch.setattr(server_mod, "IME_POLL_SEC", 0.02)
    async def run():
        b = NullInput()
        b.windows = {1: widget(), 2: widget(), 3: widget("other.exe", 2000)}
        b.virtual_enabled = True
        b.foreground_id = 1
        pad = gamepad.FakePad()
        handler = make_handler(Settings(token=TOKEN), b, lambda *a: FakeStream(),
                               pad_factory=lambda: pad, pad_probe=(True, None))
        async with serve(handler, "127.0.0.1", 0) as server:
            async with connect(f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}") as ws:
                await ws.send(hello(shortcuts=True))
                assert (await recv_until(ws, "welcome"))["shortcuts"] is True
                ctx = {"t": "foreground_app", "app_id": "editor.exe", "window_id": 1, "label": "editor.exe"}
                assert await recv_until(ws, "foreground_app") == ctx
                await send(ws, "mode", mode="window", id=1)
                await recv_until(ws, "mode")
                assert await recv_until(ws, "foreground_app") == ctx  # same identity after switching the view
                chord = {"app_id": "editor.exe", "window_id": 1, "mods": [0x1d], "sc": 0x1f}
                await send(ws, "app_shortcut", **chord)
                await synchronized(ws)
                expect = [("scan", 29, True), ("scan", 31, True), ("scan", 31, False), ("scan", 29, False)]
                assert [c for c in b.calls if c[0] == "scan"] == expect
                b.foreground_id = 2  # same executable, different window, old button still on screen
                await send(ws, "app_shortcut", **chord)
                await recv_until(ws, "notice")
                assert [c for c in b.calls if c[0] == "scan"] == expect
                blank = {"t": "foreground_app", "app_id": "", "label": "", "window_id": None}
                await send(ws, "mode", mode="screen")
                await recv_until(ws, "mode")
                assert (await recv_until(ws, "foreground_app"))["window_id"] == 2
                b.foreground_id = 3  # window outside the monitor being streamed
                assert await recv_until(ws, "foreground_app") == blank
                await send(ws, "key", sc=29, d="down")
                await send(ws, "button", b="left", d="down")
                await send(ws, "pad", lx=1.0, b=1)
                await recv_until(ws, "pad_state")
                await send(ws, "release_inputs")
                await send(ws, "release_inputs")
                await synchronized(ws)
                assert b.calls.count(("scan", 29, False)) == 2  # chord once + explicit release once
                assert b.calls.count(("button", "left", False, None, None)) == 1
                assert pad.calls.count(("reset",)) == 2
                assert pad.calls.count(("connect",)) == 1 and ("close",) not in pad.calls
            # An actual disconnect still detaches exactly once.
        assert pad.calls.count(("close",)) == 1
    asyncio.run(run())


def test_viewer_and_unnegotiated_peer_cannot_send_app_shortcut():
    async def run():
        b = NullInput()
        b.windows, b.foreground_id = {1: widget()}, 1
        handler = make_handler(Settings(token=TOKEN), b, lambda *a: FakeStream())
        async with serve(handler, "127.0.0.1", 0) as server:
            url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}"
            async with connect(url) as ctl, connect(url) as viewer:
                await ctl.send(hello())
                assert "shortcuts" not in await recv_until(ctl, "welcome")
                await viewer.send(hello(shortcuts=True, role="view"))
                assert (await recv_until(viewer, "welcome"))["role"] == "view"
                for ws in (ctl, viewer):
                    await send(ws, "app_shortcut", app_id="editor.exe", window_id=1, mods=[], sc=1)
                    await synchronized(ws)
                assert not any(c[0] == "scan" for c in b.calls)
    asyncio.run(run())


def test_fit_is_restored_after_abrupt_disconnect_and_rejoin(tmp_path, monkeypatch):
    monkeypatch.setattr(server_mod, "RESTORE_GRACE_SEC", 0.4)
    async def run():
        path = tmp_path / "journal.json"
        b = Fitting(placement_path=path)
        b.windows = {1: widget()}
        handler = make_handler(Settings(token=TOKEN), b, lambda *a: FakeStream())
        async with serve(handler, "127.0.0.1", 0) as server:
            url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}"
            ws = await connect(url)
            await ws.send(hello(device="test-phone"))
            await recv_until(ws, "welcome")
            await send(ws, "mode", mode="window", id=1, fit_w=500, fit_h=800)
            await recv_until(ws, "mode")
            before_disc = b.windows[1]["rect"]
            assert before_disc != widget()["rect"] and path.exists()
            ws.transport.abort()
            await ws.wait_closed()
            async with connect(url) as next_ws:
                await next_ws.send(hello(device="test-phone"))
                assert (await recv_until(next_ws, "welcome"))["role"] == "control"
                await asyncio.sleep(0.45)
                assert b.windows[1]["rect"] == before_disc and path.exists()
        assert b.windows[1] == widget() and not path.exists()
        b.placements.close()
    asyncio.run(run())


@pytest.mark.skipif(sys.platform != "win32", reason="Win32 window placement and a live HWND")
def test_windows_durable_placement_for_own_disposable_window(tmp_path):
    # Use our own hidden top-level window, never resize or type into an existing user window.
    import ctypes
    import ctypes.wintypes as wt
    from duo_server.input_win import WinInput
    from duo_server.placements import PlacementStore
    user = ctypes.WinDLL("user32", use_last_error=True)
    user.CreateWindowExW.argtypes = (wt.DWORD, wt.LPCWSTR, wt.LPCWSTR, wt.DWORD, ctypes.c_int,
                                     ctypes.c_int, ctypes.c_int, ctypes.c_int, wt.HWND, wt.HMENU,
                                     wt.HINSTANCE, ctypes.c_void_p)
    user.CreateWindowExW.restype = wt.HWND
    user.DestroyWindow.argtypes = (wt.HWND,)
    wid = user.CreateWindowExW(0, "STATIC", "DuoRemote-test", 0x00CF0000, 80, 80, 500, 350,
                               None, None, None, None)
    assert wid
    b = WinInput()
    b.placements = PlacementStore(b, tmp_path / "native.json")
    try:
        initial = b.window_placement(wid)
        assert initial is not None
        assert b.fit_and_remember(wid, 330, 210, (0, 0, 800, 600))
        assert b.placement_mark(wid) and b.window_placement(wid)["rect"] != initial["rect"]
        b.placements.close()  # simulate the process dying, not an orderly restore
        b.placements = PlacementStore(b, tmp_path / "native.json")
        assert b.restore_brought() == [wid]
        assert b.placement_mark(wid) == 0
        assert b.window_placement(wid)["rect"] == initial["rect"]
    finally:
        user.DestroyWindow(wid)
        b.placements.close()


def test_fit_after_crash_between_mark_and_first_journal_write(tmp_path):
    b = Fitting(placement_path=tmp_path / "state.json")
    b.windows = {1: {**widget(), "_duo_mark": 7}}
    assert b.fit_and_remember(1, 300, 700, None)
    assert b.restore_brought() == [1] and b.windows[1] == widget()
    b.placements.close()


def test_reconnect_waits_for_expired_grace_restore_before_new_inputs(monkeypatch):
    monkeypatch.setattr(server_mod, "RESTORE_GRACE_SEC", 0.01)
    async def run():
        b = NullInput()
        entered, allow_restore = threading.Event(), threading.Event()
        def restore():
            entered.set()
            assert allow_restore.wait(3)
            return []
        b.restore_brought = restore
        handler = make_handler(Settings(token=TOKEN), b, lambda *a: FakeStream())
        async with serve(handler, "127.0.0.1", 0) as server:
            url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}"
            ws = await connect(url)
            await ws.send(hello())
            await recv_until(ws, "welcome")
            ws.transport.abort()
            assert await asyncio.to_thread(entered.wait, 2)
            try:
                async with connect(url) as new:
                    await new.send(hello())
                    ready = asyncio.create_task(recv_until(new, "welcome"))
                    with pytest.raises(asyncio.TimeoutError):
                        await asyncio.wait_for(asyncio.shield(ready), 0.08)
                    allow_restore.set()
                    assert (await ready)["role"] == "control"
            finally:
                allow_restore.set()
    asyncio.run(run())


def test_release_inputs_neutralizes_pending_pad_without_detach(monkeypatch):
    monkeypatch.setattr(server_mod, "PAD_MIN_INTERVAL_SEC", 0.25)
    async def run():
        b = NullInput()
        made = []
        def factory():
            p = gamepad.FakePad()
            made.append(p)
            return p
        handler = make_handler(Settings(token=TOKEN), b, lambda *a: FakeStream(),
                               pad_factory=factory, pad_probe=(True, None))
        async with serve(handler, "127.0.0.1", 0) as server:
            async with connect(f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}") as ws:
                await ws.send(hello(shortcuts=True, neutral_release=True))
                assert (await recv_until(ws, "welcome"))["neutral_release"] is True
                await send(ws, "pad", lx=1.0, b=1)
                await recv_until(ws, "pad_state")
                await send(ws, "pad", lx=-1.0, b=2)  # queued within rate limit
                await send(ws, "release_inputs")
                await synchronized(ws)
                assert len(made) == 1
                pad = made[0]
                assert pad.calls[-1] == ("reset",)
                await asyncio.sleep(0.30)  # the cancelled pending input never reappears
                assert len(pad.updates) == 1
                await send(ws, "pad", b=4)
                await synchronized(ws)
                assert len(made) == 1 and pad.updates[-1][0] == 4
                assert pad.calls.count(("connect",)) == 1 and ("close",) not in pad.calls
                await send(ws, "pad_off")
                await synchronized(ws)
                assert pad.calls.count(("close",)) == 1 and pad.calls[-2] == ("reset",)
            assert pad.calls.count(("close",)) == 1
    asyncio.run(run())
