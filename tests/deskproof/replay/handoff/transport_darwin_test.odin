#+build darwin
package handoff

import "base:runtime"
import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import link "../../transport/link"
import wh "../../../../odin/workerhost"

@(test)
handoff_transport_preserves_exact_operands_without_expected_outputs :: proc(t: ^testing.T) {
	row := Row{dispatched = true, event = {.offerTakeExact, "", SERIAL_MAX, PLAN_A, .Taken}}
	row.event.input.stamp = 2
	first_buf, second_buf: [128]u8
	first, encoded := request_body(first_buf[:], row)
	if !testing.expect(t, encoded) {return}
	c := link.Cursor{data = first}
	testing.expect_value(t, link.get_be(&c, u8), u8(2))
	testing.expect_value(t, link.get_be(&c, u16), u16(Op.offerTakeExact)+1)
	testing.expect_value(t, link.get_be(&c, u64), SERIAL_MAX)
	testing.expect_value(t, link.get_be(&c, u64), u64(2))
	testing.expect(t, link.exact(&c))

	row.after = {phase = .Retired, issued = 1, physical = true, ticket = 7}
	row.history = {expected = .Indeterminate}
	row.event.result = .Refused
	row.event.input.grant = 99
	second, encoded_again := request_body(second_buf[:], row)
	testing.expect(t, encoded_again && bytes.equal(first, second))
}

@(test)
handoff_transport_start_uses_bound_selector :: proc(t: ^testing.T) {
	s := Site{"physical_independent_ticket_run.itf.json", 0}
	event := Event{op = .init, arg = "physical"}
	start, ok := trace_start(s, event, .Current, .Physical)
	testing.expect(t, ok && start == (Start{physical = true}))
	start, ok = trace_start(Site{"trace.itf.json", 0}, event, .Current, .Independent)
	testing.expect(t, ok && start == (Start{physical = true, hub_before = 6}))
	_, ok = trace_start(s, event, .Current, .Serial)
	testing.expect(t, !ok)
}

@(test)
handoff_frozen_words_preserve_first_divergence :: proc(t: ^testing.T) {
	for baseline, i in ([2][]byte{FROZEN_PHYSICAL, FROZEN_SERIAL}) {
		start := link.Start.Physical if i == 0 else link.Start.Serial
		source := frozen_baseline_source(t, baseline)
		if source == "" {return}
		s := Site{"frozen-handoff", 0}
		// The checked-in complete word is the historical model observation.
		rows, decoded := decode_trace(s, baseline, context.allocator, source, "ok",
			bound = start, bound_schema = .Frozen_Handoff)
		delete(source)
		if !testing.expect(t, decoded) {return}
		defer delete(rows)
		if !testing.expect(t, compare_frozen_word(s, rows, baseline, start, context.allocator)) {return}
		rows[9].after.childFailure = .AdmissionInterrupted
		testing.expect(t, !compare_frozen_word(s, rows, baseline, start, context.allocator))
	}
}

@(private = "file")
frozen_baseline_source :: proc(t: ^testing.T, baseline: []byte) -> string {
	value, err := json.parse(baseline, .JSON, true, context.allocator)
	if !testing.expect_value(t, err, json.Error(nil)) {return ""}
	defer json.destroy_value(value, context.allocator)
	root, ok := value.(json.Object)
	if !testing.expect(t, ok) {return ""}
	meta, meta_ok := root["#meta"].(json.Object)
	if !testing.expect(t, meta_ok) {return ""}
	source, source_ok := meta["source"].(json.String)
	if !testing.expect(t, source_ok) {return ""}
	copy, err_copy := strings.clone(string(source), context.allocator)
	if !testing.expect_value(t, err_copy, nil) {return ""}
	return copy
}

@(test)
handoff_replay_runs_physical_independent_ticket_prefix :: proc(t: ^testing.T) {
	start := Start{physical = true, hub_before = 6}
	initial := Projection{physical = true, owner = true, live = true, nextSession = 1,
		hubCounter = 6, frozen = PLAN_A, actual = PLAN_A}
	rows: [5]Row
	rows[0] = {Event{.init, "physical", 0, PLAN_A, .Idle}, initial, true, {}}

	published := initial
	published.offer, published.serial, published.offerKey = 1, 1, 2
	rows[1] = {Event{.offerSuccessor, "", 2, PLAN_A, .Published}, published, true, {}}
	rows[2] = {Event{.offerTakeExact, "", 1, PLAN_A, .Refused}, published, true, {}}

	taken := published
	taken.offer, taken.offerKey = 0, 0
	taken.takenSerial, taken.takenKey = 1, 2
	exact := PLAN_A
	exact.stamp = 2
	rows[3] = {Event{.offerTakeExact, "", 1, exact, .Taken}, taken, true, {}}
	allocated := taken
	allocated.ticket, allocated.hubCounter = 7, 7
	rows[4] = {Event{.allocateTicket, "", 2, PLAN_A, .Allocated}, allocated, true, {}}
	testing.expect(t, replay("independent-ticket", rows[:], context.allocator, start))
	rows[4].after.ticket = 1
	testing.expect(t, !replay("independent-ticket-wrong-ticket", rows[:], context.allocator, start))
}

@(private = "file")
slot_absent :: proc(fd: posix.FD) -> bool {
	st: posix.stat_t
	return posix.fstat(fd, &st) != .OK && posix.errno() == .EBADF
}

