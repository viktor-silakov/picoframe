"""Zero-dependency CSS and HTML minifiers used by scripts/minify-web.py."""

from __future__ import annotations

import re
from typing import Callable


def minify_css(src: str) -> str:
    """Quote- and url()-aware CSS minifier that preserves math spaces and descendant ':'."""
    n = len(src)
    i = 0
    out = []
    # Punctuation where surrounding whitespace can be safely stripped on BOTH sides.
    # ':' is excluded so descendant combinators like ' :is(...)' keep their space.
    # '+' and '-' are excluded so calc()/min()/max()/clamp() operators keep spaces.
    strip_both = set("{};,>~")
    pending_space = False

    while i < n:
        ch = src[i]
        nxt = src[i + 1] if i + 1 < n else ""

        # url(...) literal: preserve quoted or unquoted payload verbatim (including /*, :, ;, spaces)
        if ch in ("u", "U") and src[i : i + 4].lower() == "url(":
            prev_ch = out[-1][-1] if out and out[-1] else ""
            if pending_space or not (prev_ch and (prev_ch.isalnum() or prev_ch in "_-")):
                if pending_space and out and out[-1] not in strip_both and out[-1] not in ("(", ":"):
                    out.append(" ")
                pending_space = False
                out.append(src[i : i + 4])
                i += 4
                while i < n and src[i] in " \t\r\n\f":
                    i += 1
                if i < n and src[i] in ("'", '"'):
                    q = src[i]
                    out.append(q)
                    i += 1
                    while i < n:
                        c = src[i]
                        out.append(c)
                        i += 1
                        if c == "\\" and i < n:
                            out.append(src[i])
                            i += 1
                        elif c == q:
                            break
                    while i < n and src[i] in " \t\r\n\f":
                        i += 1
                    if i < n and src[i] == ")":
                        out.append(")")
                        i += 1
                else:
                    ubuf = []
                    while i < n:
                        c = src[i]
                        if c == "\\" and i + 1 < n:
                            ubuf.append(c + src[i + 1])
                            i += 2
                            continue
                        if c == ")":
                            i += 1
                            while ubuf and len(ubuf[-1]) == 1 and ubuf[-1] in " \t\r\n\f":
                                ubuf.pop()
                            out.append("".join(ubuf))
                            out.append(")")
                            break
                        ubuf.append(c)
                        i += 1
                    else:
                        while ubuf and len(ubuf[-1]) == 1 and ubuf[-1] in " \t\r\n\f":
                            ubuf.pop()
                        out.append("".join(ubuf))
                continue

        # Quoted string literal: copy verbatim
        if ch in ("'", '"'):
            if pending_space and out and out[-1] not in strip_both and out[-1] != ":":
                out.append(" ")
            pending_space = False
            q = ch
            out.append(ch)
            i += 1
            while i < n:
                c = src[i]
                out.append(c)
                i += 1
                if c == "\\" and i < n:
                    out.append(src[i])
                    i += 1
                elif c == q:
                    break
            continue

        # Block comment
        if ch == "/" and nxt == "*":
            i += 2
            while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                i += 1
            i = min(n, i + 2)
            pending_space = True
            continue

        # Whitespace
        if ch in " \t\r\n\f":
            pending_space = True
            i += 1
            continue

        if ch in strip_both:
            if ch == "}" and out and out[-1] == ";":
                out.pop()
            pending_space = False
            out.append(ch)
            i += 1
            continue

        if ch == ":":
            if pending_space and out and out[-1] not in ("{", "}", ";", ",", "(", ":", ">", "~", "+"):
                out.append(" ")
            pending_space = False
            out.append(":")
            i += 1
            while i < n and src[i] in " \t\r\n\f":
                i += 1
            continue

        if pending_space and out and out[-1] not in strip_both and out[-1] not in ("(", ":"):
            out.append(" ")
        pending_space = False
        out.append(ch)
        i += 1

    return "".join(out).strip() + "\n"


