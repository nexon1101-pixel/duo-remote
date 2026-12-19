#!/usr/bin/env python3
"""DuoRemote のヘッドレスクライアント。AI エージェントが、画面を見て操作するためのもの。

サーバー（Windows の duo_server）につなぎ、映像を受けて、頼まれたときに PNG の
スナップショットとして書き出す。操作（マウス・キー・文字）も送れる。

標準入出力が JSON の行ごとのやり取りになる（1行送ると、1行返る）。

  起動すると: {"ready": true, "role": "control", "w": 1920, "h": 1080, ...}
  コマンド:   {"cmd": "shot", "path": "/tmp/shot.png"}
              {"cmd": "click", "x": 0.5, "y": 0.5}
              {"cmd": "move", "x": 0.5, "y": 0.5} / {"cmd": "button", "b": "left", "d": "down"}
              {"cmd": "drag", "x1": 0.2, "y1": 0.2, "x2": 0.6, "y2": 0.2}
              {"cmd": "scroll", "dx": 0, "dy": -3} / {"cmd": "sscroll", "dy": -3, "steps": 6}（滑らかに割って送る）
              {"cmd": "key", "vk": 13}            （d を省略すると押して離す。hold で押している秒数）
              {"cmd": "chord", "keys": ["ctrl", "v"]}  （修飾キーを押さえたまま最後のキーを押す）
              {"cmd": "text", "s": "こんにちは"}
              {"cmd": "windows"} / {"cmd": "bring", "id": 123}（窓を仮想画面に持ってきて前に出す）
              {"cmd": "mode", "mode": "window", "id": 123} / {"cmd": "mode", "mode": "screen"}
              {"cmd": "quality", "max_height": 0, "fps": 15, "bitrate": 8000}（0 は元の大きさ）
              {"cmd": "clip"} / {"cmd": "clipset", "s": "貼る文字"} / {"cmd": "ping"} / {"cmd": "info"}
              {"cmd": "observe"}（画面の部品の一覧を文章で。path でファイルにも書く）
              {"cmd": "invoke", "tag": "e1"}（observe のタグの部品を動かす）
              {"cmd": "takeover"}（視聴に回されたとき、操作を引き継ぐ）
              {"cmd": "peek", "x": 0.5, "y": 0.5}  （入力欄を全選択＋コピーして中身を読み、クリップボードは元に戻す）
              {"cmd": "send", "path": "/tmp/a.txt"}（PC の Downloads\\DuoRemote へ送る。to_clipboard も可）
              {"cmd": "pull", "dir": "/tmp"}（PC のクリップボードのファイル／画像を受け取る。文字なら文字で返す）
              {"cmd": "quit"}
  返事:       {"ok": true, ...}（"id" を付けると、そのまま返す）

トークンは引数に書かない。設定ファイル（既定 ~/.config/duo-client/config.json）か、
環境変数 DUO_TOKEN から読む。設定ファイルは、接続先を名前で選ぶプロファイル形式:

  {"profiles": {"main-pc": {"host": ..., "port": 8765, "token": ...},
                "ui-pc":   {"host": ..., "port": 8765, "token": ...}},
   "default": "main-pc"}

--profile で選ぶ（省略時は default、無ければ唯一のプロファイル）。--list-profiles で
一覧（トークンは出さない）。旧形式の {"host": ..., "port": ..., "token": ...} も、
名前なしの単一プロファイルとしてそのまま読める。--host / --port はプロファイルの値より優先。

ワンショット実行: --run '{"cmd": "ping"}' のようにコマンドを引数で渡すと、接続して
実行し、切って終わる（複数指定可、常駐しない）。失敗したら理由を必ず文章で返す。
Tailscale 越しは --tailscale（HTTPS_PROXY のポートを 3130 に変えた CONNECT プロキシを使う）。
"""
from __future__ import annotations

import argparse
import asyncio
import json
import os
import shutil
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path

# 映像フレームの先頭（server/duo_server/protocol.py と同じ取り決め）
FRAME_HEADER = struct.Struct(">BI")
FLAG_KEYFRAME = 0x01
FLAG_AUDIO = 0x02
FLAG_FILE = 0x04

MAX_BUFFER_BYTES = 16 * 1024 * 1024  # キーフレームからの蓄えの上限


def find_ffmpeg() -> str:
    exe = shutil.which("ffmpeg")
    if exe:
        return exe
    try:
        import imageio_ffmpeg

        return imageio_ffmpeg.get_ffmpeg_exe()
    except Exception:
        raise RuntimeError("ffmpeg が見つかりません（PATH か imageio-ffmpeg が必要です）")


