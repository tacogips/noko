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
	checked_transfers(t, directory)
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
	defer testing.expect(t, os.remove_all(home) == nil)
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

// The caller keeps counter live through source use and cleanup. The diagnostic
// is a literal or borrows the counter's backing arena.
@(private = "file")
discovered :: proc(t: ^testing.T, counter: ^Held, path: string, sources: ^[dynamic]Source) -> (diagnostic: string, bytes: int) {
	allocator := sources^.allocator
	diagnostic = discover("/", path, sources, mem.Allocator{held_proc, counter})
	bytes = counter.bytes
	testing.expect(t, sources^.allocator.procedure == allocator.procedure && sources^.allocator.data == allocator.data,
		"discovery must preserve the source array allocator")
	return diagnostic, bytes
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
	selection := Held{backing = a}
	bundles := [2]Held{{backing = a}, {backing = a}}
	sources := make([dynamic]Source)
	defer delete(sources)
	diagnostic, bytes := discovered(t, &selection, many, &sources)
	testing.expect_value(t, diagnostic, "")
	testing.expectf(t, bytes < HELD_LIMIT, "%d bytes held for one selection", bytes)
	testing.expect(t, bytes > 0 && bytes == selection.bytes)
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
	for path, index in ([2]string{bundle, outer}) {
		clear(&sources)
		refused, held := discovered(t, &bundles[index], path, &sources)
		testing.expect_value(t, refused, expected)
		testing.expect_value(t, len(sources), 0)
		testing.expectf(t, held < HELD_LIMIT, "%d bytes held for a refused bundle", held)
		testing.expect(t, held > 0 && held == bundles[index].bytes)
	}
	testing.expect_value(t, selection.bytes, bytes)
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
		counter := Held{backing = a}
		sources := make([dynamic]Source, context.temp_allocator)
		diagnostic, _ := discovered(t, &counter, row[0], &sources)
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
		counter := Held{backing = a}
		sources := make([dynamic]Source, context.temp_allocator)
		diagnostic, _ := discovered(t, &counter, path, &sources)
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
			testing.expect_value(t, len(sources), 0)
		}
	}

	// Two arguments share the one limit.
	five, five_made := listing_fixture(t, home, "five", NINE[4:])
	four, four_made := listing_fixture(t, home, "four", NINE[:4])
	if !five_made || !four_made {return}
	first_counter := Held{backing = a}
	second_counter := Held{backing = a}
	sources := make([dynamic]Source, context.temp_allocator)
	first, first_bytes := discovered(t, &first_counter, five, &sources)
	second, second_bytes := discovered(t, &second_counter, four, &sources)
	testing.expect_value(t, first, "")
	testing.expect_value(t, second, TOO_MANY)
	testing.expect(t, first_bytes > 0 && first_bytes == first_counter.bytes)
	testing.expect(t, second_bytes > 0 && second_bytes == second_counter.bytes)
	if !testing.expect_value(t, len(sources), 5) {return}
	for source, index in sources {
		split := strings.last_index_byte(source.name, '/')
		expected := NINE[len(NINE) - 1 - index]
		testing.expectf(t, split == len(five) && source.name[:split] == five && source.name[split+1:] == expected &&
			source.file == source.name, "source %d after refusal: name %q, file %q, expected %s/%s",
			index, source.name, source.file, five, expected)
	}
}

// The transfer hooks borrow this plan only during the command call. An event's
// position identifies the acquisition generation even when Darwin reuses an fd.
@(private = "file")
Checked_Role :: enum {Acquire, Owner, Store, Config, Ancestor, Parent, Outer, Child, Inner_Stream, Outer_Stream, Read_End}

@(private = "file")
Checked_Event :: struct {
	role: Checked_Role,
	device, inode: u64,
	created_path: cstring,
	inject: bool,
}

@(private = "file")
Checked_Trace :: struct {
	events: [96]Checked_Event,
	planned, attempted, released, injected: int,
	bad, retained, quarantine, read_fault: bool,
	root: catalog.Verified_Root,
	owner_fds: [3]i32,
	acquired_fds: Checked_Descriptors,
	disk: Import_Root,
}

@(private = "file")
checked_stat :: proc(fd: posix.FD, path: cstring = nil) -> (st: posix.stat_t, ok: bool) {
	if path == nil {ok = posix.fstat(fd, &st) == .OK}
	else {ok = posix.stat(path, &st) == .OK}
	return
}

@(private = "file")
checked_event :: proc(trace: ^Checked_Trace, role: Checked_Role, path: string, a: mem.Allocator, inject := false) -> bool {
	if trace.planned == len(trace.events) {return false}
	event := Checked_Event{role = role, inject = inject}
	if path != "" {
		name := c_of(path, a) or_return
		st := checked_stat(-1, name) or_return
		event.device, event.inode = u64(st.st_dev), u64(st.st_ino)
	}
	trace.events[trace.planned] = event
	trace.planned += 1
	return true
}

@(private = "file")
checked_next :: proc(trace: ^Checked_Trace, role: Checked_Role, fd: i32 = -1) -> (event: Checked_Event, ok: bool) {
	n := trace.attempted
	trace.attempted += 1
	if n >= trace.planned || trace.events[n].role != role {
		trace.bad = true
		return
	}
	event = trace.events[n]
	if event.inode != 0 {
		st, live := checked_stat(posix.FD(fd))
		if !live || event.inode != u64(st.st_ino) || event.device != u64(st.st_dev) {
			trace.bad = true
			return event, false
		}
	}
	if event.created_path != nil {
		st, held := checked_stat(posix.FD(fd))
		named, exists := checked_stat(-1, event.created_path)
		if !held || !exists || st.st_dev != named.st_dev || st.st_ino != named.st_ino ||
		   !posix.S_ISDIR(st.st_mode) || transmute(u16)st.st_mode & 0o7777 != 0o700 {
			trace.bad = true
			return event, false
		}
	}
	out, readable := checked_stat(1)
	trace.bad = trace.bad || !readable || out.st_size != 0
	return event, true
}

@(private = "file")
checked_dead :: proc(fd: i32) -> bool {
	return posix.fcntl(posix.FD(fd), .GETFD) == -1 && posix.errno() == .EBADF
}

