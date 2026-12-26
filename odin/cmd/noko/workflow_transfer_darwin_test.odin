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

@(private = "file")
open_import_root :: proc(root: ^Import_Root, mode: catalog.Open_Mode) -> (access: Catalog_Access, owner: catalog.Owner, ok: bool) {
	config := i32(posix.open(root.config, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if config < 0 {return}
	store := i32(posix.open(root.store, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if store < 0 {
		_ = posix.close(posix.FD(config))
		return
	}
	cs, ds: posix.stat_t
	verified := catalog.Verified_Root{store_fd = store, config_fd = config}
	if posix.fstat(posix.FD(config), &cs) != .OK || posix.fstat(posix.FD(store), &ds) != .OK {
		catalog_close_root(verified)
		return
	}
	verified.device, verified.inode = u64(ds.st_dev), u64(ds.st_ino)
	verified.config_device, verified.config_inode = u64(cs.st_dev), u64(cs.st_ino)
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
	inside:           string,
	writes, escaped:  int,
}

@(private = "file")
log_write :: proc(log: ^Setup_Log, path: string) -> bool {
	log.writes += 1
	if !strings.has_prefix(path, log.inside) || len(path) <= len(log.inside) || path[len(log.inside)] != '/' ||
	   strings.contains(path, "/..") {
		log.escaped += 1
	}
	return true
}

@(private = "file")
logging_disk :: proc(log: ^Setup_Log) -> Setup_Disk {
	return {
		data = log,
		mkdir = proc(data: rawptr, path: cstring) -> bool {return log_write((^Setup_Log)(data), string(path))},
		write = proc(data: rawptr, path, text: string) -> bool {return log_write((^Setup_Log)(data), path)},
		link = proc(data: rawptr, target, name: cstring) -> bool {return log_write((^Setup_Log)(data), string(name))},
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
			refused := 0
			for ordinal in 0 ..< 64 {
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
					testing.expectf(t, ok && log.writes == (7 if layout == 0 else 3) && log.escaped == 0, "%s: %d writes, %d outside", site, log.writes, log.escaped)
					break
				}
				refused += 1
				if !testing.expectf(t, !ok && log.writes == 0, "%s %d: %d writes", site, ordinal, log.writes) {break}
			}
			testing.expectf(t, refused > 0, "%s: nothing was refused", site)
		}
	}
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
	reply, diagnostic, code := workflow_import(
		{verb = .Import, paths = paths[:], output = .Json},
		mem.Allocator{procedure = array_fail_proc, data = &fail},
		acquire_import_root,
		&root,
	)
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
	// The joined path and the C name of each of the two entries.
	for name, refuse in ([]string{"path-0", "path-1", "path-2", "path-3"}) {
		run_import_case(t, directory, {name, mixed, "scan_directory", refuse, "not enough memory to import", nil})
	}
	run_import_case(t, directory, {"two", both, "", -1, "", {"demo", "demo2"}})
}