_HTML_OPEN_RAW_RE = re.compile(r"<(pre|textarea|script|style)\b[^>]*>", re.IGNORECASE)


def _find_script_end(src: str, start: int) -> int:
    """Find closing </script> tag starting at `start`, ignoring JS strings/templates/comments."""
    n = len(src)
    i = start
    tpl_braces: list[int] = []
    while i < n:
        ch = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if tpl_braces and ch == "{":
            tpl_braces[-1] += 1
            i += 1
            continue
        if tpl_braces and ch == "}":
            tpl_braces[-1] -= 1
            i += 1
            if tpl_braces[-1] == 0:
                tpl_braces.pop()
                while i < n:
                    c = src[i]
                    i += 1
                    if c == "\\" and i < n:
                        i += 1
                    elif c == "`":
                        break
                    elif c == "$" and i < n and src[i] == "{":
                        i += 1
                        tpl_braces.append(1)
                        break
            continue
        if ch in ("'", '"'):
            q = ch
            i += 1
            while i < n:
                c = src[i]
                i += 1
                if c == "\\" and i < n:
                    i += 1
                elif c == q or c == "\n":
                    break
            continue
        if ch == "`":
            i += 1
            while i < n:
                c = src[i]
                i += 1
                if c == "\\" and i < n:
                    i += 1
                elif c == "`":
                    break
                elif c == "$" and i < n and src[i] == "{":
                    i += 1
                    tpl_braces.append(1)
                    break
            continue
        if ch == "/" and nxt == "/":
            i += 2
            while i < n and src[i] != "\n":
                i += 1
            continue
        if ch == "/" and nxt == "*":
            i += 2
            while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                i += 1
            i = min(n, i + 2)
            continue
        if ch == "<" and src[i : i + 8].lower() == "</script":
            m = re.match(r"</script\s*>", src[i:], re.IGNORECASE)
            if m:
                return i
        i += 1
    return -1


def _minify_html_chunk(chunk: str) -> str:
    cleaned = re.sub(r"<!--(?!\[if).*?-->", "", chunk, flags=re.DOTALL)
    lines = [line.strip() for line in cleaned.splitlines() if line.strip()]
    if not lines:
        return ""
    text = " ".join(lines)
    text = re.sub(r">\s+<", "><", text)
    return re.sub(r"\s+/>", "/>", text)


def minify_html(src: str, js_minifier: Callable[[str], str] | None = None) -> str:
    """Preserve <pre>/<textarea>/<style> verbatim; minify inline <script> safely and strip comments/whitespace elsewhere."""
    out_parts = []
    pos = 0
    n = len(src)
    while pos < n:
        m = _HTML_OPEN_RAW_RE.search(src, pos)
        if not m:
            tail = _minify_html_chunk(src[pos:])
            if tail:
                out_parts.append(tail)
            break
        before = _minify_html_chunk(src[pos : m.start()])
        if before:
            out_parts.append(before)
        tag = m.group(1).lower()
        open_tag = m.group(0)
        body_start = m.end()
        if tag == "script":
            close_pos = _find_script_end(src, body_start)
        else:
            cm = re.search(rf"</{tag}\s*>", src[body_start:], re.IGNORECASE)
            close_pos = (body_start + cm.start()) if cm else -1
        if close_pos < 0:
            out_parts.append(src[m.start() :])
            break
        cm_end = re.match(rf"</{tag}\s*>", src[close_pos:], re.IGNORECASE)
        assert cm_end is not None
        close_tag = cm_end.group(0)
        body = src[body_start:close_pos]
        if tag == "script" and js_minifier is not None and "src=" not in open_tag.lower() and body.strip():
            body = js_minifier(body).strip()
        out_parts.append(open_tag + body + close_tag)
        pos = close_pos + len(close_tag)
    return "".join(out_parts) + "\n"
