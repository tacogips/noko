#+test
#+build darwin
package main

import "core:c"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import catalog "../../catalog"
import publisher "../../workflowcopy/local"
import pdfcli "../../pdfcli"
import workflowcli "../../workflowcli"

@(private = "file")
SOURCE :: `{"id":"demo","題":{"い":["日本\u8a9e",1.50,3,4,5,6,7,8,9],"あ9":9,"あ8":8,"あ7":7,"あ6":6,"あ5":5,"あ4":4,"あ3":3,"あ2":2,"あ1":"改\n行"}}`
@(private = "file")
COMPACT :: `{"id":"demo","題":{"あ1":"改\n行","あ2":2,"あ3":3,"あ4":4,"あ5":5,"あ6":6,"あ7":7,"あ8":8,"あ9":9,"い":["日本語",1.50,3,4,5,6,7,8,9]}}`
@(private = "file")
PRETTY :: `{
  "id": "demo",
  "題": {
    "あ1": "改\n行",
    "あ2": 2,
    "あ3": 3,
    "あ4": 4,
    "あ5": 5,
    "あ6": 6,
    "あ7": 7,
    "あ8": 8,
    "あ9": 9,
    "い": [
      "日本語",
      1.50,
      3,
      4,
      5,
      6,
      7,
      8,
      9
    ]
  }
}`

// Whether base can hold fixture paths: absolute, below the root, no trailing
// slash.
@(private)
private_base :: proc(base: string) -> bool {
	return len(base) > 1 && base[0] == '/' && base[len(base) - 1] != '/' && strings.index_byte(base, 0) < 0
}

// base/name, exactly. A refused or cut short join, a base that is not private and
// a name that is not one plain component give nothing.
@(private)
child_of :: proc(base, name: string, a: mem.Allocator) -> (string, bool) {
	if !private_base(base) || name == "" || name == "." || name == ".." ||
	   strings.index_byte(name, '/') >= 0 || strings.index_byte(name, 0) >= 0 {
		return "", false
	}
	out, err := strings.concatenate({base, "/", name}, a)
	if err != nil || len(out) != len(base) + 1 + len(name) || out[:len(base)] != base ||
	   out[len(base)] != '/' || out[len(base) + 1:] != name {
		return "", false
	}
	return out, true
}

@(private)
c_of :: proc(text: string, a: mem.Allocator) -> (cstring, bool) {
	out, err := strings.clone_to_cstring(text, a)
	if err != nil || out == nil || text == "" || string(out) != text {
		return nil, false
	}
	return out, true
}

