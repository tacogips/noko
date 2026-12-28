"""Scripted TLS server on 127.0.0.1 for the connector base cases.

It records every plaintext request, every accepted connection and their times,
and is the authority for what was sent. A script is a list of actions, one per
request (the last one repeats), or a function of the recorded request.
"""
import socket
import ssl
import threading
import time


def reply(status=200, body=b"", headers=(), **extra):
    return {"status": status, "body": body, "headers": list(headers), **extra}


class Server:
    def __init__(self, cert, key, script=None, silent_handshake=False, arrived=None):
        self.script = script if script is not None else [reply()]
        self.silent_handshake = silent_handshake
        self.arrived = arrived  # file to create once the client is where the case wants it
        self.requests = []
        self.connections = 0
        self.lock = threading.Lock()
        self.stop = threading.Event()
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(str(cert), str(key))
        self.context.set_alpn_protocols(["http/1.1"])
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(64)
        self.listener.settimeout(0.1)
        self.port = self.listener.getsockname()[1]
        self.threads = []
        self.acceptor = threading.Thread(target=self._accept, daemon=True)
        self.acceptor.start()

    def close(self):
        self.stop.set()
        self.acceptor.join(10)
        self.listener.close()
        for thread in self.threads:
            thread.join(10)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def _announce(self):
        if self.arrived is not None:
            self.arrived.touch()

    def _accept(self):
        while not self.stop.is_set():
            try:
                raw, _ = self.listener.accept()
            except (TimeoutError, socket.timeout):
                continue
            except OSError:
                return
            with self.lock:
                self.connections += 1
            thread = threading.Thread(target=self._serve, args=(raw,), daemon=True)
            self.threads.append(thread)
            thread.start()

    def _serve(self, raw):
        try:
            raw.settimeout(20)
            if self.silent_handshake:
                self._announce()
                self.stop.wait(15)
                return
            with self.context.wrap_socket(raw, server_side=True) as conn:
                request = self._read(conn)
                if request is not None:
                    self._answer(conn, request)
        except (OSError, ssl.SSLError, ValueError):
            pass
        finally:
            raw.close()

    def _read(self, conn):
        # One growing buffer each for the head and the body: a request in many
        # fragments is copied a bounded number of times, and the body is frozen
        # once. A request cut short is None: never logged and never answered.
        data = bytearray()
        at = -1
        while at < 0:
            got = conn.recv(65536)
            if not got:
                return None
            searched = max(len(data) - 3, 0)
            data += got
            at = data.find(b"\r\n\r\n", searched)
        lines = data[:at].decode("latin-1").split("\r\n")
        method, path, _ = lines[0].split(" ", 2)
        headers = [tuple(part.strip() for part in line.split(":", 1)) for line in lines[1:]]
        length = max(0, next((int(v) for k, v in headers if k.lower() == "content-length"), 0))
        body = bytearray()
        body += memoryview(data)[at + 4 : at + 4 + length]
        while len(body) < length:
            got = conn.recv(65536)
            if not got:
                return None
            body += memoryview(got)[: length - len(body)]
        return {"method": method, "path": path, "headers": headers, "body": bytes(body), "time": time.monotonic()}

    def _answer(self, conn, request):
        with self.lock:
            index = len(self.requests)
            self.requests.append(request)
        self._announce()
        action = self.script(request) if callable(self.script) else self.script[min(index, len(self.script) - 1)]
        if action.get("delay"):
            self.stop.wait(action["delay"])
        if action.get("silent"):
            self.stop.wait(15)
            return
        if action.get("close"):
            return
        status, body = action["status"], action["body"]
        lines = [f"HTTP/1.1 {status} Reply"] + [f"{k}: {v}" for k, v in action["headers"]]
        chunked = action.get("chunked", False)
        # RFC 9110, 8.6: 1xx and 204 have neither framing field, and the client refuses one that does.
        if status >= 200 and status != 204 and not action.get("unframed"):
            lines.append("Transfer-Encoding: chunked" if chunked else f"Content-Length: {len(body)}")
        lines.append("Connection: close")
        conn.sendall(("\r\n".join(lines) + "\r\n\r\n").encode("latin-1"))
        if "cut_after" in action:
            conn.sendall(body[: action["cut_after"]])
            return
        if action.get("trickle"):
            for byte in body:
                if self.stop.wait(action["trickle"]):
                    return
                conn.sendall(bytes([byte]))
        elif chunked:
            for at in range(0, len(body), 4096):
                piece = body[at : at + 4096]
                conn.sendall(f"{len(piece):x}\r\n".encode() + piece + b"\r\n")
            conn.sendall(b"0\r\n\r\n")
        else:
            # A socket timeout covers the entire sendall call. Bound each
            # write so an active large download can finish under its own deadline.
            payload = memoryview(body)
            write_size = 64 * 1024
            for at in range(0, len(payload), write_size):
                conn.sendall(payload[at : at + write_size])
        try:
            conn.unwrap()
        except (OSError, ssl.SSLError, ValueError):
            pass

    def header_values(self, name):
        return [[v for k, v in r["headers"] if k.lower() == name.lower()] for r in self.requests]
