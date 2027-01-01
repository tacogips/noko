#+build darwin
#+test
package runhost

// Edge cases for the durable catalog start that catalog_host_darwin_test does
// not pin: exact opener, revalidate and release counts across every reopen and
// a later denial, grants refused before any file is staged, tampered derived
// state restored one file at a time, and allocation accounting on a real store.
// The adapter is a counting fake over real runstore files, as in the sibling
// test, so lock, staging, publication and reopen code is the production code.

import "core:mem"
import "core:strconv"
import "core:sys/posix"
import "core:testing"

@(private="file")
EDGE_LITERAL :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"go"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

// Same length as EDGE_LITERAL with one valid letter changed.
@(private="file")
EDGE_LITERAL_SAME_LENGTH :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"no"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private="file")
EDGE_PARAMETERIZED :: `{"format":"noko-plan-1","id":"w","entryStepId":"s","requires":["db"],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[{"name":"p","type":"text"}]}`

@(private="file")
EDGE_TOKEN_T :: "02020202020202020202020202020202/t/6"

@(private="file")
EDGE_TOKEN_W :: "02020202020202020202020202020202/w/7"

@(private="file")
EDGE_SEQUENCE_T :: 6

@(private="file")
EDGE_SEQUENCE_W :: 7

@(private="file")
EDGE_AUTHORITY_BYTE :: 2

@(private="file")
EDGE_STORE_SUFFIX :: "/rh-edge-XXXXXX"

@(private="file")
EDGE_SOURCE_FILE :: "source"

@(private="file")
EDGE_FILE_BUF :: 2048

@(private="file")
EDGE_MAX_ALLOC_FAILS :: 600

@(private="file")
EDGE_FIRST_RUN :: 2000

@(private="file")
Edge_Cat :: struct {
	source:       []u8,
	coord:        Catalog_Coord,
	revision:     [32]u8,
	instance:     [32]u8,
	begin_status: Catalog_Status,
	reval_status: Catalog_Status,
	release_ok:   bool,
	scribble:     bool,
	begins:       int,
	revals:       int,
	releases:     int,
}

@(private="file")
edge_begin :: proc(ctx: rawptr, out: ^Catalog_Selected) -> Catalog_Status {
	f := cast(^Edge_Cat)ctx
	f.begins += 1
	if f.begin_status != .Ok {
		return f.begin_status
	}
	out^ = {coord = f.coord, source = f.source, revision = f.revision, instance = f.instance}
	return .Ok
}

@(private="file")
edge_reval :: proc(ctx: rawptr) -> Catalog_Status {
	f := cast(^Edge_Cat)ctx
	f.revals += 1
	if f.scribble {
		for i in 0 ..< len(f.source) {f.source[i] = 'X'}
	}
	return f.reval_status
}

@(private="file")
edge_release :: proc(ctx: rawptr) -> bool {
	f := cast(^Edge_Cat)ctx
	f.releases += 1
	return f.release_ok
}

@(private="file")
edge_host :: proc(f: ^Edge_Cat) -> Catalog_Host {
	return {ctx = f, begin = edge_begin, revalidate = edge_reval, release = edge_release}
}

@(private="file")
edge_platform :: proc(bp: ^Bar_Ctx) -> Platform {
	return Platform{
		ctx = bp, write = bar_write, snapshot = bar_snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		barrier = bar_hit,
	}
}

// Builds an adapter whose digests come from real admission of the source. The
// source is copied so a scribbling adapter cannot touch the constant.
@(private="file")
edge_fake :: proc(t: ^testing.T, source: string, id: string, seq: i64, in_: Inputs) -> (f: Edge_Cat, ok: bool) {
	src := transmute([]u8)source
	ad, code := admit_source_inputs(src, in_, false, context.allocator)
	if !testing.expect_value(t, code, "") {return}
	defer admitted_release(&ad)
	f.source = make([]u8, len(src), context.temp_allocator)
	copy(f.source, src)
	for i in 0 ..< 16 {f.coord.authority[i] = EDGE_AUTHORITY_BYTE}
	f.coord.id = id
	f.coord.sequence = seq
	f.revision, f.instance = ad.revision, ad.instance
	f.release_ok = true
	return f, true
}