class FrameBuffer:
    """最後のキーフレームからの映像を蓄える。スナップショットは、ここを丸ごとデコードする。"""

    def __init__(self) -> None:
        self._units: list[bytes] = []
        self._bytes = 0
        self.last_frame_at = 0.0
        self.frames = 0

    def add(self, keyframe: bool, payload: bytes) -> None:
        if keyframe:
            self._units = [payload]
            self._bytes = len(payload)
        else:
            if not self._units:
                return  # キーフレームがまだ無い
            self._units.append(payload)
            self._bytes += len(payload)
            if self._bytes > MAX_BUFFER_BYTES:
                self._units = []
                self._bytes = 0
        self.last_frame_at = time.monotonic()
        self.frames += 1

    def data(self) -> bytes:
        return b"".join(self._units)

    def age_ms(self) -> int | None:
        if not self.last_frame_at:
            return None
        return int((time.monotonic() - self.last_frame_at) * 1000)


def decode_snapshot(ffmpeg: str, h264: bytes, out_path: str) -> tuple[int, int]:
    """H.264 の蓄えをデコードして、最後のフレームを PNG にする。(幅, 高さ) を返す。"""
    proc = subprocess.run(
        [ffmpeg, "-v", "error", "-f", "h264", "-i", "pipe:", "-update", "1", "-y", out_path],
        input=h264, capture_output=True, timeout=30,
    )
    path = Path(out_path)
    if proc.returncode != 0 or not path.exists():
        raise RuntimeError(f"映像をデコードできませんでした: {proc.stderr.decode(errors='replace')[:300]}")
    head = path.read_bytes()[:24]
    if head[:8] != b"\x89PNG\r\n\x1a\n":
        raise RuntimeError("PNG ではない出力が返りました")
    w, h = struct.unpack(">II", head[16:24])
    return w, h


def describe_error(e: BaseException) -> str:
    """例外を、必ず中身のある文章にする（空のエラーで返さない）。

    TimeoutError は str() が空、接続拒否も文脈なしでは原因が分からないので、
    種類ごとに「何が起きたか」を言葉にする。
    """
    if isinstance(e, asyncio.TimeoutError):
        return "時間切れです（返事が来ませんでした）"
    if isinstance(e, ConnectionRefusedError):
        return f"接続を断られました（{e.strerror or str(e) or 'ConnectionRefusedError'}）"
    if isinstance(e, ConnectionError) and str(e):
        return str(e)
    if isinstance(e, RuntimeError) and str(e):
        return str(e)
    if isinstance(e, OSError):
        text = e.strerror or str(e) or e.__class__.__name__
        return f"通信できませんでした（{text}）"
    name = e.__class__.__name__
    text = str(e)
    # websockets の切断は、コードと理由を拾うと原因が見える
    code = getattr(e, "code", None)
    reason = getattr(e, "reason", None)
    if code is not None and "ConnectionClosed" in name:
        return f"サーバーに切断されました（コード {code}" + (f"、理由: {reason}" if reason else "") + "）"
    status = getattr(e, "status_code", None) or getattr(getattr(e, "response", None), "status_code", None)
    if status is not None and "InvalidStatus" in name:
        return f"サーバーに応答を断られました（HTTP {status}）"
    return f"{name}: {text}" if text else f"{name}（詳細なし）"


