#+build darwin
#+test
package runhost

// Native create, release and reopen cases for the durable catalog start. The
// adapter is a counting fake over real runstore files, so the lock, staging,
// publication and reopen code is the production code. The adapter owns no
// SQLite here. Catalog-side behavior is tested with its own package.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fp "../flowplan"
import "../routine"
import statestephost "../statestep/host"

@(private = "file")
LITERAL :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"go"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
PARAMETERIZED :: `{"format":"noko-plan-1","id":"w","entryStepId":"s","requires":["db"],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[{"name":"p","type":"text"}]}`

@(private = "file")
TOKEN_T3 :: "01010101010101010101010101010101/t/3"

@(private = "file")
TOKEN_W5 :: "01010101010101010101010101010101/w/5"

@(private = "file")
Fake_Cat :: struct {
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

@(private = "file")
fake_begin :: proc(ctx: rawptr, out: ^Catalog_Selected) -> Catalog_Status {
	f := cast(^Fake_Cat)ctx
	f.begins += 1
	if f.begin_status != .Ok {
		return f.begin_status
	}
	out^ = {coord = f.coord, source = f.source, revision = f.revision, instance = f.instance}
	return .Ok
}

@(private = "file")
fake_reval :: proc(ctx: rawptr) -> Catalog_Status {
	f := cast(^Fake_Cat)ctx
	f.revals += 1
	if f.scribble {
		// The adapter reuses its buffer after the host copied it.
		for i in 0 ..< len(f.source) {f.source[i] = 'X'}
	}
	return f.reval_status
}

@(private = "file")
fake_release :: proc(ctx: rawptr) -> bool {
	f := cast(^Fake_Cat)ctx
	f.releases += 1
	return f.release_ok
}

@(private = "file")
fake_host :: proc(f: ^Fake_Cat) -> Catalog_Host {
	return {ctx = f, begin = fake_begin, revalidate = fake_reval, release = fake_release}
}

@(private = "file")
Cat_Run_Ctx :: struct {
	bar:                 Bar_Ctx,
	cat:                 ^Fake_Cat,
	releases_at_receipt: int,
}

@(private = "file")
cat_barrier :: proc(ctx: rawptr, point: Barrier_Point) {
	c := cast(^Cat_Run_Ctx)ctx
	bar_hit(&c.bar, point)
	if point == .Before_Initial_Receipt {
		c.releases_at_receipt = c.cat.releases
	}
}

@(private = "file")
cat_platform :: proc(c: ^Cat_Run_Ctx) -> Platform {
	return Platform{
		ctx = c, write = bar_write, snapshot = fake_snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		barrier = cat_barrier,
	}
}

@(private = "file")
literal_fake :: proc(t: ^testing.T, source: string, id: string, seq: i64, in_: Inputs, agent: bool) -> (f: Fake_Cat, ok: bool) {
	src := transmute([]u8)source
	ad, code := admit_source_inputs(src, in_, agent, context.allocator)
	if !testing.expect_value(t, code, "") {return}
	defer admitted_release(&ad)
	f.source = make([]u8, len(src), context.temp_allocator)
	copy(f.source, src)
	for i in 0 ..< 16 {f.coord.authority[i] = 1}
	f.coord.id = id
	f.coord.sequence = seq
	f.revision, f.instance = ad.revision, ad.instance
	f.release_ok = true
	return f, true
}

@(private = "file")
run_catalog :: proc(t: ^testing.T, root: string, run_id: string, token: string, f: ^Fake_Cat, extra: []string = nil) -> (out: Report, code: int, c: Cat_Run_Ctx) {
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
	c.cat = f
	host := fake_host(f)
	code = execute_catalog(req, &host, cat_platform(&c), context.allocator, &out)
	return
}

@(test)
catalog_token_is_canonical :: proc(t: ^testing.T) {
	c, ok := catalog_token_parse(TOKEN_T3)
	testing.expect(t, ok && c.id == "t" && c.sequence == 3 && c.authority[15] == 1)
	bads := [?]string{
		"", "latest", "01010101010101010101010101010101/t", "01010101010101010101010101010101/t/",
		"01010101010101010101010101010101/t/0", "01010101010101010101010101010101/t/03",
		"01010101010101010101010101010101/t/-3", "01010101010101010101010101010101/t/9223372036854775808",
		"0101010101010101010101010101010A/t/3", "00000000000000000000000000000000/t/3",
		"01010101010101010101010101010101/-t/3", "01010101010101010101010101010101/a..b/3",
		"01010101010101010101010101010101//3", "01010101010101010101010101010101/t/3/x",
		"0101010101010101010101010101010/t/3",
	}
	for b in bads {
		_, bok := catalog_token_parse(b)
		testing.expect(t, !bok)
	}
	_, max_ok := catalog_token_parse("01010101010101010101010101010101/t/9223372036854775807")
	testing.expect(t, max_ok)
}

@(test)
catalog_parse_accepts_only_the_designed_forms :: proc(t: ^testing.T) {
	base := []string{"--store", "/tmp/store-x", "--run-id", "9"}
	req, kind := parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "--catalog-snapshot", TOKEN_T3,
		"--max-steps", "4", "--param", "p=a=b é", "--allow-dependency", "db", "--param", "q=2"})
	testing.expect(t, kind == .Ok && req.has_snapshot && req.file == "" && req.max_steps == 4 && !req.has_grant)
	testing.expect(t, req.inputs.n_pairs == 2 && req.inputs.n_dependencies == 1)
	testing.expect(t, req.inputs.pairs[0].name == "p" && req.inputs.pairs[0].value == "a=b é" && req.inputs.dependencies[0] == "db")
	testing.expect(t, validate_request(req))
	// An explicit empty value reaches plan admission as a supplied binding.
	empty, empty_kind := parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "--catalog-snapshot", TOKEN_T3,
		"--param", "p=", "--allow-dependency", "db"})
	testing.expect_value(t, empty_kind, Parse_Kind.Ok)
	testing.expect(t, empty.has_snapshot && validate_request(empty))
	testing.expect_value(t, empty.inputs.n_pairs, 1)
	testing.expect_value(t, empty.inputs.pairs[0].name, "p")
	testing.expect_value(t, empty.inputs.pairs[0].value, "")
	// The same grant grammar applies, with no FILE.
	g, gkind := parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "--catalog-snapshot", TOKEN_T3,
		"--authorize-launch", "--claude", "/bin/claude", "--workdir", "/tmp", "--home", "/tmp", "--model", "m-1"})
	testing.expect(t, gkind == .Ok && g.has_grant && g.has_snapshot)
	// Resume resupplies inputs. Status and cancel take none.
	r, rkind := parse_request("resume", {"--store", "/tmp/store-x", "--run-id", "9", "--param", "p=v", "--allow-dependency", "db"})
	testing.expect(t, rkind == .Ok && r.inputs.n_pairs == 1 && r.inputs.n_dependencies == 1 && !r.has_snapshot && validate_request(r))
	_, skind := parse_request("status", {"--store", "/tmp/store-x", "--run-id", "9", "--param", "p=v"})
	testing.expect(t, skind == .Usage)
	_, ckind := parse_request("cancel", {"--store", "/tmp/store-x", "--run-id", "9", "--catalog-snapshot", TOKEN_T3})
	testing.expect(t, ckind == .Usage)
	// Refusals. Each is usage and none opens anything.
	bads := [?][]string{
		{"--catalog-snapshot", TOKEN_T3, "--catalog-snapshot", TOKEN_T3},
		{"--catalog-snapshot", TOKEN_T3, "wf.json"},
		{"--catalog-snapshot", "latest"},
		{"--catalog-snapshot"},
		{"--catalog-snapshot", TOKEN_T3, "--param", "novalue"},
		{"--catalog-snapshot", TOKEN_T3, "--param", "=v"},
		{"--catalog-snapshot", TOKEN_T3, "--param"},
		{"--catalog-snapshot", TOKEN_T3, "--allow-dependency", ""},
		{"--catalog-snapshot", TOKEN_T3, "--max-steps", "0"},
		{"--param", "p=v", "wf.json"},
		{"--allow-dependency", "db", "wf.json"},
		{"--catalog-snapshot", TOKEN_T3, "--allow-model", "m"},
	}
	for tail in bads {
		full: [16]string
		copy(full[:], base)
		copy(full[4:], tail)
		_, bkind := parse_request("run", full[:4 + len(tail)])
		testing.expect(t, bkind == .Usage)
	}
	// A selector on resume is refused.
	_, rs_kind := parse_request("resume", {"--store", "/tmp/store-x", "--run-id", "9", "--catalog-snapshot", TOKEN_T3})
	testing.expect(t, rs_kind == .Usage)
	// Input capacity is bounded before any store.
	many: [2 + 2 * (MAX_INPUT_BINDINGS + 1)]string
	many[0], many[1] = "--catalog-snapshot", TOKEN_T3
	for i in 0 ..< MAX_INPUT_BINDINGS + 1 {
		many[2 + 2 * i], many[3 + 2 * i] = "--param", "p=v"
	}
	big: [4 + len(many)]string
	copy(big[:], base)
	copy(big[4:], many[:])
	_, bigkind := parse_request("run", big[:])
	testing.expect(t, bigkind == .Usage)
}

