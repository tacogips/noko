"""Fixed sandboxed listener for the Threads provider fixture."""

import errno
from pathlib import Path
import socket
import ssl
import sys
from threading import Thread
import time

# The launcher validates this source and its siblings before starting Python -IB.
sys.path.insert(0, str(Path(__file__).resolve(strict=True).parent))
from peer import CASES, CERTIFICATES, DONE_LIMIT, Peer
from confinement import (
    LIMIT, Pipes, isolated_python, listener_ends, owned_directory, port_number,
    read_exact, require, write_exact,
)
sys.path.pop(0)


def listening_port(sock: socket.socket) -> int:
    host, port = sock.getsockname()
    require(sock.family == socket.AF_INET and sock.type == socket.SOCK_STREAM and
            host == "127.0.0.1", "unexpected fixture listening socket")
    port_number(port)
    try:
        accepting = sock.getsockopt(socket.SOL_SOCKET, socket.SO_ACCEPTCONN)
    except OSError as error:
        if error.errno != errno.ENOPROTOOPT:
            raise
    else:
        require(accepting == 1, "unexpected fixture listening socket")
        return port

    # Darwin can reject SO_ACCEPTCONN. Before publishing readiness, an idle
    # listener must report would-block from accept; any connection is unexpected.
    timeout = sock.gettimeout()
    try:
        sock.setblocking(False)
        try:
            conn, _ = sock.accept()
        except OSError as error:
            if error.errno not in (errno.EAGAIN, errno.EWOULDBLOCK):
                raise
        else:
            conn.close()
            raise RuntimeError("unexpected connection before fixture readiness")
    finally:
        sock.settimeout(timeout)
    return port


def listen(root: Path, ends: tuple[tuple[int, int], ...]) -> None:
    pipes = Pipes()
    pipes.open.update(fd for pair in ends for fd in pair)
    try:
        tls = {}
        for label, _ in CERTIFICATES:
            chain = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            chain.load_cert_chain(root / "certificates" / (label + ".pem"),
                                  root / "certificates" / (label + ".key"))
            tls[label] = chain
        peer = Peer({"default": tls["peer"], "bad-name": tls["wrong-name"]})
        worker = None
        try:
            port = listening_port(peer.socket)
            worker = Thread(target=peer.serve_forever, kwargs={"poll_interval": 0.05})
            worker.start()
            for index, (case, (ready, done)) in enumerate(zip(CASES, ends)):
                peer.begin(case)
                message = b"R" if index else b"R" + port.to_bytes(2, "big")
                write_exact(ready, message, time.monotonic() + LIMIT)
                pipes.close(ready)
                require(read_exact(done, 1, time.monotonic() + DONE_LIMIT) == b"D",
                        "wrong fixture completion tag")
                pipes.close(done)
                peer.drain()
                peer.finish(case)
        finally:
            try:
                if worker is not None and worker.ident is not None:
                    try:
                        peer.drain()
                    finally:
                        peer.shutdown()
                        worker.join()
            finally:
                peer.server_close()
        require(not peer.failed, "unexpected request after last provider case")
    finally:
        pipes.close_all()


def main():
    isolated_python()
    scratch = owned_directory(Path.cwd())
    require(scratch.name == "listener", "invalid fixture listener layout")
    listen(owned_directory(scratch.parent), listener_ends(sys.argv[1:], len(CASES)))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        # The launcher records the failing role and row. Never forward wire data.
        sys.exit(1)
