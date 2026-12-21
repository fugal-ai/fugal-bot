"""Tests for webapp-hide-entries.py (stdlib only, no network): the style block goes in once, before
</head>, and the script refuses a bundle whose index.html or sidebar markup has changed.
The real bundle is checked at image build time (bot/Dockerfile).

  python3 -I bot/test_webapp_hide_entries.py
"""
import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "webapp-hide-entries.py")
spec = importlib.util.spec_from_file_location("hide", SCRIPT)
hide = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hide)

INDEX = "<!doctype html><html><head><title>Hermes</title><script>pre()</script></head><body></body></html>"
# The sidebar as Hermes v1.0.4's minified main-*.js spells it (abridged).
BUNDLE = (
    "te=`portal-rail portal-global-nav shrink-0`,oe=`global-nav`;"
    "r=[{id:`connections`,label:u.page.title,icon:`symbol-misc`,area:`connections`,route:Cx,"
    "active:P===`connections`,metric:`ia.rail.capabilities`,spot:`capabilities`},"
    "{id:`capabilities`,label:`Hermes Market`,icon:`plug`,area:`capabilities`,spot:null}];"
    '(0,Z.jsxs)(`button`,{"aria-current":a?`page`:void 0,"aria-label":o,className:`portal-nav-row`,'
    '"data-context-menu-skip":``,"data-nav-spot":u===null?void 0:u??n,onClick:c})'
)


class HideEntries(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dist = self.tmp.name
        os.mkdir(os.path.join(self.dist, "assets"))
        self.write("index.html", INDEX)
        self.write("assets/main-abc.js", BUNDLE)
        self.write("assets/other-def.js", "console.log(1)")

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, name, text):
        with open(os.path.join(self.dist, name), "w", encoding="utf-8") as f:
            f.write(text)

    def read(self, name="index.html"):
        with open(os.path.join(self.dist, name), encoding="utf-8") as f:
            return f.read()

    def run_script(self, *extra):
        return subprocess.run([sys.executable, "-I", SCRIPT, self.dist, *extra],
                              capture_output=True, text=True)

    def test_adds_the_style_once_before_head(self):
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        html = self.read()
        self.assertEqual(html, INDEX.replace("</head>", hide.STYLE + "</head>"))
        self.assertEqual(html.count("<style"), 1)
        # a second run refuses rather than adding it twice
        r = self.run_script()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("already has the style block", r.stderr)
        self.assertEqual(self.read(), html)

    def test_output_elsewhere_leaves_the_bundle_alone(self):
        out = os.path.join(self.dist, "out.html")
        self.assertEqual(self.run_script(out).returncode, 0)
        self.assertEqual(self.read(), INDEX)
        self.assertIn(hide.MARK, self.read("out.html"))

    def test_style_is_only_attribute_selectors_on_the_two_rows(self):
        self.assertIn('[aria-label="Hermes Market"]', hide.STYLE)
        self.assertIn('[data-nav-spot="capabilities"]', hide.STYLE)
        self.assertEqual(hide.STYLE.count("{display:none!important}"), 1)
        self.assertNotIn("<script", hide.STYLE)

    def test_refuses_a_missing_index(self):
        os.remove(os.path.join(self.dist, "index.html"))
        r = self.run_script()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("is missing", r.stderr)

    def test_refuses_no_or_two_head_ends(self):
        for html in (INDEX.replace("</head>", ""), INDEX.replace("</head>", "</head></head>")):
            self.write("index.html", html)
            r = self.run_script()
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("want exactly 1", r.stderr)
            self.assertEqual(self.read(), html)

    def test_refuses_a_changed_sidebar(self):
        for old, new, name in (
            ("label:`Hermes Market`", "label:`Market`", "Hermes Market row"),
            ("spot:`capabilities`", "spot:`apps`", "Connections row"),
            ('"aria-label":o,className:`portal-nav-row`', '"aria-label":o,className:`nav-row`', "rail rows"),
            ("oe=`global-nav`", "oe=`side-nav`", "global-nav"),
        ):
            with self.subTest(name=name):
                self.write("assets/main-abc.js", BUNDLE.replace(old, new))
                r = self.run_script()
                self.assertNotEqual(r.returncode, 0)
                self.assertIn("sidebar changed", r.stderr)
                self.assertIn(name, r.stderr)
                self.assertEqual(self.read(), INDEX)

    def test_refuses_no_javascript(self):
        for name in ("main-abc.js", "other-def.js"):
            os.remove(os.path.join(self.dist, "assets", name))
        r = self.run_script()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("no JavaScript", r.stderr)


if __name__ == "__main__":
    unittest.main()
