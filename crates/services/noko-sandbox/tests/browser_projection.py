"""Synthetic CDP and optional network-denied Chromium projection tests."""
import base64
import json
import os
from pathlib import Path
import runpy
import select
import subprocess
import sys
import tempfile
import unittest

BRIDGE = Path(__file__).resolve().parents[1] / "src" / "browser.py"
BRIDGE_API = runpy.run_path(str(BRIDGE))
RootLoad = BRIDGE_API["RootLoad"]
extract_committed = BRIDGE_API["extract_committed"]
URL = "https://projection-fixture.invalid/"


def frame(loader):
    return {"id": "root", "loaderId": loader, "url": URL}


def commit(load, loader):
    load.event("Page.frameNavigated", {"frame": frame(loader)})


def ready(load, loader):
    load.event("Page.lifecycleEvent", {
        "frameId": "root", "loaderId": loader, "name": "DOMContentLoaded",
    })


class ProtocolTests(unittest.TestCase):
    def test_same_url_reload_waits_for_new_loader_dom_content_loaded(self):
        load = RootLoad("root")
        commit(load, "old")
        ready(load, "old")
        result_frame = frame("old")
        load.event("Page.frameStartedLoading", {"frameId": "root"})

        def commit_new():
            nonlocal result_frame
            commit(load, "new")
            result_frame = frame("new")

        pending = iter((commit_new, lambda: ready(load, "old"), lambda: ready(load, "new")))

        def call(method, params=None, session=None):
            if method == "Page.getFrameTree":
                return {"frameTree": {"frame": result_frame}}
            self.assertEqual(load.snapshot(result_frame)[1], "new")
            if method == "Page.createIsolatedWorld":
                return {"executionContextId": 42}
            self.assertEqual(method, "Runtime.evaluate")
            self.assertEqual(params["contextId"], 42)
            return {"result": {"value": {"url": URL, "text": "new document"}}}

        self.assertEqual(extract_committed(
            call, lambda: next(pending)(), "session", load, {"max_text_chars": 100},
        )["text"], "new document")

    def test_fragment_completion_preserves_outstanding_reload(self):
        load = RootLoad("root")
        commit(load, "old")
        ready(load, "old")
        load.event("Page.frameStartedLoading", {"frameId": "root"})
        load.event("Page.navigatedWithinDocument", {"frameId": "root"})
        self.assertIsNotNone(load.snapshot(frame("old")))
        load.event("Page.frameStartedNavigating", {"frameId": "root", "navigationType": "reload"})
        load.event("Page.navigatedWithinDocument", {"frameId": "root"})
        self.assertIsNone(load.snapshot(frame("old")))

    def test_reload_during_isolated_eval_cannot_return_old_text(self):
        load = RootLoad("root")
        commit(load, "old")
        ready(load, "old")

        def call(method, params=None, session=None):
            if method == "Page.getFrameTree":
                return {"frameTree": {"frame": frame("old")}}
            if method == "Page.createIsolatedWorld":
                return {"executionContextId": 42}
            self.assertEqual(method, "Runtime.evaluate")
            load.event("Page.frameStartedNavigating", {
                "frameId": "root", "navigationType": "reload",
            })
            load.event("Page.navigatedWithinDocument", {"frameId": "root", "url": URL})
            self.assertIsNone(load.snapshot(frame("old")))
            return {"result": {"value": {"url": URL, "text": "stale response"}}}

        with self.assertRaisesRegex(RuntimeError, "changed during extraction"):
            extract_committed(call, self.fail, "session", load, {"max_text_chars": 100})


