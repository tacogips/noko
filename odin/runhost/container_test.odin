#+test
#+build darwin
package runhost

import "core:crypto/sha2"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import cr "../commandrun"
import cli "../containercli"
import crun "../containerrun"
import fr "../flowrun"
import rs "../runstate"

@(test)
container_flag_is_stripped_exactly :: proc(t: ^testing.T) {
	buf: [32]string
	Row :: struct {input, output: []string}
	rows := [?]Row{
		{{"--store", "/s", "--containers", "--authorize-launch", "f"}, {"--store", "/s", "f"}},
		{{"--containers", "--commands", "/w", "--authorize-launch"}, {"--commands", "/w", "--authorize-launch"}},
		{{"--claude", "/c", "--containers", "--authorize-launch"}, {"--claude", "/c", "--authorize-launch"}},
		// With an agent or commands the later parser judges the consent.
		{{"--containers", "--claude", "/c"}, {"--claude", "/c"}},
	}
	for row in rows {
		out, found, ok := strip_containers(row.input, &buf)
		testing.expectf(t, ok && found && slice.equal(out, row.output), "%v gave %v", row.input, out)
	}
	plain := []string{"--store", "/s", "--authorize-launch"}
	out, found, ok := strip_containers(plain, &buf)
	testing.expect(t, ok && !found && slice.equal(out, plain))
	for bad in ([?][]string{
		{"--containers"},
		{"--containers", "f"},
		{"--containers", "--authorize-launch", "--authorize-launch"},
		{"--containers", "--containers", "--authorize-launch"},
	}) {
		_, _, good := strip_containers(bad, &buf)
		testing.expectf(t, !good, "%v admitted", bad)
	}
}

// SHA-256 computed here, apart from the product.
@(private = "file")
digest_of :: proc(parts: ..string) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for part in parts {sha2.update(&ctx, transmute([]u8)part)}
	sha2.final(&ctx, out[:])
	return
}

@(test)
container_fingerprint_binds_every_part :: proc(t: ^testing.T) {
	ENDPOINT :: "unix:///a.sock" // 14 bytes
	testing.expect_value(t, len(ENDPOINT), 14)
	length := "\x0e\x00\x00\x00"
	grant := fr.Grant{model = "m"}

	// One section: kind byte 9, its payload length 18, then f(endpoint).
	alone := Request{containers = true}
	testing.expect_value(t, seal_of_request(alone, ENDPOINT),
		digest_of("noko-step-grant-1", "\x09", "\x12\x00\x00\x00", length, ENDPOINT))

	req := Request{containers = true, commands = true, command_dir = "/w", has_grant = true, grant = grant}
	base := seal_of_request(req, ENDPOINT)
	other := req
	other.grant.model = "n"
	testing.expect(t, base != seal_of_request(req, "unix:///b.sock"))
	moved := req
	moved.command_dir = "/x"
	testing.expect(t, base != seal_of_request(moved, ENDPOINT))
	no_commands := req
	no_commands.commands, no_commands.command_dir = false, ""
	testing.expect(t, base != seal_of_request(no_commands, ENDPOINT))
	no_agent := req
	no_agent.has_grant = false
	testing.expect(t, base != seal_of_request(no_agent, ENDPOINT))
	testing.expect(t, base != seal_of_request(other, ENDPOINT))
}

@(test)
container_requests_exclude_other_modes :: proc(t: ^testing.T) {
	testing.expect(t, container_request_ok({op = .Run, containers = true}))
	testing.expect(t, container_request_ok({op = .Resume, containers = true, commands = true, command_dir = "/w"}))
	bad := [?]Request{
		{op = .Status},
		{op = .Continue},
		{op = .Cancel},
		{op = .Run, pause_uncertain = true},
		{op = .Run, profile_mode = true},
		{op = .Run, progress = {enabled = true}},
		{op = .Run, has_snapshot = true},
		{op = .Run, inputs = {n_pairs = 1}},
		{op = .Run, inputs = {n_dependencies = 1}},
		{op = .Run, durable_window = true},
		{op = .Run, allow_model = "m"},
	}
	for req, i in bad {
		testing.expectf(t, !container_request_ok(req), "request %d admitted", i)
	}
}

