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
MAX_EVENTS = 4096
MAX_SESSIONS = 100
INIT = """(() => {
for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport', 'WebSocket']) {
  Object.defineProperty(globalThis, name, {value: undefined, writable: false, configurable: false});
}
})()"""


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
    root_frame = None
    ready_loaders = set()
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
            raise RuntimeError("Chromium target detached")
        elif kind == "Page.lifecycleEvent" and session == root and root is not None:
            if data["name"] == "DOMContentLoaded" and data["frameId"] == root_frame:
                ready_loaders.add(data["loaderId"])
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
            print(json.dumps({"url": request["url"], "method": request["method"],
                  "resource_type": resource, "main_navigation": session == root and resource == "document" and frame == root_frame,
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
        root_frame = call("Page.getFrameTree", session=root)["frameTree"]["frame"]["id"]
        navigation = call("Page.navigate", {"url": config["url"]}, root)
        loader = navigation.get("loaderId")
        if navigation.get("errorText") or navigation.get("frameId") != root_frame or not loader:
            raise RuntimeError("navigation failed")
        while loader not in ready_loaders:
            pump()
        wait_until = min(deadline, time.monotonic() + config["wait_ms"] / 1000)
        while time.monotonic() < wait_until:
            if not pump(wait_until):
                break
        world = call("Page.createIsolatedWorld", {"frameId": root_frame, "worldName": "noko-reader"}, root)["executionContextId"]
        result = call("Runtime.evaluate", {"expression": "document.body ? document.body.innerText : ''",
                      "contextId": world, "returnByValue": True}, root)
        if "exceptionDetails" in result or not isinstance(result["result"].get("value"), str):
            raise RuntimeError("document extraction failed")
        text = result["result"]["value"][:config["max_text_chars"]]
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
    print(json.dumps({"result": text}), flush=True)


main()
