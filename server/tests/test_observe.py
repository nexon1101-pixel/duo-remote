import asyncio
import json

import pytest
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve

from duo_server import observe
from duo_server import protocol
from duo_server.input_win import NullInput
from duo_server.observe import Node, Record, Snapshot
from duo_server.server import Settings, make_handler

TOKEN = "test-token-observe"


class FakeStream:
    def __init__(self):
        self.stopped = False

    async def start(self):
        pass

    async def frames(self):
        yield True, b"\x00\x00\x00\x00\x01\x09\xf0KEY"
        await asyncio.sleep(3600)

    async def stop(self):
        self.stopped = True


async def run_with_server(body, backend=None):
    backend = backend or NullInput((1920, 1080))

    def factory(settings, src, region, monitor=None, window=None):
        return FakeStream()

    handler = make_handler(Settings(token=TOKEN), backend, factory)
    async with serve(handler, "127.0.0.1", 0) as server:
        port = server.sockets[0].getsockname()[1]
        await body(f"ws://127.0.0.1:{port}", backend)


async def recv_json(ws):
    while True:
        raw = await asyncio.wait_for(ws.recv(), 5)
        if isinstance(raw, str):
            return json.loads(raw)


async def recv_until(ws, want):
    while True:
        got = await recv_json(ws)
        if got.get("t") == want:
            return got


async def connect_as(url, role=None):
    ws = await connect(url)
    hello = {"t": "hello", "v": protocol.VERSION, "token": TOKEN}
    if role:
        hello["role"] = role
    await ws.send(json.dumps(hello))
    welcome = await recv_json(ws)
    assert welcome["t"] == "welcome"
    return ws


# --- 文章の形（純粋な関数）

def test_format_snapshot_lines():
    nodes = [
        Node(tag="e1", depth=0, control_type="Window", name="メモ帳", rect=(0, 0, 800, 600)),
        Node(tag="e2", depth=1, control_type="Button", name="閉じる", rect=(760, 0, 40, 30)),
        Node(tag="e3", depth=1, control_type="Edit", name="", rect=(0, 30, 800, 570), value="本文\nつづき"),
    ]
    text = observe.format_snapshot("メモ帳", nodes, truncated=None)
    lines = text.splitlines()
    assert lines[0] == "# window: メモ帳 (3 elements)"
    assert lines[1] == 'e1 Window "メモ帳" [0,0 800x600]'
    assert lines[2] == '  e2 Button "閉じる" [760,0 40x30]'
    assert lines[3] == '  e3 Edit "" [0,30 800x570] = "本文 つづき"'


def test_format_snapshot_truncated_note():
    assert "element cap" in observe.format_snapshot("x", [], truncated="elements")
    assert "depth cap" in observe.format_snapshot("x", [], truncated="depth")


# --- fence の照合（純粋な関数）

def test_matches_same_and_small_move():
    rec = Record(tag="e1", name="閉じる", control_type=50000, rect=(760, 0, 40, 30))
    assert observe.matches(rec, "閉じる", 50000, (760, 0, 40, 30))
    assert observe.matches(rec, "閉じる", 50000, (761, 1, 40, 30))  # 2ピクセル以内は同じとみなす


def test_matches_rejects_changes():
    rec = Record(tag="e1", name="閉じる", control_type=50000, rect=(760, 0, 40, 30))
    assert not observe.matches(rec, "開く", 50000, (760, 0, 40, 30))  # 名前が違う
    assert not observe.matches(rec, "閉じる", 50033, (760, 0, 40, 30))  # 種類が違う
    assert not observe.matches(rec, "閉じる", 50000, (700, 0, 40, 30))  # 位置が大きくずれた


# --- 接続越し（take_snapshot と invoke_element は差し替える）

def fake_snapshot():
    return Snapshot(
        title="テスト画面",
        text='# window: テスト画面 (1 elements)\ne1 Button "最小化" [0,0 40x30]',
        records={"e1": Record(tag="e1", name="最小化", control_type=50000, rect=(0, 0, 40, 30))},
        truncated=False,
    )


def test_observe_and_invoke_over_connection(monkeypatch):
    monkeypatch.setattr(observe, "take_snapshot", fake_snapshot)
    monkeypatch.setattr(observe, "invoke_element", lambda record, click_at: "invoke")

    async def body(url, backend):
        ws = await connect_as(url)
        try:
            await ws.send(json.dumps({"t": "observe"}))
            got = await recv_until(ws, "observed")
            assert got["count"] == 1
            assert got["window"] == "テスト画面"
            assert "e1 Button" in got["text"]

            await ws.send(json.dumps({"t": "invoke", "tag": "e1"}))
            got = await recv_until(ws, "invoked")
            assert got == {"t": "invoked", "tag": "e1", "via": "invoke"}

            await ws.send(json.dumps({"t": "invoke", "tag": "e99"}))
            got = await recv_until(ws, "error")
        finally:
            await ws.close()

    asyncio.run(run_with_server(body))


def test_invoke_fence_error_over_connection(monkeypatch):
    monkeypatch.setattr(observe, "take_snapshot", fake_snapshot)

    def fenced(record, click_at):
        raise observe.ObserveError("要素が observe のときから変わっています")

    monkeypatch.setattr(observe, "invoke_element", fenced)

    async def body(url, backend):
        ws = await connect_as(url)
        try:
            await ws.send(json.dumps({"t": "observe"}))
            await recv_until(ws, "observed")
            await ws.send(json.dumps({"t": "invoke", "tag": "e1"}))
            got = await recv_until(ws, "error")
            assert "変わっています" in got["message"]
        finally:
            await ws.close()

    asyncio.run(run_with_server(body))


def test_invoke_without_observe_is_error():
    async def body(url, backend):
        ws = await connect_as(url)
        try:
            await ws.send(json.dumps({"t": "invoke", "tag": "e1"}))
            got = await recv_until(ws, "error")
        finally:
            await ws.close()

    asyncio.run(run_with_server(body))


def test_viewer_can_observe_but_not_invoke(monkeypatch):
    monkeypatch.setattr(observe, "take_snapshot", fake_snapshot)

    async def body(url, backend):
        async with connect(url) as controller:
            await controller.send(json.dumps({"t": "hello", "v": protocol.VERSION, "token": TOKEN}))
            assert (await recv_until(controller, "welcome"))["role"] == "control"
            async with connect(url) as viewer:
                await viewer.send(json.dumps(
                    {"t": "hello", "v": protocol.VERSION, "token": TOKEN, "role": "view"}))
                assert (await recv_until(viewer, "welcome"))["role"] == "view"
                await viewer.send(json.dumps({"t": "observe"}))
                assert (await recv_until(viewer, "observed"))["count"] == 1
                await viewer.send(json.dumps({"t": "invoke", "tag": "e1"}))
                got = await recv_until(viewer, "error")
                assert got["message"] == "視聴モードでは、この操作はできません"

    asyncio.run(run_with_server(body))