@(test)
container_names_differ_by_ticket_and_binding :: proc(t: ^testing.T) {
	binding: [BINDING_BYTES]u8
	for &b, i in binding {b = u8(i)}
	key := rs.Key{ticket = {run_id = 7, serial = 2, step = 1, wave = 0, item = 0}, attempt = 1}
	name_of :: proc(binding: []u8, key: rs.Key) -> [crun.NAME_BYTES]u8 {
		name: [crun.NAME_BYTES]u8
		container_name(&name, binding, key)
		return name
	}
	base := name_of(binding[:], key)
	// The first 16 bytes of the digest of the stated bytes, as hexadecimal.
	want := digest_of("noko-container-name-1", string(binding[:]),
		"\x02\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00")
	hex := "0123456789abcdef"
	testing.expect_value(t, string(base[:5]), "noko-")
	for i in 0 ..< 16 {
		testing.expect(t, base[5 + 2 * i] == hex[want[i] >> 4] && base[6 + 2 * i] == hex[want[i] & 15])
	}
	retry := key
	retry.attempt = 2
	testing.expect(t, name_of(binding[:], retry) == base)
	changed := [?]rs.Key{key, key, key, key}
	changed[0].ticket.serial = 3
	changed[1].ticket.step = 2
	changed[2].ticket.wave = 1
	changed[3].ticket.item = 1
	for other, i in changed {
		testing.expectf(t, name_of(binding[:], other) != base, "part %d is not bound", i)
	}
	sealed := binding
	sealed[0] ~= 1
	testing.expect(t, name_of(sealed[:], key) != base)
}

@(private = "file")
failure_of :: proc(evidence: string, dst: []u8) -> (string, bool) {
	text := evidence
	n, ok := container_failure_text(transmute([]u8)text, dst)
	return string(dst[:n]), ok
}

@(test)
container_failures_hold_no_output :: proc(t: ^testing.T) {
	dst: [COMMAND_METADATA_BYTES + 1]u8
	got, ok := failure_of(`{"status":"exited","code":3,"stdoutBytes":6,"stdoutTruncated":false,"stdoutReplaced":false,"stdout":"canary"}`, dst[:])
	testing.expect(t, ok)
	testing.expect_value(t, got, `{"status":"exited","code":3,"stdoutBytes":6,"stdoutTruncated":false,"stdoutReplaced":false}`)
	got, ok = failure_of(`{"status":"engine_failed","stage":"run"}`, dst[:])
	testing.expect(t, ok)
	testing.expect_value(t, got, `{"status":"engine_failed","stage":"run"}`)
	_, ok = failure_of("canary", dst[:])
	testing.expect(t, !ok)
}

@(private = "file")
refuse_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		(^int)(data)^ += 1
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

// The preflight stops here, before any engine probe, so the reported reason is
// the one of the pin. The fixture is the system shell, a root-owned program.
@(test)
a_failed_runner_copy_is_out_of_memory_and_pins_nothing :: proc(t: ^testing.T) {
	s, serr := new(Session)
	if !testing.expect(t, serr == nil) {return}
	defer free(s)
	attempts := 0
	s.a = mem.Allocator{procedure = refuse_memory, data = &attempts}
	out: Report
	testing.expect(t, !container_pin_runner(s, &out, 0, "/bin/sh"))
	testing.expect_value(t, string(out.code[:out.code_len]), "out_of_memory")
	testing.expect(t, attempts == 1 && !out.container.set && s.container.pins[0].runner == "")

	// An untrusted path keeps its own reason.
	out = {}
	attempts = 0
	testing.expect(t, !container_pin_runner(s, &out, 0, "relative"))
	testing.expect_value(t, string(out.code[:out.code_len]), "container_unavailable")
	testing.expect(t, out.container.set && out.container.reason == "runner_untrusted" && attempts == 0)

	// A healthy pin owns its copy.
	s.a = context.allocator
	out = {}
	testing.expect(t, container_pin_runner(s, &out, 0, "/bin/sh") && out.code_len == 0)
	testing.expect_value(t, s.container.pins[0].runner, "/bin/sh")
	delete(s.container.pins[0].runner, s.a)
	s.container.pins[0].runner = ""
}