class DuoClient:
    def __init__(self, args, token: str) -> None:
        self.args = args
        self.token = token
        self.ws = None
        self.role: str | None = None
        self.welcome: dict = {}
        self.buffer = FrameBuffer()
        self.ffmpeg = find_ffmpeg()
        self._waiters: dict[str, list[asyncio.Future]] = {}
        self.last_notice: str | None = None
        self.last_error: str | None = None
        self.close_detail: str | None = None  # 切断の理由（コードやサーバーの最後のエラー）
        self._file_seq = 0
        # clip_pull で受け取り中のファイル: id → {"name", "size", "mime", "data": bytearray}
        self._pulls: dict[int, dict] = {}

    # --- 接続

    async def connect(self) -> None:
        from websockets.asyncio.client import connect

        proxy = self.args.proxy
        if self.args.tailscale:
            base = os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy") or ""
            if not base:
                raise RuntimeError("--tailscale には HTTPS_PROXY の設定が必要です")
            proxy = base.rsplit(":", 1)[0] + ":3130"
        target = f"{self.args.host}:{self.args.port}"
        uri = f"ws://{target}/"
        try:
            self.ws = await connect(
                uri, proxy=proxy, max_size=1024 * 1024, open_timeout=30,
            )
        except Exception as e:
            raise RuntimeError(f"{target} へ到達できませんでした: {describe_error(e)}") from e
        hello = {
            "t": "hello", "v": 1, "token": self.token,
            "fps": self.args.fps, "max_height": self.args.max_height,
            "bitrate": self.args.bitrate, "codecs": ["h264"],
            "transport": "tcp", "role": self.args.role, "client": "うい",
            # 同じ端末（このクライアント）からのつなぎ直しだと分かるようにする識別子。
            # サーバーは、前の接続が残っていても置き換えて、視聴に回さない
            "device": "agent-vm",
        }
        try:
            await self.ws.send(json.dumps(hello))
        except Exception as e:
            raise RuntimeError(f"hello を送れませんでした: {describe_error(e)}") from e
        self._recv_task = asyncio.create_task(self._receive_loop())
        try:
            welcome = await self._wait_for("welcome", timeout=30)
        except Exception as e:
            detail = describe_error(e)
            if isinstance(e, asyncio.TimeoutError):
                detail = "welcome が 30 秒以内に来ませんでした（ready タイムアウト）"
            extra = ""
            if self.last_error and self.last_error not in detail:
                extra = f"（サーバーの返事: {self.last_error}）"
            raise RuntimeError(f"{target} は ready になりませんでした: {detail}{extra}") from e
        self.welcome = welcome
        self.role = welcome.get("role")

    async def close(self) -> None:
        if self.ws is not None:
            await self.ws.close()
        if getattr(self, "_recv_task", None) is not None:
            self._recv_task.cancel()

    # --- 受け取り

    async def _receive_loop(self) -> None:
        try:
            async for raw in self.ws:
                if isinstance(raw, bytes):
                    self._handle_bytes(raw)
                    continue
                self._handle_text(raw)
        except Exception:
            pass
        finally:
            # 切れたら、返事待ちの全員を待たせ続けず、理由つきで失敗させる
            detail = ""
            if self.ws is not None:
                code = getattr(self.ws, "close_code", None)
                reason = getattr(self.ws, "close_reason", None)
                if code is not None:
                    detail = f"コード {code}" + (f"、理由: {reason}" if reason else "")
            if self.last_error:
                detail = (detail + "／" if detail else "") + f"サーバーの返事: {self.last_error}"
            self.close_detail = detail or None
            self._fail_waiters()

    def _fail_waiters(self) -> None:
        exc = ConnectionError(f"サーバーとの接続が切れました（{self.close_detail or '理由は不明です'}）")
        for waiters in self._waiters.values():
            for fut in waiters:
                if not fut.done():
                    fut.set_exception(exc)
        self._waiters.clear()

    def _handle_bytes(self, raw: bytes) -> None:
        if len(raw) < FRAME_HEADER.size:
            return
        flags, ident = FRAME_HEADER.unpack_from(raw)
        if flags & FLAG_FILE:
            item = self._pulls.get(ident)
            if item is not None:
                item["data"] += raw[FRAME_HEADER.size:]
            return
        if flags & FLAG_AUDIO:
            return  # 音は、今は使わない
        self.buffer.add(bool(flags & FLAG_KEYFRAME), raw[FRAME_HEADER.size:])

    def _handle_text(self, raw: str) -> None:
        try:
            msg = json.loads(raw)
        except ValueError:
            return
        if not isinstance(msg, dict):
            return
        t = msg.get("t")
        if t == "notice":
            self.last_notice = msg.get("message")
        elif t == "error":
            self.last_error = msg.get("message")
        elif t == "role":
            self.role = msg.get("role")  # takeover で役割が変わったとき
        elif t == "file_begin":
            self._pulls[msg.get("id")] = {
                "name": msg.get("name") or "file",
                "size": msg.get("size"),
                "mime": msg.get("mime"),
                "data": bytearray(),
            }
        for fut in self._waiters.pop(t, []):
            if not fut.done():
                fut.set_result(msg)

    async def _wait_for(self, t: str, timeout: float) -> dict:
        fut = asyncio.get_running_loop().create_future()
        self._waiters.setdefault(t, []).append(fut)
        try:
            return await asyncio.wait_for(fut, timeout)
        finally:
            waiters = self._waiters.get(t, [])
            if fut in waiters:
                waiters.remove(fut)

    async def _wait_reply(self, t: str, timeout: float, timeout_message: str) -> dict:
        """成功の返事（t）か、error のどちらか先に来た方で進む。error なら、その文で失敗にする。"""
        loop = asyncio.get_running_loop()
        ok_fut, err_fut = loop.create_future(), loop.create_future()
        self._waiters.setdefault(t, []).append(ok_fut)
        self._waiters.setdefault("error", []).append(err_fut)
        self.last_error = None
        done, _pending = await asyncio.wait(
            {ok_fut, err_fut}, timeout=timeout, return_when=asyncio.FIRST_COMPLETED,
        )
        for fut in (ok_fut, err_fut):
            if not fut.done():
                fut.cancel()
                for lst in self._waiters.values():
                    if fut in lst:
                        lst.remove(fut)
        if not done:
            raise RuntimeError(self.last_error or timeout_message)
        if err_fut in done:
            raise RuntimeError(err_fut.result().get("message") or timeout_message)
        return ok_fut.result()

    async def _send(self, msg: dict) -> None:
        await self.ws.send(json.dumps(msg, ensure_ascii=False))

    async def _send_bytes(self, data: bytes) -> None:
        await self.ws.send(data)

    # --- コマンド

    async def cmd_shot(self, cmd: dict) -> dict:
        path = cmd.get("path") or "/tmp/duo-shot.png"
        deadline = time.monotonic() + float(cmd.get("wait", 5))
        while not self.buffer.data():
            if time.monotonic() > deadline:
                raise RuntimeError("映像がまだ届いていません")
            await asyncio.sleep(0.05)
        w, h = await asyncio.to_thread(decode_snapshot, self.ffmpeg, self.buffer.data(), path)
        return {"path": path, "w": w, "h": h, "age_ms": self.buffer.age_ms(), "frames": self.buffer.frames}

    async def run_command(self, cmd: dict) -> dict:
        name = cmd.get("cmd")
        if name == "shot":
            return await self.cmd_shot(cmd)
        if name == "move":
            await self._send({"t": "move", "x": cmd["x"], "y": cmd["y"]})
            return {}
        if name == "click":
            x, y = cmd["x"], cmd["y"]
            b = cmd.get("b", "left")
            await self._send({"t": "button", "b": b, "d": "down", "x": x, "y": y})
            await self._send({"t": "button", "b": b, "d": "up"})
            return {}
        if name == "button":
            b, d = cmd.get("b", "left"), cmd.get("d")
            if b not in ("left", "right", "middle"):
                raise RuntimeError(f"ボタンの指定が違います: {b!r}（left / right / middle）")
            if d not in ("down", "up"):
                raise RuntimeError(f"d には down か up を書いてください: {d!r}")
            msg = {"t": "button", "b": b, "d": d}
            if "x" in cmd and "y" in cmd:
                msg["x"], msg["y"] = cmd["x"], cmd["y"]
            await self._send(msg)
            return {}
        if name == "drag":
            x1, y1, x2, y2 = (float(cmd[f]) for f in ("x1", "y1", "x2", "y2"))
            b = cmd.get("b", "left")
            if b not in ("left", "right", "middle"):
                raise RuntimeError(f"ボタンの指定が違います: {b!r}（left / right / middle）")
            steps = max(2, int(cmd.get("steps", 12)))
            await self._send({"t": "move", "x": x1, "y": y1})
            await asyncio.sleep(0.05)
            await self._send({"t": "button", "b": b, "d": "down", "x": x1, "y": y1})
            await asyncio.sleep(0.05)
            for i in range(1, steps + 1):
                t = i / steps
                await self._send({"t": "move", "x": x1 + (x2 - x1) * t, "y": y1 + (y2 - y1) * t})
                await asyncio.sleep(0.02)
            await self._send({"t": "button", "b": b, "d": "up", "x": x2, "y": y2})
            return {}
        if name == "scroll":
            await self._send({"t": "scroll", "dx": cmd.get("dx", 0), "dy": cmd.get("dy", 0)})
            return {}
        if name == "sscroll":
            dx, dy = float(cmd.get("dx", 0)), float(cmd.get("dy", 0))
            steps = max(1, int(cmd.get("steps", 6)))
            for _ in range(steps):
                await self._send({"t": "scroll", "dx": dx / steps, "dy": dy / steps})
                await asyncio.sleep(0.04)
            return {}
        if name == "key":
            key = resolve_key(cmd["key"]) if "key" in cmd else {k: cmd[k] for k in ("vk", "sc") if k in cmd}
            if not key:
                raise RuntimeError("vk / sc / key のどれかでキーを指定してください")
            if "d" in cmd:
                if cmd["d"] not in ("down", "up"):
                    raise RuntimeError(f"d には down か up を書いてください: {cmd['d']!r}")
                await self._send({"t": "key", **key, "d": cmd["d"]})
            else:
                await self._send({"t": "key", **key, "d": "down"})
                hold = float(cmd.get("hold", 0))
                if hold > 0:
                    await asyncio.sleep(hold)
                await self._send({"t": "key", **key, "d": "up"})
            return {}
        if name == "chord":
            raw = cmd.get("keys")
            if not raw and "vk" in cmd:
                raw = [*(cmd.get("mods") or []), cmd["vk"]]
            if not raw or len(raw) < 2:
                raise RuntimeError("chord には keys に2つ以上のキー（最後が押すキー）が要ります")
            keys = [resolve_key(k) for k in raw]
            for k in keys[:-1]:
                await self._send({"t": "key", **k, "d": "down"})
                await asyncio.sleep(0.06)
            await self._send({"t": "key", **keys[-1], "d": "down"})
            await asyncio.sleep(0.05)
            await self._send({"t": "key", **keys[-1], "d": "up"})
            for k in reversed(keys[:-1]):
                await asyncio.sleep(0.03)
                await self._send({"t": "key", **k, "d": "up"})
            return {}
        if name == "text":
            await self._send({"t": "text", "s": cmd["s"]})
            return {}
        if name == "windows":
            await self._send({"t": "list_windows"})
            msg = await self._wait_for("windows", timeout=10)
            return {"list": msg.get("list", [])}
        if name == "clip":
            await self._send({"t": "clip_get"})
            msg = await self._wait_for("clip", timeout=10)
            return {"s": msg.get("s", "")}
        if name == "clipset":
            await self._send({"t": "clip_set", "s": cmd["s"]})
            return {}
        if name == "observe":
            # 画面の部品の一覧を文章で取る（スクリーンショットの代わり）。
            # path を付けると、その文章をファイルにも書く
            await self._send({"t": "observe"})
            msg = await self._wait_reply("observed", timeout=30,
                                         timeout_message="部品の一覧が返りませんでした（時間切れ）")
            out = {
                "text": msg.get("text", ""), "count": msg.get("count"),
                "bytes": msg.get("bytes"), "truncated": msg.get("truncated"),
                "window": msg.get("window"),
            }
            if cmd.get("path"):
                Path(cmd["path"]).expanduser().write_text(out["text"], encoding="utf-8")
                out["path"] = cmd["path"]
            return out
        if name == "invoke":
            # observe で返ったタグの部品を動かす。サーバーが、実行前に部品が
            # 変わっていないか確かめる（変わっていたら error が返る）
            tag = cmd.get("tag")
            if not isinstance(tag, str) or not tag:
                raise RuntimeError("invoke には tag（observe の e1 など）が要ります")
            await self._send({"t": "invoke", "tag": tag})
            msg = await self._wait_reply("invoked", timeout=30,
                                         timeout_message="実行の返事が来ませんでした（時間切れ）")
            return {"tag": msg.get("tag"), "via": msg.get("via")}
        if name == "peek":
            # 入力欄の中身を読む：今のクリップボードを退避 →（任意でクリックして）全選択＋コピー
            # → クリップボードを読む → 元のクリップボード（文字のときだけ）に戻す。
            # パスワード欄は OS がコピーさせないので読めない。ターミナルでは Ctrl+C が
            # 中断になることがあるので、そういう場所では使わないこと。
            if "x" in cmd and "y" in cmd:
                await self._send({"t": "button", "b": "left", "d": "down", "x": cmd["x"], "y": cmd["y"]})
                await self._send({"t": "button", "b": "left", "d": "up"})
                await asyncio.sleep(0.15)
            await self._send({"t": "clip_get"})
            saved = (await self._wait_for("clip", timeout=10)).get("s", "")
            await self.run_command({"cmd": "chord", "keys": ["ctrl", "a"]})
            await self.run_command({"cmd": "chord", "keys": ["ctrl", "c"]})
            await asyncio.sleep(0.25)
            await self._send({"t": "clip_get"})
            got = (await self._wait_for("clip", timeout=10)).get("s", "")
            if saved:
                await self._send({"t": "clip_set", "s": saved})
            # 選択状態を解除しておく（末尾へ）
            await self._send({"t": "key", "vk": 39, "d": "down"})
            await self._send({"t": "key", "vk": 39, "d": "up"})
            return {"s": got}
        if name == "send":
            src = Path(cmd["path"]).expanduser()
            data = src.read_bytes()
            self._file_seq += 1
            fid = self._file_seq
            put = {
                "t": "file_put", "id": fid,
                "name": cmd.get("name") or src.name, "size": len(data),
            }
            if cmd.get("to_clipboard"):
                put["to_clipboard"] = True
            self.last_error = None
            await self._send(put)
            for i in range(0, len(data), 256 * 1024):
                await self._send_bytes(FRAME_HEADER.pack(FLAG_FILE, fid) + data[i:i + 256 * 1024])
            await self._send({"t": "file_end", "id": fid})
            try:
                saved = await self._wait_for("file_saved", timeout=60)
            except asyncio.TimeoutError:
                raise RuntimeError(self.last_error or "保存の返事が来ませんでした（時間切れ）")
            return {"path": saved.get("path"), "size": len(data)}
        if name == "pull":
            out_dir = Path(cmd.get("dir") or "/tmp").expanduser()
            self.last_error = None
            clip_fut = asyncio.get_running_loop().create_future()
            end_fut = asyncio.get_running_loop().create_future()
            self._waiters.setdefault("clip", []).append(clip_fut)
            self._waiters.setdefault("file_end", []).append(end_fut)
            await self._send({"t": "clip_pull"})
            done, _pending = await asyncio.wait(
                {clip_fut, end_fut}, timeout=60, return_when=asyncio.FIRST_COMPLETED,
            )
            for f in (clip_fut, end_fut):
                if not f.done():
                    f.cancel()
                    for lst in self._waiters.values():
                        if f in lst:
                            lst.remove(f)
            if not done:
                raise RuntimeError(self.last_error or "受け取りが終わりませんでした（時間切れ）")
            if clip_fut in done:
                return {"kind": "text", "s": clip_fut.result().get("s", "")}
            end = end_fut.result()
            item = self._pulls.pop(end.get("id"), None)
            if item is None:
                raise RuntimeError("ファイルの中身を受け取れませんでした")
            name = Path(str(item["name"]).replace("\\", "/")).name or "file"
            dest = out_dir / name
            dest.write_bytes(bytes(item["data"]))
            return {
                "kind": "file", "path": str(dest),
                "size": len(item["data"]), "mime": item["mime"],
            }
        if name == "bring":
            self.last_error = None
            await self._send({"t": "bring", "id": int(cmd["id"])})
            try:
                msg = await self._wait_for("brought", timeout=10)
            except asyncio.TimeoutError:
                raise RuntimeError(self.last_error or "窓を前に出せませんでした（時間切れ）")
            return {"id": msg.get("id"), "title": msg.get("title")}
        if name == "mode":
            msg = {"t": "mode", "mode": cmd["mode"]}
            for f in ("id", "fit_w", "fit_h", "vscale", "to_virtual"):
                if f in cmd:
                    msg[f] = cmd[f]
            self.last_error = None
            await self._send(msg)
            try:
                got = await self._wait_for("mode", timeout=15)
            except asyncio.TimeoutError:
                raise RuntimeError(self.last_error or "表示の範囲を変えられませんでした（時間切れ）")
            # 表示範囲が変わると、前の解像度の蓄えは混ざるので捨てる
            self.buffer = FrameBuffer()
            return {"mode": got.get("mode"), "id": got.get("id"), "name": got.get("name")}
        if name == "quality":
            msg = {"t": "quality"}
            for f in ("fps", "max_height", "bitrate"):
                if f in cmd:
                    msg[f] = cmd[f]
            if len(msg) == 1:
                raise RuntimeError("fps / max_height / bitrate のどれかを指定してください")
            await self._send(msg)
            await asyncio.sleep(0.3)
            self.buffer = FrameBuffer()
            return {}
        if name == "ping":
            n = int(time.monotonic() * 1000) % 100000
            await self._send({"t": "ping", "n": n})
            msg = await self._wait_for("pong", timeout=10)
            return {"n": msg.get("n")}
        if name == "takeover":
            # 視聴に回された接続が、操作を引き継ぐ。サーバーは {"t": "role"} で結果を返す
            if self.role == "control":
                return {"role": self.role}
            await self._send({"t": "takeover"})
            msg = await self._wait_for("role", timeout=10)
            return {"role": msg.get("role")}
        if name == "info":
            return {
                "role": self.role, "welcome": self.welcome,
                "last_notice": self.last_notice, "last_error": self.last_error,
                "frames": self.buffer.frames, "age_ms": self.buffer.age_ms(),
            }
        raise RuntimeError(f"知らないコマンドです: {name!r}")