@(private = "file")
mount_test_slot :: proc(t: ^testing.T, path: cstring, target: posix.FD, flags := posix.O_Flags{.CLOEXEC}) -> bool {
	if !testing.expect(t, slot_absent(target), "launch slot must be free in the test process") {return false}
	fd := posix.open(path, flags)
	if !testing.expect(t, fd >= 0) {return false}
	if fd == target {return true}
	mounted := posix.dup2(fd, target) == target
	closed := posix.close(fd)
	return testing.expect(t, mounted && closed == .OK)
}

@(private = "file")
test_path :: proc(path: string, buf: ^link.Path) -> cstring {
	assert(len(path) < len(buf))
	copy(buf[:], path)
	buf[len(path)] = 0
	return cstring(raw_data(buf[:]))
}

@(test)
handoff_transport_ordinary_ignores_inherited_descriptors :: proc(t: ^testing.T) {
	when !BOUND {
		root_buf: [posix.PATH_MAX]byte
		root, ok := make_home(Site{"ordinary descriptor control", 0}, &root_buf)
		if !testing.expect(t, ok) {return}
		defer testing.expect_value(t, os.remove_all(root), nil)
		path_buf: link.Path
		path := fmt.bprintf(path_buf[:], "%s/trace.itf.json", root)
		if !testing.expect_value(t, os.write_entire_file(path, ENQUEUE_TRACE), nil) {return}
		testing.expect(t, check_trace(path, context.allocator))

		file := test_path(path, &path_buf)
		if !mount_test_slot(t, file, link.RECORD_FD) {return}
		defer testing.expect_value(t, posix.close(link.RECORD_FD), .OK)
		if !mount_test_slot(t, file, link.PROJECTION_FD) {return}
		defer testing.expect_value(t, posix.close(link.PROJECTION_FD), .OK)
		for fd in ([2]posix.FD{link.RECORD_FD, link.PROJECTION_FD}) {
			if !testing.expect_value(t, posix.lseek(fd, 1, .SET), posix.off_t(1)) {return}
		}
		testing.expect(t, check_trace(path, context.allocator))
		for fd in ([2]posix.FD{link.RECORD_FD, link.PROJECTION_FD}) {
			testing.expect_value(t, posix.lseek(fd, 0, .CUR), posix.off_t(1))
		}
	}
}

@(test)
handoff_transport_bound_rejects_missing_corrupt_unreadable_record_and_extra_path :: proc(t: ^testing.T) {
	root_buf: [posix.PATH_MAX]byte
	root, ok := make_home(Site{"bound early failures", 0}, &root_buf)
	if !testing.expect(t, ok) {return}
	defer testing.expect_value(t, os.remove_all(root), nil)
	path_buf: link.Path
	path := fmt.bprintf(path_buf[:], "%s/trace.itf.json", root)
	if !testing.expect_value(t, os.write_entire_file(path, ENQUEUE_TRACE), nil) {return}
	file := test_path(path, &path_buf)
	Fault :: enum {Missing, Corrupt, Unreadable, Extra_Path}
	for fault in Fault {
		if fault != .Missing {
			flags := posix.O_Flags{.CLOEXEC}
			if fault == .Unreadable {flags += {.WRONLY}}
			if !mount_test_slot(t, file, link.RECORD_FD, flags) {return}
		}
		if !mount_test_slot(t, file, link.PROJECTION_FD) {
			if fault != .Missing {testing.expect_value(t, posix.close(link.RECORD_FD), .OK)}
			return
		}
		args := [4]string{"runner", "handoff", path, "/unexpected.itf.json"}
		argc := len(args) if fault == .Extra_Path else len(args)-1
		testing.expect(t, !check_bound_trace(path, args[:argc], context.allocator), fmt.tprint(fault))
		if !testing.expect(t, slot_absent(link.RECORD_FD) && slot_absent(link.PROJECTION_FD)) {return}
	}
}

@(test)
handoff_transport_cleanup_keeps_first_error_and_reused_slots :: proc(t: ^testing.T) {
	root_buf: [posix.PATH_MAX]byte
	root, made := make_home(Site{"bound close failures", 0}, &root_buf)
	if !testing.expect(t, made) {return}
	defer testing.expect_value(t, os.remove_all(root), nil)
	s := Site{root, 0}
	path_buf: link.Path
	path := fmt.bprintf(path_buf[:], "%s/sentinel", root)
	if !testing.expect_value(t, os.write_entire_file(path, "sentinel"), nil) {return}
	file := test_path(path, &path_buf)

	// A slot absent at entry may be opened by later work. Cleanup must
	// consult the captured custody, even if both slots are now occupied.
	absent, known := inherit_launch(s)
	if !testing.expect(t, known && absent == (Launch_Custody{})) {return}
	for fd in ([2]posix.FD{link.RECORD_FD, link.PROJECTION_FD}) {
		if !mount_test_slot(t, file, fd) {return}
	}
	cleanup: [2]link.Error
	testing.expect_value(t, close_launch(s, &absent, &cleanup), 0)
	custody, checked := inherit_launch(s)
	if !testing.expect(t, checked && custody.record && custody.projection) {return}

	if !testing.expect_value(t, posix.close(link.PROJECTION_FD), .OK) {return}
	testing.expect_value(t, close_launch(s, &custody, &cleanup), 1)
	if !testing.expect(t, slot_absent(link.RECORD_FD)) {return}
	for fd in ([2]posix.FD{link.RECORD_FD, link.PROJECTION_FD}) {
		if !mount_test_slot(t, file, fd) {return}
	}
	custody, checked = inherit_launch(s)
	if !testing.expect(t, checked && custody.record && custody.projection) {return}

	now, clock_err := link.now_ms()
	if !testing.expect_value(t, clock_err, .None) {return}
	end, deadline_err := link.ordinary_end(now, max(u64))
	if !testing.expect_value(t, deadline_err, .None) {return}
	logs: link.Diagnostic_Logs
	_, log_err := link.create_diagnostics(&logs, root, end)
	// Fault: close both kernel handles after custody so both caller close
	// attempts fail. The first operational error must remain authoritative.
	testing.expect_value(t, posix.close(link.PROJECTION_FD), .OK)
	testing.expect_value(t, posix.close(link.RECORD_FD), .OK)
	client: link.Client
	cut := link.First_Cut{field = "launch.open"}
	first := link.Error.Identity
	done := finish_companion(s, &logs, &client, {}, root, end, first, &cut, &custody)
	if !testing.expect_value(t, log_err, .None) ||
	   !testing.expect_value(t, done, first) ||
	   !testing.expect_value(t, custody, Launch_Custody{}) {return}

	report := read_test_report(t, root)
	if report == nil {return}
	defer json.destroy_value(report, context.allocator)
	testing.expect_value(t, report["firstError"].(json.String), json.String("Identity"))
	cut_obj, ok := report["firstCut"].(json.Object)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, cut_obj["field"].(json.String), json.String("launch.open"))
	errors, is_array := report["cleanupErrors"].(json.Array)
	if !testing.expect(t, is_array && len(errors) == 2) {return}
	for value in errors {testing.expect_value(t, value.(json.String), json.String("Close"))}
	for fd in ([2]posix.FD{link.RECORD_FD, link.PROJECTION_FD}) {
		if !mount_test_slot(t, file, fd) {return}
	}
	testing.expect_value(t, close_launch(s, &custody, &cleanup), 0)
	for fd in ([2]posix.FD{link.RECORD_FD, link.PROJECTION_FD}) {
		first_byte: u8
		testing.expect_value(t, posix.read(fd, &first_byte, 1), 1)
		testing.expect_value(t, first_byte, u8('s'))
		testing.expect_value(t, posix.close(fd), .OK)
	}
}