@(private = "file")
TWO_CONTAINERS :: `{"format":"noko-plan-2","id":"c","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"x"},{"id":"a","kind":"container","container":{"runtime":"docker","image":"tools:1","command":["say"],"output":"stdout"}},{"id":"b","kind":"container","container":{"runtime":"docker","image":"tools:2","command":["say"],"output":"stdout"}}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"a","nodeId":"a"},{"id":"b","nodeId":"b"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`

// Starts no container itself: only its callee does.
@(private = "file")
CALLS_CONTAINERS :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"x"},{"id":"w","kind":"workflow","workflow":{"id":"c","inputAs":"none"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"w"}}]}`

// Starts a container and calls a workflow that starts two.
@(private = "file")
STARTS_AND_CALLS :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"x"},{"id":"a","kind":"container","container":{"runtime":"docker","image":"tools:9","command":["say"],"output":"stdout"}},{"id":"w","kind":"workflow","workflow":{"id":"c","inputAs":"none"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"a","nodeId":"a"},{"id":"w","nodeId":"w"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"w"}}]}`

// A machine and a signal that count what a fresh run asks of them. The engine
// commands are answered here; nothing is launched.
@(private = "file")
Admission :: struct {
	callee_only:             bool,
	arm_fails:               bool,
	signalled:               bool,
	stop_at:                 int, // 1-based engine command during which the stop arrives
	arms, disarms:           int,
	commands, publications:  int,
	// The scripted monotonic clock of the probe allowance, on top of one, and the
	// time each engine command takes and was limited to.
	clock:                   u64,
	takes, limits:           [8]u64,
	both_probe:              bool, // the root starts a container and so does its callee
	// For a resumed run.
	now:                     u64, // zero reads as the fixed clock
	at_stop:                 Admission_Stop,
	boot_lost:               bool,
	removals, dispatches:    int,
	break_at_dispatch:       int, // 1-based dispatch from which the store lock is moved away
	observed:                int, // engine command in which the runner saw the cancellation
	images:                  int, // image commands asked
	lose_guard:              bool, // the command stop_at ends with an unreaped guard
	keeps_leftover:          bool, // every removal and listing fails
	lock, aside:             cstring,
	moved, fixture_failed:   bool,
}

// What arrives during the engine command stop_at.
@(private = "file")
Admission_Stop :: enum u8 {Cancel, Deadline, Clock_Lost}

@(private = "file")
admission_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	f := (^Admission)(ctx)
	text := string(TWO_CONTAINERS)
	if f.callee_only && !strings.has_suffix(path, "/c.json") {text = CALLS_CONTAINERS}
	if f.both_probe && !strings.has_suffix(path, "/c.json") {text = STARTS_AND_CALLS}
	buf, err := make([]u8, len(text), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(buf, text)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private = "file")
