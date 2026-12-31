"""External YouTube fixture journeys against the public native adapter."""

import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import ssl
import subprocess
import tempfile
from threading import Thread
from urllib.parse import parse_qs, urlsplit


FIRST = "firstvideo1"
SECOND = "secondvid02"
OUTPUT = "privatevid1"
CHANNEL = "UCowner"
CHUNK = 8 * 1024 * 1024


def video(item, privacy="private"):
    return {
        "id": item,
        "snippet": {
            "title": "Synthetic clip",
            "channelId": CHANNEL,
            "publishedAt": "2025-04-02T00:00:00Z",
            "thumbnails": {"default": {"url": "https://example.invalid/thumb"}},
            "tags": ["synthetic"],
        },
        "status": {"privacyStatus": privacy},
        "contentDetails": {"duration": "PT1M2S"},
    }


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def end_headers(self):
        self.send_header("Connection", "close")
        self.close_connection = True
        super().end_headers()

    def log_message(self, *_):
        pass

    def reply(self, code, value=None, **headers):
        body = b"" if value is None else json.dumps(value).encode()
        self.send_response(code)
        for key, text in headers.items():
            self.send_header(key, text)
        if code == 204:
            assert not body
        else:
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def dispatch(self):
        if self.headers.get("Host") != "www.googleapis.com" or self.headers.get(
            "Authorization"
        ) != "Bearer synthetic-token":
            self.reply(403)
            return
        parsed = urlsplit(self.path)
        query = parse_qs(parsed.query)
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.server.requests.append((self.command, self.path, body, dict(self.headers)))
        if self.server.block_status:
            self.reply(self.server.block_status)
            return
        if self.command == "GET":
            if parsed.path == "/youtube/v3/channels":
                self.reply(200, {"items": [{"id": CHANNEL}]})
            elif parsed.path == "/youtube/v3/playlistItems":
                token = query.get("pageToken")
                item = SECOND if token else FIRST
                envelope = {"items": [{
                    "snippet": {"publishedAt": "2025-05-01T00:00:00Z"},
                    "contentDetails": {"videoId": item},
                }]}
                if not token or self.server.cycle:
                    envelope["nextPageToken"] = "p+/="
                self.reply(200, envelope)
            elif parsed.path == "/youtube/v3/videos":
                ids = query.get("id", [""])[0].split(",")
                self.reply(200, {"items": [video(name) for name in ids if name]})
            elif parsed.path in ("/youtube/v3/subscriptions", "/youtube/v3/captions"):
                self.reply(200, {"items": []})
            else:
                self.reply(404)
        elif parsed.path == "/upload/youtube/v3/videos" and self.command == "POST":
            if json.loads(body)["status"] != {"privacyStatus": "private"}:
                self.reply(400)
                return
            self.reply(200, Location=self.server.location)
        elif parsed.path == "/upload/youtube/v3/videos" and self.command == "PUT":
            if query != {"upload_id": ["synthetic-session"]}:
                self.reply(400)
                return
            if len(body) == CHUNK:
                end = CHUNK - (2 if self.server.bad_ack else 1)
                self.reply(308, Range=f"bytes=0-{end}")
            else:
                self.reply(201, video(OUTPUT))
        elif parsed.path == "/youtube/v3/videos" and self.command == "PUT":
            payload = json.loads(body)
            self.reply(200, video(payload["id"], payload["status"]["privacyStatus"]))
        elif parsed.path == "/youtube/v3/subscriptions" and self.command == "POST":
            target = json.loads(body)["snippet"]["resourceId"]["channelId"]
            self.reply(200, {"id": "sub123", "snippet": {
                "channelId": CHANNEL, "resourceId": {"channelId": target},
            }})
        elif parsed.path == "/youtube/v3/subscriptions" and self.command == "DELETE":
            self.reply(204)
        elif parsed.path == "/upload/youtube/v3/captions" and self.command == "POST":
            if b"Synthetic caption" not in body:
                self.reply(400)
                return
            self.reply(201, {"id": "caption1", "snippet": {
                "videoId": FIRST, "name": "English", "language": "en",
            }})
        else:
            self.reply(404)

    do_GET = do_POST = do_PUT = do_DELETE = dispatch


