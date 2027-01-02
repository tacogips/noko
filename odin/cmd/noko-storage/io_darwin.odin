#+build darwin
package main

// Descriptor I/O for the storage worker. Every wait is bounded by a deadline. The worker
// reads whole frames by their declared length and never reads past them, except the single
// probe byte after the request frame that proves the stream ended.

import "core:c"
import "core:time"
import objectfs "../../../vendor/soko/odin/objectfs"
import storage "../../storage"

// Inherited descriptors. The launcher passes exactly these and nothing else.
IN_FD :: c.int(0)
OUT_FD :: c.int(1)
ERR_FD :: c.int(2)
DIR_FD :: c.int(3)
GRANT_FD :: c.int(4)

HANDSHAKE :: 10 * time.Second
FAIL_WRITE :: 2 * time.Second
GRANT_LIFETIME_MAX :: 10 * time.Minute
SLEEP_STEP :: 2 * time.Millisecond

F_GETFL :: c.int(3)
F_SETFL :: c.int(4)
EAGAIN :: c.int(35)

Deadline :: struct {
	start:  time.Tick,
	budget: time.Duration,
}

IO :: enum u8 {
	Ok,
	Eof,
	Timeout,
	Failed,
}

deadline_after :: proc(budget: time.Duration) -> Deadline {
	return Deadline{start = time.tick_now(), budget = budget}
}

deadline_expired :: proc(d: Deadline) -> bool {
	return time.tick_since(d.start) >= d.budget
}

set_nonblocking :: proc(fd: c.int) -> bool {
	flags := objectfs.sys_fcntl(fd, F_GETFL)
	if flags < 0 {
		return false
	}
	return objectfs.sys_fcntl(fd, F_SETFL, flags | objectfs.O_NONBLOCK) == 0
}

io_status :: proc(io: IO) -> storage.Status {
	switch io {
	case .Ok:
		return .Ok
	case .Eof:
		return .Protocol
	case .Timeout:
		return .Timeout
	case .Failed:
		return .Unavailable
	}
	return .Unavailable
}

read_full :: proc(fd: c.int, dst: []u8, d: Deadline) -> IO {
	got: int = 0
	total: int = len(dst)
	for got < total {
		if deadline_expired(d) {
			return .Timeout
		}
		n := objectfs.sys_read(fd, raw_data(dst[got:]), uint(total - got))
		if n > 0 {
			got += int(n)
			continue
		}
		if n == 0 {
			return .Eof
		}
		e := objectfs.last_errno()
		if e == objectfs.EINTR {
			continue
		}
		if e != EAGAIN {
			return .Failed
		}
		time.sleep(SLEEP_STEP)
	}
	return .Ok
}

write_all :: proc(fd: c.int, data: []u8, d: Deadline) -> IO {
	sent: int = 0
	total: int = len(data)
	for sent < total {
		if deadline_expired(d) {
			return .Timeout
		}
		n := objectfs.sys_write(fd, raw_data(data[sent:]), uint(total - sent))
		if n > 0 {
			sent += int(n)
			continue
		}
		if n == 0 {
			return .Failed
		}
		e := objectfs.last_errno()
		if e == objectfs.EINTR {
			continue
		}
		if e != EAGAIN {
			return .Failed
		}
		time.sleep(SLEEP_STEP)
	}
	return .Ok
}

// Reads one frame. A closed stream before the header is a cancellation. With `to_eof` one
// probe byte must then report the end of the stream, so extra frames and trailing data are
// protocol failures. The caller frees the frame.
read_frame :: proc(fd: c.int, d: Deadline, to_eof: bool) -> (frame: []u8, st: storage.Status) {
	header: [storage.FRAME_HEADER]u8
	switch read_full(fd, header[:], d) {
	case .Ok:
	case .Eof:
		return nil, .Cancelled
	case .Timeout:
		return nil, .Timeout
	case .Failed:
		return nil, .Unavailable
	}
	n, ok := storage.frame_body_length(header[:])
	if !ok {
		return nil, .Protocol
	}
	buf, aerr := make([]u8, storage.FRAME_HEADER + n)
	if aerr != nil {
		return nil, .Storage
	}
	copy(buf, header[:])
	if io := read_full(fd, buf[storage.FRAME_HEADER:], d); io != .Ok {
		delete(buf)
		return nil, io_status(io)
	}
	if to_eof {
		probe: [1]u8
		switch read_full(fd, probe[:], d) {
		case .Eof:
		case .Ok:
			delete(buf)
			return nil, .Protocol
		case .Timeout:
			delete(buf)
			return nil, .Timeout
		case .Failed:
			delete(buf)
			return nil, .Unavailable
		}
	}
	return buf, .Ok
}