admission_engine :: proc(guard: string, r: cr.Request, l: cr.Limits, cancelled: cr.Cancel_Check, ctx: rawptr, out: ^cr.Capture, a: mem.Allocator) -> (cr.End, cr.Run_Status) {
	f := (^Admission)(ctx)
	f.commands += 1
	out.n, out.total = 0, 0
	if r.argv[3] == "rm" {f.removals += 1}
	if r.argv[3] == "image" {f.images += 1}
	if f.commands <= len(f.takes) {
		f.limits[f.commands - 1] = l.timeout_ms
		f.clock += f.takes[f.commands - 1]
	}
	if f.commands == f.stop_at {
		switch f.at_stop {
		case .Cancel:     f.signalled = true
		case .Deadline:   f.now = 1_000_000
		case .Clock_Lost: f.boot_lost = true
		}
		if f.lose_guard {return {}, .Lost}
		if cancelled != nil && cancelled(ctx) {
			f.observed = f.commands
			return {}, .Cancelled
		}
	}
	if f.keeps_leftover && (r.argv[3] == "rm" || r.argv[3] == "container") {return {kind = .Exited, code = 1}, .Ended}
	// RUNNER --host --config VERB
	answer := "linux true true true true\n/var/lib/docker\n" if r.argv[3] == "info" else
		"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef linux 0\n"
	out.n = copy(out.data[:], answer)
	out.total = u64(out.n)
	return {kind = .Exited, code = 0}, .Ended
}

@(private = "file")
admission_platform :: proc(f: ^Admission) -> Platform {
	return {
		ctx = f, snapshot = admission_snapshot, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		arm = proc(ctx: rawptr) -> bool {
			f := (^Admission)(ctx)
			f.arms += 1
			return !f.arm_fails
		},
		disarm = proc(ctx: rawptr) {(^Admission)(ctx).disarms += 1},
		signalled = proc(ctx: rawptr) -> bool {return (^Admission)(ctx).signalled},
		raw_now = proc(ctx: rawptr) -> u64 {return (^Admission)(ctx).clock + 1},
		// The last point before anything durable: refusing it ends the control
		// run without a container.
		before_create = proc(ctx: rawptr, device, inode: u64) -> bool {
			(^Admission)(ctx).publications += 1
			return false
		},
		containers = {
			endpoint = proc(ctx: rawptr, a: mem.Allocator) -> (string, cli.Step_Reason) {
				owned, err := strings.clone("unix:///fake.sock", a)
				return owned, .None if err == nil else .Out_Of_Memory
			},
			target = proc(ctx: rawptr, want: cli.Step_Select, a: mem.Allocator) -> (cli.Step_Target, cli.Step_Reason) {
				// The shell is a root owned program that passes the runner rule.
				runner, rerr := strings.clone("/bin/sh", a)
				image, ierr := strings.clone(want.image, a)
				if rerr != nil || ierr != nil {
					delete(runner, a)
					delete(image, a)
					return {}, .Out_Of_Memory
				}
				return {runner, image}, .None
			},
			command = admission_engine,
		},
	}
}

// A fresh run whose tree starts containers arms once before the first engine
// probe, a stop reaches the probes of the root and of its callees, and neither a
// refused arm nor a stop publishes anything.
@(test)
a_root_stop_ends_fresh_admission :: proc(t: ^testing.T) {
	Row :: struct {
		what:                    string,
		arm_fails, stopped:      bool,
		stop_at:                 int,
		commands, publications:  int,
		code:                    string,
	}
	rows := [?]Row{
		{what = "arm refused", arm_fails = true, code = "io"},
		{what = "stopped before", stopped = true, code = "cancelled"},
		{what = "stop during info", stop_at = 1, commands = 1, code = "cancelled"},
		{what = "stop during an image", stop_at = 2, commands = 2, code = "cancelled"},
		// info and both images; the refusal of before_create is the control.
		{what = "no stop", commands = 3, publications = 1, code = "denied"},
	}
	for callee_only in ([?]bool{false, true}) {
		for row in rows {
			tmpl: [posix.PATH_MAX + 1]u8
			root := fixture_store(t, &tmpl, "/rh-admit-XXXXXX")
			argv := [?]string{"--store", root, "--run-id", "7", "--containers", "--authorize-launch", "--workflows", "/defs", "wf.json"}
			plain := [?]string{"--store", root, "--run-id", "7", "--containers", "--authorize-launch", "wf.json"}
			req, kind := parse_request("run", argv[:] if callee_only else plain[:])
			if !testing.expectf(t, kind == .Ok && req.containers, "%s: %v", row.what, kind) {return}
			f := Admission{callee_only = callee_only, arm_fails = row.arm_fails, signalled = row.stopped, stop_at = row.stop_at}
			out: Report
			execute(req, admission_platform(&f), context.allocator, &out)
			testing.expectf(t, report_code(&out) == row.code, "%s, callee %v: code %q", row.what, callee_only, report_code(&out))
			testing.expectf(t, f.commands == row.commands, "%s, callee %v: %d commands", row.what, callee_only, f.commands)
			testing.expectf(t, f.publications == row.publications, "%s, callee %v: %d publications", row.what, callee_only, f.publications)
			testing.expectf(t, f.arms == 1 && f.disarms == (0 if row.arm_fails else 1),
				"%s, callee %v: %d arms, %d disarms", row.what, callee_only, f.arms, f.disarms)
			// Only the owner lock of the control may be left: no run, no grant.
			lock := strings.clone_to_cstring(strings.concatenate({root, "/owner.lock"}, context.temp_allocator), context.temp_allocator)
			if row.publications > 0 {posix.unlink(lock)}
			testing.expectf(t, posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator)) == .OK,
				"%s, callee %v: the store is not empty", row.what, callee_only)
		}
	}
}

