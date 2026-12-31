#+test
#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import evs "../../eventsserve"
import hookintake "../../hookintake"

@(private = "file")
SOURCE_CONFIG :: `{"sources":[{"id":"inbox","kind":"telegram","base_url":"https://events.invalid","token_env":"FIXTURE_TOKEN","cursor_path":"inbox.cursor"}],"rules":[{"id":"r1","source":"inbox","workflow":"fixture","input_template":{}},{"id":"r2","source":"inbox","workflow":"fixture","input_template":{}}]}`
@(private = "file")
SOURCE_WORKFLOW :: `{"format":"noko-local-v1","id":"fixture","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private = "file")
SOURCE_FRAME :: "{\"generation\":7,\"values\":{\"FIXTURE_TOKEN\":\"123:synthetic_test_only\"}}\n"
@(private = "file")
SOURCE_REVOKE :: "{\"generation\":8,\"values\":{\"FIXTURE_TOKEN\":null}}\n"

@(private = "file")
SOURCE_ENV_KEYS := [?]string{"HOME", "XDG_CONFIG_HOME", "TMPDIR", "NOKO_CATALOG_CONFIG", "NOKO_CATALOG_CONFIG_FD",
	"NOKO_CATALOG_STORE", "NOKO_CATALOG_STORE_FD", "NOKO_CATALOG_PROJECT", "NOKO_CATALOG_PROJECT_FD"}

@(private = "file")
Source_Box :: struct {
	path, events, cwd: string,
	previous: [len(SOURCE_ENV_KEYS)]Maybe(string),
	env_changed: bool,
}

@(private = "file")
source_box_close :: proc(box: ^Source_Box) {
	if box.env_changed {
		for name, i in SOURCE_ENV_KEYS {
			if value, set := box.previous[i].?; set {
				_ = os.set_env(name, value)
			} else {
				_ = os.unset_env(name)
			}
		}
	}
	if box.cwd != "" do _ = os.set_working_directory(box.cwd)
	if box.path != "" do _ = os.remove_all(box.path)
}

@(private = "file")
source_box_open :: proc(t: ^testing.T, box: ^Source_Box) -> bool {
	a := context.temp_allocator
	cwd, cwd_err := os.get_working_directory(a)
	if !testing.expect(t, cwd_err == nil) do return false
	box.cwd = cwd
	parent := ees_env("TMPDIR")
	if !testing.expect(t, ees_absolute(parent), "run with the coordinator's private TMPDIR") do return false
	made, err := os.make_directory_temp(parent, "eventowner-*", a)
	if !testing.expect(t, err == nil) do return false
	box.path = made
	path, path_err := strings.clone_to_cstring(made, a)
	resolved: [1024]u8
	if !testing.expect(t, path_err == nil && posix.realpath(path, raw_data(resolved[:])) != nil) do return false
	box.path, err = strings.clone(string(cstring(&resolved[0])), a)
	if !testing.expect(t, err == nil) {
		box.path = made
		return false
	}
	box.events = ees_join({box.path, "/.noko/nokoapp/events"}, a)
	if !testing.expect(t, box.events != "" && os.make_directory_all(box.events, {.Read_User, .Write_User, .Execute_User}) == nil &&
	   os.set_working_directory(box.path) == nil) {
		return false
	}
	for name, i in SOURCE_ENV_KEYS {
		if value, present := os.lookup_env_alloc(name, a); present do box.previous[i] = value
	}
	box.env_changed = true
	for name in SOURCE_ENV_KEYS {
		if !testing.expect(t, os.unset_env(name)) do return false
	}
	if !testing.expect(t, os.set_env("HOME", box.path) == nil && os.set_env("TMPDIR", box.path) == nil) do return false
	perm := os.Permissions{.Read_User, .Write_User}
	if !testing.expect(t, os.write_entire_file("workflow.json", SOURCE_WORKFLOW, perm) == nil &&
	   os.write_entire_file(ees_join({box.events, "/events.json"}, a), SOURCE_CONFIG, perm) == nil) {
		return false
	}
	if !testing.expect_value(t, workflow_register_main({"workflow.json"}), 0) do return false
	digest := evs.digest_text(evs.digest_bytes(transmute([]u8)string(SOURCE_CONFIG)))
	raw := fmt.tprintf(`{{"version":2,"grants":[{{"source_id":"inbox","adapter":"telegram","config_sha256":"%s","account":"synthetic-bot","endpoint":"https://events.invalid","operation":"getUpdates","channels":["42"]}}]}}`,
		string(digest[:]))
	return testing.expect(t, os.write_entire_file(ees_join({box.events, "/source-grants.json"}, a), raw, perm) == nil)
}

@(private = "file")
Source_Peer :: struct {
	calls: int, // only the one provider worker writes, test reads after serve joins
	phase: int,
	log: string,
	control: i32,
	wrong: bool,
	wrote_control: bool, // read after the exchange joins
	timed_out, finished: u32,
}

@(private = "file")
source_peer_event :: proc(a: evs.Remote_Request, id, text: string, now: i64) -> (evs.Remote_Event, bool) {
	w := evs.writer(a.allocator, evs.MAX_ENVELOPE_BYTES)
	evs.put(&w, `{"platform":"telegram","channel":"42","message_id":`)
	evs.put_quoted(&w, id)
	evs.put(&w, `,"author_id":"5","author_is_bot":false,"mentions":[],"text":`)
	evs.put_quoted(&w, text)
	evs.put(&w, "}")
	if w.failed do return {}, false
	d, parsed := evs.parse(w.bytes[:], a.allocator)
	if !parsed do return {}, false
	descriptor := a.descriptor
	return evs.normalize_chat(&d, 0, descriptor.binding, now, a.allocator, &descriptor)
}

@(private = "file")
source_peer_exchange :: proc(user: rawptr, a: evs.Remote_Request) -> evs.Remote_Observation {
	peer := (^Source_Peer)(user)
	peer.calls += 1
	result := evs.Remote_Observation{ticket = a.ticket, result = .Invalid}
	if a.cancelled(a.cancel_user) || a.descriptor.operation != .Telegram_Updates ||
	   a.descriptor.binding.endpoint != "https://events.invalid" || a.ticket.generation != 7 || len(a.credentials) != 1 ||
	   a.credentials[0] != (evs.Remote_Value{"FIXTURE_TOKEN", "123:synthetic_test_only"}) {
		peer.wrong = true
		return result
	}
	if peer.phase == 2 {
		result.ticket.attempt += 1
		result.result, result.token = .Page, "13"
		return result
	}
	if (peer.phase == 0 || peer.phase == 3 || peer.phase == 5) && peer.calls == 1 && a.ticket.predecessor == {} {
		result.result, result.token = .Page, "10"
		return result
	}
	count := 0
	if (peer.phase == 0 || peer.phase == 3 || peer.phase == 5) && peer.calls == 2 && a.ticket.predecessor == (evs.Remote_Position{1, "10"}) {
		result.token, count = "11", 1
	} else if peer.phase == 1 && peer.calls == 1 && a.ticket.predecessor == (evs.Remote_Position{2, "11"}) {
		result.token, count = "12", 2
	} else {
		peer.wrong = true
		return result
	}
	events, err := make([]evs.Remote_Event, count, a.allocator)
	if err != nil do return result
	event, valid := source_peer_event(a, "7", "first", i64(peer.phase)+700)
	if !valid do return result
	events[0] = event
	if count == 2 {
		second, complete := source_peer_event(a, "8", "second", i64(peer.phase)+700)
		if !complete do return result
		events[1] = second
	}
	result.events, result.result = events, .Page
	if peer.phase == 5 {
		peer.wrote_control = rd_write(peer.control, transmute([]u8)string(SOURCE_REVOKE))
		if !peer.wrote_control do peer.wrong = true
	}
	return result
}

@(private = "file")
source_peer_open :: proc(user: rawptr, _: ^Ees_Sources, _: ^Ees_Reader, _: mem.Allocator) -> (rawptr, bool) {
	return user, true
}

@(private = "file")
source_peer_cut :: proc(state: rawptr) -> bool {
	peer := (^Source_Peer)(state)
	data, err := os.read_entire_file(peer.log, context.allocator)
	if err != nil do return true
	defer delete(data)
	if strings.count(string(data), "\n") == 2 {
		hookintake.stop_request()
		return false
	}
	return true
}

@(private = "file")
Source_Watchdog :: struct { peer: ^Source_Peer, ms: int }

@(private = "file")
source_watchdog :: proc(watch: Source_Watchdog) {
	start := time.tick_now()
	for sync.atomic_load(&watch.peer.finished) == 0 {
		if time.tick_since(start) >= time.Duration(watch.ms)*time.Millisecond {
			sync.atomic_store(&watch.peer.timed_out, 1)
			hookintake.stop_request()
			return
		}
		time.sleep(10*time.Millisecond)
	}
}

@(private = "file")
source_test_serve :: proc(t: ^testing.T, peer: ^Source_Peer, frame: string, dry := false, wait_ms := 8000,
		offline_exchange: Ees_Remote_Driver = {}, keep_control_open := false) -> int {
	hookintake.stop_clear()
	defer hookintake.stop_clear()
	old := posix.dup(posix.FD(0))
	if !testing.expect(t, old >= 0) do return -1
	defer _ = posix.close(old)
	fds: [2]posix.FD
	if !testing.expect(t, posix.pipe(&fds) == .OK) do return -1
	written := rd_write(i32(fds[1]), transmute([]u8)frame)
	keep_writer := peer.phase == 5 || keep_control_open
	defer if keep_writer do testing.expect(t, posix.close(fds[1]) == .OK)
	write_closed := true
	if keep_writer {
		peer.control = i32(fds[1])
	} else {
		write_closed = posix.close(fds[1]) == .OK
	}
	read_moved := posix.dup2(fds[0], posix.FD(0)) >= 0
	read_closed := posix.close(fds[0]) == .OK
	if read_moved {
		defer _ = posix.dup2(old, posix.FD(0))
		// lifetime: the caller owns peer until this test restores its stdin.
		// Join both the test watchdog and serve's provider worker first.
		watch := thread.create_and_start_with_poly_data(Source_Watchdog{peer, wait_ms}, source_watchdog)
		if !testing.expect(t, watch != nil) do return -1
		defer {
			sync.atomic_store(&peer.finished, 1)
			thread.destroy(watch)
		}
		if !testing.expect(t, written && write_closed && read_closed) do return -1
		drivers: Ees_Remote_Drivers
		drivers[.Telegram_Updates] = {user = peer, exchange = source_peer_exchange}
		if offline_exchange.exchange != nil do drivers[.Telegram_Updates] = offline_exchange
		if peer.phase == 3 {
			drivers[.Telegram_Updates].open = source_peer_open
			drivers[.Telegram_Updates].current = source_peer_cut
		}
		base := []string{"serve", "--source-grants", "--remote-sources", "--runtime-environment-channel", "stdin", "--limit", "1"}
		if dry {
			return ees_command({"serve", "--source-grants", "--remote-sources", "--runtime-environment-channel", "stdin", "--dry-run"}, drivers)
		}
		return ees_command(base, drivers)
	}
	testing.expect(t, false, "could not install the fixture stdin")
	return -1
}

@(private = "file")
source_test_checkpoint :: proc(box: ^Source_Box) -> string {
	key := evs.digest_text(evs.digest_fields({"inbox"}))
	return fmt.tprintf("%s/sources.v1/%s", box.events, string(key[:]))
}

@(test)
events_remote_owner_dispatch_overlap_after_log_rotation :: proc(t: ^testing.T) {
	box: Source_Box
	defer source_box_close(&box)
	if !source_box_open(t, &box) do return
	first: Source_Peer
	if !testing.expect_value(t, source_test_serve(t, &first, SOURCE_FRAME), 0) do return
	if !testing.expect(t, first.calls == 2 && !first.wrong && sync.atomic_load(&first.timed_out) == 0) do return
	a := context.temp_allocator
	log := fmt.tprintf("%s/receipts.jsonl", box.events)
	before, read_err := os.read_entire_file(log, a)
	if !testing.expect(t, read_err == nil && strings.count(string(before), "\n") == 2 &&
	   strings.count(string(before), `"event_id":"inbox:7"`) >= 2 &&
	   strings.count(string(before), `"kind":"dispatched"`) == 2) {
		return
	}
	if !testing.expect(t, os.write_entire_file("manual.json", `{"text":"forged"}`, {.Read_User, .Write_User}) == nil) do return
	testing.expect_value(t, events_emit_serve_main({"emit", "inbox", "--file", "manual.json"}), 1)
	unchanged_log, manual_err := os.read_entire_file(log, a)
	if !testing.expect(t, manual_err == nil && string(unchanged_log) == string(before)) do return
	if !testing.expect(t, os.rename(log, fmt.tprintf("%s/receipts.archive", box.events)) == nil) do return
	second := Source_Peer{phase = 1}
	if !testing.expect_value(t, source_test_serve(t, &second, SOURCE_FRAME), 0) do return
	testing.expect(t, second.calls == 1 && !second.wrong && sync.atomic_load(&second.timed_out) == 0)
	after, reopen_err := os.read_entire_file(log, a)
	testing.expect(t, reopen_err == nil && strings.count(string(after), "\n") == 2 &&
		!strings.contains(string(after), "inbox:7") && strings.contains(string(after), "inbox:8"))
	cp, state_err := os.read_entire_file(source_test_checkpoint(&box), a)
	testing.expect(t, state_err == nil && strings.contains(string(cp), `"position":{"batch":3,"token":"12"}`) &&
		strings.contains(string(cp), `"seen_count":4`) && !strings.contains(string(cp), "synthetic_test_only"))

	// An old completion, even with a progressing token and matching source, has
	// no authority after the owner has issued another attempt.
	stale := Source_Peer{phase = 2}
	testing.expect_value(t, source_test_serve(t, &stale, SOURCE_FRAME, wait_ms = 800), 0)
	testing.expect(t, stale.calls == 1 && !stale.wrong)
	unchanged, state_read := os.read_entire_file(source_test_checkpoint(&box), a)
	testing.expect(t, state_read == nil && string(unchanged) == string(cp))

	rotated := Source_Peer{phase = 1}
	change := "{\"generation\":7,\"values\":{\"FIXTURE_TOKEN\":\"123:changed_test_only\"}}\n"
	testing.expect_value(t, source_test_serve(t, &rotated, change), 1)
	testing.expect_value(t, rotated.calls, 0)
}

@(test)
events_remote_owner_preview_and_incomplete_initial_frame :: proc(t: ^testing.T) {
	box: Source_Box
	defer source_box_close(&box)
	if !source_box_open(t, &box) do return
	denied: Source_Peer
	testing.expect_value(t, source_test_serve(t, &denied, "{\"generation\":7"), 1)
	testing.expect_value(t, denied.calls, 0)
	testing.expect(t, !os.exists(source_test_checkpoint(&box)))
	preview: Source_Peer
	testing.expect_value(t, source_test_serve(t, &preview, "invalid and unread\n", dry = true, wait_ms = 600), 0)
	testing.expect_value(t, preview.calls, 0)
	testing.expect(t, !os.exists(source_test_checkpoint(&box)) &&
		!os.exists(fmt.tprintf("%s/receipts.jsonl", box.events)) &&
		!os.exists(fmt.tprintf("%s/sources.v1", box.events)))
}


@(test)
events_remote_owner_recovers_log_before_cursor :: proc(t: ^testing.T) {
	box: Source_Box
	defer source_box_close(&box)
	if !source_box_open(t, &box) do return
	a := context.temp_allocator
	log := fmt.tprintf("%s/receipts.jsonl", box.events)
	before_cut := Source_Peer{phase = 3, log = log}
	if !testing.expect_value(t, source_test_serve(t, &before_cut, SOURCE_FRAME), 0) do return
	if !testing.expect(t, before_cut.calls == 2 && !before_cut.wrong && sync.atomic_load(&before_cut.timed_out) == 0) do return
	written, log_err := os.read_entire_file(log, a)
	pending, pending_err := os.read_entire_file(source_test_checkpoint(&box), a)
	if !testing.expect(t, log_err == nil && strings.count(string(written), "\n") == 2 &&
	   pending_err == nil && strings.contains(string(pending), `"armed":true`) &&
	   strings.contains(string(pending), `"position":{"batch":1,"token":"10"}`)) {
		return
	}
	restarted := Source_Peer{phase = 4}
	if !testing.expect_value(t, source_test_serve(t, &restarted, SOURCE_FRAME), 0) do return
	testing.expect(t, restarted.calls == 0 && sync.atomic_load(&restarted.timed_out) == 0)
	after, after_err := os.read_entire_file(log, a)
	settled, settled_err := os.read_entire_file(source_test_checkpoint(&box), a)
	testing.expect(t, after_err == nil && string(after) == string(written))
	testing.expect(t, settled_err == nil && strings.contains(string(settled), `"position":{"batch":2,"token":"11"}`) &&
		strings.contains(string(settled), `"seen_count":2`))
}

@(private = "file")
Source_Log_Contention :: struct {
	peer: Source_Peer,
	reader: ^Ees_Remote_Reader, // borrowed during serve
	checkpoint: string,
	predecessor: evs.Digest,
	log_fd: i32,
	held, unchanged: bool,
	completed_passes: int,
}

@(private = "file")
source_contention_open :: proc(user: rawptr, _: ^Ees_Sources, reader: ^Ees_Reader, _: mem.Allocator) -> (rawptr, bool) {
	fixture := (^Source_Log_Contention)(user)
	fixture.reader = &reader.remote
	return user, true
}

@(private = "file")
source_contention_exchange :: proc(user: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation {
	fixture := (^Source_Log_Contention)(user)
	return source_peer_exchange(&fixture.peer, request)
}

@(private = "file")
source_contention_settled :: proc(state: rawptr, position: evs.Remote_Position) -> bool {
	fixture := (^Source_Log_Contention)(state)
	if position.batch != 1 do return true
	bytes, err := os.read_entire_file(fixture.checkpoint, context.allocator)
	if err != nil do return false
	defer delete(bytes)
	fixture.predecessor = evs.digest_bytes(bytes)
	fixture.held = ees_source_lock(fixture.log_fd)
	fixture.unchanged = fixture.held
	return fixture.held
}

@(private = "file")
source_contention_current :: proc(state: rawptr) -> bool {
	fixture := (^Source_Log_Contention)(state)
	if !fixture.held do return true
	job := fixture.reader.job
	if job == nil || sync.atomic_load(&job.completed) == 0 do return true
	fixture.completed_passes += 1
	bytes, err := os.read_entire_file(fixture.checkpoint, context.allocator)
	if err != nil do return false
	defer delete(bytes)
	st: posix.stat_t
	fixture.unchanged &= evs.digest_bytes(bytes) == fixture.predecessor &&
		posix.fstat(posix.FD(fixture.log_fd), &st) == .OK && st.st_size == 0
	if fixture.completed_passes < 3 do return true
	if !ees_source_lock(fixture.log_fd, 8) do return false
	fixture.held = false
	return true
}

@(test)
events_remote_owner_holds_completed_page_until_log_unlock :: proc(t: ^testing.T) {
	box: Source_Box
	defer source_box_close(&box)
	if !source_box_open(t, &box) do return
	a := context.temp_allocator
	log := fmt.tprintf("%s/receipts.jsonl", box.events)
	name, err := strings.clone_to_cstring(log, a)
	if !testing.expect(t, err == nil) do return
	fd := posix.open(name, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect(t, posix.close(fd) == .OK)

	// lifetime: the fixture and log fd outlive serve and its joined worker.
	fixture := Source_Log_Contention{checkpoint = source_test_checkpoint(&box), log_fd = i32(fd)}
	driver := Ees_Remote_Driver{user = &fixture, open = source_contention_open, exchange = source_contention_exchange,
		current = source_contention_current, settled = source_contention_settled}
	if !testing.expect_value(t, source_test_serve(t, &fixture.peer, SOURCE_FRAME, offline_exchange = driver), 0) do return
	testing.expect(t, fixture.peer.calls == 2 && !fixture.peer.wrong && sync.atomic_load(&fixture.peer.timed_out) == 0)
	testing.expect(t, fixture.completed_passes == 3 && !fixture.held && fixture.unchanged)
	receipts, log_err := os.read_entire_file(log, a)
	testing.expect(t, log_err == nil && strings.count(string(receipts), "\n") == 2 &&
		strings.count(string(receipts), `"kind":"dispatched"`) == 2)
	checkpoint, state_err := os.read_entire_file(fixture.checkpoint, a)
	testing.expect(t, state_err == nil && strings.contains(string(checkpoint), `"position":{"batch":2,"token":"11"}`) &&
		strings.contains(string(checkpoint), `"seen_count":2`) && !strings.contains(string(checkpoint), `"seen_key":""`))
}

@(test)
events_remote_owner_refuses_missing_settled_witness_on_reopen :: proc(t: ^testing.T) {
	box: Source_Box
	defer source_box_close(&box)
	if !source_box_open(t, &box) do return
	first: Source_Peer
	if !testing.expect_value(t, source_test_serve(t, &first, SOURCE_FRAME), 0) do return
	if !testing.expect(t, first.calls == 2 && !first.wrong && sync.atomic_load(&first.timed_out) == 0) do return

	a := context.temp_allocator
	path := source_test_checkpoint(&box)
	checkpoint, err := os.read_entire_file(path, a)
	if !testing.expect(t, err == nil && len(checkpoint) > 65) do return
	doc, parsed := evs.parse(checkpoint[65:], a, evs.MAX_CONFIG_DEPTH)
	if !testing.expect(t, parsed) do return
	key := evs.source_text(&doc, 0, "seen_key")
	if !testing.expect(t, evs.remote_digest_string(key)) do return
	slot := evs.digest_text(evs.digest_fields({"inbox"}))
	witness := fmt.tprintf("%s/sources.v1/seen-%s/%s", box.events, string(slot[:]), key)
	if !testing.expect(t, os.remove(witness) == nil) do return

	reopened := Source_Peer{phase = 1}
	testing.expect_value(t, source_test_serve(t, &reopened, SOURCE_FRAME), 1)
	testing.expect(t, reopened.calls == 0 && sync.atomic_load(&reopened.timed_out) == 0)
	saved, read_err := os.read_entire_file(path, a)
	testing.expect(t, read_err == nil && string(saved) == string(checkpoint))
}


@(test)
events_remote_owner_revokes_while_a_completion_is_in_flight :: proc(t: ^testing.T) {
	box: Source_Box
	defer source_box_close(&box)
	if !source_box_open(t, &box) do return
	fixture := Source_Control_Cut{peer = {phase = 5}, checkpoint = source_test_checkpoint(&box)}
	// lifetime: serve joins the exchange before the fixture or pipe writer ends.
	driver := Ees_Remote_Driver{user = &fixture, open = source_peer_open, exchange = source_control_cut_exchange,
		settled = source_control_cut_settled}
	if !testing.expect_value(t, source_test_serve(t, &fixture.peer, SOURCE_FRAME, wait_ms = 4000, offline_exchange = driver), 0) do return
	testing.expect(t, fixture.peer.calls == 2 && !fixture.peer.wrong)
	testing.expect(t, fixture.peer.wrote_control)
	testing.expect(t, !os.exists(fmt.tprintf("%s/receipts.jsonl", box.events)))
	cp, err := os.read_entire_file(fixture.checkpoint, context.temp_allocator)
	testing.expect(t, err == nil && strings.contains(string(cp), `"position":{"batch":1,"token":"10"}`) &&
		strings.contains(string(cp), `"seen_count":0`))
	testing.expect(t, err == nil && fixture.baseline != {} && evs.digest_bytes(cp) == fixture.baseline)
}

@(private = "file")
Source_Control_Cut :: struct {
	peer: Source_Peer,
	checkpoint: string,
	baseline: evs.Digest,
	ready, wrote: bool,
}

@(private = "file")
source_control_cut_exchange :: proc(user: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation {
	return source_peer_exchange(&(^Source_Control_Cut)(user).peer, request)
}

@(private = "file")
source_control_cut_settled :: proc(state: rawptr, position: evs.Remote_Position) -> bool {
	if position.batch != 1 do return true
	fixture := (^Source_Control_Cut)(state)
	data, err := os.read_entire_file(fixture.checkpoint, context.allocator)
	if err != nil do return false
	defer delete(data)
	fixture.baseline = evs.digest_bytes(data)
	return true
}

@(private = "file")
source_control_cut_admit :: proc(state: rawptr, result: evs.Remote_Observation) -> Ees_Done {
	fixture := (^Source_Control_Cut)(state)
	fixture.ready = len(result.events) != 0
	return .Ok
}

@(private = "file")
source_control_cut_current :: proc(state: rawptr) -> bool {
	fixture := (^Source_Control_Cut)(state)
	if fixture.ready && !fixture.wrote {
		// This runs during the final authority check after admission. A poll
		// that preceded this check cannot see the invalid credential value.
		bad := "{\"generation\":8,\"values\":{\"FIXTURE_TOKEN\":false}}\n"
		fixture.wrote = rd_write(fixture.peer.control, transmute([]u8)bad)
	}
	return true
}

@(test)
events_remote_owner_drains_late_invalid_control_before_checkpoint :: proc(t: ^testing.T) {
	box: Source_Box
	defer source_box_close(&box)
	if !source_box_open(t, &box) do return
	fixture := Source_Control_Cut{checkpoint = source_test_checkpoint(&box)}
	// lifetime: serve joins the exchange before the fixture or pipe writer ends.
	driver := Ees_Remote_Driver{user = &fixture, open = source_peer_open, exchange = source_control_cut_exchange,
		current = source_control_cut_current, admit = source_control_cut_admit, settled = source_control_cut_settled}
	testing.expect_value(t, source_test_serve(t, &fixture.peer, SOURCE_FRAME, offline_exchange = driver, keep_control_open = true), 1)
	testing.expect(t, fixture.peer.calls == 2 && !fixture.peer.wrong && fixture.ready && fixture.wrote)
	testing.expect(t, sync.atomic_load(&fixture.peer.timed_out) == 0)
	testing.expect(t, !os.exists(fmt.tprintf("%s/receipts.jsonl", box.events)))
	cp, err := os.read_entire_file(fixture.checkpoint, context.temp_allocator)
	testing.expect(t, err == nil && fixture.baseline != {} && evs.digest_bytes(cp) == fixture.baseline)
}

@(private = "file")
source_ancestor_acl_refusal :: proc(t: ^testing.T, path: string) {
	name, err := strings.clone_to_cstring(path, context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	fd := posix.open(name, EES_SOURCE_FLAGS, {})
	if !testing.expect(t, fd >= 0, path) do return
	defer testing.expect(t, posix.close(fd) == .OK)
	defer testing.expect(t, ancestor_fixture_set_acl(i32(fd), {}), path)
	if !testing.expect(t, ancestor_fixture_set_acl(i32(fd), {ANCESTOR_FIXTURE_DENY}), path) do return

	peer := Source_Peer{phase = 1}
	testing.expect_value(t, source_test_serve(t, &peer, SOURCE_FRAME), 1)
	testing.expect_value(t, peer.calls, 0)
	testing.expect_value(t, sync.atomic_load(&peer.timed_out), u32(0))
}

@(test)
events_ancestor_serve_refuses_acls_on_private_objects :: proc(t: ^testing.T) {
	box: Source_Box
	defer source_box_close(&box)
	if !source_box_open(t, &box) do return
	first: Source_Peer
	if !testing.expect_value(t, source_test_serve(t, &first, SOURCE_FRAME), 0) do return
	if !testing.expect(t, first.calls == 2 && !first.wrong && sync.atomic_load(&first.timed_out) == 0) do return

	base := box.events[:len(box.events)-len("/events")]
	state := fmt.tprintf("%s/sources.v1", box.events)
	checkpoint := source_test_checkpoint(&box)
	key := evs.digest_text(evs.digest_fields({"inbox"}))
	reservation := fmt.tprintf("%s/remote-%s", state, string(key[:]))
	for path in ([]string{base, box.events, fmt.tprintf("%s/events.json", box.events),
		fmt.tprintf("%s/source-grants.json", box.events), state, reservation, checkpoint}) {
		source_ancestor_acl_refusal(t, path)
	}

	grant, err := strings.clone_to_cstring(fmt.tprintf("%s/source-grants.json", box.events), context.temp_allocator)
	alias, alias_err := strings.clone_to_cstring(fmt.tprintf("%s/alias", box.events), context.temp_allocator)
	if !testing.expect(t, err == nil && alias_err == nil && posix.link(grant, alias) == .OK) do return
	denied: Source_Peer
	testing.expect_value(t, source_test_serve(t, &denied, SOURCE_FRAME), 1)
	testing.expect_value(t, denied.calls, 0)
	if !testing.expect(t, posix.unlink(alias) == .OK) do return

	reopened := Source_Peer{phase = 1}
	testing.expect_value(t, source_test_serve(t, &reopened, SOURCE_FRAME), 0)
	testing.expect(t, reopened.calls == 1 && !reopened.wrong && sync.atomic_load(&reopened.timed_out) == 0)
}

@(private = "file")
Source_Ancestor_Change :: struct {
	peer: Source_Peer,
	ancestor: i32,
	changed, cancelled: bool, // single exchange worker writes, test reads after serve joins
}

@(private = "file")
source_ancestor_grant_in_flight :: proc(user: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation {
	fixture := (^Source_Ancestor_Change)(user)
	result := source_peer_exchange(&fixture.peer, request)
	if fixture.peer.calls == 2 && result.result == .Page {
		fixture.changed = ancestor_fixture_set_acl(fixture.ancestor, {ANCESTOR_FIXTURE_ALLOW})
		fixture.cancelled = request.cancelled(request.cancel_user)
	}
	return result
}

@(test)
events_ancestor_serve_fences_grant_added_in_flight :: proc(t: ^testing.T) {
	box: Source_Box
	defer source_box_close(&box)
	if !source_box_open(t, &box) do return
	parent, found := ees_open_directory(box.path)
	if !testing.expect_value(t, found, Ees_Found.Ok) do return
	defer testing.expect(t, posix.close(posix.FD(parent)) == .OK)
	defer testing.expect(t, ancestor_fixture_set_acl(parent, {}))

	// lifetime: the test owns fixture and its fd until serve joins the worker.
	fixture := Source_Ancestor_Change{ancestor = parent}
	driver := Ees_Remote_Driver{user = &fixture, exchange = source_ancestor_grant_in_flight}
	// The watchdog ends the observation period once the disabled reader stops
	// producing events. Cancellation and the durable checkpoint carry the verdict.
	testing.expect_value(t, source_test_serve(t, &fixture.peer, SOURCE_FRAME, wait_ms = 4000, offline_exchange = driver), 0)
	testing.expect(t, fixture.peer.calls == 2 && !fixture.peer.wrong && fixture.changed && fixture.cancelled)
	testing.expect(t, !os.exists(fmt.tprintf("%s/receipts.jsonl", box.events)))
	cp, err := os.read_entire_file(source_test_checkpoint(&box), context.temp_allocator)
	testing.expect(t, err == nil && strings.contains(string(cp), `"position":{"batch":1,"token":"10"}`) &&
		strings.contains(string(cp), `"seen_count":0`))
}