def exercise(driver, directory, ca, server):
    root = directory / "state"
    root.mkdir(mode=0o700)

    def private_file(name, value):
        path = root / name
        path.write_bytes(value)
        path.chmod(0o600)

    def call(op, *args, mode="standalone", cut="none", account=None):
        alias = account or ("yr" if op in READS else "yw")
        result = subprocess.run(
            [str(driver), mode, str(root), str(ca), str(server.server_port),
             cut, op, "--account", alias, "--grant", op, *args],
            check=True, capture_output=True, text=True, timeout=40,
        )
        lines = result.stdout.splitlines()
        return lines[0], [json.loads(line) for line in lines[1:] if line]

    def issue(op, operands, mode="standalone"):
        state, report = call(op, *operands, "--plan", mode=mode)
        assert state == "0 Complete", (op, state, report)
        approval = report[1]
        assert approval["expires"] - approval["issued"] == 300
        return ["--apply", approval["intent"], "--confirm", approval["confirm"],
                "--confirm-account", CHANNEL]

    for op, options in READS.items():
        before = len(server.requests)
        state, result = call(op, *options)
        assert state == "0 Complete" and "items" in result[0], (op, state)
        assert len(server.requests) == before + 1
    before = len(server.requests)
    assert call("videos", "--part", "snippet", "--access_token", "fake")[0] == "2 Invalid"
    assert call("videos", "--part", "snippet", "--id", "not-an-id")[0] == "2 Invalid"
    assert len(server.requests) == before

    private_file("collect.json", json.dumps({
        "options": {"likedAfter": "2025-01-01T00:00:00Z"}, "context": {"marker": "fixture"},
    }).encode())
    collect = ["--input", "collect.json", "--read-grant", "collect.json"]
    state, result = call("collect", *collect, account="yr")
    assert state == "0 Complete", state
    report = result[0]
    assert report["requests"] == 3 and report["failures"] == []
    assert report["context"] == {"marker": "fixture"}
    assert [item["id"] for item in report["videos"]] == [FIRST, SECOND]
    assert all(item["sources"] == ["liked"] and item["durationSeconds"] == 62 for item in report["videos"])
    assert [url for _, url, _, _ in server.requests[-3:]] == [
        "/youtube/v3/playlistItems?part=snippet%2CcontentDetails&playlistId=LL&maxResults=50",
        "/youtube/v3/playlistItems?part=snippet%2CcontentDetails&playlistId=LL&maxResults=50&pageToken=p%2B%2F%3D",
        f"/youtube/v3/videos?part=snippet%2CcontentDetails%2CliveStreamingDetails&id={FIRST}%2C{SECOND}",
    ]
    server.cycle = True
    assert call("collect", *collect, account="yr")[0] != "0 Complete"
    server.cycle = False
    for failure in (401, 403, 429):
        server.block_status = failure
        before = len(server.requests)
        assert call("collect", *collect, account="yr")[0] != "0 Complete"
        assert len(server.requests) == before + 1
    server.block_status = 0

    base = ["--scope", "force-ssl", "--expected-channel", CHANNEL,
            "--reader-account", "yr", "--reader-grant", "channels"]
    video_owner = [*base, "--related-grant", "videos@yr", "--video-id", FIRST]
    private_file("captions.vtt", b"WEBVTT\n\n00:00.000 --> 00:01.000\nSynthetic caption\n")
    caption = [*video_owner, "--name", "English", "--language", "en", "--media-type",
               "text/vtt", "--input", "captions.vtt", "--read-grant", "captions.vtt"]
    for op, operands in (("insert", [*base, "--channel-id", "UCtarget"]),
                         ("delete", [*base, "--subscription-id", "sub123"]),
                         ("caption-upload", caption)):
        approval = issue(op, operands)
        count = len([req for req in server.requests if req[0] != "GET"])
        assert call(op, *operands, *approval, cut="expired")[0] != "0 Complete"
        assert call(op, *operands, *approval, account="yr")[0] != "0 Complete"
        assert len([req for req in server.requests if req[0] != "GET"]) == count
        assert call(op, *operands, *approval)[0] == "0 Complete"
        assert call(op, *operands, *approval)[0] != "0 Complete"
        assert len([req for req in server.requests if req[0] != "GET"]) == count + 1

    private_file("movie.mp4", b"x" * CHUNK + b"tail")
    upload = [*base, "--input", "movie.mp4", "--read-grant", "movie.mp4", "--media-type",
              "video/mp4", "--title", "Synthetic clip"]
    for correlation, cut, expected in (
        ("clip1", "none", "0 Complete"), ("clip2", "lose-tail", "1 Unknown"),
        ("clip3", "none", "1 Unknown"), ("clip4", "none", "1 Unknown"),
    ):
        args = [*upload, "--correlation", correlation]
        approval = issue("video-upload", args)
        server.bad_ack = correlation == "clip3"
        server.location = ("https://www.googleapis.com:443/upload/youtube/v3/videos"
                           "?upload_id=synthetic-session" if correlation == "clip4" else LOCATION)
        before = len(server.requests)
        state, _ = call("video-upload", *args, *approval, cut=cut)
        assert state == expected, (correlation, state)
        writes = [req for req in server.requests[before:] if req[0] != "GET"]
        kinds = ["POST", "PUT", "PUT"] if correlation in ("clip1", "clip2") else (
            ["POST", "PUT"] if correlation == "clip3" else ["POST"]
        )
        assert [req[0] for req in writes] == kinds
        if len(writes) == 3:
            assert writes[1][2] == b"x" * CHUNK and writes[2][2] == b"tail"
            assert writes[1][3]["Content-Range"] == f"bytes 0-{CHUNK-1}/{CHUNK+4}"
            assert writes[2][3]["Content-Range"] == f"bytes {CHUNK}-{CHUNK+3}/{CHUNK+4}"
        after = len(server.requests)
        status, receipt = call("video-upload", "--scope", "force-ssl", "--status", approval[1])
        assert status == expected, (correlation, status, receipt)
        if correlation == "clip2":
            assert receipt[0]["acknowledged"] == CHUNK and receipt[0]["confirmed"] == 2
        assert call("video-upload", *args, *approval)[0] != "0 Complete"
        assert len(server.requests) == after
    server.bad_ack = False
    server.location = LOCATION

    cleanup_bytes = b"noko fixture: pinned cleanup"
    private_file("cleanup.mp4", cleanup_bytes)
    cleanup = [*base, "--input", "cleanup.mp4", "--read-grant", "cleanup.mp4",
               "--media-type", "video/mp4", "--title", "Synthetic clip",
               "--correlation", "cleanup"]
    before = len(server.requests)
    assert call("video-upload", *cleanup, "--plan", cut="close-before-refusal") == (
        "2 Denied", [],
    )
    assert len(server.requests) == before

    approval = issue("video-upload", cleanup)
    before = len(server.requests)
    state, receipt = call("video-upload", *cleanup, *approval, cut="close-after-receipt")
    assert state == "1 Complete", (state, receipt)
    assert receipt[0]["durable"] is True and receipt[0]["confirmed"] == 2
    assert receipt[0]["acknowledged"] == len(cleanup_bytes)
    assert receipt[1] == {"resourceId": OUTPUT}
    writes = [req for req in server.requests[before:] if req[0] != "GET"]
    assert [req[0] for req in writes] == ["POST", "PUT"]
    assert writes[1][2] == cleanup_bytes
    after = len(server.requests)
    assert call("video-upload", "--scope", "force-ssl", "--status", approval[1]) == (
        "0 Complete", receipt,
    )
    assert len(server.requests) == after

    privacy = [*video_owner, "--privacy", "public"]
    approval = issue("video-privacy", privacy, mode="saved-preview")
    args = [*privacy, *approval, "--confirm-status", "public"]
    before = len(server.requests)
    fresh, _ = call("video-privacy", *args, mode="saved-bind")
    assert fresh.startswith("0 ") and len(server.requests) == before
    assert call("video-privacy", *args)[0] != "0 Complete"
    assert call("video-privacy", *args, mode="saved-run")[0] == "0 Complete"
    assert server.requests[-1][0] == "PUT"
    after = len(server.requests)
    resumed, _ = call("video-privacy", *args, mode="saved-resume")
    assert resumed == fresh and len(server.requests) == after
    assert call("video-privacy", *args, mode="saved-run")[0] != "0 Complete"
    assert len(server.requests) == after


