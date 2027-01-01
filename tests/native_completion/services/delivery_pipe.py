"""Single-use endpoints for an offline private return pipe."""

from collections.abc import Callable
import errno
import fcntl
import math
import os
import stat
from subprocess import Popen
import time
from types import TracebackType
from typing import Literal, Self


Edge = Literal[1, 2]
_DELIVERY_SLOT = 61
_EXPORT_SLOT = 60
_RESERVED_SLOTS = (_DELIVERY_SLOT, _EXPORT_SLOT)


def _slot(edge: Edge) -> int:
    if type(edge) is not int or edge not in (1, 2):
        raise ValueError("Invalid private return edge.")
    return _DELIVERY_SLOT if edge == 1 else _EXPORT_SLOT


def _frame_cap(edge: Edge) -> int:
    # Maximum complete frames, including the delivery_return header.
    return 4808 if edge == 1 else 5869


def _validate_frame(edge: Edge, frame: bytes) -> None:
    if type(frame) is not bytes or len(frame) > _frame_cap(edge):
        raise ValueError("Private delivery return refused.")
    # Prepare and adopt need no codec or launcher imports.
    from delivery_return import decode_delivery, decode_export

    decode = decode_delivery if edge == 1 else decode_export
    decode(frame)


def _stop_at(deadline: float) -> float:
    local = time.monotonic() + 1.0
    if not math.isfinite(deadline):
        raise ValueError("A finite private return deadline is required.")
    return min(deadline, local)


def _check_budget(stop_at: float, cancelled: Callable[[], bool]) -> None:
    if cancelled():
        raise RuntimeError("Private return cancelled.")
    if time.monotonic() >= stop_at:
        raise TimeoutError("Private return deadline expired.")


class Pipe:
    """Unique parent owner. The caller alone spawns and waits for the child."""

    __slots__ = ("_edge", "_reader", "_writer", "_transfer", "_child", "_failed")

    def __init__(self, edge: Edge) -> None:
        self._edge = edge
        self._reader: int | None = None
        self._writer: int | None = None
        self._transfer: int | None = None
        self._child: Popen[bytes] | None = None
        self._failed = False

    def __reduce_ex__(self, protocol: int) -> None:
        # Both copy operations and serialization use this protocol.
        raise TypeError("A private return pipe cannot be copied or serialized.")

    def __enter__(self) -> Self:
        if self._failed or (self._transfer is None and self._child is None):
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
        if transfer is None or self._failed:
            raise RuntimeError("Private return pipe is closed.")
        return (transfer,)

    def spawned(self, child: Popen[bytes]) -> None:
        """Bind the actual spawn and consume the parent's transfer handle."""
        transfer = self._transfer
        self._transfer = None
        try:
            try:
                if transfer is None or self._failed or type(child) is not Popen:
                    raise RuntimeError("Invalid private return spawn.")
                self._child = child
            finally:
                if transfer is not None:
                    os.close(transfer)
        except BaseException:
            self._child = None
            self._failed = True
            raise

    def receive(
        self, child: Popen[bytes], *, deadline: float, cancelled: Callable[[], bool]
    ) -> bytes:
        """Consume one complete frame after the caller has reaped this child."""
        reader = self._reader
        registered = self._child
        self._child = None
        if (
            reader is None
            or registered is None
            or child is not registered
            or type(status := registered.returncode) is not int
            or status != 0
        ):
            # Veto this return without reading. The owner still owes cleanup.
            self._failed = True
            raise RuntimeError("Invalid private return receive.")

        self._reader = None
        try:
            stop_at = _stop_at(deadline)
            cap = _frame_cap(self._edge)
            data = bytearray()
            _check_budget(stop_at, cancelled)
            while True:
                # At the exact cap this still asks for one byte, so an empty
                # result is real EOF rather than a zero-length request.
                chunk = os.read(reader, cap + 1 - len(data))
                _check_budget(stop_at, cancelled)
                if not chunk:
                    break
                data.extend(chunk)
                if len(data) > cap:
                    raise ValueError("Private delivery return refused.")
                _check_budget(stop_at, cancelled)
            frame = bytes(data)
            _check_budget(stop_at, cancelled)
            _validate_frame(self._edge, frame)
            _check_budget(stop_at, cancelled)
        finally:
            os.close(reader)
        _check_budget(stop_at, cancelled)
        return frame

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
        self._child = None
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
    target = _slot(edge)

    # setupProbe: only EBADF on this edge's designated slot means free.
    try:
        fcntl.fcntl(target, fcntl.F_GETFD)
    except OSError as error:
        if error.errno != errno.EBADF:
            raise
    else:
        raise RuntimeError("Private return slot is occupied.")

    pipe = Pipe(edge)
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


class Writer:
    """Unique child owner of an adopted, close-on-exec return handle."""

    __slots__ = ("_edge", "_fd")

    def __init__(self, edge: Edge) -> None:
        self._edge = edge
        self._fd: int | None = None

    def __reduce_ex__(self, protocol: int) -> None:
        raise TypeError("A private return writer cannot be copied or serialized.")

    def __enter__(self) -> Self:
        if self._fd is None:
            raise RuntimeError("Private return writer is closed.")
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        traceback: TracebackType | None,
    ) -> None:
        self.close()

    def send(
        self, frame: bytes, *, deadline: float, cancelled: Callable[[], bool]
    ) -> None:
        """Consume the writer with one nonblocking write of a validated frame."""
        fd = self._fd
        self._fd = None
        if fd is None:
            raise RuntimeError("Private return writer is closed.")
        try:
            stop_at = _stop_at(deadline)
            _check_budget(stop_at, cancelled)
            _validate_frame(self._edge, frame)
            _check_budget(stop_at, cancelled)
            written = os.write(fd, frame)
            _check_budget(stop_at, cancelled)
            if written != len(frame):
                raise RuntimeError("Incomplete private return write.")
        finally:
            os.close(fd)
        _check_budget(stop_at, cancelled)

    def close(self) -> None:
        fd = self._fd
        self._fd = None
        if fd is not None:
            os.close(fd)


def adopt(edge: Edge) -> Writer | None:
    """Claim the inherited writer under exclusive child-entry descriptor custody."""
    target = _slot(edge)
    owner = Writer(edge)
    try:
        fd_flags = fcntl.fcntl(target, fcntl.F_GETFD)
    except OSError as error:
        if error.errno != errno.EBADF:
            raise
        return None

    if fd_flags & fcntl.FD_CLOEXEC:
        # A previously adopted writer has this flag and keeps its ownership.
        raise RuntimeError("Private return writer must be inherited.")

    owner._fd = target
    try:
        if not stat.S_ISFIFO(os.fstat(target).st_mode):
            raise RuntimeError("Private return writer must be a FIFO.")
        flags = fcntl.fcntl(target, fcntl.F_GETFL)
        if flags & os.O_ACCMODE != os.O_WRONLY or not flags & os.O_NONBLOCK:
            raise RuntimeError("Private return writer must be write-only and nonblocking.")
        fcntl.fcntl(target, fcntl.F_SETFD, fd_flags | fcntl.FD_CLOEXEC)
        if not fcntl.fcntl(target, fcntl.F_GETFD) & fcntl.FD_CLOEXEC:
            raise RuntimeError("Private return writer must be close-on-exec.")
        return owner
    except BaseException:
        owner.close()
        raise
