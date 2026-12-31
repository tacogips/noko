package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "../../../../odin/connectors/x"
import soc "../../../../odin/connectors/soceffects"
import spec "../../../../odin/connectors/x/spec"
import fp "../../../../odin/flowplan"
import rh "../../../../odin/runhost"

saved_refuse :: proc() {fmt.println("saved Refused")}

// The fixture controls the storage coordinates. The native view and its
// digest come from the public compiler and shared saved preview entrance.
run_saved :: proc(host: ^x.Environment, argv: []string, a: mem.Allocator) {
	if len(argv) < 6 {fail("expected saved mode, definition, sequence, run, account and grant")}
	mode, leaf := argv[0], argv[1]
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
	end := len(argv)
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
	if !previewing && mode != "fresh" && mode != "resume" {fail("fixture saved mode")}
	cmd, admitted := rh.x_workflow_command(view, &explicit, previewing, a)
	if !admitted {saved_refuse(); return}
	host.origin, host.credential = cmd.origin, cmd.credential
	if cmd.verb != .Read && !x.open_key(host.effects.dir, previewing, host.effects.key) {
		fail("fixture saved key")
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
	preview, launch, sealed := rh.x_saved_commitments(work.connector, view, &explicit)
	if !sealed {saved_refuse(); return}
	if cmd.verb == .Read && spec.get(cmd.id).effect == .Stream {
		// In the external saved fixture the coordinator's sealed ticket
		// serves as the exact launch and the fixture owns its private sink.
		work.binding = launch
		if !rh.native_service_dispatch_valid(&work) {saved_refuse(); return}
		stream_host := host^
		// lifetime: launch and invocation outlive this foreground stream.
		stream_host.effects.user = &launch
		stream_host.effects.authorize = proc(user: rawptr, request: soc.Authorization) -> bool {
			bound := cast(^soc.Digest)user
			return request.launch == bound^ && request.access.family == .X &&
			       request.access.operation == 16
		}
		invocation := x.Invocation{deadline = host.effects.deadline, sink = {emit = fixture_stream_sink}}
		stream_host.invocation = &invocation
		code, result := x.reader_stream_saved(&stream_host, cmd, launch, a)
		fmt.println(code, result.count, result.reason)
		return
	}
	binding, bound := x.bind_workflow(host, cmd, preview, launch, mode == "fresh", a)
	if !bound {saved_refuse(); return}
	work.binding, work.service_binding = binding, binding
	n, result := rh.x_workflow_dispatch(host, &work, out[:], a)
	fmt.println("saved", result)
	if !fixture_write_output(posix.STDOUT_FILENO, out[:n]) {fail("fixture saved result output")}
}