@(private="file")
edge_start :: proc(t: ^testing.T, bp: ^Bar_Ctx, root, run_id, token: string, f: ^Edge_Cat, extra: []string, a: mem.Allocator) -> (out: Report, code: int) {
	args: [16]string
	args[0], args[1], args[2], args[3] = "--store", root, "--run-id", run_id
	args[4], args[5] = "--catalog-snapshot", token
	n := 6
	for e in extra {
		args[n] = e
		n += 1
	}
	req, kind := parse_request("run", args[:n])
	if !testing.expect(t, kind == .Ok && req.has_snapshot) {return}
	host := edge_host(f)
	code = execute_catalog(req, &host, edge_platform(bp), a, &out)
	return
}

// A fresh process view: status or resume never reach the adapter.
@(private="file")
edge_reopen :: proc(t: ^testing.T, bp: ^Bar_Ctx, verb: string, root, run_id: string, extra: []string) -> Report {
	args: [12]string
	args[0], args[1], args[2], args[3] = "--store", root, "--run-id", run_id
	copy(args[4:], extra)
	req, kind := parse_request(verb, args[:4 + len(extra)])
	out: Report
	if !testing.expect(t, kind == .Ok) {return out}
	_ = execute(req, edge_platform(bp), context.allocator, &out)
	return out
}

@(private="file")
edge_name_absent :: proc(t: ^testing.T, root: string, id: u64) {
	root_fd, _, _, wr := walk_root(root)
	if !testing.expect(t, wr == .None) {return}
	defer close_fd(root_fd)
	run_name := id_hex(id)
	host_name: [18]u8
	copy(host_name[:2], "h-")
	copy(host_name[2:], run_name[:])
	run_exists, _ := entry_exists(root_fd, string(run_name[:]))
	host_exists, _ := entry_exists(root_fd, string(host_name[:]))
	testing.expect(t, !run_exists && !host_exists)
}

// The frozen host directory of one run, opened for the test only.
@(private="file")
Edge_Host_Dir :: struct {
	root_fd, host_fd: i32,
	device:           u64,
}

@(private="file")
edge_open_host :: proc(t: ^testing.T, root: string, id: u64) -> (d: Edge_Host_Dir, ok: bool) {
	root_fd, device, _, wr := walk_root(root)
	if !testing.expect(t, wr == .None) {return}
	run_name := id_hex(id)
	host_name: [18]u8
	copy(host_name[:2], "h-")
	copy(host_name[2:], run_name[:])
	host_fd, hr := open_named_dir(root_fd, string(host_name[:]))
	if !testing.expect(t, hr == .None) {
		close_fd(root_fd)
		return
	}
	return {root_fd, host_fd, device}, true
}

@(private="file")
edge_close_host :: proc(d: Edge_Host_Dir) {
	close_fd(d.host_fd)
	close_fd(d.root_fd)
}

// Replaces one immutable private file. The name is unlinked first because the
// production writer never reuses a name.
@(private="file")
edge_replace :: proc(t: ^testing.T, d: Edge_Host_Dir, name: string, data: []u8) {
	name_buf: [256]u8
	testing.expect(t, len(name) < len(name_buf))
	if len(name) >= len(name_buf) {
		return
	}
	copy(name_buf[:], name)
	cname := cstring(raw_data(name_buf[:]))
	testing.expect(t, posix.unlinkat(posix.FD(d.host_fd), cname, {}) == .OK)
	testing.expect(t, write_immutable(d.host_fd, name, data, d.device) == .None)
}

