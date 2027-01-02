#+build darwin
package quotalocal

import "core:sys/darwin"
import "core:sys/posix"
import "core:unicode/utf8"
import q "../../agentquota"
import lc "../../localconfig"
import qq ".."

foreign import system "system:System"
foreign system {
	@(private, link_name = "proc_pidfdinfo")
	pipe_fd_info :: proc "c" (pid, fd, flavor: i32, data: rawptr, size: i32) -> i32 ---
}

// Darwin sys/proc_info.h, struct pipe_fdinfo. fstat supplies the pipe's
// ownership and mode, but its inode need not identify the pipe endpoints.
@(private)
Pipe_Info :: struct {
	file_info: [24]u8,
	stat: darwin.vinfo_stat,
	handle, peer: u64,
	status, reserved: i32,
}

#assert(size_of(Pipe_Info) == 184)
#assert(offset_of(Pipe_Info, handle) == 160)

@(private)
FRAME_LIMIT :: 65_536
@(private)
FRAME_WAIT_MS :: 1000

@(private)
pipe_info :: proc(fd: posix.FD) -> (Pipe_Info, bool) {
	info: Pipe_Info
	n := pipe_fd_info(i32(posix.getpid()), i32(fd), 6, &info, size_of(info))
	return info, n == size_of(info) && info.handle != 0
}

@(private)
pipe_alias :: proc(fd: posix.FD, grant: Pipe_Info) -> bool {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return posix.errno() != .EBADF
	}
	if !posix.S_ISFIFO(st.st_mode) || st.st_nlink != 0 {return false}
	info, ok := pipe_info(fd)
	return !ok || info.handle == grant.handle || info.handle == grant.peer || info.peer == grant.handle
}

@(private)
read_frame :: proc(fd: posix.FD, reserved: []i32, buffer: ^[FRAME_LIMIT + 1]u8, attempt: Attempt) -> (int, q.Code) {
	if code := attempt_state(attempt); code != .Ok {return 0, code}
	start, ok := monotonic_ms()
	if !ok || start > max(u64) - FRAME_WAIT_MS {return 0, .Clock_Error}
	flags := posix.fcntl(fd, .GETFL)
	st: posix.stat_t
	if flags < 0 || transmute(posix.O_Flags)flags & posix.O_ACCMODE != {} ||
	   posix.fstat(fd, &st) != .OK || !posix.S_ISFIFO(st.st_mode) ||
	   st.st_nlink != 0 || st.st_uid != posix.geteuid() {
		return 0, .Denied
	}
	info, inspected := pipe_info(fd)
	if !inspected {return 0, .Denied}
	for other in 0 ..< 3 {
		if pipe_alias(posix.FD(other), info) {return 0, .Denied}
	}
	for other in reserved {
		if other >= 3 && pipe_alias(posix.FD(other), info) {return 0, .Denied}
	}
	nonblock := transmute(posix.O_Flags)flags + {.NONBLOCK}
	if posix.fcntl(fd, .SETFL, transmute(i32)nonblock) < 0 {return 0, .Temporary}

	deadline := start + FRAME_WAIT_MS
	if attempt.deadline_ms != 0 {deadline = min(deadline, attempt.deadline_ms)}
	last := start
	n := 0
	for {
		if attempt.check != nil {
			if code := attempt.check(attempt.ctx); code != .Ok {return 0, code}
		}
		now, sampled := monotonic_ms()
		if !sampled || now < last {return 0, .Clock_Error}
		if now >= deadline {return 0, .Timeout}
		last = now
		ready := posix.pollfd{fd = fd, events = {.IN}}
		// A launcher can stop a pending read even while its writer is idle.
		polled := posix.poll(&ready, 1, i32(min(deadline - now, 10)))
		if polled < 0 {
			if posix.errno() == .EINTR {continue}
			return 0, .Temporary
		}
		if polled == 0 {continue}
		if .NVAL in ready.revents || .ERR in ready.revents {return 0, .Temporary}
		room := buffer[n:min(n + 4096, len(buffer))]
		got := posix.read(fd, raw_data(room), uint(len(room)))
		if got < 0 {
			err := posix.errno()
			if err == .EINTR || err == .EAGAIN {continue}
			return 0, .Temporary
		}
		now, sampled = monotonic_ms()
		if !sampled || now < last {return 0, .Clock_Error}
		last = now
		if now >= deadline {return 0, .Timeout}
		if got == 0 {return n, .Ok}
		n += int(got)
		if n > FRAME_LIMIT {return 0, .Oversize}
	}
}