// Each allocation of one export fails in turn. A refusal prints nothing, leaves
// no stage and keeps the old destination. The clean run has the exact bytes.
@(private = "file")
export_sweep :: proc(t: ^testing.T, directory: string, request: workflowcli.Request, reply, written: string) {
	target := strings.concatenate({directory, "/out.json"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(target, "old") == nil) {
		return
	}
	for fail_at in 0 ..< 4096 {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {
			return
		}
		defer virtual.arena_destroy(&arena)
		fail := Typed_Fail{backing = virtual.arena_allocator(&arena), fail_at = fail_at}
		output, diagnostic := workflow_export_reply({}, directory, SOURCE, request, mem.Allocator{procedure = typed_fail_proc, data = &fail})
		clean := fail.seen <= fail_at

		held, read_error := os.read_entire_file(target, context.temp_allocator)
		entries, list_error := os.read_all_directory_by_path(directory, context.temp_allocator)
		if !testing.expect(t, read_error == nil && list_error == nil) ||
		   !testing.expectf(t, len(entries) == 1, "allocation %d left %d entries", fail_at, len(entries)) {
			return
		}
		if clean {
			testing.expect_value(t, diagnostic, "")
			testing.expect_value(t, output, reply)
			testing.expect_value(t, string(held), written)
			testing.expect(t, fail_at > 0)
			return
		}
		if !testing.expectf(t, diagnostic != "" && output == "" && string(held) == "old", "allocation %d: %q %q %q", fail_at, diagnostic, output, string(held)) {
			return
		}
	}
	testing.expect(t, false, "the sweep did not reach a clean run")
}

@(test)
workflow_export_refuses_before_placement :: proc(t: ^testing.T) {
	base, have_base := os.lookup_env("TMPDIR", context.temp_allocator)
	if !have_base || base == "" {
		base = "/tmp"
	}
	made, made_error := os.make_directory_temp(base, "noko-export-test-*", context.temp_allocator)
	if !testing.expect(t, made_error == nil) {
		return
	}
	defer os.remove_all(made)
	resolved: [1024]u8 // PATH_MAX on Darwin
	given, copied := c_of(made, context.temp_allocator)
	if !testing.expect(t, copied && posix.realpath(given, raw_data(resolved[:])) != nil) {
		return
	}
	directory := string(cstring(raw_data(resolved[:])))
	if !testing.expect(t, private_base(directory)) {
		return
	}

	file := workflowcli.Request{id = "demo", file = "out.json", has_file = true, output = .Json}
	reply := strings.concatenate({`{"file":"`, directory, `/out.json","id":"demo"}`, "\n"}, context.temp_allocator)
	export_sweep(t, directory, file, reply, PRETTY)

	compact := file
	compact.compact, compact.output = true, .Text
	export_sweep(t, directory, compact, strings.concatenate({directory, "/out.json\n"}, context.temp_allocator), COMPACT)

	// Without a destination nothing is placed and the reply is the definition.
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {
		return
	}
	defer virtual.arena_destroy(&arena)
	output, diagnostic := workflow_export_reply(catalog.Verified_Root{}, "", SOURCE, {id = "demo"}, virtual.arena_allocator(&arena))
	testing.expect_value(t, diagnostic, "")
	testing.expect_value(t, output, PRETTY + "\n")

	export_write_faults(t, directory)
	captured_child_owns_every_handle(t)
	refused_imports_change_nothing(t, directory)
}

// What the write steps of one export do, and what another writer puts inside the
// private staging directory while the export runs.
@(private = "file")
Export_Fault :: struct {
	rival:                                  bool, // takes the stage name before the open
	unidentified:                           bool, // takes it after the open, and the look fails
	swap:                                   bool, // takes it between the look and the capture
	compete:                                bool, // and again before the capture is restored
	changed:                                bool, // takes it just before publication
	short_write, failed_sync, failed_close: bool,
	writes:                                 int,
	holder:                                 [64]u8, // the staging directory, NUL padded
	opened:                                 posix.FD,
	opened_inode:                           u64,
	inode, competitor:                      u64, // the files the other writer put
}

// A file of another writer at name, which is free. 0 when it was not placed.
@(private = "file")
place_rival :: proc(dir: i32, name: cstring, text: string) -> u64 {
	fd := posix.openat(posix.FD(dir), name, {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return 0}
	defer _ = posix.close(fd)
	st: posix.stat_t
	if posix.write(fd, raw_data(text), uint(len(text))) != len(text) || posix.fstat(fd, &st) != .OK {return 0}
	return u64(st.st_ino)
}

// Another writer takes name from its owner.
@(private = "file")
take_name :: proc(dir: i32, name: cstring, text: string) -> u64 {
	if posix.unlinkat(posix.FD(dir), name, {}) != .OK {return 0}
	return place_rival(dir, name, text)
}

@(private = "file")
export_write_host :: proc(f: ^Export_Fault) -> File_Write {
	return {
		data = f,
		staged = proc(data: rawptr, parent: i32, holder: cstring) {
			f := (^Export_Fault)(data)
			copy(f.holder[:len(f.holder) - 1], string(holder))
		},
		open = proc(data: rawptr, dir: i32, name: cstring) {
			f := (^Export_Fault)(data)
			if f.rival {f.inode = place_rival(dir, name, "rival")}
		},
		identify = proc(data: rawptr, dir: i32, name: cstring, fd: posix.FD, st: ^posix.stat_t) -> bool {
			f := (^Export_Fault)(data)
			looked := posix.fstat(fd, st) == .OK
			if !f.unidentified {return looked}
			f.opened, f.opened_inode = fd, u64(st.st_ino)
			f.inode = take_name(dir, name, "rival")
			return false
		},
		write = proc(data: rawptr, fd: posix.FD, bytes: []u8) -> int {
			f := (^Export_Fault)(data)
			f.writes += 1
			if f.short_write && f.writes > 1 {return 0}
			return int(posix.write(fd, raw_data(bytes), 1 if f.short_write else uint(len(bytes))))
		},
		sync = proc(data: rawptr, fd: posix.FD) -> bool {
			return posix.fsync(fd) == .OK && !(^Export_Fault)(data).failed_sync
		},
		close = proc(data: rawptr, fd: posix.FD) -> bool {
			return posix.close(fd) == .OK && !(^Export_Fault)(data).failed_close
		},
		publish = proc(data: rawptr, dir: i32, name: cstring) {
			f := (^Export_Fault)(data)
			if f.changed {f.inode = take_name(dir, name, "rival")}
		},
		remove = proc(data: rawptr, dir: i32, name: cstring) {
			f := (^Export_Fault)(data)
			if f.swap {f.inode = take_name(dir, name, "rival")}
		},
		restore = proc(data: rawptr, dir: i32, name: cstring) {
			f := (^Export_Fault)(data)
			if f.compete {f.competitor = place_rival(dir, name, "competitor")}
		},
	}
}

// The file still is the one placed, with its bytes.
@(private = "file")
survives :: proc(path: string, inode: u64, text: string) -> bool {
	info, stat_error := os.lstat(path, context.temp_allocator)
	content, content_error := os.read_entire_file(path, context.temp_allocator)
	return inode != 0 && stat_error == nil && u64(info.inode) == inode && content_error == nil && string(content) == text
}

// A failed write removes the stage it made and keeps the old destination. A file
// another writer put in the staging directory is neither published, written nor
// removed, whenever it arrives. The healthy rows replace the old file and create
// a new one.
@(private = "file")
export_write_faults :: proc(t: ^testing.T, directory: string) {
	private, private_made := child_of(directory, "faults", context.temp_allocator)
	target, target_made := child_of(private, "out.json", context.temp_allocator)
	if !testing.expect(t, private_made && target_made) {
		return
	}
	if !testing.expect(t, os.make_directory(private, {.Read_User, .Write_User, .Execute_User}) == nil && os.write_entire_file(target, "old") == nil) {
		return
	}
	request := workflowcli.Request{id = "demo", file = "out.json", has_file = true, output = .Json}
	for row, index in ([]Export_Fault{
		{short_write = true},
		{failed_sync = true},
		{failed_close = true},
		{rival = true},
		{unidentified = true},
		{failed_sync = true, swap = true},
		{failed_sync = true, swap = true, compete = true},
		{changed = true},
	}) {
		fault := row
		output, diagnostic := workflow_export_reply({}, private, SOURCE, request, context.temp_allocator, export_write_host(&fault))
		testing.expectf(t, output == "" && diagnostic == "export publication failed", "row %d: %q %q", index, output, diagnostic)
		held, read_error := os.read_entire_file(target, context.temp_allocator)
		testing.expectf(t, read_error == nil && string(held) == "old", "row %d: the destination changed", index)
		entries, list_error := os.read_all_directory_by_path(private, context.temp_allocator)
		if !testing.expect(t, list_error == nil) {return}
		if !row.rival && !row.unidentified && !row.swap && !row.changed {
			testing.expectf(t, len(entries) == 1, "row %d: the stage was left", index)
			continue
		}
		holder := string(cstring(raw_data(fault.holder[:])))
		if !testing.expectf(t, holder != "" && len(entries) == 2, "row %d: %d entries", index, len(entries)) {return}
		staging, staging_made := child_of(private, holder, context.temp_allocator)
		stage, stage_made := child_of(staging, PRIVATE_STAGE, context.temp_allocator)
		if !testing.expect(t, staging_made && stage_made) {return}
		if row.compete {
			// Neither is replaced: the captured file stays aside.
			aside, aside_made := child_of(staging, ASIDE_NAME, context.temp_allocator)
			if !testing.expect(t, aside_made) {return}
			testing.expectf(t, survives(aside, fault.inode, "rival"), "row %d: the captured rival changed", index)
			testing.expectf(t, survives(stage, fault.competitor, "competitor"), "row %d: the competitor changed", index)
		} else {
			testing.expectf(t, survives(stage, fault.inode, "rival"), "row %d: the rival was replaced or removed", index)
		}
		if row.unidentified {
			now: posix.stat_t
			testing.expectf(t, fault.opened_inode != 0 && (posix.fstat(fault.opened, &now) != .OK || u64(now.st_ino) != fault.opened_inode), "row %d: the descriptor was left open", index)
		}
		if !testing.expect(t, os.remove_all(staging) == nil) {return}
	}

	for file in ([]string{"out.json", "new.json"}) {
		healthy: Export_Fault
		ask := request
		ask.file = file
		_, diagnostic := workflow_export_reply({}, private, SOURCE, ask, context.temp_allocator, export_write_host(&healthy))
		testing.expect_value(t, diagnostic, "")
		placed, placed_made := child_of(private, file, context.temp_allocator)
		if !testing.expect(t, placed_made) {return}
		held, read_error := os.read_entire_file(placed, context.temp_allocator)
		testing.expectf(t, read_error == nil && string(held) == PRETTY, "%s: %q", file, string(held))
	}
	entries, list_error := os.read_all_directory_by_path(private, context.temp_allocator)
	testing.expect(t, list_error == nil && len(entries) == 2)
}

@(private = "file")
IMPORT_SECOND :: `{"format":"noko-local-v1","id":"demo2","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"one"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private = "file")
IMPORT_SOURCE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"one"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

// Counts the allocations one procedure makes and refuses the one at `refuse`.
@(private = "file")
Array_Fail :: struct {
	backing:      mem.Allocator,
	procedure:    string,
	seen, refuse: int,
}

@(private = "file")
array_fail_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	self := (^Array_Fail)(data)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && loc.procedure == self.procedure {
		self.seen += 1
		if self.seen - 1 == self.refuse {return nil, .Out_Of_Memory}
	}
	return self.backing.procedure(self.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The process calls of one captured child, replaced by tests of its ownership.
// A nil procedure means the real one.
@(private = "file")
Child_Host :: struct {
	data:  rawptr,
	open:  proc(data: rawptr, path: cstring) -> posix.FD,
	close: proc(data: rawptr, fd: posix.FD),
	fork:  proc(data: rawptr) -> posix.pid_t,
	wait:  proc(data: rawptr, pid: posix.pid_t, status: ^c.int, block: bool) -> posix.pid_t,
	kill:  proc(data: rawptr, pid: posix.pid_t) -> bool,
	pause: proc(data: rawptr),
}

// Two minutes of pauses, for an import on a loaded machine.
@(private = "file")
WAIT_ATTEMPTS :: 12_000

@(private = "file")
host_open :: proc(host: Child_Host, path: cstring) -> posix.FD {
	if host.open != nil {return host.open(host.data, path)}
	return posix.open(path, {.WRONLY, .CREAT, .TRUNC, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
}

@(private = "file")
host_close :: proc(host: Child_Host, fd: posix.FD) {
	if host.close != nil {
		host.close(host.data, fd)
	} else {
		posix.close(fd)
	}
}

@(private = "file")
host_wait :: proc(host: Child_Host, pid: posix.pid_t, status: ^c.int, block: bool) -> posix.pid_t {
	if host.wait != nil {return host.wait(host.data, pid, status, block)}
	return posix.waitpid(pid, status, {} if block else {.NOHANG})
}

@(private = "file")
host_kill :: proc(host: Child_Host, pid: posix.pid_t) -> bool {
	if host.kill != nil {return host.kill(host.data, pid)}
	return posix.kill(pid, .SIGKILL) == .OK
}

@(private = "file")
host_pause :: proc(host: Child_Host) {
	if host.pause != nil {
		host.pause(host.data)
	} else {
		time.sleep(10 * time.Millisecond)
	}
}

// Returns only when the child is no longer ours: reaped here, or ECHILD. ok
// means it ended by itself in time. After a bounded run it is killed and waited
// for without a limit, so nothing it may still write is inspected or removed
// under it. Once the kill is delivered the wait blocks, so this does not poll; a
// refused kill is retried between polls. A child that is not ours any more is
// never signalled.
@(private = "file")
await_child :: proc(host: Child_Host, pid: posix.pid_t) -> (status: c.int, ok: bool) {
	for _ in 0 ..< WAIT_ATTEMPTS {
		got := host_wait(host, pid, &status, false)
		if got == pid {return status, true}
		if got < 0 {
			#partial switch posix.errno() {
			case .ECHILD: return status, false
			case .EINTR: continue
			}
		}
		// Still running, or an error that says nothing about the child.
		host_pause(host)
	}
	killed := false
	for {
		if !killed {killed = host_kill(host, pid)}
		got := host_wait(host, pid, &status, killed)
		if got == pid {return status, false}
		if got < 0 {
			#partial switch posix.errno() {
			case .ECHILD: return status, false
			case .EINTR: continue
			}
		}
		host_pause(host)
	}
}

// Runs body in a child whose standard output and error are the two files. Both
// descriptors are closed on every path. The files may be read only when ok.
@(private = "file")
captured_child :: proc(host: Child_Host, out_path, err_path: cstring, body: proc(data: rawptr), data: rawptr) -> (status: c.int, ok: bool) {
	out := host_open(host, out_path)
	if out < 0 {return}
	defer host_close(host, out)
	err := host_open(host, err_path)
	if err < 0 {return}
	defer host_close(host, err)
	pid := host.fork(host.data) if host.fork != nil else posix.fork()
	if pid < 0 {return}
	if pid == 0 {
		if posix.dup2(out, 1) < 0 || posix.dup2(err, 2) < 0 {posix._exit(126)}
		body(data)
		posix._exit(125)
	}
	return await_child(host, pid)
}

// Waits answer EINTR, then another error, then "still running", then the PID.
// The late counters apply once a kill was asked for.
@(private = "file")
Script :: struct {
	open_fails_at, opens:    int,
	open_now:                int, // descriptors acquired and not yet closed
	fork_fails:              bool,
	forks, waits, kills:     int,
	kill_fails:              int, // kills refused before one is delivered
	interrupted, errored:    int,
	running:                 int, // -1 for as long as no kill was asked for
	late_interrupted:        int,
	late_running:            int,
	gone:                    bool, // another owner reaped the child
	gone_after_kill:         bool,
	reaped:                  bool,
	signalled_after_reaping: bool,
	closed_while_owned:      bool, // a file released before the child was
	blocked_unkilled:        bool, // a blocking wait with no delivered kill
}

@(private = "file")
SCRIPTED_PID :: posix.pid_t(4242)

@(private = "file")
scripted_wait :: proc(data: rawptr, pid: posix.pid_t, status: ^c.int, block: bool) -> posix.pid_t {
	s := (^Script)(data)
	s.waits += 1
	s.blocked_unkilled |= block && s.kills <= s.kill_fails
	if s.gone || (s.gone_after_kill && s.kills > 0) {
		s.gone = true
		posix.errno(.ECHILD)
		return -1
	}
	interrupted := &s.late_interrupted if s.kills > 0 else &s.interrupted
	if interrupted^ > 0 {
		interrupted^ -= 1
		posix.errno(.EINTR)
		return -1
	}
	if s.errored > 0 {
		s.errored -= 1
		posix.errno(.EINVAL)
		return -1
	}
	if s.kills > 0 {
		if s.late_running > 0 {
			s.late_running -= 1
			return 0
		}
	} else if s.running != 0 {
		if s.running > 0 {s.running -= 1}
		return 0
	}
	s.reaped = true
	status^ = 0
	return pid
}

@(private = "file")
scripted_host :: proc(script: ^Script) -> Child_Host {
	return {
		data = script,
		open = proc(data: rawptr, path: cstring) -> posix.FD {
			s := (^Script)(data)
			s.opens += 1
			if s.opens == s.open_fails_at {return -1}
			s.open_now += 1
			return posix.FD(100 + s.opens)
		},
		close = proc(data: rawptr, fd: posix.FD) {
			s := (^Script)(data)
			s.open_now -= 1
			s.closed_while_owned |= s.forks > 0 && !s.fork_fails && !s.reaped && !s.gone
		},
		fork = proc(data: rawptr) -> posix.pid_t {
			s := (^Script)(data)
			s.forks += 1
			return -1 if s.fork_fails else SCRIPTED_PID
		},
		wait = scripted_wait,
		kill = proc(data: rawptr, pid: posix.pid_t) -> bool {
			s := (^Script)(data)
			s.kills += 1
			s.signalled_after_reaping |= s.reaped || s.gone
			return s.kills > s.kill_fails
		},
		pause = proc(data: rawptr) {},
	}
}

@(private = "file")
captured_child_owns_every_handle :: proc(t: ^testing.T) {
	nothing :: proc(data: rawptr) {}
	// Past the number of pauses a second bounded wait would have allowed.
	LONG :: WAIT_ATTEMPTS + 5
	Row :: struct {
		name:                string,
		script:              Script,
		ok:                  bool,
		opens, forks, kills: int,
		reaped:              bool,
	}
	for row in ([]Row{
		{name = "first open", script = {open_fails_at = 1}, opens = 1},
		{name = "second open", script = {open_fails_at = 2}, opens = 2},
		{name = "fork", script = {fork_fails = true}, opens = 2, forks = 1},
		{name = "immediate reap", ok = true, opens = 2, forks = 1, reaped = true},
		{name = "interrupted wait", script = {interrupted = 2, running = 2}, ok = true, opens = 2, forks = 1, reaped = true},
		{name = "other wait error", script = {errored = 3}, ok = true, opens = 2, forks = 1, reaped = true},
		// Still running at the limit: killed, reaped, and not to be inspected.
		{name = "timeout", script = {running = -1}, opens = 2, forks = 1, kills = 1, reaped = true},
		{name = "slow to die", script = {running = -1, late_running = LONG, late_interrupted = LONG}, opens = 2, forks = 1, kills = 1, reaped = true},
		{name = "refused kill then exit", script = {running = -1, kill_fails = 1}, opens = 2, forks = 1, kills = 1, reaped = true},
		{name = "refused kills", script = {running = -1, kill_fails = 2, late_running = 3}, opens = 2, forks = 1, kills = 3, reaped = true},
		{name = "reaped elsewhere", script = {gone = true}, opens = 2, forks = 1},
		{name = "gone after kill", script = {running = -1, gone_after_kill = true}, opens = 2, forks = 1, kills = 1},
	}) {
		script := row.script
		_, ok := captured_child(scripted_host(&script), "out", "err", nothing, nil)
		testing.expectf(t, ok == row.ok, "%s: ok %v", row.name, ok)
		testing.expectf(t, script.opens == row.opens && script.open_now == 0, "%s: %d opens, %d left open", row.name, script.opens, script.open_now)
		testing.expectf(t, script.forks == row.forks && script.kills == row.kills, "%s: %d forks, %d kills", row.name, script.forks, script.kills)
		testing.expectf(t, script.reaped == row.reaped && !script.signalled_after_reaping, "%s: reap", row.name)
		testing.expectf(t, !script.closed_while_owned && !script.blocked_unkilled, "%s: ownership", row.name)
	}
}

// A private catalog of one case, opened as the command opens its own.
@(private = "file")
Import_Root :: struct {
	config, store: cstring,
	acquired:      int,
}

// The two folders of a private catalog, open. The caller releases them.
@(private = "file")
verified_import_root :: proc(root: Import_Root) -> (verified: catalog.Verified_Root, ok: bool) {
	config := i32(posix.open(root.config, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if config < 0 {return}
	store := i32(posix.open(root.store, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if store < 0 {
		_ = posix.close(posix.FD(config))
		return
	}
	cs, ds: posix.stat_t
	verified = catalog.Verified_Root{store_fd = store, config_fd = config}
	if posix.fstat(posix.FD(config), &cs) != .OK || posix.fstat(posix.FD(store), &ds) != .OK {
		catalog_close_root(verified)
		return {}, false
	}
	verified.device, verified.inode = u64(ds.st_dev), u64(ds.st_ino)
	verified.config_device, verified.config_inode = u64(cs.st_dev), u64(cs.st_ino)
	return verified, true
}

@(private = "file")
open_import_root :: proc(root: ^Import_Root, mode: catalog.Open_Mode) -> (access: Catalog_Access, owner: catalog.Owner, ok: bool) {
	verified := verified_import_root(root^) or_return
	err: catalog.Error
	owner, err = catalog.open(verified, mode, context.allocator)
	if err != .None {
		catalog_close_root(verified)
		return
	}
	return {root = verified}, owner, true
}

@(private = "file")
acquire_import_root :: proc(data: rawptr) -> (access: Catalog_Access, owner: catalog.Owner, code: int) {
	root := (^Import_Root)(data)
	root.acquired += 1
	ok: bool
	access, owner, ok = open_import_root(root, .Init)
	return access, owner, 0 if ok else 1
}

@(private = "file")
Import_Case :: struct {
	name, argument: string,
	procedure:      string, // whose allocation is refused
	refuse:         int,    // -1 refuses nothing
	diagnostic:     string, // empty for a successful import
	stored:         []string,
}

// The writes that build the import fixtures. A nil procedure means the real one.
@(private = "file")
Setup_Disk :: struct {
	data:  rawptr,
	mkdir: proc(data: rawptr, path: cstring) -> bool,
	write: proc(data: rawptr, path, text: string) -> bool,
	link:  proc(data: rawptr, target, name: cstring) -> bool,
	// Makes the private directory named by a writable, NUL ended template.
	temporary: proc(data: rawptr, template: [^]u8) -> bool,
}

@(private = "file")
setup_mkdir :: proc(disk: Setup_Disk, path: cstring) -> bool {
	if disk.mkdir != nil {return disk.mkdir(disk.data, path)}
	return posix.mkdir(path, {.IRUSR, .IWUSR, .IXUSR}) == .OK
}

@(private = "file")
setup_write :: proc(disk: Setup_Disk, path, text: string) -> bool {
	if disk.write != nil {return disk.write(disk.data, path, text)}
	return os.write_entire_file(path, text) == nil
}

@(private = "file")
setup_link :: proc(disk: Setup_Disk, target, name: cstring) -> bool {
	if disk.link != nil {return disk.link(disk.data, target, name)}
	return posix.symlink(target, name) == .OK
}

@(private = "file")
setup_temporary :: proc(disk: Setup_Disk, template: [^]u8) -> bool {
	if disk.temporary != nil {return disk.temporary(disk.data, template)}
	return posix.mkdtemp(template) != nil
}

// A fresh private directory below the temporary directory tmp. Every step is
// checked and the first failure stops. The result lives as long as a.
@(private = "file")
private_fixture_dir :: proc(tmp, name: string, a: mem.Allocator, disk := Setup_Disk{}) -> (directory: string, ok: bool) {
	if tmp == "" || tmp[0] != '/' {return}
	given := c_of(tmp, a) or_return
	resolved: [posix.PATH_MAX + 1]u8
	if posix.realpath(given, raw_data(resolved[:])) == nil {return}
	joined := child_of(string(cstring(&resolved[0])), name, a) or_return
	template, err := make([]u8, len(joined) + 1, a)
	if err != nil || len(template) != len(joined) + 1 {return}
	copy(template, joined)
	if !setup_temporary(disk, raw_data(template)) {return}
	return string(template[:len(joined)]), true
}

// The directory and the two definitions of the release walk test.
@(private = "file")
Walk_Layout :: struct {
	nested, leaf: string,
	nested_c:     cstring,
}

// Every path is built and checked before the first write.
@(private = "file")
prepare_walk :: proc(home: string, a: mem.Allocator, disk := Setup_Disk{}) -> (w: Walk_Layout, ok: bool) {
	w.nested = child_of(home, "nested", a) or_return
	w.nested_c = c_of(w.nested, a) or_return
	second := child_of(w.nested, "b.json", a) or_return
	w.leaf = child_of(w.nested, "a.json", a) or_return
	ok = setup_mkdir(disk, w.nested_c) && setup_write(disk, second, IMPORT_SECOND) && setup_write(disk, w.leaf, IMPORT_SOURCE)
	return
}

// The arguments the import rows name, and the refusal the symlink row expects.
@(private = "file")
Sources :: struct {
	single, mixed, both, symlink: string,
}

// Every path is built and checked before the first write.
@(private = "file")
prepare_sources :: proc(directory: string, a: mem.Allocator, disk := Setup_Disk{}) -> (s: Sources, ok: bool) {
	s.single = child_of(directory, "demo.json", a) or_return
	s.mixed = child_of(directory, "mixed", a) or_return
	s.both = child_of(directory, "both", a) or_return
	mixed_first := child_of(s.mixed, "a.json", a) or_return
	link := child_of(s.mixed, "z.json", a) or_return
	both_first := child_of(s.both, "a.json", a) or_return
	both_second := child_of(s.both, "b.json", a) or_return
	mixed_c := c_of(s.mixed, a) or_return
	both_c := c_of(s.both, a) or_return
	link_c := c_of(link, a) or_return
	PREFIX :: "import directory contains symlink: "
	refusal, err := strings.concatenate({PREFIX, link}, a)
	if err != nil || len(refusal) != len(PREFIX) + len(link) {return}
	s.symlink = refusal
	ok = setup_write(disk, s.single, IMPORT_SOURCE) && setup_mkdir(disk, mixed_c) && setup_mkdir(disk, both_c) &&
		setup_write(disk, mixed_first, IMPORT_SOURCE) && setup_link(disk, "a.json", link_c) &&
		setup_write(disk, both_first, IMPORT_SOURCE) && setup_write(disk, both_second, IMPORT_SECOND)
	return
}

// The private home of one import case and its catalog's database.
@(private = "file")
Case_Layout :: struct {
	config, store: cstring,
	database:      string,
}

@(private = "file")
prepare_case :: proc(directory, name: string, a: mem.Allocator, disk := Setup_Disk{}) -> (layout: Case_Layout, ok: bool) {
	leaf, err := strings.concatenate({"case-", name}, a)
	if err != nil || name == "" || len(leaf) != len("case-") + len(name) {return}
	home := child_of(directory, leaf, a) or_return
	config := child_of(home, "config", a) or_return
	store := child_of(home, "store", a) or_return
	layout.database = child_of(store, "catalog.sqlite", a) or_return
	home_c := c_of(home, a) or_return
	layout.config = c_of(config, a) or_return
	layout.store = c_of(store, a) or_return
	ok = setup_mkdir(disk, home_c) && setup_mkdir(disk, layout.config) && setup_mkdir(disk, layout.store)
	return
}

// Counts the writes of a fixture and those outside its private directory,
// performing none.
@(private = "file")
Setup_Log :: struct {
	inside:                string,
	writes, escaped:       int,
	temporaries:           int,
	fail:                  int, // the step that fails, 1 based, 0 for none
}

@(private = "file")
log_write :: proc(log: ^Setup_Log, path: string) -> bool {
	log.writes += 1
	if !strings.has_prefix(path, log.inside) || len(path) <= len(log.inside) || path[len(log.inside)] != '/' ||
	   strings.contains(path, "/..") {
		log.escaped += 1
	}
	return log.writes + log.temporaries != log.fail
}

@(private = "file")
log_temporary :: proc(data: rawptr, template: [^]u8) -> bool {
	log := (^Setup_Log)(data)
	path := string(cstring(rawptr(template)))
	log.temporaries += 1
	if !strings.has_prefix(path, log.inside) || len(path) <= len(log.inside) || path[len(log.inside)] != '/' {
		log.escaped += 1
	}
	return log.writes + log.temporaries != log.fail
}

@(private = "file")
logging_disk :: proc(log: ^Setup_Log) -> Setup_Disk {
	return {
		data = log,
		mkdir = proc(data: rawptr, path: cstring) -> bool {return log_write((^Setup_Log)(data), string(path))},
		write = proc(data: rawptr, path, text: string) -> bool {return log_write((^Setup_Log)(data), path)},
		link = proc(data: rawptr, target, name: cstring) -> bool {return log_write((^Setup_Log)(data), string(name))},
		temporary = log_temporary,
	}
}

// Each join and each C copy of the fixture setup is refused alone: nothing is
// written then. The clean run writes only below the private directory.
@(private = "file")
unsafe_import_paths_write_nothing :: proc(t: ^testing.T, directory: string) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	for base in ([]string{"", "/", "relative", "/trailing/"}) {
		_, joined := child_of(base, "a", a)
		testing.expectf(t, !joined, "base %q was accepted", base)
	}
	for name in ([]string{"", ".", "..", "a/b"}) {
		_, joined := child_of(directory, name, a)
		testing.expectf(t, !joined, "name %q was accepted", name)
	}

	for site in ([]string{"child_of", "c_of", "prepare_sources", "prepare_case"}) {
		// The last two sites are the joins made outside the two helpers.
		for layout in 0 ..< 2 {
			if (site == "prepare_sources" && layout != 0) || (site == "prepare_case" && layout != 1) {continue}
			testing.expectf(t, !sweep_passed(sweep_import(a, directory, site, layout, 1)), "%s %d: a sweep without a clean run passed", site, layout)
			swept := sweep_import(a, directory, site, layout, 64)
			testing.expectf(t, sweep_passed(swept), "%s %d: %v", site, layout, swept)
		}
	}
}

@(private = "file")
sweep_import :: proc(a: mem.Allocator, directory, site: string, layout, budget: int) -> (out: Sweep) {
	for ordinal in 0 ..< budget {
		fail := Array_Fail{backing = a, procedure = site, refuse = ordinal}
		allocator := mem.Allocator{procedure = array_fail_proc, data = &fail}
		log := Setup_Log{inside = directory}
		ok: bool
		if layout == 0 {
			_, ok = prepare_sources(directory, allocator, logging_disk(&log))
		} else {
			_, ok = prepare_case(directory, "one", allocator, logging_disk(&log))
		}
		if fail.seen <= ordinal {
			out.cleared = ok && log.writes == (7 if layout == 0 else 3) && log.escaped == 0
			return
		}
		out.refused += 1
		if ok || log.writes != 0 {out.broken = true}
	}
	return
}

// Runs one import against its own empty catalog. A refusal returns nothing to
// print and never opens the catalog.
@(private = "file")
run_import_case :: proc(t: ^testing.T, directory: string, row: Import_Case) {
	layout, prepared := prepare_case(directory, row.name, context.temp_allocator)
	if !testing.expectf(t, prepared, "%s: the case was not prepared", row.name) {return}
	root := Import_Root{config = layout.config, store = layout.store}

	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	fail := Array_Fail{backing = virtual.arena_allocator(&arena), procedure = row.procedure, refuse = row.refuse}
	paths := [1]string{row.argument}
	result := workflow_import(
		{verb = .Import, paths = paths[:], output = .Json},
		mem.Allocator{procedure = array_fail_proc, data = &fail},
		{acquire = acquire_import_root, data = &root},
	)
	reply, diagnostic, code := result.reply, result.diagnostic, result.code
	testing.expectf(t, row.refuse < 0 || fail.seen > row.refuse, "%s: the fault was not reached", row.name)
	testing.expectf(t, diagnostic == row.diagnostic, "%s: %q", row.name, diagnostic)
	if row.diagnostic != "" {
		testing.expectf(t, code == 1 && reply == "" && root.acquired == 0, "%s: code %d, %q, %d opens", row.name, code, reply, root.acquired)
		testing.expectf(t, !os.exists(layout.database), "%s: a catalog was created", row.name)
		return
	}
	testing.expectf(t, code == 0 && root.acquired == 1, "%s: code %d, %d opens", row.name, code, root.acquired)
	access, owner, opened := open_import_root(&root, .Existing)
	if !testing.expectf(t, opened, "%s: the catalog did not reopen", row.name) {return}
	defer catalog_close_root(access.root)
	defer _ = catalog.close(&owner)
	for id in row.stored {
		testing.expectf(t, strings.contains(reply, fmt.tprintf(`"%s"`, id)), "%s: %q lacks %s", row.name, reply, id)
		_, err := catalog.registry_detail(&owner, workflow_cli_caller({verb = .Export}), id, true, virtual.arena_allocator(&arena))
		testing.expectf(t, err == .None, "%s: %s is not stored: %v", row.name, id, err)
	}
}

// A refused array, diagnostic or path copy imports nothing, also when a valid
// source was found before the refusal. The healthy rows are the controls.
@(private = "file")
refused_imports_change_nothing :: proc(t: ^testing.T, directory: string) {
	unsafe_import_paths_write_nothing(t, directory)
	sources, prepared := prepare_sources(directory, context.temp_allocator)
	if !testing.expect(t, prepared) {
		return
	}
	single, mixed, both := sources.single, sources.mixed, sources.both

	// The entries, then the records.
	for name, refuse in ([]string{"array-0", "array-1"}) {
		run_import_case(t, directory, {name, single, "workflow_import", refuse, "cannot hold the import sources", nil})
	}
	run_import_case(t, directory, {"one", single, "", -1, "", {"demo"}})

	run_import_case(t, directory, {"symlink", mixed, "", -1, sources.symlink, nil})
	run_import_case(t, directory, {"diagnostic", mixed, "diagnose", 0, "not enough memory to import", nil})
	// The kept selection, then the path of each of the two sources.
	for name, refuse in ([]string{"kept", "path-a", "path-b"}) {
		run_import_case(t, directory, {name, both, "scan_directory", refuse, "not enough memory to import", nil})
	}
	run_import_case(t, directory, {"kept-mixed", mixed, "scan_directory", 0, "not enough memory to import", nil})
	// The path the diagnostic names.
	run_import_case(t, directory, {"fault-path", mixed, "fault_refusal", 0, "not enough memory to import", nil})
	run_import_case(t, directory, {"two", both, "", -1, "", {"demo", "demo2"}})
}

@(private = "file")
Copy_Step :: enum u8 {Finish, Close, Release_Store, Release_Config}

// One command run in this process. Everything it prints goes to the two builders
// of the run, so no descriptor is redirected and nothing is forked.
@(private = "file")
Copy_Run :: struct {
	root:          Import_Root,
	args:          []string, // lifetime: the storage of the test, outlives the command
	failing:       bit_set[Copy_Step], // releases that report an error after releasing
	retain:        bool, // the owner close is asked to answer Retained
	refuse_root:   bool, // the folders cannot be acquired
	unclean:       bool, // the publisher refuses at its Committed point
	expected:      []Copy_Step,
	// Written by the command.
	verified:      catalog.Verified_Root,
	kept:          catalog.Owner, // the retained owner, moved out of the command
	transferred:   bool, // kept and verified are the fixture's to release
	steps:         [8]Copy_Step,
	count:         int,
	hits:          bit_set[Copy_Step],
	consumed:      bool,
	out, err:      strings.Builder,
	truncated:     bool,
	said:          bool,
	steps_at_say:  int, // releases begun before the first byte was printed
	// History reads of the ownership proof, counted and damaged.
	reads:         [Copy_Read]int,
	refuse:        Maybe(Copy_Read), // fails this read with refuse_with
	refuse_with:   catalog.Error,
	exhaust:       Maybe(Copy_Read), // this read gets no memory
}

@(private = "file")
no_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(private = "file")
copy_step :: proc(run: ^Copy_Run, step: Copy_Step) {
	if run.count < len(run.steps) {run.steps[run.count] = step}
	run.count += 1
}

@(private = "file")
copy_host :: proc(run: ^Copy_Run) -> Copy_Host {
	return {
		data = run,
		root = proc(data: rawptr) -> (catalog.Verified_Root, bool) {
			run := (^Copy_Run)(data)
			if run.refuse_root {return {}, false}
			verified, ok := verified_import_root(run.root)
			run.verified = verified
			return verified, ok
		},
		finish = proc(data: rawptr, selection: ^catalog.Selection) -> catalog.Error {
			copy_step((^Copy_Run)(data), .Finish)
			return catalog.finish(selection)
		},
		close = proc(data: rawptr, owner: ^catalog.Owner) -> catalog.Close_State {
			run := (^Copy_Run)(data)
			copy_step(run, .Close)
			if run.retain && owner.db != nil {
				// The owner lives in the frame of the command: move it here, so
				// that it can be fenced against and released afterwards.
				run.kept = owner^
				owner^ = {writer_fd = -1, candidate_fd = -1}
				run.transferred = true
				return .Retained
			}
			state, _ := catalog.close_checked(owner)
			run.consumed = owner.db == nil
			return state
		},
		release = proc(fd: i32, data: rawptr) -> bool {
			run := (^Copy_Run)(data)
			step := Copy_Step.Release_Store if fd == run.verified.store_fd else Copy_Step.Release_Config
			copy_step(run, step)
			released := posix.close(posix.FD(fd)) == .OK
			if step not_in run.failing {return released}
			if released {run.hits += {step}}
			return false
		},
		observe = proc(data: rawptr, point: publisher.Point) -> bool {
			return !((^Copy_Run)(data).unclean && point == .Committed)
		},
		history = proc(data: rawptr, step: Copy_Read, a: mem.Allocator) -> (mem.Allocator, catalog.Error) {
			run := (^Copy_Run)(data)
			run.reads[step] += 1
			if at, set := run.refuse.?; set && at == step {return a, run.refuse_with}
			if at, set := run.exhaust.?; set && at == step {return mem.Allocator{procedure = no_memory}, .None}
			return a, .None
		},
		say = proc(data: rawptr, stream: pdfcli.Stream, text: string) -> bool {
			run := (^Copy_Run)(data)
			if !run.said {run.said, run.steps_at_say = true, run.count}
			target := &run.out if stream == .Out else &run.err
			whole := strings.write_string(target, text) == len(text)
			run.truncated ||= !whole
			return whole
		},
	}
}

@(private = "file")
copy_counters_hold :: proc(run: ^Copy_Run) -> bool {
	if run.count != len(run.expected) || run.count > len(run.steps) {return false}
	for step, i in run.expected {
		if run.steps[i] != step {return false}
	}
	if run.hits != run.failing {return false}
	if !run.retain {
		closes := false
		for step in run.expected {closes |= step == .Close}
		return !closes || run.consumed
	}
	// Without a transfer the saved numbers name nothing that may be touched.
	if !run.transferred {return false}
	// The retained owner still fences its catalog and both folders are open.
	st: posix.stat_t
	if posix.fstat(posix.FD(run.verified.store_fd), &st) != .OK || posix.fstat(posix.FD(run.verified.config_fd), &st) != .OK {
		return false
	}
	second, ok := verified_import_root(run.root)
	if !ok {return false}
	probe, err := catalog.open(second, .Existing, context.allocator)
	if err != .None {
		// A failed open takes nothing over.
		return probe_refused(second, err, catalog_release_folder, nil)
	}
	// The fence did not hold. The owner goes first, and a retained one keeps
	// its folders until the process ends.
	state, _ := catalog.close_checked(&probe)
	if state != .Retained {catalog_close_root(second)}
	return false
}

// The fence held: the probe folders were released, each distinct one once, and
// the open was refused for the lock. The folders are released whatever err says.
@(private = "file")
probe_refused :: proc(folders: catalog.Verified_Root, err: catalog.Error, release: proc(fd: i32, data: rawptr) -> bool, data: rawptr) -> bool {
	released := catalog_close_root_with(folders, release, data)
	return released && (err == .Busy || err == .In_Use)
}

// The verdict of the probe with made up folders and recorded releases.
@(private = "file")
probe_verdict_needs_a_clean_release :: proc(t: ^testing.T) {
	STORE, CONFIG :: 101, 102
	Case :: struct {
		err:         catalog.Error,
		fail_at:     int, // the release that fails, 1 based, 0 for none
		same_folder: bool,
		held:        bool,
		releases:    int,
	}
	for c, index in ([]Case{
		{.Busy, 0, false, true, 2},
		{.In_Use, 0, false, true, 2},
		{.Busy, 1, false, false, 2},
		{.Busy, 2, false, false, 2},
		{.In_Use, 1, false, false, 2},
		{.In_Use, 2, false, false, 2},
		{.Missing, 0, false, false, 2},
		{.Busy, 0, true, true, 1},
	}) {
		record := Cleanup_Record{fail_at = c.fail_at}
		config := i32(STORE if c.same_folder else CONFIG)
		held := probe_refused({store_fd = STORE, config_fd = config}, c.err, recorded_transfer(&record).release, &record)
		testing.expectf(t, held == c.held, "probe %d: verdict %v", index, held)
		testing.expectf(t, record.count == c.releases && c.fail_at <= record.count, "probe %d: %d releases", index, record.count)
		testing.expectf(t, record.folders[0] == STORE && (c.releases == 1 || record.folders[1] == CONFIG), "probe %d: order", index)
	}
}

// How the fixture releases what a run transferred to it.
@(private = "file")
Copy_Transfer_Host :: struct {
	data:    rawptr, // lifetime: owned by the caller of release_transferred
	close:   proc(data: rawptr, owner: ^catalog.Owner) -> catalog.Close_State,
	release: proc(fd: i32, data: rawptr) -> bool,
}

@(private = "file")
REAL_TRANSFER :: Copy_Transfer_Host {
	close = proc(data: rawptr, owner: ^catalog.Owner) -> catalog.Close_State {
		state, _ := catalog.close_checked(owner)
		return state
	},
	release = catalog_release_folder,
}

// The transferred owner, then each distinct folder once. A retained owner keeps
// everything. Any other close consumes it, so both folders are attempted and
// nothing is retried. True only when every release succeeded.
@(private = "file")
release_transferred :: proc(run: ^Copy_Run, host: Copy_Transfer_Host) -> bool {
	if !run.transferred {return false}
	state := host.close(host.data, &run.kept)
	if state == .Retained {return false}
	folders := run.verified
	run.transferred = false
	run.verified = {store_fd = -1, config_fd = -1}
	released := catalog_close_root_with(folders, host.release, host.data)
	return state == .Closed && released
}

// The catalog opens and closes again, releasing owner before folders.
@(private = "file")
reopens_cleanly :: proc(root: Import_Root) -> bool {
	again, ok := verified_import_root(root)
	if !ok {return false}
	owner, err := catalog.open(again, .Existing, context.allocator)
	if err != .None {
		catalog_close_root(again)
		return false
	}
	state, _ := catalog.close_checked(&owner)
	if state == .Retained {return false}
	folders := catalog_close_root_checked(again)
	return state == .Closed && folders
}

// Answers for the owner close and the folder releases and touches neither, so
// its handles can be made up.
@(private = "file")
Cleanup_Record :: struct {
	state:         catalog.Close_State,
	fail_at:       int, // the folder release that fails, 1 based, 0 for none
	closes, count: int,
	folders:       [4]i32,
}

@(private = "file")
recorded_transfer :: proc(record: ^Cleanup_Record) -> Copy_Transfer_Host {
	return {
		data = record,
		close = proc(data: rawptr, owner: ^catalog.Owner) -> catalog.Close_State {
			record := (^Cleanup_Record)(data)
			record.closes += 1
			return record.state
		},
		release = proc(fd: i32, data: rawptr) -> bool {
			record := (^Cleanup_Record)(data)
			if record.count < len(record.folders) {record.folders[record.count] = fd}
			record.count += 1
			return record.count != record.fail_at
		},
	}
}

// The command with its output kept in the run.
@(private = "file")
run_copy_command :: proc(t: ^testing.T, run: ^Copy_Run, a: mem.Allocator) -> (code: int, ran: bool) {
	out_builder, out_built := strings.builder_make_len_cap(0, 4096, a)
	err_builder, err_built := strings.builder_make_len_cap(0, 4096, a)
	if !testing.expect(t, out_built == nil && err_built == nil) {return}
	run.out, run.err = out_builder, err_builder
	previous := context.allocator
	context.allocator = a
	code = workflow_copy_run("checkout", run.args, copy_host(run))
	context.allocator = previous
	return code, true
}

// A retention that was asked for but never happened releases nothing here.
@(private = "file")
missing_transfer_releases_nothing :: proc(t: ^testing.T, root, unopened: Import_Root, destination: string, a: mem.Allocator) {
	storage := [3]string{"demo", "--destination", destination}
	Case :: struct {
		refuse_root: bool,
		root:        Import_Root,
		expected:    []Copy_Step,
	}
	for c, index in ([]Case{
		{true, root, {}},
		{false, unopened, {.Release_Store, .Release_Config}},
		// A wrong step sequence changes the verdict, not the cleanup decision.
		{false, unopened, {.Finish}},
	}) {
		run := Copy_Run{root = c.root, args = storage[:], retain = true, refuse_root = c.refuse_root, expected = c.expected}
		code, ran := run_copy_command(t, &run, a)
		if !ran {return}
		testing.expectf(t, code != 0, "case %d: exit %d", index, code)
		testing.expectf(t, !run.transferred && !copy_counters_hold(&run), "case %d: a transfer was assumed", index)
		record := Cleanup_Record{state = .Closed}
		testing.expectf(t, !release_transferred(&run, recorded_transfer(&record)), "case %d: verdict", index)
		testing.expectf(t, record.closes == 0 && record.count == 0, "case %d: %d closes, %d releases", index, record.closes, record.count)
		// The command released each folder it acquired exactly once.
		testing.expectf(t, run.count == (0 if c.refuse_root else 2), "case %d: %d command releases", index, run.count)
		if !c.refuse_root {
			testing.expectf(t, run.steps[0] == .Release_Store && run.steps[1] == .Release_Config, "case %d: order", index)
		}
	}
}

@(private = "file")
IMPORT_SECOND_REVISION :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"two"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
Found :: enum u8 {Current, Older, Changed, Extra_Entry, Other_Name, Folder, Executable}

// A destination of the given shape, private to this user as a bundle must be.
@(private = "file")
place_destination :: proc(destination: string, found: Found, a: mem.Allocator) -> bool {
	folder := c_of(destination, a) or_return
	if !setup_mkdir({}, folder) {return false}
	leaf := "other.json" if found == .Other_Name else "workflow.json"
	path := child_of(destination, leaf, a) or_return
	path_c := c_of(path, a) or_return
	if found == .Folder {return setup_mkdir({}, path_c)}
	text := IMPORT_SOURCE
	#partial switch found {
	case .Current: text = IMPORT_SECOND_REVISION
	case .Changed: text, _ = strings.replace(IMPORT_SOURCE, `"one"`, `"own"`, 1, a)
	}
	mode := posix.mode_t{.IRUSR, .IWUSR}
	if found == .Executable {mode += {.IXUSR}}
	if !setup_write({}, path, text) || posix.chmod(path_c, mode) != .OK {return false}
	if found != .Extra_Entry {return true}
	extra := child_of(destination, "notes.txt", a) or_return
	extra_c := c_of(extra, a) or_return
	return setup_write({}, extra, "mine") && posix.chmod(extra_c, {.IRUSR, .IWUSR}) == .OK
}

// Which destinations are owned after the source moved to a second revision, and
// what history is read to find out. A read that fails proves nothing: it is not
// a foreign verdict and nothing is published.
@(private = "file")
copy_history_is_proven :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	home, made := private_fixture_dir(os.get_env_alloc("TMPDIR", a), "noko-copy-history.XXXXXX", a)
	if !testing.expect(t, made) {return}
	layout, prepared := prepare_case(home, "history", a)
	if !testing.expect(t, prepared) {return}
	source, source_ok := child_of(home, "demo.json", a)
	parent, parent_ok := child_of(home, "out", a)
	if !testing.expect(t, source_ok && parent_ok) {return}
	parent_c, parent_copied := c_of(parent, a)
	if !testing.expect(t, parent_copied) {return}
	if !testing.expect(t, setup_write({}, source, IMPORT_SOURCE) && setup_mkdir({}, parent_c)) {return}

	root := Import_Root{config = layout.config, store = layout.store}
	paths := [1]string{source}
	result := workflow_import({verb = .Import, paths = paths[:], output = .Json}, a, {acquire = acquire_import_root, data = &root})
	diagnostic, imported := result.diagnostic, result.code
	if !testing.expectf(t, imported == 0, "import: %d %q", imported, diagnostic) {return}
	{
		access, owner, opened := open_import_root(&root, .Existing)
		if !testing.expect(t, opened) {return}
		defer catalog_close_root(access.root)
		defer testing.expect(t, catalog.close(&owner) == .None)
		items := [1]catalog.Change_Item{{id = "demo", bytes = transmute([]u8)string(IMPORT_SECOND_REVISION)}}
		items[0].expected = catalog.Snapshot{authority = owner.root.authority, id = "demo", sequence = 1}
		receipt, updated := catalog.apply(&owner, catalog.Caller{principal = "local", author = true}, {0 = 9},
			catalog.Change{intent = .Update, items = items[:], reason = "second"}, a)
		if !testing.expect_value(t, updated, catalog.Error.None) {return}
		release_receipt(&receipt)
	}

	FOREIGN :: "destination is not an owned workflow bundle\n"
	UNCHANGED :: "publication failed and the destination is unchanged\n"
	EXHAUSTED :: "out of memory\n"
	Row :: struct {
		leaf:       string,
		found:      Found,
		refuse:     Maybe(Copy_Read),
		error:      catalog.Error,
		exhaust:    Maybe(Copy_Read),
		diagnostic: string, // empty when the second revision is published
		consults:   bool,
	}
	rows := []Row{
		{leaf = "current", found = .Current},
		{leaf = "older", found = .Older, consults = true},
		{leaf = "changed", found = .Changed, diagnostic = FOREIGN, consults = true},
		{leaf = "extra", found = .Extra_Entry, diagnostic = FOREIGN},
		{leaf = "name", found = .Other_Name, diagnostic = FOREIGN},
		{leaf = "folder", found = .Folder, diagnostic = FOREIGN},
		{leaf = "mode", found = .Executable, diagnostic = FOREIGN},
		{leaf = "page", found = .Older, refuse = .Page, error = .Busy, diagnostic = UNCHANGED, consults = true},
		{leaf = "detail", found = .Older, refuse = .Detail, error = .Corrupt, diagnostic = UNCHANGED, consults = true},
		{leaf = "page-memory", found = .Older, exhaust = .Page, diagnostic = EXHAUSTED, consults = true},
		{leaf = "detail-memory", found = .Older, refuse = .Detail, error = .Out_Of_Memory, diagnostic = EXHAUSTED, consults = true},
		{leaf = "render-memory", found = .Older, exhaust = .Render, diagnostic = EXHAUSTED, consults = true},
	}
	for row in rows {
		destination, joined := child_of(parent, row.leaf, a)
		if !testing.expect(t, joined && place_destination(destination, row.found, a)) {return}
		bundle, bundle_ok := child_of(destination, "other.json" if row.found == .Other_Name else "workflow.json", a)
		if !testing.expect(t, bundle_ok) {return}
		before, _ := os.read_entire_file(bundle, a)
		storage := [4]string{"demo", "--destination", destination, "--overwrite"}
		run := Copy_Run{root = root, args = storage[:], refuse = row.refuse, refuse_with = row.error, exhaust = row.exhaust}
		code, ran := run_copy_command(t, &run, a)
		if !ran {return}
		said := strings.to_string(run.err)
		testing.expectf(t, said == row.diagnostic && code == (0 if row.diagnostic == "" else 1), "%s: %d %q", row.leaf, code, said)
		consulted := run.reads[.Page] + run.reads[.Detail] + run.reads[.Render]
		testing.expectf(t, (consulted > 0) == row.consults, "%s: %d history reads", row.leaf, consulted)
		after, _ := os.read_entire_file(bundle, a)
		want := IMPORT_SECOND_REVISION if row.diagnostic == "" else string(before)
		testing.expectf(t, string(after) == want, "%s: the destination", row.leaf)
	}
}

@(private = "file")
transferred_owner_is_released_once :: proc(t: ^testing.T) {
	STORE, CONFIG :: 101, 102
	Case :: struct {
		state:       catalog.Close_State,
		fail_first:  bool,
		same_folder: bool,
		clean:       bool,
		releases:    int,
	}
	for c, index in ([]Case{
		{.Closed, false, false, true, 2},
		{.Cleanup_Failed, false, false, false, 2},
		{.Closed, true, false, false, 2},
		{.Closed, false, true, true, 1},
	}) {
		config := i32(STORE if c.same_folder else CONFIG)
		run := Copy_Run{transferred = true, verified = {store_fd = STORE, config_fd = config}}
		record := Cleanup_Record{state = .Retained, fail_at = 1 if c.fail_first else 0}
		host := recorded_transfer(&record)
		testing.expectf(t, !release_transferred(&run, host) && run.transferred, "case %d: retained", index)
		testing.expectf(t, record.closes == 1 && record.count == 0, "case %d: %d folders released while retained", index, record.count)

		record.state = c.state
		testing.expectf(t, release_transferred(&run, host) == c.clean, "case %d: verdict", index)
		testing.expectf(t, record.closes == 2 && record.count == c.releases, "case %d: %d closes, %d releases", index, record.closes, record.count)
		testing.expectf(t, record.folders[0] == STORE && (c.releases == 1 || record.folders[1] == CONFIG), "case %d: order", index)

		testing.expectf(t, !release_transferred(&run, host) && !run.transferred, "case %d: repeated", index)
		testing.expectf(t, record.closes == 2 && record.count == c.releases, "case %d: released again", index)
	}
}

// The parts in one string of exactly their length. A refused or cut short join
// gives nothing, so it can never match an empty output by accident.
@(private = "file")
exact_join :: proc(parts: []string, a: mem.Allocator) -> (string, bool) {
	total := 0
	for part in parts {total += len(part)}
	out, err := strings.concatenate(parts, a)
	if err != nil || len(out) != total || total == 0 {return "", false}
	return out, true
}

// The stage name prefix of the publisher for leaf: FNV-1a of the name.
@(private = "file")
stale_stage :: proc(leaf: string) -> string {
	hash: u64 = 0xcbf29ce484222325
	for i in 0 ..< len(leaf) {
		hash = (hash ~ u64(leaf[i])) * 0x100000001b3
	}
	return fmt.tprintf(".noko-copy-%016x-stale", hash)
}

@(test)
workflow_copy_cleanup_failures_are_diagnosed_once :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	home, made := private_fixture_dir(os.get_env_alloc("TMPDIR", a), "noko-copy-release.XXXXXX", a)
	if !testing.expect(t, made) {return}
	layout, prepared := prepare_case(home, "release", a)
	if !testing.expect(t, prepared) {return}
	empty, prepared_empty := prepare_case(home, "empty", a)
	if !testing.expect(t, prepared_empty) {return}
	source, source_ok := child_of(home, "demo.json", a)
	parent, parent_ok := child_of(home, "out", a)
	if !testing.expect(t, source_ok && parent_ok) {return}
	parent_c, parent_copied := c_of(parent, a)
	if !testing.expect(t, parent_copied) {return}
	if !testing.expect(t, setup_write({}, source, IMPORT_SOURCE) && setup_mkdir({}, parent_c)) {return}

	catalog_root := Import_Root{config = layout.config, store = layout.store}
	paths := [1]string{source}
	result := workflow_import({verb = .Import, paths = paths[:], output = .Json}, a, {acquire = acquire_import_root, data = &catalog_root})
	diagnostic, imported := result.diagnostic, result.code
	if !testing.expectf(t, imported == 0, "import: %d %q", imported, diagnostic) {return}

	ALL := []Copy_Step{.Finish, .Close, .Release_Store, .Release_Config}
	Row :: struct {
		leaf, source:            string,
		failing:                 bit_set[Copy_Step],
		retain, unclean, remnant: bool,
		empty:                   bool, // a catalog that cannot open
		no_render:               bool, // the rendered bytes are refused, after selection
		code:                    int,  // -1 for any refusal
		printed:                 bool, // stdout holds the destination
		diagnostic:              string, // {} stands for the destination
		expected:                []Copy_Step,
	}
	PUBLISHED_UNCLEAN :: "published {} but catalog cleanup failed\n"
	EXISTS :: "destination already exists; use --overwrite\n"
	CLEANUP :: "catalog cleanup failed\n"
	rows := []Row{
		{leaf = "clean", printed = true, expected = ALL},
		{leaf = "store", failing = {.Release_Store}, code = 1, diagnostic = PUBLISHED_UNCLEAN, expected = ALL},
		{leaf = "config", failing = {.Release_Config}, code = 1, diagnostic = PUBLISHED_UNCLEAN, expected = ALL},
		{leaf = "both", failing = {.Release_Store, .Release_Config}, code = 1, diagnostic = PUBLISHED_UNCLEAN, expected = ALL},
		{leaf = "retained", retain = true, code = 1, diagnostic = PUBLISHED_UNCLEAN, expected = {.Finish, .Close}},
		{leaf = "clean", code = 1, diagnostic = EXISTS, expected = ALL},
		{leaf = "clean", failing = {.Release_Config}, code = 1, diagnostic = EXISTS + CLEANUP, expected = ALL},
		{leaf = "absent", source = "missing", code = 1, diagnostic = "unknown workflow 'missing'\n", expected = {.Close, .Release_Store, .Release_Config}},
		{leaf = "absent", source = "missing", failing = {.Release_Store}, code = 1, diagnostic = "unknown workflow 'missing'\n" + CLEANUP, expected = {.Close, .Release_Store, .Release_Config}},
		{leaf = "unopened", empty = true, code = -1, expected = {.Release_Store, .Release_Config}},
		{leaf = "recover", remnant = true, failing = {.Release_Config}, code = 1, expected = ALL},
		{leaf = "unclean", unclean = true, failing = {.Release_Store}, code = 1, expected = ALL},
		{leaf = "unrendered", no_render = true, code = 1, diagnostic = "workflow definition identity cannot be proven\n", expected = ALL},
	}
	for row, index in rows {
		destination, joined := child_of(parent, row.leaf, a)
		if !testing.expect(t, joined) {return}
		stale := ""
		if row.remnant {
			name := stale_stage(row.leaf)
			// ".noko-copy-", sixteen hex digits and "-stale".
			if !testing.expect_value(t, len(name), 33) {return}
			stale, joined = child_of(parent, name, a)
			if !testing.expect(t, joined) {return}
			stale_c, copied := c_of(stale, a)
			if !testing.expect(t, copied && setup_mkdir({}, stale_c)) {return}
		}
		storage := [5]string{"demo", "--destination", destination, "--source", row.source}
		args := storage[:5 if row.source != "" else 3]
		for arg in args {
			if !testing.expectf(t, arg != "", "row %d: an argument is missing", index) {return}
		}
		run := Copy_Run {
			root = {config = empty.config, store = empty.store} if row.empty else catalog_root,
			args = args,
			failing = row.failing,
			retain = row.retain,
			unclean = row.unclean,
			expected = row.expected,
		}
		fail := Array_Fail{backing = a, procedure = "render", refuse = 0 if row.no_render else -1}
		code, ran := run_copy_command(t, &run, mem.Allocator{procedure = array_fail_proc, data = &fail})
		if !ran {return}
		testing.expectf(t, !row.no_render || fail.seen > 0, "row %d: the fault was not reached", index)
		// Nothing is printed while the catalog is still held.
		testing.expectf(t, !run.said || run.steps_at_say == len(row.expected), "row %d: printed after %d releases", index, run.steps_at_say)
		held_up := copy_counters_hold(&run)
		// Every actual transfer is released, whatever else went wrong.
		if run.transferred {
			clean := release_transferred(&run, REAL_TRANSFER)
			testing.expectf(t, clean && reopens_cleanly(run.root), "row %d: the retained owner was not released", index)
		}
		testing.expectf(t, held_up, "row %d: releases", index)
		testing.expectf(t, !run.truncated, "row %d: output was cut short", index)
		testing.expectf(t, code == row.code if row.code >= 0 else code != 0 && code < 125, "row %d: exit %d", index, code)
		printed, said := strings.to_string(run.out), strings.to_string(run.err)
		line, line_ok := exact_join({destination, "\n"}, a)
		if !testing.expect(t, line_ok) {return}
		testing.expectf(t, printed == (line if row.printed else ""), "row %d: stdout %q", index, printed)
		if row.remnant {
			want, want_ok := exact_join({"recovery required: inspect ", stale, "\n", CLEANUP}, a)
			testing.expectf(t, want_ok && said == want, "row %d: stderr %q", index, said)
		} else if row.unclean {
			prefix, prefix_ok := exact_join({"published ", destination, " but cleanup is incomplete at ", parent, "/.noko-copy-"}, a)
			testing.expectf(t, prefix_ok && strings.has_prefix(said, prefix) && strings.has_suffix(said, "\n" + CLEANUP), "row %d: stderr %q", index, said)
		} else if row.empty {
			testing.expectf(t, strings.has_suffix(said, "\n") && len(said) > 1, "row %d: stderr %q", index, said)
		} else if row.diagnostic == "" {
			testing.expectf(t, said == "", "row %d: stderr %q", index, said)
		} else {
			at := strings.index(row.diagnostic, "{}")
			want, want_ok := row.diagnostic, true
			if at >= 0 {want, want_ok = exact_join({row.diagnostic[:at], destination, row.diagnostic[at + 2:]}, a)}
			testing.expectf(t, want_ok && said == want, "row %d: stderr %q", index, said)
		}
		// Committed bytes stay, whatever cleanup reported.
		if row.printed || row.diagnostic == PUBLISHED_UNCLEAN || row.unclean {
			bundle, bundle_ok := child_of(destination, "workflow.json", a)
			if !testing.expect(t, bundle_ok) {return}
			held, read_error := os.read_entire_file(bundle, a)
			testing.expectf(t, read_error == nil && string(held) == IMPORT_SOURCE, "row %d: bundle", index)
		}
	}

	refused_destination, refused_joined := child_of(parent, "refused", a)
	if !testing.expect(t, refused_joined) {return}
	missing_transfer_releases_nothing(t, catalog_root, {config = empty.config, store = empty.store}, refused_destination, a)
	transferred_owner_is_released_once(t)
	probe_verdict_needs_a_clean_release(t)
	copy_history_is_proven(t)
}

// Releases for real. The call numbered close_at, or every stream release when
// streams is set, then reports an error.
@(private = "file")
Walk_Fault :: struct {
	close_at: int, // 1 based, 0 refuses none
	streams:  bool,
	closes:   int,
	listings: int,
	closed:   [64]i32,
}

@(private = "file")
fault_walk_close :: proc(data: rawptr, fd: i32) -> bool {
	f := (^Walk_Fault)(data)
	if f.closes < len(f.closed) {f.closed[f.closes] = fd}
	f.closes += 1
	released := posix.close(posix.FD(fd)) == .OK
	return released && f.closes != f.close_at
}

@(private = "file")
fault_walk_closedir :: proc(data: rawptr, handle: posix.DIR) -> bool {
	f := (^Walk_Fault)(data)
	f.listings += 1
	released := posix.closedir(handle) == .OK
	return released && !f.streams
}

@(private = "file")
refuse_walk :: proc(fault: ^Walk_Fault) {
	walk_release = {fault, fault_walk_close, fault_walk_closedir, nil}
}

// Each join and C copy of the walk fixture is refused alone, then each step on
// disk fails. Nothing is written and nothing later runs.
@(private = "file")
unsafe_walk_paths_write_nothing :: proc(t: ^testing.T, tmp, inside: string) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	for site in ([]string{"child_of", "c_of", "private_fixture_dir"}) {
		// One ordinal is not enough to see a clean run, so it must not pass.
		testing.expectf(t, !sweep_passed(sweep_walk(a, tmp, inside, site, 1)), "%s: a sweep without a clean run passed", site)
		swept := sweep_walk(a, tmp, inside, site, 64)
		testing.expectf(t, sweep_passed(swept), "%s: %v", site, swept)
	}
	for step in 1 ..= 4 {
		log := Setup_Log{inside = inside, fail = step}
		testing.expectf(t, !setup_walk(tmp, a, &log), "step %d was accepted", step)
		testing.expect_value(t, log.temporaries + log.writes, step)
	}
}

@(private = "file")
setup_walk :: proc(tmp: string, a: mem.Allocator, log: ^Setup_Log) -> bool {
	home := private_fixture_dir(tmp, "noko-walk.XXXXXX", a, logging_disk(log)) or_return
	_ = prepare_walk(home, a, logging_disk(log)) or_return
	return true
}

// A sweep refuses one allocation of a site after another until a run meets none.
@(private = "file")
Sweep :: struct {
	refused: int,
	cleared: bool, // a run with nothing refused wrote exactly what it should
	broken:  bool, // a refused run wrote, or succeeded
}

@(private = "file")
sweep_passed :: proc(s: Sweep) -> bool {
	return s.refused > 0 && s.cleared && !s.broken
}

@(private = "file")
sweep_walk :: proc(a: mem.Allocator, tmp, inside, site: string, budget: int) -> (out: Sweep) {
	for ordinal in 0 ..< budget {
		fail := Array_Fail{backing = a, procedure = site, refuse = ordinal}
		log := Setup_Log{inside = inside}
		ok := setup_walk(tmp, {procedure = array_fail_proc, data = &fail}, &log)
		if fail.seen <= ordinal {
			// One template and three writes, all inside.
			out.cleared = ok && log.temporaries == 1 && log.writes == 3 && log.escaped == 0
			return
		}
		out.refused += 1
		// The template is refused before any directory is made.
		if ok || log.writes != 0 || log.escaped != 0 || (site == "private_fixture_dir" && log.temporaries != 0) {
			out.broken = true
		}
	}
	return
}

@(test)
walk_and_listing_release_errors_refuse_the_import :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	tmp := os.get_env_alloc("TMPDIR", a)
	home, made := private_fixture_dir(tmp, "noko-walk.XXXXXX", a)
	if !testing.expect(t, made) {return}
	unsafe_walk_paths_write_nothing(t, tmp, home[:strings.last_index_byte(home, '/')])
	walk, prepared := prepare_walk(home, a)
	if !testing.expect(t, prepared) {return}
	nested, leaf := walk.nested, walk.leaf
	defer walk_release = {}

	// How many releases a clean walk makes, one per parent.
	clean: Walk_Fault
	refuse_walk(&clean)
	fd, _, ok := open_leaf_parent(leaf, a)
	if !testing.expect(t, ok) {return}
	testing.expect(t, posix.close(posix.FD(fd)) == .OK)
	// Each fault below records one release more, so there must be room for it.
	if !testing.expect(t, clean.closes > 0 && clean.closes < len(clean.closed)) {return}

	for at in 1 ..= clean.closes {
		fault := Walk_Fault{close_at = at}
		refuse_walk(&fault)
		refused, name, walked := open_leaf_parent(leaf, a)
		testing.expect(t, !walked && refused == -1 && name == nil)
		// The parent that failed and the child already opened, each once.
		testing.expect_value(t, fault.closes, at + 1)
		for released in fault.closed[:min(fault.closes, len(fault.closed))] {
			st: posix.stat_t
			testing.expect(t, posix.fstat(posix.FD(released), &st) != .OK)
		}
	}

	walk_release = {}
	directory := i32(posix.open(walk.nested_c, {.DIRECTORY, .CLOEXEC}))
	if !testing.expect(t, directory >= 0) {return}
	defer posix.close(posix.FD(directory))
	names, listed := entry_names(directory, a)
	testing.expect(t, listed && len(names) == 2 && names[0] == "a.json" && names[1] == "b.json")
	broken := Walk_Fault{streams = true}
	refuse_walk(&broken)
	names, listed = entry_names(directory, a)
	testing.expect(t, !listed && names == nil)
	testing.expect_value(t, broken.listings, 1)
	st: posix.stat_t
	testing.expect(t, posix.fstat(posix.FD(directory), &st) == .OK)

	// Neither failure reaches the catalog.
	root: Import_Root
	for fault in ([]Walk_Fault{{close_at = 1}, {streams = true}}) {
		injected := fault
		refuse_walk(&injected)
		result := workflow_import({paths = []string{nested}}, a, {acquire = acquire_import_root, data = &root})
		reply, diagnostic, code := result.reply, result.diagnostic, result.code
		testing.expect_value(t, code, 1)
		testing.expect_value(t, reply, "")
		testing.expect(t, diagnostic != "")
		testing.expect_value(t, root.acquired, 0)
	}
}

// Keeps only the name "selected" and counts the rest.
@(private = "file")
Selection :: struct {
	allocator: mem.Allocator,
	visited:   int,
	stop_at:   int, // the visit that is refused, zero for none
	kept:      string,
}

@(private = "file")
select_entry :: proc(ctx: rawptr, name: string) -> bool {
	selection := (^Selection)(ctx)
	selection.visited += 1
	if selection.visited == selection.stop_at {return false}
	if name != "selected" {return true}
	kept, err := strings.clone(name, selection.allocator)
	selection.kept = kept
	return err == nil
}

@(private = "file")
Listing_Faults :: struct {
	releases:    int,
	fail_close:  bool,
	fail_read:   bool,
}

@(private = "file")
listing_close :: proc(data: rawptr, fd: i32) -> bool {
	return posix.close(posix.FD(fd)) == .OK
}

@(private = "file")
listing_closedir :: proc(data: rawptr, handle: posix.DIR) -> bool {
	faults := (^Listing_Faults)(data)
	faults.releases += 1
	released := posix.closedir(handle) == .OK
	return released && !faults.fail_close
}

@(private = "file")
listing_read_failed :: proc(data: rawptr) -> bool {
	return (^Listing_Faults)(data).fail_read
}

@(private = "file")
IGNORED_ENTRIES :: 100_000

@(test)
entry_visitor_streams_a_large_directory_with_one_release :: proc(t: ^testing.T) {
	base, have_base := os.lookup_env("TMPDIR", context.temp_allocator)
	if !have_base || base == "" {
		base = "/tmp"
	}
	made, made_error := os.make_directory_temp(base, "noko-visit-test-*", context.temp_allocator)
	if !testing.expect(t, made_error == nil) {return}
	defer os.remove_all(made)
	made_c, cloned := strings.clone_to_cstring(made, context.temp_allocator)
	if !testing.expect(t, cloned == nil) {return}
	directory := i32(posix.open(made_c, {.DIRECTORY, .CLOEXEC}))
	if !testing.expect(t, directory >= 0) {return}
	defer posix.close(posix.FD(directory))
	// Links are the cheapest entries to make, and none is ever followed.
	name: [32]u8
	for index in 0 ..< IGNORED_ENTRIES {
		name = {}
		fmt.bprintf(name[:len(name) - 1], "n%06d", index)
		if posix.symlinkat("nowhere", posix.FD(directory), cstring(raw_data(name[:]))) != .OK {
			testing.expectf(t, false, "entry %d was not made", index)
			return
		}
	}
	testing.expect(t, posix.symlinkat("nowhere", posix.FD(directory), "selected") == .OK)

	faults: Listing_Faults
	walk_release = {&faults, listing_close, listing_closedir, listing_read_failed}
	defer walk_release = {}

	// The live scratch is one kept name, whatever the directory holds.
	scratch: [64]u8
	arena: mem.Arena
	mem.arena_init(&arena, scratch[:])
	selection := Selection{allocator = mem.arena_allocator(&arena)}
	testing.expect(t, visit_entry_names(directory, select_entry, &selection))
	testing.expect_value(t, selection.visited, IGNORED_ENTRIES + 1)
	testing.expect_value(t, selection.kept, "selected")
	testing.expect_value(t, faults.releases, 1)

	refused := Selection{allocator = context.temp_allocator, stop_at = 3}
	faults = {}
	testing.expect(t, !visit_entry_names(directory, select_entry, &refused))
	testing.expect_value(t, refused.visited, 3)
	testing.expect_value(t, faults.releases, 1)

	// A failure after every entry was seen, then a release that reports one.
	for late in ([]Listing_Faults{{fail_read = true}, {fail_close = true}}) {
		faults = late
		all := Selection{allocator = context.temp_allocator}
		testing.expect(t, !visit_entry_names(directory, select_entry, &all))
		testing.expect_value(t, all.visited, IGNORED_ENTRIES + 1)
		testing.expect_value(t, faults.releases, 1)
	}

	// The selected name's own copy is refused.
	nothing: mem.Arena
	mem.arena_init(&nothing, scratch[:0])
	starved := Selection{allocator = mem.arena_allocator(&nothing)}
	faults = {}
	testing.expect(t, !visit_entry_names(directory, select_entry, &starved))
	testing.expect_value(t, faults.releases, 1)
}

@(test)
sorted_entry_names_survive_on_top_of_the_visitor :: proc(t: ^testing.T) {
	base, have_base := os.lookup_env("TMPDIR", context.temp_allocator)
	if !have_base || base == "" {
		base = "/tmp"
	}
	made, made_error := os.make_directory_temp(base, "noko-sorted-test-*", context.temp_allocator)
	if !testing.expect(t, made_error == nil) {return}
	defer os.remove_all(made)
	made_c, cloned := strings.clone_to_cstring(made, context.temp_allocator)
	if !testing.expect(t, cloned == nil) {return}
	directory := i32(posix.open(made_c, {.DIRECTORY, .CLOEXEC}))
	if !testing.expect(t, directory >= 0) {return}
	defer posix.close(posix.FD(directory))
	for name in ([]cstring{"c", "a", ".hidden", "b"}) {
		testing.expect(t, posix.symlinkat("nowhere", posix.FD(directory), name) == .OK)
	}
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	names, listed := entry_names(directory, virtual.arena_allocator(&arena))
	testing.expect(t, listed && len(names) == 4)
	if len(names) == 4 {
		testing.expect(t, names[0] == ".hidden" && names[1] == "a" && names[2] == "b" && names[3] == "c")
	}
}

// Every byte asked of it, which an arena holds until the import ends.
@(private = "file")
Held :: struct {
	backing: mem.Allocator,
	bytes:   int,
}

@(private = "file")
held_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	held := (^Held)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		held.bytes += size
	}
	return held.backing.procedure(held.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Room for nine kept names and the joins of one refusal, far below one byte per
// entry of the large listing.
@(private = "file")
HELD_LIMIT :: 64 * 1024

// Makes a directory below parent with the given empty files and dangling links.
@(private = "file")
listing_fixture :: proc(t: ^testing.T, parent, name: string, files: []string, links: []string = {}) -> (path: string, ok: bool) {
	path = child_of(parent, name, context.temp_allocator) or_return
	path_c := c_of(path, context.temp_allocator) or_return
	if !testing.expect(t, posix.mkdir(path_c, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return path, false}
	for file in files {
		full := child_of(path, file, context.temp_allocator) or_return
		full_c := c_of(full, context.temp_allocator) or_return
		fd := posix.open(full_c, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
		if !testing.expectf(t, fd >= 0, "%s was not made", file) {return path, false}
		posix.close(fd)
	}
	for link in links {
		full := child_of(path, link, context.temp_allocator) or_return
		full_c := c_of(full, context.temp_allocator) or_return
		if !testing.expect(t, posix.symlink("nowhere", full_c) == .OK) {return path, false}
	}
	return path, true
}

@(private = "file")
discovery_home :: proc(t: ^testing.T) -> (home: string, ok: bool) {
	tmp := os.get_env_alloc("TMPDIR", context.temp_allocator)
	home, ok = private_fixture_dir(tmp, "noko-discover.XXXXXX", context.temp_allocator)
	testing.expect(t, ok, "no private directory")
	return
}

// One discovery of path, with what it held.
@(private = "file")
discovered :: proc(a: mem.Allocator, path: string, sources: ^[dynamic]Source) -> (diagnostic: string, bytes: int) {
	held := Held{backing = a}
	diagnostic = discover("/", path, sources, mem.Allocator{held_proc, &held})
	return diagnostic, held.bytes
}

@(test)
import_discovery_holds_only_its_selection :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	home, made := discovery_home(t)
	if !made {return}
	defer os.remove_all(home)

	many, listed := listing_fixture(t, home, "many", {"selected.json"})
	if !listed {return}
	many_c, cloned := c_of(many, context.temp_allocator)
	if !testing.expect(t, cloned) {return}
	directory := posix.open(many_c, {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, directory >= 0) {return}
	defer posix.close(directory)
	name: [32]u8
	// Regular files without an extension are ignored, not refused.
	for index in 0 ..< IGNORED_ENTRIES {
		name = {}
		fmt.bprintf(name[:len(name) - 1], "n%06d", index)
		fd := posix.openat(directory, cstring(raw_data(name[:])), {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
		if !testing.expectf(t, fd >= 0, "entry %d was not made", index) {return}
		posix.close(fd)
	}
	sources := make([dynamic]Source)
	defer delete(sources)
	diagnostic, bytes := discovered(a, many, &sources)
	testing.expect_value(t, diagnostic, "")
	testing.expectf(t, bytes < HELD_LIMIT, "%d bytes held for one selection", bytes)
	selected := strings.concatenate({many, "/selected.json"}, context.temp_allocator)
	testing.expect(t, len(sources) == 1 && sources[0].name == selected && sources[0].file == selected)

	// A bundle with many extra entries, alone and below a directory.
	extras := make([dynamic]string, context.temp_allocator)
	append(&extras, "workflow.json")
	for index in 0 ..< 2000 {append(&extras, fmt.tprintf("x%06d", index))}
	append(&extras, "a-extra")
	outer, outer_made := listing_fixture(t, home, "outer", {})
	if !outer_made {return}
	bundle, bundle_made := listing_fixture(t, outer, "bundle", extras[:])
	if !bundle_made {return}
	expected := strings.concatenate({"failed importing '", bundle, "': the catalog cannot store 'a-extra'"}, context.temp_allocator)
	for path in ([2]string{bundle, outer}) {
		clear(&sources)
		refused, held := discovered(a, path, &sources)
		testing.expect_value(t, refused, expected)
		testing.expect_value(t, len(sources), 0)
		testing.expectf(t, held < HELD_LIMIT, "%d bytes held for a refused bundle", held)
	}
}

@(test)
import_discovery_refuses_the_first_failure_in_name_order :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	home, made := discovery_home(t)
	if !made {return}
	defer os.remove_all(home)

	// The directory order is the file system's own, so several failures of each
	// kind are listed beside sources.
	linked, linked_made := listing_fixture(t, home, "linked", {"z.toml", "m.yaml", "a.json"}, {"p-link", "k-link"})
	yaml, yaml_made := listing_fixture(t, home, "yaml", {"z.toml", "y.yml", "c.yaml", "a.json"}, {"k-link"})
	nested, nested_made := listing_fixture(t, home, "nested", {"z.toml", "a.json"}, {"k-link"})
	if !linked_made || !yaml_made || !nested_made {return}
	bundle, bundle_made := listing_fixture(t, nested, "b", {"y", "x", "workflow.json"})
	if !bundle_made {return}
	rows := [3][2]string {
		{linked, strings.concatenate({"import directory contains symlink: ", linked, "/k-link"}, context.temp_allocator)},
		{yaml, strings.concatenate({"failed importing '", yaml, "/c.yaml': only JSON workflow definitions are supported"}, context.temp_allocator)},
		{nested, strings.concatenate({"failed importing '", bundle, "': the catalog cannot store 'x'"}, context.temp_allocator)},
	}
	for row in rows {
		sources := make([dynamic]Source, context.temp_allocator)
		diagnostic, _ := discovered(a, row[0], &sources)
		testing.expect_value(t, diagnostic, row[1])
		testing.expect_value(t, len(sources), 0)
	}
}

@(test)
import_discovery_takes_eight_sources_and_refuses_nine :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	home, made := discovery_home(t)
	if !made {return}
	defer os.remove_all(home)

	TOO_MANY :: "workflow import accepts at most 8 workflows in one batch"
	NINE := [9]string{"s9.json", "s8.json", "s7.json", "s6.json", "s5.json", "s4.json", "s3.json", "s2.json", "s1.json"}
	rows := []struct {
		directory: string,
		files:     []string,
		failing:   string, // the entry the refusal names, or TOO_MANY, or empty
	} {
		{"eight", NINE[1:], ""},
		{"eight-then-bad", {"t.yaml", "s8.json", "s7.json", "s6.json", "s5.json", "s4.json", "s3.json", "s2.json", "s1.json"}, "t.yaml"},
		{"nine", NINE[:], TOO_MANY},
		{"nine-then-bad", {"t.yaml", "s9.json", "s8.json", "s7.json", "s6.json", "s5.json", "s4.json", "s3.json", "s2.json", "s1.json"}, TOO_MANY},
		// s8.json < s85.yaml < s9.json: the failure comes before the ninth source.
		{"bad-before-ninth", {"s9.json", "s85.yaml", "s8.json", "s7.json", "s6.json", "s5.json", "s4.json", "s3.json", "s2.json", "s1.json"}, "s85.yaml"},
	}
	for row in rows {
		path, listed := listing_fixture(t, home, row.directory, row.files)
		if !listed {return}
		sources := make([dynamic]Source, context.temp_allocator)
		diagnostic, _ := discovered(a, path, &sources)
		switch row.failing {
		case "":
			testing.expectf(t, diagnostic == "", "%s: %s", row.directory, diagnostic)
			testing.expect_value(t, len(sources), 8)
			for source, index in sources {
				testing.expect_value(t, source.name, fmt.tprintf("%s/s%d.json", path, index + 1))
			}
		case TOO_MANY:
			testing.expectf(t, diagnostic == TOO_MANY, "%s: %s", row.directory, diagnostic)
			testing.expect_value(t, len(sources), 0)
		case:
			expected := strings.concatenate({"failed importing '", path, "/", row.failing, "': only JSON workflow definitions are supported"}, context.temp_allocator)
			testing.expectf(t, diagnostic == expected, "%s: %s", row.directory, diagnostic)
		}
	}

	// Two arguments share the one limit.
	five, five_made := listing_fixture(t, home, "five", NINE[4:])
	four, four_made := listing_fixture(t, home, "four", NINE[:4])
	if !five_made || !four_made {return}
	sources := make([dynamic]Source, context.temp_allocator)
	first, _ := discovered(a, five, &sources)
	second, _ := discovered(a, four, &sources)
	testing.expect_value(t, first, "")
	testing.expect_value(t, second, TOO_MANY)
	testing.expect_value(t, len(sources), 5)
}