@(private = "file")
read_test_report :: proc(t: ^testing.T, root: string) -> json.Object {
	path_buf: link.Path
	path := fmt.bprintf(path_buf[:], "%s/companion.json", root)
	data, read := os.read_entire_file(path, context.allocator)
	if !testing.expect_value(t, read, nil) {return nil}
	defer delete(data)
	value, err := json.parse(data, .JSON, true, context.allocator)
	if !testing.expect_value(t, err, nil) {return nil}
	report, ok := value.(json.Object)
	if !testing.expect(t, ok) {
		json.destroy_value(value, context.allocator)
		return nil
	}
	return report
}

@(private = "file")
sealed_test_passed :: proc(output, name: string) -> bool {
	if strings.contains(output, "No test found for the name") ||
	   strings.contains(output, "Memory failure in `") ||
	   strings.contains(output, "+++ leak ") || strings.contains(output, "+++ bad free ") {return false}

	state_buf: link.Path
	expected_state := fmt.bprintf(state_buf[:], "Test #0 handoff.%s changed state to ", name)
	running, successful, finished := false, false, false
	lines := output
	for line in strings.split_lines_iterator(&lines) {
		if at := strings.index(line, "Test #"); at >= 0 && strings.contains(line[at:], " changed state to ") {
			if finished || !strings.has_prefix(line[at:], expected_state) {return false}
			switch line[at+len(expected_state):] {
			case "Running.":
				if running {return false}
				running = true
			case "Successful.":
				if !running || successful {return false}
				successful = true
			case:
				return false
			}
		}
		if strings.has_prefix(line, "Finished ") {
			prefix :: "Finished 1 test in "
			suffix :: ". The test was successful."
			if !successful || finished || !strings.has_prefix(line, prefix) ||
			   !strings.has_suffix(line, suffix) || len(line) <= len(prefix)+len(suffix) {return false}
			elapsed := line[len(prefix):len(line)-len(suffix)]
			if elapsed[0] < '0' || elapsed[0] > '9' || !strings.has_suffix(elapsed, "s") ||
			   strings.contains_any(elapsed, " \t") {return false}
			finished = true
		}
	}
	return finished
}

