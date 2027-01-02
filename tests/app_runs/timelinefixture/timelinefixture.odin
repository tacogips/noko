#+build darwin
// Package timelinefixture makes the files of the native store tests of the
// Timeline screen. Only those tests import it: the source gate of the screen
// forbids the words of a file system change in its folders, tests included.
// Everything is made in one new private home below TMPDIR and is left there.
package timelinefixture

import "core:sys/posix"

import approot "../../../odin/approot"
import fr "../../../odin/flowrun"
import rs "../../../odin/runstate"
import runstore "../../../odin/runstore"

Home :: struct {
	path: [posix.PATH_MAX]u8, // NUL terminated
	n:    int,
}

// lifetime: borrowed from h
home_path :: proc(h: ^Home) -> string {
	return string(h.path[:h.n])
}

@(private)
PRIVATE_DIR :: posix.mode_t{.IRUSR, .IWUSR, .IXUSR}
@(private)
FOLDER :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC}
@(private)
SUFFIX :: "/time.XXXXXX"
@(private)
MAX_INTERRUPTS :: 64

// A new home with run 1 below its default runs area: the journal, committed by
// runstore, and the host file named source with this text. True only when every
// step and every release succeeded. No descriptor stays open either way.
make_home :: proc(h: ^Home, source: string) -> bool {
	base := posix.getenv("TMPDIR")
	resolved: [posix.PATH_MAX]u8
	if base == nil || posix.realpath(base, raw_data(resolved[:])) == nil {return false}
	text := string(cstring(raw_data(resolved[:])))
	// A path that leaves no room for the suffix and the terminator is refused.
	if len(text) == 0 || len(text) >= len(h.path) - len(SUFFIX) {return false}
	n := copy(h.path[:], text)
	n += copy(h.path[n:], SUFFIX)
	h.path[n] = 0
	h.n = n
	if posix.mkdtemp(raw_data(h.path[:])) == nil {return false}
	runs, status := approot.open(home_path(h), .Runs, true)
	if status != .Ready {return false}
	filled := fill_runs(posix.FD(runs), source)
	closed := posix.close(posix.FD(runs)) == .OK
	return filled && closed
}

// The folder of run 1. runs stays the caller's.
@(private)
fill_runs :: proc(runs: posix.FD, source: string) -> bool {
	if posix.mkdirat(runs, "1", PRIVATE_DIR) != .OK {return false}
	folder := posix.openat(runs, "1", FOLDER)
	if folder < 0 {return false}
	filled := commit_journal(folder) && fill_host(folder, source)
	closed := posix.close(folder) == .OK
	return filled && closed
}

@(private)
commit_journal :: proc(folder: posix.FD) -> bool {
	st: posix.stat_t
	if posix.fstat(folder, &st) != .OK {return false}
	owner, oerr := new(runstore.Owner)
	defer free(owner)
	workspace, werr := new(rs.Workspace)
	defer free(workspace)
	if oerr != nil || werr != nil {return false}
	json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
	plan, code := fr.plan_compile(transmute([]u8)json, context.allocator)
	defer fr.plan_release(&plan)
	if code != .None || plan == nil {return false}
	header := rs.Header{identity = {run_id = 1, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
	// lifetime: owner borrows the workspace and the plan; it is closed before the
	// deferred releases run.
	token, acquired := runstore.acquire(owner, i32(folder), u64(st.st_dev), u64(st.st_ino))
	if acquired.reason != .None {return false}
	result, _ := runstore.create(owner, token, header, {plan = plan, identity = header.identity}, workspace)
	closed := runstore.close(owner, token).reason == .None
	return result.status.reason == .None && closed
}

// The host folder of run 1 and its file source, below the run folder.
@(private)
fill_host :: proc(folder: posix.FD, source: string) -> bool {
	name: cstring = "h-0000000000000001"
	if posix.mkdirat(folder, name, PRIVATE_DIR) != .OK {return false}
	host := posix.openat(folder, name, FOLDER)
	if host < 0 {return false}
	wrote := false
	file := posix.openat(host, "source", {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, posix.mode_t{.IRUSR, .IWUSR})
	if file >= 0 {
		wrote = write_all(file, transmute([]u8)source)
		if posix.close(file) != .OK {wrote = false}
	}
	closed := posix.close(host) == .OK
	return wrote && closed
}

// Short writes are continued, interrupted ones a bounded number of times in a
// row, and a write without progress fails.
@(private)
write_all :: proc(fd: posix.FD, bytes: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(bytes) {
		n := posix.write(fd, raw_data(bytes[done:]), uint(len(bytes[done:])))
		if n < 0 {
			if posix.errno() != .EINTR || interrupted >= MAX_INTERRUPTS {return false}
			interrupted += 1
			continue
		}
		if n == 0 {return false}
		interrupted = 0
		done += int(n)
	}
	return true
}