@(private = "file")
checked_release_result :: proc(trace: ^Checked_Trace, fd: i32, closed, inject: bool) -> bool {
	if !closed || !checked_dead(fd) {
		trace.bad = true
		return false
	}
	trace.released += 1
	if inject {trace.injected += 1}
	return !inject
}

@(private = "file")
checked_walk_close :: proc(data: rawptr, fd: i32) -> bool {
	trace := (^Checked_Trace)(data)
	// A directory can recur as a predecessor, as a stream's backing directory,
	// or as the final parent. The plan verifies its identity at this position.
	role := Checked_Role.Ancestor
	if trace.attempted < trace.planned {role = trace.events[trace.attempted].role}
	switch role {
	case .Ancestor, .Parent, .Outer, .Child:
	case .Acquire, .Owner, .Store, .Config, .Inner_Stream, .Outer_Stream, .Read_End:
		trace.bad = true
	}
	event, expected := checked_next(trace, role, fd)
	if trace.root.store_fd >= 3 && (checked_dead(trace.root.store_fd) || checked_dead(trace.root.config_fd)) {
		trace.bad = true
	}
	if expected && role == .Ancestor && event.inject {
		// The next planned release belongs to the successor of this
		// predecessor. Prove that both are already open at the fault.
		trace.bad = trace.bad || !checked_successor(trace, fd)
	}
	closed := posix.close(posix.FD(fd)) == .OK
	return checked_release_result(trace, fd, closed, expected && event.inject) && expected
}

@(private = "file")
checked_successor :: proc(trace: ^Checked_Trace, predecessor: i32) -> bool {
	if trace.attempted >= trace.planned {return false}
	successor := trace.events[trace.attempted]
	for fd in 3 ..< len(Checked_Descriptors{}) {
		if i32(fd) == predecessor {continue}
		st, live := checked_stat(posix.FD(fd))
		if live && successor.inode == u64(st.st_ino) && successor.device == u64(st.st_dev) {return true}
	}
	return false
}

@(private = "file")
checked_stream_close :: proc(data: rawptr, handle: posix.DIR) -> bool {
	trace := (^Checked_Trace)(data)
	fd := i32(posix.dirfd(handle))
	role := Checked_Role.Outer_Stream
	if trace.attempted < trace.planned && trace.events[trace.attempted].role == .Inner_Stream {
		role = .Inner_Stream
	}
	event, expected := checked_next(trace, role, fd)
	closed := posix.closedir(handle) == .OK
	return checked_release_result(trace, fd, closed, expected && event.inject) && expected
}

@(private = "file")
checked_read_end :: proc(data: rawptr) -> bool {
	trace := (^Checked_Trace)(data)
	_, expected := checked_next(trace, .Read_End)
	if trace.read_fault && expected {trace.injected += 1}
	return trace.read_fault && expected
}

