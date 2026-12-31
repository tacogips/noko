package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import journal "../../../../odin/connectors/intentstore"
import "../../../../odin/connectors/x"
import soc "../../../../odin/connectors/soceffects"
import transport "../../../../odin/connectors/transport"
import spec "../../../../odin/connectors/x/spec"
import fp "../../../../odin/flowplan"
import rh "../../../../odin/runhost"

saved_refuse :: proc() {fmt.println("saved Refused")}

// The fixture controls the storage coordinates. The native view and its
// digest come from the public compiler and shared saved preview entrance.
run_saved :: proc(environment: ^x.Environment, argv: []string, a: mem.Allocator) {
	if len(argv) < 6 {fail("expected saved mode, definition, sequence, run, account and grant")}
	mode, leaf := argv[0], argv[1]
	if mode != "preview" && mode != "fresh" && mode != "resume" && mode != "reader-fixture" {
		fail("fixture saved mode")
	}
	end := len(argv)
	expected_dials := -1
	dials := 0
	local_host := environment^
	host := &local_host
	test_transport := host.effects.test_transport^
	if end >= 8 && argv[end-2] == "--expect-dials" {
		value, valid := strconv.parse_u64(argv[end-1], 10)
		if !valid || value > 1 {fail("fixture saved dial expectation")}
		expected_dials, end = int(value), end-2
		// lifetime: the transport observes attempts during the foreground call.
		test_transport.ctx = &dials
		test_transport.dialed = proc(ctx: rawptr, _: transport.Address, _: u16) { (^int)(ctx)^ += 1 }
		host.effects.test_transport = &test_transport
	}
	defer if expected_dials >= 0 && dials != expected_dials {fail("unexpected saved stream dial count")}
	if !strings.has_suffix(leaf, ".json") || strings.contains_any(leaf, "/\\") {
		fail("expected fixture definition basename")
	}
	seq, seq_ok := strconv.parse_i64(argv[2], 10)
	run, run_ok := strconv.parse_u64(argv[3], 10)
	if !seq_ok || seq <= 0 || !run_ok || run == 0 {fail("fixture snapshot coordinates")}
	source, read_error := os.read_entire_file(leaf, a)
	if read_error != nil {fail("fixture saved definition")}
	plan, diagnostic := fp.compile(source, nil, a)
	defer fp.release(&plan)
	summary, summarized := fp.summary(&plan)
	if diagnostic.code != .None || !summarized {saved_refuse(); return}
	coord := rh.Catalog_Coord{authority = {0 = 1}, id = summary.id, sequence = seq}
	pinned, op, native, ok := rh.native_service_preview(&plan, coord, fp.Step_Index(1))
	view, typed := native.(fp.X_View)
	if !ok || !typed || op != .X {saved_refuse(); return}
	explicit := rh.X_Grant{operation = view.operation, account = argv[4], primary = spec.resolve_right(argv[5])}
	if explicit.primary.id == 0 {saved_refuse(); return}
	for end >= 8 && argv[end-2] == "--connector-create-grant" {
		create := &explicit.rights.create
		if int(create.count) == len(create.paths) {saved_refuse(); return}
		create.paths[create.count] = argv[end-1]
		create.count += 1
		end -= 2
	}
	if end >= 9 && argv[end-3] == "--selectors" {
		origin, credential: Maybe(string)
		if argv[end-2] != "-" {origin = argv[end-2]}
		if argv[end-1] != "-" {credential = argv[end-1]}
		choices, valid := spec.decode_choices(view.operation, origin, credential)
		if !valid {saved_refuse(); return}
		explicit.choices, end = choices, end-3
	}
	if end == 8 {
		explicit.approval = {apply = argv[6], confirm = argv[7]}
	} else if end != 6 {saved_refuse(); return}
	previewing := mode == "preview"
	reader_fixture := mode == "reader-fixture"
	cmd: x.Command
	if !reader_fixture {
		admitted: bool
		cmd, admitted = rh.x_workflow_command(view, &explicit, previewing, a)
		if !admitted {saved_refuse(); return}
		host.origin, host.credential = cmd.origin, cmd.credential
		if cmd.verb != .Read && !x.open_key(host.effects.dir, previewing, host.effects.key) {
			fail("fixture saved key")
		}
	}
	out: [32768]u8
	if previewing {
		if cmd.verb != .Plan {saved_refuse(); return}
		preview, sealed := rh.x_saved_preview_commitment(pinned, view, &explicit)
		if !sealed {saved_refuse(); return}
		code, result := x.execute(host, cmd, out[:], a, preview)
		fmt.println(code, result.category, result.confirmed, result.durable)
		if !fixture_write_output(posix.STDOUT_FILENO, out[:result.written]) {fail("fixture saved preview output")}
		return
	}
	st: posix.stat_t
	if posix.fstat(host.effects.dir, &st) != .OK {fail("fixture store identity")}
	cancel: rh.Native_Cancel
	grant := rh.Native_Grant{service = explicit}
	work := rh.Native_Dispatch{
		op = op, view = native, grant = &grant, started = time.tick_now(),
		deadline = host.effects.deadline, live = live, active = live, live_ctx = host, cancel = &cancel,
		connector = {preview = pinned, policy = {0 = 1}, device = u64(st.st_dev), inode = u64(st.st_ino),
			ticket = {run_id = run, step = pinned.step_index, serial = 1}},
	}
	if reader_fixture {
		run_saved_reader_fixture(host, work.connector, view, explicit, a)
		return
	}
	preview, launch, sealed := rh.x_saved_commitments(work.connector, view, &explicit)
	if !sealed {saved_refuse(); return}
	binding, bound := x.bind_workflow(host, cmd, preview, launch, mode == "fresh", a)
	if !bound {saved_refuse(); return}
	work.binding, work.service_binding = binding, binding
	n, result := saved_dispatch(host, &work, cmd, out[:], a)
	fmt.println("saved", result)
	if !fixture_write_output(posix.STDOUT_FILENO, out[:n]) {fail("fixture saved result output")}
}