// The bound path verifies the running image itself. Run these controls in a
// private, sealed copy of the test executable, where the ABI slots are ours.
@(private = "file")
run_sealed_test :: proc(t: ^testing.T, name: string) -> bool {
	if posix.getenv("NOKO_HANDOFF_SEALED_TEST") != nil {return true}
	root_buf: [posix.PATH_MAX]byte
	root, ok := make_home(Site{name, 0}, &root_buf)
	if !testing.expect(t, ok) {return false}
	defer testing.expect_value(t, os.remove_all(root), nil)
	exe, err := os.get_executable_path(context.allocator)
	if !testing.expect_value(t, err, nil) {return false}
	defer delete(exe)
	path_buf: link.Path
	path := fmt.bprintf(path_buf[:], "%s/runner", root)
	if !testing.expect_value(t, os.copy_file(path, exe), nil) ||
	   !testing.expect_value(t, posix.chmod(test_path(path, &path_buf), transmute(posix.mode_t)u16(0o500)), .OK) {
		return false
	}
	arg_buf, env_buf, log_buf: link.Path
	arg := fmt.bprintf(arg_buf[:], "-tests:handoff.%s", name)
	tmp := fmt.bprintf(env_buf[:], "TMPDIR=%s", root)
	log_path := fmt.bprintf(log_buf[:], "%s/child.log", root)
	// Use one private file for both streams so their diagnostic order survives.
	log_file, open_err := os.open(log_path, {.Read, .Write, .Create, .Excl}, {.Read_User, .Write_User})
	if !testing.expect_value(t, open_err, nil) {return false}
	defer testing.expect_value(t, os.close(log_file), nil)
	child, start_err := os.process_start({
		command = {path, arg}, env = {tmp, "NOKO_HANDOFF_SEALED_TEST=1"},
		working_dir = root, stdout = log_file, stderr = log_file,
	})
	if !testing.expect_value(t, start_err, nil) {return false}
	started := time.tick_now()
	state, wait_err := os.process_wait(child, 0)
	for wait_err == os.General_Error.Timeout && time.tick_since(started) < 120*time.Second {
		time.sleep(10*time.Millisecond)
		state, wait_err = os.process_wait(child, 0)
	}
	if wait_err != nil {
		testing.expect_value(t, os.process_kill(child), nil)
		reap_err: os.Error
		state, reap_err = os.process_wait(child)
		testing.expect_value(t, reap_err, nil)
	}
	_, seek_err := os.seek(log_file, 0, .Start)
	if !testing.expectf(t, seek_err == nil, "sealed child %s log seek: %v (wait: %v, exit: %d, signal: %d)",
	                    name, seek_err, wait_err, state.exit_code, state.signal) {return false}
	output, read_err := os.read_entire_file(log_file, context.allocator)
	if !testing.expectf(t, read_err == nil, "sealed child %s log read: %v (wait: %v, exit: %d, signal: %d)",
	                    name, read_err, wait_err, state.exit_code, state.signal) {return false}
	defer delete(output)
	report := string(output)
	testing.expectf(t, wait_err == nil && state.exited && state.success && sealed_test_passed(report, name),
	                "sealed child %s failed validation (wait: %v, exit: %d, signal: %d)\n%s",
	                name, wait_err, state.exit_code, state.signal, report)
	return false
}

@(private = "file")
fixture_pin :: proc(t: ^testing.T, path: string) -> (link.Pin, bool) {
	name: link.Path
	st: posix.stat_t
	if !testing.expect_value(t, posix.lstat(test_path(path, &name), &st), .OK) {return {}, false}
	return {u64(u32(st.st_dev)), u64(st.st_ino), u32(st.st_uid), u32(transmute(u16)st.st_mode)}, true
}

@(private = "file")
fixture_path :: proc(c: ^link.Cursor, path: string) {
	link.put_be(c, u32(len(path)))
	link.put_bytes(c, transmute([]byte)path)
}

@(private = "file")
fixture_put_pin :: proc(c: ^link.Cursor, pin: link.Pin) {
	link.put_be(c, pin.device)
	link.put_be(c, pin.inode)
	link.put_be(c, pin.uid)
	link.put_be(c, pin.mode)
}

@(private = "file")
fixture_write :: proc(t: ^testing.T, path: string, data: []byte, mode := u16(0o400)) -> bool {
	buf: link.Path
	return testing.expect_value(t, os.write_entire_file(path, data), nil) &&
		testing.expect_value(t, posix.chmod(test_path(path, &buf), transmute(posix.mode_t)mode), .OK)
}

@(private = "file")
Fixture_Launch :: struct {
	id: link.Identity,
	started, end: u64,
	root, trace, entry, record, projection: link.Path,
	raw: [8192]byte,
	size: int,
}

@(private = "file")
fixture_text :: proc(path: ^link.Path) -> string {
	return string(cstring(raw_data(path[:])))
}

@(private = "file")
make_launch_fixture :: proc(t: ^testing.T, f: ^Fixture_Launch, root: string, trace, entry: []byte,
                           schema: link.Schema, start: link.Start, rows: u32, private_route: bool) -> bool {
	copy(f.root[:], root)
	trace_path := fmt.bprintf(f.trace[:], "%s/trace.itf.json", root)
	entry_path := fmt.bprintf(f.entry[:], "%s/entry.json", root)
	_ = fmt.bprintf(f.record[:], "%s/launch.bin", root)
	_ = fmt.bprintf(f.projection[:], "%s/projection.bin", root)
	if !fixture_write(t, trace_path, trace) || !fixture_write(t, entry_path, entry) {return false}

	exe, err := os.get_executable_path(context.allocator)
	if !testing.expect_value(t, err, nil) {return false}
	defer delete(exe)
	exe_data, read := os.read_entire_file(exe, context.allocator)
	if !testing.expect_value(t, read, nil) {return false}
	defer delete(exe_data)
	model := link.digest([]byte{1})
	f.id = {
		lane = .Handoff, schema = schema, start = start, rows = rows, nonce = link.digest([]byte{2}),
		inventory = link.digest([]byte{3}), entry = link.digest(entry), model = model,
		trace = link.digest(trace), build = link.digest(exe_data),
	}
	exe_pin, exe_ok := fixture_pin(t, exe)
	root_pin, root_ok := fixture_pin(t, root)
	trace_pin, trace_ok := fixture_pin(t, trace_path)
	if !exe_ok || !root_ok || !trace_ok {return false}
	peer_buf, worker_buf: link.Path
	peer, worker: string
	peer_pin, worker_pin: link.Pin
	peer_sha, worker_sha: link.Digest
	if private_route {
		peer = fmt.bprintf(peer_buf[:], "%s/peer", root)
		worker = fmt.bprintf(worker_buf[:], "%s/noko", root)
		// Both private failure cuts precede image verification and spawn.
		// Give the sealed route real pins but no runnable peer or worker.
		if !fixture_write(t, peer, []byte{1}, 0o500) ||
		   !fixture_write(t, worker, []byte{2}, 0o500) {return false}
		peer_ok, worker_ok: bool
		peer_pin, peer_ok = fixture_pin(t, peer)
		worker_pin, worker_ok = fixture_pin(t, worker)
		if !peer_ok || !worker_ok {return false}
		peer_sha, worker_sha = link.digest([]byte{1}), link.digest([]byte{2})
	}
	fixture_encode_launch(f, exe, exe_pin, peer, peer_pin, peer_sha,
		worker, worker_pin, worker_sha, root_pin, trace_pin, len(trace))
	now, clock_err := link.now_ms()
	if !testing.expect(t, clock_err == .None && now > 20) {return false}
	f.started = now-20 // A second valid budget can change the launch hash alone.
	end, budget_err := link.hard_end(f.started, rows, 0)
	if !testing.expect_value(t, budget_err, .None) {return false}
	f.end = end
	body := link.Cursor{data = f.raw[:], offset = f.size}
	fixture_budget(&body, f.started, f.end)
	f.size = body.offset
	f.id.launch = link.digest(f.raw[:f.size])
	if !testing.expect(t, !body.bad) || !fixture_write(t, fixture_text(&f.record), f.raw[:f.size]) {return false}
	if private_route {
		projection: [512]byte
		c := link.Cursor{data = projection[:]}
		fixture_header(&c, 0x4e445050, f.id)
		hashes := [7]link.Digest{f.id.nonce, f.id.launch, f.id.inventory, f.id.entry, f.id.model, f.id.trace, f.id.build}
		for &hash in hashes {
			link.put_bytes(&c, hash[:])
		}
		fixture_put_pin(&c, peer_pin)
		link.put_bytes(&c, peer_sha[:])
		fixture_put_pin(&c, worker_pin)
		link.put_bytes(&c, worker_sha[:])
		fixture_put_pin(&c, root_pin)
		fixture_budget(&c, f.started, f.end)
		if !testing.expect(t, !c.bad) ||
		   !fixture_write(t, fixture_text(&f.projection), projection[:c.offset]) {return false}
	}
	return true
}

