"""Which socket errors of a loopback fixture only say that the other side left."""

from __future__ import annotations

import errno
import ssl

def lost_peer(error: BaseException) -> bool:
    """A deadline or a disconnect. Anything else is the fixture's own failure.

    macOS can answer a send to a closing socket with EPROTOTYPE.
    """
    if isinstance(error, (TimeoutError, ConnectionError, ssl.SSLEOFError, ssl.SSLZeroReturnError)):
        return True
    return isinstance(error, OSError) and error.errno == errno.EPROTOTYPE