@(test)
catalog_edges_wrong_grants_refuse_before_any_staging :: proc(t: ^testing.T) {
	set: Input_Set
	testing.expect_value(t, input_add_binding(&set, "p", "v"), Input_Error.None)
	testing.expect_value(t, input_add_dependency(&set, "db"), Input_Error.None)
	good_args := [?]string{"--param", "p=v", "--allow-dependency", "db"}
	wrong := [?][]string{
		{},
		{"--param", "p=v"},
		{"--allow-dependency", "db"},
		{"--param", "p=v", "--allow-dependency", "db", "--allow-dependency", "extra"},
		{"--param", "p=v", "--param", "extra=1", "--allow-dependency", "db"},
		{"--param", "p=other", "--allow-dependency", "other"},
		{"--param", "p=v", "--param", "p=v", "--allow-dependency", "db"},
	}
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, EDGE_STORE_SUFFIX)
	f, ok := edge_fake(t, EDGE_PARAMETERIZED, "w", EDGE_SEQUENCE_W, input_view(&set))
	if !ok {return}
	for grant, i in wrong {
		bp: Bar_Ctx
		before := f
		run_id := EDGE_FIRST_RUN + u64(i)
		id_buf: [24]u8
		wrong_text, wrong_formatted := strconv.write_int(id_buf[:], i64(run_id), 10)
		if !testing.expect(t, wrong_formatted) {return}
		out, code := edge_start(t, &bp, root, wrong_text, EDGE_TOKEN_W, &f, grant, context.allocator)
		testing.expect(t, code == 1 && out.kind == .Error)
		// The adapter was opened once, released once and never asked to revalidate,
		// so no commit point was reached.
		testing.expect_value(t, f.begins - before.begins, 1)
		testing.expect_value(t, f.revals - before.revals, 0)
		testing.expect_value(t, f.releases - before.releases, 1)
		// Nothing was created: no run entry, no host directory, no barrier hit.
		edge_name_absent(t, root, run_id)
		testing.expect_value(t, bp.n, 0)
	}
	// The exact grant on the same root still starts, so none of the refusals
	// left a reservation behind.
	bp: Bar_Ctx
	before := f
	id_buf: [24]u8
	good_text, good_formatted := strconv.write_int(id_buf[:], i64(EDGE_FIRST_RUN + len(wrong)), 10)
	if !testing.expect(t, good_formatted) {return}
	out, code := edge_start(t, &bp, root, good_text, EDGE_TOKEN_W, &f, good_args[:], context.allocator)
	testing.expect(t, code == 0 && out.kind == .View_Report && out.view.has_terminal)
	testing.expect_value(t, f.begins - before.begins, 1)
	testing.expect_value(t, f.revals - before.revals, 1)
	testing.expect_value(t, f.releases - before.releases, 1)

	// A stored snapshot combined with monitored progress is a typed request the
	// two exclusive routes never accept. It is refused as usage before the adapter
	// is opened, so no callback runs and nothing durable is created.
	{
		bp2: Bar_Ctx
		before2 := f
		mon_id := EDGE_FIRST_RUN + u64(len(wrong)) + 1
		mon_buf: [24]u8
		mon_text, mon_formatted := strconv.write_int(mon_buf[:], i64(mon_id), 10)
		if !testing.expect(t, mon_formatted) {return}
		args := [?]string{"--store", root, "--run-id", mon_text, "--catalog-snapshot", EDGE_TOKEN_W, "--param", "p=v", "--allow-dependency", "db"}
		req, kind := parse_request("run", args[:])
		if !testing.expect(t, kind == .Ok && req.has_snapshot) {return}
		req.progress = Progress_Request{enabled = true, stall_s = 1, replacements = 1}
		host := edge_host(&f)
		var_out: Report
		mcode := execute_catalog(req, &host, edge_platform(&bp2), context.allocator, &var_out)
		testing.expect(t, mcode == 2 && var_out.kind == .Error)
		testing.expect_value(t, f.begins - before2.begins, 0)
		testing.expect_value(t, f.revals - before2.revals, 0)
		testing.expect_value(t, f.releases - before2.releases, 0)
		edge_name_absent(t, root, mon_id)
		testing.expect_value(t, bp2.n, 0)
	}
}

@(test)
catalog_edges_resume_grants_must_match_exactly_without_catalog :: proc(t: ^testing.T) {
	set: Input_Set
	testing.expect_value(t, input_add_binding(&set, "p", "v"), Input_Error.None)
	testing.expect_value(t, input_add_dependency(&set, "db"), Input_Error.None)
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, EDGE_STORE_SUFFIX)
	f, ok := edge_fake(t, EDGE_PARAMETERIZED, "w", EDGE_SEQUENCE_W, input_view(&set))
	if !ok {return}
	bp: Bar_Ctx
	started, code := edge_start(t, &bp, root, "2100", EDGE_TOKEN_W, &f, {"--param", "p=v", "--allow-dependency", "db"}, context.allocator)
	testing.expect(t, code == 0 && started.view.has_terminal)
	surplus := [?][]string{
		{"--param", "p=v", "--allow-dependency", "db", "--allow-dependency", "extra"},
		{"--param", "p=v", "--param", "extra=1", "--allow-dependency", "db"},
		{"--param", "p=v"},
		{"--allow-dependency", "db"},
		{"--param", "p=V", "--allow-dependency", "db"},
	}
	for grant in surplus {
		out := edge_reopen(t, &bp, "resume", root, "2100", grant)
		testing.expect(t, out.kind == .Structural_Report || out.kind == .Error)
	}
	// The matching set in either order is accepted after every refusal.
	for grant in ([?][]string{{"--param", "p=v", "--allow-dependency", "db"}, {"--allow-dependency", "db", "--param", "p=v"}}) {
		out := edge_reopen(t, &bp, "resume", root, "2100", grant)
		testing.expect(t, out.kind == .View_Report && out.view.has_snapshot)
	}
	// Reopening never reached the adapter: the one open, check and release stand.
	testing.expect_value(t, f.begins, 1)
	testing.expect_value(t, f.revals, 1)
	testing.expect_value(t, f.releases, 1)
}