def emit(obj: dict) -> None:
    print(json.dumps(obj, ensure_ascii=False), flush=True)


# chord や key で使うキーの名前。数（vk）を直接書いてもいい。
KEY_NAMES: dict[str, int] = {
    "ctrl": 17, "lctrl": 162, "rctrl": 163,
    "shift": 16, "lshift": 160, "rshift": 161,
    "alt": 164, "lalt": 164, "ralt": 165,
    "win": 91, "lwin": 91, "rwin": 92,
    "enter": 13, "tab": 9, "esc": 27, "space": 32, "backspace": 8,
    "delete": 46, "insert": 45, "home": 36, "end": 35,
    "pgup": 33, "pgdn": 34,
    "up": 38, "down": 40, "left": 37, "right": 39,
    "capslock": 20, "f1": 112, "f2": 113, "f3": 114, "f4": 115,
    "f5": 116, "f6": 117, "f7": 118, "f8": 119, "f9": 120,
    "f10": 121, "f11": 122, "f12": 123,
}


def resolve_key(k) -> dict:
    """キー指定（vk の数、スキャンコード {"sc": n}、名前）を、送信用の {"vk":…} か {"sc":…} にする。"""
    if isinstance(k, dict):
        out = {f: k[f] for f in ("vk", "sc") if f in k}
        if out:
            return out
        raise RuntimeError(f"キーの指定が読めません: {k!r}")
    if isinstance(k, int):
        return {"vk": k}
    if isinstance(k, str):
        name = k.lower()
        if name in KEY_NAMES:
            return {"vk": KEY_NAMES[name]}
        if len(k) == 1 and k.isalnum():
            return {"vk": ord(k.upper())}
    raise RuntimeError(f"キーの指定が読めません: {k!r}")


