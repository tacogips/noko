"""Parent custody for an offline private return pipe."""

import errno
import fcntl
import os
from types import TracebackType
from typing import Literal, Self


Edge = Literal[1, 2]
_DELIVERY_SLOT = 61
_EXPORT_SLOT = 60
_RESERVED_SLOTS = (_DELIVERY_SLOT, _EXPORT_SLOT)


class Pipe:
    """Unique owner returned by prepare. Close explicitly or use checked exit."""

    __slots__ = ("_reader", "_writer", "_transfer")

    def __init__(self) -> None:
        self._reader: int | None = None
        self._writer: int | None = None
        self._transfer: int | None = None

    def __reduce_ex__(self, protocol: int) -> None:
        # Both copy operations and serialization use this protocol.
        raise TypeError("A private return pipe cannot be copied or serialized.")

    def __enter__(self) -> Self:
        if self._transfer is None:
            raise RuntimeError("Private return pipe is closed.")
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        traceback: TracebackType | None,
    ) -> None:
        self.close()

    def pass_fds(self) -> tuple[int]:
        """Borrow the singleton pass set for the intended spawn while owned."""
        transfer = self._transfer
        if transfer is None:
            raise RuntimeError("Private return pipe is closed.")
        return (transfer,)

    def _drop_writer(self) -> None:
        writer = self._writer
        self._writer = None
        if writer is not None:
            os.close(writer)

    def close(self) -> None:
        # Invalidate the pass set before any close. An error may mean the
        # number has already been recycled, so each owned number is tried once.
        transfer = self._transfer
        self._transfer = None
        try:
            self._drop_writer()
        finally:
            try:
                if transfer is not None:
                    os.close(transfer)
            finally:
                reader = self._reader
                self._reader = None
                if reader is not None:
                    os.close(reader)


def prepare(edge: Edge) -> Pipe:
    """Acquire R and T with exclusive descriptor custody in the spawning thread.

    The enclosing owner must latch asynchronous cancellation across acquisition
    and close bookkeeping so returned handles can be registered and released.
    """
    if type(edge) is not int or edge not in (1, 2):
        raise ValueError("Invalid private return edge.")
    target = _DELIVERY_SLOT if edge == 1 else _EXPORT_SLOT

    # setupProbe: only EBADF on this edge's designated slot means free.
    try:
        fcntl.fcntl(target, fcntl.F_GETFD)
    except OSError as error:
        if error.errno != errno.EBADF:
            raise
    else:
        raise RuntimeError("Private return slot is occupied.")

    pipe = Pipe()
    try:
        # allocate: os.pipe supplies non-inheritable ends. Own both before
        # checking their numbers or performing another syscall.
        pipe._reader, pipe._writer = os.pipe()
        reader, writer = pipe._reader, pipe._writer
        if reader in _RESERVED_SLOTS or writer in _RESERVED_SLOTS:
            raise RuntimeError("Private return pipe landed on a reserved slot.")

        # configure: finish all checks on R before beginning on W.
        for fd in (reader, writer):
            os.set_blocking(fd, False)
            if os.get_blocking(fd):
                raise RuntimeError("Private return pipe must be nonblocking.")
            if not fcntl.fcntl(fd, fcntl.F_GETFD) & fcntl.FD_CLOEXEC:
                raise RuntimeError("Private return pipe must be close-on-exec.")

        # lift: register even an unexpected number. The atomic duplicate
        # inherits W's file status flags and sets CLOEXEC on the new handle.
        pipe._transfer = fcntl.fcntl(writer, fcntl.F_DUPFD_CLOEXEC, target)
        if pipe._transfer != target:
            raise RuntimeError("Private return writer missed its reserved slot.")

        # dropW: publish only after a checked close of the original writer.
        pipe._drop_writer()
        return pipe
    except BaseException:
        pipe.close()
        raise