@(test)
catalog_typed_requests_are_checked :: proc(t: ^testing.T) {
	req, kind := parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "--catalog-snapshot", TOKEN_T3})
	testing.expect(t, kind == .Ok && validate_request(req))
	bad := req
	bad.snapshot.sequence = 0
	testing.expect(t, !validate_request(bad))
	bad = req
	bad.snapshot.authority = {}
	testing.expect(t, !validate_request(bad))
	bad = req
	bad.file = "wf.json"
	testing.expect(t, !validate_request(bad))
	bad = req
	bad.inputs.n_pairs = MAX_INPUT_BINDINGS + 1
	testing.expect(t, !validate_request(bad))
	bad = req
	bad.op = .Status
	bad.verb = "status"
	testing.expect(t, !validate_request(bad))
	// Inputs without a snapshot are refused on a file run and a file run is unchanged.
	file_req, _ := parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "wf.json"})
	file_req.inputs.pairs[0] = {"p", "v"}
	file_req.inputs.n_pairs = 1
	testing.expect(t, !validate_request(file_req))
	// execute without the adapter, or an adapter without a snapshot, is usage.
	out: Report
	cap: Cap2
	platform := Platform{ctx = &cap, write = cap2_write, snapshot = fake_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot}
	testing.expect(t, execute(req, platform, context.allocator, &out) == 2 && report_code(&out) == "usage")
	f: Fake_Cat
	host := fake_host(&f)
	testing.expect(t, execute_catalog(file_req, &host, platform, context.allocator, &out) == 2)
	incomplete := Catalog_Host{ctx = &f}
	testing.expect(t, execute_catalog(req, &incomplete, platform, context.allocator, &out) == 2)
	testing.expect(t, f.begins == 0 && f.releases == 0)
}

