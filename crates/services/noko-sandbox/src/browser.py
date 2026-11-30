"""Offline-only bridge; the host must provide sandboxed interactive stdio."""
import asyncio
import base64
import json
import sys

from playwright.async_api import async_playwright


async def main():
    config = json.loads(await asyncio.to_thread(sys.stdin.readline))
    lock = asyncio.Lock()
    async with async_playwright() as playwright:
        browser = await playwright.chromium.launch(
            headless=True, chromium_sandbox=True,
            args=["--disable-background-networking", "--disable-component-update",
                  "--disable-domain-reliability", "--disable-sync", "--no-pings",
                  "--dns-prefetch-disable",
                  "--force-webrtc-ip-handling-policy=disable_non_proxied_udp"],
        )
        context = await browser.new_context(offline=True, service_workers="block", accept_downloads=False)
        await context.add_init_script("""
            window.RTCPeerConnection = undefined;
            window.webkitRTCPeerConnection = undefined;
            window.WebTransport = undefined;
        """)
        await context.route_web_socket("**/*", lambda socket: socket.close())

        async def route_request(route):
            request = route.request
            if request.method not in ("GET", "HEAD") or request.resource_type in ("image", "media", "font"):
                await route.abort()
                return
            try:
                async with lock:
                    print(json.dumps({"url": request.url, "method": request.method,
                                      "resource_type": request.resource_type,
                                      "main_navigation": request.is_navigation_request() and request.frame == page.main_frame}), flush=True)
                    line = await asyncio.to_thread(sys.stdin.readline)
                    reply = json.loads(line)
                if not reply.get("ok"):
                    await route.abort()
                    return
                headers = {key: value for key, value in reply.get("headers", {}).items()
                           if key.lower() != "set-cookie"}
                await route.fulfill(status=reply["status"], headers=headers,
                                    body=base64.b64decode(reply["body"], validate=True))
            except Exception:
                await route.abort()

        await context.route("**/*", route_request)
        page = await context.new_page()
        await page.goto(config["url"], wait_until="domcontentloaded", timeout=config["timeout_ms"])
        await page.wait_for_timeout(config["wait_ms"])
        text = await page.locator("body").inner_text(timeout=config["timeout_ms"])
        await browser.close()
    print(json.dumps({"result": text[:config["max_text_chars"]]}), flush=True)


asyncio.run(main())
