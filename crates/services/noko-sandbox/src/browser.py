"""Own the Chromium DevTools pipe; all web responses come from the host."""
import base64
import fcntl
import importlib.resources
import json
import os
import platform
import select
import shutil
import signal
import sys
import tempfile
import time

AUTO = {"autoAttach": True, "waitForDebuggerOnStart": True, "flatten": True}
MAX_FRAME = 4 * 1024 * 1024
MAX_RESULT_FRAME = 512 * 1024
MAX_EVENTS = 4096
MAX_SESSIONS = 100
INIT = """(() => {
for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport', 'WebSocket']) {
  Object.defineProperty(globalThis, name, {value: undefined, writable: false, configurable: false});
}
})()"""


class RootLoad:
    """Track the committed document, including same-URL navigations."""

    def __init__(self, frame_id):
        self.frame_id = frame_id
        self.loader = None
        self.ready = set()
        self.pending = True
        self.generation = 0
        self.cross_document_pending = False

    def begin(self, cross_document=False):
        self.cross_document_pending |= cross_document
        self.pending = True
        self.generation += 1

    def event(self, kind, data):
        if kind == "Page.frameNavigated":
            frame = data["frame"]
            if frame["id"] == self.frame_id:
                self.loader = frame.get("loaderId")
                self.pending = False
                self.cross_document_pending = False
                self.generation += 1
        elif data.get("frameId") == self.frame_id:
            if kind == "Page.frameStartedLoading":
                self.begin()
            elif kind == "Page.frameStartedNavigating":
                if data.get("navigationType") not in ("sameDocument", "historySameDocument"):
                    self.begin(cross_document=True)
                else:
                    self.generation += 1
            elif kind == "Page.navigatedWithinDocument":
                if not self.cross_document_pending:
                    self.pending = False
                self.generation += 1
            elif kind == "Page.lifecycleEvent" and data["name"] == "DOMContentLoaded":
                self.ready.add(data["loaderId"])

    def snapshot(self, frame):
        if (self.pending or frame["id"] != self.frame_id
                or self.loader != frame.get("loaderId") or self.loader not in self.ready):
            return None
        return self.generation, self.loader, frame["url"] + frame.get("urlFragment", "")