def config_profiles(config: dict) -> tuple[dict[str, dict], str | None]:
    """設定を (プロファイル名→中身, 既定の名前) にする。旧形式は名前なしの単一プロファイル扱い。"""
    profiles = config.get("profiles")
    if isinstance(profiles, dict) and profiles:
        return {str(k): (v or {}) for k, v in profiles.items()}, config.get("default")
    flat = {k: config[k] for k in ("host", "port", "token") if k in config}
    return {"default": flat}, "default"


def resolve_target(args, config: dict) -> tuple[str, int, str | None, str]:
    """(host, port, token, プロファイル名) を決める。決められなければ理由つきで RuntimeError。"""
    profiles, default_name = config_profiles(config)
    name = args.profile or default_name
    if name is None:
        if len(profiles) == 1:
            name = next(iter(profiles))
        else:
            raise RuntimeError("接続先が決められません（--profile で選んでください: " + "、".join(profiles) + "）")
    if name not in profiles:
        raise RuntimeError(f"プロファイル '{name}' がありません（あるのは: {'、'.join(profiles)}）")
    prof = profiles[name]
    host = args.host or prof.get("host")
    if not host:
        raise RuntimeError(f"プロファイル '{name}' に host が設定されていません（設定ファイルで host を入れてください）")
    port = args.port or int(prof.get("port") or 8765)
    token = os.environ.get("DUO_TOKEN") or prof.get("token") or config.get("token")
    return str(host), port, token, name


