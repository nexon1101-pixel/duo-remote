"""画面の部品の一覧（UI Automation）を、文章で返す。

スクリーンショット（画像）は、エージェントが読むには大きく、毎回送ると
トークンの消費も大きい。代わりに、画面の部品を短いタグ（e1、e2、…）付きの
文章で返す。操作（invoke）は、直前の observe で返したタグに対してだけ動き、
実行の直前に、要素がまだ同じ（名前と位置）かを確かめる。変わっていたら、
押さずにエラーで返す（praefectus の fence の考え方を、簡単にしたもの）。

Windows の UI Automation を comtypes 経由で使う。Windows 以外では使えない。
"""
from __future__ import annotations

import sys
from dataclasses import dataclass, field
from typing import Any, Callable

MAX_DEPTH = 8  # たどる深さの上限
MAX_ELEMENTS = 300  # 返す部品の数の上限
MAX_NAME = 80  # 名前の長さの上限（文字）
MAX_VALUE = 60  # 値の長さの上限（文字）
RECT_TOLERANCE = 2  # fence で、位置のずれとして許すピクセル数

# UI Automation のコントロール種別（数値）→ 短い名前
CONTROL_TYPES = {
    50000: "Button", 50001: "Calendar", 50002: "CheckBox", 50003: "ComboBox",
    50004: "Edit", 50005: "Hyperlink", 50006: "Image", 50007: "ListItem",
    50008: "List", 50009: "Menu", 50010: "MenuBar", 50011: "MenuItem",
    50012: "ProgressBar", 50013: "RadioButton", 50014: "ScrollBar",
    50015: "Slider", 50016: "Spinner", 50017: "StatusBar", 50018: "Tab",
    50019: "TabItem", 50020: "Text", 50021: "ToolBar", 50022: "ToolTip",
    50023: "Tree", 50024: "TreeItem", 50025: "Custom", 50026: "Group",
    50027: "Thumb", 50028: "DataGrid", 50029: "DataItem", 50030: "Document",
    50031: "SplitButton", 50032: "Window", 50033: "Pane", 50034: "Header",
    50035: "HeaderItem", 50036: "Table", 50037: "TitleBar", 50038: "Separator",
}

UIA_INVOKE_PATTERN = 10000
UIA_VALUE_PATTERN = 10002


class ObserveError(Exception):
    """要素の一覧が取れなかった、または invoke を止めた理由。"""


@dataclass
class Node:
    """文章にする部品1つ。"""
    tag: str
    depth: int
    control_type: str
    name: str
    rect: tuple[int, int, int, int]  # (x, y, 幅, 高さ)
    value: str | None = None
    offscreen: bool = False


@dataclass
class Record:
    """invoke のためにサーバー側に残す、部品の記録。element は COM の参照。"""
    tag: str
    name: str
    control_type: int
    rect: tuple[int, int, int, int]
    offscreen: bool = False
    element: Any = None


@dataclass
class Snapshot:
    title: str
    text: str
    records: dict[str, Record] = field(default_factory=dict)
    truncated: bool = False  # 上限で打ち切ったか（理由は文章の末尾に出る）


def _short(text: str | None, limit: int) -> str:
    """1行に収める。改行は空白にし、長すぎたら切る。"""
    if not text:
        return ""
    text = " ".join(str(text).split())
    return text if len(text) <= limit else text[: limit - 1] + "…"


def format_snapshot(title: str, nodes: list[Node], truncated: str | None) -> str:
    """部品の並びを、タグ付きの文章にする。truncated は、打ち切りの理由（"elements" か "depth"）。"""
    lines = [f"# window: {_short(title, 120) or '(no title)'} ({len(nodes)} elements)"]
    for n in nodes:
        x, y, w, h = n.rect
        line = f"{'  ' * n.depth}{n.tag} {n.control_type} \"{_short(n.name, MAX_NAME)}\" [{x},{y} {w}x{h}]"
        if n.value:
            line += f" = \"{_short(n.value, MAX_VALUE)}\""
        if n.offscreen:
            line += " (offscreen)"
        lines.append(line)
    if truncated == "elements":
        lines.append(f"# truncated: element cap ({MAX_ELEMENTS})")
    elif truncated == "depth":
        lines.append(f"# truncated: depth cap ({MAX_DEPTH}) below some elements")
    return "\n".join(lines)


def matches(stored: Record, name: str, control_type: int, rect: tuple[int, int, int, int]) -> bool:
    """fence の照合。今の要素が、observe のときの記録と同じと言えるか。"""
    if name != stored.name or control_type != stored.control_type:
        return False
    return all(abs(a - b) <= RECT_TOLERANCE for a, b in zip(rect, stored.rect))


# --- Windows（UI Automation）の実装

def _ptr_ok(ptr: Any) -> bool:
    """COM の参照が、空（NULL）でないか。"""
    if ptr is None:
        return False
    try:
        import ctypes

        return bool(ctypes.cast(ptr, ctypes.c_void_p).value)
    except Exception:
        return False


def _pattern(element: Any, pattern_id: int, iface: Any) -> Any | None:
    """パターン（Invoke や Value）を取る。無ければ None。"""
    try:
        raw = element.GetCurrentPattern(pattern_id)
    except Exception:
        return None
    if not _ptr_ok(raw):
        return None
    try:
        return raw.QueryInterface(iface)
    except Exception:
        return None


def _rect_of(element: Any) -> tuple[int, int, int, int]:
    r = element.CurrentBoundingRectangle
    return int(r.left), int(r.top), int(r.right - r.left), int(r.bottom - r.top)