// The root's probes and the callee's share one allowance of 10000 ms: the
// callee's commands are limited to what the root left, nothing is launched once
// it is spent, and a refusal for time publishes nothing. The root runs info and
// one image, the callee info and two images.
@(test)
the_callee_probes_use_what_the_root_left :: proc(t: ^testing.T) {
	Row :: struct {
		what:                   string,
		takes, limits:          [8]u64,
		commands, publications: int,
		code:                   string,
	}
	rows := [?]Row{
		{what = "in time", takes = {0 = 6000, 1 = 3999}, limits = {0 = 10000, 1 = 4000, 2 = 1, 3 = 1, 4 = 1},
			commands = 5, publications = 1, code = "denied"},
		{what = "the callee's info ends at the end", takes = {0 = 6000, 1 = 3999, 2 = 1}, limits = {0 = 10000, 1 = 4000, 2 = 1},
			commands = 3, code = "container_unavailable"},
		{what = "the callee's image ends at the end", takes = {0 = 6000, 1 = 3999, 3 = 1}, limits = {0 = 10000, 1 = 4000, 2 = 1, 3 = 1},
			commands = 4, code = "container_unavailable"},
		{what = "the root takes all", takes = {0 = 6000, 1 = 4000}, limits = {0 = 10000, 1 = 4000},
			commands = 2, code = "container_unavailable"},
	}
	for row in rows {
		tmpl: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &tmpl, "/rh-share-XXXXXX")
		argv := [?]string{"--store", root, "--run-id", "7", "--containers", "--authorize-launch", "--workflows", "/defs", "wf.json"}
		req, kind := parse_request("run", argv[:])
		if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
		f := Admission{both_probe = true, takes = row.takes}
		// A second admission starts with a whole allowance again.
		for again in ([?]bool{false, true}) {
			f.commands, f.publications, f.limits = 0, 0, {}
			out: Report
			execute(req, admission_platform(&f), context.allocator, &out)
			testing.expectf(t, report_code(&out) == row.code, "%s %v: code %q", row.what, again, report_code(&out))
			testing.expectf(t, f.commands == row.commands, "%s %v: %d commands", row.what, again, f.commands)
			testing.expectf(t, f.limits == row.limits, "%s %v: limits %v", row.what, again, f.limits)
			testing.expectf(t, f.publications == row.publications, "%s %v: %d publications", row.what, again, f.publications)
			if row.code == "container_unavailable" {
				testing.expectf(t, out.container.reason == "engine_unavailable", "%s %v: %q", row.what, again, out.container.reason)
			}
			lock := strings.clone_to_cstring(strings.concatenate({root, "/owner.lock"}, context.temp_allocator), context.temp_allocator)
			if row.publications > 0 {posix.unlink(lock)}
		}
		testing.expectf(t, posix.rmdir(strings.clone_to_cstring(root, context.temp_allocator)) == .OK,
			"%s: the store is not empty", row.what)
	}
}