@(private)
next_record :: proc(remaining: ^string, fields: []string) -> bool {
	s := remaining^
	field, start := 0, 0
	for ch, i in transmute([]u8)s {
		if ch == '\t' || ch == '\n' {
			if field == len(fields) || start == i {return false}
			fields[field] = s[start:i]
			field += 1
			start = i + 1
			if ch == '\n' {
				remaining^ = s[start:]
				return field == len(fields)
			}
		} else if ch < 0x20 || ch == 0x7f {
			return false
		}
	}
	return false
}

@(private)
decimal :: proc(s: string, limit: u64 = max(u64)) -> (u64, bool) {
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {return 0, false}
	value: u64
	for ch in transmute([]u8)s {
		if ch < '0' || ch > '9' {return 0, false}
		digit := u64(ch - '0')
		if digit > limit || value > (limit - digit) / 10 {return 0, false}
		value = value * 10 + digit
	}
	return value, true
}

@(private)
path_store :: proc(path: string) -> q.Path {
	out: q.Path
	copy(out.bytes[:], path)
	out.len = u16(len(path))
	return out
}

@(private)
path_text :: proc(path: ^q.Path) -> string {
	return string(path.bytes[:path.len])
}

@(private)
same_path :: proc(a, b: ^q.Path) -> bool {
	return path_text(a) == path_text(b)
}

@(private)
parse_frame :: proc(frame: string, table: ^Table, options: Open_Options) -> q.Code {
	if !utf8.valid_string(frame) {return .Malformed}
	remaining := frame
	header: [6]string
	if !next_record(&remaining, header[:]) || header[0] != "noko-quota-1" {return .Malformed}
	mode := "cli" if options.mode == .CLI else "serve"
	if header[1] != mode || header[2] != options.audience || header[3] != options.profile_dir {return .Denied}
	revision, rev_ok := decimal(header[4], u64(lc.CATALOG_MAX_REVISION))
	count, count_ok := decimal(header[5], MAX_ROWS)
	if !rev_ok || !count_ok || count == 0 || (options.mode == .CLI && count != 1) {return .Malformed}
	table.root = path_store(header[3])
	table.revision = revision
	for i in 0 ..< int(count) {
		record: [9]string
		if !next_record(&remaining, record[:]) {return .Malformed}
		if _, ok := lc.profile_name(record[0]); !ok {return .Malformed}
		row := &table.rows[i]
		route, source := qq.vendor_route(record[2]), qq.source_of(record[3])
		selector, code := qq.selector(record[0], route, source)
		if code != .Ok {return code}
		row.selector = selector
		generation, generation_ok := decimal(record[1])
		account, account_ok := decimal(record[4])
		expiry, expiry_ok := decimal(record[5])
		if !generation_ok || !account_ok || !expiry_ok || account == 0 {return .Malformed}
		row.account, row.generation, row.expiry_ms = account, generation, expiry
		for j in 0 ..< len(row.paths) {
			if !lc.valid_root(record[6 + j]) {return .Denied}
			row.paths[j] = path_store(record[6 + j])
		}
		for j in 0 ..< i {
			other := &table.rows[j]
			if row.selector == other.selector ||
			   (row.account == other.account) != same_path(&row.paths[2], &other.paths[2]) {
				return .Denied
			}
		}
	}
	if remaining != "" {return .Malformed}
	table.count = int(count)
	return .Ok
}

@(private)
attempt_state :: proc(attempt: Attempt) -> q.Code {
	if attempt.check != nil {
		if code := attempt.check(attempt.ctx); code != .Ok {return code}
	}
	if attempt.deadline_ms != 0 {
		now, ok := monotonic_ms()
		if !ok {return .Clock_Error}
		if now >= attempt.deadline_ms {return .Timeout}
	}
	return .Ok
}