@(test)
catalog_edges_selected_run_ignores_later_source_changes_and_denial :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, EDGE_STORE_SUFFIX)
	f, ok := edge_fake(t, EDGE_LITERAL, "t", EDGE_SEQUENCE_T, {})
	if !ok {return}
	f.scribble = true
	bp: Bar_Ctx
	started, code := edge_start(t, &bp, root, "2200", EDGE_TOKEN_T, &f, nil, context.allocator)
	testing.expect(t, code == 0 && started.kind == .View_Report && started.view.has_terminal)
	testing.expect_value(t, f.begins, 1)
	testing.expect_value(t, f.revals, 1)
	testing.expect_value(t, f.releases, 1)
	token, tok := catalog_snapshot_decode(started.view.snapshot[:started.view.snapshot_n])
	testing.expect(t, tok && token.id == "t" && token.sequence == EDGE_SEQUENCE_T && token.authority[0] == EDGE_AUTHORITY_BYTE)

	// The catalog now disagrees in every way: head deleted, head moved, a
	// different digest pair, scribbled bytes and a release that would fail.
	f.begin_status = .Missing
	f.reval_status = .Conflict
	f.release_ok = false
	f.coord.sequence += 1
	f.coord.authority[0] ~= 1
	f.instance[0] ~= 1
	f.revision[0] ~= 1
	for _ in 0 ..< 2 {
		for verb in ([?]string{"status", "resume"}) {
			out := edge_reopen(t, &bp, verb, root, "2200", nil)
			testing.expect(t, out.kind == .View_Report && out.view.has_snapshot && out.view.has_terminal)
			// The reported token and digests are the committed ones.
			again, aok := catalog_snapshot_decode(out.view.snapshot[:out.view.snapshot_n])
			testing.expect(t, aok && again.id == token.id && again.sequence == token.sequence && again.authority == token.authority)
			testing.expect(t, out.view.plan_revision == started.view.plan_revision && out.view.plan_instance == started.view.plan_instance)
		}
	}
	// No reopen opened, checked or released the catalog again.
	testing.expect_value(t, f.begins, 1)
	testing.expect_value(t, f.revals, 1)
	testing.expect_value(t, f.releases, 1)
}

