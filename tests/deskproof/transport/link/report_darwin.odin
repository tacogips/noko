package link

import "core:crypto/sha2"
import "core:encoding/json"
import "core:strings"
import px "core:sys/posix"

Diagnostic_Logs :: struct {
	paths: [2]Path,
	pins: [2]Pin,
	fds: [2]px.FD,
	owned: bool,
}

File_Record :: struct {
	path: string,
	pin: [4]u64,
	size: u64,
	sha256: string,
}

First_Cut :: struct {
	row, occurrence: u32,
	field: string,
	remoteError: i64,
}

// Optional values marshal as either their concrete JSON type or null.
// The pinned encoder does not marshal ordinary pointer fields.
@(private)
Report :: struct {
	launchSha: string,
	pid: i64,
	rawStatus, exitStatus: union { i64 },
	closedFrame, readerEOF, reaped, forced, uncertain, logsComplete: bool,
	firstError: union { string },
	firstCut: union { First_Cut },
	cleanupCount: u64,
	cleanupErrors: []string,
	stdout, stderr: union { File_Record },
}

digest_text :: proc(hash: Digest) -> (out: [64]u8) {
	alphabet := "0123456789abcdef"
	for b, i in hash {
		out[2*i] = alphabet[b >> 4]
		out[2*i+1] = alphabet[b & 15]
	}
	return
}

@(private)
output_path :: proc(directory, member: string) -> (path: Path) {
	if len(directory) < 2 || len(directory) >= len(path) ||
	   len(member) >= len(path)-len(directory)-1 {
		return
	}
	copy(path[:], transmute([]u8)directory)
	path[len(directory)] = '/'
	copy(path[len(directory)+1:], transmute([]u8)member)
	return
}

