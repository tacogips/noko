#+test
#+build darwin
package main

import delegate "../../delegate"
import "base:runtime"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Send_Test_Sink :: struct {
	t: ^testing.T,
	cut, running, executable: string,
	buffer: []u8,
	used, calls, after_loss, stages, refuse_stage: int,
	failed: bool,
	backing: runtime.Allocator,
}

@(private = "file")
send_test_alloc :: proc(
	data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	sink := (^Send_Test_Sink)(data)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && loc.procedure == "send_frame_builder" {
		sink.stages += 1
		if sink.stages == sink.refuse_stage {
			sink.failed = true
			return nil, .Out_Of_Memory
		}
	}
	return sink.backing.procedure(sink.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
send_test_write :: proc(data: rawptr, bytes: string) -> bool {
	sink := (^Send_Test_Sink)(data)
	sink.calls += 1
	// A recovered descriptor would accept any later write. Record those bytes
	// too, so the driver can distinguish a stopped stream from a repaired one.
	cut := -1
	running := strings.contains(bytes, `"state":"Running"`)
	if sink.failed {
		sink.after_loss += 1
	} else {
		routing := strings.contains(bytes, `"type":"routing"`)
		terminal := strings.contains(bytes, `"state":"Completed"`)
		switch sink.cut {
		case "routing-zero", "signal-after-loss", "stderr", "fresh":
			if routing {cut = 0}
		case "routing-prefix", "settle", "preview-routing":
			if routing {cut = 19}
		case "refusal":
			if routing {
				testing.expect(sink.t, os.remove(sink.executable) == nil)
				cut = 19
			}
		case "starting":
			if strings.contains(bytes, `"state":"Starting"`) {cut = 17}
		case "running":
			if running {cut = 17}
		case "terminal":
			if terminal {cut = 17}
		case "output":
			if strings.has_prefix(bytes, `{"body":`) {cut = 14}
		case "between":
			if strings.has_prefix(bytes, `{"body":`) {cut = strings.index(bytes, "\n") + 1}
		case "error":
			if strings.contains(bytes, `"type":"error"`) {cut = 18}
		case "truncated":
			if strings.contains(bytes, `"type":"truncated"`) {cut = strings.index(bytes, "\n") + 1 + 17}
		case "interrupt":
			if strings.has_prefix(bytes, `{"message":"interrupted;`) {cut = 25}
		case "detach", "host-interrupt":
			if strings.contains(bytes, `"type":"detached"`) {cut = 19}
		case "preview":
			if strings.has_prefix(bytes, "proposal ") {cut = 13}
		case "preview-body":
			if strings.has_prefix(bytes, "proposal ") {
				// Header succeeds. Only the very next attempted write is cut.
				sink.cut = "next-preview-write"
			}
		case "next-preview-write":
			cut = 1
		}
		if cut >= 0 {sink.failed = true}
	}
	used := len(bytes) if cut < 0 else cut
	if !testing.expect(sink.t, used <= len(bytes) && used <= len(sink.buffer) - sink.used) {return false}
	copy(sink.buffer[sink.used:sink.used+used], bytes[:used])
	sink.used += used
	if running && sink.running != "" {
		testing.expect(sink.t, os.write_entire_file(sink.running, "") == nil)
	}
	return cut < 0
}

@(private = "file")
send_test_child :: proc(parent, child: string) -> bool {
	return parent != "" && len(child) > len(parent) + 1 &&
		strings.has_prefix(child, parent) && child[len(parent)] == '/'
}

@(private = "file")
send_test_launch :: proc(
	t: ^testing.T, q: delegate.Launch_Request, proposal: ^Turn_Call, sink: ^Send_Test_Sink,
) -> int {
	if sink.refuse_stage > 0 {
		sink.backing = context.temp_allocator
		context.temp_allocator = {send_test_alloc, sink}
		// Odin restores context on leaving this block. Keep the launch inside
		// the allocator scope so the selected frame really fails to allocate.
		code := launch(q, proposal, send_test_write, sink)
		testing.expect_value(t, sink.stages, sink.refuse_stage)
		return code
	}
	if sink.cut != "stderr" {return launch(q, proposal, send_test_write, sink)}

	// Only this command gets a broken diagnostic descriptor. The test runner
	// retains its original stderr, including when the injected send fails.
	saved := posix.FD(posix.fcntl(2, .DUPFD_CLOEXEC, i32(3)))
	if !testing.expect(t, saved >= 0) {return -1}
	defer testing.expect(t, posix.close(saved) == .OK)
	pipes: [2]posix.FD
	if !testing.expect(t, posix.pipe(&pipes) == .OK) {return -1}
	defer testing.expect(t, posix.close(pipes[1]) == .OK)
	if !testing.expect(t, posix.close(pipes[0]) == .OK &&
		posix.fcntl(pipes[1], .SETFD, posix.FD_CLOEXEC) == 0 && posix.dup2(pipes[1], 2) == 2) {return -1}
	defer testing.expect(t, posix.dup2(saved, 2) == 2)
	return launch(q, proposal, send_test_write, sink)
}

// tests/completion_output/send.py supplies one private process per cut and
// checks the wire prefix, diagnostic, and reopened store against the fixture.
@(test)
delegate_send_reports_incomplete_jsonl_through_launch :: proc(t: ^testing.T) {
	cut, configured := os.lookup_env_alloc("NOKO_TEST_SEND_CUT", context.allocator)
	if !testing.expect(t, configured, "run via tests/completion_output/send.py") {return}
	defer delete(cut)
	executable, found := os.lookup_env_alloc("NOKO_TEST_SEND_EXEC", context.allocator)
	if !testing.expect(t, found) {return}
	defer delete(executable)
	home, home_found := os.lookup_env_alloc("NOKO_TEST_SEND_AGENT_HOME", context.allocator)
	if !testing.expect(t, home_found) {return}
	defer delete(home)
	root := posix.getenv("NOKO_TEST_SEND_ROOT")
	model := posix.getenv("NOKO_TEST_SEND_MODEL")
	if !testing.expect(t, root != nil && model != nil && string(model) != "") {return}
	system_home := process_home()
	if !testing.expect(t, len(string(root)) > 1 && string(root)[0] == '/' &&
		send_test_child(string(root), system_home) && send_test_child(string(root), home) &&
		send_test_child(home, executable), "private fixture required") {return}

	topic := "topic:general"
	message := "offline acceptance"
	hosted := cut == "detach" || cut == "host-interrupt"
	is_preview := strings.has_prefix(cut, "preview")
	call: Turn_Call
	if is_preview {
		// These environment values are borrowed across launch from the process,
		// independently of launch's polling allocator resets.
		store := posix.getenv("NOKO_TEST_SEND_BOARD")
		version := posix.getenv("NOKO_TEST_SEND_VERSION")
		revision := posix.getenv("NOKO_TEST_SEND_REVISION")
		request := posix.getenv("NOKO_TEST_SEND_MESSAGE")
		if !testing.expect(t, store != nil && version != nil && revision != nil && request != nil) {return}
		message, topic = string(request), "topic:alpha"
		scope, _, parsed := turn_parse({
			"preview", "--store", string(store), "--topic", topic,
			"--task", "2", "--expected", string(version), "--if-revision", string(revision),
			"--profile", "local", "--target", "local", "--operation", "noko.turn.preview", "--write",
			"--", message,
		})
		if !testing.expect(t, parsed && send_test_child(system_home, string(store))) {return}
		scope.message = message
		call.scope = scope
		turn_with_live(&call, true)
		if !testing.expect(t, call.err == .None) {return}
	}
	flag := "--detach" if cut == "detach" else "--local"
	args := [?]string{message, "--authorize-launch", "--agent", "claude-code", "--executable", executable,
		"--home", home, "--model", string(model), "--output", "jsonl", "--topic", topic, "--deadline-ms", "30000", flag}
	last := len(args) - 1 if hosted && cut != "detach" else len(args)
	command, usage, unsupported := delegate.parse_send(args[:last])
	q, parsed := command.(delegate.Launch_Request)
	if !testing.expect(t, parsed && usage == .None && unsupported == .None) {return}

	buffer, alloc := make([]u8, 2 * 1024 * 1024)
	if !testing.expect(t, alloc == nil) {return}
	defer delete(buffer)
	sink := Send_Test_Sink{t = t, cut = cut, executable = executable, running = "running-observed", buffer = buffer}
	switch cut {
	case "stage-routing": sink.refuse_stage = 1
	case "stage-progress": sink.refuse_stage = 2
	case "stage-result": sink.refuse_stage = 5
	}
	code := send_test_launch(t, q, &call if is_preview else nil, &sink)
	testing.expect_value(t, code, 1)
	testing.expect(t, sink.failed, "cut was reached")
	testing.expect_value(t, sink.after_loss, 0)
	if is_preview {
		testing.expect(t, call.err == .None && call.admission != {} && call.drone != {},
			"guarded preview ran with the admitted drone")
	}
	testing.expect(t, os.write_entire_file("accepted.stdout", buffer[:sink.used]) == nil)
	if cut == "fresh" {
		fresh := Send_Test_Sink{t = t, buffer = buffer}
		testing.expect_value(t, launch(q, nil, send_test_write, &fresh), 0)
		testing.expect(t, fresh.calls > 0 && !fresh.failed)
		testing.expect(t, os.write_entire_file("fresh.stdout", buffer[:fresh.used]) == nil)
	}
}