// Starts one repeatable container after a literal step.
@(private = "file")
REPEATABLE_CONTAINER :: `{"format":"noko-plan-2","id":"c","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"x"},{"id":"a","kind":"container","container":{"runtime":"docker","image":"tools:1","command":["say"],"output":"stdout","repeatable":true}}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"a"}}]}`

// The machine of admission_platform for a run that is published and resumed.
// No container is ever launched: the store lock is moved away right after the
// chosen dispatch commit, so the ownership check before the start refuses. A
// move that fails raises the stop instead, which refuses the start as well.
@(private = "file")
resume_platform :: proc(f: ^Admission) -> Platform {
	p := admission_platform(f)
	p.before_create = nil
	p.snapshot = proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
		buf, err := make([]u8, len(REPEATABLE_CONTAINER), a)
		if err != nil {return {status = .Out_Of_Memory}}
		copy(buf, REPEATABLE_CONTAINER)
		return {status = .Ok, bytes = buf, backing = buf}
	}
	p.now_ms = proc(ctx: rawptr) -> (u64, bool) {
		f := (^Admission)(ctx)
		now := f.now if f.now != 0 else 1000
		return now, true
	}
	p.boot_uuid = proc(ctx: rawptr) -> ([16]u8, bool) {return arr16(2 if (^Admission)(ctx).boot_lost else 1), true}
	p.barrier = proc(ctx: rawptr, point: Barrier_Point) {
		f := (^Admission)(ctx)
		if point != .After_Dispatch {return}
		f.dispatches += 1
		if f.moved || f.dispatches < f.break_at_dispatch {return}
		if posix.rename(f.lock, f.aside) == 0 {
			f.moved = true
		} else {
			f.fixture_failed, f.signalled = true, true
		}
	}
	return p
}

// root and name as one NUL-terminated path in buf, which the caller owns.
@(private = "file")
path_in :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8, root, name: string) -> cstring {
	if len(root) + len(name) >= len(buf) {testing.fail_now(t, "fixture path too long")}
	n := copy(buf[:], root)
	n += copy(buf[n:], name)
	buf[n] = 0
	return cstring(raw_data(buf[:]))
}

// Puts a moved store lock back. false when a move or this restore failed, so
// that no later step reads a store in an unknown state.
@(private = "file")
restore_lock :: proc(f: ^Admission) -> bool {
	if f.fixture_failed || !f.moved || posix.rename(f.aside, f.lock) != 0 {return false}
	f.moved = false
	return true
}

// The revision and the terminal state that a status read reports.
@(private = "file")
stored_head :: proc(t: ^testing.T, root: string, f: ^Admission) -> (revision: u64, terminal: bool) {
	argv := [?]string{"--store", root, "--run-id", "7"}
	req, kind := parse_request("status", argv[:])
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
	out: Report
	execute(req, resume_platform(f), context.allocator, &out)
	if !testing.expectf(t, out.kind == .View_Report, "status %s", report_code(&out)) {return}
	return out.view.revision, out.view.has_terminal
}