@(test)
catalog_edges_tampered_derived_state_is_refused_then_restored :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, EDGE_STORE_SUFFIX)
	f, ok := edge_fake(t, EDGE_LITERAL, "t", EDGE_SEQUENCE_T, {})
	if !ok {return}
	bp: Bar_Ctx
	started, code := edge_start(t, &bp, root, "2300", EDGE_TOKEN_T, &f, nil, context.allocator)
	if !testing.expect(t, code == 0 && started.view.has_terminal) {return}
	dir, dok := edge_open_host(t, root, 2300)
	if !dok {return}
	defer edge_close_host(dir)

	snap_buf: [CATALOG_SNAPSHOT_MAX]u8
	sn, sr := read_private_file(dir.host_fd, SNAPSHOT_FILE_NAME, snap_buf[:], 0, dir.device)
	testing.expect(t, sr == .None)
	inst_buf: [EDGE_FILE_BUF]u8
	in_n, ir := read_private_file(dir.host_fd, INSTANCE_PIN_NAME, inst_buf[:], 0, dir.device)
	testing.expect(t, ir == .None && in_n == 32)
	src_buf: [EDGE_FILE_BUF]u8
	src_n, srr := read_private_file(dir.host_fd, EDGE_SOURCE_FILE, src_buf[:], 0, dir.device)
	testing.expect(t, srr == .None && string(src_buf[:src_n]) == EDGE_LITERAL)
	if sr != .None || ir != .None || srr != .None {return}
	snapshot := snap_buf[:sn]
	instance := inst_buf[:in_n]

	// A tampered derived coordinate breaks the committed policy. The checks
	// are same-length or valid substitutions, never a structural accident.
	Policy_Case :: struct {
		name:   string,
		data:   []u8,
		orig:   []u8,
		mutate: proc(data: []u8),
	}
	status_cases := [?]Policy_Case{
		{INSTANCE_PIN_NAME, instance, instance, proc(d: []u8) {d[0] ~= 1}},
		{INSTANCE_PIN_NAME, instance, instance, proc(d: []u8) {d[len(d) - 1] ~= 0x80}},
		{SNAPSHOT_FILE_NAME, snapshot, snapshot, proc(d: []u8) {d[0] ~= 1}},
		{SNAPSHOT_FILE_NAME, snapshot, snapshot, proc(d: []u8) {d[17] = 'u'}},
	}
	for c in status_cases {
		bad := make([]u8, len(c.data))
		copy(bad, c.data)
		c.mutate(bad)
		edge_replace(t, dir, c.name, bad)
		out := edge_reopen(t, &bp, "status", root, "2300", nil)
		testing.expect(t, out.kind == .Error && report_code(&out) == "policy_validate")
		// Resume refuses it too, so tampering is no way around the status check.
		res := edge_reopen(t, &bp, "resume", root, "2300", nil)
		testing.expect(t, res.kind != .View_Report)
		edge_replace(t, dir, c.name, c.orig)
		delete(bad)
		good := edge_reopen(t, &bp, "status", root, "2300", nil)
		testing.expect(t, good.kind == .View_Report && good.view.has_snapshot)
	}
	// An extra trailing snapshot byte is not exact EOF.
	longer := make([]u8, sn + 1)
	copy(longer, snapshot)
	edge_replace(t, dir, SNAPSHOT_FILE_NAME, longer)
	out := edge_reopen(t, &bp, "status", root, "2300", nil)
	testing.expect(t, out.kind == .Error)
	edge_replace(t, dir, SNAPSHOT_FILE_NAME, snapshot)
	delete(longer)

	// A same-length valid source no longer hashes to the committed definition.
	testing.expect_value(t, len(EDGE_LITERAL_SAME_LENGTH), len(EDGE_LITERAL))
	edge_replace(t, dir, EDGE_SOURCE_FILE, transmute([]u8)string(EDGE_LITERAL_SAME_LENGTH))
	res := edge_reopen(t, &bp, "resume", root, "2300", nil)
	testing.expect(t, res.kind != .View_Report)
	edge_replace(t, dir, EDGE_SOURCE_FILE, transmute([]u8)string(EDGE_LITERAL))
	final := edge_reopen(t, &bp, "resume", root, "2300", nil)
	testing.expect(t, final.kind == .View_Report && final.view.has_snapshot)

	// The catalog was neither reached nor repaired by any refusal above.
	testing.expect_value(t, f.begins, 1)
	testing.expect_value(t, f.revals, 1)
	testing.expect_value(t, f.releases, 1)
}

@(test)
catalog_edges_real_store_start_frees_every_allocation_and_releases :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, EDGE_STORE_SUFFIX)
	failed_after_begin := 0
	succeeded := false
	for at in 1 ..= EDGE_MAX_ALLOC_FAILS {
		f, ok := edge_fake(t, EDGE_LITERAL, "t", EDGE_SEQUENCE_T, {})
		if !ok {return}
		fa := Fail_Alloc_RH{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
		bp: Bar_Ctx
		id_buf: [24]u8
		text, formatted := strconv.write_int(id_buf[:], i64(EDGE_FIRST_RUN + 1000 + at), 10)
		if !testing.expect(t, formatted) {return}
		out, code := edge_start(t, &bp, root, text, EDGE_TOKEN_T, &f, nil, a)
		// Release pairs with begin on every exit, and begin runs at most once.
		testing.expect(t, f.begins <= 1)
		testing.expect_value(t, f.releases, f.begins)
		if code == 0 {
			succeeded = true
			// The injected failure point lay beyond this run's allocations.
			testing.expect_value(t, f.revals, 1)
			break
		}
		testing.expect(t, out.kind == .Error)
		testing.expect_value(t, fa.live, 0)
		if f.begins == 1 {failed_after_begin += 1}
	}
	// Failures were injected after the selection was copied, and the sweep ended
	// at the first failure point past the last allocation of a full start.
	testing.expect(t, failed_after_begin > 0)
	testing.expect(t, succeeded)
}