@(private = "file")
fixture_header :: proc(c: ^link.Cursor, magic: u32, id: link.Identity) {
	link.put_be(c, magic)
	link.put_be(c, u16(1))
	link.put_be(c, u8(id.lane))
	link.put_be(c, u8(id.schema))
	link.put_be(c, u8(id.start))
	link.put_be(c, id.rows)
}

@(private = "file")
fixture_budget :: proc(c: ^link.Cursor, started, end: u64) {
	link.put_be(c, started)
	link.put_be(c, end)
	link.put_be(c, u64(0))
}

@(private = "file")
fixture_encode_launch :: proc(f: ^Fixture_Launch, exe: string, exe_pin: link.Pin,
                              peer: string, peer_pin: link.Pin, peer_sha: link.Digest,
                              worker: string, worker_pin: link.Pin, worker_sha: link.Digest,
                              root_pin, trace_pin: link.Pin, trace_size: int) {
	c := link.Cursor{data = f.raw[:]}
	fixture_header(&c, 0x4e44504c, f.id)
	hashes := [6]link.Digest{f.id.nonce, f.id.inventory, f.id.entry, f.id.model, f.id.trace, f.id.build}
	for &hash in hashes {
		link.put_bytes(&c, hash[:])
	}
	for image, i in ([3]string{exe, peer, worker}) {
		pins := [3]link.Pin{exe_pin, peer_pin, worker_pin}
		image_hashes := [3]link.Digest{f.id.build, peer_sha, worker_sha}
		fixture_path(&c, image)
		fixture_put_pin(&c, pins[i])
		link.put_bytes(&c, image_hashes[i][:])
	}
	fixture_path(&c, fixture_text(&f.root))
	fixture_put_pin(&c, root_pin)
	fixture_path(&c, fixture_text(&f.trace))
	fixture_put_pin(&c, trace_pin)
	link.put_be(&c, u64(trace_size))
	assert(!c.bad)
	f.size = c.offset
}

@(private = "file")
fixture_check :: proc(t: ^testing.T, f: ^Fixture_Launch, projection: cstring, expected: bool,
                      allocator := context.allocator, extra_path := false) -> bool {
	if !mount_test_slot(t, cstring(raw_data(f.record[:])), link.RECORD_FD) {return false}
	if projection != nil && !mount_test_slot(t, projection, link.PROJECTION_FD) {
		testing.expect_value(t, posix.close(link.RECORD_FD), .OK)
		return false
	}
	path := fixture_text(&f.trace)
	args := [4]string{"runner", "handoff", path, "/second.itf.json"}
	accepted := check_bound_trace(path, args[:4 if extra_path else 3], allocator)
	result := testing.expect_value(t, accepted, expected)
	closed := testing.expect(t, slot_absent(link.RECORD_FD) && slot_absent(link.PROJECTION_FD))
	return result && closed
}

@(private = "file")
Launch_Mutation :: struct {
	backing: mem.Allocator,
	writer: posix.FD,
	at: posix.off_t,
	budget: [24]byte,
	fired, written, fail_allocation: bool,
}

@(private = "file")
mutate_launch_on_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                  old: rawptr, old_size: int, location: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	m := (^Launch_Mutation)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		if m.fail_allocation {
			m.fired = true
			return nil, .Out_Of_Memory
		}
		if !m.fired {
			m.fired = true
			m.written = posix.pwrite(m.writer, raw_data(m.budget[:]), len(m.budget), m.at) == len(m.budget)
		}
	}
	return m.backing.procedure(m.backing.data, mode, size, alignment, old, old_size, location)
}