def _children(walker: Any, element: Any) -> list[Any]:
    """子要素を並び順に取る。取れない・空のときは空の並び。"""
    kids: list[Any] = []
    try:
        child = walker.GetFirstChildElement(element)
    except Exception:
        return kids
    while _ptr_ok(child):
        kids.append(child)
        try:
            child = walker.GetNextSiblingElement(child)
        except Exception:
            break
    return kids


def _read(element: Any) -> tuple[str, int, tuple[int, int, int, int], bool, str | None] | None:
    """要素の今の状態を読む。読めなければ None（その要素は飛ばす）。"""
    try:
        name = element.CurrentName or ""
        control_type = int(element.CurrentControlType)
        rect = _rect_of(element)
        offscreen = bool(element.CurrentIsOffscreen)
    except Exception:
        return None
    value = None
    try:
        from comtypes.gen import UIAutomationClient as uia

        vp = _pattern(element, UIA_VALUE_PATTERN, uia.IUIAutomationValuePattern)
        if vp is not None:
            value = vp.CurrentValue or None
    except Exception:
        value = None
    return name, control_type, rect, offscreen, value


def take_snapshot(max_depth: int = MAX_DEPTH, max_elements: int = MAX_ELEMENTS) -> Snapshot:
    """手前のウィンドウの部品一覧を取る。Windows 以外・失敗時は ObserveError。"""
    if sys.platform != "win32":
        raise ObserveError("observe は Windows のサーバーでだけ使えます")
    try:
        import ctypes

        import comtypes
        import comtypes.client
    except Exception as e:
        raise ObserveError(f"UI Automation の準備ができませんでした（{type(e).__name__}）") from e

    comtypes.CoInitialize()
    try:
        comtypes.client.GetModule("UIAutomationCore.dll")
        from comtypes.gen import UIAutomationClient as uia

        auto = comtypes.client.CreateObject(uia.CUIAutomation, interface=uia.IUIAutomation)
        hwnd = ctypes.windll.user32.GetForegroundWindow()
        root = auto.ElementFromHandle(hwnd) if hwnd else auto.GetRootElement()
        if not _ptr_ok(root):
            raise ObserveError("手前のウィンドウが取れませんでした")
        walker = auto.ControlViewWalker

        nodes: list[Node] = []
        records: dict[str, Record] = {}
        truncated: str | None = None
        counter = 0

        def visit(element: Any, depth: int) -> None:
            nonlocal truncated, counter
            if len(nodes) >= max_elements:
                truncated = "elements"
                return
            read = _read(element)
            if read is None:
                return
            name, control_type, rect, offscreen, value = read
            counter += 1
            tag = f"e{counter}"
            nodes.append(Node(
                tag=tag, depth=depth,
                control_type=CONTROL_TYPES.get(control_type, f"Type{control_type}"),
                name=name, rect=rect, value=value, offscreen=offscreen,
            ))
            records[tag] = Record(
                tag=tag, name=name, control_type=control_type, rect=rect,
                offscreen=offscreen, element=element,
            )
            if depth >= max_depth:
                if _children(walker, element):
                    truncated = truncated or "depth"
                return
            for kid in _children(walker, element):
                visit(kid, depth + 1)

        visit(root, 0)
        title = nodes[0].name if nodes else ""
        text = format_snapshot(title, nodes, truncated)
        return Snapshot(title=title, text=text, records=records, truncated=bool(truncated))
    except ObserveError:
        raise
    except Exception as e:
        raise ObserveError(f"要素の一覧を取れませんでした（{type(e).__name__}）") from e
    finally:
        comtypes.CoUninitialize()


def invoke_element(record: Record, click_at: Callable[[int, int], None]) -> str:
    """記録した要素を動かす。実行前に fence で確かめ、変わっていたら ObserveError。

    返り値は、動かし方（"invoke" か "click"）。
    click_at は、画面上の点（ピクセル）を左クリックする呼び出し。"""
    if sys.platform != "win32":
        raise ObserveError("invoke は Windows のサーバーでだけ使えます")
    element = record.element
    if element is None:
        raise ObserveError("要素の記録がありません。もう一度 observe してください")
    try:
        import comtypes

        comtypes.CoInitialize()
    except Exception as e:
        raise ObserveError(f"UI Automation の準備ができませんでした（{type(e).__name__}）") from e
    try:
        read = _read(element)
        if read is None:
            raise ObserveError("要素がもうありません。もう一度 observe してください")
        name, control_type, rect, offscreen, _value = read
        if not matches(record, name, control_type, rect):
            raise ObserveError(
                "要素が observe のときから変わっています（"
                f"名前: {record.name!r} → {name!r}、位置: {record.rect} → {rect}）。"
                "もう一度 observe してください"
            )
        if offscreen:
            raise ObserveError("要素が画面の外にあります。もう一度 observe してください")
        from comtypes.gen import UIAutomationClient as uia

        inv = _pattern(element, UIA_INVOKE_PATTERN, uia.IUIAutomationInvokePattern)
        if inv is not None:
            inv.Invoke()
            return "invoke"
        x, y, w, h = rect
        if w <= 0 or h <= 0:
            raise ObserveError("要素に押せる大きさがありません")
        click_at(x + w // 2, y + h // 2)
        return "click"
    except ObserveError:
        raise
    except Exception as e:
        raise ObserveError(f"要素を動かせませんでした（{type(e).__name__}）") from e
    finally:
        try:
            comtypes.CoUninitialize()
        except Exception:
            pass
