#+test
#+build darwin
package runhost

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import fpl "../flowplan"
import local "../flowplan/local"
import rs "../runstate"
import st "../runstore"

@(private = "file")
command_header :: proc() -> rs.Header {
	h := rs.Header{identity = {run_id = 9}, limit = 4, deadline_ms = 10, commands = true}
	h.identity.definition[0], h.identity.policy[0] = 1, 2
	return h
}

@(private = "file")
reseal :: proc(bytes: ^[BINDING_BYTES]u8) {
	digest := sha256(bytes[:200])
	copy(bytes[200:], digest[:])
}

@(test)
command_binding_is_the_plan_magic_with_the_version_two_header :: proc(t: ^testing.T) {
	h := command_header()
	bytes, ok := build_binding_command(h, {0 = 3}, {0 = 4})
	testing.expect(t, ok && string(bytes[:8]) == BINDING_MAGIC_PLAN && string(bytes[8:16]) == "NOKORUN2")
	info, good := decode_binding_info(bytes[:])
	testing.expect(t, good && info.header.commands && info.kind == .Ordinary && info.version == .Plan_1 &&
		info.header.identity == h.identity)
	_, _, _, contract, decoded := decode_binding_contract(bytes[:])
	testing.expect(t, decoded && contract == .V1)
	// Only a command header is built this way, and never any other way.
	plain := h
	plain.commands = false
	_, ok = build_binding_command(plain, {}, {})
	testing.expect(t, !ok)
	_, ok = build_binding_plan(.Ordinary, h, {}, {})
	testing.expect(t, !ok)
	_, ok = build_binding(h, {}, {})
	testing.expect(t, !ok)
	// The version two header under another plan magic is refused.
	for magic in ([?]string{BINDING_MAGIC_PLAN_MODEL, BINDING_MAGIC_PLAN_PROFILE, BINDING_MAGIC_HTTP}) {
		other := bytes
		copy(other[:8], magic)
		reseal(&other)
		_, _, _, _, accepted := decode_binding_contract(other[:])
		testing.expect(t, !accepted)
	}
}

@(test)
no_binding_magic_takes_a_command_journal_header :: proc(t: ^testing.T) {
	h := command_header()
	enc, ok := st.encode_header(h)
	testing.expect(t, ok)
	plain := h
	plain.commands = false
	control, cok := st.encode_header(plain)
	testing.expect(t, cok)
	magics := [?]string{
		BINDING_MAGIC, BINDING_MAGIC_V2, BINDING_MAGIC_V3, BINDING_MAGIC_PLAN, BINDING_MAGIC_PLAN_MODEL,
		BINDING_MAGIC_PLAN_PROFILE, BINDING_MAGIC_DERIVED, BINDING_MAGIC_V4,
	}
	// Only the monitored binding takes a receipt for a monitored header.
	observed := h
	observed.commands, observed.monitored, observed.stall_ms = false, true, 5
	monitored, mok := st.encode_header(observed)
	testing.expect(t, mok)
	for magic in magics {
		bytes: [BINDING_BYTES]u8
		copy(bytes[:8], magic)
		copy(bytes[8:], enc[:])
		reseal(&bytes)
		_, _, _, _, accepted := decode_binding_contract(bytes[:])
		testing.expectf(t, !accepted, "%s took a command header", magic)
		_, encoded := encode_receipt({binding = bytes, revision = 1, run_id = h.identity.run_id})
		testing.expectf(t, !encoded, "%s got a receipt for a command header", magic)
		copy(bytes[8:], control[:])
		reseal(&bytes)
		_, _, _, _, accepted = decode_binding_contract(bytes[:])
		testing.expectf(t, accepted, "%s refused its control", magic)
		if magic == BINDING_MAGIC_V4 {
			copy(bytes[8:], monitored[:])
			reseal(&bytes)
		}
		_, encoded = encode_receipt({binding = bytes, revision = 1, run_id = h.identity.run_id})
		testing.expectf(t, encoded, "%s got no receipt for its control", magic)
	}
	for magic in ([?]string{BINDING_MAGIC_REVIEW, BINDING_MAGIC_CATALOG, BINDING_MAGIC_WINDOW}) {
		bytes: [BINDING_BYTES]u8
		copy(bytes[:8], magic)
		copy(bytes[8:], enc[:])
		reseal(&bytes)
		_, _, _, review := decode_binding_review(bytes[:])
		_, _, _, catalog := decode_binding_catalog(bytes[:])
		_, _, _, window := decode_window_binding(bytes[:])
		testing.expectf(t, !review && !catalog && !window, "%s took a command header", magic)
		_, encoded := encode_receipt({binding = bytes, revision = 1, run_id = h.identity.run_id})
		testing.expectf(t, !encoded, "%s got a receipt for a command header", magic)
		copy(bytes[8:], control[:])
		reseal(&bytes)
		_, _, _, review = decode_binding_review(bytes[:])
		_, _, _, catalog = decode_binding_catalog(bytes[:])
		_, _, _, window = decode_window_binding(bytes[:])
		testing.expectf(t, review || catalog || window, "%s refused its control", magic)
		_, encoded = encode_receipt({binding = bytes, revision = 1, run_id = h.identity.run_id})
		testing.expectf(t, encoded, "%s got no receipt for its control", magic)
	}
}