def profile_summaries(config: dict) -> list[dict]:
    profiles, default_name = config_profiles(config)
    return [
        {"name": n, "host": p.get("host"), "port": int(p.get("port") or 8765),
         "default": n == default_name, "has_token": bool(p.get("token") or config.get("token"))}
        for n, p in profiles.items()
    ]


async def run_oneshot(client: DuoClient, raw_cmds: list[str]) -> tuple[list[dict], bool]:
    """--run のコマンド列を順に実行し、(返事の列, 全部成功か) を返す。"""
    replies: list[dict] = []
    all_ok = True
    for raw in raw_cmds:
        try:
            cmd = json.loads(raw)
        except ValueError:
            replies.append({"ok": False, "error": f"--run の JSON が読めませんでした: {raw[:80]!r}"})
            all_ok = False
            continue
        reply: dict = {"ok": True}
        if "id" in cmd:
            reply["id"] = cmd["id"]
        try:
            reply.update(await client.run_command(cmd))
        except Exception as e:
            reply = {"ok": False, "error": describe_error(e)}
            if "id" in cmd:
                reply["id"] = cmd["id"]
            all_ok = False
        replies.append(reply)
    return replies, all_ok


def add_profile(config_path: str, name: str, host: str | None, port: int | None,
                token: str | None, make_default: bool) -> dict:
    """設定ファイルにプロファイルを足す（無ければ作る）。返り値にトークンは含めない。"""
    if not host and not port and not token:
        raise RuntimeError("--host / --port / トークンのどれかは入れてください")
    path = Path(config_path).expanduser()
    config: dict = {}
    if path.exists():
        config = json.loads(path.read_text())
    profiles, effective_default = config_profiles(config)
    entry = dict(profiles.get(name) or {})
    if host:
        entry["host"] = host
    if port:
        entry["port"] = int(port)
    if token:
        entry["token"] = token
    profiles[name] = entry
    config["profiles"] = profiles
    for k in ("host", "port", "token"):
        config.pop(k, None)  # 旧形式のキーはプロファイル側へ寄せたので消す
    if make_default:
        config["default"] = name
    elif not config.get("default") and effective_default:
        config["default"] = effective_default  # 旧形式の既定（名前なし単一）はそのまま既定に残す
    elif not config.get("default"):
        config["default"] = name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(config, ensure_ascii=False, indent=2) + "\n")
    try:
        path.chmod(0o600)
    except OSError:
        pass
    return {"added": name, "host": entry.get("host"), "port": int(entry.get("port") or 8765),
            "has_token": bool(entry.get("token")), "default": config.get("default") == name}


