#!/usr/bin/env python3
"""DualPDF layout engine.

Layout-preserving PDF translation helper used by the DualPDF macOS app.

Commands
  check                                   report engine readiness
  extract  --input A.pdf --output S.json  find translatable paragraphs
  render   --input A.pdf --segments S.json --translations T.json --output B.pdf
  bilingual --left A.pdf --right B.pdf --output C.pdf [--mode side|alternate]

The app talks to this script through JSON lines on stdout:
  {"event": "progress", "stage": "...", "current": n, "total": m}
  {"event": "done", ...}
  {"event": "error", "message": "..."}

How the translated PDF keeps the original layout:
  1. Text is extracted per line with fonts, sizes, colours and positions.
  2. Lines are grouped into paragraphs; formulas, code and numbers are left alone.
  3. On render, only the *text* of translated paragraphs is redacted (images and
     vector graphics stay untouched), then the translation is typeset into the
     exact same box with the original size, colour and weight, shrinking only
     when it would not fit. Page sizes, figures, tables and links are unchanged.
"""

import argparse
import errno
import hashlib
import html
import json
import os
import re
import signal
import sys
import time
import traceback
import unicodedata

try:
    import pymupdf  # PyMuPDF >= 1.24
except ImportError:  # pragma: no cover - older name
    try:
        import fitz as pymupdf  # type: ignore
    except ImportError:
        pymupdf = None

cjk_typeset = None
if pymupdf is not None:
    # no .pyc files: this folder is part of a signed app
    _write, sys.dont_write_bytecode = sys.dont_write_bytecode, True
    try:
        import cjk_typeset
    except Exception as _e:
        sys.stderr.write("cjk_typeset: %s\n" % _e)
    sys.dont_write_bytecode = _write

ENGINE_VERSION = 6

# --------------------------------------------------------------------------- io