// The historical reader uses the subprocess's private stdout capture channel.
// It has its own narrow authority and never constructs a native file grant.
Saved_Reader_Sink :: struct {
	launch: soc.Digest,
	fd: posix.FD,
}

run_saved_reader_fixture :: proc(host: ^x.Environment, pinned: rh.Native_Connector_Dispatch,
                                 view: fp.X_View, grant: rh.X_Grant, a: mem.Allocator) {
	operands := view.operands
	right := spec.operation_right(.stream_sample)
	if view.version != spec.VERSION || view.operation != .stream_sample || view.account != "xr" ||
	   grant.operation != view.operation || grant.account != view.account || grant.primary != right ||
	   grant.choices != {} || view.choices != {} ||
	   grant.rights != {} || grant.approval != {} || view.output != "" || view.protected_input != {} ||
	   len(view.memory) != 0 || spec.validate(.stream_sample, operands) != .Valid ||
	   pinned.preview.operands == {} || pinned.preview.snapshot.sequence != 1 || pinned.device == 0 ||
	   pinned.preview.step_index != 1 || pinned.ticket != {run_id = 13, step = 1, serial = 1} {
		saved_refuse()
		return
	}
	launch, sealed := rh.x_launch_commitment(pinned)
	if !sealed {saved_refuse(); return}
	sink := Saved_Reader_Sink{launch, posix.STDOUT_FILENO}
	// lifetime: the capture channel and authority are fixed through the synchronous reader call.
	invocation := x.Invocation{deadline = host.effects.deadline, sink = {&sink, saved_reader_emit}}
	reader_host := host^
	reader_host.origin, reader_host.credential = .X, .Bearer
	reader_host.invocation, reader_host.effects.user = &invocation, &sink
	reader_host.effects.authorize = proc(user: rawptr, request: soc.Authorization) -> bool {
		bound := (^Saved_Reader_Sink)(user)
		return request.launch == bound.launch && request.access.family == .X &&
		       request.access.operation == u16(spec.ID.stream_sample)
	}
	command := x.Command{verb = .Read, id = view.operation, account = view.account,
		origin = .X, credential = .Bearer, operands = operands, primary = right}
	code, result := x.reader_stream_saved(&reader_host, command, launch, a)
	fmt.println(code, result.count, result.reason)
}

saved_reader_emit :: proc(user: rawptr, selected: string) -> bool {
	return !fixture_closed_sink && fixture_write_output((^Saved_Reader_Sink)(user).fd, transmute([]u8)selected)
}

Saved_Stream_Probe :: struct {
	dir: posix.FD,
	before_get: bool,
	cut_seen: bool,
	frames: int,
}

saved_stream_probe_authorize :: proc(user: rawptr, request: soc.Authorization) -> bool {
	probe := (^Saved_Stream_Probe)(user)
	if probe.before_get && request.http_authority != "" {
		probe.cut_seen = true
		return false
	}
	if probe.dir >= 0 && request.point == .Publish {
		probe.frames += 1
		// Revoke the directory's required mode after the first file write.
		// The production sink makes its own check before the second write.
		if probe.frames == 2 && posix.fchmod(probe.dir, {.IRUSR, .IXUSR}) != .OK {
			fail("close fixture stream directory to the file sink")
		}
	}
	return true
}

saved_dispatch :: proc(host: ^x.Environment, work: ^rh.Native_Dispatch, cmd: x.Command, out: []u8,
                       a: mem.Allocator) -> (int, rh.Native_Result) {
	if cmd.id != .stream_sample {return rh.x_workflow_dispatch(host, work, out, a)}
	if fixture_fault == "Saved_Stream_Stale_Ticket" {
		// Present a mismatched worker ticket only after binding the exact request.
		work.connector.ticket.step = 0
	}
	probe := Saved_Stream_Probe{dir = -1, before_get = fixture_fault == "Saved_Stream_Before_Get"}
	if !fixture_closed_sink && !probe.before_get {return rh.x_workflow_dispatch(host, work, out, a)}
	if fixture_closed_sink {
		probe.dir = posix.openat(host.effects.dir, "stream-sink", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !journal.private_directory(probe.dir) {
			if probe.dir >= 0 && posix.close(probe.dir) != .OK {fail("close invalid fixture stream directory")}
			fail("open private fixture stream sink directory")
		}
	}
	// lifetime: the fixture authority and its descriptor live through dispatch.
	active := host^
	active.effects.user, active.effects.authorize = &probe, saved_stream_probe_authorize
	n, result := rh.x_workflow_dispatch(&active, work, out, a)
	if probe.dir >= 0 {
		restored := posix.fchmod(probe.dir, {.IRUSR, .IWUSR, .IXUSR}) == .OK
		closed := posix.close(probe.dir) == .OK
		if !restored || !closed || probe.frames != 2 {fail("fixture stream close witness")}
	}
	if probe.before_get && !probe.cut_seen {fail("fixture stream never reached the post-fence GET gate")}
	return n, result
}