@(test)
the_commands_pair_is_removed_once_and_whole :: proc(t: ^testing.T) {
	buf: [32]string
	out, dir, found, ok := strip_commands({"--store", "/s", "--commands", "/w", "--authorize-launch", "f"}, &buf)
	testing.expect(t, ok && found && dir == "/w" && len(out) == 3 && out[2] == "f")
	// With an agent grant the authorization stays for it.
	out, _, _, ok = strip_commands({"--claude", "/c", "--authorize-launch", "--commands", "/w"}, &buf)
	testing.expect(t, ok && len(out) == 3 && out[2] == "--authorize-launch")
	out, _, found, ok = strip_commands({"--store", "/s"}, &buf)
	testing.expect(t, ok && !found && len(out) == 2)
	for bad in ([?][]string{
		{"--commands"},
		{"--commands", "/w"},
		{"--commands", "w", "--authorize-launch"},
		{"--commands", "/w/", "--authorize-launch"},
		{"--commands", "/w", "--authorize-launch", "--authorize-launch"},
		{"--commands", "/w", "--commands", "/w", "--authorize-launch"},
	}) {
		_, _, _, good := strip_commands(bad, &buf)
		testing.expect(t, !good)
	}
}

@(test)
the_fingerprint_seals_the_directory_and_the_agent_grant :: proc(t: ^testing.T) {
	grant := fr.Grant{model = "m"}
	commands :: proc(dir: string, has_grant: bool, grant: fr.Grant) -> [32]u8 {
		return seal_of_request({commands = true, command_dir = dir, has_grant = has_grant, grant = grant})
	}
	base := commands("/w", false, {})
	testing.expect(t, base == commands("/w", false, grant))
	testing.expect(t, base != commands("/x", false, {}))
	testing.expect(t, base != commands("/w", true, grant))
	other := grant
	other.model = "n"
	testing.expect(t, commands("/w", true, grant) != commands("/w", true, other))
	testing.expect(t, base != grant_fingerprint(false, {}))
}

@(private = "file")
Failures_Fixture :: struct {
	plan: ^fr.Plan,
	s:    ^Session,
	head: ^rs.Workspace,
	v:    ^View,
	out:  ^Report,
}

@(private = "file")
failures_fixture_free :: proc(f: ^Failures_Fixture, a: mem.Allocator) {
	free(f.plan, a)
	free(f.s, a)
	free(f.head, a)
	free(f.v, a)
	free(f.out, a)
	f^ = {}
}

// All five owners or none.
@(private = "file")
failures_fixture :: proc(a: mem.Allocator) -> (Failures_Fixture, bool) {
	f: Failures_Fixture
	err: mem.Allocator_Error
	f.plan, err = new(fr.Plan, a)
	if err == nil {f.s, err = new(Session, a)}
	if err == nil {f.head, err = new(rs.Workspace, a)}
	if err == nil {f.v, err = new(View, a)}
	if err == nil {f.out, err = new(Report, a)}
	if err != nil {
		failures_fixture_free(&f, a)
		return {}, false
	}
	return f, true
}

@(test)
a_failure_report_fixture_is_whole_or_absent :: proc(t: ^testing.T) {
	for at in 1 ..= 5 {
		fa := Fail_Alloc_RH{fail_at = at}
		f, ok := failures_fixture({procedure = fail_alloc_rh, data = &fa})
		testing.expectf(t, !ok && f == {}, "allocation %d: a partial fixture", at)
		testing.expectf(t, fa.live == 0 && fa.count == at, "allocation %d: %d live", at, fa.live)
	}
	fa := Fail_Alloc_RH{}
	a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
	f, ok := failures_fixture(a)
	if !testing.expect(t, ok && fa.live == 5) {return}
	failures_fixture_free(&f, a)
	testing.expect_value(t, fa.live, 0)
}

