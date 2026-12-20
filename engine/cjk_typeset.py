"""Typesetting of Chinese and Japanese paragraphs.

MuPDF's HTML layout breaks CJK text wherever a line is full and leaves the
right edge ragged. This module follows the conventions of book typesetting
(W3C "Requirements for Chinese Text Layout") instead:

- every line of a paragraph is exactly as wide as the column; the breaks of
  the whole paragraph are chosen together (Knuth-Plass), so the space that has
  to be spread is small and even;
- punctuation gives up its built-in white space first: none at the ends of a
  line, little between two marks, some everywhere else;
- no line starts with a closing mark or ends with an opening one, numbers stay
  with "图" and "表", the last line is never a single character, and words are
  not split when there is a choice;
- Latin letters and digits come from a matching Latin font, kerned, with a
  thin space (not a space character) next to Chinese characters;
- baselines are evenly spaced whatever a line contains.

A paragraph becomes boxes (a character, a word, a formula) and the joints
between them. All measures are in points unless a name ends in `_em`.
"""

import re

import pymupdf

mupdf = pymupdf.mupdf

PLACEHOLDER = re.compile(r"[{｛]\s*[vV]\s*(\d+)\s*[}｝]")

HAN = "\u2e80-\u2fdf\u3005-\u3007\u3021-\u3029\u3040-\u30fa\u30fc-\u30ff\u31c0-\u31ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff"
HAN_RE = re.compile("[%s]" % HAN)
OPENING = set("（《〈「『【〔［｛〖“‘")
CLOSING = set("）》〉」』】〕］｝〗”’")
FULL_STOPS = set("。！？．")
PAUSES = set("，、；：")
STOPS = FULL_STOPS | PAUSES
DASHES = set("—―")
LEADERS = set("…⋯")
DOTS = set("·・")
# kana and marks that must not start a line
NOT_FIRST = set("ぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮヵヶー々ゝゞヽヾ～〜")
# a number belongs to the word before it: 图 3, 第 2 节
NUMBERED = set("图表式第节章条款版卷期约近达仅超共")
# and to the measure word after it: 8 层, 3.5 天
MEASURES = set("个种次层块天年月日倍篇类位项组章节页行列台头张步轮小时分秒万亿千百维词条名阶段部点")

# white space kept after (or, for opening marks, before) a punctuation mark
AFTER_FULL_STOP_EM = 0.52
AFTER_PAUSE_EM = 0.40
BESIDE_BRACKET_EM = 0.23
BESIDE_QUOTE_EM = 0.14
AUTOSPACE_EM = 0.20       # between Chinese and Latin or digits
FORMULA_SPACE_EM = 0.16
HAN_STRETCH_EM = 0.045    # what each gap between characters takes at ratio 1: not visible

NEVER = None
WIDE_SPACE = "\u2003"
LOOSE, LOOSEST_EM = 1.4, 0.16        # beyond this ratio a line is spaced out evenly, up to so much per gap
RAISED_SIZE, RAISED_BY = 0.68, 0.36


# ------------------------------------------------------------- text conventions

_CJ = HAN + "\uff08\uff09\u300a\u300b\u3008\u3009\u300c-\u3011\u3001\u3002\uff0c\uff1a\uff1b\uff01\uff1f"


def normalize(text):
    """Chinese punctuation and spacing for what a translation model writes."""
    t = text.replace("\r", "").strip()
    t = re.sub(r"[ \t\u3000\xa0]*\n[ \t\u3000]*", "\n", t)
    t = PLACEHOLDER.sub(lambda m: "{v%s}" % m.group(1), t)
    has_cj = bool(HAN_RE.search(t))
    t = re.sub(r"(?<=[A-Za-z])'(?=[a-z])", "’", t)
    if not has_cj:
        return re.sub(r"[ \t\xa0]+", " ", t)
    cj = "[%s]" % _CJ
    # half-width marks after a Chinese character become full-width ones
    full = {",": "，", ";": "；", ":": "：", "!": "！", "?": "？"}
    t = re.sub(r"(?<=%s)[ ]*([,;:!?])(?![0-9/])[ ]*" % cj, lambda m: full[m.group(1)], t)
    t = re.sub(r"(?<=[%s])[ ]*\.(?=$|[ \n]|[%s])" % (HAN + "）”》", HAN), "。", t)
    # ... and before one, after a Latin word, a number, a formula or a citation
    t = re.sub(r"(?<=[A-Za-z0-9%%\])}])[ ]*([,;:!?])[ ]*(?=[%s“‘《（])" % HAN, lambda m: full[m.group(1)], t)
    t = re.sub(r"(?<=[A-Za-z0-9%%\])}])\.[ ]*(?=[%s“‘《])" % HAN,
               lambda m: ". " if re.search(r"(^|\n)\s*[(（]?([0-9]{1,3}|[A-Za-z]|[ivx]{1,4})$", m.string[: m.start()]) else "。", t)
    t = re.sub(r"(?<=[\])}])\.(?=[ ]*\d{0,2}$)", "。", t)
    # parentheses that hold or touch Chinese
    t = re.sub(r"\(([^()\n]*)\)", lambda m: "（%s）" % m.group(1)
               if HAN_RE.search(m.group(1)) or _touches_han(m) else m.group(0), t)
    t = re.sub(r"(?<=[%s])[ ]*([=≈<>≤≥])[ ]*(?=[A-Za-z0-9{%s-])" % (HAN, HAN), r" \1 ", t)
    # straight quotes, in pairs
    t = _curl(t, '"', "“", "”")
    t = re.sub(r"(?<=[%s])'([^'\n]{1,40})'|'([^'\n]{1,40})'(?=[%s])" % (_CJ, _CJ),
               lambda m: "‘%s’" % (m.group(1) or m.group(2)), t)
    # dashes and dots come in pairs
    t = re.sub(r"(?<=[%s])[ ]*(?:—+|--+|―+)[ ]*|[ ]*(?:—+|--+|―+)[ ]*(?=[%s])" % (_CJ + "”’", _CJ + "“‘"), "——", t)
    t = re.sub(r"(?<=[%s])[ ]*(?:…+|\.{3,}|。{3,})" % (_CJ + "”"), "……", t)
    # no spaces between Chinese characters or around full-width marks
    t = re.sub(r"[ \t\xa0]+", " ", t)
    marks = "".join(OPENING | CLOSING | STOPS | DASHES | LEADERS).replace("]", "\\]")
    quotes_free = re.sub("[“”‘’]", "", marks)
    t = re.sub(r"(?<=[%s]) (?=[%s])" % (HAN, HAN), "", t)
    t = re.sub(r" (?=[%s])|(?<=[%s]) " % (quotes_free, quotes_free), "", t)
    t = re.sub(r"(?<=[%s]) (?=[“‘”’])|(?<=[“‘”’]) (?=[%s])" % (HAN, HAN), "", t)
    return t


def _touches_han(m):
    s = m.string
    before = s[: m.start()].rstrip()[-1:]
    after = s[m.end():].lstrip()[:1]
    if not re.search(r"[A-Za-z]{2}|\d{4}", m.group(1)):
        return False       # (a), (1), f(x)
    return bool(HAN_RE.match(before) or HAN_RE.match(after) or after in STOPS)


def _curl(t, straight, left, right):
    if t.count(straight) % 2:
        return t
    parts = t.split(straight)
    return "".join(p + (left if i % 2 == 0 else right) for i, p in enumerate(parts[:-1])) + parts[-1]


# ------------------------------------------------------------------- language help