@(test)
catalog_create_releases_before_receipt_and_reopens_without_catalog :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-cat-XXXXXX")
	f, ok := literal_fake(t, LITERAL, "t", 3, {}, false)
	if !ok {return}
	f.scribble = true
	out, code, c := run_catalog(t, root, "77", TOKEN_T3, &f)
	testing.expect(t, code == 0 && out.kind == .View_Report && out.view.has_terminal && out.view.terminal.cause == .Succeeded)
	testing.expect(t, f.begins == 1 && f.revals == 1 && f.releases == 1)
	// Release precedes the initial receipt, so no catalog resource spans a launch.
	testing.expect_value(t, c.releases_at_receipt, 1)
	testing.expect(t, out.view.has_plan && out.view.has_snapshot && out.view.snapshot_n == 16 + 1 + 1 + 8)
	snap := out.view.snapshot
	token, tok := catalog_snapshot_decode(snap[:out.view.snapshot_n])
	testing.expect(t, tok && token.id == "t" && token.sequence == 3)
	testing.expect(t, out.view.plan_revision == f.revision && out.view.plan_instance == f.instance)

	// A fresh status uses the frozen private files only. The adapter is never reached.
	f2 := f
	sreq, skind := parse_request("status", {"--store", root, "--run-id", "77"})
	testing.expect(t, skind == .Ok)
	var_out: Report
	var_cap: Cat_Run_Ctx
	var_cap.cat = &f2
	scode := execute(sreq, cat_platform(&var_cap), context.allocator, &var_out)
	testing.expect(t, scode == 0 && var_out.kind == .View_Report && var_out.view.has_snapshot)
	testing.expect(t, f2.begins == f.begins && f2.revals == f.revals && f2.releases == f.releases)

	// Replacing the snapshot with another valid coordinate is refused.
	idname := id_hex(77)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	copy(hname_arr[2:], idname[:])
	root_fd, device, _, wr := walk_root(root)
	if !testing.expect(t, wr == .None) {return}
	defer close_fd(root_fd)
	host_fd, hr := open_named_dir(root_fd, string(hname_arr[:]))
	if !testing.expect(t, hr == .None) {return}
	defer close_fd(host_fd)
	other := Catalog_Coord{id = "t", sequence = 4}
	for i in 0 ..< 16 {other.authority[i] = 1}
	obuf: [CATALOG_SNAPSHOT_MAX]u8
	on, eok := catalog_snapshot_encode(other, &obuf)
	testing.expect(t, eok)
	testing.expect(t, posix.unlinkat(posix.FD(host_fd), SNAPSHOT_FILE_NAME, {}) == .OK)
	testing.expect(t, write_immutable(host_fd, SNAPSHOT_FILE_NAME, obuf[:on], device) == .None)
	var_out = {}
	_ = execute(sreq, cat_platform(&var_cap), context.allocator, &var_out)
	testing.expect(t, var_out.kind == .Error && report_code(&var_out) == "policy_validate")
	// A missing snapshot is corrupt, never a downgrade to a plan binding.
	testing.expect(t, posix.unlinkat(posix.FD(host_fd), SNAPSHOT_FILE_NAME, {}) == .OK)
	var_out = {}
	_ = execute(sreq, cat_platform(&var_cap), context.allocator, &var_out)
	testing.expect(t, var_out.kind == .Error && report_code(&var_out) == "corrupt_validate")
}