// Two recorded command failures, then the second one's evidence is damaged in
// four ways. The view fails and shows neither row nor any output.
@(test)
a_failure_report_never_drops_a_failed_step :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-failures-XXXXXX")
	root_fd, device, _, walked := walk_root(root)
	if !testing.expect_value(t, walked, st_none()) {return}
	defer close_fd(root_fd)
	host, made := make_host_dir(root_fd, "h-0000000000000001")
	if !testing.expect_value(t, made, st_none()) {return}
	defer close_fd(host)

	f, built := failures_fixture(context.allocator)
	if !testing.expect(t, built, "fixture allocation") {return}
	defer failures_fixture_free(&f, context.allocator)
	plan, s, head, v, out := f.plan, f.s, f.head, f.v, f.out
	plan.n_steps = 2
	plan.nodes[0] = {kind = .Command}
	s.a = context.allocator
	s.plan, s.head = plan, head
	s.header.commands = true
	s.identity = {run_id = 1, definition = {0 = 1}, policy = {0 = 2}}
	s.head.header.identity = s.identity
	s.result_ctx = {host_fd = host, device = device, identity = s.identity}
	s.head.scheduler.used = 3

	REPORT :: `{"status":"exited","code":1,"stdoutBytes":6,"stdout":"SECRET"}`
	keys: [2]rs.Key
	for i in 0 ..< 2 {
		keys[i] = {identity = s.identity, ticket = {run_id = 1, serial = u32(i + 1), step = u32(i)}, attempt = 1}
		ref := ref_of(transmute([]u8)string(REPORT))
		if !testing.expect_value(t, stage_result(&s.result_ctx, keys[i], ref, transmute([]u8)string(REPORT)), st_none()) {return}
		s.head.receipts[i] = {ticket = keys[i].ticket, attempt = 1, disposition = .Failure, output = ref}
	}
	// A failure without evidence has no row and is not an error.
	s.head.receipts[2] = {ticket = {run_id = 1, serial = 3}, attempt = 1, disposition = .Failure}
	v.identity, v.receipt_count = s.identity, 3
	copy(v.receipts[:], s.head.receipts[:3])
	testing.expect_value(t, fill_command_failures(s, v), st_none())
	if !testing.expect_value(t, v.failure_count, 2) {return}
	for &row in v.failures[:2] {
		testing.expect_value(t, string(row.text[:row.n]), `{"status":"exited","code":1,"stdoutBytes":6}`)
	}

	name := result_name(keys[1], s.head.receipts[1].output)
	leaf: [128]u8
	copy(leaf[:], name[:])
	path := cstring(&leaf[0])
	rewrite :: proc(t: ^testing.T, host: i32, path: cstring, text: string) -> bool {
		fd := posix.openat(posix.FD(host), path, {.WRONLY, .TRUNC})
		if !testing.expect(t, fd >= 0) {return false}
		defer posix.close(fd)
		return testing.expect(t, posix.write(fd, raw_data(text), len(text)) == len(text))
	}
	refused :: proc(t: ^testing.T, s: ^Session, v: ^View, out: ^Report, what: string) {
		out^ = {}
		fill_view(s, out)
		testing.expectf(t, out.kind == .Error && out.view.failure_count == 0, "%s: %v", what, out.kind)
		testing.expectf(t, !strings.contains(report_code(out), "SECRET"), "%s: output in the error", what)
	}

	// Another digest at the same size.
	other := `{"status":"exited","code":2,"stdoutBytes":6,"stdout":"SECRET"}`
	if !rewrite(t, host, path, other) {return}
	refused(t, s, v, out, "digest")
	// Another length.
	if !rewrite(t, host, path, REPORT + " ") {return}
	refused(t, s, v, out, "length")
	// Unreadable.
	if !rewrite(t, host, path, REPORT) {return}
	if !testing.expect(t, posix.fchmodat(posix.FD(host), path, {}, {}) == .OK) {return}
	refused(t, s, v, out, "read")
	mode := transmute(posix.mode_t)u16(0o600)
	if !testing.expect(t, posix.fchmodat(posix.FD(host), path, mode, {}) == .OK) {return}
	// Stored and intact, but not a command report.
	junk := "not a report"
	ref := ref_of(transmute([]u8)junk)
	if !testing.expect_value(t, stage_result(&s.result_ctx, keys[1], ref, transmute([]u8)junk), st_none()) {return}
	s.head.receipts[1].output = ref
	refused(t, s, v, out, "conversion")

	// Healthy again, the same view reports both rows.
	s.head.receipts[1].output = ref_of(transmute([]u8)string(REPORT))
	out^ = {}
	fill_view(s, out)
	testing.expect_value(t, out.kind, Report_Kind.View_Report)
	testing.expect_value(t, out.view.failure_count, 2)
}

