"""Reading one HTTP reply of an owned loopback host: bounded, to the end, with
the exact status line of webhost. Shared by the loopback harnesses. Importing
this module starts nothing.
"""
import re
import time


def _check(condition, what):
    if not condition:
        raise AssertionError(what)


# The reason phrases of webhost's status lines; any other status reads
# Internal Server Error.
REASONS = {200: "OK", 201: "Created", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
           404: "Not Found", 405: "Method Not Allowed", 408: "Request Timeout", 409: "Conflict", 410: "Gone",
           413: "Payload Too Large", 415: "Unsupported Media Type", 422: "Unprocessable Entity",
           429: "Too Many Requests", 431: "Request Header Fields Too Large", 500: "Internal Server Error",
           503: "Service Unavailable"}
# No host reply of these harnesses comes near either bound.
REPLY_BYTES = 16 * 1024 * 1024
REPLY_SECONDS = 120.0


def read_all(sock, limit=REPLY_BYTES, seconds=REPLY_SECONDS, clock=time.monotonic):
    """Everything the peer sends before it closes: at most `limit` bytes before
    one deadline. The socket's own timeout still bounds each read."""
    data, deadline, per_read = bytearray(), clock() + seconds, sock.gettimeout()
    while True:
        left = deadline - clock()
        _check(left > 0, "reply deadline")
        sock.settimeout(left if per_read is None else min(per_read, left))
        chunk = sock.recv(min(65536, limit + 1 - len(data)))
        if not chunk:
            return bytes(data)
        data += chunk
        _check(len(data) <= limit, "reply too long")


def parse(data):
    head, separator, body = data.partition(b"\r\n\r\n")
    _check(separator, "incomplete response")
    lines = head.decode("ascii").split("\r\n")
    status = re.fullmatch(r"HTTP/1\.1 ([0-9]{3}) ([A-Za-z ]+)", lines[0])
    _check(status and REASONS.get(int(status[1]), REASONS[500]) == status[2], "status line")
    return int(status[1]), lines[1:], body