@(test)
catalog_refusals_release_exactly_once :: proc(t: ^testing.T) {
	Case :: struct {
		begin, reval: Catalog_Status,
		release_ok:   bool,
		code:         string,
		begins, revals, releases: int,
	}
	cases := [?]Case{
		{.Conflict, .Ok, true, "conflict", 1, 0, 0},
		{.Missing, .Ok, true, "missing", 1, 0, 0},
		{.Busy, .Ok, true, "busy", 1, 0, 0},
		{.Unauthorized, .Ok, true, "unauthorized", 1, 0, 0},
		{.Ok, .Conflict, true, "conflict", 1, 1, 1},
		{.Ok, .Missing, true, "missing", 1, 1, 1},
		{.Ok, .Busy, false, "busy", 1, 1, 1},
	}
	for cs in cases {
		tmpl: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &tmpl, "/rh-cat-XXXXXX")
		f, ok := literal_fake(t, LITERAL, "t", 3, {}, false)
		if !ok {return}
		f.begin_status, f.reval_status, f.release_ok = cs.begin, cs.reval, cs.release_ok
		out, code, _ := run_catalog(t, root, "78", TOKEN_T3, &f)
		testing.expect(t, code == 1 && out.kind == .Error && report_code(&out) == cs.code)
		testing.expect(t, f.begins == cs.begins && f.revals == cs.revals && f.releases == cs.releases)
		// Nothing was published for a refused start.
		root_fd, _, _, wr := walk_root(root)
		if !testing.expect(t, wr == .None) {return}
		idname := id_hex(78)
		exists, _ := entry_exists(root_fd, string(idname[:]))
		testing.expect(t, !exists)
		close_fd(root_fd)
	}
}

@(test)
catalog_adapter_mismatch_is_refused_and_released :: proc(t: ^testing.T) {
	mutate := [?]proc(f: ^Fake_Cat){
		proc(f: ^Fake_Cat) {f.coord.sequence = 4},
		proc(f: ^Fake_Cat) {f.coord.id = "u"},
		proc(f: ^Fake_Cat) {f.coord.authority[0] = 2},
		proc(f: ^Fake_Cat) {f.instance[0] ~= 1},
		proc(f: ^Fake_Cat) {f.revision[0] ~= 1},
		proc(f: ^Fake_Cat) {f.source[len(f.source) - 3] = 'X'},
	}
	for m in mutate {
		tmpl: [posix.PATH_MAX + 1]u8
		root := fixture_store(t, &tmpl, "/rh-cat-XXXXXX")
		f, ok := literal_fake(t, LITERAL, "t", 3, {}, false)
		if !ok {return}
		m(&f)
		out, code, _ := run_catalog(t, root, "79", TOKEN_T3, &f)
		testing.expect(t, code == 1 && out.kind == .Error)
		testing.expect(t, f.begins == 1 && f.revals == 0 && f.releases == 1)
	}
}

@(test)
catalog_release_failure_keeps_commit_and_refuses_launch :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-cat-XXXXXX")
	f, ok := literal_fake(t, LITERAL, "t", 3, {}, false)
	if !ok {return}
	f.release_ok = false
	out, code, c := run_catalog(t, root, "80", TOKEN_T3, &f)
	testing.expect(t, code == 1 && out.kind == .Error && report_code(&out) == "catalog_release")
	testing.expect(t, f.releases == 1)
	// Neither a receipt nor a dispatch happened, but the journal is committed.
	testing.expect(t, bar_index(&c.bar, .Before_Initial_Receipt) < 0 && bar_index(&c.bar, .After_Dispatch) < 0)
	root_fd, _, _, wr := walk_root(root)
	if !testing.expect(t, wr == .None) {return}
	defer close_fd(root_fd)
	idname := id_hex(80)
	exists, _ := entry_exists(root_fd, string(idname[:]))
	testing.expect(t, exists)
}