class _CoreFoundation:
    """Word boundaries and hyphenation points, both from macOS."""

    def __init__(self):
        import ctypes
        self.c = c = ctypes
        cf = self.cf = c.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")

        class Range(c.Structure):
            _fields_ = [("location", c.c_long), ("length", c.c_long)]

        self.Range = Range
        cf.CFStringCreateWithCharacters.restype = c.c_void_p
        cf.CFStringCreateWithCharacters.argtypes = [c.c_void_p, c.c_char_p, c.c_long]
        cf.CFStringCreateWithCString.restype = c.c_void_p
        cf.CFStringCreateWithCString.argtypes = [c.c_void_p, c.c_char_p, c.c_uint32]
        cf.CFLocaleCreate.restype = c.c_void_p
        cf.CFLocaleCreate.argtypes = [c.c_void_p, c.c_void_p]
        cf.CFRelease.argtypes = [c.c_void_p]
        cf.CFStringTokenizerCreate.restype = c.c_void_p
        cf.CFStringTokenizerCreate.argtypes = [c.c_void_p, c.c_void_p, Range, c.c_ulong, c.c_void_p]
        cf.CFStringTokenizerAdvanceToNextToken.restype = c.c_ulong
        cf.CFStringTokenizerAdvanceToNextToken.argtypes = [c.c_void_p]
        cf.CFStringTokenizerGetCurrentTokenRange.restype = Range
        cf.CFStringTokenizerGetCurrentTokenRange.argtypes = [c.c_void_p]
        cf.CFStringGetHyphenationLocationBeforeIndex.restype = c.c_long
        cf.CFStringGetHyphenationLocationBeforeIndex.argtypes = [
            c.c_void_p, c.c_long, Range, c.c_ulong, c.c_void_p, c.c_void_p]
        self.locales = {}
        self.hyphens = {}

    def locale(self, name):
        if name not in self.locales:
            s = self.cf.CFStringCreateWithCString(None, name.encode(), 0x08000100)
            self.locales[name] = self.cf.CFLocaleCreate(None, s)
            self.cf.CFRelease(s)
        return self.locales[name]

    def string(self, text):
        raw = text.encode("utf-16-le")
        return self.cf.CFStringCreateWithCharacters(None, raw, len(raw) // 2)

    def word_starts(self, text, lang):
        if any(ord(ch) > 0xFFFF for ch in text):
            return None     # indexes would not match
        s = self.string(text)
        tok = self.cf.CFStringTokenizerCreate(None, s, self.Range(0, len(text)), 4, self.locale(lang))
        starts = set()
        while self.cf.CFStringTokenizerAdvanceToNextToken(tok):
            r = self.cf.CFStringTokenizerGetCurrentTokenRange(tok)
            starts.add(r.location)
            starts.add(r.location + r.length)
        self.cf.CFRelease(tok)
        self.cf.CFRelease(s)
        return starts

    def hyphenation(self, word):
        if word not in self.hyphens:
            s, out, i = self.string(word), [], len(word)
            while i > 0:
                i = self.cf.CFStringGetHyphenationLocationBeforeIndex(
                    s, i, self.Range(0, len(word)), 0, self.locale("en_US"), None)
                if i <= 0:
                    break
                if 2 <= i <= len(word) - 3:
                    out.append(i)
            self.cf.CFRelease(s)
            self.hyphens[word] = sorted(out)
        return self.hyphens[word]


_cf = None


def core_foundation():
    global _cf
    if _cf is None:
        try:
            _cf = _CoreFoundation()
        except Exception:
            _cf = False
    return _cf or None


# ------------------------------------------------------------------- fonts

class Face:
    """One font file: glyph numbers, widths, ink and kerning, in em."""

    def __init__(self, path):
        from fontTools.ttLib import TTFont
        with open(path, "rb") as f:
            self.font = pymupdf.Font(fontbuffer=f.read())
        self.mu = self.font.this
        self.tt = TTFont(path, lazy=True)
        self.upm = self.tt["head"].unitsPerEm
        self.cmap = self.tt.getBestCmap() or {}
        self._kern = None
        self._cache = {}
        self._glyphs = None

    def has(self, ch):
        return ord(ch) in self.cmap

    def glyph(self, ch):
        """(glyph number, advance, ink left, ink right)"""
        g = self._cache.get(ch)
        if g is None:
            gid = mupdf.fz_encode_character(self.mu, ord(ch))
            adv = mupdf.fz_advance_glyph(self.mu, gid, 0)
            x0, x1 = self._ink(ch) if not ch.isalnum() else (0.0, adv)
            g = self._cache[ch] = (gid, adv, x0, x1) if x1 > x0 else (gid, adv, 0.0, adv)
        return g

    def _ink(self, ch):
        """Where the visible part of a mark begins and ends."""
        from fontTools.pens.boundsPen import BoundsPen
        if self._glyphs is None:
            self._glyphs = self.tt.getGlyphSet()
        pen = BoundsPen(self._glyphs)
        name = self.cmap.get(ord(ch))
        if name is None:
            return 0.0, 0.0
        self._glyphs[name].draw(pen)
        return (pen.bounds[0] / self.upm, pen.bounds[2] / self.upm) if pen.bounds else (0.0, 0.0)

    def kern(self, a, b):
        if self._kern is None:
            try:
                self._kern = _Kerning(self.tt)
            except Exception:
                self._kern = False
        if not self._kern:
            return 0.0
        return self._kern.pair(self.cmap.get(ord(a)), self.cmap.get(ord(b))) / self.upm


class _Kerning:
    def __init__(self, tt):
        self.tables, self.old, self.cache = [], [], {}
        if "GPOS" in tt:
            t = tt["GPOS"].table
            wanted = set()
            for f in (t.FeatureList.FeatureRecord if t.FeatureList else []):
                if f.FeatureTag == "kern":
                    wanted.update(f.Feature.LookupListIndex)
            for i in sorted(wanted):
                lookup = t.LookupList.Lookup[i]
                subs = []
                for s in lookup.SubTable:
                    if s.LookupType == 9:
                        s = s.ExtSubTable
                    if s.LookupType == 2:
                        subs.append((set(s.Coverage.glyphs), {g: k for k, g in enumerate(s.Coverage.glyphs)}, s))
                self.tables.append(subs)
        if not self.tables and "kern" in tt:
            self.old = [k.kernTable for k in tt["kern"].kernTables if getattr(k, "kernTable", None)]

    def pair(self, a, b):
        key = (a, b)
        if key not in self.cache:
            self.cache[key] = self._pair(a, b)
        return self.cache[key]

    def _pair(self, a, b):
        for k in self.old:
            if (a, b) in k:
                return k[(a, b)]
        total = 0
        for subs in self.tables:
            for covered, index, s in subs:
                if a not in covered:
                    continue
                if s.Format == 1:
                    hit = [r for r in s.PairSet[index[a]].PairValueRecord if r.SecondGlyph == b]
                    if hit:
                        total += getattr(hit[0].Value1, "XAdvance", 0) or 0
                        break
                else:
                    c1 = s.ClassDef1.classDefs.get(a, 0)
                    c2 = s.ClassDef2.classDefs.get(b, 0)
                    v = s.Class1Record[c1].Class2Record[c2].Value1
                    total += (getattr(v, "XAdvance", 0) or 0) if v else 0
                    break
        return total


class Fonts:
    """The faces of one document, by kind ("serif", "sans"), script and style."""

    def __init__(self, paths, latin_scale=None):
        self.paths = paths                     # {(kind, "han"|"latin", "regular"|"bold"|"italic"|"bolditalic"): file}
        self.latin_scale = latin_scale or {}
        self.faces = {}
        self._fallback = None

    def face(self, kind, script, style):
        order = {"regular": ("regular",), "bold": ("bold", "regular"), "italic": ("italic", "regular"),
                 "bolditalic": ("bolditalic", "bold", "italic", "regular")}[style]
        for s in order:
            p = self.paths.get((kind, script, s))
            if p:
                if p not in self.faces:
                    self.faces[p] = Face(p)
                return self.faces[p]
        return None

    def fallback(self):
        if self._fallback is None:
            self._fallback = _BuiltinFace()
        return self._fallback

    def pick(self, kind, script, style, ch):
        """The face that has `ch`, the wanted one first."""
        for sc in (script, "symbol", "latin" if script == "han" else "han"):
            f = self.face(kind, sc, style)
            if f is not None and f.has(ch):
                return f, sc
            f = self.face(kind, sc, "regular")
            if f is not None and f.has(ch):
                return f, sc
        return self.fallback(), script


class _BuiltinFace(Face):
    def __init__(self):
        self.font = pymupdf.Font("cjk")
        self.mu = self.font.this
        self._cache = {}
        self._kern = False

    def has(self, ch):
        return bool(self.font.has_glyph(ord(ch)))

    def _ink(self, ch):
        return 0.0, 0.0


# ------------------------------------------------------------------- boxes

class Box:
    __slots__ = ("width", "glyphs", "cls", "first", "last", "hang", "formula", "color")

    def __init__(self, width, glyphs, cls, first="", last="", hang=0.0, formula=None, color=None):
        self.width = width
        self.glyphs = glyphs      # [(face, gid, unicode, size, dx, dy)]
        self.cls = cls            # H han, O opening, C closing, S stop, D dash, E leader, M dot, L latin, F formula
        self.first, self.last = first, last
        self.hang = hang          # how far it may stick out at the end of a line
        self.formula = formula    # (number, above, below)
        self.color = color


class Joint:
    """What lies between two boxes: space, how it gives, and whether the line may end here."""
    __slots__ = ("space", "stretch", "shrink", "penalty", "hyphen", "blank")

    def __init__(self, space=0.0, stretch=0.0, shrink=0.0, penalty=0, hyphen=None, blank=None):
        self.space, self.stretch, self.shrink = space, stretch, shrink
        self.penalty, self.hyphen = penalty, hyphen
        self.blank = blank        # a space character, so words can be searched and copied


class Style:
    __slots__ = ("kind", "bold", "italic", "color", "raised")

    def __init__(self, kind, bold=False, italic=False, color="#000000", raised=False):
        self.kind, self.bold, self.italic, self.color = kind, bold, italic, color
        self.raised = raised      # a footnote mark or citation number above the line

    @property
    def name(self):
        return ("bolditalic" if self.italic else "bold") if self.bold else ("italic" if self.italic else "regular")

    def having(self, bold=False, italic=False, color=None, raised=False):
        return Style(self.kind, self.bold or bold, self.italic or italic, color or self.color, raised)


def _latin_quote(text, i):
    """A quotation mark or apostrophe that belongs to Latin text."""
    ch = text[i]
    before, after = text[i - 1: i], text[i + 1: i + 2]
    latin = re.compile(r"[A-Za-z0-9.,;:!?)\]]")
    if ch == "’" and re.match(r"[A-Za-z0-9]", before or " ") and re.match(r"[a-z ]", after or " "):
        # an apostrophe, unless it closes a quotation that has Chinese in it
        opened = text.rfind("‘", 0, i)
        if opened < 0 or text.rfind("’", 0, i) > opened:
            return True
    # both marks of a quotation stay in one script: look at what it holds and where it stands
    pairs = {"“": ("”", 1), "‘": ("’", 1), "”": ("“", -1), "’": ("‘", -1)}
    other, step = pairs[ch]
    j = text.find(other, i + 1) if step > 0 else text.rfind(other, 0, i)
    if j < 0:
        return bool(latin.match(before or "") and latin.match(after or "a"))
    a, b = min(i, j), max(i, j)
    if HAN_RE.search(text[a: b]):
        return False
    outside = text[:a].rstrip()[-1:] + text[b + 1:].lstrip()[:1]
    return not (HAN_RE.search(outside) or any(c in STOPS or c in OPENING or c in CLOSING for c in outside) or not outside)


def _class(text, i):
    ch = text[i]
    if ch in "“”‘’" and _latin_quote(text, i):
        return "L"
    if ch in OPENING:
        return "O"
    if ch in CLOSING:
        return "C"
    if ch in STOPS:
        return "S"
    if ch in DASHES:
        near = text[max(0, i - 2): i] + text[i + 1: i + 3]
        return "D" if HAN_RE.search(near) or any(c in DASHES for c in near) else "L"
    if ch in LEADERS:
        return "E"
    if ch in DOTS:
        return "M" if HAN_RE.search(text[max(0, i - 1): i] + text[i + 1: i + 2]) else "L"
    if HAN_RE.match(ch) or "\uff00" <= ch <= "\uff60" or "\u3000" <= ch <= "\u303f" or ch in NOT_FIRST:
        return "H"
    return "L"


_TOKEN = re.compile(r"\{v(\d+)\}|[ ]+|\n|[^\s{]+|\{", re.S)


class Paragraph:
    """The boxes and joints of one paragraph at one size."""

    def __init__(self, text, size, style, fonts, marks=(), formulas=None, lang="zh-Hans", words=True, hyphenate=True):
        """`marks`: [(start, end, Style)] in `text`. `formulas`: {number: (width, above, below)}."""
        self.size, self.fonts = size, fonts
        self.formulas = formulas or {}
        self.boxes, self.joints = [], []
        self.hyphenate = hyphenate
        self.centred = "ant" in lang       # Traditional Chinese sets stops in the middle of their square
        self.text = text
        cf = core_foundation()
        self.starts = cf.word_starts(text, "ja" if lang.startswith("ja") else "zh_Hant" if "ant" in lang else "zh_Hans") if cf and words else None
        styles = [style] * len(text)
        for a, b, st in marks:
            for i in range(max(0, a), min(len(text), b)):
                styles[i] = st
        self.styles = styles
        self._build()

    # -- building

    def _glyph(self, ch, style, script):
        face, used = self.fonts.pick(style.kind, script, style.name, ch)
        size = self.size * (self.fonts.latin_scale.get(style.kind, 1.0) if script == "latin" else 1.0)
        return face, size * (RAISED_SIZE if style.raised else 1.0)

    def _wide_box(self, i, cls):
        """A character from the Chinese font; punctuation without its white space."""
        ch, st, s = self.text[i], self.styles[i], self.size
        face, size = self._glyph(ch, st, "han")
        gid, adv, x0, x1 = face.glyph(ch)
        width, dx, hang = adv * size, 0.0, 0.0
        if cls == "S":
            left = max(0.0, x0 - (0.20 if self.centred else 0.10))
            width, dx = (x1 - left + 0.03) * size, -left * size
            hang = 0.5 * (x1 - x0) * size if ch in "，。、．" else 0.0
        elif cls == "C":
            left = max(0.0, x0 - 0.05)
            width, dx = (x1 - left + 0.02) * size, -left * size
        elif cls == "O":
            left = max(0.0, x0 - 0.02)
            width, dx = (min(adv, x1 + 0.05) - left) * size, -left * size
        elif cls == "M":
            left = max(0.0, x0 - 0.14)
            width, dx = (x1 - x0 + 0.28) * size, -left * size
        return Box(width, [(face, gid, ord(ch), size, dx, 0.0)], cls, ch, ch, hang, color=st.color)

    def _latin_boxes(self, a, b):
        """A run without spaces: one box, or several where it may be divided."""
        text, out = self.text, []
        cuts = {}   # position -> (penalty, hyphen?)
        run = text[a:b]
        is_url = bool(re.match(r"(https?://|www\.|[\w.-]+\.(com|org|net|io|edu)/)", run))
        for m in re.finditer(r"[/_?&=.]" if is_url else r"(?<=\w)[/–—](?=\w)", run):
            if 2 < m.end() < len(run) - 1:
                cuts[m.end()] = (40 if m.group(0) == "/" and run[m.end()] != "/" else 130, False)
        for m in re.finditer(r"(?<=[A-Za-z]{2})-(?=[A-Za-z]{2})", run):
            cuts[m.end()] = (60, False)
        if self.hyphenate and not is_url:
            cf = core_foundation()
            if cf:
                for m in re.finditer(r"[A-Za-z]{6,}", run):
                    w = m.group(0)
                    extra = 130 if w[0].isupper() else 0    # names are better left whole
                    if not w[1:].islower():
                        if not w.isupper() or len(w) < 8:
                            continue
                        extra = 260
                    for k in cf.hyphenation(w.lower() if w.isupper() else w):
                        cuts.setdefault(m.start() + k, (140 + extra, True))
        if (b - a) * 0.5 * self.size > 8 * self.size and not cuts:
            for k in range(6, b - a - 5, 4):
                cuts[k] = (900, False)
        pos = [0] + sorted(cuts) + [b - a]
        for p, q in zip(pos, pos[1:]):
            glyphs, x, prev = [], 0.0, None
            for i in range(a + p, a + q):
                ch, st = text[i], self.styles[i]
                face, size = self._glyph(ch, st, "latin")
                gid, adv, _, _ = face.glyph(ch)
                if prev is not None and prev[0] is face:
                    x += face.kern(prev[1], ch) * size
                dy = -RAISED_BY * self.size if st.raised else 0.0
                if ch == "-" and self._between_han(i):
                    dy = -0.07 * size      # up to the middle of the characters beside it
                glyphs.append((face, gid, ord(ch), size, x, dy))
                x += adv * size
                prev = (face, ch)
            box = Box(x, glyphs, "L", text[a + p], text[a + q - 1], color=self.styles[a + p].color)
            joint = None
            if a + q < b:
                pen, hy = cuts[q]
                st = self.styles[a + q - 1]
                hyphen = None
                if hy:
                    face, size = self._glyph("-", st, "latin")
                    gid, adv, _, _ = face.glyph("-")
                    hyphen = (face, gid, 0x2D, size, adv * size)
                joint = Joint(0, 0, 0, pen, hyphen)
            out.append((box, joint))
        return out

    def _between_han(self, i):
        return bool(HAN_RE.match(self.text[i - 1: i] or " ") and HAN_RE.match(self.text[i + 1: i + 2] or " "))

    def _add(self, box, joint):
        if self.boxes:
            self.joints.append(joint)
        self.boxes.append(box)

    def _build(self):
        text = self.text
        n, i = len(text), 0
        space = wide = False
        while i < n:
            ch = text[i]
            if ch in " \n" or ch == WIDE_SPACE:
                space = True
                wide = wide or ch == WIDE_SPACE
                i += 1
                continue
            before = len(self.boxes)
            m = PLACEHOLDER.match(text, i) if ch == "{" else None
            if m and int(m.group(1)) in self.formulas:
                k = int(m.group(1))
                w, above, below = self.formulas[k]
                box = Box(w, [], "F", formula=(k, above, below))
                self._add(box, self._joint(box, i, space))
                i = m.end()
            elif m:
                i = m.end()
                continue
            else:
                cls = _class(text, i)
                if cls == "L":
                    j = i + 1
                    while j < n and text[j] not in " \n{" + WIDE_SPACE and _class(text, j) == "L" and self.styles[j].raised == self.styles[i].raised:
                        j += 1
                    if j < n and text[j] == "{" and not PLACEHOLDER.match(text, j):
                        j += 1
                    parts = self._latin_boxes(i, j)
                    self._add(parts[0][0], self._joint(parts[0][0], i, space))
                    for (_, joint), (box, _) in zip(parts, parts[1:]):
                        self._add(box, joint)
                    i = j
                else:
                    box = self._wide_box(i, cls)
                    self._add(box, self._joint(box, i, space))
                    i += 1
            if wide and before:
                self.joints[before - 1] = Joint(0.9 * self.size, 0, 0, NEVER)
            space = wide = False

    def _joint(self, b, i, space):
        """The joint between the last box and `b`, which starts at text[i]."""
        if not self.boxes:
            return None
        a, s = self.boxes[-1], self.size
        ca, cb = a.cls, b.cls
        J = Joint

        def after(box):
            if box.cls == "S":
                k = (AFTER_FULL_STOP_EM if box.last in FULL_STOPS else AFTER_PAUSE_EM) - (0.12 if self.centred else 0)
            else:
                k = BESIDE_QUOTE_EM if box.last in "”’" else BESIDE_BRACKET_EM
            return k

        def before(box):
            return BESIDE_QUOTE_EM if box.first in "“‘" else BESIDE_BRACKET_EM

        if self.styles[i].raised and cb == "L":        # clings to the word before
            return J(0.04 * s, 0, 0, NEVER)
        if ca == "L" and i and self.styles[i - 1].raised and cb in "HOL":
            return J((0.22 if space and cb == "L" and len(self.boxes) > 1 else 0.08) * s, 0.05 * s, 0.02 * s, 0)
        # nothing may separate these
        if cb in "SC":
            if ca in "SC":
                return J(0.02 * s, 0, 0, NEVER)
            return J(0, 0.3 * HAN_STRETCH_EM * s if ca == "H" else 0, 0, NEVER)
        if ca == "O":
            return J(0.02 * s if cb == "O" else 0, 0, 0, NEVER)
        if ca == "D" and cb == "D" or ca == "E" and cb == "E":
            return J(0, 0, 0, NEVER)
        if cb in "DEM" or (cb == "H" and b.first in NOT_FIRST):
            return J(0, 0.5 * HAN_STRETCH_EM * s, 0, NEVER)
        if ca in "SC":
            k = after(a)
            if cb == "O":
                k = max(k, before(b) + 0.06)
                return J(k * s, 0.12 * s, max(0.0, k - 0.24) * s, 0)
            if cb == "L" and space and ca == "C" and a.last in "”’":
                k = max(k, AUTOSPACE_EM)
            # at its tightest a mark still takes half the width of a character
            return J(k * s, 0.15 * s if ca == "S" else 0.10 * s, (k - 0.24 if ca == "S" else 0.5 * k) * s, 0)
        if cb == "O":
            k = before(b)
            if ca == "L" and space:
                k = max(k, 0.25)
            return J(k * s, 0.10 * s, 0.5 * k * s, 25)
        if ca in "DEM":
            return J(0, HAN_STRETCH_EM * s, 0, 20)

        if ca == "L" and cb == "L":     # separated by a space
            face, size = self._glyph(" ", self.styles[i], "latin")
            w = face.glyph(" ")[1] * size
            pen = 0
            if a.last.isdigit() and b.first.isalpha() or a.last == "." and a.width < 1.6 * s:
                pen = 70          # 0.1 s, A. Vaswani
            if a.first in "([" and a.last in ")]" and a.width < 2 * s:
                pen = 170         # (1) the first item
            if self.text[max(0, i - 4): i].strip() == "et" or self.text[max(0, i - 4): i] == "al. ":
                pen = 170         # et al., 2018
            if a.last in "=≈<>≤≥±+~" and a.width < 1.5 * s:
                pen = 120
            if not space:
                return J(0, 0, 0, NEVER)
            return J(w, 0.6 * w, 0.28 * w, pen, blank=(face, face.glyph(" ")[0], 0x20, size, 0.0, 0.0))
        if "F" in (ca, cb) and (ca != "H" and cb != "H"):
            other = b.first if ca == "F" else a.last
            if not space:
                return J(0, 0, 0, NEVER if not (ca == "F" and cb == "F") else 60)
            return J(0.25 * s, 0.10 * s, 0.07 * s, 150 if other and not other.isalnum() else 60)
        if "F" in (ca, cb):
            return J(FORMULA_SPACE_EM * s, 0.07 * s, 0.07 * s, 40)
        if ca == "L" or cb == "L":      # Chinese next to Latin
            latin = b.first if cb == "L" else a.last
            han = a.last if cb == "L" else b.first
            if latin in "[]()/-~–.,;:'’%°*†‡" and latin != "%":
                if latin == "-":
                    return J(0.05 * s, 0.02 * s, 0.03 * s, NEVER if cb == "L" else 30)
                return J(0.09 * s, 0.05 * s, 0.05 * s, 260 if cb == "L" else 0)
            if latin == "+" and cb == "L":      # 10 万+
                return J(0.02 * s, 0, 0, NEVER)
            pen = 0
            if cb == "L" and latin.isdigit() and han in NUMBERED:
                pen = 260
            elif ca == "L" and latin.isdigit() and han in MEASURES:
                pen = 120
            return J(AUTOSPACE_EM * s, 0.09 * s, 0.08 * s, pen)
        # two Chinese characters
        pen = 12
        if self.starts is not None:
            pen = 0 if i in self.starts else 45
        return J(0, HAN_STRETCH_EM * s, 0, pen)

    # -- measures

    def natural_width(self):
        return sum(b.width for b in self.boxes) + sum(j.space for j in self.joints)

    def lines(self, width, first=0.0, rest=0.0, justify=True, last_flush=True):
        """Divide into lines for a column `width` wide. `first` and `rest` are the
        indents. Returns [Line]."""
        breaks = self._break(width, first, rest, justify)
        out, start = [], 0
        for end in breaks:
            ind = first if start == 0 else rest
            out.append(Line(self, start, end, ind, width - ind, justify, end == len(self.boxes) - 1, last_flush))
            start = end + 1
        return out

    def _break(self, width, first, rest, justify):
        """The best breaks for the paragraph as a whole: indexes of the last box of each line."""
        boxes, joints = self.boxes, self.joints
        n, s = len(boxes), self.size
        P, Y, Z = [0.0] * (n + 1), [0.0] * (n + 1), [0.0] * (n + 1)
        for k in range(n):
            j = joints[k] if k < n - 1 else None
            P[k + 1] = P[k] + boxes[k].width + (j.space if j else 0.0)
            Y[k + 1] = Y[k] + (j.stretch if j else 0.0)
            Z[k + 1] = Z[k] + (j.shrink if j else 0.0)
        best = {0: (0.0, None, 0)}    # start of a line -> (demerits, previous start, hyphens in a row)
        active = [0]
        for e in range(n):
            last = e == n - 1
            j = None if last else joints[e]
            if not last and j.penalty is NEVER:
                continue
            pen = 0 if last else j.penalty
            hy = j.hyphen[4] if j is not None and j.hyphen else 0.0
            edge = P[e] + boxes[e].width + hy
            hang = boxes[e].hang if justify else 0.0
            found = None
            keep = []
            for i in active:
                avail = width - (first if i == 0 else rest) + hang
                nat = edge - P[i]
                free = avail - nat
                shrink = Z[e] - Z[i]
                if free < -shrink - 0.01 * s:
                    if e > i:
                        continue       # too long now, and for every later end
                    cost = 1e7 + (-free) * 1e4      # a box wider than the column
                else:
                    keep.append(i)
                    if free < 0:
                        r = -free / shrink if shrink else 0.0
                        bad = 100.0 * r ** 3
                    elif last:
                        # no orphan on the last line
                        bad = 0.0
                        if i > 0 and nat < 2.6 * s:
                            bad = 250.0 if nat < 1.8 * s else 20.0
                    elif justify:
                        r = free / max(Y[e] - Y[i], 0.02 * s)
                        bad = min(100.0 * r ** 3, 1e5 + 1e3 * r)
                    else:
                        bad = 1.2 * (free / s) ** 2
                    cost = (1.0 + bad) ** 2 + pen * pen
                d0, _, hrow = best[i]
                if hy and hrow:
                    cost += 20000.0 * hrow
                d = d0 + cost
                if found is None or d < found[0]:
                    found = (d, i, hrow + 1 if hy else 0)
            if found is None:          # nothing fits: end the line here all the same
                i = active[-1] if active else max(best)
                found = (best[i][0] + 1e6, i, 0)
                keep = [i]
            active = keep
            if last:
                out, i = [e], found[1]
                while i:
                    out.append(i - 1)
                    i = best[i][1]
                return out[::-1]
            best[e + 1] = found
            active.append(e + 1)
        return []

    def balanced(self, width, indent=0.0):
        """Lines of about the same length, for titles and headings."""
        lines = self.lines(width, indent, indent, justify=False)
        if len(lines) < 2:
            return lines
        lo, hi = self.natural_width() / len(lines) * 0.9, width
        for _ in range(12):
            mid = (lo + hi) / 2
            trial = self.lines(mid, indent, indent, justify=False)
            if len(trial) > len(lines) or any(l.overfull for l in trial):
                lo = mid
            else:
                hi = mid
        out = self.lines(hi, indent, indent, justify=False)
        return out if len(out) == len(lines) else lines


class Line:
    """Boxes start...end of a paragraph, each with its place."""

    def __init__(self, para, start, end, indent, width, justify, last, last_flush=True):
        s = para.size
        boxes, joints = para.boxes[start:end + 1], para.joints[start:end]
        hyphen = None
        if not last and para.joints[end].hyphen:
            hyphen = para.joints[end].hyphen
        nat = sum(b.width for b in boxes) + sum(j.space for j in joints) + (hyphen[4] if hyphen else 0.0)
        hang = boxes[-1].hang if justify and not (last and nat <= width) else 0.0
        free = width + hang - nat
        st, sh = sum(j.stretch for j in joints), sum(j.shrink for j in joints)
        r, mode, even = 0.0, 0, 0.0
        if free < 0 and sh > 0:
            r, mode = min(1.0, -free / sh), -1
        elif justify and not last and st > 0:
            r, mode = free / st, 1
        elif justify and last and last_flush and 0 < free < 0.9 * s and st > 0 and free / st < 1.0:
            r, mode = free / st, 1     # almost full: end at the edge
        if mode > 0 and r > LOOSE:
            gaps = sum(1 for j in joints if j.stretch)
            even = min((free - LOOSE * st) / gaps, LOOSEST_EM * s)
            r = LOOSE
        self.places, self.blanks, x = [], [], indent
        for k, b in enumerate(boxes):
            self.places.append((x, b))
            x += b.width
            if k < len(joints):
                j = joints[k]
                if j.blank:
                    self.blanks.append((x, j.blank))
                x += j.space + (r * j.stretch + (even if j.stretch else 0.0) if mode > 0 else -r * j.shrink if mode < 0 else 0.0)
        self.hyphen = None
        if hyphen:
            self.hyphen = (x, hyphen, boxes[-1].color)
            x += hyphen[4]
        self.indent, self.x0, self.x1 = indent, indent, x
        self.width = x - indent
        self.ratio = free / st if mode > 0 else -r
        self.overfull = x - hang > indent + width + 0.02 * s
        self.above = max([0.0] + [b.formula[1] for b in boxes if b.formula])
        self.below = max([0.0] + [b.formula[2] for b in boxes if b.formula])
        self.han = any(b.cls == "H" for b in boxes)

    def shift(self, dx):
        self.places = [(x + dx, b) for x, b in self.places]
        self.blanks = [(x + dx, g) for x, g in self.blanks]
        if self.hyphen:
            self.hyphen = (self.hyphen[0] + dx,) + self.hyphen[1:]
        self.x0 += dx
        self.x1 += dx


# ------------------------------------------------------------------- drawing

class Canvas:
    """Collects glyphs by color and paints them on a MuPDF device."""

    def __init__(self):
        self.texts = {}
        self.formulas = []     # (number, x, baseline, paragraph key)

    def draw(self, line, x, y, key=None):
        blanks = dict((round(bx, 3), g) for bx, g in line.blanks)
        for bx, b in line.places:
            if b.formula:
                self.formulas.append((key, b.formula[0], x + bx, y))
                continue
            t = self._text(b.color)
            for face, gid, ucs, size, dx, dy in b.glyphs:
                self._show(t, face, gid, ucs, size, x + bx + dx, y + dy)
            g = blanks.get(round(bx + b.width, 3))
            if g:
                self._show(t, g[0], g[1], g[2], g[3], x + bx + b.width, y)
        if line.hyphen:
            hx, (face, gid, ucs, size, _), color = line.hyphen
            self._show(self._text(color), face, gid, ucs, size, x + hx, y)

    def _text(self, color):
        t = self.texts.get(color)
        if t is None:
            t = self.texts[color] = mupdf.fz_new_text()
        return t

    @staticmethod
    def _show(t, face, gid, ucs, size, x, y):
        mupdf.fz_show_glyph(t, face.mu, mupdf.FzMatrix(size, 0, 0, -size, x, y), gid, ucs, 0, 0,
                            mupdf.FZ_BIDI_LTR, mupdf.FZ_LANG_UNSET)

    def paint(self, dev):
        for color, t in self.texts.items():
            rgb = tuple(int(color[k:k + 2], 16) / 255 for k in (1, 3, 5))
            mupdf.fz_fill_text(getattr(dev, "this", dev), t, mupdf.FzMatrix(1, 0, 0, 1, 0, 0),
                               mupdf.fz_device_rgb(), rgb, 1.0, mupdf.FzColorParams())


# ---------------------------------------------------------------- whole pages

SIZE = 0.96                # Chinese characters fill their square: a touch smaller than the original
LEADING = (1.60, 1.72)     # line pitch in em, for narrow and for wide columns
TIGHTEST = 1.32
HEADING_LEADING = 1.36
SMALLER = [(SIZE, TIGHTEST), (0.93, 1.30), (0.90, 1.28), (0.86, 1.25), (0.80, 1.22), (0.72, 1.20), (0.64, 1.18), (0.54, 1.15)]
ASCENT, DESCENT = 0.86, 0.13

_MARKER = re.compile(r"^\s*([•●▪◦‣∙·*–—-]|[(（]?\d{1,3}(?:[)）、]|\.(?!\d))|[(（]?[a-zA-Z][.)）]|[(（][ivxIVX]{1,4}[)）])\s*(?=\S)")
# "Figure 2: ...", "Table 3. ...", "Figure 4 Overview of...", but not "Table 2 shows..."
_CAPTION = re.compile(r"^\s*(?:FIGURE|FIG\.|TABLE|[Ff]igure|[Ff]ig\.|[Tt]able|[Tt]ab\.|Algorithm|Listing|Chart|Exhibit|图|表|算法)"
                      r"\s*[A-Z]?\d+(?:\.\d+)*[a-z]?(?=\s*(?:[:.：|(–—-]|[A-Z0-9\u4e00-\u9fff]|$))")
_NUMBERED_NAME = re.compile(r"^\s*(补充)?(图|表|算法|代码|清单|图表|附图|附表|定理|引理|推论|命题|定义|例|备注|注|圖|図)\s*[A-Z]?\d*(\.\d+)*\s*[:：.。|]?")
_SENTENCE_END = re.compile(r"[.:;!?。：；！？)\]\"”]\s*$")


def lead_length(text, lead):
    """How much of the translation renders the bold or italic words the
    original paragraph begins with (a run-in heading, "Figure 2:")."""
    if not lead:
        return 0
    words, start = lead["text"].strip(), 0
    m = _CAPTION.match(words + " 1")
    if m:
        name = _NUMBERED_NAME.match(text)
        start = name.end() if name else 0
        if not start or len(words) < m.end() + 4:
            return start          # "Figure 2:" alone
    if not re.search(r"[.:：。?!？！—–]$", words):
        # a term with its abbreviation: "Few-Shot (FS) is..."
        m = re.search(r"\(([A-Za-z0-9-]{1,12})\)$", words)
        m = m and re.match(r"[^，。：；（(]{1,40}[（(]%s[)）]" % re.escape(m.group(1)), text)
        return m.end() if m else 0
    depth = 0
    for i, ch in enumerate(text[:start + 60]):
        if i < start:
            continue
        if ch in "（([":
            depth += 1
        elif ch in "）)]":
            depth -= 1
        elif depth <= 0 and (ch in "：。？！" or ch in ":.?" and text[i + 1: i + 2] in ("", " ") or text[i: i + 2] == "——"):
            end = i + 1
            return end if start or end < 0.7 * len(text) or len(text) < 12 else 0
    return start


def raised_parts(text, notes, total):
    """Where the numbers that stood above the line in the original are in the translation: [(start, end)]."""
    out, taken = [], 0
    for note in notes or []:
        number, at = re.escape(note["text"]).replace(",", r"[,，]\s*"), note["at"] / max(1, total) * len(text)
        if note["at"] == 0:         # the note itself begins with its number
            m = re.match(r"\s*(%s)(?![\d.)])" % number, text)
            if m:
                out.append(m.span(1))
                taken = m.end()
            continue
        pat = (r"(?<!\d)(?<!\d\.)(?<![A-Za-z(\[-])" + number
               + r"(?=https?:|[^\d%%A-Za-z)\]{.]|\.(?!\d)|$)(?!\s*(?:\{|[%s]))" % "".join(MEASURES))
        best = None
        for m in re.finditer(pat, text):
            before = text[: m.start()].rstrip()[-1:]
            if m.start() < taken or before in NUMBERED or not before or re.search(r"\d\s*\{v\d+\}$", text[: m.start()]):
                continue
            far = abs(m.start() - at)
            if best is None or far < best[0]:
                best = (far, m.start(), m.end())
        if best and best[0] < 0.35 * len(text) + 8:
            out.append(best[1:])
            taken = best[2]
    return out


def mark_indents(segments, book=False):
    """Chinese paragraphs begin with a space of two characters. A document that
    sets its paragraphs apart with gaps instead keeps doing so."""
    weights = {}
    for s in segments:
        if not s.get("skip"):
            k = round(s["style"]["size"] * 2) / 2
            weights[k] = weights.get(k, 0) + len(s["text"])
    if not weights:
        return
    body_size = max(weights, key=weights.get)

    def running(s):
        st = s["style"]
        return (not s.get("skip") and -1.2 <= st["size"] - body_size <= 0.8 and not st.get("bold")
                and st.get("align") in ("left", "justify") and len(s["text"]) >= 15 and not s.get("prefix")
                and not _MARKER.match(s["text"]) and not _CAPTION.match(s["text"]))

    starts = [s for s in segments if running(s) and len(s["lines"]) >= 3 and s["text"].lstrip()[:1].isupper()]
    indented = [s for s in starts if 0.5 <= s["style"].get("indent", 0) / s["style"]["size"] <= 4]
    if not book and len(indented) < 0.3 * max(1, len(starts)):
        return
    prev = last = None
    for s in segments:
        if running(s):
            first = s["text"].lstrip()[:1]
            moved = prev is not None and (prev["page"] != s["page"] or s["bbox"][1] < prev["bbox"][1])
            carried = first.islower() or (moved and not _SENTENCE_END.search(prev["text"])) or (
                last is not None and last.get("skip") == "formula" and not s["style"].get("indent") and len(s["lines"]) > 1)
            s["_indent_em"] = 0 if carried else 2
            prev = s
        last = s


class Block:
    """One translated paragraph on its way to the page."""

    def __init__(self, seg, translation, formulas, page):
        self.seg, self.page = seg, page
        st = seg["style"]
        self.s0 = st["size"]
        self.bases = seg.get("bases") or [l[3] - 0.22 * self.s0 for l in seg["lines"]]
        n = self.n = len(seg["lines"])
        self.old_pitch = (self.bases[-1] - self.bases[0]) / (n - 1) if n > 1 else 1.2 * self.s0
        self.old_pitch = min(max(self.old_pitch, 1.0 * self.s0), 2.2 * self.s0)
        self.formulas = formulas or {}
        self.lead = 0
        self.text = self._text(translation)
        self.x0, self.x1 = seg["bbox"][0], seg["bbox"][2]
        self.style = Style("serif" if st.get("serif") else "sans", bool(st.get("bold")), bool(st.get("italic")), st.get("color", "#000000"))
        self.align = st.get("align", "left")
        lefts = [l[0] for l in seg["lines"][1:]]
        if self.align == "right" and n > 2 and max(lefts) - min(lefts) < 0.6 * self.s0:
            self.align = "justify"     # only the first line is indented
        self.caption = bool(_CAPTION.match(seg["text"]))
        self.heading = not self.caption and n <= 3 and (self.style.bold or bool(seg.get("prefix")) or self.s0 > page.body + 1.0) and len(self.text) < 80
        self.first = self.rest = 0.0        # indents, in em
        self.marker = None
        self._indents()
        self.made = {}

    def _text(self, translation):
        fm = self.seg.get("formulas") or []
        used = set()

        def put(m):
            k = int(m.group(1))
            if not 1 <= k <= len(fm) or k in used and k in self.formulas:
                return ""
            used.add(k)
            return "{v%d}" % k if k in self.formulas else fm[k - 1]["text"]

        t = normalize(translation)
        if self.seg.get("lead") and self.seg["lead"].get("gap"):
            # a run-in heading without punctuation: the model leaves a space (or a colon) after it
            m = re.match(r"\s*([%s][%sA-Za-z/、·（）()-]{1,23}?)(?:[ \u3000]+|[:：]\s*)(?=\S)" % (HAN, HAN), translation)
            if m:
                head = normalize(m.group(1))
                t, self.lead = head + WIDE_SPACE + normalize(translation[m.end():]), len(head)
        m = re.match(r"\s*\d{1,2}(?:\.\d{1,2}){1,3}(?= +\S)", t)
        if m and self.seg["text"].startswith(m.group(0).strip()):     # a section number in a table of contents
            t = m.group(0).strip() + WIDE_SPACE + t[m.end():].strip()
        t = PLACEHOLDER.sub(put, t)
        # a model that dropped a placeholder must not make the formula vanish
        for k in range(1, len(fm) + 1):
            if k not in used:
                t += " {v%d}" % k if k in self.formulas else " " + fm[k - 1]["text"]
        return t.strip()

    def _indents(self):
        seg, st, s = self.seg, self.seg["style"], self.s0
        lines = seg["lines"]
        hanging = lines[1][0] - lines[0][0] if self.n > 1 else None
        m = _MARKER.match(self.text) if _MARKER.match(seg["text"]) else None
        if m and not self.heading and self.align in ("left", "justify") and (hanging is None or hanging > 0.3 * s):
            self.marker = m.group(1)
            self.text = self.text[m.end():]
            self.hang = hanging
        elif seg.get("_indent_em") is not None:
            self.first = seg["_indent_em"]
        elif st.get("indent") and not self.heading and self.align in ("left", "justify"):
            self.first = st["indent"] / s
        elif hanging is not None and hanging > 0.6 * s and self.align in ("left", "justify") and self.n > 2:
            self.rest = min(4.0, hanging / s)

    @property
    def narrow(self):
        return self.n <= 3 and self.x1 - self.x0 < 14 * self.s0

    def at(self, sf):
        """(lines, size) of the paragraph at a size factor."""
        if sf in self.made:
            return self.made[sf]
        size, pg = self.s0 * sf, self.page
        prefix = self.seg.get("prefix")
        text = (prefix + WIDE_SPACE if prefix else "") + self.text
        marks = []
        lead = self.seg.get("lead")
        k = 0 if self.style.bold else self.lead or lead_length(text, lead)
        if k:
            marks.append((0, k, self.style.having(bold=lead.get("bold"), italic=lead.get("italic"))))
        for a, b in raised_parts(text, self.seg.get("raised"), len(self.seg["text"])):
            marks.append((a, b, self.style.having(raised=True)))
        for m in re.finditer(r"(?<=[A-Za-z]{2})\+(?=\d\d\b)", text):     # [BMR+20]
            marks.append((m.start(), m.end(), self.style.having(raised=True)))
        fz = min(1.0, sf / SIZE)
        fm = {k: (w * fz, a * fz, b * fz) for k, (w, a, b) in self.formulas.items()}
        para = Paragraph(text, size, self.style, pg.fonts, marks, fm, pg.lang, hyphenate=not self.heading)
        width = self.x1 - self.x0
        first, rest = self.first * size, self.rest * size
        mark = None
        if self.marker:
            mark = Paragraph(self.marker, size, self.style, pg.fonts, lang=pg.lang)
            need = mark.natural_width() + 0.35 * size
            rest = first = max(need, min(self.hang, 3 * size)) if self.hang else need
        if self.align == "center":
            lines = para.balanced(width)
            for l in lines:
                l.shift((width - l.width) / 2 - l.x0)
        elif self.align == "right":
            lines = para.lines(width, justify=False)
            for l in lines:
                l.shift(width - l.x1)
        else:
            flush = not self.heading and not self.narrow and width > 10 * size
            lines = para.lines(width, first, rest, justify=flush)
        if mark and lines:
            for l in mark.lines(width, justify=False)[:1]:
                lines[0].places = l.places + lines[0].places
        self.made[sf] = (lines, size)
        return self.made[sf]

    def pitch(self, sf, leading):
        return (HEADING_LEADING if self.heading else leading) * self.s0 * sf

    def baselines(self, sf, leading):
        """Distance of each line from the first one."""
        lines, size = self.at(sf)
        p, y, out = self.pitch(sf, leading), 0.0, []
        for k, l in enumerate(lines):
            if k:
                a = lines[k - 1]
                d = p
                if a.below or l.above:       # a tall formula pushes the lines apart
                    d = max(p, max(a.below, DESCENT * size) + max(l.above, ASCENT * size) + 0.06 * size)
                y += d
            out.append(y)
        return out


class Run:
    """Paragraphs that follow each other in one column with nothing in between.
    They share the height the original took."""

    def __init__(self, blocks):
        self.blocks = blocks
        self.sf, self.leading = SIZE, LEADING[0]
        self.room = blocks[-1].bases[-1] - blocks[0].bases[0]
        self.spare = 0.0       # empty space below

    def gap(self, a, b, sf, leading):
        """From the last baseline of `a` to the first of `b`: the original distance, for the new line pitch."""
        pa, pb = a.pitch(sf, leading), b.pitch(sf, leading)
        g = b.bases[0] - a.bases[-1] + 0.5 * (pa - a.old_pitch + pb - b.old_pitch)
        g = max(g, 0.5 * (pa + pb))
        la, lb = a.at(sf)[0], b.at(sf)[0]
        if la and lb and (la[-1].below or lb[0].above):
            g = max(g, max(la[-1].below, DESCENT * a.s0) + max(lb[0].above, ASCENT * b.s0) + 0.06 * b.s0)
        return g

    def height(self, sf, leading):
        h = sum(b.baselines(sf, leading)[-1] for b in self.blocks if b.at(sf)[0])
        return h + sum(self.gap(a, b, sf, leading) for a, b in zip(self.blocks, self.blocks[1:]))

    def filling(self, sf, lo, hi, room):
        """The leading at which the text fills `room`, or None if it is too long."""
        if self.height(sf, hi) <= room:
            return hi
        if self.height(sf, lo) > room:
            return None
        a, b = lo, hi
        for _ in range(12):
            m = (a + b) / 2
            if self.height(sf, m) <= room:
                a = m
            else:
                b = m
        return a

    def target(self):
        if any(b.crossed for b in self.blocks):
            # rows of a table that reach into each other: keep the original's rows
            return min(b.old_pitch / (b.s0 * SIZE) for b in self.blocks)
        if all(b.narrow and not b.heading for b in self.blocks) and any(b.n > 1 for b in self.blocks):
            # the cells of a table: each line stays on its row
            return max(TIGHTEST, min(b.old_pitch / (b.s0 * SIZE) for b in self.blocks if b.n > 1))
        m = max((b.x1 - b.x0) / (b.s0 * SIZE) for b in self.blocks)
        lo, hi = LEADING
        return lo + (hi - lo) * min(1.0, max(0.0, (m - 18) / 20.0))

    def weight(self):
        return sum(max(0, len(b.at(SIZE)[0]) - 1) for b in self.blocks if not b.heading)

    def settle(self):
        """Choose the size, then the widest leading that fits."""
        hi = self.target()
        for sf, lo in SMALLER:
            # a last line may reach a little lower than in the original: there is always some room below
            for room in (self.room + 0.12 * self.blocks[-1].s0, self.room + self.spare):
                if room < self.room:
                    continue
                f = self.filling(sf, lo, hi, room)
                if f is not None:
                    self.sf, self.leading, self.used = sf, f, room
                    return
        self.sf, self.leading, self.used = SMALLER[-1][0], SMALLER[-1][1], self.room + self.spare

    def place(self):
        """[(block, [baseline])], spreading what is left over the gaps between paragraphs."""
        sf, ld = self.sf, self.leading
        left = self.room - self.height(sf, ld)
        caps = []
        for a, b in zip(self.blocks, self.blocks[1:]):
            if b.heading:
                caps.append(1.1 * b.s0)
            elif a.heading:
                caps.append(0.2 * b.s0)
            else:
                caps.append((0.35 if b.first else 0.5) * b.s0)
        k = min(1.0, max(0.0, left) / sum(caps)) if caps and sum(caps) else 0.0
        y, out = self.blocks[0].bases[0], []
        for i, b in enumerate(self.blocks):
            if i:
                y += self.gap(self.blocks[i - 1], b, sf, ld) + k * caps[i - 1]
            ys = [y + d for d in b.baselines(sf, ld)]
            out.append((b, ys))
            if ys:
                y = ys[-1]
        return out


class PageComposer:
    """Lays out the translated paragraphs of one page."""

    def __init__(self, items, segments, space, page_rect, fonts, lang, formulas, body):
        self.fonts, self.lang, self.body = fonts, lang, body
        self.space, self.rect = space, page_rect
        self.columns = [(s["bbox"][0], s["bbox"][2]) for s in segments
                        if len(s["lines"]) >= 3 and s["style"].get("align") == "justify" and not s["style"].get("bold")]
        self.blocks = []
        for seg, t in items:
            b = Block(seg, t, formulas.get(seg["id"]), self)
            if b.text:
                self._widen(b)
                b.crossed = self._crossed(b)
                self.blocks.append(b)
        self.runs = self._runs()

    # -- widths

    def _free_right(self, b, limit):
        y0, y1 = b.seg["bbox"][1] + 1, b.seg["bbox"][3] - 1
        for r in self.space.obstacles(b.seg["id"]):
            if r.y1 > y0 and r.y0 < y1 and r.x0 >= b.x1 - 1:
                limit = min(limit, r.x0 - 2)
        return max(b.x1, limit)

    def _free_left(self, b, limit):
        y0, y1 = b.seg["bbox"][1] + 1, b.seg["bbox"][3] - 1
        for r in self.space.obstacles(b.seg["id"]):
            if r.y1 > y0 and r.y0 < y1 and r.x1 <= b.x0 + 1:
                limit = max(limit, r.x1 + 2)
        return min(b.x0, limit)

    def _widen(self, b):
        """Lines of one column end at the same edge, however short the original's were."""
        s = b.s0
        if b.seg.get("leader"):
            b.align = "left"
            b.x1 = max(b.x1, b.seg["leader"][3] - 3 * b.seg["leader"][1])
            return
        if b.align == "center":
            if b.n <= 2:
                half = (b.x0 + b.x1) / 2
                left = self._free_left(b, self.rect.x0 + 30)
                right = self._free_right(b, self.rect.x1 - 30)
                w = min(half - left, right - half)
                if w > (b.x1 - b.x0) / 2:
                    b.x0, b.x1 = half - w, half + w
            return
        if b.align == "right" or (b.n > 2 and b.align == "justify"):
            return
        edges = []
        for x0, x1 in self.columns:
            inset = b.x0 - x0
            own_indent = b.n == 1 and b.seg.get("_indent_em") and 0.5 * s <= inset <= 3 * s
            if x1 >= b.x1 - 1 and (abs(inset) <= 2 or own_indent or (b.n == 1 and 0 < inset < 5 * s)):
                edges.append((x1, x0 if own_indent else b.x0))
        if edges:
            x1, x0 = min(edges)
            if x1 > b.x1:
                b.x1 = self._free_right(b, x1)
            b.x0 = x0
        elif b.n == 1:
            b.x1 = self._free_right(b, max(b.x1, b.seg.get("block", b.seg["bbox"])[2], min(self.rect.x1 - 24, b.x1 + 6 * s)))

    def _crossed(self, b):
        """Is this a short piece whose lines share their rows with another piece, as in a table?"""
        if b.n > 3:
            return False
        B = pymupdf.Rect(b.seg["bbox"])
        for sid, r in self.space.text:
            if sid != b.seg["id"] and min(r.x1, B.x1) - max(r.x0, B.x0) > 1 \
                    and min(r.y1, B.y1) - max(r.y0, B.y0) > 0.6 * b.s0:
                return True
        return False

    # -- what follows what

    def _follows(self, a, b):
        """`b` comes right after `a` in the same column and may move with it."""
        A, B = pymupdf.Rect(a.seg["bbox"]), pymupdf.Rect(b.seg["bbox"])
        s = b.s0
        if a.crossed or b.crossed:
            return False
        if B.y0 - A.y1 > 3.2 * max(s, a.s0) or a.caption or b.caption or a.align == "right":
            return False
        if abs(a.s0 - s) > 0.6 and not a.heading and not b.heading:
            return False        # a footnote never follows the body text up
        if self.space.tied(b.seg) or self.space.tied(a.seg):
            return False
        corridor = pymupdf.Rect(max(A.x0, B.x0), A.y1 + 0.5, min(A.x1, B.x1), B.y0 - 0.5)
        if corridor.y1 <= corridor.y0:
            return True
        ids = (a.seg["id"], b.seg["id"])
        if any(r.intersects(corridor) for sid, r in self.space.text if sid not in ids):
            return False
        both = A | B
        return not any((r + (-0.5, -1, 0.5, 1)).intersects(corridor) for r in self.space.graphics() if not r.contains(both))

    def _runs(self):
        order = sorted(self.blocks, key=lambda b: b.seg["bbox"][1])
        before, taken = {}, set()
        for i, b in enumerate(order):
            B = b.seg["bbox"]
            prev = None
            for a in order[:i]:
                A = a.seg["bbox"]
                if A[3] > B[1] + 0.35 * b.s0 or min(A[2], B[2]) - max(A[0], B[0]) < 0.5 * min(A[2] - A[0], B[2] - B[0]):
                    continue
                if prev is None or A[3] > prev.seg["bbox"][3]:
                    prev = a
            if prev is not None and id(prev) not in taken and self._follows(prev, b):
                before[id(b)] = prev
                taken.add(id(prev))
        after = {id(a): b for b in order for a in [before.get(id(b))] if a is not None}
        runs = []
        for b in order:
            if id(b) in before:
                continue
            chain = [b]
            while id(chain[-1]) in after:
                chain.append(after[id(chain[-1])])
            runs.append(Run(chain))
        return runs

    def _spare(self, run):
        """Empty space below a run, at most a line and a half."""
        last = run.blocks[-1]
        b = last.seg["bbox"]
        limit = b[3] + 1.6 * last.old_pitch
        for r in self.space.obstacles(last.seg["id"]):
            if r.x1 > last.x0 + 1 and r.x0 < last.x1 - 1 and r.y0 >= b[3] - 1:
                limit = min(limit, r.y0 - 1)
        return max(0.0, min(limit, self.rect.y1 - 6) - b[3])

    # -- the page

    def compose(self):
        for r in self.runs:
            r.spare = self._spare(r)
            r.settle()
        # paragraphs of one size share their line pitch wherever there is room for it
        groups = {}
        for r in self.runs:
            w = r.weight()
            if w >= 1 and r.sf == SIZE and not r.blocks[0].crossed:
                big = max(r.blocks, key=lambda b: len(b.text))
                groups.setdefault(round(big.s0 * 2), []).append((r.leading, w, r))
        for rs in groups.values():
            rs.sort(key=lambda x: x[0])
            total, acc, shared = sum(w for _, w, _ in rs), 0, rs[0][0]
            for ld, w, _ in rs:
                acc += w
                shared = ld
                if acc >= 0.35 * total:
                    break
            for ld, _, r in rs:
                r.leading = min(ld, max(shared, TIGHTEST) + 0.05)
        return [(r, p) for r in self.runs for p in r.place()]

    def _leader(self, canvas, b, line, y, size):
        """The dots of a table of contents, from the page number back to the title."""
        _, step, base, x0 = b.seg["leader"]
        if abs(base - y) > 0.3 * size or step <= 0.5:
            return
        face, sz = self.fonts.face(b.style.kind, "latin", "regular") or self.fonts.fallback(), b.s0
        gid = face.glyph(".")[0]
        t, x, end = canvas._text(b.style.color), x0, b.x0 + line.x1 + 0.5 * size
        while x > end:
            canvas._show(t, face, gid, 0x2E, sz, x, y)
            x -= step

    def draw(self, canvas):
        """Draw everything; returns how many paragraphs had to be set noticeably smaller."""
        small = 0
        for run, (b, ys) in self.compose():
            lines, size = b.at(run.sf)
            for l, y in zip(lines, ys):
                canvas.draw(l, b.x0, y, b.seg["id"])
            if b.seg.get("leader") and lines:
                self._leader(canvas, b, lines[-1], ys[-1], size)
            if run.sf < 0.9:
                small += 1
            if lines:
                box = b.seg["bbox"]
                b.seg["_placed"] = [min(box[0], b.x0 + min(l.x0 for l in lines)), ys[0] - 0.9 * size,
                                    max(box[2], b.x0 + max(l.x1 for l in lines)), ys[-1] + 0.2 * size]
            b.scale = min(1.0, run.sf / SIZE)
        return small
