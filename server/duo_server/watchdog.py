"""見張り役: プロセスが静かに回り続ける事故を、ログで捕まえるための仕込み。

2026-12-15、ui-pc のサーバーが、接続もないのに約16時間にわたって
1スレッドを回し続けた（累計 57,322 CPU秒）。その間、ログには起動の
1行しか残らず、どこで固まったか分からなかった。同じことが起きても
原因を特定できるよう、30秒ごとに CPU の増え方とイベントループの
遅れを記録し、CPU が回り続けていたら全スレッドのスタックを
duo_stacks.log に書き出す。
"""
from __future__ import annotations

import asyncio
import faulthandler
import logging
import threading
import time
from pathlib import Path

log = logging.getLogger(__name__)

INTERVAL_SEC = 30
# 30秒の間に CPU を 15秒分より多く使っていたら「回り続けている」とみなす。
# 映像の読み書きは Python 側でも軽く、通常はここまで行かない
# （エンコード本体は別プロセスの ffmpeg が担当する）。
SPIN_CPU_SEC = 15
STACK_INTERVAL_SEC = 600  # スタックの書き出しは最大で10分に1回まで
STACK_PATH = Path(__file__).resolve().parent.parent / "duo_stacks.log"


async def _probe() -> None:
    return None


def _loop_lag(loop: asyncio.AbstractEventLoop) -> float:
    """イベントループに空の処理を頼み、実行されるまでの遅れ（秒）を返す。
    5秒待っても実行されなければ -1（ループが何かで塞がれている）。"""
    t0 = time.monotonic()
    try:
        asyncio.run_coroutine_threadsafe(_probe(), loop).result(timeout=5)
    except Exception:
        return -1.0
    return time.monotonic() - t0


def _dump_stacks(reason: str) -> None:
    try:
        with open(STACK_PATH, "a", encoding="utf-8") as f:
            f.write(f"\n===== {time.strftime('%Y-%m-%d %H:%M:%S')} {reason} =====\n")
            faulthandler.dump_traceback(file=f)
    except OSError:
        log.exception("スタックを書き出せませんでした")


def _watch(loop: asyncio.AbstractEventLoop) -> None:
    last_cpu = time.process_time()
    last_stack = 0.0
    while True:
        time.sleep(INTERVAL_SEC)
        now_cpu = time.process_time()
        delta = now_cpu - last_cpu
        last_cpu = now_cpu
        lag = _loop_lag(loop)
        log.info("見張り: CPU +%0.1f秒/%d秒, ループ遅れ %s", delta, INTERVAL_SEC,
                 "5秒以上" if lag < 0 else f"{lag:.3f}秒")
        if delta > SPIN_CPU_SEC and time.monotonic() - last_stack > STACK_INTERVAL_SEC:
            last_stack = time.monotonic()
            log.warning("CPU が回り続けています（%0.1f秒/%d秒）。スタックを書き出します", delta, INTERVAL_SEC)
            _dump_stacks(f"CPU +{delta:.1f}s in {INTERVAL_SEC}s")


def start(loop: asyncio.AbstractEventLoop) -> None:
    threading.Thread(target=_watch, args=(loop,), daemon=True, name="duo-watchdog").start()
    log.info("見張りを開始しました（%d秒ごと）", INTERVAL_SEC)