@(private = "file")
reject_launch_drift :: proc(t: ^testing.T, f: ^Fixture_Launch) -> bool {
	name := cstring(raw_data(f.record[:]))
	if !testing.expect_value(t, posix.chmod(name, transmute(posix.mode_t)u16(0o600)), .OK) {return false}
	writer := posix.open(name, {.WRONLY, .CLOEXEC})
	if !testing.expect(t, writer >= 0) {return false}
	defer testing.expect_value(t, posix.close(writer), .OK)
	if !testing.expect_value(t, posix.fchmod(writer, transmute(posix.mode_t)u16(0o400)), .OK) {return false}
	m := Launch_Mutation{backing = context.allocator, writer = writer, at = posix.off_t(f.size-24)}
	c := link.Cursor{data = m.budget[:]}
	fixture_budget(&c, f.started+1, f.end+1)
	rejected := fixture_check(t, f, nil, false, {mutate_launch_on_allocate, &m})
	if !testing.expect(t, m.fired && m.written) || !rejected {return false}
	// The changed launch is valid on its own. Only the reread within the
	// original invocation should be rejected.
	return fixture_check(t, f, nil, true)
}

@(test)
handoff_transport_bound_public_admission_and_cleanup :: proc(t: ^testing.T) {
	if !run_sealed_test(t, "handoff_transport_bound_public_admission_and_cleanup") {return}
	root_buf: [posix.PATH_MAX]byte
	root, made := make_home(Site{"public launch", 0}, &root_buf)
	if !testing.expect(t, made) {return}
	defer testing.expect_value(t, os.remove_all(root), nil)
	f: Fixture_Launch
	if !make_launch_fixture(t, &f, root, transmute([]byte)ENQUEUE_TRACE, []byte{'{', '}'},
	                        .Historical, .Init, 5, false) {return}
	if !fixture_check(t, &f, nil, true) {return}
	if !fixture_check(t, &f, nil, false, extra_path = true) {return}
	if !fixture_check(t, &f, cstring(raw_data(f.record[:])), false) {return}

	trace := cstring(raw_data(f.trace[:]))
	if !testing.expect_value(t, posix.chmod(trace, transmute(posix.mode_t)u16(0o600)), .OK) {return}
	if !fixture_check(t, &f, nil, false) {return}
	// The launch is still valid when the trace allocator fails.
	if !testing.expect_value(t, posix.chmod(trace, transmute(posix.mode_t)u16(0o400)), .OK) {return}
	m := Launch_Mutation{fail_allocation = true, backing = context.allocator}
	if !fixture_check(t, &f, nil, false, {mutate_launch_on_allocate, &m}) ||
	   !testing.expect(t, m.fired) {return}
	if !reject_launch_drift(t, &f) {return}

	// Preserve size and valid decoded rows, but change the sealed trace digest.
	replacement_buf: [len(ENQUEUE_TRACE)]byte
	copy(replacement_buf[:], ENQUEUE_TRACE)
	timestamp := strings.index(ENQUEUE_TRACE, `"timestamp":`) + len(`"timestamp":`)
	if !testing.expect(t, timestamp >= len(`"timestamp":`) && timestamp < len(replacement_buf)) {return}
	replacement_buf[timestamp] = '2' if replacement_buf[timestamp] == '1' else '1'
	if !testing.expect_value(t, posix.chmod(trace, transmute(posix.mode_t)u16(0o600)), .OK) ||
	   !fixture_write(t, fixture_text(&f.trace), replacement_buf[:]) {return}
	if !fixture_check(t, &f, nil, false) {return}

	// Keep the header and earlier rows intact while refusing a malformed
	// last row. This must fail before any fixture observes a prefix.
	copy(replacement_buf[:], ENQUEUE_TRACE)
	edge :: `"index":4`
	last := strings.last_index(ENQUEUE_TRACE, edge)
	if !testing.expect(t, last >= 0) {return}
	replacement_buf[last+len(edge)-1] = '3'
	if !testing.expect_value(t, posix.chmod(trace, transmute(posix.mode_t)u16(0o600)), .OK) ||
	   !fixture_write(t, fixture_text(&f.trace), replacement_buf[:]) {return}
	testing.expect(t, fixture_check(t, &f, nil, false))
}

@(test)
handoff_transport_bound_frozen_rejects_launch_hash_drift :: proc(t: ^testing.T) {
	if !run_sealed_test(t, "handoff_transport_bound_frozen_rejects_launch_hash_drift") {return}
	for baseline, i in ([2][]byte{FROZEN_PHYSICAL, FROZEN_SERIAL}) {
		root_buf: [posix.PATH_MAX]byte
		root, made := make_home(Site{"frozen launch", 0}, &root_buf)
		if !testing.expect(t, made) {return}
		defer testing.expect_value(t, os.remove_all(root), nil)
		start := link.Start.Physical if i == 0 else link.Start.Serial
		source := frozen_baseline_source(t, baseline)
		if source == "" {return}
		defer delete(source)
		word, replaced := strings.replace(string(baseline), `"status":"ok"`, `"status":"violation"`, 1, context.allocator)
		if !testing.expect(t, replaced) {return}
		defer delete(word)
		entry_buf: [4096]byte
		hash := link.digest_text(link.digest([]byte{1}))
		entry := fmt.bprintf(entry_buf[:],
			`{{"model":{{"path":%q,"sha256":"%s"}},"generator_options":[%q],"negative":[0,0,0,0],"route":"public","lane":"handoff","rows":12,"schema":2,"start":%d}}`,
			source, string(hash[:]), source, u8(start))
		f: Fixture_Launch
		if !make_launch_fixture(t, &f, root, transmute([]byte)word, transmute([]byte)entry,
		                        .Frozen_Handoff, start, 12, false) {return}
		if !fixture_check(t, &f, nil, true) ||
		   !fixture_check(t, &f, cstring(raw_data(f.record[:])), false) ||
		   !reject_launch_drift(t, &f) {return}
	}
}

