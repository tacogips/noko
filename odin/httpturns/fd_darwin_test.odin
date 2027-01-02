#+test
#+build darwin
package httpturns

// Private pipes only. Both ends are created and closed inside the test.

import "core:c"
import "core:testing"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private = "file", link_name = "pipe")
	t_pipe :: proc(fds: ^[2]c.int) -> c.int ---
	@(private = "file", link_name = "write")
	t_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
}

@(private = "file")
Clock_Probe :: struct {
	now:  u64,
	step: u64,
}

@(private = "file")
clock_now :: proc(ctx: rawptr) -> u64 {
	c := (^Clock_Probe)(ctx)
	c.now += c.step
	return c.now
}

@(private = "file")
never_cancelled :: proc(ctx: rawptr) -> bool {
	return false
}

@(private = "file")
cancelled :: proc(ctx: rawptr) -> bool {
	return true
}

@(private = "file")
feed :: proc(fd: c.int, s: string) {
	if len(s) > 0 {
		_ = t_write(fd, raw_data(s), uint(len(s)))
	}
}

@(test)
test_revocation_pipe_probe :: proc(t: ^testing.T) {
	fds: [2]c.int
	testing.expect_value(t, t_pipe(&fds), c.int(0))
	probe := Fd_Probe{fd = fds[0]}
	writer := Fd_Probe{fd = fds[1]}
	defer fd_close(&probe)
	defer fd_close(&writer)
	testing.expect(t, !fd_revoked(&probe)) // open and silent: live
	feed(fds[1], "x")
	testing.expect(t, fd_revoked(&probe)) // data revokes
	fd_close(&probe)
	fd_close(&probe) // repeated cleanup is harmless
	testing.expect_value(t, probe.fd, c.int(-1))
	testing.expect(t, fd_revoked(&probe)) // a closed probe reads as revoked

	fds2: [2]c.int
	testing.expect_value(t, t_pipe(&fds2), c.int(0))
	p2 := Fd_Probe{fd = fds2[0]}
	w2 := Fd_Probe{fd = fds2[1]}
	defer fd_close(&p2)
	testing.expect(t, !fd_revoked(&p2))
	fd_close(&w2) // closure revokes
	testing.expect(t, fd_revoked(&p2))
}

@(test)
test_credential_read_accepts_one_token_through_eof :: proc(t: ^testing.T) {
	fds: [2]c.int
	testing.expect_value(t, t_pipe(&fds), c.int(0))
	reader := Fd_Probe{fd = fds[0]}
	writer := Fd_Probe{fd = fds[1]}
	defer fd_close(&reader)
	feed(fds[1], "sk-test_1.2")
	fd_close(&writer)
	buf: [MAX_CREDENTIAL_BYTES + 1]u8
	clock := Clock_Probe{step = 1}
	n, ok := read_credential(fds[0], buf[:], &clock, never_cancelled, clock_now, 10_000)
	testing.expect(t, ok)
	testing.expect_value(t, string(buf[:n]), "sk-test_1.2")
}

@(test)
test_credential_read_refuses_bad_input_and_wipes :: proc(t: ^testing.T) {
	Row :: struct {
		data: string,
		name: string,
	}
	rows := []Row{{"", "empty"}, {"a b", "space"}, {"a\n", "newline"}, {"user:pw", "colon"}, {"\xff\xfe", "non ascii"}}
	for row in rows {
		fds: [2]c.int
		testing.expect_value(t, t_pipe(&fds), c.int(0))
		reader := Fd_Probe{fd = fds[0]}
		writer := Fd_Probe{fd = fds[1]}
		feed(fds[1], row.data)
		fd_close(&writer)
		buf: [MAX_CREDENTIAL_BYTES + 1]u8
		clock := Clock_Probe{step = 1}
		_, ok := read_credential(fds[0], buf[:], &clock, never_cancelled, clock_now, 10_000)
		testing.expectf(t, !ok, "%s", row.name)
		for b in buf[:16] {
			testing.expect_value(t, b, u8(0))
		}
		fd_close(&reader)
	}
}

@(test)
test_credential_read_bounds_size_time_and_cancel :: proc(t: ^testing.T) {
	// 4096 bytes fit, 4097 do not.
	for size, i in ([2]int{MAX_CREDENTIAL_BYTES, MAX_CREDENTIAL_BYTES + 1}) {
		fds: [2]c.int
		testing.expect_value(t, t_pipe(&fds), c.int(0))
		reader := Fd_Probe{fd = fds[0]}
		writer := Fd_Probe{fd = fds[1]}
		payload := make([]u8, size)
		defer delete(payload)
		for k in 0 ..< size {
			payload[k] = 'k'
		}
		// A pipe holds 16 KiB or more, so the whole token is written at once.
		_ = t_write(fds[1], raw_data(payload), uint(size))
		fd_close(&writer)
		buf: [MAX_CREDENTIAL_BYTES + 1]u8
		clock := Clock_Probe{step = 1}
		n, ok := read_credential(fds[0], buf[:], &clock, never_cancelled, clock_now, 10_000)
		testing.expectf(t, ok == (i == 0), "size %d", size)
		if ok {
			testing.expect_value(t, n, MAX_CREDENTIAL_BYTES)
		}
		fd_close(&reader)
	}
	// A writer that never finishes is cut at the deadline.
	fds: [2]c.int
	testing.expect_value(t, t_pipe(&fds), c.int(0))
	reader := Fd_Probe{fd = fds[0]}
	writer := Fd_Probe{fd = fds[1]}
	defer fd_close(&reader)
	defer fd_close(&writer)
	feed(fds[1], "partial")
	buf: [MAX_CREDENTIAL_BYTES + 1]u8
	clock := Clock_Probe{step = 50}
	_, ok := read_credential(fds[0], buf[:], &clock, never_cancelled, clock_now, 200)
	testing.expect(t, !ok)
	testing.expect_value(t, buf[0], u8(0))
	// Cancellation is seen before any read, and a short buffer is refused.
	clock = Clock_Probe{step = 1}
	_, ok = read_credential(fds[0], buf[:], &clock, cancelled, clock_now, 10_000)
	testing.expect(t, !ok)
	small: [8]u8
	_, ok = read_credential(fds[0], small[:], &clock, never_cancelled, clock_now, 10_000)
	testing.expect(t, !ok)
	_, ok = read_credential(-1, buf[:], &clock, never_cancelled, clock_now, 10_000)
	testing.expect(t, !ok)
}

@(test)
test_credential_eof_at_absolute_expiry_discards_the_token :: proc(t: ^testing.T) {
	fds: [2]c.int
	if !testing.expect_value(t, t_pipe(&fds), c.int(0)) { return }
	reader := Fd_Probe{fd = fds[0]}
	writer := Fd_Probe{fd = fds[1]}
	defer fd_close(&reader)
	feed(fds[1], "fixture")
	fd_close(&writer)
	buf: [MAX_CREDENTIAL_BYTES + 1]u8
	clock := Clock_Probe{step = 1}
	n, ok := read_credential(fds[0], buf[:], &clock, never_cancelled, clock_now, 6)
	testing.expect(t, !ok && n == 0 && clock.now == 6)
	testing.expect_value(t, buf, [MAX_CREDENTIAL_BYTES + 1]u8{})
}
