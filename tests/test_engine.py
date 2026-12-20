#!/usr/bin/env python3
"""Tests of the layout engine on small PDFs made here. Run with scripts/test.sh."""

import contextlib
import io
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENGINE = os.path.join(ROOT, "engine", "pdf_engine.py")
sys.path.insert(0, os.path.join(ROOT, "engine"))
import pymupdf  # noqa: E402
import cjk_typeset  # noqa: E402
import pdf_engine  # noqa: E402

FONTS = os.path.expanduser("~/Library/Application Support/DualPDF/fonts")
PROSE = ("Recurrent neural networks have been firmly established as state of the art approaches in sequence "
         "modeling and transduction problems such as language modeling and machine translation. Numerous efforts "
         "have since continued to push the boundaries of recurrent language models.")
CHINESE = ("循环神经网络已牢固确立为序列建模以及语言建模、机器翻译等转换问题中的最先进方法[13]。此后，大量工作持续推动"
           "循环语言模型的边界，Transformer 在 WMT 2014 上达到 28.4 BLEU。")


def paper(path, pages=2):
    """A plain document: a heading, three paragraphs and a page number on each page."""
    d = pymupdf.open()
    for n in range(pages):
        p = d.new_page(width=612, height=792)
        p.insert_text((72, 90), "%d Introduction" % (n + 1), fontsize=14, fontname="tibo")
        for k in range(3):
            p.insert_textbox((72, 110 + k * 90, 540, 190 + k * 90), PROSE, fontsize=10, fontname="tiro", align=3)
        p.insert_text((300, 760), str(n + 1), fontsize=9, fontname="tiro")
    d.save(path)
    return path


class EngineTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="dualpdf-test-")
        self.addCleanup(shutil.rmtree, self.dir, True)

    def path(self, name):
        return os.path.join(self.dir, name)

    def run_engine(self, *args):
        """The last event of one command, run in this process."""
        out, err, old = io.StringIO(), io.StringIO(), (sys.argv, signal.getsignal(signal.SIGTERM))
        sys.argv = [ENGINE] + [str(a) for a in args]
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                try:
                    pdf_engine.main()
                except SystemExit:
                    pass
        finally:
            sys.argv = old[0]
            signal.signal(signal.SIGTERM, old[1])
        self.stderr = err.getvalue()
        return json.loads(out.getvalue().splitlines()[-1])

    def extract(self, pdf, *more):
        done = self.run_engine("extract", "--input", pdf, "--output", self.path("s.json"), *more)
        self.assertEqual(done["event"], "done", done)
        with open(self.path("s.json"), encoding="utf-8") as f:
            return done, json.load(f)["segments"]

    def render(self, pdf, translations, *more, lang="zh-Hans"):
        with open(self.path("t.json"), "w", encoding="utf-8") as f:
            json.dump(translations, f)
        return self.run_engine("render", "--input", pdf, "--segments", self.path("s.json"), "--translations", self.path("t.json"),
                               "--output", self.path("o.pdf"), "--layout", self.path("l.json"), "--lang", lang, "--font-dir", FONTS, *more)

    def translated(self, segments, heading="引言", text=CHINESE):
        return {s["id"]: heading if len(s["text"]) < 40 else text for s in segments if not s["skip"]}

    # the whole way

    def test_translation_replaces_the_text_and_nothing_else(self):
        pdf = paper(self.path("a.pdf"))
        done, segments = self.extract(pdf)
        self.assertEqual(done["translatable"], 8)
        done = self.render(pdf, self.translated(segments))
        self.assertEqual((done["translated_pages"], done["failed"], done["simpler"], done["spoiled"]), (2, 0, 0, []), self.stderr)
        out = pymupdf.open(self.path("o.pdf"))
        for page in out:
            text = page.get_text().replace("\n", "")
            self.assertEqual(text.count("循环神经网络已牢固确立"), 3)
            self.assertIn("引言", text)
            self.assertNotIn("Recurrent", text)
            for w in page.get_text("words"):
                self.assertTrue(70 <= w[0] and w[2] <= 546, w)      # inside the column
        with open(self.path("l.json"), encoding="utf-8") as f:
            self.assertEqual(len(json.load(f)), 8)

    def test_some_pages_only(self):
        pdf = paper(self.path("a.pdf"), 4)
        _, segments = self.extract(pdf)
        done = self.render(pdf, self.translated(segments), "--pages", "2,4")
        self.assertEqual(done["event"], "done")
        self.assertEqual(len(pymupdf.open(self.path("o.pdf"))), 2)

    def test_untranslated_paragraphs_stay(self):
        pdf = paper(self.path("a.pdf"), 1)
        _, segments = self.extract(pdf)
        t = self.translated(segments)
        long = [s["id"] for s in segments if len(s["text"]) > 40 and not s["skip"]]
        del t[long[1]]
        self.render(pdf, t)
        text = pymupdf.open(self.path("o.pdf"))[0].get_text()
        self.assertEqual(text.count("Recurrent neural networks"), 1)

    def test_other_languages(self):
        pdf = paper(self.path("a.pdf"), 1)
        for lang, text in (("ja", "再帰型ニューラルネットワークは、系列モデリングにおける最先端の手法として確立されている。"),
                           ("zh-Hant", "循環神經網路已牢固確立為序列建模的最先進方法。"),
                           ("ko", "순환 신경망은 시퀀스 모델링에서 최첨단 접근 방식으로 확립되었다."),
                           ("fr", "Les réseaux de neurones récurrents sont fermement établis.")):
            _, segments = self.extract(pdf, "--lang", lang)
            done = self.render(pdf, self.translated(segments, text, text), lang=lang)
            self.assertEqual((done["event"], done.get("failed")), ("done", 0), lang)
            got = pymupdf.open(self.path("o.pdf"))[0].get_text().replace("\n", "").replace(" ", "")
            self.assertIn(text.replace(" ", "")[:8], got, lang)

    # files that are not as they should be

    def test_problem_files_are_explained(self):
        d = pymupdf.open(paper(self.path("a.pdf"), 1))
        d.save(self.path("locked.pdf"), encryption=pymupdf.PDF_ENCRYPT_AES_256, owner_pw="o", user_pw="u")
        open(self.path("empty.pdf"), "wb").close()
        with open(self.path("garbage.pdf"), "wb") as f:
            f.write(b"not a pdf at all")
        for name, words in (("locked", "加密"), ("empty", "损坏"), ("garbage", "损坏"), ("missing", "找不到文件")):
            done = self.run_engine("extract", "--input", self.path(name + ".pdf"), "--output", self.path("s.json"))
            self.assertEqual(done["event"], "error", name)
            self.assertIn(words, done["message"])

    def test_scanned_document_has_no_paragraphs(self):
        a = pymupdf.open(paper(self.path("a.pdf"), 1))
        d = pymupdf.open()
        p = d.new_page()
        p.insert_image(p.rect, pixmap=a[0].get_pixmap(dpi=40))
        d.save(self.path("scan.pdf"))
        done, _ = self.extract(self.path("scan.pdf"))
        self.assertEqual(done["segments"], 0)

    def test_one_bad_page_does_not_spoil_the_others(self):
        pdf = paper(self.path("a.pdf"), 3)
        real = pdf_engine.page_segments
        self.addCleanup(setattr, pdf_engine, "page_segments", real)

        def bad(page, number, lang):
            if number == 1:
                raise RuntimeError("test")
            return real(page, number, lang)
        pdf_engine.page_segments = bad
        done, segments = self.extract(pdf)
        self.assertEqual(done["unreadable"], [2])
        self.assertEqual({s["page"] for s in segments}, {0, 2})

    def test_page_that_cannot_be_typeset_stays_as_it_was(self):
        pdf = paper(self.path("a.pdf"), 3)
        _, segments = self.extract(pdf)
        real, calls = pdf_engine.PageSpace, []
        self.addCleanup(setattr, pdf_engine, "PageSpace", real)

        def bad(page, segs):        # after the text was taken away
            calls.append(page.number)
            if page.number == 1:
                raise RuntimeError("test")
            return real(page, segs)
        pdf_engine.PageSpace = bad
        done = self.render(pdf, self.translated(segments))
        self.assertEqual((done["spoiled"], done["translated_pages"], done["pages"]), ([2], 2, 3))
        out = pymupdf.open(self.path("o.pdf"))
        self.assertEqual([("Recurrent" in p.get_text(), "循环" in p.get_text()) for p in out], [(False, True), (True, False), (False, True)])

    def test_typesetter_failure_falls_back_for_that_page(self):
        pdf = paper(self.path("a.pdf"), 2)
        _, segments = self.extract(pdf)
        real = cjk_typeset.PageComposer.draw
        self.addCleanup(setattr, cjk_typeset.PageComposer, "draw", real)

        def half(composer, canvas):     # fails when everything is drawn already
            result = real(composer, canvas)
            if composer.blocks[0].seg["page"] == 0:
                raise RuntimeError("test")
            return result
        cjk_typeset.PageComposer.draw = half
        done = self.render(pdf, self.translated(segments))
        self.assertEqual((done["simpler"], done["failed"], done["spoiled"]), (1, 0, []))
        for p in pymupdf.open(self.path("o.pdf")):
            self.assertEqual(p.get_text().replace("\n", "").replace(" ", "").count("循环神经网络已牢固确立"), 3)

    def test_stopping_leaves_no_temporary_files(self):
        pdf = paper(self.path("a.pdf"), 60)
        _, segments = self.extract(pdf)
        with open(self.path("t.json"), "w", encoding="utf-8") as f:
            json.dump(self.translated(segments), f)
        tmp = self.path("tmp")
        os.mkdir(tmp)
        p = subprocess.Popen([sys.executable, ENGINE, "render", "--input", pdf, "--segments", self.path("s.json"), "--translations",
                              self.path("t.json"), "--output", self.path("o.pdf"), "--font-dir", FONTS],
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=dict(os.environ, TMPDIR=tmp))
        for line in p.stdout:
            if b'"render"' in line:
                break
        p.send_signal(signal.SIGTERM)
        began = time.time()
        p.stdout.read()
        self.assertNotEqual(p.wait(10), 0)
        p.stdout.close()
        self.assertLess(time.time() - began, 3)
        self.assertEqual(os.listdir(tmp), [])
        self.assertFalse(os.path.exists(self.path("o.pdf")) or os.path.exists(self.path("o.pdf.part")))

    # Chinese punctuation

    def test_punctuation(self):
        for given, wanted in (("模型很好,效果不错.", "模型很好，效果不错。"),
                              ("使用 \"注意力\" 机制", "使用“注意力”机制"),
                              ("准确率为3.14%", "准确率为3.14%"),
                              ("公式 {v1} 和｛v2｝", "{v1}"),
                              ("等等...", "……")):
            got = cjk_typeset.normalize(given)
            self.assertIn(wanted, got, given)
            self.assertEqual(cjk_typeset.normalize(got), got)


if __name__ == "__main__":
    unittest.main(verbosity=1)