@(test)
handoff_transport_bound_private_projection_and_partial_diagnostics_cleanup :: proc(t: ^testing.T) {
	if !run_sealed_test(t, "handoff_transport_bound_private_projection_and_partial_diagnostics_cleanup") {return}
	Fault :: enum {Missing_Projection, Rejected_Projection, Consumed_Projection, Partial_Diagnostics}
	entry :: `{"waits":[],"lane":"handoff","route":"private","schema":1,"start":1,"rows":5}`
	for fault in Fault {
		root_buf: [posix.PATH_MAX]byte
		root, made := make_home(Site{"private launch", 0}, &root_buf)
		if !testing.expect(t, made) {return}
		defer testing.expect_value(t, os.remove_all(root), nil)
		f: Fixture_Launch
		if !make_launch_fixture(t, &f, root, transmute([]byte)ENQUEUE_TRACE, transmute([]byte)string(entry),
		                        .Historical, .Init, 5, true) {return}
		projection := cstring(raw_data(f.projection[:]))
		report_error, first_cut := "Record", "launch.open"
		logs_complete, cleanup_count := true, 0
		existing_buf: link.Path
		switch fault {
		case .Missing_Projection:
			testing.expect(t, fixture_check(t, &f, nil, false))
			for leaf in ([3]string{"companion.log", "companion.stderr.log", "companion.json"}) {
				path_buf: link.Path
				path := fmt.bprintf(path_buf[:], "%s/%s", root, leaf)
				st: posix.stat_t
				testing.expect(t, posix.lstat(test_path(path, &path_buf), &st) != .OK && posix.errno() == .ENOENT)
			}
			continue
		case .Rejected_Projection:
			// A valid sealed launch file is not a projection record.
			projection = cstring(raw_data(f.record[:]))
		case .Consumed_Projection:
			// The projection matches. Link consumes it before it reads the
			// separately pinned entry, which now has a different digest.
			path := fixture_text(&f.entry)
			mode_ok := posix.chmod(cstring(raw_data(f.entry[:])), transmute(posix.mode_t)u16(0o600)) == .OK
			if !testing.expect(t, mode_ok) || !fixture_write(t, path, []byte{'{', '}'}) {return}
			report_error = "Digest"
		case .Partial_Diagnostics:
			path := fmt.bprintf(existing_buf[:], "%s/companion.stderr.log", root)
			if !fixture_write(t, path, []byte{'x'}, 0o600) {return}
			report_error, first_cut = "Path", "diagnostics"
			logs_complete, cleanup_count = false, 1
		}
		if !fixture_check(t, &f, projection, false) {return}
		report := read_test_report(t, root)
		if report == nil {return}
		defer json.destroy_value(report, context.allocator)
		testing.expect_value(t, report["firstError"].(json.String), json.String(report_error))
		cut, ok := report["firstCut"].(json.Object)
		if !testing.expect(t, ok) {return}
		testing.expect_value(t, cut["field"].(json.String), json.String(first_cut))
		testing.expect_value(t, report["pid"].(json.Integer), json.Integer(0))
		testing.expect_value(t, report["logsComplete"].(json.Boolean), json.Boolean(logs_complete))
		testing.expect_value(t, report["cleanupCount"].(json.Integer), json.Integer(cleanup_count))
		_, stdout_ok := report["stdout"].(json.Object)
		testing.expect(t, stdout_ok)
		if fault == .Partial_Diagnostics {
			sentinel, err := os.read_entire_file(fixture_text(&existing_buf), context.allocator)
			if !testing.expect_value(t, err, nil) {return}
			defer delete(sentinel)
			testing.expect_value(t, string(sentinel), "x")
		}
	}
}

@(test)
handoff_transport_lexical_operand_golden :: proc(t: ^testing.T) {
	buf: [128]u8
	row := Row{dispatched = true, event = {.beforeQueue, "Prepared_Ack", 1, PLAN_A, .Observed}}
	word, ok := request_body(buf[:], row)
	// Action, frozen op 32, first lexical alternative. No symbolic key or
	// expected outcome is sent to the live pre-send hook.
	testing.expect(t, ok && bytes.equal(word, []u8{2, 0, 32, 0, 1}))
	row.event.arg = "Start_Ack"
	word, ok = request_body(buf[:], row)
	testing.expect(t, ok && bytes.equal(word, []u8{2, 0, 32, 0, 2}))
	row.event.arg = "PreparedFlushed"
	_, ok = request_body(buf[:], row)
	testing.expect(t, !ok)

	row.event.op, row.event.arg = .frame, "Reserved"
	word, ok = request_body(buf[:], row)
	testing.expect(t, ok && bytes.equal(word, []u8{2, 0, 10, 0, 0, 0, 0, 0, 0, 0, 1, 0, 3}))
}

@(test)
handoff_transport_counted_cut_golden_and_single_field_refusals :: proc(t: ^testing.T) {
	golden := [22]u8{1 = 4, 5 = 2, 9 = 1, 13 = 1, 21 = 22}
	c := link.Cursor{data = golden[:]}
	testing.expect_value(t, get_cut(&c, 4, 2), i64(22))
	testing.expect(t, link.exact(&c))
	for byte_index in ([4]int{1, 5, 9, 13}) {
		mutated := golden
		mutated[byte_index] += 1
		c = {data = mutated[:]}
		_ = get_cut(&c, 4, 2)
		testing.expect(t, c.bad)
	}
	for length in 0..<len(golden) {
		c = {data = golden[:length]}
		_ = get_cut(&c, 4, 2)
		testing.expect(t, c.bad)
	}
	trailing: [23]u8
	copy(trailing[:], golden[:])
	c = {data = trailing[:]}
	_ = get_cut(&c, 4, 2)
	testing.expect(t, !link.exact(&c))
}