EXTRACT = r"""(() => {
  const bounded = (value, max) => {
    let count = 0, end = 0;
    for (const char of value || '') {
      if (count++ === max) break;
      end += char.length;
    }
    return (value || '').slice(0, end).toWellFormed();
  };
  if (document.readyState === 'loading') throw Error('document is loading');
  const links = [];
  const articles = [], mains = [], visibleLinks = new Set();
  const encoder = new TextEncoder();
  let date = null, count = 0, textLength = 0, linkBytes = 0, linksFull = false;
  const stack = document.documentElement ? [[document.documentElement, 0, false]] : [];
  while (stack.length) {
    const [node, depth, hiddenParent] = stack.pop();
    if (++count > 20000 || depth > 128) throw Error('document bounds');
    if (node.nodeType === 3 || node.nodeType === 4) {
      textLength += node.length;
      if (textLength > 200000) throw Error('document text bounds');
    }
    if (node.nodeType !== 1) continue;
    const tag = node.localName;
    let hidden = hiddenParent;
    if (PROJECTION && !hidden) {
      const style = getComputedStyle(node);
      hidden = ['script', 'style', 'noscript', 'iframe', 'svg', 'template'].includes(tag) ||
        node.hasAttribute('hidden') || node.getAttribute('aria-hidden') === 'true' ||
        style.display === 'none' || style.contentVisibility === 'hidden';
    }
    if (PROJECTION) {
      if (tag === 'article' && articles.length < 20) articles.push([node, hidden]);
      if ((tag === 'main' || node.getAttribute('role') === 'main') && mains.length < 20)
        mains.push([node, hidden]);
      if (tag === 'a' && !hidden) visibleLinks.add(node);
    }
    if (PROJECTION && tag === 'meta' && date === null) {
      const key = node.getAttribute('property') || node.getAttribute('name') || '';
      if (key.length <= 32 && ['article:published_time', 'datepublished', 'date'].includes(key.toLowerCase()))
        date = bounded(node.getAttribute('content'), 80) || null;
    }
    for (let child = node.lastChild; child; child = child.previousSibling) {
      if (stack.length + count >= 20000) throw Error('document bounds');
      stack.push([child, depth + 1, hidden]);
    }
  }
  // Bound the DOM before asking Chromium for its rendered text. innerText
  // falls back to textContent for a non-rendered body, which is not readable
  // page text.
  const body = document.body;
  const visible = body && getComputedStyle(body).display !== 'none' &&
    getComputedStyle(document.documentElement).display !== 'none';
  // Select the longest qualifying article, or main if no article qualifies.
  // The first pass bounds all nodes before innerText is read.
  let region = body;
  if (PROJECTION && visible) {
    let descendantCount = 0;
    const renderedContents = anchor => {
      const pending = Array.from(anchor.childNodes, child => [child, true]);
      while (pending.length) {
        const [child, textVisible] = pending.pop();
        if (++descendantCount > 20000) throw Error('document bounds');
        if (child.nodeType === 3 && child.length && textVisible) {
          const range = document.createRange();
          range.selectNodeContents(child);
          if (range.getClientRects().length) return true;
        } else if (child.nodeType === 1) {
          const style = getComputedStyle(child);
          if (['script', 'style', 'noscript', 'iframe', 'svg', 'template'].includes(child.localName) ||
              child.hasAttribute('hidden') || child.getAttribute('aria-hidden') === 'true' ||
              style.display === 'none' || style.contentVisibility === 'hidden') continue;
          const childVisible = style.visibility !== 'hidden' && style.visibility !== 'collapse';
          if (childVisible && child.getClientRects().length) return true;
          let children = child.childNodes;
          if (child.localName === 'details' && !child.open) {
            const summary = Array.from(child.children).find(item => item.localName === 'summary');
            children = summary ? [summary] : [];
          }
          for (const item of children) pending.push([item, childVisible]);
        }
      }
      return false;
    };
    for (const group of [articles, mains]) {
      let longest = 0, selected = null;
      for (const [node, hidden] of group) {
        const style = getComputedStyle(node);
        if (hidden || style.visibility === 'hidden' || style.visibility === 'collapse' ||
            !node.getClientRects().length) continue;
        const text = node.innerText || '';
        if (text.replace(/\s/g, '').length >= 80 && text.length > longest) {
          longest = text.length;
          selected = node;
        }
      }
      if (selected) { region = selected; break; }
    }
    for (const node of region.querySelectorAll('a[href]')) {
      if (linksFull || links.length >= 200) break;
      const style = getComputedStyle(node);
      if (!visibleLinks.has(node) || style.visibility === 'hidden' || style.visibility === 'collapse' ||
          node.closest('[hidden], [aria-hidden="true"]')) continue;
      let closed = false;
      for (let ancestor = node.parentElement; ancestor; ancestor = ancestor.parentElement) {
        if (ancestor.localName === 'details' && !ancestor.open) {
          const summary = Array.from(ancestor.children).find(child => child.localName === 'summary');
          if (!summary || !summary.contains(node)) { closed = true; break; }
        }
      }
      if (closed) continue;
      if (!node.getClientRects().length &&
          (style.display !== 'contents' || !renderedContents(node))) continue;
      const href = node.href;
      if (href && href.length <= 4096 && encoder.encode(href).length <= 4096) {
        const safeHref = href.toWellFormed();
        const size = encoder.encode(JSON.stringify(safeHref)).length + 1;
        if (linkBytes + size > 128 * 1024) linksFull = true;
        else { links.push(safeHref); linkBytes += size; }
      }
    }
  }
  const url = location.href;
  if (url.length > 4096 || encoder.encode(url).length > 4096) throw Error('document URL bounds');
  return {url, title: PROJECTION ? bounded(document.title, 500) : '',
          text: visible ? bounded(region.innerText, LIMIT) : '', links, published_at: date};
})()"""