@(test)
catalog_inputs_bind_the_run_and_must_be_resupplied :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-cat-XXXXXX")
	set: Input_Set
	testing.expect_value(t, input_add_binding(&set, "p", "a=b é"), Input_Error.None)
	testing.expect_value(t, input_add_dependency(&set, "db"), Input_Error.None)
	f, ok := literal_fake(t, PARAMETERIZED, "w", 5, input_view(&set), false)
	if !ok {return}
	// Missing, surplus and unknown inputs fail before any store exists.
	for extra in ([?][]string{
		{}, {"--param", "p=a=b é"}, {"--param", "p=a=b é", "--allow-dependency", "db", "--allow-dependency", "zz"},
		{"--param", "q=1", "--allow-dependency", "db"}, {"--param", "p=x", "--param", "p=y", "--allow-dependency", "db"},
	}) {
		bad, bcode, _ := run_catalog(t, root, "81", TOKEN_W5, &f, extra)
		testing.expect(t, bcode == 1 && bad.kind == .Error)
	}
	testing.expect(t, f.releases == f.begins)
	good, gcode, _ := run_catalog(t, root, "81", TOKEN_W5, &f, {"--allow-dependency", "db", "--param", "p=a=b é"})
	testing.expect(t, gcode == 0 && good.view.has_terminal && good.view.terminal.cause == .Succeeded)
	testing.expect(t, good.view.plan_instance == f.instance)

	// Reopen needs the same effective values, in any order.
	c: Cat_Run_Ctx
	c.cat = &f
	resume :: proc(t: ^testing.T, root: string, c: ^Cat_Run_Ctx, tail: []string) -> Report {
		args: [12]string
		args[0], args[1], args[2], args[3] = "--store", root, "--run-id", "81"
		copy(args[4:], tail)
		req, kind := parse_request("resume", args[:4 + len(tail)])
		testing.expect(t, kind == .Ok)
		out: Report
		_ = execute(req, cat_platform(c), context.allocator, &out)
		return out
	}
	ok1 := resume(t, root, &c, {"--param", "p=a=b é", "--allow-dependency", "db"})
	testing.expect(t, ok1.kind == .View_Report && ok1.view.has_snapshot)
	ok2 := resume(t, root, &c, {"--allow-dependency", "db", "--param", "p=a=b é"})
	testing.expect(t, ok2.kind == .View_Report)
	missing := resume(t, root, &c, {})
	testing.expect(t, missing.kind == .Structural_Report || missing.kind == .Error)
	changed := resume(t, root, &c, {"--param", "p=other", "--allow-dependency", "db"})
	testing.expect(t, changed.kind == .Structural_Report || changed.kind == .Error)
	denied := resume(t, root, &c, {"--param", "p=a=b é"})
	testing.expect(t, denied.kind == .Structural_Report || denied.kind == .Error)
	// The catalog was never opened on any reopen.
	testing.expect(t, f.begins == f.releases && f.revals == 1)

	// A non-catalog binding refuses inputs on resume.
	root2 := fixture_store(t, &tmpl, "/rh-cat-XXXXXX")
	bp: Bar_Ctx
	platform := Platform{ctx = &bp, write = bar_write, snapshot = bar_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot}
	freq, _ := parse_request("run", {"--store", root2, "--run-id", "82", "wf.json"})
	fout: Report
	testing.expect(t, execute(freq, platform, context.allocator, &fout) == 0)
	rreq, _ := parse_request("resume", {"--store", root2, "--run-id", "82", "--param", "p=v"})
	rout: Report
	testing.expect(t, execute(rreq, platform, context.allocator, &rout) == 2 && report_code(&rout) == "usage")
}