@unittest.skipUnless(
    sys.platform == "darwin" and all(key in os.environ for key in (
        "NOKO_TEST_CHROMIUM_CACHE", "NOKO_TEST_CHROMIUM_REVISION",
    )),
    "requires a cached macOS Chromium shell",
)
class LocalChromiumTests(unittest.TestCase):
    def fetch_projection(self, bodies, projection, wait_ms=0):
        # Chromium is local and all network access is denied. Substitute the
        # fixture manifest to select the locally supplied cached revision.
        revision = os.environ["NOKO_TEST_CHROMIUM_REVISION"]
        with tempfile.TemporaryDirectory() as temp:
            package = Path(temp) / "playwright"
            manifest = package / "driver" / "package" / "browsers.json"
            manifest.parent.mkdir(parents=True)
            (package / "__init__.py").touch()
            manifest.write_text(json.dumps({"browsers": [
                {"name": "chromium-headless-shell", "revision": revision},
            ]}))
            # Chromium cannot install its own sandbox on top of Seatbelt.
            # This projection-only fixture runs it inside the outer network
            # denial, without the nested Chromium sandbox. Production does
            # not add these flags.
            wrapper = """
import os, runpy, sys
spawn = os.posix_spawn
def fixture_spawn(executable, args, env, **kwargs):
    return spawn(executable, [*args, '--no-sandbox', '--disable-gpu'], env, **kwargs)
os.posix_spawn = fixture_spawn
runpy.run_path(sys.argv[1], run_name='__main__')
"""
            command = ("/usr/bin/sandbox-exec", "-p", "(version 1) (allow default) (deny network*)",
                       sys.executable, "-c", wrapper, str(BRIDGE))
            with subprocess.Popen(
                command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                text=True, env={**os.environ, "PYTHONPATH": temp,
                                "PLAYWRIGHT_BROWSERS_PATH": os.environ["NOKO_TEST_CHROMIUM_CACHE"]},
            ) as process:
                def send(message):
                    process.stdin.write(json.dumps(message) + "\n")
                    process.stdin.flush()

                send({"url": URL, "wait_ms": wait_ms, "timeout_ms": 6000,
                      "max_text_chars": 50_000, "projection": projection})
                for item in bodies:
                    expected_url, body = item if isinstance(item, tuple) else (URL, item)
                    if not select.select([process.stdout], [], [], 10)[0]:
                        process.kill()
                        self.fail("browser projection timed out")
                    line = process.stdout.readline()
                    if not line:
                        self.fail(process.stderr.read())
                    route = json.loads(line)
                    self.assertEqual(route["url"], expected_url)
                    self.assertEqual(route["main_navigation"], expected_url == URL)
                    send({"target_id": route["target_id"], "request_id": route["request_id"],
                          "ok": True, "status": 200, "headers": [["content-type", "text/html; charset=utf-8"]],
                          "body": base64.b64encode(body.encode()).decode()})
                try:
                    stdout, stderr = process.communicate(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.communicate()
                    raise
                self.assertEqual(process.returncode, 0, stderr)
                self.assertLessEqual(len(stdout.encode()), 512 * 1024)
                return json.loads(stdout)

    def test_computed_visibility_and_aggregate_encoded_candidate_limit(self):
        long_links = "".join(f'<a href="/{i}/{"a" * 4000}"></a>' for i in range(60))
        html = ('<!doctype html><head><title>Projection</title><link rel="icon" href="data:,">'
                '<style>.hidden { display: none } .invisible { visibility: hidden } '
                '.restored { visibility: visible }</style></head><body>'
                'inline<strong>join</strong><div class="hidden">display none</div>'
                '<p class="invisible">invisible<span class="restored">restored</span></p>'
                '<a class="hidden" href="/hidden-link">hidden link</a>'
                '<a href="/first">first</a>' + long_links + '</body>')
        rich = self.fetch_projection([html], True)["page"]
        legacy = self.fetch_projection([html], False)["result"]
        self.assertEqual(rich["text"], legacy)
        self.assertIn("inlinejoin", legacy)
        self.assertIn("restored", legacy)
        self.assertNotIn("display none", legacy)
        self.assertNotIn("invisible", legacy)
        self.assertNotIn("hidden link", legacy)
        self.assertEqual(rich["title"], "Projection")
        self.assertEqual(rich["links"][0], URL + "first")
        self.assertTrue(rich["links"][1].startswith(URL + "0/"))
        self.assertGreater(len(rich["links"]), 20)
        self.assertLess(len(rich["links"]), 60)

    def test_fragment_navigation_completes_without_new_loader(self):
        html = ('<!doctype html><link rel="icon" href="data:,"><body>Fragment'
                '<script>setTimeout(() => location.hash = "section", 50)</script>')
        page = self.fetch_projection([html], True, wait_ms=300)["page"]
        self.assertEqual(page["url"], URL + "#section")
        self.assertEqual(page["text"], "Fragment")

    def test_removing_cross_site_child_frame_keeps_root_alive(self):
        child = "https://child-fixture.invalid/"
        html = ('<!doctype html><link rel="icon" href="data:,">parent'
                '<iframe src="' + child + '"></iframe>'
                '<script>setTimeout(() => document.querySelector("iframe").remove(), 150)</script>')
        page = self.fetch_projection([html, (child, "<!doctype html>child")], True, wait_ms=400)["page"]
        self.assertEqual(page["text"], "parent")

    def test_article_base_and_closed_details(self):
        html = ('<!doctype html><base href="/articles/"><link rel="icon" href="data:,">'
                '<nav><a href="/menu">Menu</a></nav><article>' + 'Readable content. ' * 20 +
                '<a href="story">Story</a><details><summary>Summary</summary>'
                '<a href="closed">Closed</a></details></article>')
        page = self.fetch_projection([html], True)["page"]
        self.assertNotIn("Menu", page["text"])
        self.assertNotIn("Closed", page["text"])
        self.assertEqual(page["links"], [URL + "articles/story"])

    def test_display_contents_anchor_with_rendered_descendant(self):
        head = '<!doctype html><link rel="icon" href="data:,"><nav><a href="/menu">menu</a></nav>'
        html = (head + '<article>' + 'a' * 80 +
                '<a style="display:contents" href="/story"><strong>Read story</strong></a>'
                '<a style="display:contents" href="/text">Direct text</a>'
                '<a style="display:contents" href="/hidden"><span style="display:none">Hidden</span></a>'
                '<div style="content-visibility:hidden"><a style="display:contents" href="/ancestor">'
                '<strong>Hidden ancestor</strong></a></div>'
                '<details><summary>Summary</summary><a style="display:contents" href="/closed">'
                '<strong>Closed</strong></a></details></article>')
        page = self.fetch_projection([html], True)["page"]
        self.assertIn("Read story", page["text"])
        self.assertEqual(page["links"], [URL + "story", URL + "text"])

    def test_region_selection_and_ancestor_content_visibility(self):
        head = '<!doctype html><link rel="icon" href="data:,"><nav><a href="/menu">Menu</a></nav>'
        cases = (
            ('eighty nonspace characters', '<article>' + 'x' * 80 +
             '<a href="/story">Story</a></article>', [URL + 'story']),
            ('longest article before main', '<main>' + 'x' * 250 +
             '<a href="/main">Main</a></main><article>' + 'y' * 240 +
             '<a href="/small">Small</a></article><article>' + 'z' * 280 +
             '<a href="/story">Story</a></article>', [URL + 'story']),
            ('role main', '<section role="main">' + 'x' * 240 +
             '<a href="/story">Story</a></section>', [URL + 'story']),
            ('closed article', '<details><summary>Show</summary><article>' + 'x' * 250 +
             '<a href="/closed">Closed</a></article></details><article>' + 'y' * 240 +
             '<a href="/story">Story</a></article>', [URL + 'story']),
            ('hidden ancestor', '<section style="content-visibility:hidden">'
             '<a href="/hidden">Hidden</a></section><a href="/shown">Shown</a>',
             [URL + 'menu', URL + 'shown']),
        )
        for name, content, links in cases:
            with self.subTest(name=name):
                page = self.fetch_projection([head + content], True)["page"]
                self.assertEqual(page["links"], links)
                if name == 'hidden ancestor':
                    self.assertNotIn('Hidden', page['text'])

    def test_same_url_reload_projects_only_the_second_document(self):
        head = '<!doctype html><link rel="icon" href="data:,">'
        first = head + ('<title>Old document</title><body>Old loader'
                        '<script>setTimeout(() => location.reload(), 50)</script>')
        second = head + '<title>New document</title><body>New loader'
        result = self.fetch_projection([first, second], True, wait_ms=300)["page"]
        self.assertEqual(result["url"], URL)
        self.assertEqual(result["title"], "New document")
        self.assertEqual(result["text"], "New loader")


if __name__ == "__main__":
    unittest.main()