create_diagnostics :: proc(logs: ^Diagnostic_Logs, output: string, end: u64) -> (Parent_Fds, Error) {
	if logs.owned do return {}, .State
	logs.fds = {-1, -1}
	logs.owned = true
	dir, st, err := walk(output, true, end)
	if err != .None do return {}, err
	if !private_mode(st) || native_pin(st).mode != 0o40700 {
		return {}, first_error(.Path, close_fd(&dir))
	}
	names := [?]cstring{"companion.log", "companion.stderr.log"}
	for name, i in names {
		logs.paths[i] = output_path(output, string(name))
		if logs.paths[i] == {} {
			err = .Path
			break
		}
		fd := px.openat(dir, name, {.WRONLY, .APPEND, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(px.mode_t)u16(0o600))
		logs.fds[i] = fd
		if fd < 0 || px.fstat(fd, &st) != {} || !private_mode(st) ||
		   native_pin(st).mode != 0o100600 || st.st_nlink != 1 {
			err = .Path
			break
		}
		logs.pins[i] = native_pin(st)
	}
	err = first_error(err, close_fd(&dir))
	if err != .None do return {}, err // finish_diagnostics still owns any partial construction.
	return {stdout = logs.fds[0], stderr = logs.fds[1]}, .None
}

@(private)
capture_log :: proc(fd: ^px.FD, path: ^Path, created: Pin, end: u64) -> (File_Record, [64]u8, Error) {
	if fd^ < 0 do return {}, {}, .Path
	initial: px.stat_t
	err := Error.None
	if px.fsync(fd^) != {} || px.fstat(fd^, &initial) != {} ||
	   native_pin(initial) != created || initial.st_nlink != 1 {
		err = .Path
	}
	err = first_error(err, close_fd(fd))
	if err != .None do return {}, {}, err
	read_fd, st, open_err := walk(path_text(path), false, end)
	if open_err != .None do return {}, {}, open_err
	hash: Digest
	if !same_file(st, initial) || st.st_size < 0 || st.st_size >= px.off_t(max(int)) {
		err = .Path
	} else {
		h: sha2.Context_256
		sha2.init_256(&h)
		buf: [32768]u8
		total := int(st.st_size)
		for offset := 0; offset < total; {
			part := buf[:min(len(buf), total-offset)]
			err = read_fd_exact(read_fd, part, offset, end)
			if err != .None do break
			sha2.update(&h, part)
			offset += len(part)
		}
		if err == .None do err = file_end(read_fd, total, st, end)
		sha2.final(&h, hash[:])
	}
	err = first_error(err, close_fd(&read_fd))
	if err != .None do return {}, {}, err
	named, after, named_err := walk(path_text(path), false, end)
	if named_err != .None do return {}, {}, named_err
	err = close_fd(&named)
	if err != .None || !same_file(st, after) do return {}, {}, first_error(err, .Path)
	return {path = path_text(path), pin = {created.device, created.inode, u64(created.uid), u64(created.mode & 0o7777)},
	        size = u64(st.st_size)}, digest_text(hash), .None
}

@(private)
write_report :: proc(output: string, bytes: []u8, end: u64) -> Error {
	if len(bytes) == 0 || len(bytes) > 65536 do return .Size
	path := output_path(output, "companion.json")
	if path == {} do return .Path
	dir, st, err := walk(output, true, end)
	if err != .None do return err
	if !private_mode(st) || native_pin(st).mode != 0o40700 do return first_error(.Path, close_fd(&dir))
	fd := px.openat(dir, "companion.json", {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(px.mode_t)u16(0o600))
	if fd < 0 do return first_error(.Write, close_fd(&dir))
	created: px.stat_t
	if px.fstat(fd, &created) != {} || !private_mode(created) ||
	   native_pin(created).mode != 0o100600 || created.st_nlink != 1 || created.st_size != 0 {
		err = first_error(.Write, close_fd(&fd))
		return first_error(err, close_fd(&dir))
	}
	for offset := 0; offset < len(bytes); {
		if _, err = remaining(end); err != .None do break
		n := px.write(fd, raw_data(bytes[offset:]), uint(len(bytes))-uint(offset))
		if n < 0 && px.errno() == .EINTR do continue
		if n <= 0 {
			err = .Write
			break
		}
		offset += int(n)
	}
	if err == .None do err = sync_report_fd(fd, end)
	if err == .None do err = sync_report_fd(dir, end)
	named: px.stat_t
	if err == .None && (px.fstat(fd, &st) != {} || native_pin(st) != native_pin(created) ||
	   st.st_nlink != 1 || st.st_size != px.off_t(len(bytes)) ||
	   px.fstatat(dir, "companion.json", &named, {.SYMLINK_NOFOLLOW}) != {} || !same_file(st, named)) {
		err = .Write
	}
	if err == .None {
		actual, ok := fd_path(fd)
		if !ok || actual != path do err = .Write
	}
	err = first_error(err, close_fd(&fd))
	err = first_error(err, close_fd(&dir))
	_, late := remaining(end)
	return first_error(err, late)
}

@(private)
sync_report_fd :: proc(fd: px.FD, end: u64) -> Error {
	for {
		if _, err := remaining(end); err != .None do return err
		if px.fsync(fd) == {} do return .None
		if px.errno() != .EINTR do return .Write
	}
}

// Consume the log descriptors after caller resources are released. The
// original close deadline remains authoritative even when the close failed.
finish_diagnostics :: proc(logs: ^Diagnostic_Logs, client: ^Client, id: Identity, output: string,
                           end: u64, first: Error, cut: ^First_Cut = nil,
                           caller_cleanup: []Error = nil) -> Error {
	if !logs.owned do return .State
	logs.owned = false
	e := client_evidence(client)
	launch := digest_text(id.launch)
	report := Report{
		launchSha = string(launch[:]), pid = i64(e.pid), closedFrame = e.closed_frame,
		readerEOF = e.eof, reaped = e.reaped, forced = e.forced, uncertain = e.uncertain,
	}
	if e.reaped {
		report.rawStatus = i64(e.status)
		if px.WIFEXITED(e.status) do report.exitStatus = i64(px.WEXITSTATUS(e.status))
		if px.WIFSIGNALED(e.status) do report.exitStatus = -i64(px.WTERMSIG(e.status))
	}
	initial := first_error(first, e.first) if e.first != .Invalid else first
	if cut != nil do report.firstCut = cut^
	return finish_log_report(logs, report, e, output, end, initial, caller_cleanup)
}

@(private)
finish_log_report :: proc(logs: ^Diagnostic_Logs, base_report: Report, e: Evidence, output: string,
                          end: u64, first: Error, caller_cleanup: []Error) -> Error {
	report := base_report
	records: [2]File_Record
	hashes: [2][64]u8
	failures: [2]Error
	for i in 0..<2 {
		records[i], hashes[i], failures[i] = capture_log(&logs.fds[i], &logs.paths[i], logs.pins[i], end)
		records[i].sha256 = string(hashes[i][:])
	}
	report.logsComplete = failures[0] == .None && failures[1] == .None && logs.pins[0] != logs.pins[1]
	err := first_error(first, first_error(failures[0], failures[1]))
	if err == .None && (!report.logsComplete || !e.reaped || !e.eof || !e.closed_frame ||
	                     e.forced || e.uncertain || e.status != 0 || e.cleanup_count != 0 ||
	                     len(caller_cleanup) != 0) {
		err = .Cleanup
	}
	if err != .None do report.firstError = error_name(err)

	// Keep the actual count and all available ordered diagnostics, and mark
	// any bounded storage overflow as a failure.
	errors: [67]string
	count := 0
	for i in 0..<min(int(e.cleanup_count), len(e.cleanup_events)) {
		errors[count] = error_name(e.cleanup_events[i])
		count += 1
	}
	for value in caller_cleanup[:min(len(caller_cleanup), 32)] {
		errors[count] = error_name(value)
		count += 1
	}
	report.cleanupCount = u64(e.cleanup_count) + u64(len(caller_cleanup))
	for value in failures {
		if value != .None {
			errors[count] = error_name(value)
			count += 1
			report.cleanupCount += 1
		}
	}
	if report.cleanupCount > u64(count) {
		errors[count] = "cleanup diagnostics overflow"
		count += 1
	}
	report.cleanupErrors = errors[:count]
	// The log records borrow the paths and hashes through serialization.
	if failures[0] == .None do report.stdout = records[0]
	if failures[1] == .None do report.stderr = records[1]
	builder, alloc_err := strings.builder_make(context.allocator)
	if alloc_err != nil do return first_error(err, .Write)
	defer strings.builder_destroy(&builder)
	json_err := json.marshal_to_builder(&builder, report, {spec = .JSON})
	if json_err != nil do return first_error(err, .Write)
	return first_error(err, write_report(output, builder.buf[:], end))
}

@(private)
error_name :: proc(err: Error) -> string {
	names := [?]string{"Invalid", "None", "State", "Identity", "Record", "Path", "Size", "Frame", "Digest",
	                  "Sequence", "Trailing", "EOF", "Timeout", "Read", "Write", "Close", "Allocate",
	                  "Spawn", "Wait", "Exit", "Cleanup", "Group", "Parent", "Remote"}
	return names[err]
}