@(private = "file")
TRACKED_GRANT_SOURCE :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"[[]]"},{"id":"c","kind":"command","command":{"argv":["/bin/true"],"output":"status","changeTracking":{"rootIdentity":"1:2","pathsFrom":""}}},{"id":"j","kind":"pass"}],"steps":[{"id":"s","nodeId":"s"},{"id":"c","nodeId":"c"},{"id":"j","nodeId":"j"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"c","joinStepId":"j","fanoutDecl":{"itemsFrom":"","writeOwnership":{"mode":"shared-workspace"}}}}]}`

@(test)
change_grant_checks_the_resolved_worker_and_directory :: proc(t: ^testing.T) {
	p,d := fpl.compile(transmute([]u8)string(TRACKED_GRANT_SOURCE),nil,context.allocator)
	if !testing.expect_value(t,d.code,fpl.Code.None) {return}
	defer fpl.release(&p)
	for req,i in ([?]Request{{commands = true,command_dir = "/w"},{},{commands = true,command_dir = "/"},
		{commands = true,command_dir = "/w/../q"},{command_dir = "/w"}}) {
		binding,allowed := command_change_grant(&p,1,req)
		testing.expect(t,allowed == (i == 0))
		if allowed {testing.expect(t,binding == {0,1,0})}
	}
}

@(test)
change_command_slot_allocation_refusals_release_every_owner :: proc(t: ^testing.T) {
	Forbid_Allocation :: struct {base: mem.Allocator, count, at: int}
	allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
		old: rawptr, old_size: int, loc := #caller_location) -> ([]byte,mem.Allocator_Error) {
		f := (^Forbid_Allocation)(data)
		if mode == .Alloc || mode == .Alloc_Non_Zeroed {
			f.count += 1
			if f.count == f.at {return nil,.Out_Of_Memory}
		}
		return f.base.procedure(f.base.data,mode,size,alignment,old,old_size,loc)
	}
	handle,d := fpl.compile(transmute([]u8)string(TRACKED_GRANT_SOURCE),nil,context.allocator)
	if !testing.expect_value(t,d.code,fpl.Code.None) {return}
	defer fpl.release(&handle)
	owner,code := local.open_owner(&handle,{roles = {.Compute},command = true,dynamic_items = true},context.allocator)
	if !testing.expect_value(t,code,fpl.Code.None) {return}
	defer local.release_owner(&owner)
	s, alloc_error := new(Session,context.allocator)
	if !testing.expect(t,alloc_error == nil) {return}
	defer free(s,context.allocator)
	s.plan = local.owner_plan(&owner)
	s.req = {commands = true,command_dir = "/never-opened"}
	s.admitted.has,s.admitted.handle = true,handle
	s.authority = {.Command}
	s.identity = {run_id = 1,definition = {0=1},policy = {0=2}}
	h := rs.Header{identity = s.identity,limit = 8,start_ms = 1,deadline_ms = 1000,commands = true,dynamic_items = true}
	current, current_error := new(rs.Workspace,context.allocator)
	if !testing.expect(t,current_error == nil) {return}
	defer free(current,context.allocator)
	scratch, scratch_error := new(rs.Workspace,context.allocator)
	if !testing.expect(t,scratch_error == nil) {return}
	defer free(scratch,context.allocator)
	s.head,s.scratch = current,scratch
	if !testing.expect(t,rs.create(s.head,s.plan,h)) {return}
	commit :: proc(s: ^Session, e: rs.Event) -> bool {
		d := rs.prepare(s.head,s.plan,s.identity,s.head.revision,{now_ms = 1},{event=e},s.scratch)
		if d.status != .Prepared {return false}
		s.head,s.scratch = s.scratch,s.head
		return true
	}
	if !testing.expect(t,commit(s,{op=.Reserve})) {return}
	source := rs.active_view(s.head)[0].key
	if !testing.expect(t,commit(s,{op=.Dispatch,key=source}) &&
		commit(s,{op=.Complete,key=source,outcome=.Success}) && commit(s,{op=.Reserve})) {return}
	worker := rs.active_view(s.head)[0].key
	if !testing.expect(t,commit(s,{op=.Dispatch,key=worker})) {return}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track,context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	for at in 1 ..= 3 {
		f := Forbid_Allocation{base = mem.tracking_allocator(&track),at = at}
		s.a = {allocate,&f}
		ready := command_prepare(s,0,1)
		testing.expect_value(t,f.count,at)
		testing.expect(t,ready == (at == 3))
		if ready {
			slot := s.command.slots[0]
			testing.expect(t,slot.tracked && !slot.change.ready)
		}
		command_release(s)
		s.a = {}
		testing.expect_value(t,len(track.allocation_map),0)
	}
}