def emit(event, **kw):
    kw["event"] = event
    sys.stdout.write(json.dumps(kw, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def progress(stage, current, total):
    emit("progress", stage=stage, current=current, total=total)


def fail(message, code=1):
    emit("error", message=message)
    sys.exit(code)


def reason(e):
    """An error the way a reader understands it; the details are on stderr."""
    if isinstance(e, MemoryError):
        return "内存不足"
    if isinstance(e, OSError) and e.errno == errno.ENOSPC:
        return "磁盘空间不足"
    name = type(e).__name__
    if isinstance(e, FileNotFoundError) or name == "FileNotFoundError":
        return "找不到文件，它可能被移动或删除了"
    if name in ("FileDataError", "EmptyFileError"):
        return "PDF 文件已损坏，无法解析"
    return "%s: %s" % (name, e)


# ------------------------------------------------------------------ heuristics

MATH_FONT_RE = re.compile(
    r"(CMMI|CMSY|CMEX|CMBSY|CMMIB|MSAM|MSBM|EUFM|EUSM|EUEX|RSFS|WASY|STMARY|"
    r"LASY|TXSY|TXEX|PXSY|PXEX|TXMI|PXMI|MTMI|MTSY|MTEX|Math|Symbol|STIX|XITS|"
    r"Asana|Euclid|Mathematica|MT[\s-]?Extra|LMMathItalic|LMMathSymbols|"
    r"LMMathExtension|NewCM.*Math|Cambria\s*Math|Fourier|Esint|BBold|DSRom|"
    r"Mathpazo|TeXGyre.*Math|rtxmi|rtxsy|ntxmi|ntxsy|zplmi|zplsy)",
    re.IGNORECASE,
)
MONO_FONT_RE = re.compile(r"(Mono|Courier|Consol|Menlo|Code|CMTT|LMMono|SFMono|Inconsolata|Typewriter)", re.I)
SERIF_FONT_RE = re.compile(
    r"(Times|Roman|Serif|CMR|CMBX|CMTI|CMSL|LMRoman|Nimbus\s*Rom|Minion|Georgia|"
    r"Garamond|Palatino|Book|Cambria|Charter|Baskerville|Caslon|Utopia|Song|Ming|"
    r"Mincho|STIX|Libertine|Linux|Computer\s*Modern|Lora|Merriweather|SourceSerif|"
    r"Tinos|Liberation\s*Serif|DejaVu\s*Serif|Bookman|Century|Plantin|Sabon)",
    re.I,
)
URL_RE = re.compile(r"^\s*(https?://|www\.|doi:|arxiv:)\S+\s*$", re.I)
EMAIL_RE = re.compile(r"^\s*\S+@\S+\.\S+\s*$")
PLACEHOLDER_RE = re.compile(r"[{｛]\s*[vV]\s*(\d+)\s*[}｝]")  # models may emit full-width braces
LIST_MARK_RE = re.compile(r"^\s*([•●▪◦‣∙·\-–—*]\s|\(?\d{1,3}[.)]\s|\(?[a-zA-Z][.)]\s|\([ivxIVX]{1,4}\)\s|[ivx]{1,4}\.\s)")
SENTENCE_END_RE = re.compile(r"[.:;!?。：；！？)\]\"”]\s*$")
CJK_RE = re.compile(r"[぀-ヿ㐀-䶿一-鿿가-힯豈-﫿]")

FLAG_SUPERSCRIPT = 1
FLAG_ITALIC = 2
FLAG_SERIF = 4
FLAG_MONO = 8
FLAG_BOLD = 16


def is_math_char(ch):
    if ch.isspace():
        return False
    o = ord(ch)
    if 0x2200 <= o <= 0x22FF or 0x2A00 <= o <= 0x2AFF or 0x27C0 <= o <= 0x27EF:
        return True  # operators
    if 0x1D400 <= o <= 0x1D7FF:
        return True  # mathematical alphanumerics
    if 0x0391 <= o <= 0x03C9:  # greek letters used as symbols
        return True
    if ch in "=<>±×÷∑∏∫√∞≈≠≤≥∂∇∈∉⊂⊃∪∩→←↔⇒⇔^_|~":
        return True
    return unicodedata.category(ch) == "Sm"


def span_is_math(span):
    if span.get("_math"):
        return True  # part of a stacked formula (fraction numerator, limits)
    if span.get("text", "").strip() and not span["text"].strip().strip("ˆ˜ˇ˘¯˙"):
        return True  # an accent over the next letter
    font = span.get("font", "")
    if MATH_FONT_RE.search(font):
        return True
    text = span.get("text", "").strip()
    if not text:
        return False
    mathy = sum(1 for c in text if is_math_char(c))
    return mathy / max(1, len(text)) > 0.5


def letters_count(text):
    return sum(1 for c in text if c.isalpha())


def word_count(text):
    return len(re.findall(r"[A-Za-zÀ-ɏЀ-ӿ]{2,}", text)) + len(CJK_RE.findall(text))


def norm_color(c):
    if isinstance(c, (list, tuple)):
        if len(c) >= 3:
            return (int(c[0] * 255) << 16) | (int(c[1] * 255) << 8) | int(c[2] * 255)
        return 0
    return int(c or 0)


def target_is_cjk(lang):
    return lang.split("-")[0].lower() in ("zh", "ja", "ko")


# ----------------------------------------------------------------- extraction


def line_record(line):
    spans = [s for s in line.get("spans", []) if s.get("text")]
    if not spans:
        return None
    text = "".join(s["text"] for s in spans)
    if not text.strip():
        return None
    # dominant style by character count
    weights = {}
    for s in spans:
        key = (round(s["size"], 1), s["flags"], norm_color(s["color"]), s["font"])
        weights[key] = weights.get(key, 0) + len(s["text"].strip())
    (size, flags, color, font), _ = max(weights.items(), key=lambda kv: kv[1])
    # base size ignores small sub/superscripts
    sizes = sorted((s["size"], len(s["text"])) for s in spans)
    bold_chars = sum(len(s["text"].strip()) for s in spans if s["flags"] & FLAG_BOLD or "Bold" in s["font"] or "Black" in s["font"])
    total_chars = max(1, sum(len(s["text"].strip()) for s in spans))
    return {
        "bbox": list(line["bbox"]),
        "dir": line.get("dir", (1, 0)),
        "spans": spans,
        "text": text,
        "size": size,
        "flags": flags,
        "color": color,
        "font": font,
        "bold": bold_chars / total_chars > 0.6,
        "max_size": max(s for s, _ in sizes),
    }


LEADER_RE = re.compile(r"(?:\s*[.·․]){5,}\s*|\s*…{2,}\s*")


def split_leaders(lines):
    """Entries of a table of contents: "3.2  Results . . . . . . 14". Cut the
    title off, so that it is translated alone, and keep the dots and the page
    number. Pieces that stay get "fixed"; the title gets "leader": the first
    dot, the distance between dots, their baseline, the last dot."""
    def piece(line, a, b):
        spans, n = [], 0
        for s in line["spans"]:
            k = len(s["text"])
            i, j = max(a - n, 0), min(b - n, k)
            n += k
            chars = (s.get("chars") or [])[i:j] if i < j else []
            if chars:
                boxes = [c["bbox"] for c in chars]
                spans.append(dict(s, chars=chars, text=s["text"][i:j], origin=chars[0]["origin"],
                                  bbox=(min(x[0] for x in boxes), min(x[1] for x in boxes), max(x[2] for x in boxes), max(x[3] for x in boxes))))
        seen = [c["bbox"] for s in spans for c in s["chars"] if not c["c"].isspace()]
        if not seen:
            return None
        return line_record({"spans": spans, "dir": line["dir"],
                            "bbox": [min(x[0] for x in seen), line["bbox"][1], max(x[2] for x in seen), line["bbox"][3]]})

    if not any(LEADER_RE.search(ln["text"]) for ln in lines):
        return lines
    out = []
    for ln in lines:
        m = LEADER_RE.search(ln["text"])
        if m and all(len(s.get("chars") or []) == len(s["text"]) for s in ln["spans"]):
            title, rest = piece(ln, 0, m.start()), piece(ln, m.start(), len(ln["text"]))
            dots = [c["origin"] for s in (rest["spans"] if rest else []) for c in s["chars"] if c["c"] in ".·․"]
            if title is None and out and not out[-1].get("fixed") and _overlap(
                    out[-1]["bbox"][1], out[-1]["bbox"][3], ln["bbox"][1], ln["bbox"][3]) > 0.5 * ln["size"]:
                title = out.pop()
            if title is not None:
                if len(dots) > 2:
                    title["leader"] = [round(dots[0][0], 2), round((dots[-1][0] - dots[0][0]) / (len(dots) - 1), 3), round(dots[0][1], 2), round(dots[-1][0], 2)]
                out.append(title)
            if rest:
                rest["fixed"] = True
                out.append(rest)
            continue
        if out and re.match(r"^\s*(\d{1,4}|[ivxlc]{1,7})\s*$", ln["text"]) and ln["bbox"][0] > out[-1]["bbox"][2] + ln["size"] and _overlap(
                out[-1]["bbox"][1], out[-1]["bbox"][3], ln["bbox"][1], ln["bbox"][3]) > 0.5 * ln["size"]:
            ln["fixed"] = True      # the page number, also of an entry without dots
        out.append(ln)
    return out


def join_prose_rows(lines, block_bbox):
    """In narrow justified columns the spaces of a loose line are so wide that
    it arrives in pieces. In a block of running text these are one line."""
    bx0, bx1 = block_bbox[0], block_bbox[2]
    rows = []
    for ln in lines:
        if rows and not ln.get("fixed") and not rows[-1][-1].get("fixed"):
            a = rows[-1][-1]
            size = max(1.0, a["size"], ln["size"])
            if (0 <= ln["bbox"][0] - a["bbox"][2] < 3.5 * size and abs(a["size"] - ln["size"]) < 0.12 * size
                    and abs(line_baseline(a) - line_baseline(ln)) < 0.2 * size):
                rows[-1].append(ln)
                continue
        rows.append([ln])
    full = sum(1 for r in rows if r[-1]["bbox"][2] - r[0]["bbox"][0] > 0.85 * (bx1 - bx0))
    whole = sum(1 for r in rows if len(r) == 1 and r[0]["bbox"][2] - r[0]["bbox"][0] > 0.85 * (bx1 - bx0))
    if len(rows) < 4 or whole < 0.5 * len(rows) or full < 0.6 * len(rows):
        return lines
    out = []
    for r in rows:
        size = r[0]["size"]
        if len(r) > 1 and r[0]["bbox"][0] - bx0 < 3 * size and bx1 - r[-1]["bbox"][2] < 1.0 * size:
            merged = dict(r[0])
            spans = []
            for piece in r:
                if spans and not spans[-1]["text"].endswith(" "):
                    spans[-1] = dict(spans[-1], text=spans[-1]["text"] + " ")
                spans += piece["spans"]
            merged["spans"], merged["text"] = spans, "".join(s["text"] for s in spans)
            merged["bbox"] = [r[0]["bbox"][0], min(p["bbox"][1] for p in r), r[-1]["bbox"][2], max(p["bbox"][3] for p in r)]
            merged["max_size"] = max(p["max_size"] for p in r)
            restyle(merged)
            out.append(merged)
        else:
            out += r
    return out


def begins_with_mark(ln):
    """Does the line begin with a raised number, as footnotes do?"""
    first = next((s for s in ln["spans"] if s["text"].strip()), None)
    if first is None or not re.match(r"^\s*(\d{1,3}|[*∗†‡§¶])\s*$", first["text"]) or not first.get("chars"):
        return False
    return first["size"] < 0.85 * ln["size"] and line_baseline(ln) - first["chars"][0]["origin"][1] > 0.15 * ln["size"]


def split_paragraphs(lines, block_bbox):
    """Split the lines of one MuPDF block into paragraphs."""
    paras = []
    cur = []
    bx0, by0, bx1, by1 = block_bbox
    for k, ln in enumerate(lines):
        if not cur:
            cur = [ln]
            continue
        prev = cur[-1]
        size = max(1.0, prev["size"])
        h_prev = prev["bbox"][3] - prev["bbox"][1]
        gap = ln["bbox"][1] - prev["bbox"][3]
        new_para = False
        # side-by-side (table cells) or overlapping lines
        if ln["bbox"][1] < prev["bbox"][3] - 0.5 * h_prev and ln["bbox"][0] > prev["bbox"][2] - 1:
            new_para = True
        # entries of a table of contents; footnotes
        elif ln.get("fixed") or prev.get("fixed") or ln.get("leader") or begins_with_mark(ln):
            new_para = True
        # font size change (headings)
        elif abs(ln["size"] - prev["size"]) > max(1.0, 0.12 * size):
            new_para = True
        # bold heading line followed by normal text (or vice versa)
        elif ln["bold"] != prev["bold"] and (len(prev["text"]) < 80 or len(ln["text"]) < 80):
            new_para = True
        # extra vertical space
        elif gap > 0.7 * max(h_prev, size):
            new_para = True
        # first-line indent after a short previous line
        elif (
            ln["bbox"][0] - bx0 > 0.9 * size
            and prev["bbox"][2] < bx1 - 2.0 * size
            and abs(prev["bbox"][0] - bx0) < 0.9 * size
        ):
            new_para = True
        # ... or after a full one, when the next line is back at the edge
        elif (
            0.9 * size < ln["bbox"][0] - bx0 < 3.6 * size
            and abs(prev["bbox"][0] - bx0) < 0.4 * size
            and SENTENCE_END_RE.search(prev["text"])
            and k + 1 < len(lines)
            and abs(lines[k + 1]["bbox"][0] - bx0) < 0.4 * size
            and lines[k + 1]["bbox"][1] > ln["bbox"][1] + 0.5 * size
        ):
            new_para = True
        # list item starts after a finished sentence
        elif LIST_MARK_RE.match(ln["text"]) and SENTENCE_END_RE.search(prev["text"]):
            new_para = True
        # clearly short previous line that ends a sentence (paragraph end)
        elif (
            SENTENCE_END_RE.search(prev["text"])
            and prev["bbox"][2] < bx1 - max(3.0 * size, 0.3 * (bx1 - bx0))
        ):
            new_para = True
        if new_para:
            paras.append(cur)
            cur = [ln]
        else:
            cur.append(ln)
    if cur:
        paras.append(cur)
    return paras


def join_lines(texts, cjk_source):
    out = ""
    for t in texts:
        t = t.replace("­", "")
        t = t.strip("\n")
        if not out:
            out = t.strip()
            continue
        t = t.strip()
        if not t:
            continue
        if out.endswith("-") and len(out) > 1 and out[-2].isalpha() and t[:1].islower():
            out = out[:-1] + t  # de-hyphenate
        elif cjk_source and (CJK_RE.match(out[-1:]) or CJK_RE.match(t[:1])):
            out += t
        else:
            out += " " + t
    return re.sub(r"[ \t]+", " ", out).strip()


def line_baseline(ln):
    """Baseline of a line's body text (ignoring sub/superscripts)."""
    def origins(spans):
        ys = []
        for s in spans:
            chars = s.get("chars")
            if chars:
                ys += [c["origin"][1] for c in chars if not c["c"].isspace()]
            elif s.get("origin") and s["text"].strip():
                ys.append(s["origin"][1])
        return ys

    ys = origins([s for s in ln["spans"] if s["size"] >= ln["size"] * 0.85])
    if not ys:
        ys = origins(ln["spans"])
    if not ys:
        return ln["bbox"][3]
    ys.sort()
    return ys[len(ys) // 2]


def is_script_of(span, base_size, baseline):
    """A small raised or lowered span written right after a formula (d_model, x_i)."""
    t = span["text"]
    if not t.strip() or t[:1].isspace() or len(t.strip()) > 12 or not span.get("origin"):
        return False
    return span["size"] < base_size * 0.85 and abs(span["origin"][1] - baseline) > base_size * 0.12


def _overlap(a0, a1, b0, b1):
    return max(0.0, min(a1, b1) - max(a0, b0))


def absorb_stacked(lines):
    """Fold the stacked parts of inline formulas into the line they belong to.

    TeX typesets a fraction's numerator, or a sum's limits, as a separate
    little line above/below the formula. Left alone they become fragments that
    stay behind while the sentence around them is translated and moved.
    """
    if len(lines) < 2:
        return lines
    sizes = sorted(l["size"] for l in lines)
    body = sizes[len(sizes) // 2]
    out = list(lines)
    for frag in list(lines):
        t = frag["text"].strip()
        if not t or len(t) > 10 or len(frag["spans"]) > 4:
            continue
        if not all(span_is_math(s) or s["size"] < body * 0.85 for s in frag["spans"] if s["text"].strip()):
            continue
        fx0, fy0, fx1, fy1 = frag["bbox"]
        fw = max(0.5, fx1 - fx0)
        best = None
        for host in out:
            if host is frag:
                continue
            hy0, hy1 = host["bbox"][1], host["bbox"][3]
            if fy1 < hy0 - 0.6 * body or fy0 > hy1 + 0.6 * body:
                continue
            for k, s in enumerate(host["spans"]):
                if not span_is_math(s):
                    continue
                if _overlap(fx0, fx1, s["bbox"][0], s["bbox"][2]) >= 0.5 * fw or (
                    s["bbox"][0] - 1 <= fx0 and fx1 <= s["bbox"][2] + 1
                ):
                    best = (host, k)
                    break
            if best:
                break
        if not best:
            # also accept a fragment centred over a run of math spans
            for host in out:
                if host is frag or fy1 < host["bbox"][1] - 0.6 * body or fy0 > host["bbox"][3] + 0.6 * body:
                    continue
                maths = [(k, s) for k, s in enumerate(host["spans"]) if span_is_math(s)]
                if maths:
                    rx0 = min(s["bbox"][0] for _, s in maths)
                    rx1 = max(s["bbox"][2] for _, s in maths)
                    if rx0 - 1 <= fx0 and fx1 <= rx1 + 1 and rx1 - rx0 < 6 * body:
                        best = (host, maths[0][0])
                        break
        if not best:
            continue
        host, k = best
        while k > 0 and span_is_math(host["spans"][k - 1]):
            k -= 1  # put it at the start of the formula it belongs to
        for s in frag["spans"]:
            s["_math"] = True
        host["spans"][k:k] = frag["spans"]
        host["text"] = "".join(s["text"] for s in host["spans"])
        hb = host["bbox"]
        host["bbox"] = [min(hb[0], fx0), min(hb[1], fy0), max(hb[2], fx1), max(hb[3], fy1)]
        out.remove(frag)
    return out


def row_joinable(prev, ln):
    """Is `ln` the continuation of `prev` on the same visual line?"""
    size = max(1.0, prev["size"], ln["size"])
    h = min(prev["bbox"][3] - prev["bbox"][1], ln["bbox"][3] - ln["bbox"][1])
    if _overlap(prev["bbox"][1], prev["bbox"][3], ln["bbox"][1], ln["bbox"][3]) < 0.6 * max(0.5, h):
        return False
    if abs(line_baseline(prev) - line_baseline(ln)) >= 0.35 * size:
        return False
    gap = ln["bbox"][0] - prev["bbox"][2]
    # look at a few spans: a formula often ends in a bracket set in roman type
    tail = [s for s in prev["spans"] if s["text"].strip()][-3:]
    head = [s for s in ln["spans"] if s["text"].strip()][:3]
    math_tail = any(span_is_math(s) for s in tail)
    math_head = any(span_is_math(s) for s in head)
    # a fraction's denominator or a sum's limits stick out under the previous
    # piece: allow overlap when both sides of the junction are math
    min_gap = -3.0 * size if (math_tail and math_head) else -1.0
    size_ok = abs(prev["size"] - ln["size"]) <= 0.12 * size or math_tail or math_head
    # in a justified line the space after a full stop can be wide
    sentence = re.search(r"[a-z\d)\]][.?!]\s*$", prev["text"]) and len(prev["text"]) > 12 and re.match(r"\s*[A-Z][\w'’-]*\s+\w", ln["text"])
    return size_ok and min_gap <= gap < (2.0 if sentence else 1.2) * size


def restyle(line):
    """Bold, font and color of a line put together from pieces: what most of it has."""
    weights, bold, total = {}, 0, 0
    for s in line["spans"]:
        n = len(s["text"].strip())
        if not n or span_is_math(s):
            continue
        key = (s["flags"], norm_color(s["color"]), s["font"])
        weights[key] = weights.get(key, 0) + n
        total += n
        bold += n if s["flags"] & FLAG_BOLD or "Bold" in s["font"] or "Black" in s["font"] else 0
    if total:
        line["flags"], line["color"], line["font"] = max(weights, key=weights.get)
        line["bold"] = bold / total > 0.6


def merge_row_lines(lines):
    """Join pieces of one visual line that MuPDF reported as separate lines
    (it starts a new line whenever a tall formula shifts the baseline)."""
    out = []
    for ln in lines:
        prev = out[-1] if out else None
        if prev is not None:
            size = max(1.0, prev["size"], ln["size"])
            gap = ln["bbox"][0] - prev["bbox"][2]
            if not ln.get("fixed") and not prev.get("fixed") and row_joinable(prev, ln):
                spans = list(prev["spans"])
                if gap > 0.15 * size and not spans[-1]["text"].endswith(" ") and not ln["text"].startswith(" "):
                    spans[-1] = dict(spans[-1], text=spans[-1]["text"] + " ")
                merged = dict(prev)
                merged["spans"] = spans + ln["spans"]
                merged["text"] = "".join(s["text"] for s in merged["spans"])
                pb, lb = prev["bbox"], ln["bbox"]
                merged["bbox"] = [min(pb[0], lb[0]), min(pb[1], lb[1]), max(pb[2], lb[2]), max(pb[3], lb[3])]
                merged["max_size"] = max(prev["max_size"], ln["max_size"])
                if ln.get("leader"):
                    merged["leader"] = ln["leader"]
                restyle(merged)
                out[-1] = merged
                continue
        out.append(ln)
    return out


EQ_NUMBER_RE = re.compile(r"^\(\s*\d{1,3}(?:\.\d{1,3})?[a-z]?\s*\)$")
RELATION_RE = re.compile(r"[=≤≥≈≅∝≡≠<>∈⊂⊆→↦]")
OPERATOR_RE = re.compile(
    r"^(?:(?:arg\s*max|arg\s*min|max|min|sup|inf|lim|log|ln|exp|sinh?|cosh?|tanh?|softmax|sigmoid|relu|gelu|"
    r"diag|det|rank|tr|var|cov|sign|sgn|mod|s\.t\.)(?![^\W\d_])|[\s\d()\[\]{}|.,;:=+\-−·/])+$", re.I)


def mark_display_equations(segs, page_width=600.0):
    """Keep display equations exactly as they are: lines that sit next to an
    equation number like (3), short relations between formulas, and short
    indented lines with a relation (aligned equations without a number)."""
    numbers = [s for s in segs if EQ_NUMBER_RE.match(s["text"].strip())]
    body = [s["bbox"][0] for s in segs if len(s["lines"]) >= 2]
    left = min(body) if body else 0.1 * page_width
    for seg in segs:
        if seg.get("skip") or len(seg["lines"]) > 3:
            continue
        rest = PLACEHOLDER_RE.sub(" ", seg["text"])
        words = word_count(rest)
        relation = RELATION_RE.search(rest)
        if seg.get("formulas") and relation and words <= 3 and len(seg["lines"]) <= 2:
            seg["skip"] = "formula"
            continue
        if (seg.get("formulas") and relation and words <= 6 and len(seg["lines"]) <= 2
                and seg["bbox"][0] > left + 0.12 * page_width and not re.search(r"[.!?。！？]\s*$", rest)):
            seg["skip"] = "formula"
            continue
        if words > 6 or not (seg.get("formulas") or RELATION_RE.search(rest)):
            continue
        x0, y0, x1, y1 = seg["bbox"]
        for n in numbers:
            nx0, ny0, nx1, ny1 = n["bbox"]
            if nx0 > x1 and _overlap(y0, y1, ny0, ny1) > 0.3 * min(y1 - y0, ny1 - ny0):
                seg["skip"] = "formula"
                break
    # "max", "log" set apart from the rest of their equation look like words
    math = [s for s in segs if s.get("skip") and s.get("formulas")]
    for seg in segs:
        rest = PLACEHOLDER_RE.sub(" ", seg["text"])
        if seg.get("skip") or len(seg["lines"]) > 1 or not rest.strip() or not OPERATOR_RE.match(rest):
            continue
        near = 2.5 * seg["style"]["size"]
        x0, y0, x1, y1 = seg["bbox"]
        if any(m["bbox"][0] < x1 + near and m["bbox"][2] > x0 - near
               and m["bbox"][1] < y1 + 0.5 * near and m["bbox"][3] > y0 - 0.5 * near for m in math):
            seg["skip"] = "formula"


CAPTION_RE = re.compile(r"^\s*(Figure|Fig\.|Table|Tab\.|Algorithm|Listing|Chart|Exhibit|图|表|算法)\s*[A-Z]?\d", re.I)


def _area(r):
    return r.width * r.height if r.is_valid and not r.is_empty else 0.0


def figure_regions(page):
    """Areas holding figures or tables: images, clusters of vector drawings
    (diagrams, plots, ruled tables) and booktabs-style tables (stacked
    horizontal rules of the same width)."""
    page_area = _area(page.rect)
    regions = []
    try:
        for info in page.get_image_info():
            r = pymupdf.Rect(info["bbox"]) & page.rect
            if 400 < _area(r) < 0.85 * page_area:  # not a full-page scan
                regions.append(r)
    except Exception:
        pass
    try:
        drawings = page.get_drawings()
    except Exception:
        drawings = []
    if drawings:
        try:
            for r in page.cluster_drawings(drawings=drawings):
                if not 1500 < _area(r) < 0.7 * page_area or r.width < 30 or r.height < 20:
                    continue
                inside = sum(1 for d in drawings if pymupdf.Rect(d["rect"]).intersects(r))
                if inside >= 3:  # a lone box or rule is not a figure
                    regions.append(r)
        except Exception:
            pass
        rules = {}
        for d in drawings:
            r = pymupdf.Rect(d["rect"])
            if r.height < 1.5 and r.width > 60:
                rules.setdefault((round(r.x0 / 4), round(r.x1 / 4)), []).append(r)
        for group in rules.values():
            if len(group) < 2:
                continue
            group.sort(key=lambda r: r.y0)
            top, bottom = group[0], group[-1]
            span = bottom.y1 - top.y0
            if 15 < span < 0.6 * page.rect.height:
                regions.append(pymupdf.Rect(top.x0, top.y0, bottom.x1, bottom.y1))
    return regions


def document_title(segs):
    """The title on the first page: its largest text, if that stands out."""
    found = [s for s in segs if s["page"] == 0 and s.get("skip") in (None, "", "figure")
             and word_count(PLACEHOLDER_RE.sub(" ", s["text"])) >= 2 and len(s["text"]) < 300]
    if not found:
        return None
    weight = {}
    for s in segs:
        if s["page"] == 0:
            size = round(s["style"]["size"])
            weight[size] = weight.get(size, 0) + len(s["text"])
    top = max(found, key=lambda s: s["style"]["size"])
    return top if top["style"]["size"] >= 1.15 * max(weight, key=weight.get) else None


FUNCTION_WORDS = {"the", "a", "an", "we", "our", "is", "are", "was", "were", "be", "been", "to", "that", "this",
                  "which", "with", "by", "as", "on", "it", "its", "has", "have", "can", "from", "these", "in", "for"}


def mark_authors(segments):
    """Keep the author block of a paper (names, affiliations, emails) as it
    is: the text cites people by their original names, and translating each
    short line on its own gave mixed renderings and broke the alignment."""
    title = document_title(segments)
    if title is None:
        return
    start = next(i for i, s in enumerate(segments) if s is title)
    block = []
    for s in segments[start + 1:]:
        if s["page"] != 0 or re.match(r"^\s*(abstract|summary|摘\s*要)\b", s["text"], re.I):
            break
        words = re.findall(r"[a-z]+", PLACEHOLDER_RE.sub(" ", s["text"]).lower())
        if len(words) >= 12 and sum(w in FUNCTION_WORDS for w in words) >= 0.15 * len(words):
            break  # running text
        block.append(s)
    else:
        return  # never reached the abstract or a paragraph: not a paper's front page
    for s in block:
        if not s["skip"] and s["style"]["size"] < 0.85 * title["style"]["size"]:  # not a subtitle
            s["skip"] = "authors"


def mark_figure_text(page, segs):
    """Leave the text inside figures and tables alone: labels, axis ticks and
    table cells are mostly names and numbers, and translating them breaks the
    layout. Captions and real paragraphs are still translated."""
    regions = figure_regions(page)
    if not regions:
        return
    title = document_title(segs) if page.number == 0 else None
    for seg in segs:
        if seg.get("skip") or seg is title:  # a title set between two rules
            continue
        b = pymupdf.Rect(seg["bbox"])
        if _area(b) <= 0 or CAPTION_RE.match(seg["text"]):
            continue
        if not any(_area(b & r) > 0.6 * _area(b) for r in regions):
            continue
        prose = len(seg["lines"]) >= 4 and word_count(PLACEHOLDER_RE.sub(" ", seg["text"])) >= 40
        if not prose:
            seg["skip"] = "figure"


def build_segment_text(para_lines):
    """Return (text_with_placeholders, formulas, plain_text).

    Runs of math-font spans become {v1}, {v2}... so the translator keeps them
    intact; the renderer puts the original symbols back.
    """
    formulas = []
    line_texts = []
    plain_lines = []
    for ln in para_lines:
        base_size = ln["size"]
        base_y = ln["bbox"][3]
        baseline = line_baseline(ln)
        parts = []
        math_run = []

        def flush_math():
            if not math_run:
                return
            raw = "".join(s["text"] for s in math_run)
            if raw.strip():
                lead = raw[: len(raw) - len(raw.lstrip())]
                trail = raw[len(raw.rstrip()):]
                html_parts = []
                for s in math_run:
                    t = html.escape(s["text"])
                    small = s["size"] < base_size * 0.85
                    if small and (s["flags"] & FLAG_SUPERSCRIPT or s["bbox"][3] < base_y - base_size * 0.2):
                        html_parts.append("<sup>%s</sup>" % t)
                    elif small and s["bbox"][3] > base_y + base_size * 0.05:
                        html_parts.append("<sub>%s</sub>" % t)
                    else:
                        html_parts.append(t)
                # glyph boxes, not span boxes: a span may start with a space
                boxes = [c["bbox"] for s in math_run for c in s.get("chars", []) if not c["c"].isspace()]
                boxes = boxes or [s["bbox"] for s in math_run if s["text"].strip()]
                formulas.append({
                    "text": raw.strip(),
                    "html": "".join(html_parts).strip(),
                    # where the original sits, so the renderer can copy it as is
                    "bbox": [round(min(b[0] for b in boxes), 2), round(min(b[1] for b in boxes), 2),
                             round(max(b[2] for b in boxes), 2), round(max(b[3] for b in boxes), 2)],
                    "base": round(baseline, 2),
                })
                parts.append("%s{v%d}%s" % (lead, len(formulas), trail))
            else:
                parts.append(raw)
            math_run.clear()

        for s in ln["spans"]:
            if span_is_math(s):
                math_run.append(s)
            elif math_run and is_script_of(s, base_size, baseline):
                math_run.append(s)  # d_model: the subscript belongs to the formula
            else:
                flush_math()
                parts.append(s["text"])
        flush_math()
        line_texts.append("".join(parts))
        plain_lines.append(ln["text"])
    return line_texts, formulas, plain_lines


def classify(text, plain, formulas, style, lang):
    stripped = plain.strip()
    if len(stripped) < 2:
        return "empty"
    letters = letters_count(stripped)
    if letters < 2 or word_count(stripped) == 0:
        return "nonword"
    if URL_RE.match(stripped) or EMAIL_RE.match(stripped):
        return "url"
    if style["mono"]:
        return "code"
    if style["size"] < 3.5:
        return "tiny"
    # formula-heavy paragraphs (display equations)
    no_ph = PLACEHOLDER_RE.sub("", text)
    if formulas:
        math_chars = sum(len(f["text"]) for f in formulas)
        words = word_count(no_ph)
        # formulas are copied as they are, so a sentence with several real
        # words is still worth translating however much math it carries
        if words < 2 or (math_chars > 0.45 * max(1, len(plain.replace(" ", ""))) and words < 5):
            return "formula"
    mathy = sum(1 for c in stripped if is_math_char(c))
    if mathy > 0.25 * len(stripped.replace(" ", "")):
        return "formula"
    # already in target language
    if target_is_cjk(lang):
        cjk = len(CJK_RE.findall(stripped))
        if cjk > 0.3 * letters:
            return "same-language"
    return None


def guess_align(para_lines, block_bbox, page_width=None):
    if len(para_lines) == 1:
        x0, _, x1, _ = para_lines[0]["bbox"]
        if page_width:
            centre = (x0 + x1) / 2
            if abs(centre - page_width / 2) < 0.025 * page_width and (x1 - x0) < 0.85 * page_width and x0 > 0.12 * page_width:
                return "center"
        return "left"
    lefts = [l["bbox"][0] for l in para_lines]
    rights = [l["bbox"][2] for l in para_lines]
    centers = [(l["bbox"][0] + l["bbox"][2]) / 2 for l in para_lines]
    spread = lambda v: max(v) - min(v)
    size = para_lines[0]["size"]
    # a first-line indent over lines that share one left edge and end flush
    # with the first line is an ordinary paragraph, however its last line ends
    rest = lefts[1:]
    if (0.5 * size <= lefts[0] - min(rest) <= 4 * size and spread(rest) < 0.6 * size
            and abs(rights[0] - rights[1]) < 0.6 * size):
        return "justify" if spread(rights[:-1]) < 1.5 * size else "left"
    if spread(centers) < 0.6 * size and spread(lefts) > 1.5 * size:
        return "center"
    if spread(rights) < 0.6 * size and spread(lefts) > 1.5 * size:
        return "right"
    return "justify" if spread(rights[:-1] or rights) < 1.5 * size else "left"


def paragraph_lead(para_lines, bold, italic):
    """The bold or italic words a paragraph begins with, such as "Encoder:" or
    "Table 1:", so the translation can stress the same words. None if it has none."""
    def is_bold(s):
        return bool(s["flags"] & FLAG_BOLD or re.search(r"Bold|Black|-Medi", s["font"]))

    def is_italic(s):
        return bool(s["flags"] & FLAG_ITALIC)

    spans = []
    for ln in para_lines:
        spans += [(s["text"], s) for s in ln["spans"]] + [(" ", None)]
    total = sum(len(t.strip()) for t, _ in spans)
    for test, whole in ((is_bold, bold), (is_italic, italic)):
        if whole:
            continue
        text, both, last, gap = "", True, None, False
        mark = LIST_MARK_RE.match("".join(t for t, _ in spans[:6]) + " ")
        skip = mark.end() if mark else 0        # the bullet itself is seldom bold
        for t, s in spans:
            if skip > 0:
                skip -= len(t)
                if skip >= 0:
                    continue
                t = t[skip:]
            if s is None or not t.strip():
                text += t if text else ""
                continue
            if span_is_math(s) or not test(s):
                if text.strip() and re.match(r"[:.]", t):
                    text = text.rstrip() + t[0]
                if last and last.get("chars") and s.get("chars"):
                    ends = [c["bbox"][2] for c in last["chars"] if not c["c"].isspace()]
                    begins = [c["bbox"][0] for c in s["chars"] if not c["c"].isspace()]
                    gap = bool(ends and begins) and begins[0] - ends[-1] > 0.75 * s["size"]
                break
            last = s
            both = both and is_bold(s) and is_italic(s)
            text += t
        text = re.sub(r"\s+", " ", text).strip()
        if 2 <= len(text) <= 90 and len(text) < 0.6 * total:
            return {"text": text, "bold": test is is_bold, "italic": test is is_italic or both, "gap": gap}
    return None


def raised_numbers(para_lines):
    """Footnote marks and citation numbers above the line: [{"text", "at"}], `at`
    being roughly where in the paragraph. (Other superscripts count as formulas.)"""
    out, n = [], 0
    for ln in para_lines:
        baseline = line_baseline(ln)
        for s in ln["spans"]:
            t = s["text"].strip()
            if (re.match(r"^\d{1,3}(\s*[,–-]\s*\d{1,3})*$", t) and not span_is_math(s) and s["size"] < 0.85 * ln["size"]
                    and s.get("chars") and baseline - s["chars"][0]["origin"][1] > 0.15 * ln["size"]):
                out.append({"text": t, "at": n})
            n += len(s["text"])
        n += 1
    return out


def make_segment(page_no, idx, para_lines, block_bbox, lang, cjk_source, page_width=None):
    line_texts, formulas, plain_lines = build_segment_text(para_lines)
    text = join_lines(line_texts, cjk_source)
    plain = join_lines(plain_lines, cjk_source)
    weights = {}
    for ln in para_lines:
        n = len(ln["text"].strip())
        key = (ln["size"], ln["color"], ln["bold"], ln["flags"] & FLAG_ITALIC, ln["font"])
        weights[key] = weights.get(key, 0) + n
    (size, color, bold, italic, font), _ = max(weights.items(), key=lambda kv: kv[1])
    serif = bool(SERIF_FONT_RE.search(font)) or any(ln["flags"] & FLAG_SERIF for ln in para_lines)
    if re.search(r"(Helvet|Arial|Sans|Gothic|Hei|Grotesk|Calibri|Verdana|Segoe|Roboto|Inter|Lato|Myriad|Frutiger|Futura|Avenir)", font, re.I):
        serif = False
    mono = all(MONO_FONT_RE.search(s["font"]) or s["flags"] & FLAG_MONO for ln in para_lines for s in ln["spans"] if s["text"].strip())
    x0 = min(l["bbox"][0] for l in para_lines)
    y0 = min(l["bbox"][1] for l in para_lines)
    x1 = max(l["bbox"][2] for l in para_lines)
    y1 = max(l["bbox"][3] for l in para_lines)
    pitch = None
    if len(para_lines) > 1:
        baselines = [l["bbox"][3] for l in para_lines]
        diffs = [b - a for a, b in zip(baselines, baselines[1:]) if b > a]
        if diffs:
            diffs.sort()
            pitch = diffs[len(diffs) // 2]
    indent = 0.0
    if len(para_lines) > 1:
        indent = para_lines[0]["bbox"][0] - min(l["bbox"][0] for l in para_lines[1:])
        if indent < 0.5 * size:
            indent = 0.0
    style = {
        "size": round(size, 2),
        "color": "#%06x" % (color & 0xFFFFFF),
        "bold": bool(bold),
        "italic": bool(italic),
        "serif": serif,
        "mono": bool(mono),
        "align": guess_align(para_lines, block_bbox, page_width),
        "line_height": round(min(1.8, max(1.05, (pitch / size) if pitch else 1.2)), 3),
        "indent": round(indent, 2),
        "font": font,
    }
    skip = classify(text, plain, formulas, style, lang)
    seg = {
        "id": "p%d-%d" % (page_no, idx),
        "page": page_no,
        "bbox": [round(v, 2) for v in (x0, y0, x1, y1)],
        "block": [round(v, 2) for v in block_bbox],
        "lines": [[round(v, 2) for v in l["bbox"]] for l in para_lines],
        "bases": [round(line_baseline(l), 2) for l in para_lines],
        "text": text,
        "formulas": formulas,
        "style": style,
        "skip": skip,
    }
    lead = paragraph_lead(para_lines, bold, italic)
    if lead:
        seg["lead"] = lead
    if para_lines[-1].get("leader"):
        seg["leader"] = para_lines[-1]["leader"]
    raised = raised_numbers(para_lines)
    if raised:
        seg["raised"] = raised
    return seg


def page_segments(page, page_no, lang):
    flags = pymupdf.TEXT_PRESERVE_WHITESPACE | pymupdf.TEXT_MEDIABOX_CLIP
    try:
        flags |= pymupdf.TEXT_PRESERVE_LIGATURES
    except AttributeError:
        pass
    # rawdict: per-character origins give reliable baselines around formulas
    data = page.get_text("rawdict", flags=flags)
    for block in data.get("blocks", []):
        for line in block.get("lines", []):
            for span in line.get("spans", []):
                span["text"] = "".join(c["c"] for c in span.get("chars", []))
    segs = []
    idx = 0
    page_text = page.get_text("text") or ""
    cjk_source = len(CJK_RE.findall(page_text)) > 0.3 * max(1, letters_count(page_text))
    groups = []  # [block bbox, lines]
    for block in data.get("blocks", []):
        if block.get("type", 0) != 0:
            continue
        lines = []
        for line in block.get("lines", []):
            d = line.get("dir", (1, 0))
            if abs(d[0] - 1.0) > 0.02 or abs(d[1]) > 0.02:
                continue  # rotated / vertical text stays as is
            rec = line_record(line)
            if rec:
                lines.append(rec)
        if not lines:
            continue
        if groups and row_joinable(groups[-1][1][-1], lines[0]):
            # MuPDF began a new block in mid-line (after a fraction): rejoin it
            g = groups[-1]
            b = block["bbox"]
            g[0] = (min(g[0][0], b[0]), min(g[0][1], b[1]), max(g[0][2], b[2]), max(g[0][3], b[3]))
            g[1].extend(lines)
        else:
            groups.append([tuple(block["bbox"]), lines])
    for bbox, lines in groups:
        lines = join_prose_rows(merge_row_lines(absorb_stacked(split_leaders(lines))), bbox)
        for para in split_paragraphs(lines, bbox):
            segs.append(make_segment(page_no, idx, para, bbox, lang, cjk_source, page.rect.width))
            idx += 1
    mark_display_equations(segs, page.rect.width)
    mark_figure_text(page, segs)
    return segs


# ------------------------------------------------------------ reference lists

_SECTION_NO = r"(?:(?:\d{1,2}|[IVXL]{1,5}|[A-Z])[.)]?\s+)?"
REF_HEADING_RE = re.compile(
    "^" + _SECTION_NO
    + r"(references?(?:\s+and\s+notes|\s+cited)?|notes\s+and\s+references|(?:selected\s+)?bibliography|"
    r"works\s+cited|literature\s+cited|cited\s+literature|"
    r"références(?:\s+bibliographiques)?|bibliographie|literatur(?:verzeichnis)?|quellenverzeichnis|"
    r"referencias(?:\s+bibliográficas)?|bibliografía|bibliografia|riferimenti\s+bibliografici|"
    r"referências(?:\s+bibliográficas)?|список\s+(?:использованной\s+)?литературы|литература|"
    r"参考文献|参考资料|参考書目|引用文献|參考文獻|参考文獻|참고\s*문헌)"
    r"\s*[:：]?$",
    re.I,
)
# sections that may follow a reference list
AFTER_REFS_RE = re.compile(
    "^" + _SECTION_NO
    + r"(appendix|appendices|supplementary|supplemental|acknowledg|author\s+contributions|funding|"
    r"conflicts?\s+of\s+interest|competing\s+interests|data\s+availability|"
    r"anhang|annexe|apéndice|附录|附錄|致谢|致謝|付録|謝辞|부록)",
    re.I,
)
# what a bibliography entry (or a piece of one) looks like
REF_ENTRY_RE = re.compile(
    r"^\s*(\[\s*[\w+.\- ]{1,14}\]|\(\d{1,3}\)|\d{1,3}\.\s)"  # [12]  [Smi+20]  (12)  12.
    r"|\b(1[6-9]|20)\d\d[a-z]?\b"  # a year
    r"|\bet\s+al\b|\bpp?\.\s*\d|\bvol\.|\bdoi\b|arxiv|\bproc\.|\bjournal\b|\bin:",
    re.I,
)


def _squash(text):
    text = re.sub(r"\s+", " ", text).strip()
    return re.sub(r"(?<=[^\x00-\x7f])\s+(?=[^\x00-\x7f])", "", text)  # "参 考 文 献"


def is_ref_heading(seg):
    return bool(REF_HEADING_RE.match(_squash(seg["text"])))


def _next_section(seg, heading):
    """Rough check used before the entries' style is known."""
    t = _squash(seg["text"])
    if REF_ENTRY_RE.search(t):
        return False
    if AFTER_REFS_RE.match(t):
        return True
    st, hs = seg["style"], heading["style"]
    same = abs(st["size"] - hs["size"]) <= 0.3 and st["bold"] == hs["bold"] and len(t.split()) <= 14
    return same or st["size"] > hs["size"] + 0.3


def ends_references(seg, heading, entry_size):
    """True for the first heading after a reference list (appendix, next chapter...)."""
    if seg["skip"] in ("empty", "nonword"):
        return False  # page numbers
    t = _squash(seg["text"])
    if AFTER_REFS_RE.match(t) and not REF_ENTRY_RE.match(t):
        return True
    if len(t.split()) > 14 or REF_ENTRY_RE.search(t) or t.endswith((",", ";")):
        return False
    st, hs = seg["style"], heading["style"]
    heading_stands_out = hs["bold"] or hs["size"] > entry_size + 0.4
    like_heading = abs(st["size"] - hs["size"]) <= 0.3 and st["bold"] == hs["bold"] and heading_stands_out
    larger = st["size"] >= hs["size"] - 0.3 and st["size"] > entry_size + 0.4
    caps = _squash(heading["text"]).isupper() and t.isupper() and len(t.split()) <= 10
    return like_heading or larger or caps


def mark_references(segments):
    """Leaves bibliographies untranslated: the entries after a "References"
    heading, up to the next section (appendix, acknowledgements, a heading in
    the same style, a new chapter). The heading itself is still translated."""
    n = len(segments)
    i = 0
    while i < n:
        heading = segments[i]
        if not is_ref_heading(heading):
            i += 1
            continue
        # must be followed by entries (not a table-of-contents line)
        body = []
        for seg in segments[i + 1 : i + 16]:
            if seg["skip"] or is_ref_heading(seg):
                continue
            if len(body) == 6 or _next_section(seg, heading):
                break
            body.append(seg)
        entries = [s for s in body if REF_ENTRY_RE.search(s["text"])]
        if not entries or len(entries) * 2 < len(body):
            i += 1
            continue
        sizes = sorted(s["style"]["size"] for s in entries)
        entry_size = sizes[len(sizes) // 2]
        j = i + 1
        while j < n:
            seg = segments[j]
            if not is_ref_heading(seg):  # a repeated "References" header is translated like the heading
                if ends_references(seg, heading, entry_size):
                    break
                if not seg["skip"]:
                    seg["skip"] = "references"
            j += 1
        i = j


# ------------------------------------------------------------ heading numbers

# "1", "2.3", "3.", "A.1", "B.", "B)", "IV.", or a bare letter ("A  Proofs")
HEADING_NO_RE = re.compile(
    r"^(\d{1,2}(?:\.\d{1,2})*\.?|[A-Z](?:\.\d{1,2})+\.?|[A-Z][.)]|[IVX]{1,5}\.|[A-Z])\s+(?=[^\W\d_])"
)


def split_heading_numbers(segments):
    """Takes section numbers off headings before translation and keeps them in
    seg["prefix"]; the renderer puts them back. Models tend to drop or rewrite
    them, especially appendix letters ("A  Proof of Lemma 1")."""
    weights = {}
    for s in segments:
        if not s["skip"]:
            k = round(s["style"]["size"], 1)
            weights[k] = weights.get(k, 0) + len(s["text"])
    if not weights:
        return
    body = max(weights, key=weights.get)

    found = []
    for s in segments:
        st = s["style"]
        if s["skip"] or not (st["bold"] or st["size"] >= body + 0.5):
            continue
        if len(s.get("lines", [])) > 3 or len(s["text"].split()) > 16:
            continue
        m = HEADING_NO_RE.match(s["text"])
        if m:
            found.append((s, m, (round(st["size"], 1), st["bold"])))

    # a bare letter is ambiguous ("A Survey of...", Portuguese "O Método"): it
    # counts only when headings of the same style are numbered, or when
    # neighbouring letters (A, B) both start headings of that style
    numbered = {key for _, m, key in found if m.group(1)[0].isdigit()}
    letters = {}
    for _, m, key in found:
        if len(m.group(1)) == 1 and m.group(1).isalpha():
            letters.setdefault(key, set()).add(m.group(1))

    def sequence(key):
        ls = sorted(letters.get(key, ()))
        return any(ord(b) - ord(a) == 1 for a, b in zip(ls, ls[1:]))

    for s, m, key in found:
        no = m.group(1)
        if len(no) == 1 and no.isalpha() and key not in numbered and not sequence(key):
            continue
        s["prefix"] = no
        s["text"] = s["text"][m.end():]


CITATION_RE = re.compile(
    r"\[\d{1,3}(?:\s*[,–-]\s*\d{1,3})*\]"
    r"|\([A-Z][A-Za-z\-]+(?: et al\.)?(?:,? and [A-Z][A-Za-z\-]+)?,? (?:19|20)\d\d[a-z]?(?:;[^)]{0,80})?\)"
)
CHAPTER_RE = re.compile(
    r"^\s*(?:(?:chapter|part|book)\s+(?:\d+|[ivxlc]+|one|two|three|four|five|six|seven|eight|nine|ten)\b"
    r"|第\s*[一二三四五六七八九十百零〇\d]+\s*[章节回卷部篇])",
    re.I,
)
DIALOGUE_RE = re.compile(r'^\s*[“"‘「«]|[”"]\s*(?:said|asked|replied|cried|whispered|answered|shouted)\b')


def detect_doc_type(page_count, segments):
    """Guess what kind of document this is, so the translator can be told:
    "paper" (scientific/technical paper), "literature" (fiction),
    "humanities" (books and essays in the humanities and social sciences)
    or "general" (manuals, reports, everything else)."""
    pages = max(1, page_count)
    texts = [s["text"] for s in segments if not s.get("skip")]
    abstract = any(s["page"] < 2 and re.match(r"^\s*(abstract|摘\s*要)\b", s["text"], re.I) for s in segments)
    refs = any(s.get("skip") == "references" or is_ref_heading(s) for s in segments)
    cites = sum(len(CITATION_RE.findall(t)) for t in texts) / pages
    formulas = (sum(len(s.get("formulas") or []) for s in segments) + sum(1 for s in segments if s.get("skip") == "formula")) / pages
    score = 2 * abstract + 2 * refs + (2 if cites >= 1 else 1 if cites >= 0.3 else 0) + (formulas >= 1) + (1 if pages <= 60 else -1)
    if score >= 4:
        return "paper"
    paras = [t for t in texts if word_count(t) >= 5]
    if paras and sum(1 for t in paras if DIALOGUE_RE.search(t)) >= 0.12 * len(paras):
        return "literature"
    words = sorted(word_count(t) for t in paras)
    median = words[len(words) // 2] if words else 0
    chapters = sum(1 for s in segments if CHAPTER_RE.match(s["text"]) and len(s["text"]) < 80)
    code = sum(1 for s in segments if s.get("skip") == "code") / pages
    if (median >= 45 or chapters >= 2) and formulas < 0.5 and code < 0.5:
        return "humanities"
    return "general"


def cmd_extract(args):
    doc = pymupdf.open(args.input)
    if doc.needs_pass:
        fail("PDF 已加密，无法提取文字")
    pages = parse_pages(args.pages, doc.page_count)
    out = {
        "engine": ENGINE_VERSION,
        "page_count": doc.page_count,
        "title": (doc.metadata or {}).get("title") or "",
        "segments": [],
    }
    unreadable = []
    for n, pno in enumerate(pages):
        try:
            page = doc[pno]
            if page.rotation:
                page.remove_rotation()
            out["segments"].extend(page_segments(page, pno, args.lang))
        except Exception:  # this page stays as it is
            unreadable.append(pno + 1)
            sys.stderr.write("page %d: %s\n" % (pno + 1, traceback.format_exc()))
        progress("extract", n + 1, len(pages))
    if unreadable and len(unreadable) == len(pages):
        fail("PDF 文件已损坏，没有一页能解析")
    if not args.translate_references:
        mark_references(out["segments"])
    split_heading_numbers(out["segments"])
    out["doc_type"] = detect_doc_type(doc.page_count, out["segments"])
    if out["doc_type"] == "paper":
        mark_authors(out["segments"])
    with open(args.output + ".part", "w", encoding="utf-8") as f:
        json.dump(out, f, ensure_ascii=False)
    os.replace(args.output + ".part", args.output)
    total = len(out["segments"])
    todo = sum(1 for s in out["segments"] if not s["skip"])
    emit("done", segments=total, translatable=todo, doc_type=out["doc_type"], unreadable=unreadable,
         chars=sum(len(s["text"]) for s in out["segments"] if not s["skip"]))


def parse_pages(spec, count):
    if not spec:
        return list(range(count))
    pages = set()
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            a, b = part.split("-", 1)
            a = int(a) if a else 1
            b = int(b) if b else count
            pages.update(range(max(1, a) - 1, min(count, b)))
        else:
            p = int(part)
            if 1 <= p <= count:
                pages.add(p - 1)
    return sorted(pages)


# ------------------------------------------------------------------- fonts

# (target language prefix) -> {"serif": [...candidates], "sans": [...]}
# candidate = (font file, face name or None)
def system_asset_font(name):
    """Fonts macOS downloads on demand (PingFang) live under AssetsV2."""
    import glob
    found = glob.glob("/System/Library/AssetsV2/com_apple_MobileAsset_Font*/*/AssetData/" + name)
    return found[0] if found else "/System/Library/Fonts/" + name


FONT_CANDIDATES = {
    "zh-hans": {
        "serif": [("/System/Library/Fonts/Supplemental/Songti.ttc", "Songti SC Regular", "Songti SC Bold")],
        "sans": [(system_asset_font("PingFang.ttc"), "PingFang SC Regular", "PingFang SC Semibold"),
                 ("/System/Library/Fonts/Hiragino Sans GB.ttc", "Hiragino Sans GB W3", "Hiragino Sans GB W6"),
                 ("/System/Library/Fonts/STHeiti Light.ttc", "Heiti SC Light", "Heiti SC Light")],
    },
    "zh-hant": {
        "serif": [("/System/Library/Fonts/Supplemental/Songti.ttc", "Songti TC Regular", "Songti TC Bold")],
        "sans": [(system_asset_font("PingFang.ttc"), "PingFang TC Regular", "PingFang TC Semibold"),
                 ("/System/Library/Fonts/STHeiti Light.ttc", "Heiti TC Light", "Heiti TC Light")],
    },
    "ja": {
        "serif": [("/System/Library/Fonts/ヒラギノ明朝 ProN.ttc", "Hiragino Mincho ProN W3", "Hiragino Mincho ProN W6")],
        "sans": [("/System/Library/Fonts/ヒラギノ角ゴシック W3.ttc", None, None)],
    },
    "ko": {
        "serif": [("/System/Library/Fonts/Supplemental/AppleMyungjo.ttf", None, None)],
        "sans": [("/System/Library/Fonts/AppleSDGothicNeo.ttc", "Apple SD Gothic Neo Regular", "Apple SD Gothic Neo Bold")],
    },
}


# Latin letters and digits inside CJK text: (regular, bold) as (file, face)
_SUPP = "/System/Library/Fonts/Supplemental/"
LATIN_FONTS = {
    "serif": [((_SUPP + "Times New Roman.ttf", None), (_SUPP + "Times New Roman Bold.ttf", None)),
              (("/System/Library/Fonts/Times.ttc", "Times Roman"), ("/System/Library/Fonts/Times.ttc", "Times Bold"))],
    "sans": [(("/System/Library/Fonts/HelveticaNeue.ttc", "Helvetica Neue"), ("/System/Library/Fonts/HelveticaNeue.ttc", "Helvetica Neue Bold")),
             ((_SUPP + "Arial.ttf", None), (_SUPP + "Arial Bold.ttf", None))],
}
# relative size of Latin runs next to CJK glyphs (Times has a small x-height)
LATIN_SCALE = {"serif": 1.05, "sans": 1.0}

# characters set in the CJK font: ideographs, kana, hangul, CJK and full-width
# punctuation, and the quotes/dashes Chinese text uses
WIDE_CHARS = "\u2e80-\u2fdf\u3000-\u303f\u3040-\u30ff\u31c0-\u31ef\u3400-\u4dbf\u4e00-\u9fff\uac00-\ud7af\uf900-\ufaff\ufe30-\ufe4f\uff00-\uffef\u2018-\u201f\u2014\u2026\u00b7"


def lang_key(lang):
    l = lang.lower()
    if l.startswith("zh"):
        if "hant" in l or l.endswith("tw") or l.endswith("hk"):
            return "zh-hant"
        return "zh-hans"
    return l.split("-")[0]


def extract_face(path, face, dest):
    """Copy one face out of a .ttc so it can be subset and embedded."""
    if os.path.exists(dest):
        return dest
    if not os.path.exists(path):
        return None
    if not path.lower().endswith(".ttc"):
        return path
    from fontTools.ttLib import TTCollection
    coll = TTCollection(path, lazy=True)
    chosen = None
    for f in coll.fonts:
        names = {f["name"].getDebugName(4), f["name"].getDebugName(1)}
        if face is None or face in names:
            chosen = f
            break
    if chosen is None:
        chosen = coll.fonts[0]
    tmp = "%s.%d.tmp" % (dest, os.getpid())     # two windows may translate at once
    chosen.save(tmp)
    os.replace(tmp, dest)
    return dest


def tidy_fonts(font_dir):
    """Removes what earlier versions and interrupted runs left in the font cache."""
    now = time.time()
    for name in os.listdir(font_dir):
        path = os.path.join(font_dir, name)
        try:
            if (name.endswith(".font") and not name.startswith("face-")) or \
                    (name.endswith(".tmp") and now - os.path.getmtime(path) > 3600):
                os.remove(path)
        except OSError:
            pass


def subset_font(path, unicodes, dest, features=("*",)):
    """Keep only the glyphs this document needs (works for TrueType and CFF)."""
    from fontTools import subset
    opts = subset.Options()
    opts.layout_features = list(features)
    opts.notdef_outline = True
    opts.hinting = False
    opts.name_IDs = ["*"]
    opts.name_languages = ["*"]
    opts.drop_tables += ["DSIG", "meta", "morx", "kerx", "trak", "feat", "prop", "bsln", "lcar", "opbd", "just"]
    if "*" not in features:        # cjk_typeset places the glyphs itself: it needs no more than kerning
        opts.drop_tables += ["GSUB", "GDEF", "MATH", "BASE", "vhea", "vmtx", "VORG", "STAT"] + ([] if features else ["GPOS"])
        opts.name_IDs, opts.name_languages = [1, 2, 4, 6], [0x409]
    font = subset.load_font(path, opts, lazy=True)
    if "CFF " in font:
        # CID-keyed CFF (e.g. Hiragino): MuPDF maps glyphs by CID, so ids must not move
        opts.retain_gids = True
    sub = subset.Subsetter(opts)
    sub.populate(unicodes=unicodes)
    sub.subset(font)
    subset.save_font(font, dest, opts)
    return dest


# what the typesetter for Chinese and Japanese uses: (kind, script, style) ->
# candidates, each (file, face name, weight of a variable font)
KAITI = {"zh-hans": ("Kaiti SC Regular", "Kaiti SC Bold"), "zh-hant": ("Kaiti TC Regular", "Kaiti TC Bold")}
TEXT_LATIN = {
    ("serif", "regular"): [(_SUPP + "STIXTwoText.ttf", None, 400), (_SUPP + "Times New Roman.ttf", None, None)],
    ("serif", "bold"): [(_SUPP + "STIXTwoText.ttf", None, 700), (_SUPP + "Times New Roman Bold.ttf", None, None)],
    ("serif", "italic"): [(_SUPP + "STIXTwoText-Italic.ttf", None, 400), (_SUPP + "Times New Roman Italic.ttf", None, None)],
    ("serif", "bolditalic"): [(_SUPP + "STIXTwoText-Italic.ttf", None, 700), (_SUPP + "Times New Roman Bold Italic.ttf", None, None)],
    ("sans", "regular"): [("/System/Library/Fonts/HelveticaNeue.ttc", "Helvetica Neue", None), (_SUPP + "Arial.ttf", None, None)],
    ("sans", "bold"): [("/System/Library/Fonts/HelveticaNeue.ttc", "Helvetica Neue Bold", None), (_SUPP + "Arial Bold.ttf", None, None)],
    ("sans", "italic"): [("/System/Library/Fonts/HelveticaNeue.ttc", "Helvetica Neue Italic", None), (_SUPP + "Arial Italic.ttf", None, None)],
    ("sans", "bolditalic"): [("/System/Library/Fonts/HelveticaNeue.ttc", "Helvetica Neue Bold Italic", None), (_SUPP + "Arial Bold Italic.ttf", None, None)],
}


def font_face(path, name, weight, font_dir):
    """A single font file for one face of a collection or one weight of a variable font."""
    if not os.path.exists(path):
        return None
    if weight is None:
        tag = hashlib.md5(("%s|%s" % (path, name)).encode()).hexdigest()[:8]
        return extract_face(path, name, os.path.join(font_dir, "face-%s.font" % tag))
    dest = os.path.join(font_dir, "face-%s-%d.font" % (hashlib.md5(path.encode()).hexdigest()[:8], weight))
    if not os.path.exists(dest):
        from fontTools.ttLib import TTFont
        from fontTools.varLib import instancer
        font = instancer.instantiateVariableFont(TTFont(path), {"wght": weight})
        tmp = "%s.%d.tmp" % (dest, os.getpid())
        font.save(tmp)
        os.replace(tmp, dest)
    return dest


def typeset_fonts(lang, font_dir, work_dir, charset, needed):
    """Font files for cjk_typeset, cut down to the characters of this document:
    {(kind, "han" or "latin", style): file}. `needed` holds (kind, style)."""
    key = lang_key(lang)
    os.makedirs(font_dir, exist_ok=True)
    tidy_fonts(font_dir)
    marks = "，。、；：！？（）《》〈〉【】“”‘’—…·•–-’"
    han = sorted({ord(c) for c in charset} | {ord(c) for c in marks} | set(range(0x20, 0x7F)))
    latin = sorted({ord(c) for c in charset if ord(c) < 0x2E80} | {ord(c) for c in marks if ord(c) < 0x2E80} | set(range(0x20, 0x7F)))
    paths, symbols = {}, set()
    for kind, style in sorted(needed):
        wide = [(p, b if "bold" in style else r, None) for p, r, b in FONT_CANDIDATES[key][kind]]
        if "italic" in style and kind == "serif" and key in KAITI:
            # Chinese has no italics: emphasis is set in Kaiti
            wide.insert(0, (system_asset_font("Kaiti.ttc"), KAITI[key]["bold" in style], None))
        for script, cands, chars in (("han", wide, han), ("latin", TEXT_LATIN[(kind, style)], latin)):
            for path, name, weight in cands:
                try:
                    face = font_face(path, name, weight, font_dir)
                    if face:
                        dest = os.path.join(work_dir, "%s-%s-%s.font" % (kind, script, style))
                        paths[(kind, script, style)] = subset_font(face, chars, dest, ("kern",) if script == "latin" else ())
                        if script == "latin":
                            from fontTools.ttLib import TTFont
                            symbols |= {c for c in chars if c >= 0x2000} - set(TTFont(dest, lazy=True).getBestCmap())
                        break
                except Exception as e:
                    sys.stderr.write("font %s failed: %s\n" % (path, e))
    if symbols and os.path.exists(_SUPP + "STIXTwoMath.otf"):      # arrows, relations and the like
        try:
            dest = subset_font(_SUPP + "STIXTwoMath.otf", sorted(symbols), os.path.join(work_dir, "symbol.font"), ())
            paths.update({(kind, "symbol", "regular"): dest for kind, _ in needed})
        except Exception as e:
            sys.stderr.write("symbols: %s\n" % e)
    return paths


def prepare_fonts(lang, font_dir, work_dir, charset, needed):
    """Build CSS @font-face rules for the target language.

    Returns (css, archive, families). `needed` is a set of (kind, bold) pairs
    actually used by the document. Falls back to MuPDF's built-in fonts
    (Charis SIL + Droid Sans Fallback) when system fonts or fontTools are missing.
    """
    key = lang_key(lang)
    cands = FONT_CANDIDATES.get(key)
    families = {"serif": "serif", "sans": "sans-serif"}
    rules = []
    try:
        import fontTools  # noqa: F401
        have_ft = True
    except ImportError:
        have_ft = False
    if cands and font_dir and have_ft:
        os.makedirs(font_dir, exist_ok=True)
        unicodes = sorted(set(ord(c) for c in charset) | set(range(0x20, 0x7F)) | {0x3000, 0x3001, 0x3002, 0xFF0C, 0xFF1A, 0xFF1B})
        for kind in ("serif", "sans"):
            if not any(k == kind for k, _ in needed):
                continue
            for path, regular, bold in cands[kind]:
                try:
                    r = font_face(path, regular, None, font_dir)
                    if not r:
                        continue
                    faces = [("normal", r)]
                    if (kind, True) in needed and bold and bold != regular:
                        b = font_face(path, bold, None, font_dir)
                        if b:
                            faces.append(("bold", b))
                    fam = "dp%s" % kind
                    for weight, fpath in faces:
                        name = "%s-%s.font" % (kind, weight)
                        subset_font(fpath, unicodes, os.path.join(work_dir, name))
                        rules.append("@font-face {font-family: %s; src: url('%s'); font-weight: %s;}" % (fam, name, weight))
                    if len(faces) == 1:  # synthesize bold from regular
                        rules.append("@font-face {font-family: %s; src: url('%s-normal.font'); font-weight: bold;}" % (fam, kind))
                    families[kind] = fam
                    break
                except Exception as e:  # keep going with fallbacks
                    sys.stderr.write("font %s failed: %s\n" % (path, e))
    if key in ("zh-hans", "zh-hant", "ja", "ko") and font_dir and have_ft:
        latin = sorted(
            set(range(0x20, 0x7F))
            | {ord(c) for c in charset if ord(c) < 0x2e80 and not re.match("[%s]" % WIDE_CHARS, c)}
        )
        for kind in ("serif", "sans"):
            if not any(k == kind for k, _ in needed):
                continue
            for (rpath, rface), (bpath, bface) in LATIN_FONTS[kind]:
                try:
                    r = font_face(rpath, rface, None, font_dir)
                    if not r:
                        continue
                    b = None
                    if (kind, True) in needed:
                        b = font_face(bpath, bface, None, font_dir)
                    fam = "dplat%s" % kind
                    for weight, fpath in (("normal", r), ("bold", b or r)):
                        name = "latin-%s-%s.font" % (kind, weight)
                        if not os.path.exists(os.path.join(work_dir, name)):
                            subset_font(fpath, latin, os.path.join(work_dir, name))
                        rules.append("@font-face {font-family: %s; src: url('%s'); font-weight: %s;}" % (fam, name, weight))
                    families["latin-" + kind] = fam
                    if key != "ko":  # Korean particles attach to Latin words: no added space
                        families["space-latin"] = "1"
                    break
                except Exception as e:
                    sys.stderr.write("font %s failed: %s\n" % (rpath, e))
    css = "\n".join(rules) + "\n* {margin: 0; padding: 0;}\nbody {margin: 0;}"
    archive = pymupdf.Archive(work_dir)
    return css, archive, families


# ------------------------------------------------------------------- render

def strip_user_annotations(page):
    keep = {pymupdf.PDF_ANNOT_LINK, pymupdf.PDF_ANNOT_WIDGET} if hasattr(pymupdf, "PDF_ANNOT_LINK") else set()
    annots = list(page.annots() or [])
    for a in annots:
        if a.type[0] not in keep:
            page.delete_annot(a)


_WIDE = "[%s]" % WIDE_CHARS
_CJK = CJK_RE.pattern


def cjk_spacing(text):
    """Chinese/Japanese/Korean typesetting conventions for mixed text: one
    space between CJK characters and Latin words or numbers, none between CJK
    characters and formulas (those get a fixed gap instead)."""
    ph = PLACEHOLDER_RE.pattern
    text = re.sub(r"(%s)[ \t]+(?=%s)" % (_CJK, ph), r"\1", text)
    text = re.sub(r"(%s)[ \t]+(?=%s)" % (ph, _CJK), r"\1", text)
    text = re.sub(r"(%s)[ \t]*(?=[A-Za-z0-9])" % _CJK, r"\1 ", text)
    text = re.sub(r"([A-Za-z0-9%%])[ \t]*(?=%s)" % _CJK, r"\1 ", text)
    return text


def wrap_latin(text, family, size):
    """Escape `text`, putting runs of Latin letters and digits in their own font."""
    out = []
    pat = re.compile(r"(?P<ph>%s)|(?P<wide>%s+)|(?P<latin>[^{｛%s]+)|." % (PLACEHOLDER_RE.pattern, _WIDE, WIDE_CHARS), re.S)
    for m in pat.finditer(text):
        if m.group("ph"):
            out.append(m.group("ph"))
        elif m.group("latin") and m.group("latin").strip():
            out.append('<span style="font-family: %s; font-size: %.2fpx">%s</span>' % (family, size, html.escape(m.group("latin"))))
        else:
            out.append(html.escape(m.group(0)))
    return "".join(out)


def segment_html(seg, translation, families, scale_hint=1.0, fimgs=None, size_factor=1.0, line_height=None):
    st = seg["style"]
    kind = "serif" if st.get("serif") else "sans"
    size = st["size"] * scale_hint * size_factor
    latin = families.get("latin-" + kind)
    raw = translation.strip()
    if latin:
        if families.get("space-latin"):
            raw = cjk_spacing(raw)
        text = wrap_latin(raw, latin, size * LATIN_SCALE[kind])
    else:
        text = html.escape(raw)
    formulas = seg.get("formulas") or []
    fimgs = fimgs or {}

    used = set()

    gap = '<img src="%s" style="width:%.2fpx;height:1px"/>' % (SPACER_NAME, 0.22 * st["size"])

    def formula_html(i, pad_left=False, pad_right=False):
        if i in fimgs:
            # an invisible box of the formula's size; the original formula is
            # copied onto it after layout (see place_formulas)
            name, w, h = fimgs[i]
            box = '<img src="%s" style="width:%.2fpx;height:%.2fpx"/>' % (name, w, h)
            return (gap if pad_left else "") + box + (gap if pad_right else "")
        return '<span class="m">%s</span>' % formulas[i]["html"]

    def put_formula(m):
        i = int(m.group(1)) - 1
        if 0 <= i < len(formulas):
            used.add(i)
            before = m.string[m.start() - 1: m.start()]
            after = m.string[m.end(): m.end() + 1]
            # a little air between Chinese/Japanese/Korean text and a formula
            return formula_html(i, bool(CJK_RE.match(before)), bool(CJK_RE.match(after)))
        return ""

    if fimgs and not latin:
        text = re.sub(r"(%s)[ \t]+(?=%s)" % (_CJK, PLACEHOLDER_RE.pattern), r"\1", text)
        text = re.sub(r"(%s)[ \t]+(?=%s)" % (PLACEHOLDER_RE.pattern, _CJK), r"\1", text)

    text = PLACEHOLDER_RE.sub(put_formula, text)
    # a model that dropped a placeholder must not make the formula vanish
    missing = [i for i in range(len(formulas)) if i not in used]
    if missing:
        text += " " + " ".join(formula_html(i) for i in missing)
    text = text.replace("\n", "<br/>")
    if seg.get("prefix"):
        # section number kept out of translation
        prefix = wrap_latin(seg["prefix"], latin, size * LATIN_SCALE[kind]) if latin else html.escape(seg["prefix"])
        text = prefix + " " + text
    family = families[kind]
    align = st.get("align", "left")
    nlines = len(seg.get("lines", []))
    if align == "justify" and (nlines <= 1 or latin):
        # MuPDF justifies by stretching spaces only: in CJK text the few spaces
        # around Latin words would turn into wide gaps. CJK glyphs all have the
        # same width, so left-aligned lines end almost flush anyway.
        align = "left"
    lh = line_height if line_height else max(1.12, min(1.6, st.get("line_height", 1.2)))
    css = [
        "font-family: %s" % family,
        "font-size: %.2fpx" % size,
        "line-height: %.3f" % lh,
        "color: %s" % st.get("color", "#000000"),
        "text-align: %s" % align,
    ]
    if st.get("bold"):
        css.append("font-weight: bold")
    if seg.get("_indent_em") is not None:
        if seg["_indent_em"]:
            css.append("text-indent: %.2fpx" % (seg["_indent_em"] * size))
    elif st.get("indent"):
        css.append("text-indent: %.1fpx" % st["indent"])
    return '<div style="%s">%s</div>' % ("; ".join(css), text)


def redaction_rects(seg):
    rects = []
    for x0, y0, x1, y1 in seg["lines"]:
        h = y1 - y0
        # shrink vertically so neighbouring lines' glyphs are not hit
        rects.append(pymupdf.Rect(x0 - 0.5, y0 + 0.18 * h, x1 + 0.5, y1 - 0.18 * h))
    return rects


def fit_rect(seg, page_rect):
    x0, y0, x1, y1 = seg["bbox"]
    size = seg["style"]["size"]
    # tiny bit of breathing room; CJK glyphs are taller than Latin x-height
    return pymupdf.Rect(x0 - 0.5, y0 - 0.12 * size, x1 + 1.0, y1 + 0.18 * size) & page_rect


def apply_text_redactions(page, items, formula_rects=()):
    if formula_rects and hasattr(pymupdf, "PDF_REDACT_TEXT_NONE"):
        # first pass: vector strokes inside inline formulas (fraction bars,
        # radical overlines) go with the formula, which is copied elsewhere
        for r in formula_rects:
            page.add_redact_annot(r + (-0.8, -0.8, 0.8, 0.8), fill=False)
        page.apply_redactions(
            images=pymupdf.PDF_REDACT_IMAGE_NONE,
            graphics=pymupdf.PDF_REDACT_LINE_ART_REMOVE_IF_COVERED,
            text=pymupdf.PDF_REDACT_TEXT_NONE,
        )
    for seg, _ in items:
        for r in redaction_rects(seg):
            page.add_redact_annot(r, fill=False)
    for r in formula_rects:
        h = r.height
        page.add_redact_annot(pymupdf.Rect(r.x0, r.y0 + 0.1 * h, r.x1, r.y1 - 0.1 * h), fill=False)
    kwargs = {"images": pymupdf.PDF_REDACT_IMAGE_NONE}
    if hasattr(pymupdf, "PDF_REDACT_LINE_ART_NONE"):
        kwargs["graphics"] = pymupdf.PDF_REDACT_LINE_ART_NONE
    if hasattr(pymupdf, "PDF_REDACT_TEXT_REMOVE"):
        kwargs["text"] = pymupdf.PDF_REDACT_TEXT_REMOVE
    page.apply_redactions(**kwargs)


class PageSpace:
    """Knows where other content sits on a page, so a box can grow safely."""

    def __init__(self, page, page_segments):
        self.page = page
        self.text = [(s["id"], pymupdf.Rect(l)) for s in page_segments for l in s["lines"]]
        self.kept = [s for s in page_segments if s.get("skip")]
        self._graphics = None

    def tied(self, seg):
        """Text that stays where it is shares the line, such as the number of a
        heading: the translation has to stay next to it."""
        y0, y1 = seg["lines"][0][1], seg["lines"][0][3]
        return any(k["block"] == seg["block"] and _overlap(y0, y1, k["bbox"][1], k["bbox"][3]) > 0.5 * (y1 - y0)
                   for k in self.kept)

    def graphics(self):
        if self._graphics is None:
            rects = []
            try:
                rects += [pymupdf.Rect(i["bbox"]) for i in self.page.get_image_info()]
            except Exception:
                pass
            try:
                for d in self.page.get_drawings():
                    r = pymupdf.Rect(d["rect"])
                    # ignore hairlines spanning the page (rules, underlines)
                    if r.width * r.height > 4 or (r.width < 400 and r.height < 400):
                        rects.append(r)
            except Exception:
                pass
            self._graphics = rects
        return self._graphics

    def obstacles(self, seg_id):
        return [r for sid, r in self.text if sid != seg_id] + self.graphics()


def grown_rect(seg, base, space, page_rect):
    size = seg["style"]["size"]
    obstacles = space.obstacles(seg["id"])
    r = pymupdf.Rect(base)
    # single lines may run to the right edge of their block / free space
    if len(seg["lines"]) <= 1 and seg["style"].get("align") in ("left", "justify"):
        bx1 = max(r.x1, seg.get("block", seg["bbox"])[2] + 1, min(page_rect.x1 - 24, r.x1 + 6 * size))
        for o in obstacles:
            if o.y1 > r.y0 + 1 and o.y0 < r.y1 - 1 and o.x0 >= r.x1 - 1:
                bx1 = min(bx1, o.x0 - 2)
        r.x1 = max(r.x1, bx1)
    # grow downwards into empty space (at most ~1.5 lines)
    limit = r.y1 + 1.5 * size * seg["style"].get("line_height", 1.2)
    for o in obstacles:
        if o.x1 > r.x0 + 1 and o.x0 < r.x1 - 1 and o.y0 >= r.y1 - 1:
            limit = min(limit, o.y0 - 1)
    r.y1 = max(r.y1, min(limit, page_rect.y1 - 4))
    return r


# CJK text: (size factor, line height) from most to least comfortable. CJK
# glyphs fill the em box, so they look best a touch smaller than the Latin
# original and with more leading than Latin text needs.
CJK_STYLES = [(0.96, 1.5), (0.96, 1.42), (0.92, 1.42), (0.96, 1.32), (0.92, 1.32), (0.96, 1.22), (0.92, 1.22)]


def place_style(seg, translation, css, archive, families, rect, fimgs, style):
    """Lay out with a fixed style; (story, filled) if it fits in `rect`."""
    sf, lh = style
    story = pymupdf.Story(html=segment_html(seg, translation, families, fimgs=fimgs, size_factor=sf, line_height=lh),
                          user_css=css, archive=archive)
    more, filled = story.place(pymupdf.Rect(0, 0, rect.width, rect.height))
    return None if more else (story, filled)


def first_fitting_style(seg, translation, css, archive, families, rect, fimgs, cache):
    """Index of the most comfortable CJK_STYLES entry that fits (binary search)."""
    lo, hi = 0, len(CJK_STYLES)
    while lo < hi:
        mid = (lo + hi) // 2
        placed = place_style(seg, translation, css, archive, families, rect, fimgs, CJK_STYLES[mid])
        if placed:
            cache[mid] = placed
            hi = mid
        else:
            lo = mid + 1
    return lo


def flow_shifts(placed_items, space):
    """How far each paragraph moves up so the gaps between paragraphs stay as
    in the original even when the translation needs fewer lines. Only within
    an uninterrupted run of text in one column; the space saved collects
    before the next heading, figure or equation."""
    shifts = {}
    done = []
    for seg, rect, placed in sorted(placed_items, key=lambda x: x[0]["bbox"][1]):
        b = pymupdf.Rect(seg["bbox"])
        size = seg["style"]["size"]
        prev = None
        for item in done:
            a = pymupdf.Rect(item[0]["bbox"])
            if a.y1 > b.y0 + 1 or min(a.x1, b.x1) - max(a.x0, b.x0) < 0.5 * min(a.width, b.width):
                continue
            if prev is None or a.y1 > prev[0]["bbox"][3]:
                prev = item
        shift = 0.0
        if prev is not None and not space.tied(seg):
            a_seg, a_rect, (a_story, a_filled) = prev
            a = pymupdf.Rect(a_seg["bbox"])
            # same text size only: a footnote never follows the body text up
            if b.y0 - a.y1 < 3 * size and abs(a_seg["style"]["size"] - size) < 0.6:
                corridor = pymupdf.Rect(max(a.x0, b.x0), a.y1 + 0.5, min(a.x1, b.x1), b.y0 - 0.5)
                ids = (a_seg["id"], seg["id"])
                blocked = any(r.intersects(corridor) for sid, r in space.text if sid not in ids) or any(
                    (r + (-0.5, -1, 0.5, 1)).intersects(corridor) for r in space.graphics()  # rules have no height
                )
                if not blocked:
                    unused = 0.0
                    if len(a_seg["lines"]) >= 2 and a_filled is not None:
                        unused = max(0.0, a.y1 - (a_rect.y0 + a_filled[3]))
                    shift = shifts[a_seg["id"]] + unused
        shifts[seg["id"]] = shift
        done.append((seg, rect, placed))
    return shifts


def choose_styles(items, css, archive, families, page_rect, fimgs, space=None):
    """Pick a style per paragraph; body paragraphs of one size share the style
    most of them can afford, so line spacing is even across the page."""
    plans = []
    for seg, t in items:
        rect = fit_rect(seg, page_rect)
        cache = {}
        k = len(CJK_STYLES)
        if not (rect.is_empty or rect.width < 2 or rect.height < 2):
            try:
                k = first_fitting_style(seg, t, css, archive, families, rect, fimgs.get(seg["id"]), cache)
            except Exception:
                pass
        plans.append([seg, t, rect, k, cache])
    groups = {}
    for seg, _, _, k, _ in plans:
        if len(seg["lines"]) >= 2 and k < len(CJK_STYLES):
            groups.setdefault(round(seg["style"]["size"] * 2), []).append(k)
    shared = {g: sorted(ks)[int(0.7 * (len(ks) - 1))] for g, ks in groups.items()}
    out = {}
    for seg, t, rect, k, cache in plans:
        if len(seg["lines"]) >= 2:
            k = max(k, shared.get(round(seg["style"]["size"] * 2), 0))
        placed = None
        while k < len(CJK_STYLES) and placed is None:
            placed = cache.get(k) or place_style(seg, t, css, archive, families, rect, fimgs.get(seg["id"]), CJK_STYLES[k])
            if placed is None:
                k += 1
        out[seg["id"]] = (rect, placed, 0.0)
    if space is not None:
        shifts = flow_shifts([(sg, r, p) for sg, (r, p, _) in zip([x[0] for x in plans], out.values()) if p is not None], space)
        for sid, sh in shifts.items():
            r, p, _ = out[sid]
            out[sid] = (r, p, sh)
    return out


def fit_story(seg, translation, css, archive, families, rect, fimgs=None, style=(1.0, None)):
    story = pymupdf.Story(html=segment_html(seg, translation, families, fimgs=fimgs, size_factor=style[0], line_height=style[1]),
                          user_css=css, archive=archive)
    fit = story.fit_scale(
        pymupdf.Rect(0, 0, rect.width, rect.height),
        scale_min=1,
        scale_max=None,
        flags=pymupdf.mupdf.FZ_PLACE_STORY_FLAG_NO_OVERFLOW,
    )
    if not fit.big_enough:
        return None, None, None
    return story, fit, 1.0 / fit.parameter


def draw_segment(dev, seg, translation, css, archive, families, page_rect, space=None, fimgs=None,
                 style=(1.0, None), placed=None, shift=0.0):
    """Typeset one paragraph into its original box; returns the scale used.
    `placed` is a story already laid out to fit (see choose_styles)."""
    if placed is not None:
        story, filled = placed
        rect = fit_rect(seg, page_rect)
        dy = 0.0
        if len(seg.get("lines", [])) <= 1 and filled is not None:
            dy = max(0.0, (rect.height - (filled[3] - filled[1])) / 2.0)
        story.draw(dev, pymupdf.Matrix(1, 0, 0, 1, rect.x0, rect.y0 + dy - shift))
        note_placement(seg, filled, 1.0, rect.x0, rect.y0 + dy - shift)
        return 1.0
    rect = fit_rect(seg, page_rect)
    if rect.is_empty or rect.width < 2 or rect.height < 2:
        return None
    story, fit, scale = fit_story(seg, translation, css, archive, families, rect, fimgs, style)
    if story is not None and scale < 0.97 and space is not None:
        bigger = grown_rect(seg, rect, space, page_rect)
        if bigger.width > rect.width + 0.5 or bigger.height > rect.height + 0.5:
            s2, f2, sc2 = fit_story(seg, translation, css, archive, families, bigger, fimgs, style)
            if s2 is not None and sc2 > scale + 0.02:
                story, fit, scale, rect = s2, f2, sc2, bigger
    if story is None:
        return None
    # vertically centre single-line boxes (headings, captions)
    dy = 0.0
    if len(seg.get("lines", [])) <= 1 and fit.filled is not None:
        filled_h = (fit.filled[3] - fit.filled[1]) * scale
        base_h = fit_rect(seg, page_rect).height
        dy = max(0.0, (min(rect.height, base_h) - filled_h) / 2.0)
    story.draw(dev, pymupdf.Matrix(scale, 0, 0, scale, rect.x0, rect.y0 + dy))
    note_placement(seg, fit.filled, scale, rect.x0, rect.y0 + dy)
    return scale


def note_placement(seg, filled, scale, dx, dy):
    """Remember where the translation ended up, for the layout file."""
    b = seg["bbox"]
    if filled is None:
        seg["_placed"] = list(b)
        return
    seg["_placed"] = [min(b[0], filled[0] * scale + dx), filled[1] * scale + dy,
                      max(b[2], filled[2] * scale + dx), filled[3] * scale + dy]


def write_layout(path, items):
    """Where each translated paragraph is, in the original ("from") and in the
    translation ("to"): page points, origin at the top left of the page. The
    reader uses it to light up matching paragraphs."""
    out = [{"id": seg["id"], "page": seg["page"], "from": [round(v, 2) for v in seg["bbox"]],
            "to": [round(v, 2) for v in seg["_placed"]]} for seg, _ in items if "_placed" in seg]
    tmp = path + ".part"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(out, f)
    os.replace(tmp, path)


FORMULA_DPI = 600


def thin_strokes(page):
    """Short horizontal/vertical strokes: fraction bars, radical overlines."""
    out = []
    try:
        for d in page.get_drawings():
            r = pymupdf.Rect(d["rect"])
            w = (d.get("width") or 0.5) / 2
            if r.height < 1.5 and r.width < 120:
                out.append(pymupdf.Rect(r.x0, r.y0 - w, r.x1, r.y1 + w))
            elif r.width < 1.5 and r.height < 40:
                out.append(pymupdf.Rect(r.x0 - w, r.y0, r.x1 + w, r.y1))
    except Exception:
        pass
    return out


def formula_clip(fm, strokes, neighbours=(), size=10.0):
    clip = pymupdf.Rect(fm["bbox"])
    # glyph boxes are taller than the ink: keep the lines above and below out
    base = fm.get("base")
    if base is not None:
        for x0, x1, b, sz in neighbours:
            if x1 <= clip.x0 or x0 >= clip.x1 or abs(b - base) < 0.5 * sz:
                continue
            if b < base:
                clip.y0 = max(clip.y0, min(b + 0.22 * sz, base - 0.5 * size))
            else:
                clip.y1 = min(clip.y1, max(b - 0.69 * sz, base + 0.1 * size))
    probe = clip + (-1, -1, 1, 1)
    for r in strokes:
        if r.intersects(probe) and r.width <= clip.width + 6:
            clip |= r
    return clip


SPACER_NAME = "formula-gap.png"


def blank_png(width, height=1):
    """A transparent 1-pixel-high image; its pixel width identifies it."""
    pix = pymupdf.Pixmap(pymupdf.csRGB, pymupdf.IRect(0, 0, width, height), True)
    pix.clear_with()  # no value: alpha 0 too (clear_with(0) would be opaque black)
    return pix.tobytes("png")


def formula_boxes(page, items, page_segments=()):
    """The inline formulas of the translated paragraphs, as {seg id: {formula
    index: (clip, above, below)}}: where each is in the original and how far it
    reaches above and below the baseline."""
    strokes = thin_strokes(page)
    neighbours = [
        (l[0], l[2], b, s["style"]["size"])
        for s in page_segments
        for l, b in zip(s["lines"], s.get("bases") or [])
    ]
    out = {}
    for seg, _ in items:
        for i, fm in enumerate(seg.get("formulas") or []):
            if not fm.get("bbox"):
                continue
            clip = formula_clip(fm, strokes, neighbours, seg["style"]["size"])
            if clip.is_empty or clip.width < 0.5 or clip.height < 0.5:
                continue
            base = fm.get("base", clip.y1)
            base = min(max(base, clip.y0 + 0.3 * clip.height), clip.y1)
            out.setdefault(seg["id"], {})[i] = (clip, base - clip.y0, clip.y1 - base)
    return out


def plan_formulas(pno, items, archive, boxes):
    """Give every inline formula an invisible placeholder of its size. Returns
    ({seg id: {formula index: (img, w, h)}}, {placeholder no: (clip, above, below)})."""
    fimgs, places = {}, {}
    n = 0
    for seg, _ in items:
        m = {}
        for i, (clip, above, below) in boxes.get(seg["id"], {}).items():
            # deep formulas (fractions) are raised so they do not run into
            # the next line: the layout only leaves room for descenders
            extra = max(0.0, below - 0.22 * seg["style"]["size"])
            n += 1
            name = "formula-%d-%d.png" % (pno, n)
            archive.add((blank_png(n), name))
            m[i] = (name, clip.width, above + extra)
            places[n] = (clip, above + extra, below - extra)
        if m:
            fimgs[seg["id"]] = m
    return fimgs, places


def copy_formulas(page, src_page, copies):
    """Copy original formulas to where the typesetter left room for them: [(clip, target)]."""
    cache = {}
    for clip, target in copies:
        key = tuple(clip)
        if key not in cache:
            cache[key] = src_page.get_pixmap(clip=clip, dpi=FORMULA_DPI, alpha=True).tobytes("png")
        page.insert_image(target, stream=cache[key], keep_proportion=False)


def typeset_page(dev, items, page_segs, space, page_rect, fonts, lang, boxes, body):
    """Lay out and draw the translated paragraphs of a page with cjk_typeset.
    Returns (number of paragraphs set smaller, formulas to copy)."""
    formulas = {sid: {i + 1: (c.width, a, b) for i, (c, a, b) in m.items()} for sid, m in boxes.items()}
    composer = cjk_typeset.PageComposer(items, page_segs, space, page_rect, fonts, lang, formulas, body)
    canvas = cjk_typeset.Canvas()
    small = composer.draw(canvas)
    canvas.paint(dev)
    scale = {b.seg["id"]: b.scale for b in composer.blocks}
    copies = []
    for sid, k, x, y in canvas.formulas:
        clip, above, below = boxes[sid][k - 1]
        z = scale[sid]
        copies.append((clip, pymupdf.Rect(x, y - above * z, x + clip.width * z, y + below * z)))
    return small, copies


def place_formulas(page, overlay_page, src_page, places):
    """Copy each original formula onto its placeholder in the laid-out text,
    keeping its baseline (fractions and subscripts reach below it)."""
    if not places:
        return
    try:
        infos = overlay_page.get_image_info()
    except Exception:
        return
    cache = {}
    for info in infos:
        if info.get("height") != 1 or info.get("width") not in places:
            continue
        clip, above, below = places[info["width"]]
        b = pymupdf.Rect(info["bbox"])
        if b.is_empty or b.height <= 0 or above <= 0:
            continue
        k = b.height / above
        target = pymupdf.Rect(b.x0, b.y1 - above * k, b.x1, b.y1 + below * k)
        png = cache.get(info["width"])
        if png is None:
            pix = src_page.get_pixmap(clip=clip, dpi=FORMULA_DPI, alpha=True)
            png = cache[info["width"]] = pix.tobytes("png")
        page.insert_image(target, stream=png, keep_proportion=False)


def mark_book_indents(segments, translations):
    """Chinese/Japanese books start every paragraph with a two-character
    indent; a paragraph carried over from the previous page does not."""
    body = [s for s in segments if not s.get("skip") and translations.get(s["id"])]
    if not body:
        return
    weights = {}
    for s in body:
        k = round(s["style"]["size"] * 2) / 2
        weights[k] = weights.get(k, 0) + len(s["text"])
    body_size = max(weights.items(), key=lambda kv: kv[1])[0]
    prev = None
    for s in body:
        st = s["style"]
        is_body = (
            abs(st["size"] - body_size) <= 0.6
            and not st.get("bold")
            and st.get("align") in ("left", "justify")
            and len(s["text"]) >= 15
            and not LIST_MARK_RE.match(s["text"])
            and not CAPTION_RE.match(s["text"])
        )
        if not is_body:  # headings, lists and captions keep their own layout
            continue
        first = s["text"].lstrip()[:1]
        carried = first.islower() or (
            prev is not None and prev["page"] != s["page"] and not SENTENCE_END_RE.search(prev["text"])
        )
        s["_indent_em"] = 0 if carried else 2
        prev = s


def cmd_render(args):
    with open(args.segments, encoding="utf-8") as f:
        segdata = json.load(f)
    with open(args.translations, encoding="utf-8") as f:
        translations = json.load(f)
    everything = segdata["segments"]
    only = None
    if args.pages:  # the translation is still going on: just the pages that are ready
        only = set(parse_pages(args.pages, max((s["page"] for s in segdata["segments"]), default=0) + 1))
        segdata["segments"] = [s for s in segdata["segments"] if s["page"] in only]
    book = getattr(args, "doc_type", "paper") in ("humanities", "literature")
    typeset = cjk_typeset is not None and args.font_dir and lang_key(args.lang) in ("zh-hans", "zh-hant", "ja")
    by_page = {}
    all_by_page = {}
    charset = set()
    needed = set()
    for seg in segdata["segments"]:
        all_by_page.setdefault(seg["page"], []).append(seg)
        t = translations.get(seg["id"])
        if typeset and t and not CJK_RE.search(t):
            continue  # names, units, addresses: nothing was translated, so the original stays
        if t and t.strip() and not seg.get("skip"):
            by_page.setdefault(seg["page"], []).append((seg, t))
            charset.update(t)
            for fm in seg.get("formulas") or []:
                charset.update(fm["text"])
            needed.add(("serif" if seg["style"].get("serif") else "sans", bool(seg["style"].get("bold"))))
    weights = {}
    for seg in everything:
        if not seg.get("skip"):
            k = round(seg["style"]["size"] * 2) / 2
            weights[k] = weights.get(k, 0) + len(seg["text"])
    body = max(weights, key=weights.get) if weights else 10.0
    import tempfile
    work_dir = tempfile.mkdtemp(prefix="dualpdf-")
    try:
        progress("fonts", 0, 1)
        fonts = None
        if typeset:
            try:
                for seg in everything:
                    seg.pop("_indent_em", None)
                cjk_typeset.mark_indents(everything, book)
                styles = set()
                for items in by_page.values():
                    for seg, _ in items:
                        st, lead = seg["style"], seg.get("lead") or {}
                        for b, i in {(bool(st.get("bold")), bool(st.get("italic"))),
                                     (bool(st.get("bold") or lead.get("bold")), bool(st.get("italic") or lead.get("italic")))}:
                            styles.add(("serif" if st.get("serif") else "sans", ("bold" if b else "") + ("italic" if i else "") or "regular"))
                        charset.update(seg.get("prefix") or "")
                styles |= {(kind, "regular") for kind, _ in styles}
                paths = typeset_fonts(args.lang, args.font_dir, work_dir, charset, styles)
                if all((kind, "han", "regular") in paths for kind, _ in styles):
                    fonts = cjk_typeset.Fonts(paths)
            except Exception as e:
                sys.stderr.write("typesetter: %s\n" % e)
        if fonts is None and book and target_is_cjk(args.lang):
            mark_book_indents(segdata["segments"], translations)
        simple = []

        def simple_fonts():  # for other languages, and for a page the typesetter cannot do
            if not simple:
                css, archive, families = prepare_fonts(args.lang, args.font_dir, work_dir, charset, needed)
                archive.add((blank_png(1, 2), SPACER_NAME))  # 2 px high: never taken for a formula
                simple.extend((css, archive, families))
            return simple

        if fonts is None:
            simple_fonts()
        progress("fonts", 1, 1)
        doc = pymupdf.open(args.input)
        src = pymupdf.open(args.input)  # untouched copy: formulas are copied from it
        total = doc.page_count
        formula_places, formula_copies = {}, {}
        overlay_path = os.path.join(work_dir, "overlay.pdf")
        writer = pymupdf.DocumentWriter(overlay_path)
        overlay_pages = {}
        shrunk = failed = 0
        todo = range(total) if only is None else sorted(p for p in only if p < total)
        made, drawing, simpler, spoiled = 0, False, 0, []

        def set_page(pno):
            nonlocal made, drawing, simpler, shrunk, failed
            page = doc[pno]
            if args.strip_annotations:
                strip_user_annotations(page)
            items = by_page.get(pno)
            if items:
                boxes = {}
                if not page.rotation:
                    boxes = formula_boxes(page, items, all_by_page.get(pno, []))
                if page.rotation:
                    page.remove_rotation()
                page_segs = all_by_page.get(pno, [])
                dots = []
                if fonts is not None:
                    ends = [seg["leader"] for seg, _ in items if seg.get("leader")]
                    dots = [s for s in page_segs if s.get("skip") and LEADER_RE.fullmatch(s["text"]) and any(
                        abs(s["bbox"][0] - e[0]) < 3 and s["bbox"][1] < e[2] < s["bbox"][3] for e in ends)]
                    page_segs = [s for s in page_segs if s not in dots]
                apply_text_redactions(page, items + [(s, "") for s in dots], [c for m in boxes.values() for c, _, _ in m.values()])
                prect = page.rect
                dev = writer.begin_page(pymupdf.Rect(0, 0, prect.width, prect.height))
                drawing = True
                local_rect = pymupdf.Rect(0, 0, prect.width, prect.height)
                space = PageSpace(page, page_segs)
                if fonts is not None:
                    try:
                        small, formula_copies[pno] = typeset_page(dev, items, page_segs, space, local_rect,
                                                                  fonts, args.lang, boxes, body)
                        shrunk += small
                        writer.end_page()
                        drawing = False
                        overlay_pages[pno] = made
                        made += 1
                        return
                    except Exception:
                        simpler += 1
                        writer.end_page()  # may hold half of the paragraphs: start on a fresh one
                        made += 1
                        dev = writer.begin_page(pymupdf.Rect(0, 0, prect.width, prect.height))
                        sys.stderr.write("typesetter on page %d: %s\n" % (pno + 1, traceback.format_exc()))
                css, archive, families = simple_fonts()
                fimgs, formula_places[pno] = plan_formulas(pno, items, archive, boxes)
                styles = {}
                if any(k.startswith("latin-") for k in families):  # CJK target
                    try:
                        styles = choose_styles(items, css, archive, families, local_rect, fimgs, space)
                    except Exception as e:
                        sys.stderr.write("styles on page %d: %s\n" % (pno + 1, e))
                for seg, t in items:
                    try:
                        _, placed, shift = styles.get(seg["id"], (None, None, 0.0))
                        scale = draw_segment(dev, seg, t, css, archive, families, local_rect, space, fimgs.get(seg["id"]),
                                             style=(0.96, None) if styles else (1.0, None), placed=placed, shift=shift)
                    except Exception as e:
                        sys.stderr.write("segment %s failed: %s\n" % (seg["id"], e))
                        scale = None
                    if scale is None:
                        failed += 1
                    elif scale < 0.999:
                        shrunk += 1
                writer.end_page()
                drawing = False
                overlay_pages[pno] = made
                made += 1

        for pno in todo:
            try:
                set_page(pno)
            except Exception:  # this page stays as it is
                sys.stderr.write("page %d: %s\n" % (pno + 1, traceback.format_exc()))
                spoiled.append(pno)
                if drawing:
                    writer.end_page()
                    drawing = False
                    made += 1
            progress("render", pno + 1, total)
        writer.close()
        if overlay_pages:
            overlay = pymupdf.open(overlay_path)
            for pno, k in overlay_pages.items():
                page = doc[pno]
                try:
                    page.show_pdf_page(page.rect, overlay, k, keep_proportion=False)
                except Exception:
                    sys.stderr.write("page %d: %s\n" % (pno + 1, traceback.format_exc()))
                    spoiled.append(pno)
                    continue
                try:
                    place_formulas(page, overlay[k], src[pno], formula_places.get(pno))
                    copy_formulas(page, src[pno], formula_copies.get(pno) or [])
                except Exception as e:
                    sys.stderr.write("formulas on page %d: %s\n" % (pno + 1, e))
        for pno in spoiled:  # its text may be gone already: the original page again
            doc.insert_pdf(src, from_page=pno, to_page=pno, start_at=pno + 1 if pno + 1 < doc.page_count else -1)
            doc.delete_page(pno)
            if args.strip_annotations:
                strip_user_annotations(doc[pno])
        progress("save", 0, 1)
        tmp = args.output + ".part"
        if only is None:
            doc.save(tmp, garbage=3, deflate=True, deflate_fonts=True)
        else:
            ready = pymupdf.open()
            for pno in todo:
                ready.insert_pdf(doc, from_page=pno, to_page=pno, links=False)
            ready.save(tmp)
        os.replace(tmp, args.output)
        if args.layout:
            write_layout(args.layout, [it for items in by_page.values() for it in items])
        progress("save", 1, 1)
        emit("done", output=args.output, pages=total, translated_pages=len(overlay_pages) - len(set(spoiled) & set(overlay_pages)),
             shrunk=shrunk, failed=failed, simpler=simpler, spoiled=[p + 1 for p in spoiled])
    finally:
        import shutil
        shutil.rmtree(work_dir, ignore_errors=True)
        if os.path.exists(args.output + ".part"):
            os.remove(args.output + ".part")


# ---------------------------------------------------------------- bilingual


def cmd_bilingual(args):
    left = pymupdf.open(args.left)
    right = pymupdf.open(args.right)
    out = pymupdf.open()
    if args.mode != "alternate":
        # show_pdf_page copies page content only: burn highlights/notes in first
        # (these are in-memory copies; the user's files are not touched)
        for d in (left, right):
            try:
                d.bake(annots=True, widgets=False)
            except Exception as e:  # older PyMuPDF
                print(f"bake failed: {e}", file=sys.stderr)
    n = min(left.page_count, right.page_count)
    for i in range(n):
        lp, rp = left[i], right[i]
        if args.mode == "alternate":
            out.insert_pdf(left, from_page=i, to_page=i)
            out.insert_pdf(right, from_page=i, to_page=i)
        else:
            w = lp.rect.width + rp.rect.width
            h = max(lp.rect.height, rp.rect.height)
            page = out.new_page(width=w, height=h)
            page.show_pdf_page(pymupdf.Rect(0, 0, lp.rect.width, lp.rect.height), left, i)
            page.show_pdf_page(pymupdf.Rect(lp.rect.width, 0, w, rp.rect.height), right, i)
        progress("bilingual", i + 1, n)
    toc = left.get_toc(simple=True)
    if toc and args.mode == "alternate":
        out.set_toc([[lvl, title, (p - 1) * 2 + 1] for lvl, title, p in toc if p >= 1])
    elif toc:
        out.set_toc([[lvl, title, p] for lvl, title, p in toc if p >= 1])
    tmp = args.output + ".part"
    out.save(tmp, garbage=3, deflate=True)
    os.replace(tmp, args.output)
    emit("done", output=args.output, pages=out.page_count)


# --------------------------------------------------------------------- main


def cmd_check(args):
    if pymupdf is None:
        emit("done", ok=False, message="未安装 PyMuPDF")
        return
    try:
        import fontTools  # noqa: F401
        ft = True
    except ImportError:
        ft = False
    emit("done", ok=True, engine=ENGINE_VERSION, pymupdf=pymupdf.VersionBind, fonttools=ft,
         python=sys.version.split()[0])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("check")
    e = sub.add_parser("extract")
    e.add_argument("--input", required=True)
    e.add_argument("--output", required=True)
    e.add_argument("--pages")
    e.add_argument("--translate-references", action="store_true", help="also translate bibliography entries")
    e.add_argument("--lang", default="zh-Hans")
    r = sub.add_parser("render")
    r.add_argument("--input", required=True)
    r.add_argument("--segments", required=True)
    r.add_argument("--translations", required=True)
    r.add_argument("--output", required=True)
    r.add_argument("--lang", default="zh-Hans")
    r.add_argument("--font-dir")
    r.add_argument("--layout", help="also write where each translated paragraph was placed (JSON)")
    r.add_argument("--strip-annotations", action="store_true")
    r.add_argument("--pages", help="write a PDF with only these pages, e.g. 1,4-6 (while the rest is being translated)")
    r.add_argument("--doc-type", default="paper", help="paper, humanities, literature or general")
    b = sub.add_parser("bilingual")
    b.add_argument("--left", required=True)
    b.add_argument("--right", required=True)
    b.add_argument("--output", required=True)
    b.add_argument("--mode", choices=["side", "alternate"], default="side")
    args = p.parse_args()
    # stopped by the app: leave through the "finally" blocks, which remove temporary files
    signal.signal(signal.SIGTERM, lambda number, frame: sys.exit(128 + number))
    if args.cmd != "check" and pymupdf is None:
        fail("未安装 PyMuPDF，请在设置 → 排版引擎中安装")
    try:
        {"check": cmd_check, "extract": cmd_extract, "render": cmd_render, "bilingual": cmd_bilingual}[args.cmd](args)
    except SystemExit:
        raise
    except Exception as e:
        sys.stderr.write(traceback.format_exc())
        fail(reason(e))


if __name__ == "__main__":
    main()