def extract_committed(call, pump, root, root_load, config):
    def snapshot():
        frame = call("Page.getFrameTree", session=root)["frameTree"]["frame"]
        return root_load.snapshot(frame)

    while (selected := snapshot()) is None:
        pump()
    world = call("Page.createIsolatedWorld", {"frameId": root_load.frame_id,
                 "worldName": "noko-reader"}, root)["executionContextId"]
    if snapshot() != selected:
        raise RuntimeError("document changed before extraction")
    expression = EXTRACT.replace("LIMIT", str(config["max_text_chars"])).replace(
        "PROJECTION", "true" if config.get("projection") else "false")
    result = call("Runtime.evaluate", {"expression": expression,
                  "contextId": world, "returnByValue": True}, root)
    value = result.get("result", {}).get("value")
    if "exceptionDetails" in result or not isinstance(value, dict):
        raise RuntimeError("document extraction failed")
    if snapshot() != selected or value.get("url") != selected[2]:
        raise RuntimeError("document changed during extraction")
    return value


def main():
    config = json.loads(sys.stdin.buffer.readline(65537))
    deadline = time.monotonic() + config["timeout_ms"] / 1000
    cache = os.environ["PLAYWRIGHT_BROWSERS_PATH"]
    # Select the revision pinned by the installed Playwright package, never PATH.
    manifest = json.loads(importlib.resources.files("playwright").joinpath(
        "driver", "package", "browsers.json").read_text())
    revisions = [item["revision"] for item in manifest["browsers"]
                 if item["name"] == "chromium-headless-shell"]
    if len(revisions) != 1 or not revisions[0].isdigit():
        raise RuntimeError("invalid bundled Chromium revision")
    bundle = os.path.join(cache, "chromium_headless_shell-" + revisions[0])
    machine = platform.machine().lower()
    arch = {"aarch64": "arm64", "arm64": "arm64", "x86_64": "x64"}.get(machine)
    system = {"linux": "linux", "darwin": "mac"}.get(sys.platform)
    if not arch or not system:
        raise RuntimeError("unsupported Chromium platform")
    candidates = [os.path.join(bundle, directory, executable)
                  for directory in ("chrome-headless-shell-" + system + "-" + arch,
                                    "chrome-" + system)
                  for executable in ("headless_shell", "chrome-headless-shell")
                  if os.path.isfile(os.path.join(bundle, directory, executable))]
    if len(candidates) != 1:
        raise RuntimeError("the pinned Chromium headless shell is unavailable")
    chrome = candidates[0]
    profile = tempfile.mkdtemp(prefix="noko-chromium-")
    descriptors = []
    try:
        cr, hw = os.pipe()
        descriptors.extend((cr, hw))
        hr, cw = os.pipe()
        descriptors.extend((hr, cw))
        child_read = fcntl.fcntl(cr, fcntl.F_DUPFD_CLOEXEC, 20)
        descriptors.append(child_read)
        child_write = fcntl.fcntl(cw, fcntl.F_DUPFD_CLOEXEC, 22)
        descriptors.append(child_write)
        args = [chrome, "--headless", "--no-startup-window", "--remote-debugging-pipe",
                "--site-per-process", "--disable-background-networking", "--disable-component-update",
                "--disable-domain-reliability", "--disable-sync", "--no-pings", "--dns-prefetch-disable",
                "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
                "--disable-features=ServiceWorker", "--user-data-dir=" + profile]
        pid = os.posix_spawn(chrome, args, os.environ,
                             file_actions=[(os.POSIX_SPAWN_OPEN, 0, "/dev/null", os.O_RDONLY, 0),
                                           (os.POSIX_SPAWN_DUP2, 2, 1),
                                           (os.POSIX_SPAWN_DUP2, child_read, 3),
                                           (os.POSIX_SPAWN_DUP2, child_write, 4)])
    except BaseException:
        for fd in descriptors:
            os.close(fd)
        shutil.rmtree(profile)
        raise
    for fd in (cr, cw, child_read, child_write):
        os.close(fd)
    serial = 0
    results = {}
    sessions = {}
    buffer = bytearray()
    root = None
    root_load = None
    event_count = 0
    unpaused_initial_page = False

    def dispatch(method, params=None, session=None):
        nonlocal serial
        serial += 1
        msg = {"id": serial, "method": method, "params": params or {}}
        if session is not None:
            msg["sessionId"] = session
        frame = memoryview(json.dumps(msg, separators=(",", ":")).encode() + b"\0")
        if len(frame) > MAX_FRAME:
            raise RuntimeError("CDP command too large")
        while frame:
            frame = frame[os.write(hw, frame):]
        return serial

    def call(method, params=None, session=None):
        ident = dispatch(method, params, session)
        while ident not in results:
            pump()
        result = results.pop(ident)
        if "error" in result:
            raise RuntimeError("CDP command failed: " + method)
        return result.get("result", {})

    def pump(until=None):
        nonlocal event_count, unpaused_initial_page
        if time.monotonic() >= deadline:
            raise TimeoutError("Chromium deadline expired")
        while (end := buffer.find(b"\0")) < 0:
            remaining = min(deadline, until if until is not None else deadline) - time.monotonic()
            if remaining <= 0:
                if until is not None and time.monotonic() < deadline:
                    return False
                raise TimeoutError("Chromium deadline expired")
            if not select.select([hr], [], [], remaining)[0]:
                if until is not None and time.monotonic() < deadline:
                    return False
                raise TimeoutError("Chromium deadline expired")
            chunk = os.read(hr, 65536)
            if not chunk:
                raise EOFError("Chromium pipe closed")
            buffer.extend(chunk)
            if len(buffer) > MAX_FRAME:
                raise RuntimeError("CDP frame too large")
        event = json.loads(buffer[:end])
        del buffer[:end + 1]
        event_count += 1
        if event_count > MAX_EVENTS:
            raise RuntimeError("CDP event limit exceeded")
        if "id" in event:
            if len(results) >= MAX_SESSIONS:
                raise RuntimeError("CDP reply limit exceeded")
            results[event["id"]] = event
            return True
        kind = event.get("method")
        data = event.get("params", {})
        session = event.get("sessionId")
        if kind == "Target.attachedToTarget":
            sid = data["sessionId"]
            info = data["targetInfo"]
            target_type = info["type"]
            if len(sessions) >= MAX_SESSIONS or sid in sessions:
                raise RuntimeError("CDP target limit exceeded")
            sessions[sid] = (info["targetId"], target_type)
            if target_type in ("page", "iframe") and not data["waitingForDebugger"]:
                if target_type != "page" or unpaused_initial_page or info.get("url") not in ("", "about:blank"):
                    raise RuntimeError("Chromium target started before attachment")
                unpaused_initial_page = True
            # Unsupported targets are held paused and cause the entire render to fail.
            if target_type not in ("tab", "page", "iframe"):
                raise RuntimeError("unsupported Chromium target")
            call("Target.setAutoAttach", AUTO, sid)
            if target_type != "tab":
                call("Fetch.enable", {"patterns": [{"urlPattern": "*", "requestStage": "Request"}]}, sid)
                call("Network.enable", session=sid)
                call("Network.setBypassServiceWorker", {"bypass": True}, sid)
                call("Network.setBlockedURLs", {"urls": ["ws://*", "wss://*"]}, sid)
                call("Network.emulateNetworkConditions", {"offline": True, "latency": 0,
                     "downloadThroughput": 0, "uploadThroughput": 0}, sid)
                call("Page.enable", session=sid)
                call("Page.setLifecycleEventsEnabled", {"enabled": True}, sid)
                call("Page.addScriptToEvaluateOnNewDocument", {"source": INIT}, sid)
            if data["waitingForDebugger"]:
                call("Runtime.runIfWaitingForDebugger", session=sid)
        elif kind == "Target.detachedFromTarget":
            sid = data.get("sessionId")
            owned = sessions.get(sid)
            if (not owned or owned[1] != "iframe" or sid == root or
                    (data.get("targetId") is not None and data["targetId"] != owned[0])):
                raise RuntimeError("Chromium target detached")
            del sessions[sid]
        elif root_load is not None and session == root and kind and kind.startswith("Page."):
            root_load.event(kind, data)
        elif kind == "Fetch.requestPaused":
            if session not in sessions:
                raise RuntimeError("unowned Chromium request")
            request = data["request"]
            rid = data["requestId"]
            target = sessions[session][0]
            resource = data.get("resourceType", "Other").lower()
            frame = data.get("frameId", "")
            if request["method"] not in ("GET", "HEAD") or resource in ("image", "media", "font"):
                call("Fetch.failRequest", {"requestId": rid, "errorReason": "BlockedByClient"}, session)
                return True
            if not frame:
                raise RuntimeError("request has no frame")
            main_navigation = (root_load is not None and session == root
                               and resource == "document" and frame == root_load.frame_id)
            if main_navigation:
                root_load.begin(cross_document=True)
            print(json.dumps({"url": request["url"], "method": request["method"],
                  "resource_type": resource, "main_navigation": main_navigation,
                  "target_id": target, "request_id": rid,
                  "redirected_request_id": data.get("redirectedRequestId"), "frame_id": frame}), flush=True)
            reply = json.loads(sys.stdin.buffer.readline(MAX_FRAME + 1))
            if reply.get("target_id") != target or reply.get("request_id") != rid:
                raise RuntimeError("mismatched mediator reply")
            if not reply.get("ok"):
                call("Fetch.failRequest", {"requestId": rid, "errorReason": "BlockedByClient"}, session)
            else:
                body = reply["body"]
                base64.b64decode(body, validate=True)
                headers = [{"name": name, "value": value} for name, value in reply["headers"] if name.lower() != "set-cookie"]
                call("Fetch.fulfillRequest", {"requestId": rid, "responseCode": reply["status"],
                     "responseHeaders": headers, "body": body}, session)
        return True

    try:
        call("Browser.getVersion")
        call("Target.setAutoAttach", AUTO)
        context = call("Target.createBrowserContext", {"disposeOnDetach": True})["browserContextId"]
        page = call("Target.createTarget", {"url": "about:blank", "browserContextId": context})["targetId"]
        while not (root := next((sid for sid, item in sessions.items() if item[0] == page and item[1] == "page"), None)):
            pump()
        root_load = RootLoad(call("Page.getFrameTree", session=root)["frameTree"]["frame"]["id"])
        navigation = call("Page.navigate", {"url": config["url"]}, root)
        loader = navigation.get("loaderId")
        if navigation.get("errorText") or navigation.get("frameId") != root_load.frame_id or not loader:
            raise RuntimeError("navigation failed")
        while root_load.pending or root_load.loader not in root_load.ready:
            pump()
        wait_until = min(deadline, time.monotonic() + config["wait_ms"] / 1000)
        while time.monotonic() < wait_until:
            if not pump(wait_until):
                break
        value = extract_committed(call, pump, root, root_load, config)
        if config.get("projection"):
            output = {"page": value}
        else:
            output = {"result": value["text"]}
        dispatch("Browser.close")
    finally:
        os.close(hw)
        os.close(hr)
        until = time.monotonic() + 2
        while True:
            got, status = os.waitpid(pid, os.WNOHANG)
            if got:
                break
            if time.monotonic() >= until:
                os.kill(pid, signal.SIGKILL)
                _, status = os.waitpid(pid, 0)
                break
            time.sleep(0.02)
        shutil.rmtree(profile)
    if not os.WIFEXITED(status) or os.WEXITSTATUS(status) != 0:
        raise RuntimeError("Chromium did not exit cleanly")
    frame = json.dumps(output, ensure_ascii=False, separators=(",", ":")).encode()
    if len(frame) + 1 > MAX_RESULT_FRAME:
        raise RuntimeError("document result exceeds the frame budget")
    sys.stdout.buffer.write(frame + b"\n")
    sys.stdout.buffer.flush()


if __name__ == "__main__":
    main()