READS = {
    "subscriptions": ["--part", "snippet", "--mine", "true"],
    "videos": ["--part", "snippet", "--id", FIRST],
    "channels": ["--part", "id", "--mine", "true"],
    "playlist-items": ["--part", "snippet", "--playlistId", "LL"],
    "captions": ["--part", "snippet", "--videoId", FIRST],
}
LOCATION = "https://www.googleapis.com/upload/youtube/v3/videos?upload_id=synthetic-session"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("driver", type=Path)
    args = parser.parse_args()
    driver = args.driver.resolve()
    subprocess.run([str(driver), "discovery"], check=True, timeout=10)
    with tempfile.TemporaryDirectory(prefix="noko-youtube-fixture-") as name:
        directory = Path(name).resolve()
        ca, key = directory / "ca.pem", directory / "key.pem"
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-subj", "/CN=www.googleapis.com", "-addext", "subjectAltName=DNS:www.googleapis.com",
             "-keyout", str(key), "-out", str(ca)],
            check=True, capture_output=True, timeout=20,
        )
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(ca, key)
        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            server.socket = context.wrap_socket(server.socket, server_side=True)
            server.requests = []
            server.cycle, server.bad_ack = False, False
            server.block_status, server.location = 0, LOCATION
            worker = Thread(target=server.serve_forever)
            worker.start()
            try:
                exercise(driver, directory, ca, server)
            finally:
                server.shutdown()
                worker.join()
    print("YouTube native fixture journeys passed")


if __name__ == "__main__":
    main()
