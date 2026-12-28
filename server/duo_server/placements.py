"""Write-ahead record for window changes. Only the same surviving native window may be restored."""
from __future__ import annotations

import json
import logging
import os
from pathlib import Path
import secrets
import tempfile
import threading

log = logging.getLogger(__name__)


class PlacementStore:
    def __init__(self, backend, path: Path | None):
        self.backend, self.path = backend, path
        self.rows: dict[int, dict] = {}
        self._lock = threading.RLock()
        self._claim = None
        self._loaded = path is None

    def _load(self):
        if self._loaded:
            return
        path = self.path
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        # One server owns this per-user desktop journal, even if two different ports are used.
        # The OS releases its lock on exit; the separate lock file remains stable across replace().
        if self._claim is None:
            f = path.with_suffix(".lock").open("a+b")
            try:
                if os.name == "nt":
                    import msvcrt
                    f.seek(0)
                    msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
                else:
                    import fcntl
                    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BaseException:
                f.close()
                raise
            self._claim = f
        try:
            raw = path.read_bytes()
        except FileNotFoundError:
            self._loaded = True
            return
        data = json.loads(raw)
        if data.get("version") != 1 or not isinstance(data.get("windows"), dict):
            raise ValueError("unrecognized placement journal")
        rows = {}
        for id_str, row in data["windows"].items():
            wid = int(id_str)
            if not (wid > 0 and type(row["mark"]) is int and row["mark"] > 0
                    and type(row["virtual"]) is bool and isinstance(row["placement"], dict)):
                raise ValueError("invalid window placement")
            rows[wid] = row
        self.rows, self._loaded = rows, True

    def _save(self, rows):
        path = self.path
        if path:
            if rows:
                with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                                 prefix="placement-", delete=False) as f:
                    temp = Path(f.name)
                    try:
                        json.dump({"version": 1, "windows": rows}, f, separators=(",", ":"))
                        f.flush()
                        os.fsync(f.fileno())
                    except BaseException:
                        f.close()
                        temp.unlink(missing_ok=True)
                        raise
                try:
                    os.replace(temp, path)
                finally:
                    temp.unlink(missing_ok=True)
            else:
                path.unlink(missing_ok=True)
        self.rows = rows

    def change(self, wid, virtual, change):
        """Save the first placement before any ShowWindow/SetWindowPos, including a failed attempt."""
        with self._lock:
            try:
                self._load()
                row = self.rows.get(wid)
                mark = self.backend.placement_mark(wid)
                if row and mark == row["mark"]:
                    if virtual and not row["virtual"]:
                        self._save({**self.rows, wid: {**row, "virtual": True}})
                else:
                    # We hold the journal's exclusive process lock. A marker without a matching
                    # durable row can survive a crash BEFORE _save, but no move happened yet.
                    # Replace it; an existing receipt for a different marker never applies here.
                    mark = secrets.randbelow(0x7ffffffe) + 1
                    if not self.backend.mark_placement(wid, mark):
                        return False
                    try:
                        placement = self.backend.window_placement(wid)
                        if placement is None or self.backend.placement_mark(wid) != mark:
                            self.backend.unmark_placement(wid, mark)
                            return False
                        self._save({**self.rows, wid: {"mark": mark, "placement": placement, "virtual": virtual}})
                    except Exception:
                        self.backend.unmark_placement(wid, mark)
                        raise
                if self.backend.placement_mark(wid) != mark:
                    return False
                return change()
            except (OSError, ValueError, TypeError, KeyError, AttributeError) as exc:
                log.warning("元のウィンドウ配置を確保できないため変更しません: %s", exc)
                return False

    def restore(self):
        with self._lock:
            result = []
            try:
                self._load()
                remain = dict(self.rows)
                for wid, row in self.rows.items():
                    try:
                        if self.backend.placement_mark(wid) == row["mark"]:
                            if not self.backend.restore_window(wid, row["placement"]):
                                continue  # access denied or transient error: try again later
                            self.backend.unmark_placement(wid, row["mark"])
                            result.append(wid)
                        del remain[wid]  # handle gone/reused, or restored
                    except Exception as exc:
                        log.warning("ウィンドウ %s の配置を復元できません: %s", wid, exc)
                if remain != self.rows:
                    self._save(remain)
            except (OSError, ValueError, TypeError, KeyError, AttributeError) as exc:
                log.warning("ウィンドウ配置の復元記録を更新できません: %s", exc)
            return result

    def virtual_windows(self):
        with self._lock:
            return [wid for wid, row in self.rows.items() if row["virtual"]]

    def close(self):
        with self._lock:
            if self._claim:
                self._claim.close()
                self._claim = None
                self._loaded = False