async def check_one(args, config: dict, name: str) -> dict:
    """1プロファイルに view でつないで ping まで試し、結果を dict で返す。"""
    import argparse as _ap

    sub = _ap.Namespace(**vars(args))
    sub.profile = name
    sub.role = "view"
    started = time.monotonic()
    try:
        host, port, token, _ = resolve_target(sub, config)
        sub.host, sub.port = host, port
        if not token:
            raise RuntimeError("トークンがありません")
        client = DuoClient(sub, token)
        try:
            await asyncio.wait_for(client.connect(), timeout=45)
            pong = await asyncio.wait_for(client.run_command({"cmd": "ping"}), timeout=15)
        finally:
            await client.close()
        return {"profile": name, "host": host, "port": port, "ok": True,
                "role": client.role, "ms": int((time.monotonic() - started) * 1000), "n": pong.get("n")}
    except Exception as e:
        return {"profile": name, "ok": False, "error": describe_error(e),
                "ms": int((time.monotonic() - started) * 1000)}


def load_config(path: str) -> dict:
    config_path = Path(path).expanduser()
    if config_path.exists():
        return json.loads(config_path.read_text())
    return {}


async def amain(args) -> int:
    config = load_config(args.config)
    if args.check:
        profiles, _ = config_profiles(config)
        names = [args.profile] if args.profile else list(profiles)
        all_ok = True
        for name in names:
            result = await check_one(args, config, name)
            all_ok = all_ok and bool(result.get("ok"))
            emit({"check": result})
        return 0 if all_ok else 1
    try:
        args.host, args.port, token, profile = resolve_target(args, config)
    except Exception as e:
        emit({"ready": False, "error": describe_error(e)})
        return 2
    if not token:
        emit({"ready": False, "error": "トークンがありません（設定ファイルか DUO_TOKEN で渡してください）",
              "profile": profile, "host": args.host, "port": args.port})
        return 2

    client = DuoClient(args, token)
    try:
        await client.connect()
    except Exception as e:
        emit({"ready": False, "error": f"接続できませんでした: {describe_error(e)}",
              "profile": profile, "host": args.host, "port": args.port})
        return 1
    emit({
        "ready": True, "role": client.role, "profile": profile,
        "host": args.host, "port": args.port,
        "w": client.welcome.get("w"), "h": client.welcome.get("h"),
        "codec": client.welcome.get("codec"),
        "demoted": args.role == "control" and client.role == "view",
    })

    if args.run is not None:
        try:
            replies, all_ok = await run_oneshot(client, args.run)
            for reply in replies:
                emit(reply)
        finally:
            await client.close()
        return 0 if all_ok else 3

    queue: asyncio.Queue = asyncio.Queue()
    loop = asyncio.get_running_loop()

    def read_stdin() -> None:
        for line in sys.stdin:
            loop.call_soon_threadsafe(queue.put_nowait, line)
        loop.call_soon_threadsafe(queue.put_nowait, None)

    threading.Thread(target=read_stdin, daemon=True).start()
    try:
        while True:
            # 長く何も頼まれなければ、自分から切って終わる。操作の枠を握ったまま
            # 残り続けないため（サーバー側の無操作タイムアウトと同じ 10 分）
            try:
                line = await asyncio.wait_for(queue.get(), timeout=600)
            except asyncio.TimeoutError:
                emit({"ok": True, "bye": True, "reason": "しばらく何もなかったので、接続を切りました"})
                break
            if line is None:
                break
            line = line.strip()
            if not line:
                continue
            try:
                cmd = json.loads(line)
            except ValueError:
                emit({"ok": False, "error": "JSON として読めませんでした"})
                continue
            if cmd.get("cmd") == "quit":
                emit({"ok": True, "bye": True})
                break
            reply: dict = {"ok": True}
            if "id" in cmd:
                reply["id"] = cmd["id"]
            try:
                reply.update(await client.run_command(cmd))
            except Exception as e:
                reply = {"ok": False, "error": describe_error(e)}
                if "id" in cmd:
                    reply["id"] = cmd["id"]
            emit(reply)
    finally:
        await client.close()
    return 0


