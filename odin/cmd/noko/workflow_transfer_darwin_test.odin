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
	if !testing.expect(t, posix.realpath(strings.clone_to_cstring(made, context.temp_allocator), raw_data(resolved[:])) != nil) {
		return
	}
	directory := string(cstring(raw_data(resolved[:])))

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

	captured_child_owns_every_handle(t)
	refused_import_arrays_change_nothing(t, directory)
}

@(private = "file")
IMPORT_SOURCE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"one"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

// Refuses the make at `refuse` among those of workflow_import_run: the entries,
// then the records.
@(private = "file")
Array_Fail :: struct {
	backing:      mem.Allocator,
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
	if mode == .Alloc && loc.procedure == "workflow_import_run" {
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

@(private = "file")
Import_Child :: struct {
	home:   cstring,
	source: string,
	refuse: int,
}

@(private = "file")
import_in_child :: proc(data: rawptr) {
	child := (^Import_Child)(data)
	if posix.setenv("HOME", child.home, true) != .OK {posix._exit(126)}
	for name in ([?]cstring{
		"NOKO_CATALOG_CONFIG", "NOKO_CATALOG_CONFIG_FD", "NOKO_CATALOG_STORE",
		"NOKO_CATALOG_STORE_FD", "NOKO_CATALOG_PROJECT", "NOKO_CATALOG_PROJECT_FD",
	}) {
		_ = posix.unsetenv(name)
	}
	paths := [1]string{child.source}
	fail := Array_Fail{backing = context.temp_allocator, refuse = child.refuse}
	code := workflow_import_run(
		{verb = .Import, paths = paths[:], output = .Json},
		mem.Allocator{procedure = array_fail_proc, data = &fail},
	)
	posix._exit(c.int(code))
}

// The import reads HOME and writes to the process descriptors, so each case runs
// in a child with its own HOME and private output files. A refused array leaves
// that HOME without any catalog. The last case is the healthy control.
@(private = "file")
refused_import_arrays_change_nothing :: proc(t: ^testing.T, directory: string) {
	source := strings.concatenate({directory, "/demo.json"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(source, IMPORT_SOURCE) == nil) {return}
	inside := strings.concatenate({directory, "/"}, context.temp_allocator)
	for refuse, i in ([?]int{0, 1, -1}) {
		home := fmt.tprintf("%s/home-%d", directory, i)
		out_path := fmt.tprintf("%s/out-%d", directory, i)
		err_path := fmt.tprintf("%s/err-%d", directory, i)
		// A lost path would make the child use the caller's own HOME.
		if !testing.expect(t, len(directory) > 1 && strings.has_prefix(home, inside) && strings.has_prefix(out_path, inside) && strings.has_prefix(err_path, inside)) {return}
		if !testing.expect(t, os.make_directory(home) == nil) {return}
		home_text := strings.clone_to_cstring(home, context.temp_allocator)
		out_text := strings.clone_to_cstring(out_path, context.temp_allocator)
		err_text := strings.clone_to_cstring(err_path, context.temp_allocator)
		if !testing.expect(t, home_text != nil && out_text != nil && err_text != nil) {return}

		child := Import_Child{home = home_text, source = source, refuse = refuse}
		status, reaped := captured_child({}, out_text, err_text, import_in_child, &child)
		if !testing.expect(t, reaped, "the import child did not finish in time") {return}
		testing.expect(t, posix.WIFEXITED(status))

		printed, printed_error := os.read_entire_file(out_path, context.temp_allocator)
		said, said_error := os.read_entire_file(err_path, context.temp_allocator)
		if !testing.expect(t, printed_error == nil && said_error == nil) {return}
		stored := os.exists(fmt.tprintf("%s/.noko", home))
		if refuse < 0 {
			testing.expectf(t, posix.WEXITSTATUS(status) == 0, "control: %s", string(said))
			testing.expect(t, strings.contains(string(printed), `"demo"`))
			testing.expect(t, stored)
		} else {
			testing.expect_value(t, posix.WEXITSTATUS(status), 1)
			testing.expect_value(t, string(printed), "")
			testing.expect_value(t, string(said), "cannot hold the import sources\n")
			testing.expectf(t, !stored, "refusal %d opened a catalog", refuse)
		}
	}
}