@(test)
handoff_transport_checks_reopened_reserved_record_and_immutable_wire :: proc(t: ^testing.T) {
	s := Site{"reserved readback control", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	f: Fixture
	defer testing.expect(t, close_fixture(s, &f, home))
	if !testing.expect(t, open_fixture(s, &f, home, context.allocator)) {return}
	idle, state := wh.desktop_slot_read(f.dir, 0)
	if !testing.expect_value(t, state, wh.Desktop_Slot_Read.Valid) {return}
	pid := wh.desktop_pid()
	wire := wh.Desktop_Record{
		slot = 0, generation = 1, ticket = 1, child = pid, child_birth = wh.desktop_birth(pid),
		binding = {app = {f.stamp.root.device, f.stamp.root.inode}, lifetime = idle.lifetime,
			mode = 2, store = {f.target.binding.root.device, f.target.binding.root.inode},
			number = 1, operation = {0 = 1}},
	}
	prior := idle
	for phase in ([3]wh.Desktop_Slot_Phase{.Intent, .Prepared, .Confirmed}) {
		written, ok := wh.desktop_slot_write(f.dir, prior, wh.desktop_slot_record(wire, phase))
		if !testing.expect(t, ok) {return}
		reopened, status := wh.desktop_slot_read(f.dir, 0)
		if !testing.expect(t, status == .Valid && reopened == written) {return}
		prior = reopened
	}
	name: [40]u8
	leaf := wh.desktop_slot_name(0, "record", &name)
	st: posix.stat_t
	if !testing.expect_value(t, posix.fstatat(posix.FD(f.dir), leaf, &st, {.SYMLINK_NOFOLLOW}), .OK) {return}
	raw := (cast(^[size_of(prior)]u8)&prior)[:]
	sample := Native_Slot{phase = .Confirmed, pin = {u64(u32(st.st_dev)), u64(st.st_ino),
		u32(st.st_uid), u32(transmute(u16)st.st_mode)}, digest = link.digest(raw), record = prior}
	first: link.First_Cut
	if !testing.expect(t, check_slot_bytes(s, &first, "native.named.record", &sample, 0, &wire)) {return}
	twin := wire
	twin.child_birth += 1
	testing.expect(t, !check_slot_bytes(s, &first, "native.named.record", &sample, 0, &twin))
	testing.expect_value(t, first.field, "native.named.record")
	twin = wire
	twin.binding.operation[0] += 1
	testing.expect(t, !check_slot_bytes(s, &first, "native.named.record", &sample, 0, &twin))
	testing.expect_value(t, first.field, "native.named.record")
	sample.record.checksum[0] += 1
	damage := (cast(^[size_of(sample.record)]u8)&sample.record)[:]
	sample.digest = link.digest(damage)
	testing.expect(t, !check_slot_bytes(s, &first, "native.named.record", &sample, 0, &wire))
	testing.expect_value(t, first.field, "native.record.checksum")
}

@(test)
handoff_transport_callback_requires_the_immutable_report :: proc(t: ^testing.T) {
	s := Site{"Prepare report control", 10}
	result := "false/Starting/0/AdmissionInterrupted"
	cut := Native_Cut{
		pid = 71, birth = 81, ticket = 1, generation = 1, deadline = 3100,
		wire = {binding = {number = 1}},
		hook_at = 120, lost_at = 3100, store_at = 3110,
		report_ready = true, child_exited = true, exit_pid = 71, exit_status = 1,
		callback = {2, 1, 118, 3101, 0, 71, 81, 1, 1, 3100, 1},
		result_pin = {1, 82, 501, 0o100600}, completion_pin = {1, 83, 501, 0o100600},
		store_pin = {1, 84, 501, 0o40700},
		result_size = u32(len(result)),
	}
	copy(cut.result[:], transmute([]u8)result)
	first := link.First_Cut{row = 10, occurrence = 10}
	if !testing.expect(t, check_callback(s, &first, &cut, .AdmissionInterrupted)) {return}
	twin := cut
	twin.callback[4] = 1
	testing.expect(t, !check_callback(s, &first, &twin, .AdmissionInterrupted))
	testing.expect_value(t, first.field, "native.callback.return")
	twin = cut
	twin.callback[3] = 3099
	testing.expect(t, !check_callback(s, &first, &twin, .AdmissionInterrupted))
	testing.expect_value(t, first.field, "native.callback.clock")
	twin = cut
	twin.completion_pin = twin.result_pin
	testing.expect(t, !check_callback(s, &first, &twin, .AdmissionInterrupted))
	testing.expect_value(t, first.field, "native.callback.pins")
	twin = cut
	twin.result[0] = 'F'
	testing.expect(t, !check_callback(s, &first, &twin, .AdmissionInterrupted))
	testing.expect_value(t, first.field, "native.callback.result")
	twin = cut
	twin.store_locked = true
	testing.expect(t, !check_callback(s, &first, &twin, .AdmissionInterrupted))
	testing.expect_value(t, first.field, "native.callback.lock_released")
	twin = cut
	twin.exit_status = 0
	testing.expect(t, !check_callback(s, &first, &twin, .AdmissionInterrupted))
	testing.expect_value(t, first.field, "native.callback.wait")
	testing.expect_value(t, first.occurrence, u32(10))
}