@(private = "file")
checked_root :: proc(disk: Import_Root) -> (root: catalog.Verified_Root, ok: bool) {
	if string(disk.config) != string(disk.store) {return verified_import_root(disk)}
	fd := i32(posix.open(disk.store, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 {return}
	st, live := checked_stat(posix.FD(fd))
	if !live {
		_ = posix.close(posix.FD(fd))
		return
	}
	return {store_fd = fd, config_fd = fd, device = u64(st.st_dev), inode = u64(st.st_ino),
		config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}, true
}

@(private = "file")
checked_acquire :: proc(data: rawptr) -> (Catalog_Access, catalog.Owner, int) {
	trace := (^Checked_Trace)(data)
	if _, expected := checked_next(trace, .Acquire); !expected {return {}, {}, 124}
	root, opened := checked_root(trace.disk)
	if !opened {return {}, {}, 124}
	owner, err := catalog.open(root, .Existing, context.allocator)
	if err != .None {
		_ = catalog_close_root_checked(root)
		trace.bad = true
		return {}, {}, 124
	}
	trace.root = root
	trace.owner_fds = {owner.candidate_fd, owner.writer_fd, owner.config_lock_fd}
	owner.quarantined = trace.quarantine
	if trace.retained {trace.acquired_fds = checked_descriptors()}
	return {root = root}, owner, 0
}

@(private = "file")
checked_owner_close :: proc(data: rawptr, owner: ^catalog.Owner) -> (catalog.Close_State, catalog.Error) {
	trace := (^Checked_Trace)(data)
	event, expected := checked_next(trace, .Owner)
	if owner.db == nil {trace.bad = true}
	if trace.retained {
		// Keep SQLite, the locks and the borrowed root live. Never retry this
		// close, even if the fence probe fails. The child owns them until exit.
		if owner.candidate_fd != trace.owner_fds[0] || owner.writer_fd != trace.owner_fds[1] ||
		   owner.config_lock_fd != trace.owner_fds[2] {trace.bad = true}
		return .Retained, .Busy
	}
	state, err := catalog.close_checked(owner)
	if state != .Closed || err != .None {
		trace.bad = true
		return state, err
	}
	for fd in trace.owner_fds {
		if !checked_dead(fd) {trace.bad = true}
	}
	trace.released += 1
	if expected && event.inject {
		trace.injected += 1
		return .Cleanup_Failed, .Write_Failed
	}
	return state, err
}

@(private = "file")
checked_folder_close :: proc(fd: i32, data: rawptr) -> bool {
	trace := (^Checked_Trace)(data)
	role := Checked_Role.Store if fd == trace.root.store_fd else Checked_Role.Config
	if fd != trace.root.store_fd && fd != trace.root.config_fd {trace.bad = true}
	event, expected := checked_next(trace, role, fd)
	closed := posix.close(posix.FD(fd)) == .OK
	return checked_release_result(trace, fd, closed, expected && event.inject) && expected
}

@(private = "file")
Checked_Descriptors :: [1024]bool

@(private = "file")
checked_descriptors :: proc() -> (open: Checked_Descriptors) {
	for &held, fd in open {held = !checked_dead(i32(fd))}
	return
}

@(private = "file")
checked_probe :: proc(trace: ^Checked_Trace) -> bool {
	for fd in trace.owner_fds {
		if checked_dead(fd) {return false}
	}
	if checked_dead(trace.root.store_fd) || checked_dead(trace.root.config_fd) {return false}
	before := checked_descriptors()
	if before != trace.acquired_fds {return false}
	second, opened := checked_root(trace.disk)
	if !opened {return false}
	owner, err := catalog.open(second, .Existing, context.allocator)
	if err == .None {
		state, _ := catalog.close_checked(&owner)
		if state != .Retained {_ = catalog_close_root_checked(second)}
		return false
	}
	probe: Checked_Trace
	probe.root = second
	probe.events[0] = {role = .Store, device = second.device, inode = second.inode}
	probe.planned = 1
	if second.store_fd != second.config_fd {
		probe.events[1] = {role = .Config, device = second.config_device, inode = second.config_inode}
		probe.planned = 2
	}
	return probe_refused(second, err, checked_folder_close, &probe) && !probe.bad &&
		probe.attempted == probe.planned && probe.released == probe.planned && checked_descriptors() == before
}

@(private = "file")
Checked_Shape :: enum {
	Create, Mixed, Refused, Unknown_Old, Unknown_New,
	Stdout, File, Bundle, New_Bundle, Missing, Public, Catalog, Link, Predecessor, Sync_Classifier,
	Direct, Direct_Malformed, Walk_Predecessor, Outer, Selected, Ignored, Inner, Outer_Stream, Malformed, Ninth, Read, Allocation, Unreadable, Invalid_Json,
}

@(private = "file")
Checked_Row :: struct {
	name: string,
	shape: Checked_Shape,
	failures: bit_set[Checked_Role],
	alias, retained, quarantine, catalog_store: bool,
}

@(private = "file")
Checked_Fixture :: struct {
	row: Checked_Row,
	disk: Import_Root,
	home, cwd, temp: string,
	source, second, scan, child, destination, target, out, err: string,
	captures: [2]posix.FD,
	capture_closed: [2]bool,
	open_count: int,
	capture_bad: bool,
	phase: enum {Command, Inspect, Default_Import, Default_Export, Default_Broken_Output, Default_Usage},
}

@(private = "file")
checked_fixture_dir :: proc(base, name: string, a: mem.Allocator) -> (directory: string, ok: bool) {
	path := child_of(base, name, a) or_return
	name_c := c_of(path, a) or_return
	return path, setup_mkdir({}, name_c)
}

@(private = "file")
checked_fixture :: proc(f: ^Checked_Fixture, base: string, a: mem.Allocator) -> bool {
	f.home = checked_fixture_dir(base, "home", a) or_return
	f.cwd = checked_fixture_dir(base, "cwd", a) or_return
	f.temp = checked_fixture_dir(base, "temp", a) or_return
	layout := prepare_case(base, "transfer", a) or_return
	f.disk = {config = layout.config, store = layout.config if f.row.alias else layout.store}
	f.out = child_of(base, "stdout", a) or_return
	f.err = child_of(base, "stderr", a) or_return
	f.source = child_of(f.cwd, "a.json", a) or_return
	f.second = child_of(f.cwd, "b.json", a) or_return
	content := IMPORT_SECOND_REVISION if f.row.shape == .Mixed || f.row.shape == .Refused || f.row.shape == .Unknown_New else IMPORT_SOURCE
	if f.row.shape == .Direct_Malformed {content = "{"}
	if !setup_write({}, f.source, content) || !setup_write({}, f.second, IMPORT_SECOND) {return false}

	switch f.row.shape {
	case .Create, .Mixed, .Refused, .Unknown_Old, .Unknown_New, .Stdout, .Missing, .Direct, .Direct_Malformed, .Walk_Predecessor:
	case .File, .Bundle, .New_Bundle, .Public, .Catalog, .Link, .Predecessor, .Sync_Classifier:
		parent := child_of(f.cwd, "out", a) or_return
		if f.row.shape != .New_Bundle && f.row.shape != .Catalog {
			parent_c := c_of(parent, a) or_return
			if !setup_mkdir({}, parent_c) {return false}
		}
		if f.row.shape == .Catalog {parent = string(f.disk.store if f.row.catalog_store else f.disk.config)}
		f.destination = parent
		if f.row.shape == .Bundle || f.row.shape == .New_Bundle || f.row.shape == .Public {
			f.target = child_of(parent, "workflow.json", a) or_return
			if f.row.shape == .Public {
				parent_c := c_of(parent, a) or_return
				if posix.chmod(parent_c, transmute(posix.mode_t)u16(0o755)) != .OK {return false}
			}
		} else {
			f.target = child_of(parent, "result.json", a) or_return
			f.destination = f.target
			if f.row.shape == .Link {
				target := c_of(f.target, a) or_return
				source := c_of(f.source, a) or_return
				return setup_link({}, source, target)
			}
			if f.row.shape != .Catalog {
				if !setup_write({}, f.target, "old") {return false}
				target := c_of(f.target, a) or_return
				if posix.chmod(target, transmute(posix.mode_t)u16(0o640)) != .OK {return false}
			}
		}
	case .Outer, .Selected, .Ignored, .Inner, .Outer_Stream, .Malformed, .Ninth, .Read, .Allocation, .Unreadable, .Invalid_Json:
		f.scan = checked_fixture_dir(f.cwd, "scan", a) or_return
		leaf := child_of(f.scan, "a.json", a) or_return
		discovered_text := "{" if f.row.shape == .Malformed || f.row.shape == .Invalid_Json else IMPORT_SECOND
		if f.row.shape == .Malformed {leaf = child_of(f.scan, "a.yaml", a) or_return}
		if !setup_write({}, leaf, discovered_text) {return false}
		shape := f.row.shape
		switch {
		case shape == .Selected || shape == .Ignored || shape == .Inner || shape == .Malformed || shape == .Ninth:
			child_name := "z" if shape == .Malformed || shape == .Ninth else "bundle"
			f.child = checked_fixture_dir(f.scan, child_name, a) or_return
			if f.row.shape == .Selected || f.row.shape == .Inner {
				definition := child_of(f.child, "workflow.json", a) or_return
				if !setup_write({}, definition, IMPORT_SOURCE) {return false}
			}
			if f.row.shape == .Ninth {
				for name in ([7]string{"b.json", "c.json", "d.json", "e.json", "f.json", "g.json", "h.json"}) {
					file := child_of(f.scan, name, a) or_return
					if !setup_write({}, file, IMPORT_SECOND) {return false}
				}
			}
		case shape == .Unreadable:
			file := c_of(leaf, a) or_return
			fd := posix.open(file, {.WRONLY, .NOFOLLOW, .CLOEXEC})
			if fd < 0 {return false}
			sized := posix.ftruncate(fd, posix.off_t(catalog.default_limits().max_item_bytes) + 1) == .OK
			closed := posix.close(fd) == .OK
			if !sized || !closed {return false}
		}
	}
	return true
}

@(private = "file")
checked_export_shape :: proc(shape: Checked_Shape) -> bool {
	return shape >= .Stdout && shape <= .Sync_Classifier
}

@(private = "file")
checked_components :: proc(trace: ^Checked_Trace, parent: string, a: mem.Allocator, fail_first := false) -> bool {
	// The opened successor is already live at each predecessor release.
	// If the first predecessor fails, the production walk must close that
	// successor immediately, without proceeding to any later component.
	if !checked_event(trace, .Ancestor, "/", a, fail_first) {return false}
	for i in 1 ..< len(parent) {
		if parent[i] != '/' {continue}
		if !checked_event(trace, .Ancestor, parent[:i], a) {return false}
		if fail_first {return true}
	}
	return !fail_first
}

@(private = "file")
checked_plan :: proc(f: ^Checked_Fixture, trace: ^Checked_Trace, a: mem.Allocator) -> bool {
	row := f.row
	shape := row.shape
	exporting := checked_export_shape(shape)
	classify := shape == .Unknown_Old || shape == .Unknown_New
	if !exporting && !classify {
		if !checked_components(trace, f.cwd, a, shape == .Walk_Predecessor) {return false}
		if shape == .Walk_Predecessor {return true}
		if f.scan != "" {
			if !checked_event(trace, .Parent, f.cwd, a) || !checked_components(trace, f.cwd, a) {return false}
			if shape == .Selected || shape == .Inner {
				if !checked_event(trace, .Read_End, "", a) ||
				   !checked_event(trace, .Inner_Stream, f.child, a, .Inner_Stream in row.failures) {return false}
			}
			if f.child != "" && !checked_event(trace, .Child, f.child, a, .Child in row.failures) {return false}
			if shape != .Allocation &&
			   (!checked_event(trace, .Read_End, "", a) ||
			    !checked_event(trace, .Outer_Stream, f.scan, a, .Outer_Stream in row.failures)) {return false}
			if !checked_event(trace, .Outer, f.scan, a, .Outer in row.failures) {return false}
		}
		if !checked_event(trace, .Parent, f.cwd, a, .Parent in row.failures) {return false}
		if shape >= .Direct {return true}
		if !checked_components(trace, f.cwd, a) || !checked_event(trace, .Parent, f.cwd, a) {return false}
	}
	if !checked_event(trace, .Acquire, "", a) ||
	   !checked_event(trace, .Owner, "", a, .Owner in row.failures) {return false}

	if exporting && f.destination != "" && !row.retained && !row.quarantine && .Owner not_in row.failures {
		parent := f.target[:strings.last_index_byte(f.target, '/')]
		predecessor := shape == .Predecessor
		if !checked_components(trace, parent, a, predecessor) {return false}
		if !predecessor {
			existing := "" if shape == .New_Bundle else parent
			if !checked_event(trace, .Parent, existing, a, .Parent in row.failures) {return false}
			if shape == .New_Bundle {
				trace.events[trace.planned-1].created_path = c_of(parent, a) or_return
			}
		}
	}
	if row.retained {return true}
	return checked_event(trace, .Store, string(f.disk.store), a, .Store in row.failures) &&
		(row.alias || checked_event(trace, .Config, string(f.disk.config), a, .Config in row.failures))
}

@(private = "file")
checked_close_fixture :: proc(owner: ^catalog.Owner, root: catalog.Verified_Root) -> bool {
	state, err := catalog.close_checked(owner)
	if state == .Retained {return false}
	folders := catalog_close_root_checked(root)
	return folders && state == .Closed && err == .None
}

@(private = "file")
checked_seed :: proc(f: ^Checked_Fixture, a: mem.Allocator) -> bool {
	root := checked_root(f.disk) or_return
	owner, err := catalog.open(root, .Init, context.allocator)
	if err != .None {
		_ = catalog_close_root_checked(root)
		return false
	}
	shape := f.row.shape
	good := true
	if shape != .Create {
		caller := workflow_cli_caller({verb = .Import})
		entry := catalog.Import_Entry{id = "demo", bytes = transmute([]u8)string(IMPORT_SOURCE)}
		records: [1]catalog.Import_Record
		refusal, imported := catalog.import_batch(&owner, caller, {entry}, false, records[:], a)
		good = imported == .None && !refusal.refused && records[0].sequence == 1
		if good && shape == .Unknown_New {
			entries := []catalog.Import_Entry{
				{id = "demo", bytes = transmute([]u8)string(IMPORT_SECOND_REVISION)},
				{id = "demo2", bytes = transmute([]u8)string(IMPORT_SECOND)},
			}
			committed: [2]catalog.Import_Record
			denial, applied := catalog.import_batch(&owner, caller, entries, true, committed[:], a)
			good = applied == .None && !denial.refused && committed[0].sequence == 2 && committed[1].sequence == 1
		}
		if good && (shape == .Mixed || shape == .Refused) {
			caller.read, caller.deactivate = true, true
			activation, changed := catalog.set_activation(&owner, caller, {id = "demo", active = false}, a)
			good = changed == .None && activation.changed && !activation.active
		}
	}
	return checked_close_fixture(&owner, root) && good
}

@(private = "file")
checked_environment :: proc(f: ^Checked_Fixture) -> bool {
	// Only the forked child changes its environment. Require every inherited
	// entry to be gone before setting the paths that the command may use.
	os.clear_env()
	if posix.environ != nil && posix.environ[0] != nil {return false}
	return os.set_env("HOME", f.home) == nil && os.set_env("TMPDIR", f.temp) == nil &&
		os.set_env("TMP", f.temp) == nil && os.set_env("TEMP", f.temp) == nil &&
		os.set_env("SQLITE_TMPDIR", f.temp) == nil &&
		os.set_working_directory(f.cwd) == nil
}

@(private = "file")
CHECKED_COMPACT :: `{"entryStepId":"s","format":"noko-local-v1","id":"demo","nodes":[{"id":"n","kind":"literal","text":"one"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
CHECKED_SYNC :: "the complete export was published, but its parent sync failed"
@(private = "file")
CHECKED_PARENT :: "the complete export was published, but its parent close failed"
@(private = "file")
CHECKED_PUBLISHED :: "the complete export was published, but catalog cleanup failed"
@(private = "file")
CHECKED_UNCLEAN :: "catalog did not close cleanly"
@(private = "file")
CHECKED_COMMITTED :: "the import was committed but catalog cleanup failed; run noko workflow list"

// Post-publication verification runs after the command child has exited.
// Read history through the real version reader and each retained source again.
@(private = "file")
checked_revision :: proc(owner: ^catalog.Owner, id: string, active: bool, versions: []string, a: mem.Allocator) -> bool {
	caller := workflow_cli_caller({verb = .Export})
	current, err := catalog.registry_detail(owner, caller, id, true, a)
	defer catalog.release_registry_detail(&current, a)
	if len(versions) == 0 {
		history, missing := catalog.definition_cli_history(owner, caller, id, a)
		catalog.release_definition_cli_history(&history)
		return err == .Missing && missing == .Missing
	}
	sequence := i64(len(versions))
	if err != .None || current.head.id != id || current.head.sequence != sequence ||
	   current.head.active != active || current.head.claimed || string(current.bytes) != versions[len(versions)-1] {return false}
	history, history_error := catalog.definition_cli_history(owner, caller, id, a)
	defer catalog.release_definition_cli_history(&history)
	if history_error != .None || history.cursor != sequence || history.revision != sequence ||
	   len(history.rows) != len(versions) {return false}
	for contents, i in versions {
		row := history.rows[i]
		if row.owner != id || row.sequence != i64(i+1) || !row.listed {return false}
		bytes, digest, read_error := catalog.definition_content(owner, caller, id, i64(i+1), a)
		matches := read_error == .None && string(bytes) == contents && (i64(i+1) != sequence || digest == current.revision)
		delete(bytes, a)
		if !matches {return false}
	}
	return true
}

@(private = "file")
checked_reopen :: proc(f: ^Checked_Fixture, a: mem.Allocator) -> bool {
	before := checked_descriptors()
	root := checked_root(f.disk) or_return
	owner, err := catalog.open(root, .Existing, context.allocator)
	if err != .None {
		_ = catalog_close_root_checked(root)
		return false
	}
	first := []string{IMPORT_SOURCE}
	second: []string
	shape := f.row.shape
	if shape == .Mixed || shape == .Unknown_New {first = {IMPORT_SOURCE, IMPORT_SECOND_REVISION}}
	if shape == .Create || shape == .Mixed || shape == .Unknown_New {second = {IMPORT_SECOND}}
	good := checked_revision(&owner, "demo", shape != .Mixed && shape != .Refused, first, a) &&
		checked_revision(&owner, "demo2", true, second, a)
	return checked_close_fixture(&owner, root) && good && checked_descriptors() == before
}

@(private = "file")
checked_command :: proc(f: ^Checked_Fixture, a: mem.Allocator) -> int {
	setup_fds := checked_descriptors()
	if !checked_seed(f, a) || checked_descriptors() != setup_fds {return 121}
	row := f.row
	shape := row.shape
	database := child_of(string(f.disk.store), "catalog.sqlite", a) or_else ""
	if database == "" {return 121}
	unchanged := shape != .Mixed && shape != .Create
	baseline: []byte
	if unchanged {
		read_error: os.Error
		baseline, read_error = os.read_entire_file(database, a)
		if read_error != nil || len(baseline) == 0 {return 121}
	}
	trace := Checked_Trace{disk = f.disk, retained = row.retained, quarantine = row.quarantine}
	if !checked_plan(f, &trace, a) {return 122}
	trace.read_fault = shape == .Read
	host := Transfer_Host{data = &trace, acquire = checked_acquire, close = checked_owner_close, release = checked_folder_close}
	before := checked_descriptors()
	result: Transfer_Result
	allocation := Array_Fail{backing = a, procedure = "scan_directory", refuse = 0}
	{
		// lifetime: trace lives until after the command and reporter return.
		walk_release = {&trace, checked_walk_close, checked_stream_close, checked_read_end}
		defer walk_release = {}
		switch {
		case checked_export_shape(shape):
			bundle := shape == .Bundle || shape == .New_Bundle || shape == .Public
			request := workflowcli.Request{verb = .Export, id = "demo", compact = true}
			if shape == .Missing {request.id = "missing"}
			if bundle {request.has_dir, request.dir = true, f.destination}
			else if f.destination != "" {request.has_file, request.file = true, f.destination}
			result = workflow_export(request, a, host)
		case shape == .Unknown_Old || shape == .Unknown_New:
			// Classifier only. The fixture already holds the intended old or
			// committed state, and the acquired owner is real.
			access, owner, code := checked_acquire(&trace)
			if code != 0 {return 121}
			result = finish_import(host, &owner, access.root, {}, .Unknown, nil, a)
		case:
			paths := [2]string{f.source, f.second}
			count := 2
			if shape >= .Direct {count = 1}
			if f.scan != "" {paths, count = {f.second, f.scan}, 2}
			command_allocator := a
			if shape == .Allocation {command_allocator = {procedure = array_fail_proc, data = &allocation}}
			result = workflow_import({verb = .Import, paths = paths[:count], output = .Json, overwrite = shape == .Mixed}, command_allocator, host)
		}
	}
	if row.retained && !checked_probe(&trace) {return 123}

	releases, hits := 0, 0
	for event in trace.events[:trace.planned] {
		if event.role != .Acquire && event.role != .Read_End && !(row.retained && event.role == .Owner) {releases += 1}
		if event.inject {hits += 1}
	}
	if shape == .Read {hits += 1}
	if trace.bad || trace.attempted != trace.planned || trace.released != releases || trace.injected != hits ||
	   (!row.retained && checked_descriptors() != before) || (shape == .Allocation && allocation.seen != 1) {
		message: [384]u8
		_ = workflow_cli_say(fmt.bprintf(message[:], "trace %d/%d, released %d/%d, injected %d/%d, invalid %v, allocation %d",
			trace.attempted, trace.planned, trace.released, releases, trace.injected, hits, trace.bad, allocation.seen))
		return 123
	}
	if unchanged {
		held, read_error := os.read_entire_file(database, a)
		if read_error != nil || string(held) != string(baseline) {return 123}
	}
	if shape == .Sync_Classifier {
		// The real placement already renamed, synced and hit the real final
		// close injection. Supply only the earlier sync failure to exercise
		// the separate classification contract.
		if result.code != 1 || result.diagnostic != CHECKED_PARENT || result.parent_failed || result.reply != "" {return 123}
		result.diagnostic = export_parent_result(true, CHECKED_SYNC, false, &result.parent_failed)
	}
	return transfer_report(result)
}

@(private = "file")
checked_child_body :: proc(data: rawptr) {
	f := (^Checked_Fixture)(data)
	for fd in f.captures {
		if fd <= 2 || posix.close(fd) != .OK {posix._exit(126)}
	}
	if !checked_environment(f) {posix._exit(120)}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {posix._exit(120)}
	a := virtual.arena_allocator(&arena)
	code: int
	switch f.phase {
	case .Command: code = checked_command(f, a)
	case .Inspect: code = 0 if checked_reopen(f, a) else 123
	case .Default_Import, .Default_Export, .Default_Broken_Output, .Default_Usage:
		if f.phase == .Default_Broken_Output && (posix.close(1) != .OK || !checked_dead(1)) {posix._exit(126)}
		before := checked_descriptors()
		switch {
		case f.phase == .Default_Import: code = workflow_cli_main({"import", "a.json"})
		case f.phase == .Default_Usage: code = workflow_cli_main({"export"})
		case: code = workflow_cli_main({"export", "demo", "--compact"})
		}
		if checked_descriptors() != before {code = 123}
	}
	virtual.arena_destroy(&arena)
	posix._exit(c.int(code))
}

@(private = "file")
checked_capture :: proc(t: ^testing.T, f: ^Checked_Fixture, expected: int, out, err: string, a: mem.Allocator) -> bool {
	out_path, out_copied := c_of(f.out, a)
	err_path, err_copied := c_of(f.err, a)
	if !testing.expect(t, out_copied && err_copied) {return false}
	f.open_count, f.capture_bad, f.capture_closed = 0, false, {}
	host := Child_Host{
		data = f,
		open = proc(data: rawptr, path: cstring) -> posix.FD {
			f := (^Checked_Fixture)(data)
			if f.open_count >= len(f.captures) {return -1}
			fd := posix.open(path, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
			f.captures[f.open_count] = fd
			f.open_count += 1
			return fd
		},
		close = proc(data: rawptr, fd: posix.FD) {
			f := (^Checked_Fixture)(data)
			// The parent runner may have other tests opening descriptors.
			// Check our own close results here and the bitmap in each child.
			index := 0 if fd == f.captures[0] else 1
			closed := posix.close(fd) == .OK
			if !closed || fd != f.captures[index] || f.capture_closed[index] {f.capture_bad = true}
			f.capture_closed[index] = closed
		},
	}
	status, reaped := captured_child(host, out_path, err_path, checked_child_body, f)
	if !testing.expectf(t, reaped && !f.capture_bad && f.open_count == 2 && f.capture_closed == ([2]bool{true, true}),
		"%s %v: capture failed (status %d)", f.row.name, f.phase, status) {return false}
	stdout, out_error := os.read_entire_file(f.out, a)
	stderr, err_error := os.read_entire_file(f.err, a)
	if !testing.expectf(t, out_error == nil && err_error == nil, "%s %v: cannot read capture", f.row.name, f.phase) {return false}
	testing.expectf(t, status == c.int(expected << 8) && string(stdout) == out && string(stderr) == err,
		"%s %v: status %d, stdout %q, stderr %q", f.row.name, f.phase, status, string(stdout), string(stderr))
	out_removed := os.remove(f.out) == nil
	err_removed := os.remove(f.err) == nil
	return testing.expect(t, out_removed && err_removed)
}

// Build the expected diagnostic without the production message constructors.
@(private = "file")
checked_output :: proc(f: ^Checked_Fixture, a: mem.Allocator) -> (code: int, out, err: string, ok: bool) {
	row := f.row
	shape := row.shape
	code = 1
	root_failed := .Store in row.failures || .Config in row.failures
	blocked := .Owner in row.failures || row.retained
	cleanup := CHECKED_UNCLEAN + "\n"
	path := f.scan
	switch shape {
	case .Create, .Mixed:
		if row.failures == {} && !row.retained {
			CREATE :: `{"digest":"c7820a76aaf3002aed4350d36188a53786550105f9ce2a741a59e17e216ece32","id":"demo","revision":1}`
			OVERWRITE :: `{"digest":"a118a4f2c57ad7df9b559245357f62f143b96a6def7c55d37dfec9bee9f005e6","id":"demo","revision":2}`
			SECOND :: `{"digest":"87aa0750d595fa389fda8c2d9a844a7cbfa58335b002cdfb9487087994fe85b1","id":"demo2","revision":1}`
			out = exact_join({`{"count":2,"imported":[`, OVERWRITE if shape == .Mixed else CREATE, ",", SECOND, "]}\n"}, a) or_return
			return 0, out, "", true
		}
		err = CHECKED_COMMITTED + "\n"
	case .Refused:
		err = "workflow 'demo' already exists\n"
		if row.failures != {} || row.retained {
			err = exact_join({err, cleanup}, a) or_return
		}
	case .Unknown_Old, .Unknown_New:
		err = "commit outcome unknown; run noko workflow list before retrying\n" + CHECKED_UNCLEAN + "\n"
	case .Stdout:
		if !root_failed && !blocked && !row.quarantine {return 0, CHECKED_COMPACT + "\n", "", true}
		err = cleanup
		if row.quarantine {err = "Invalid_Input\n" + CHECKED_UNCLEAN + "\n"}
	case .File, .Bundle, .New_Bundle:
		switch {
		case blocked: err = cleanup
		case .Parent in row.failures:
			err = CHECKED_PARENT + "\n"
			if root_failed {err = CHECKED_PARENT + "\n" + CHECKED_UNCLEAN + "\n"}
		case root_failed: err = CHECKED_PUBLISHED + "\n"
		case:
			out = exact_join({f.destination, "\n"}, a) or_return
			return 0, out, "", true
		}
	case .Missing:
		err = "unknown workflow 'missing'\n"
		if root_failed || blocked {err = "unknown workflow 'missing'\n" + CHECKED_UNCLEAN + "\n"}
	case .Public:
		err = "export directory must be private\n"
		if .Parent in row.failures {err = "export directory must be private\nexport parent close failed\n"}
		if root_failed {err = exact_join({err, cleanup}, a) or_return}
	case .Catalog, .Predecessor:
		err = "invalid export destination\n"
		if root_failed {err = exact_join({err, cleanup}, a) or_return}
	case .Link:
		err = "unsafe export target\n"
		if .Parent in row.failures {err = "unsafe export target\nexport parent close failed\n"}
		if root_failed {err = exact_join({err, cleanup}, a) or_return}
	case .Sync_Classifier:
		err = CHECKED_SYNC + "\nexport parent close failed\n"
		if root_failed {err = CHECKED_SYNC + "\nexport parent close failed\n" + CHECKED_UNCLEAN + "\n"}
	case .Direct, .Direct_Malformed, .Walk_Predecessor:
		path = f.source
	case .Selected, .Ignored, .Inner:
		path = f.child
	case .Outer, .Outer_Stream, .Read:
	case .Malformed:
		err = exact_join({"failed importing '", f.scan, "/a.yaml': only JSON workflow definitions are supported\n"}, a) or_return
	case .Ninth:
		err = "workflow import accepts at most 8 workflows in one batch\n"
	case .Allocation:
		err = "not enough memory to import\n"
	case .Unreadable:
		err = exact_join({"failed importing '", f.scan, "/a.json': cannot read input file\n"}, a) or_return
	case .Invalid_Json:
		err = exact_join({"failed importing '", f.scan, "/a.json': invalid workflow definition\n"}, a) or_return
	}
	if err == "" {err = exact_join({"cannot inspect '", path, "'\n"}, a) or_return}
	return code, out, err, true
}

@(private = "file")
checked_placement :: proc(t: ^testing.T, f: ^Checked_Fixture, old_inode: u64, a: mem.Allocator) {
	if f.target == "" {return}
	row := f.row
	parent := f.target[:strings.last_index_byte(f.target, '/')]
	entries, list_error := os.read_all_directory_by_path(parent, a)
	if !testing.expectf(t, list_error == nil, "%s: could not read destination parent", row.name) {return}
	for entry in entries {
		testing.expectf(t, !strings.has_prefix(entry.name, ".noko-export-"), "%s: stage left at %q", row.name, entry.name)
	}
	published := (row.shape == .File || row.shape == .Bundle || row.shape == .New_Bundle || row.shape == .Sync_Classifier) &&
		.Owner not_in row.failures && !row.retained
	if published {
		target, copied := c_of(f.target, a)
		if !testing.expect(t, copied) {return}
		st, found := checked_stat(-1, target)
		held, read_error := os.read_entire_file(f.target, a)
		mode := u16(0o600 if row.shape == .Bundle || row.shape == .New_Bundle else 0o640)
		testing.expectf(t, found && posix.S_ISREG(st.st_mode) && transmute(u16)st.st_mode & 0o7777 == mode &&
			read_error == nil && string(held) == CHECKED_COMPACT && u64(st.st_ino) != old_inode,
			"%s: published file has the wrong mode, identity or bytes", row.name)
	} else if row.shape == .Link {
		after, read_error := os.lstat(f.target, a)
		held, content_error := os.read_entire_file(f.source, a)
		testing.expectf(t, read_error == nil && u64(after.inode) == old_inode &&
			content_error == nil && string(held) == IMPORT_SOURCE, "%s: link or source changed", row.name)
	} else if old_inode != 0 {
		target, copied := c_of(f.target, a)
		if !testing.expect(t, copied) {return}
		st, held := checked_stat(-1, target)
		testing.expectf(t, held && transmute(u16)st.st_mode & 0o7777 == 0o640 &&
			survives(f.target, old_inode, "old"), "%s: prior target changed", row.name)
	} else {
		target, copied := c_of(f.target, a)
		st: posix.stat_t
		testing.expectf(t, copied && posix.lstat(target, &st) != .OK && posix.errno() == .ENOENT,
			"%s: refused target appeared", row.name)
	}
}

@(private = "file")
checked_transfer_row :: proc(t: ^testing.T, directory: string, row: Checked_Row) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	base, made := private_fixture_dir(directory, "checked.XXXXXX", a)
	if !testing.expectf(t, made, "%s: private run directory", row.name) {return}
	defer testing.expect(t, os.remove_all(base) == nil)
	f := Checked_Fixture{row = row}
	if !testing.expectf(t, checked_fixture(&f, base, a), "%s: fixture setup", row.name) {return}
	old_inode: u64
	if f.target != "" {
		target, copied := c_of(f.target, a)
		if !testing.expect(t, copied) {return}
		original: posix.stat_t
		looked := posix.lstat(target, &original) == .OK
		if !testing.expect(t, looked || posix.errno() == .ENOENT) {return}
		if looked {old_inode = u64(original.st_ino)}
		if row.shape == .File || row.shape == .Link || row.shape == .Predecessor || row.shape == .Sync_Classifier {
			if !testing.expect(t, old_inode != 0) {return}
		}
	}
	code, out, err, built := checked_output(&f, a)
	if !testing.expectf(t, built, "%s: expected output", row.name) {return}
	if !checked_capture(t, &f, code, out, err, a) {return}
	checked_placement(t, &f, old_inode, a)
	f.phase = .Inspect
	_ = checked_capture(t, &f, 0, "", "", a)
}

@(private = "file")
checked_default_transfer :: proc(t: ^testing.T, directory: string) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	base, made := private_fixture_dir(directory, "default.XXXXXX", a)
	if !testing.expect(t, made) {return}
	defer testing.expect(t, os.remove_all(base) == nil)
	f := Checked_Fixture{row = {name = "default host", shape = .Create}}
	if !testing.expect(t, checked_fixture(&f, base, a)) {return}
	f.phase = .Default_Import
	if !checked_capture(t, &f, 0, "demo\n", "", a) {return}
	f.phase = .Default_Export
	if !checked_capture(t, &f, 0, CHECKED_COMPACT + "\n", "", a) {return}
	f.phase = .Default_Broken_Output
	if !checked_capture(t, &f, 1, "", "", a) {return}
	f.phase = .Default_Usage
	_ = checked_capture(t, &f, 2, "", "missing workflow id\n", a)
}

@(private = "file")
checked_transfers :: proc(t: ^testing.T, directory: string) {
	checked_default_transfer(t, directory)
	for row in ([]Checked_Row{
		{name = "create clean", shape = .Create},
		{name = "create owner", shape = .Create, failures = {.Owner}},
		{name = "create store", shape = .Create, failures = {.Store}},
		{name = "create config", shape = .Create, failures = {.Config}},
		{name = "create both", shape = .Create, failures = {.Store, .Config}},
		{name = "create owner and both", shape = .Create, failures = {.Owner, .Store, .Config}},
		{name = "create alias", shape = .Create, failures = {.Store}, alias = true},
		{name = "create retained", shape = .Create, retained = true},
		{name = "mixed clean", shape = .Mixed},
		{name = "mixed owner", shape = .Mixed, failures = {.Owner}},
		{name = "mixed store", shape = .Mixed, failures = {.Store}},
		{name = "mixed config", shape = .Mixed, failures = {.Config}},
		{name = "mixed both", shape = .Mixed, failures = {.Store, .Config}},
		{name = "mixed owner and both", shape = .Mixed, failures = {.Owner, .Store, .Config}},
		{name = "mixed retained alias", shape = .Mixed, retained = true, alias = true},
		{name = "import refusal", shape = .Refused},
		{name = "import refusal and cleanup", shape = .Refused, failures = {.Owner, .Store, .Config}},
		{name = "unknown classification, unchanged", shape = .Unknown_Old, failures = {.Owner}},
		{name = "unknown classification, committed with quarantine", shape = .Unknown_New, failures = {.Store}, quarantine = true},
		{name = "stdout clean", shape = .Stdout},
		{name = "stdout alias clean", shape = .Stdout, alias = true},
		{name = "stdout store", shape = .Stdout, failures = {.Store}},
		{name = "stdout config", shape = .Stdout, failures = {.Config}},
		{name = "stdout both", shape = .Stdout, failures = {.Store, .Config}},
		{name = "stdout quarantined", shape = .Stdout, quarantine = true, failures = {.Owner, .Store, .Config}},
		{name = "file clean", shape = .File},
		{name = "file owner", shape = .File, failures = {.Owner}},
		{name = "file owner and both", shape = .File, failures = {.Owner, .Store, .Config}},
		{name = "file retained", shape = .File, retained = true},
		{name = "file predecessor", shape = .Predecessor, failures = {.Store}},
		{name = "file parent", shape = .File, failures = {.Parent}},
		{name = "file parent and both", shape = .File, failures = {.Parent, .Store, .Config}},
		{name = "file store", shape = .File, failures = {.Store}},
		{name = "file config", shape = .File, failures = {.Config}},
		{name = "file aliased release", shape = .File, alias = true, failures = {.Store}},
		{name = "bundle clean", shape = .Bundle},
		{name = "bundle parent", shape = .Bundle, failures = {.Parent}},
		{name = "bundle cleanup", shape = .Bundle, failures = {.Store, .Config}},
		{name = "new private bundle cleanup", shape = .New_Bundle, failures = {.Parent, .Store}},
		{name = "missing workflow", shape = .Missing, failures = {.Store}},
		{name = "public bundle close", shape = .Public, failures = {.Parent, .Config}},
		{name = "catalog config directory", shape = .Catalog, failures = {.Parent, .Store}},
		{name = "catalog store directory", shape = .Catalog, failures = {.Parent, .Config}, catalog_store = true},
		{name = "symlink target", shape = .Link, failures = {.Parent, .Store}},
		{name = "parent sync classifier", shape = .Sync_Classifier, failures = {.Parent}},
		{name = "direct source parent", shape = .Direct, failures = {.Parent}},
		{name = "direct malformed bytes and parent", shape = .Direct_Malformed, failures = {.Parent}},
		{name = "discovery predecessor", shape = .Walk_Predecessor},
		{name = "outer source directory", shape = .Outer, failures = {.Outer}},
		{name = "selected child", shape = .Selected, failures = {.Child}},
		{name = "ignored child", shape = .Ignored, failures = {.Child}},
		{name = "inner stream", shape = .Inner, failures = {.Inner_Stream}},
		{name = "outer stream", shape = .Outer_Stream, failures = {.Outer_Stream}},
		{name = "earlier unsupported input", shape = .Malformed, failures = {.Child, .Outer, .Parent}},
		{name = "ninth source precedes late child", shape = .Ninth, failures = {.Child, .Outer, .Parent}},
		{name = "read and close", shape = .Read, failures = {.Outer_Stream, .Outer, .Parent}},
		{name = "allocation and close", shape = .Allocation, failures = {.Outer, .Parent}},
		{name = "source read refusal", shape = .Unreadable},
		{name = "invalid source JSON", shape = .Invalid_Json},
	}) {
		checked_transfer_row(t, directory, row)
	}
}