def main() -> None:
    parser = argparse.ArgumentParser(description="DuoRemote ヘッドレスクライアント")
    parser.add_argument("--config", default="~/.config/duo-client/config.json")
    parser.add_argument("--profile", default=None, help="設定ファイルのプロファイル名（例: main-pc / ui-pc）")
    parser.add_argument("--list-profiles", action="store_true", help="プロファイルの一覧を出して終わる（トークンは出さない）")
    parser.add_argument("--check", action="store_true", help="プロファイルごとに接続と ping を試して結果を出して終わる（--profile で1つだけも可）")
    parser.add_argument("--add-profile", default=None, metavar="NAME", help="プロファイルを設定ファイルへ登録して終わる（--host/--port/--token と併用）")
    parser.add_argument("--token", default=None, help="--add-profile で登録するトークン（環境変数 DUO_TOKEN でも可）")
    parser.add_argument("--make-default", action="store_true", help="--add-profile で、そのプロファイルを既定にする")
    parser.add_argument("--run", action="append", default=None, metavar="JSON",
                        help="ワンショット実行: 接続してこのコマンドを実行し、切って終わる（複数指定可）")
    parser.add_argument("--host", default=None)
    parser.add_argument("--port", type=int, default=None)
    parser.add_argument("--role", choices=("control", "view"), default="control")
    parser.add_argument("--fps", type=int, default=10)
    parser.add_argument("--max-height", type=int, default=720)
    parser.add_argument("--bitrate", type=int, default=2500)
    parser.add_argument("--proxy", default=None, help="HTTP CONNECT プロキシの URL")
    parser.add_argument("--tailscale", action="store_true", help="HTTPS_PROXY のポートを 3130 に変えて使う")
    args = parser.parse_args()
    if args.list_profiles:
        emit({"profiles": profile_summaries(load_config(args.config))})
        raise SystemExit(0)
    if args.add_profile:
        try:
            summary = add_profile(
                args.config, args.add_profile, args.host, args.port,
                args.token or os.environ.get("DUO_TOKEN"), args.make_default,
            )
        except Exception as e:
            emit({"added": None, "error": describe_error(e)})
            raise SystemExit(2)
        emit(summary)
        raise SystemExit(0)
    raise SystemExit(asyncio.run(amain(args)))


if __name__ == "__main__":
    main()