// A stop that arrives while a live resume probes the engine decides the
// recovery itself: one record settles the run, the leftover is removed and
// nothing is dispatched again. A signal ends the probe it arrives in and no
// image is inspected after it. A resume that was already stopped settles the
// same way, and one that stays live replaces the attempt and dispatches it. A
// guard that is not reaped, or a leftover that is not confirmed absent, refuses
// with no recovery record.
@(test)
a_stop_during_resume_probes_reaches_the_recovery :: proc(t: ^testing.T) {
	Row :: struct {
		what:            string,
		at_stop:         Admission_Stop,
		stop_at:         int, // engine command of the resume, zero for none
		stopped, live:   bool,
		lose_guard, keeps_leftover: bool,
		observed, images: int, // of the resume; observed counts its commands from one
	}
	rows := [?]Row{
		{what = "cancel during info", stop_at = 1, observed = 1},
		{what = "cancel during the image", stop_at = 2, observed = 2, images = 1},
		{what = "deadline during info", at_stop = .Deadline, stop_at = 1, images = 1},
		{what = "clock lost during the image", at_stop = .Clock_Lost, stop_at = 2, images = 1},
		{what = "already stopped", stopped = true},
		{what = "still live", live = true, images = 1},
		{what = "cancel, guard lost in info", stop_at = 1, lose_guard = true},
		{what = "cancel, leftover kept", stop_at = 1, keeps_leftover = true, observed = 1},
	}
	for row in rows {
		tmpl: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &tmpl, "/rh-resume-XXXXXX")
		lock_path, aside_path: [posix.PATH_MAX + 1]u8
		// lifetime: f borrows both paths, which live until the end of this row.
		f := Admission{lock = path_in(t, &lock_path, root, "/owner.lock"), aside = path_in(t, &aside_path, root, "/lock.aside"), break_at_dispatch = 2}
		first := [?]string{"--store", root, "--run-id", "7", "--containers", "--authorize-launch", "--deadline-ms", "60000", "wf.json"}
		req, kind := parse_request("run", first[:])
		if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
		out: Report
		execute(req, resume_platform(&f), context.allocator, &out)
		if !testing.expectf(t, restore_lock(&f) && f.dispatches == 2, "%s: %d dispatches, %s", row.what, f.dispatches, report_code(&out)) {return}
		before, ended := stored_head(t, root, &f)
		testing.expectf(t, before > 0 && !ended, "%s: revision %d before the resume", row.what, before)

		probes, images := f.commands, f.images
		f.observed, f.lose_guard, f.keeps_leftover = 0, row.lose_guard, row.keeps_leftover
		f.signalled = row.stopped
		f.at_stop = row.at_stop
		if row.stop_at > 0 {f.stop_at = probes + row.stop_at}
		// A third dispatch is expected only of a live resume. A stopped one that
		// dispatches anyway is refused the start and fails its count below.
		f.break_at_dispatch = 3
		argv := [?]string{"--store", root, "--run-id", "7", "--containers", "--authorize-launch"}
		req, kind = parse_request("resume", argv[:])
		if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
		out = {}
		execute(req, resume_platform(&f), context.allocator, &out)
		if !testing.expectf(t, !f.fixture_failed, "%s: the store lock was not moved", row.what) {return}
		if row.live && !testing.expectf(t, restore_lock(&f), "%s: not dispatched, %s", row.what, report_code(&out)) {return}
		refused := row.lose_guard || row.keeps_leftover
		testing.expectf(t, f.removals == (0 if row.lose_guard else 1), "%s: %d removals", row.what, f.removals)
		testing.expectf(t, f.dispatches == (3 if row.live else 2), "%s: %d dispatches", row.what, f.dispatches)
		testing.expectf(t, f.images - images == row.images, "%s: %d image commands", row.what, f.images - images)
		seen := f.observed - probes if f.observed != 0 else 0
		testing.expectf(t, seen == row.observed, "%s: cancellation seen in command %d", row.what, seen)
		if refused {
			testing.expectf(t, report_code(&out) == "container_unavailable" && out.container.reason == "engine_unavailable",
				"%s: %q %q", row.what, report_code(&out), out.container.reason)
		}

		f.signalled, f.boot_lost, f.now, f.stop_at = false, false, 0, 0
		after, terminal := stored_head(t, root, &f)
		// A live recovery replaces the attempt and dispatches it. A stopped one
		// is the single record that ends the run. A refused one writes nothing.
		records: u64 = 0 if refused else (2 if row.live else 1)
		testing.expectf(t, after == before + records && terminal == (!row.live && !refused),
			"%s: revision %d to %d, terminal %v", row.what, before, after, terminal)
	}
}
