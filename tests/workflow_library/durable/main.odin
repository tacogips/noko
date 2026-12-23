package main

// Independent public consumer of the typed durable calls. Arguments are
// fixture parameters of this test program. The library receives typed values
// and this program prints only fields of the structured results. Every input
// string is zeroed after the call, before any field is printed.
//
// usage: durable create ROOT ID FILE MAX_STEPS DEADLINE_MS GRANT
//        durable status ROOT ID
//        durable resume ROOT ID EXPECTED GRANT
//        durable derive ROOT PARENT CHILD STEP EXPECTED GRANT
// EXPECTED is a revision or "-". GRANT is "-" or EXECUTABLE WORKDIR HOME.

import fr "../../../odin/flowrun"
import runhost "../../../odin/runhost"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"

Inputs :: struct {
	a:     mem.Allocator,
	owned: [16]string,
	n:     int,
}

take :: proc(in_: ^Inputs, index: int) -> string {
	if index >= len(os.args) || in_.n >= len(in_.owned) {return ""}
	s := strings.clone(os.args[index], in_.a)
	in_.owned[in_.n] = s
	in_.n += 1
	return s
}

wipe :: proc(in_: ^Inputs) {
	for i in 0 ..< in_.n {
		s := in_.owned[i]
		mem.zero(raw_data(s), len(s))
		delete(s, in_.a)
	}
	in_.n = 0
}

number :: proc(index: int) -> u64 {
	if index >= len(os.args) {return 0}
	v, ok := strconv.parse_u64(os.args[index])
	if !ok {return 0}
	return v
}

expected_of :: proc(index: int) -> Maybe(u64) {
	if index >= len(os.args) || os.args[index] == "-" {return nil}
	return number(index)
}

grant_of :: proc(in_: ^Inputs, index: int) -> (bool, fr.Grant) {
	if index >= len(os.args) || os.args[index] == "-" {return false, {}}
	g: fr.Grant
	g.executable = take(in_, index)
	g.working_dir = take(in_, index + 1)
	g.home = take(in_, index + 2)
	return true, g
}

hex :: proc(digest: [32]u8) {
	for b in digest {fmt.printf("%02x", b)}
}

print_report :: proc(op: string, code: int, out: ^runhost.Report) {
	failure := "none"
	if out.kind == .Error || out.kind == .Structural_Report {failure = runhost.report_code(out)}
	fmt.printf("%s exit=%d kind=%v code=%s\n", op, code, out.kind, failure)
	if out.kind != .View_Report {return}
	v := &out.view
	terminal := "none"
	if v.has_terminal {terminal = fmt.tprintf("%v", v.terminal.cause)}
	fmt.printf("view id=%d revision=%d used=%d active=%d receipts=%d terminal=%s pending=%v\n",
		v.identity.run_id, v.revision, v.used, v.active_count, v.receipt_count, terminal, v.has_pending)
	fmt.print("definition=")
	hex(v.identity.definition)
	fmt.print("\ndigest=")
	hex(v.digest)
	fmt.print("\n")
	for i in 0 ..< v.receipt_count {
		r := v.receipts[i]
		fmt.printf("receipt serial=%d step=%d item=%d attempt=%d disposition=%v size=%d\n",
			r.ticket.serial, r.ticket.step, r.ticket.item, r.attempt, r.disposition, r.output.size)
	}
	if v.has_terminal && v.terminal.sink.size != 0 {
		fmt.printf("sink size=%d hash=", v.terminal.sink.size)
		hex(v.terminal.sink.hash)
		fmt.print("\n")
	}
}

run :: proc(a: mem.Allocator) -> int {
	if len(os.args) < 4 {return 2}
	verb := os.args[1]
	inputs := Inputs{a = a}
	defer wipe(&inputs)
	root := take(&inputs, 2)
	out, out_err := new(runhost.Report, a)
	if out_err != nil {return 1}
	defer free(out, a)
	switch verb {
	case "create":
		if len(os.args) < 8 {return 2}
		req := runhost.Create_Request{root = root, run_id = number(3), file = take(&inputs, 4),
			max_steps = u32(number(5)), deadline_ms = number(6)}
		req.has_grant, req.grant = grant_of(&inputs, 7)
		code := runhost.library_create(req, a, out)
		wipe(&inputs)
		print_report("create", code, out)
		return code
	case "status":
		receipt, reason := runhost.session_read(root, number(3))
		wipe(&inputs)
		if reason != .None {
			fmt.printf("status reason=%v\n", reason)
			return 1
		}
		s := runhost.session_status(receipt)
		fmt.printf("status id=%d revision=%d terminal=%v cause=%s\n", s.session_id, s.revision, s.terminal, s.cause)
		return 0
	case "resume":
		if len(os.args) < 6 {return 2}
		req := runhost.Resume_Request{root = root, run_id = number(3), expected_revision = expected_of(4)}
		req.has_grant, req.grant = grant_of(&inputs, 5)
		code := runhost.library_resume(req, a, out)
		wipe(&inputs)
		print_report("resume", code, out)
		return code
	case "derive":
		if len(os.args) < 8 {return 2}
		req := runhost.Derive_Request{root = root, parent = number(3), child = number(4), step_id = take(&inputs, 5)}
		expected := expected_of(6)
		req.has_grant, req.grant = grant_of(&inputs, 7)
		result, result_err := new(runhost.Derive_Outcome, a)
		if result_err != nil {return 1}
		defer free(result, a)
		code := runhost.library_derive(req, expected, a, out, result)
		wipe(&inputs)
		print_report("derive", code, out)
		fmt.printf("lineage published=%v parent=%d child=%d revision=%d form=%v count=%d deliveries=%d select=%v\n",
			result.published, result.parent, result.child, result.revision, result.form, result.count,
			result.n_deliveries, result.select.reason)
		for i in 0 ..< result.n_deliveries {
			d := result.deliveries[i]
			fmt.printf("delivery child=%d source=%d slot=%d\n", d.child, d.source, d.slot)
		}
		return code
	}
	return 2
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	code := run(mem.tracking_allocator(&track))
	fmt.printf("memory leaks=%d bad_frees=%d\n", len(track.allocation_map), len(track.bad_free_array))
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