@(test)
catalog_start_frees_every_allocation_and_releases :: proc(t: ^testing.T) {
	req, kind := parse_request("run", {"--store", "/nonexistent-runhost-root-xyz", "--run-id", "9", "--catalog-snapshot", TOKEN_T3})
	testing.expect(t, kind == .Ok)
	f, ok := literal_fake(t, LITERAL, "t", 3, {}, false)
	if !ok {return}
	for at in 1 ..= 40 {
		fa := Fail_Alloc_RH{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
		f.begins, f.revals, f.releases = 0, 0, 0
		c: Cat_Run_Ctx
		c.cat = &f
		host := fake_host(&f)
		out: Report
		code := execute_catalog(req, &host, cat_platform(&c), a, &out)
		testing.expect(t, code == 1 && out.kind == .Error)
		testing.expect(t, fa.live == 0)
		testing.expect(t, f.releases == f.begins)
	}
}

@(private = "file")
native_catalog_probe :: proc(ctx: rawptr, d: ^Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, Native_Result) {
	f := (^Fake_Cat)(ctx)
	page, ok := d.view.(fp.Public_Page_View)
	if !ok || d.op != .Public_Page || !d.live(d.live_ctx) || f.releases != 2 ||
	   page.url != "https://example.org/" || !native_host_allowed(d.grant, "example.org") ||
	   d.grant.providers != {} {return 0, .Refused}
	return copy(out, `{"scope":"page","untrusted":true}`), .Ok
}

@(test)
native_catalog_requires_an_adapter_and_stays_local :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"read","kind":"native","native":{"op":"public.page","url":"https://example.org/"}}],"steps":[{"id":"s","nodeId":"seed"},{"id":"r","nodeId":"read"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"r"}}]}`
	ad, problem := admit_catalog_source(transmute([]u8)source, {}, false, true, context.allocator)
	if !testing.expect_value(t, problem, "") {return}
	defer admitted_release(&ad)
	tmpl: [posix.PATH_MAX + 1]u8
	store := fixture_store(t, &tmpl, "/rh-native-XXXXXX")
	req, syntax := parse_request("run", {"--store", store, "--run-id", "98", "--catalog-snapshot", TOKEN_T3,
		"--public-page", "example.org", "--authorize-launch"})
	if !testing.expect_value(t, syntax, Parse_Kind.Ok) {return}
	f := Fake_Cat{source = transmute([]u8)source, coord = req.snapshot, revision = ad.revision,
		instance = ad.instance, release_ok = true}
	host := fake_host(&f)
	c := Cat_Run_Ctx{cat = &f}
	p := cat_platform(&c)
	out: Report
	testing.expect(t, !catalog_launch_request_valid(req))
	http: Http_Input
	testing.expect_value(t, execute_with_host(req, p, &host, context.allocator, &out, nil, typed = &http), 2)
	testing.expect_value(t, f.begins, 0)
	testing.expect_value(t, execute_catalog(req, &host, p, context.allocator, &out), 1)
	testing.expect(t, report_code(&out) == "denied" && f.revals == 0 && f.releases == 1)
	p.public_native = {version = fp.PUBLIC_NATIVE_VERSION, ctx = &f, identity = proc(ctx: rawptr, op: fp.Native_Op, view: fp.Native_View) -> ([32]u8, bool) {return [32]u8{0 = 1}, true},
		run = native_catalog_probe, cancel = proc(ctx: rawptr, state: ^Native_Cancel) {}}
	code := execute_catalog(req, &host, p, context.allocator, &out)
	testing.expectf(t, code == 0 && out.kind == .View_Report && out.view.terminal.cause == .Succeeded,
		"native start exit %d code %s", code, report_code(&out))
	testing.expect_value(t, f.releases, 2)
	status, kind := parse_request("status", {"--store", store, "--run-id", "98"})
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
	p.public_native = {}
	testing.expect_value(t, execute(status, p, context.allocator, &out), 0)
	testing.expect(t, out.view.has_snapshot && out.view.receipt_count == 2 && out.view.terminal.cause == .Succeeded)
}

@(private = "file")
Service_Catalog_Fixture :: struct {
	selected: ^Fake_Cat,
	op: fp.Native_Op,
	binding: [32]u8,
	fresh_binds, compared_binds, launches: int,
	ticket: Native_Connector_Dispatch,
	result: Native_Result,
}

@(private = "file")
service_catalog_bind :: proc(ctx: rawptr, op: fp.Native_Op, view: fp.Native_View, grant: ^Service_Grant,
                             preview: Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	f := (^Service_Catalog_Fixture)(ctx)
	if op != f.op || !native_service_grant_matches(grant, op, view) || preview.step != "selected" ||
	   preview.snapshot != f.selected.coord || preview.source != f.selected.revision ||
	   preview.instance != f.selected.instance {return {}, false}
	if fresh {
		f.fresh_binds += 1
		if f.launches != 0 {return {}, false}
	} else {
		f.compared_binds += 1
	}
	return f.binding, true
}

@(private = "file")
SERVICE_ACCEPTED :: `{"state":"accepted","id":"synthetic"}`

@(private = "file")
service_catalog_dispatch :: proc(ctx: rawptr, d: ^Native_Dispatch, out: []u8, _: mem.Allocator) -> (int, Native_Result) {
	f := (^Service_Catalog_Fixture)(ctx)
	if f.selected.releases == 0 || f.launches != 0 || f.fresh_binds < 2 || d.op != f.op ||
	   !native_service_dispatch_valid(d) || !d.active(d.live_ctx) || !d.live(d.live_ctx) ||
	   d.service_binding != f.binding {
		return 0, .Refused
	}
	if fp.native_productivity_operation(d.op) {
		unbound := d^
		unbound.service_binding = {}
		if native_service_dispatch_valid(&unbound) {return 0, .Refused}
	}
	f.launches += 1
	p := d.connector
	// Keep only scalar dispatch evidence past join. The preview remains borrowed.
	f.ticket = {policy = p.policy, device = p.device, inode = p.inode, ticket = p.ticket}
	return copy(out, SERVICE_ACCEPTED), f.result
}

@(test)
native_service_catalog_dispatch_and_terminal_resume_use_the_original_grant :: proc(t: ^testing.T) {
	for c in ([]struct{operands, selector: string, op: fp.Native_Op, rights: []string}{
		{`{"op":"wrike.tasks.get","version":1,"account":"reader","operands":{"id":"T"}}`, "wrike.tasks.get@reader", .Wrike, {}},
		{`{"op":"resend.receiving.get","version":1,"account":"reader","id":"incoming"}`, "resend.receiving.get@reader", .Resend, {}},
		{`{"op":"resend.emails.send","version":1,"account":"writer","input":"/private/mail.json","inputSha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}`,
		 "resend.emails.send@writer", .Resend, {"--connector-read-grant", "/private/mail.json", "--connector-paid-send",
			"--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM}},
		{`{"op":"google-document-ocr.projects.locations.processors.dataset.listDocuments","version":"v1beta3","account":"reader","project":"p","location":"us","processor":"p"}`,
		 "google-document-ocr.projects.locations.processors.dataset.listDocuments@reader", .DocumentOCR, {"--connector-version", "v1beta3"}},
		{`{"op":"docs.document_get","version":1,"account":"reader","operands":{"document-id":"D"}}`, "docs.document_get@reader", .Docs, {}},
		{`{"op":"sheets.values_get","version":1,"account":"reader","operands":{"spreadsheet-id":"S","range":"Tab!A1"}}`,
		 "sheets.values_get@reader", .Sheets, {}},
		{`{"op":"drive.files_export","version":1,"account":"reader","operands":{"file-id":"F","mime-type":"application/pdf","output":"/private/out.pdf"}}`,
		 "drive.files_export@reader", .Drive, {"--connector-create-grant", "/private/out.pdf"}},
		{`{"op":"calendar.calendars","version":1,"account":"reader","operands":{}}`, "calendar.calendars@reader", .Calendar, {}},
		{`{"op":"gmail.digest","version":1,"account":"reader","operands":{"q":"in:inbox","first":2}}`,
		 "gmail.digest@reader", .Gmail_Action, {"--connector-store-read"}},
	}) {
		tmpl: [posix.PATH_MAX + 1]u8
		store := fixture_store(t, &tmpl, "/rh-service-XXXXXX")
		if !testing.expect(t, store != "") {return}
		defer testing.expect(t, os.remove_all(store) == nil)
		source, err := strings.concatenate({
			`{"format":"noko-plan-2","id":"t","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"provider","kind":"native","native":`,
			c.operands,
			`}],"steps":[{"id":"start","nodeId":"seed"},{"id":"selected","nodeId":"provider"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"selected"}}]}`,
		}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		ad, diagnostic := admit_catalog_source(transmute([]u8)source, {}, false, true, context.allocator)
		defer admitted_release(&ad)
		if !testing.expect_value(t, diagnostic, "") {return}
		coord, valid := catalog_token_parse(TOKEN_T3)
		if !testing.expect(t, valid) {return}
		_, _, _, literal := native_service_preview(&ad.handle, coord, 0)
		preview, op, _, selected := native_service_preview(&ad.handle, coord, 1)
		if !testing.expect(t, !literal && selected && op == c.op && preview.step == "selected") {return}
		_, google := native_connector_preview(&ad.handle, coord, 1)
		testing.expect(t, !google)

		f := Fake_Cat{source = transmute([]u8)source, coord = coord, revision = ad.revision,
			instance = ad.instance, release_ok = true}
		fixture := Service_Catalog_Fixture{selected = &f, op = c.op, binding = {0 = 7}, result = .Ok}
		// lifetime: execute_catalog releases the selection and joins the worker
		// before it returns, so the platform and adapter fixtures remain borrowed.
		cat := fake_host(&f)
		pctx := Cat_Run_Ctx{cat = &f}
		platform := cat_platform(&pctx)
		platform.public_native = {
			version = fp.PUBLIC_NATIVE_VERSION,
			services = {&fixture, service_catalog_bind, service_catalog_dispatch},
			cancel = proc(_: rawptr, _: ^Native_Cancel) {},
		}
		args: [32]string
		n := copy(args[:], []string{"--store", store, "--run-id", "98", "--authorize-launch", "--connector-grant", c.selector})
		n += copy(args[n:], c.rights)
		args[n], args[n+1] = "--catalog-snapshot", TOKEN_T3

		req, parsed := parse_request("run", args[:n+2])
		if !testing.expect(t, parsed == .Ok) {return}
		out: Report
		foreign_args := []string{"--store", store, "--run-id", "98", "--authorize-launch", "--connector-grant",
			"resend.domains.get@foreign", "--catalog-snapshot", TOKEN_T3}
		other_request, foreign_ok := parse_request("run", foreign_args)
		if !testing.expect_value(t, foreign_ok, Parse_Kind.Ok) {return}
		if len(c.rights) != 0 {
			// The original operation's rights are surplus on a Resend domain read.
			mixed := req
			mixed.native.connector = other_request.native.connector
			testing.expect_value(t, execute_catalog(mixed, &cat, platform, context.allocator, &out), 2)
			testing.expect_value(t, report_code(&out), "usage")
			testing.expect_value(t, f.begins, 0)
		}
		testing.expect_value(t, execute_catalog(other_request, &cat, platform, context.allocator, &out), 1)
		testing.expect(t, report_code(&out) == "denied" && f.begins == 1 && f.releases == 1 &&
			fixture.fresh_binds == 0 && fixture.launches == 0)
		if c.op == .Drive {
			// A well-formed grant for another sink must fail before family binding.
			swapped := req
			swapped.native.services.create_grant = "/private/another.pdf"
			testing.expect_value(t, execute_catalog(swapped, &cat, platform, context.allocator, &out), 1)
			testing.expect(t, report_code(&out) == "denied" && fixture.fresh_binds == 0 && fixture.launches == 0)
		}
		exit := execute_catalog(req, &cat, platform, context.allocator, &out)
		if !testing.expectf(t, exit == 0 && out.kind == .View_Report && out.view.terminal.cause == .Succeeded &&
			out.view.receipt_count == 2, "service run %v exit %d code %s", c.op, exit, report_code(&out)) {return}
		p := fixture.ticket
		testing.expect(t, fixture.launches == 1 && p.inode != 0 && p.policy == out.view.identity.policy &&
			p.ticket == out.view.receipts[1].ticket && p.ticket.run_id == 98 && p.ticket.step == 1 &&
			p.ticket.serial != 0 && p.ticket.wave == 0 && p.ticket.item == 0)
		before := out.view.receipts[1]
		testing.expect(t, int(before.output.size) == len(SERVICE_ACCEPTED) &&
			before.output.hash == sha256(transmute([]u8)string(SERVICE_ACCEPTED)))

		bare, bare_ok := parse_request("resume", args[:4])
		if !testing.expect(t, bare_ok == .Ok) {return}
		testing.expect_value(t, execute(bare, platform, context.allocator, &out), 1)
		testing.expect_value(t, report_code(&out), "denied")

		resume, resume_ok := parse_request("resume", args[:n])
		if !testing.expect(t, resume_ok == .Ok) {return}
		fresh_binds := fixture.fresh_binds
		foreign_resume, foreign_resume_ok := parse_request("resume", foreign_args[:len(foreign_args)-2])
		if !testing.expect_value(t, foreign_resume_ok, Parse_Kind.Ok) {return}
		testing.expect_value(t, execute(foreign_resume, platform, context.allocator, &out), 1)
		testing.expect_value(t, report_code(&out), "denied")
		testing.expect(t, fixture.launches == 1 && fixture.fresh_binds == fresh_binds)
		if c.selector == "resend.emails.send@writer" {
			swapped := resume
			swapped.native.confirm = "1123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
			testing.expect_value(t, execute(swapped, platform, context.allocator, &out), 1)
			testing.expect_value(t, report_code(&out), "denied")
		}
		testing.expect_value(t, execute(resume, platform, context.allocator, &out), 0)
		testing.expect(t, out.kind == .View_Report && out.view.receipt_count == 2 && out.view.receipts[1] == before &&
			fixture.launches == 1 && fixture.fresh_binds == fresh_binds)

		// The CLI supplies a records callback even for a connector resume.
		// A typed productivity caller must still be refused if it embeds one.
		route_calls := 0
		links := statestephost.Route_Link{ctx = &route_calls, with = proc(ctx: rawptr, _: [16]u8, _: string, _: i64,
			_: string, _: string, data: rawptr, body: proc(rawptr, ^routine.Link)) {
			(^int)(ctx)^ += 1
			body(data, nil)
		}}
		if fp.native_productivity_operation(c.op) {
			mixed := resume
			mixed.links = links
			testing.expect_value(t, execute(mixed, platform, context.allocator, &out), 2)
			testing.expect_value(t, report_code(&out), "usage")
		}
		compared := fixture.compared_binds
		testing.expect_value(t, process_main("resume", args[:n], links, platform.public_native), 0)
		testing.expect(t, fixture.compared_binds > compared && fixture.fresh_binds == fresh_binds &&
			fixture.launches == 1 && route_calls == 0)
		if c.selector == "gmail.digest@reader" {
			fixture.binding[0] = 8
			testing.expect_value(t, process_main("resume", args[:n], links, platform.public_native), 1)
			testing.expect_value(t, process_main("resume", args[:4], links, platform.public_native), 1)
			testing.expect(t, fixture.launches == 1 && fixture.fresh_binds == fresh_binds && route_calls == 0)
		}
		if c.selector == "resend.emails.send@writer" {
			args[3] = "99"
			second, valid_second := parse_request("run", args[:n+2])
			if !testing.expect(t, valid_second == .Ok) {return}
			testing.expect_value(t, execute_catalog(second, &cat, platform, context.allocator, &out), 1)
			testing.expect(t, report_code(&out) == "denied" && fixture.launches == 1)
		}
	}
}

@(test)
gmail_digest_cli_resume_rejects_malformed_grants :: proc(t: ^testing.T) {
	base := []string{"--store", "/private/store", "--run-id", "98", "--authorize-launch", "--connector-grant", "gmail.digest@reader"}
	for suffix in ([][]string{
		{},
		{"--connector-store-read", "--connector-store-read"},
		{"--connector-store-read", "--allow-send"},
		{"--connector-store-read", "--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM},
		{"--connector-store-read", "--state", "/private/state"},
	}) {
		args: [16]string
		n := copy(args[:], base)
		n += copy(args[n:], suffix)
		testing.expect_value(t, process_main("resume", args[:n]), 2)
	}
}
