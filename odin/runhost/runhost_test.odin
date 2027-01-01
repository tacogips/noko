#+test
package runhost

// Native package tests: pure parse and fencing decisions, canonical hash
// formats, and exact report goldens with a capturing platform. Process
// fixtures against the real CLI live in tests/check.py.

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import lg "../launchgate"
import rs "../runstate"
import st "../runstore"

@(test)
media_and_effective_are_mutually_exclusive :: proc(t: ^testing.T) {
	tail := [?]string{"--store", "/unused-media-store", "--run-id", "1", MEDIA_OPTION, "fixture", "/unused-plan"}
	req, parsed := parse_request("run", tail[:])
	if !testing.expect_value(t, parsed, Parse_Kind.Ok) {return}
	testing.expect(t, validate_request(req))
	out: Report
	effective: Effective_Launch
	// The empty platform provides no filesystem or adapter callback.
	testing.expect_value(t, execute_with_host(req, {}, nil, context.allocator, &out, nil, effective = &effective), 2)
	testing.expect_value(t, report_code(&out), "usage")
}

// The view and session extents follow the admission limits that fill them.
#assert(len(type_of(View{}.active)) == fr.MAX_CONCURRENCY)
#assert(len(type_of(View{}.receipts)) == fr.MAX_BUDGET)
#assert(len(type_of(View{}.pending_prompt)) == fr.MAX_QUESTION_PROMPT_BYTES)
#assert(len(type_of(Session{}.slots)) == fr.MAX_CONCURRENCY)

arr32 :: proc(first: u8) -> [32]u8 {
	a: [32]u8
	a[0] = first
	return a
}

arr16 :: proc(first: u8) -> [16]u8 {
	a: [16]u8
	a[0] = first
	return a
}

test_key :: proc(attempt: u64 = 1) -> rs.Key {
	id: rs.Identity
	id.run_id = 7
	id.definition = arr32(1)
	id.policy = arr32(2)
	return {
		identity = id,
		ticket = {run_id = 7, serial = 3, step = 1, wave = 0, item = 0},
		attempt = attempt,
	}
}

@(test)
canonical_run_id_cases :: proc(t: ^testing.T) {
	v, ok := canonical_run_id("1")
	testing.expect(t, ok && v == 1)
	v, ok = canonical_run_id("18446744073709551615")
	testing.expect(t, ok && v == max(u64))
	_, ok = canonical_run_id("18446744073709551616")
	testing.expect(t, !ok)
	_, ok = canonical_run_id("01")
	testing.expect(t, !ok)
	_, ok = canonical_run_id("0")
	testing.expect(t, !ok)
	_, ok = canonical_run_id("")
	testing.expect(t, !ok)
	_, ok = canonical_run_id("+7")
	testing.expect(t, !ok)
	_, ok = canonical_run_id("7 ")
	testing.expect(t, !ok)
}

@(test)
parse_durable_prefix :: proc(t: ^testing.T) {
	// status happy path
	req, kind := parse_request("status", {"--store", "/tmp/store-x", "--run-id", "42"})
	testing.expect(t, kind == .Ok && req.op == .Status && req.run_id == 42 && req.root == "/tmp/store-x")
	// sole help for each new verb
	_, kind = parse_request("status", {"--help"})
	testing.expect(t, kind == .Help)
	_, kind = parse_request("cancel", {"--help"})
	testing.expect(t, kind == .Help)
	read_line :: "GMAIL_GRANT: --authorize-launch --connector-grant gmail.collect@ACCOUNT or gmail.resume@ACCOUNT\n"
	draft_line :: "Draft: --authorize-launch --connector-grant gmail.draft_create@ACCOUNT --connector-apply ID --connector-confirm DIGEST\n"
	detailed_gmail_help :: read_line +
		"Reads require the exact gmail:reader sign-in and authorize a private checkpoint.\n" +
		"To continue mail collection, start the saved gmail.resume step in a fresh run.\n" + draft_line
	stored_run_help :: "usage: noko workflow run --store ROOT --run-id ID [--pause-uncertain] [--max-steps N] [--deadline-ms N] [GRANT] FILE\n" +
		"       noko workflow run --store ROOT --run-id ID --catalog-snapshot TOKEN [--max-steps N] [--deadline-ms N] GMAIL_GRANT\n" +
		read_line + draft_line

	req, kind = parse_request("resume", {"--help"})
	testing.expect(t, kind == .Help)
	testing.expect(t, req.op == .Resume && req.verb == "resume")
	testing.expect(t, req.root == "" && req.file == "" && req.run_id == 0)
	testing.expect(t, !req.has_snapshot && req.snapshot == {} && req.native == {} && !req.has_grant)
	testing.expect(t, strings.has_suffix(help_text(req.op),
		"For stored Gmail workflows, use the original GMAIL_GRANT. Resume uses the saved snapshot.\n" +
		detailed_gmail_help + "For stored service workflows, repeat the original grant and rights using the saved snapshot.\n" +
		HELP_SERVICE_GRANT))
	testing.expect(t, strings.has_suffix(HELP_RUN_CATALOG, "\n" + detailed_gmail_help + HELP_SERVICE_GRANT))

	req, kind = parse_request("run", {"--store", "--help"})
	testing.expect(t, kind == .Help)
	testing.expect(t, req.op == .Run && req.verb == "run")
	testing.expect(t, req.root == "" && req.file == "" && req.run_id == 0)
	testing.expect(t, !req.has_snapshot && req.snapshot == {} && req.native == {} && !req.has_grant)
	testing.expect_value(t, help_text(req.op), stored_run_help)
	// run --help after the durable prefix is usage, not help
	_, kind = parse_request("run", {"--store", "/tmp/store-x", "--run-id", "1", "--help"})
	testing.expect(t, kind == .Usage)
	// The catalog help selector belongs to the CLI adapter.
	for tail in ([][]string{
		{"--store", "-h"},
		{"--store", "--help", "extra"},
		{"--store", "/private/r", "--run-id", "1", "--help"},
		{"--store", "--catalog-snapshot", "--help"},
		{"--store", "--catalog-snapshot"},
		{"--store", "--catalog-snapshot", "--help", "extra"},
		{"--store", "--help", "--catalog-snapshot"},
	}) {
		_, kind = parse_request("run", tail)
		testing.expectf(t, kind == .Usage, "run %v should be usage", tail)
	}
	_, kind = parse_request("resume", {"--store", "--help"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_request("resume", {"--catalog-snapshot", "--help"})
	testing.expect(t, kind == .Usage)
	// leading-zero run id rejected
	_, kind = parse_request("status", {"--store", "/tmp/store-x", "--run-id", "01"})
	testing.expect(t, kind == .Usage)
	// relative root rejected at spelling
	_, kind = parse_request("status", {"--store", "relative", "--run-id", "1"})
	testing.expect(t, kind == .Usage)
	// trailing slash and dot components rejected
	_, kind = parse_request("status", {"--store", "/tmp/x/", "--run-id", "1"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_request("status", {"--store", "/tmp/./x", "--run-id", "1"})
	testing.expect(t, kind == .Usage)
	// extra operand on status rejected
	_, kind = parse_request("status", {"--store", "/tmp/store-x", "--run-id", "1", "extra"})
	testing.expect(t, kind == .Usage)
	// resume rejects budget overrides and positionals before grant parsing
	_, kind = parse_request("resume", {"--store", "/tmp/store-x", "--run-id", "1", "--max-steps", "3"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_request("resume", {"--store", "/tmp/store-x", "--run-id", "1", "--deadline-ms", "3"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_request("resume", {"--store", "/tmp/store-x", "--run-id", "1", "somefile"})
	testing.expect(t, kind == .Usage)
	// resume with a complete grant parses through flowrun.decide
	req, kind = parse_request("resume", {
		"--store", "/tmp/store-x", "--run-id", "1",
		"--authorize-launch", "--claude", "/bin/claude", "--workdir", "/tmp", "--home", "/tmp",
		"--model", "m-1",
	})
	testing.expect(t, kind == .Ok && req.has_grant && req.grant.model == "m-1" && req.grant.executable == "/bin/claude")
	// partial grant is usage
	_, kind = parse_request("resume", {"--store", "/tmp/store-x", "--run-id", "1", "--authorize-launch"})
	testing.expect(t, kind == .Usage)
	// run suffix through fr.decide keeps defaults and bounds
	req, kind = parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "--max-steps", "12", "wf.json"})
	testing.expect(t, kind == .Ok && req.run_id == 9 && req.max_steps == 12 && req.file == "wf.json" &&
		req.deadline_ms == fr.DEFAULT_DEADLINE_MS && !req.has_grant)
	_, kind = parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "--max-steps", "0", "wf.json"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "wf.json", "extra"})
	testing.expect(t, kind == .Usage)

	apply :: "0123456789abcdef0123456789abcdef"
	confirm :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	for verb in ([2]string{"run", "resume"}) {
		catalog_run := verb == "run"
		argv: [13]string
		argv[0], argv[1], argv[2], argv[3] = "--store", "/private/r", "--run-id", "1"
		prefix_len := 4
		if catalog_run {
			argv[4], argv[5] = "--catalog-snapshot", "00000000000000000000000000000001/mail/1"
			prefix_len = 6
		}
		argv[prefix_len], argv[prefix_len + 1] = "--authorize-launch", "--connector-grant"
		prefix_len += 2
		for fixture in ([]struct {
			args: []string,
			op: type_of(Native_Grant{}.gmail),
			apply, confirm: string,
		}{
			{{"gmail.collect@saved"}, .Gmail_Collect, "", ""},
			{{"gmail.resume@saved"}, .Gmail_Resume, "", ""},
			{{"gmail.draft_create@saved", "--connector-apply", apply, "--connector-confirm", confirm},
				.Gmail_Draft_Create, apply, confirm},
		}) {
			copy(argv[prefix_len:], fixture.args)
			req, kind = parse_request(verb, argv[:prefix_len + len(fixture.args)])
			testing.expectf(t, kind == .Ok, "%s %v should parse", verb, fixture.args)
			testing.expect(t, req.has_snapshot == catalog_run && req.file == "")
			testing.expect(t, req.native == Native_Selectors{
				authorized = true, connector = fixture.args[0], apply = fixture.apply, confirm = fixture.confirm,
			})
			grant, ok := native_selectors(req.native)
			testing.expect(t, ok && grant.gmail == fixture.op && grant.account == "saved")
			testing.expect(t, grant.apply == fixture.apply && grant.confirm == fixture.confirm)
		}
		for args in ([][]string{
			{"gmail.draft_create@saved", "--connector-apply", apply},
			{"gmail.draft_create@saved", "--connector-confirm", confirm},
			{"gmail.collect@saved", "--connector-confirm", confirm},
		}) {
			copy(argv[prefix_len:], args)
			_, kind = parse_request(verb, argv[:prefix_len + len(args)])
			testing.expectf(t, kind == .Usage, "%s %v should be usage", verb, args)
		}
	}
	_, kind = parse_request("run", {"--store", "/private/r", "--run-id", "1",
		"--authorize-launch", "--connector-grant", "gmail.collect@saved", "wf.json"})
	testing.expect(t, kind == .Usage)
}

@(test)
consume_start_is_one_use :: proc(t: ^testing.T) {
	key := test_key()
	right := Right{key = key, owner_token = 5, slot_generation = 1, dispatch_revision = 11, present = true}
	obs := Start_Observation {
		live_key = key, has_live = true, dispatch_revision = 11,
		owner_ok = true, has_authority = true, clock_ok = true, remaining_ok = true,
	}
	testing.expect(t, consume_start(&right, obs))
	testing.expect(t, right.spent)
	// A second consume of the same right always fails.
	testing.expect(t, !consume_start(&right, obs))
	// Each refusal reason independently fails on a fresh right.
	bads := [6]Start_Observation{
		obs, obs, obs, obs, obs, obs,
	}
	bads[0].cancelled = true
	bads[1].clock_ok = false
	bads[2].remaining_ok = false
	bads[3].owner_ok = false
	bads[4].has_authority = false
	bads[5].terminal = true
	for bad in bads {
		r := Right{key = key, owner_token = 5, slot_generation = 1, dispatch_revision = 11, present = true}
		testing.expect(t, !consume_start(&r, bad))
	}
	// Wrong key or revision fails.
	r := Right{key = key, owner_token = 5, slot_generation = 1, dispatch_revision = 11, present = true}
	wrong := obs
	wrong.live_key = test_key(2)
	testing.expect(t, !consume_start(&r, wrong))
	wrong = obs
	wrong.dispatch_revision = 12
	testing.expect(t, !consume_start(&r, wrong))
	// Absent right fails.
	empty: Right
	testing.expect(t, !consume_start(&empty, obs))
}

@(test)
matches_reply_fences_every_field :: proc(t: ^testing.T) {
	key := test_key()
	right := Right{key = key, owner_token = 5, slot_generation = 3, dispatch_revision = 11, present = true, spent = true}
	slot := Slot{generation = 3, owner_token = 5, right = right, reply_outstanding = true, in_use = true}
	active := [1]rs.Active{{key = key, phase = .Dispatched, reservation_revision = 10, dispatch_revision = 11}}
	env := Envelope{slot_generation = 3, owner_token = 5, key = key, dispatch_revision = 11}
	testing.expect(t, matches_reply(slot, active[:], env))
	// Wrong generation.
	e := env
	e.slot_generation = 4
	testing.expect(t, !matches_reply(slot, active[:], e))
	// Wrong owner.
	e = env
	e.owner_token = 6
	testing.expect(t, !matches_reply(slot, active[:], e))
	// Wrong key (stale attempt from a replaced reservation).
	e = env
	e.key = test_key(9)
	testing.expect(t, !matches_reply(slot, active[:], e))
	// Wrong dispatch revision.
	e = env
	e.dispatch_revision = 12
	testing.expect(t, !matches_reply(slot, active[:], e))
	// Unspent right (start never consumed) rejects.
	s2 := slot
	s2.right.spent = false
	testing.expect(t, !matches_reply(s2, active[:], env))
	// No outstanding reply rejects.
	s2 = slot
	s2.reply_outstanding = false
	testing.expect(t, !matches_reply(s2, active[:], env))
	// Reserved (not dispatched) entry rejects.
	reserved := [1]rs.Active{{key = key, phase = .Reserved, reservation_revision = 10}}
	testing.expect(t, !matches_reply(slot, reserved[:], env))
	// Terminal/absent entry rejects (empty active set invents nothing).
	testing.expect(t, !matches_reply(slot, nil, env))
}

@(test)
canonical_hash_formats :: proc(t: ^testing.T) {
	// Grant fingerprint: absent hashes only the zero byte; any field binds.
	absent := grant_fingerprint(false, {})
	absent2 := grant_fingerprint(false, fr.Grant{executable = "/ignored"})
	testing.expect(t, absent == absent2)
	g1 := fr.Grant{executable = "/bin/claude", working_dir = "/tmp", home = "/tmp", model = ""}
	g2 := g1
	g2.model = "other"
	testing.expect(t, grant_fingerprint(true, g1) != grant_fingerprint(true, g2))
	g3 := g1
	g3.home = "/elsewhere"
	testing.expect(t, grant_fingerprint(true, g1) != grant_fingerprint(true, g3))
	testing.expect(t, grant_fingerprint(true, g1) != absent)
	// Policy binds every timed field.
	boot: [16]u8
	fp := grant_fingerprint(true, g1)
	p1 := policy_digest(fp, boot, 10, 100, 1000, 0)
	testing.expect(t, p1 != policy_digest(fp, boot, 11, 100, 1000, 0))
	testing.expect(t, p1 != policy_digest(fp, boot, 10, 101, 1000, 0))
	testing.expect(t, p1 != policy_digest(fp, boot, 10, 100, 1001, 0))
	testing.expect(t, p1 != policy_digest(fp, boot, 10, 100, 1000, 1))
	boot2 := boot
	boot2[0] = 1
	testing.expect(t, p1 != policy_digest(fp, boot2, 10, 100, 1000, 0))
	// Result preimage is exactly 140 bytes and the name 66 bytes.
	key := test_key()
	ref := rs.Ref{size = 5, hash = arr32(9)}
	input := result_hash_input(key, ref)
	testing.expect(t, len(input) == 140)
	name := result_name(key, ref)
	testing.expect(t, len(name) == 66 && name[0] == 'r' && name[1] == '-')
	name2 := result_name(test_key(2), ref)
	testing.expect(t, name != name2)
	// Binding round-trips and any single-byte damage is rejected.
	testing.expect(t, len(POLICY_PREFIX) == 53)
	h := rs.Header{
		identity = {run_id = 7, definition = arr32(1), policy = p1},
		limit = 10, start_ms = 100, deadline_ms = 1000, stall_ms = 0,
	}
	binding, ok := build_binding(h, boot, fp)
	testing.expect(t, ok && len(binding) == BINDING_BYTES)
	dh, db, df, dok := decode_binding(binding[:])
	testing.expect(t, dok && dh == h && db == boot && df == fp)
	for i in 0 ..< len(binding) {
		bad := binding
		bad[i] ~= 1
		_, _, _, accepted := decode_binding(bad[:])
		testing.expect(t, !accepted)
	}
}

// Simpler capturing platform: fixed buffers, lengths tracked in fields.
Cap2 :: struct {
	out_buf: [65536]u8,
	out_n:   int,
	err_buf: [4096]u8,
	err_n:   int,
}

cap2_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	c := cast(^Cap2)ctx
	if stream == .Out {
		if c.out_n + len(data) > len(c.out_buf) {return false}
		copy(c.out_buf[c.out_n:], data)
		c.out_n += len(data)
		return true
	}
	if c.err_n + len(data) > len(c.err_buf) {return false}
	copy(c.err_buf[c.err_n:], data)
	c.err_n += len(data)
	return true
}

@(test)
report_goldens :: proc(t: ^testing.T) {
	a := context.allocator
	key := test_key()
	out: Report
	out.kind = .View_Report
	out.op = .Status
	out.verb = "status"
	v := &out.view
	v.identity = key.identity
	v.revision = 12
	v.digest = arr32(0xab)
	v.used = 1
	v.highest_attempt = 1
	v.receipts[0] = {
		ticket = key.ticket, attempt = 1, revision = 12,
		disposition = .Success, output = {size = 5, hash = arr32(7)}, failure = .None,
	}
	v.receipt_count = 1
	v.terminal = {
		identity = key.identity, revision = 12, cause = .Succeeded,
		decisive = key, used = 1, highest_attempt = 1,
		sink = {size = 5, hash = arr32(7)},
	}
	v.has_terminal = true
	cap: Cap2
	platform := Platform{ctx = &cap, write = cap2_write}
	code := render_report(&out, platform, a)
	testing.expect(t, code == 0)
	got := string(cap.out_buf[:cap.out_n])
	want := "{\"id\":\"7\",\"definition\":\"0100000000000000000000000000000000000000000000000000000000000000\",\"policy\":\"0200000000000000000000000000000000000000000000000000000000000000\",\"revision\":\"12\",\"digest\":\"ab00000000000000000000000000000000000000000000000000000000000000\",\"used\":\"1\",\"highest_attempt\":\"1\",\"active\":[],\"receipts\":[{\"key\":[\"3\",\"1\",\"0\",\"0\",\"1\"],\"revision\":\"12\",\"disposition\":\"success\",\"failure\":\"none\",\"output\":{\"size\":\"5\",\"hash\":\"0700000000000000000000000000000000000000000000000000000000000000\"}}],\"terminal\":{\"cause\":\"succeeded\",\"decisive\":[\"3\",\"1\",\"0\",\"0\",\"1\"],\"sink\":{\"size\":\"5\",\"hash\":\"0700000000000000000000000000000000000000000000000000000000000000\"},\"uncertain\":[]}}\n"
	testing.expect(t, got == want)
	if got != want {
		testing.expect(t, false)
	}
	// Non-terminal structural fallback emits a null terminal, never a
	// zeroed shell object.
	outn: Report
	outn.op = .Status
	outn.verb = "status"
	outn.summary = st.Summary{identity = key.identity, revision = 4, digest = arr32(3)}
	report_error(&outn, "corrupt_validate")
	outn.kind = .Structural_Report
	capn: Cap2
	coden := render_report(&outn, Platform{ctx = &capn, write = cap2_write}, a)
	testing.expect(t, coden == 1)
	gotn := string(capn.out_buf[:capn.out_n])
	testing.expect(t, strings.contains(gotn, "\"terminal\":null,\"verification\":\"structural\""))
	testing.expect(t, !strings.contains(gotn, "\"cause\":\"none\""))
	// Structural fallback prints only the structural fields.
	out2: Report
	out2.op = .Status
	out2.verb = "status"
	out2.summary = st.Summary{identity = key.identity, revision = 4, digest = arr32(3), terminal = v.terminal}
	report_error(&out2, "corrupt_validate")
	out2.kind = .Structural_Report
	cap2: Cap2
	code2 := render_report(&out2, Platform{ctx = &cap2, write = cap2_write}, a)
	testing.expect(t, code2 == 1)
	got2 := string(cap2.out_buf[:cap2.out_n])
	testing.expect(t, strings.contains(got2, "\"verification\":\"structural\""))
	testing.expect(t, strings.contains(got2, "\"id\":\"7\""))
	testing.expect(t, !strings.contains(got2, "\"receipts\""))
	testing.expect(t, string(cap2.err_buf[:cap2.err_n]) == "noko: workflow status: corrupt_validate\n")
	// Pending cancel shape and exit.
	out3: Report
	out3.kind = .Pending_Cancel
	out3.op = .Cancel
	cap3: Cap2
	code3 := render_report(&out3, Platform{ctx = &cap3, write = cap2_write}, a)
	testing.expect(t, code3 == 1)
	testing.expect(t, string(cap3.out_buf[:cap3.out_n]) == "{\"cancel\":\"requested\"}\n")
}

fake_now :: proc(ctx: rawptr) -> (u64, bool) { return 1000, true }
fake_boot :: proc(ctx: rawptr) -> ([16]u8, bool) { return arr16(1), true }
fake_signalled :: proc(ctx: rawptr) -> bool { return false }
fake_wait :: proc(ctx: rawptr, ms: u64) {}
fake_arm :: proc(ctx: rawptr) -> bool { return true }
fake_disarm :: proc(ctx: rawptr) {}
fake_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	return {status = .Io}
}

@(test)
typed_request_validation :: proc(t: ^testing.T) {
	good, kind := parse_request("status", {"--store", "/tmp/store-x", "--run-id", "5"})
	testing.expect(t, kind == .Ok && validate_request(good))
	cap: Cap2
	platform := Platform{ctx = &cap, write = cap2_write, snapshot = fake_snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot}
	bads: [8]Request
	bads[0] = good
	bads[0].run_id = 0
	bads[1] = good
	bads[1].verb = "run"
	bads[2] = good
	bads[2].file = "wf.json"
	bads[3] = good
	bads[3].has_grant = true
	bads[3].grant = fr.Grant{executable = "/bin/claude", working_dir = "/tmp", home = "/tmp"}
	bads[4] = good
	bads[4].op = Operation(99)
	bads[5] = good
	bads[5].op = .Run
	bads[5].verb = "run"
	bads[6] = good
	bads[6].op = .Run
	bads[6].verb = "run"
	bads[6].file = "wf.json"
	bads[6].deadline_ms = 0
	bads[7] = good
	bads[7].op = .Run
	bads[7].verb = "run"
	bads[7].file = "wf.json"
	bads[7].max_steps = 0
	bads[7].deadline_ms = fr.DEFAULT_DEADLINE_MS
	for bad in bads {
		testing.expect(t, !validate_request(bad))
		out: Report
		code := execute(bad, platform, context.allocator, &out)
		testing.expect(t, code == 2 && out.kind == .Error && report_code(&out) == "usage")
	}
	// A well-formed Run request validates (grant-free literal shape).
	runreq, rkind := parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "wf.json"})
	testing.expect(t, rkind == .Ok && validate_request(runreq))
}

@(test)
execute_status_missing_root_is_error_not_view :: proc(t: ^testing.T) {
	req, kind := parse_request("status", {"--store", "/nonexistent-runhost-root-xyz", "--run-id", "5"})
	testing.expect(t, kind == .Ok)
	cap: Cap2
	platform := Platform{
		ctx = &cap, write = cap2_write, snapshot = fake_snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
	}
	out: Report
	_ = execute(req, platform, context.allocator, &out)
	testing.expect(t, out.kind == .Error)
	testing.expect(t, report_code(&out) == "missing_acquire")
}

hex32_eq :: proc(digest: [32]u8, want: string) -> bool {
	d := digest
	buf: [64]u8
	n := hex_lower(buf[:], d[:])
	return string(buf[:n]) == want
}

// Lean/Odin differential goldens: every digest below is recomputed
// independently of this code in odin/runhost/check.py (differential
// stage) from the design preimages. If either side drifts, both fail.
@(test)
differential_golden_hashes :: proc(t: ^testing.T) {
	testing.expect(t, hex32_eq(grant_fingerprint(false, {}),
		"6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d"))
	g := fr.Grant{executable = "/bin/claude", working_dir = "/tmp", home = "/tmp", model = "m-1"}
	fp := grant_fingerprint(true, g)
	testing.expect(t, hex32_eq(fp, "ea379fb853d7fa3058891618e27cf5e8ab5ef6d4c5d2044cce83d6200c6d7f3c"))
	boot: [16]u8
	testing.expect(t, hex32_eq(policy_digest(fp, boot, 10, 100, 1000, 0),
		"236c8ac4442eeb3086ae75932c909526856f0870433ae4ef08f8d0cea9034bed"))
	ref := rs.Ref{size = 5, hash = arr32(9)}
	name := result_name(test_key(), ref)
	testing.expect(t, string(name[:]) ==
		"r-338fa33ec0ae097e7da3db366be79890671eb8ab29133fd0a3c04d32c62577db")
}

Fail_Alloc_RH :: struct {
	fail_at: int,
	count:   int,
	live:    int,
}

fail_alloc_rh :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	fa := cast(^Fail_Alloc_RH)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		fa.count += 1
		if fa.count == fa.fail_at {
			return nil, .Out_Of_Memory
		}
		fa.live += 1
	case .Free:
		if old_memory != nil {
			fa.live -= 1
		}
	case .Resize, .Resize_Non_Zeroed:
		fa.count += 1
		if fa.count == fa.fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}

// Every provisioning allocation failure inside execute is a clean
// out_of_memory error report (or, past provisioning, the ordinary
// missing-root error), with every live block released exactly once.
@(test)
allocation_failure_is_clean :: proc(t: ^testing.T) {
	req, kind := parse_request("status", {"--store", "/nonexistent-runhost-root-xyz", "--run-id", "5"})
	testing.expect(t, kind == .Ok)
	for at in 1 ..= 6 {
		fa := Fail_Alloc_RH{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
		cap: Cap2
		platform := Platform{
			ctx = &cap, write = cap2_write, snapshot = fake_snapshot,
			arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
			wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		}
		out: Report
		code := execute(req, platform, a, &out)
		testing.expect(t, code == 1 && out.kind == .Error)
		rc := report_code(&out)
		testing.expect(t, rc == "out_of_memory" || rc == "missing_acquire")
		testing.expect(t, fa.live == 0)
	}
	// Control: without injection the same operation is the plain
	// missing-root error and still balances.
	fa := Fail_Alloc_RH{}
	a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
	cap: Cap2
	platform := Platform{
		ctx = &cap, write = cap2_write, snapshot = fake_snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
	}
	out: Report
	code := execute(req, platform, a, &out)
	testing.expect(t, code == 1 && report_code(&out) == "missing_acquire")
	testing.expect(t, fa.live == 0)
}

// ---- Barrier ordering, deliver injection, and clock-loss pinning ----------

Bar_Ctx :: struct {
	cap:    Cap2,
	points: [32]Barrier_Point,
	n:      int,
}

bar_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	bp := cast(^Bar_Ctx)ctx
	return cap2_write(&bp.cap, stream, data)
}

bar_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	_ = ctx
	_ = path
	src := transmute([]u8)string(`{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`)
	buf, err := make([]u8, len(src), a)
	if err != nil {
		return {status = .Out_Of_Memory}
	}
	copy(buf, src)
	return {status = .Ok, bytes = buf, backing = buf}
}

bar_hit :: proc(ctx: rawptr, point: Barrier_Point) {
	bp := cast(^Bar_Ctx)ctx
	if bp.n < len(bp.points) {
		bp.points[bp.n] = point
		bp.n += 1
	}
}

bar_index :: proc(bp: ^Bar_Ctx, point: Barrier_Point) -> int {
	for i in 0 ..< bp.n {
		if bp.points[i] == point {
			return i
		}
	}
	return -1
}

// Only the trusted fixture parent may be a Raven build-directory link.
// Store requests themselves still reject symlinks in every component.
fixture_store :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8, suffix: string) -> string {
	parent := posix.realpath(".raven", raw_data(buf[:]))
	if parent == nil {testing.fail_now(t, "cannot resolve Raven fixture directory")}
	n := len(string(parent))
	if n + len(suffix) >= len(buf^) {testing.fail_now(t, "fixture path too long")}
	copy(buf[n:], suffix)
	buf[n + len(suffix)] = 0
	if posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create fixture store")}
	return string(buf[:n + len(suffix)])
}

@(test)
barrier_ordering_literal_run :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-barrier-XXXXXX")
	bp: Bar_Ctx
	platform := Platform{
		ctx = &bp, write = bar_write, snapshot = bar_snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		barrier = bar_hit,
	}
	req, kind := parse_request("run", {"--store", root, "--run-id", "77", "wf.json"})
	testing.expect(t, kind == .Ok)
	out: Report
	code := execute(req, platform, context.allocator, &out)
	testing.expect(t, code == 0 && out.kind == .View_Report && out.view.has_terminal &&
		out.view.terminal.cause == .Succeeded)
	ib := bar_index(&bp, .Before_Initial_Receipt)
	ic := bar_index(&bp, .After_Create)
	ir := bar_index(&bp, .After_Reserve)
	id := bar_index(&bp, .After_Dispatch)
	irc := bar_index(&bp, .After_Receipt_Commit)
	testing.expect(t, ib >= 0 && ic > ib && ir > ic && id > ir && irc > id)
	// Literal steps never stage result blobs.
	testing.expect(t, bar_index(&bp, .After_Result_Sync) < 0)
}

apply_manual :: proc(s: ^Session, cmd: rs.Command, now: u64) -> rs.Decision {
	dec := rs.prepare(s.head, s.plan, s.identity, s.head.revision, {now_ms = now}, cmd, s.scratch)
	if dec.status == .Prepared {
		old := s.head
		s.head = s.scratch
		s.scratch = old
	}
	return dec
}

@(test)
deliver_injection_is_stale_and_good_reply_reaches_append :: proc(t: ^testing.T) {
	a := context.allocator
	plan, pcode := fr.plan_compile(transmute([]u8)string(`{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`), a)
	if !testing.expect(t, pcode == .None && plan != nil) {
		return
	}
	defer fr.plan_release(&plan)
	ws_a, _ := new(rs.Workspace, a)
	ws_b, _ := new(rs.Workspace, a)
	defer free(ws_a, a)
	defer free(ws_b, a)
	id := test_key().identity
	header := rs.Header{identity = id, limit = 10, start_ms = 1000, deadline_ms = 100000}
	testing.expect(t, rs.create(ws_a, plan, header))
	out: Report
	s := Session {
		plan = plan, head = ws_a, scratch = ws_b, identity = id, out = &out,
		host_fd = -1, token = 5,
		binding = {plan = plan, identity = id},
		platform = {now_ms = fake_now, boot_uuid = fake_boot, signalled = fake_signalled},
	}
	dec := apply_manual(&s, {event = {op = .Reserve}}, 1000)
	testing.expect(t, dec.status == .Prepared)
	key := rs.active_view(s.head)[0].key
	dec = apply_manual(&s, {event = {op = .Dispatch, key = key}}, 1000)
	testing.expect(t, dec.status == .Prepared && s.head.revision == 3)
	rev_before := s.head.revision
	right := Right{key = key, owner_token = 5, slot_generation = 7, dispatch_revision = rev_before, present = true, spent = true}
	s.slots[0] = {
		in_use = true,
		env = {slot_generation = 7, owner_token = 5, key = key, dispatch_revision = rev_before},
		right = right,
	}
	// Injected stale envelopes (every key field, generation, owner
	// and revision mutated independently) change no head and reach
	// no append.
	for mutation in 0 ..< 13 {
		env := s.slots[0].env
		switch mutation {
		case 0: env.slot_generation += 1
		case 1: env.owner_token += 1
		case 2: env.owner_token = 0
		case 3: env.key.attempt += 1
		case 4: env.key.ticket.serial += 1
		case 5: env.key.ticket.step += 1
		case 6: env.key.ticket.wave += 1
		case 7: env.key.ticket.item += 1
		case 8: env.key.ticket.run_id += 1
		case 9: env.key.identity.run_id += 1
		case 10: env.key.identity.definition[0] ~= 1
		case 11: env.key.identity.policy[0] ~= 1
		case 12: env.dispatch_revision += 1
		}
		testing.expect(t, deliver(&s, env, .Success, nil) == .Stale)
		testing.expect(t, s.head.revision == rev_before)
	}
	// The genuine envelope passes fencing and reaches the append,
	// which fails only because this manual session owns no store.
	adv := deliver(&s, s.slots[0].env, .Success, nil)
	testing.expect(t, adv != .Stale)
	testing.expect(t, s.head.revision == rev_before)
}

now_fail_777 :: proc(ctx: rawptr) -> (u64, bool) { return 777, false }
now_ok_777 :: proc(ctx: rawptr) -> (u64, bool) { return 777, true }
boot_other :: proc(ctx: rawptr) -> ([16]u8, bool) { return arr16(2), true }

@(test)
clock_loss_pinning_and_failed_clock :: proc(t: ^testing.T) {
	pinned := pin_clock_sample({now_ms = 999999, cancel = true}, 4242)
	testing.expect(t, pinned.now_ms == 4242 && pinned.cancel)
	cc := Clock_Ctx{platform = {now_ms = now_fail_777}}
	testing.expect(t, session_clock_now(&cc) == 0)
	cc2 := Clock_Ctx{platform = {now_ms = now_ok_777}}
	testing.expect(t, session_clock_now(&cc2) == 777)
	// A changed boot UUID is clock loss even when both reads succeed.
	s := Session {
		boot = arr16(1), host_fd = -1, root_fd = -1,
		platform = {now_ms = fake_now, boot_uuid = boot_other, signalled = fake_signalled},
	}
	_, lost := current_sample(&s)
	testing.expect(t, lost)
	s.platform.boot_uuid = fake_boot
	_, lost2 := current_sample(&s)
	testing.expect(t, !lost2)
	// Production expiry arithmetic at the u64 extremes: no wrap, and
	// the exact expiry instant leaves no remaining time.
	_, ok_far := fr.remaining_ms(0, max(u64), 1000)
	testing.expect(t, !ok_far)
	rem_edge, ok_edge := fr.remaining_ms(max(u64) - 10, max(u64), 1000)
	testing.expect(t, ok_edge && rem_edge == 990)
	_, ok_eq := fr.remaining_ms(0, 1000, 1000)
	testing.expect(t, !ok_eq)
	// The single sampled (sample, lost) pair drives safety_only: clock
	// loss alone guarantees the safety-only terminal decision, while a
	// live unexpired head proceeds (no safety-only guarantee yet).
	plan1, pcode1 := fr.plan_compile(transmute([]u8)string(`{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`), context.allocator)
	testing.expect(t, pcode1 == .None && plan1 != nil)
	if plan1 != nil {
		defer fr.plan_release(&plan1)
		ws1, _ := new(rs.Workspace, context.allocator)
		defer free(ws1, context.allocator)
		hdr1 := rs.Header{identity = test_key().identity, limit = 10, start_ms = 1000, deadline_ms = 100000}
		testing.expect(t, rs.create(ws1, plan1, hdr1))
		s.head = ws1
		testing.expect(t, safety_only(&s, {now_ms = 1000}, true))
		testing.expect(t, !safety_only(&s, {now_ms = 1000}, false))
		// An expired sample also guarantees a terminal decision.
		testing.expect(t, safety_only(&s, {now_ms = 101000}, false))
	}
}

@(test)
deliver_duplicate_after_settlement_and_slot_reuse :: proc(t: ^testing.T) {
	a := context.allocator
	plan, pcode := fr.plan_compile(transmute([]u8)string(`{"format":"noko-local-v1","id":"t","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`), a)
	testing.expect(t, pcode == .None && plan != nil)
	if plan == nil {
		return
	}
	defer fr.plan_release(&plan)
	ws_a, _ := new(rs.Workspace, a)
	ws_b, _ := new(rs.Workspace, a)
	defer free(ws_a, a)
	defer free(ws_b, a)
	id := test_key().identity
	header := rs.Header{identity = id, limit = 10, start_ms = 1000, deadline_ms = 100000}
	testing.expect(t, rs.create(ws_a, plan, header))
	out: Report
	s := Session {
		plan = plan, head = ws_a, scratch = ws_b, identity = id, out = &out,
		host_fd = -1, token = 5,
		binding = {plan = plan, identity = id},
		platform = {now_ms = fake_now, boot_uuid = fake_boot, signalled = fake_signalled},
	}
	dec := apply_manual(&s, {event = {op = .Reserve}}, 1000)
	testing.expect(t, dec.status == .Prepared)
	seed_key := rs.active_view(s.head)[0].key
	dec = apply_manual(&s, {event = {op = .Dispatch, key = seed_key}}, 1000)
	testing.expect(t, dec.status == .Prepared)
	dec = apply_manual(&s, {event = {op = .Complete, key = seed_key, outcome = .Success}}, 1000)
	testing.expect(t, dec.status == .Prepared)
	dec = apply_manual(&s, {event = {op = .Reserve}}, 1000)
	testing.expect(t, dec.status == .Prepared)
	dec = apply_manual(&s, {event = {op = .Reserve}}, 1000)
	testing.expect(t, dec.status == .Prepared)
	k0, k1: rs.Key
	for e in rs.active_view(s.head) {
		if e.key.ticket.item == 0 { k0 = e.key }
		if e.key.ticket.item == 1 { k1 = e.key }
	}
	dec = apply_manual(&s, {event = {op = .Dispatch, key = k0}}, 1000)
	testing.expect(t, dec.status == .Prepared)
	rev0 := s.head.revision
	right0 := Right{key = k0, owner_token = 5, slot_generation = 7, dispatch_revision = rev0, present = true, spent = true}
	env0 := Envelope{slot_generation = 7, owner_token = 5, key = k0, dispatch_revision = rev0}
	s.slots[0] = {in_use = true, env = env0, right = right0}
	// Settle item 0 in the head; a duplicate of its reply afterwards
	// is stale and changes nothing.
	dec = apply_manual(&s, {event = {op = .Complete, key = k0, outcome = .Success}}, 1000)
	testing.expect(t, dec.status == .Prepared)
	rev_settled := s.head.revision
	testing.expect(t, deliver(&s, env0, .Success, nil) == .Stale)
	testing.expect(t, s.head.revision == rev_settled)
	// Reuse slot 0 for item 1 under a new generation: the old envelope
	// (even re-labelled with the new generation) stays stale.
	dec = apply_manual(&s, {event = {op = .Dispatch, key = k1}}, 1000)
	testing.expect(t, dec.status == .Prepared)
	rev1 := s.head.revision
	right1 := Right{key = k1, owner_token = 5, slot_generation = 8, dispatch_revision = rev1, present = true, spent = true}
	s.slots[0] = {
		in_use = true,
		env = {slot_generation = 8, owner_token = 5, key = k1, dispatch_revision = rev1},
		right = right1,
	}
	old_at_new_gen := env0
	old_at_new_gen.slot_generation = 8
	testing.expect(t, deliver(&s, old_at_new_gen, .Success, nil) == .Stale)
	testing.expect(t, deliver(&s, env0, .Success, nil) == .Stale)
	testing.expect(t, s.head.revision == rev1)
}

@(test)
handle_unknown_formatting :: proc(t: ^testing.T) {
	a := context.allocator
	out: Report
	out.verb = "run"
	out.op = .Run
	s := Session{out = &out, identity = test_key().identity, root_fd = -1, host_fd = -1}
	prev: st.Stamp
	prev.revision = 4
	prev.digest = arr32(0xaa)
	res: st.Commit_Result
	res.status.reason = .Unknown_Commit
	res.revision = 5
	res.digest = arr32(0xbb)
	handle_unknown(&s, prev, res)
	testing.expect(t, out.has_unknown && out.unknown_id == 7)
	testing.expect(t, out.unknown_has_prev && out.unknown_prev_rev == 4 && out.unknown_prop_rev == 5)
	testing.expect(t, report_code(&out) == "unknown_commit")
	cap: Cap2
	code := render_report(&out, Platform{ctx = &cap, write = cap2_write}, a)
	testing.expect(t, code == 1)
	line := string(cap.err_buf[:cap.err_n])
	testing.expect(t, strings.contains(line, "noko: workflow run: unknown_commit"))
	testing.expect(t, strings.contains(line, "id=7"))
	testing.expect(t, strings.contains(line, "previous=4:aa"))
	testing.expect(t, strings.contains(line, "proposed=5:bb"))
	// Create-side unknown commit: no predecessor coordinates.
	out2: Report
	out2.verb = "run"
	out2.op = .Run
	s2 := Session{out = &out2, identity = test_key().identity, root_fd = -1, host_fd = -1}
	handle_unknown(&s2, st.Stamp{}, res)
	testing.expect(t, !out2.unknown_has_prev)
	cap2: Cap2
	_ = render_report(&out2, Platform{ctx = &cap2, write = cap2_write}, a)
	line2 := string(cap2.err_buf[:cap2.err_n])
	testing.expect(t, strings.contains(line2, "previous=none"))
	testing.expect(t, strings.contains(line2, "proposed=5:bb"))
}

@(test)
effect_pool_begin_started_false :: proc(t: ^testing.T) {
	a := context.allocator
	pool, perr := new(fr.Effect_Pool, a)
	testing.expect(t, perr == nil && pool != nil)
	if pool == nil {
		return
	}
	defer {
		fr.effect_pool_destroy(pool)
		free(pool, a)
	}
	testing.expect(t, fr.effect_pool_create(pool, a, 7, 1000, 60000))
	eff := fr.Effect{
		ticket = {run_id = 7, serial = 1},
		kind = .Agent, step_id = "a", node_id = "ag", input = "ask",
	}
	// No grant for an agent effect: definite no-start.
	job, started := fr.effect_pool_begin(pool, eff, nil)
	testing.expect(t, !started && job == nil)
	// Pool exhaustion is also a definite no-start (coordinator maps
	// this to Complete/Internal, never a retry).
	g := fr.Grant{executable = "/bin/false", working_dir = "/tmp", home = "/tmp"}
	j1, s1 := fr.effect_pool_begin(pool, eff, &g)
	eff2 := eff
	eff2.ticket.serial = 2
	eff2.ticket.item = 1
	j2, s2 := fr.effect_pool_begin(pool, eff2, &g)
	testing.expect(t, s1 && j1 != nil && s2 && j2 != nil)
	eff3 := eff
	eff3.ticket.serial = 3
	j3, s3 := fr.effect_pool_begin(pool, eff3, &g)
	testing.expect(t, !s3 && j3 == nil)
	fr.effect_pool_request_stop(pool)
	fr.effect_pool_drain(pool)
}

// In-flight allocation failures past provisioning: the run path
// (snapshot copy, plan compile, pool creation) and the reopen path
// (inspect buffer, source buffer, plan compile, rebuild workspaces)
// must all fail cleanly with every block released exactly once.
@(test)
allocation_failure_run_and_reopen_paths :: proc(t: ^testing.T) {
	// Run path against a missing root: allocations before the walk
	// include the snapshot copy and the compiled plan.
	req, kind := parse_request("run", {"--store", "/nonexistent-runhost-root-xyz", "--run-id", "9", "wf.json"})
	testing.expect(t, kind == .Ok)
	for at in 1 ..= 40 {
		fa := Fail_Alloc_RH{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
		bp: Bar_Ctx
		platform := Platform{
			ctx = &bp, write = bar_write, snapshot = bar_snapshot,
			arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
			wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		}
		out: Report
		code := execute(req, platform, a, &out)
		testing.expect(t, code == 1 && out.kind == .Error)
		testing.expect(t, fa.live == 0)
	}
	// Reopen path against a real completed run in a temp store.
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-alloc-XXXXXX")
	bp: Bar_Ctx
	platform := Platform{
		ctx = &bp, write = bar_write, snapshot = bar_snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
	}
	runreq, rkind := parse_request("run", {"--store", root, "--run-id", "78", "wf.json"})
	testing.expect(t, rkind == .Ok)
	out: Report
	code := execute(runreq, platform, context.allocator, &out)
	testing.expect(t, code == 0 && out.kind == .View_Report)
	sreq, skind := parse_request("status", {"--store", root, "--run-id", "78"})
	testing.expect(t, skind == .Ok)
	for at in 1 ..= 40 {
		fa := Fail_Alloc_RH{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
		bp2: Bar_Ctx
		p2 := Platform{
			ctx = &bp2, write = bar_write, snapshot = bar_snapshot,
			arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
			wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		}
		out2: Report
		code2 := execute(sreq, p2, a, &out2)
		testing.expect(t, fa.live == 0)
		testing.expect(t, code2 == 0 ||
			out2.kind == .Error || out2.kind == .Structural_Report)
	}
}

Receipt_Failure_Ctx :: struct {
 bar: Bar_Ctx,
 root: string,
 obstructed: bool,
 refused: bool, // the obstruction's path did not fit; nothing was made
 mkdir: proc(path: cstring) -> bool, // nil is posix.mkdir
}

// The receipt's name under root, NUL terminated. false when it does not fit.
receipt_obstruction_path :: proc(path: ^[posix.PATH_MAX + 1]u8, root: string) -> bool {
 LEAF :: "/h-000000000000004d/receipt"
 if len(root) > len(path) - len(LEAF) - 1 {return false}
 n := copy(path[:], root)
 n += copy(path[n:], LEAF)
 path[n] = 0
 return true
}

receipt_failure_barrier :: proc(ctx: rawptr, point: Barrier_Point) {
 c := cast(^Receipt_Failure_Ctx)ctx
 bar_hit(&c.bar, point)
 if point == .Before_Initial_Receipt {
  path: [posix.PATH_MAX + 1]u8
  if !receipt_obstruction_path(&path, c.root) {
   c.refused = true
   return
  }
  name := cstring(raw_data(path[:]))
  c.obstructed = c.mkdir(name) if c.mkdir != nil else posix.mkdir(name, transmute(posix.mode_t)u16(0o700)) == .OK
 }
}

// The fixture's verdict on its interrupted run. A refused path obstructed
// nothing, so no receipt is removed and the fixture must not be used; the
// caller reports the refusal.
receipt_obstruction_result :: proc(c: ^Receipt_Failure_Ctx, receipt: cstring, remove: proc(path: cstring) -> bool) -> (ok, refused: bool) {
 if c.refused {return false, true}
 return c.obstructed && remove(receipt), false
}

@(private = "file")
counted_mkdirs, counted_removes: int

@(private = "file")
counted_remove :: proc(path: cstring) -> bool {
 counted_removes += 1
 return true
}

@(private = "file")
counted_mkdir :: proc(path: cstring) -> bool {
 counted_mkdirs += 1
 return true
}

// 997 bytes of root and the 27 of the receipt leave one for the terminator.
@(test)
a_receipt_obstruction_fits_its_buffer_or_is_refused :: proc(t: ^testing.T) {
 long: [998]u8
 for &b in long {b = 'r'}
 path: [posix.PATH_MAX + 1]u8
 testing.expect_value(t, len(path), 1025)
 testing.expect(t, receipt_obstruction_path(&path, string(long[:997])))
 testing.expect(t, path[1023] == 't' && path[1024] == 0)
 testing.expect(t, !receipt_obstruction_path(&path, string(long[:998])))

 counted_mkdirs, counted_removes = 0, 0
 c := Receipt_Failure_Ctx{root = string(long[:998]), mkdir = counted_mkdir}
 receipt_failure_barrier(&c, .Before_Initial_Receipt)
 testing.expect(t, c.refused && !c.obstructed && counted_mkdirs == 0)
 // The fixture's own decision: it fails, and removes nothing. Its callers
 // cancel only a fixture that succeeded.
 done, refused := receipt_obstruction_result(&c, "unused", counted_remove)
 testing.expect(t, !done && refused && counted_removes == 0)
 c = {root = string(long[:997]), mkdir = counted_mkdir}
 receipt_failure_barrier(&c, .Before_Initial_Receipt)
 testing.expect(t, !c.refused && c.obstructed && counted_mkdirs == 1)
 done, refused = receipt_obstruction_result(&c, "unused", counted_remove)
 testing.expect(t, done && !refused && counted_removes == 1)
}

@(test)
initial_receipt_failure_preserves_committed_state :: proc(t: ^testing.T) {
 tmpl: [posix.PATH_MAX + 1]u8
 root := fixture_store(t, &tmpl, "/rh-receipt-failure-XXXXXX")
 c := Receipt_Failure_Ctx{root = root}
 platform := Platform{ctx = &c, write = bar_write, snapshot = bar_snapshot,
  arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
  wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
  barrier = receipt_failure_barrier}
 req, kind := parse_request("run", {"--store", root, "--run-id", "77", "wf.json"})
 testing.expect(t, kind == .Ok)
 fa: Fail_Alloc_RH
 a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
 out: Report
 code := execute(req, platform, a, &out)
 testing.expect(t, !c.refused, "obstruction path did not fit")
 testing.expect(t, c.obstructed && code == 1 && fa.live == 0)
 testing.expect(t, out.kind == .Error && report_code(&out) == "io_acknowledge")
 testing.expect(t, render_report(&out, platform, a) == 1 && fa.live == 0)
 testing.expect(t, c.bar.cap.out_n == 0 && string(c.bar.cap.err_buf[:c.bar.cap.err_n]) == "noko: workflow run: io_acknowledge\n")
 status, skind := parse_request("status", {"--store", root, "--run-id", "77"})
 testing.expect(t, skind == .Ok)
 view: Report
 testing.expect(t, execute(status, platform, a, &view) == 0 && fa.live == 0)
 testing.expect(t, view.kind == .View_Report && view.view.revision == 1 && view.view.used == 0 && view.view.active_count == 0 && view.view.receipt_count == 0)
 root_fd, _, _, open_reason := walk_root(root)
 if testing.expect(t, open_reason == .None) {
  defer close_fd(root_fd)
  host, host_reason := open_named_dir(root_fd, "h-000000000000004d")
  if testing.expect(t, host_reason == .None) {
   defer close_fd(host)
   name: [18]u8
   copy(name[:2], "t-")
   digits := "0123456789abcdef"
   v := u64(posix.getpid()) << 32
   for i in 0 ..< 16 {name[17-i] = digits[int(v & 15)]; v >>= 4}
   exists, uncertain := entry_exists(host, string(name[:]))
   testing.expect(t, !exists && !uncertain)
  }
 }
 _, reason := session_read(root, 77)
 testing.expect(t, reason != .None)
}

// One invocation's inputs: a private source file in its own store directory.
@(private = "file")
Invocation :: struct {
	intent: Launch_Intent,
	gate:   lg.Gate,
	alive:  bool,
	path:   [posix.PATH_MAX + 16]u8,
	facts:  Standalone_Facts,
	asked:  int,
	root_n: int, // the fixture directory in path, 0 when there is none
	walks:  int,
}

@(private = "file")
invocation_live :: proc(ctx: rawptr) -> bool {return (^Invocation)(ctx).alive}

@(private = "file")
invocation_admit :: proc(ctx: rawptr, facts: Standalone_Facts) -> bool {
	v := (^Invocation)(ctx)
	v.facts = facts
	v.asked += 1
	return facts.bytes_unchanged && facts.root_unchanged && v.alive
}

// The source write and its close. A test refuses either one.
@(private = "file")
Setup_Io :: struct {
	write: proc(fd: posix.FD, text: string) -> int,
	close: proc(fd: posix.FD) -> bool,
}

@(private = "file")
setup_write :: proc(fd: posix.FD, text: string) -> int {return int(posix.write(fd, raw_data(text), len(text)))}

@(private = "file")
setup_close :: proc(fd: posix.FD) -> bool {return posix.close(fd) == .OK}

// Both results of the source file are checked, with the descriptor already
// released, before the root is walked. Nothing is admitted on a refusal.
// lifetime: v.intent borrows `root` (the test's buffer) and v.path.
@(private = "file")
invocation_set :: proc(v: ^Invocation, root, text: string, io := Setup_Io{setup_write, setup_close}) -> bool {
	n := copy(v.path[:], root)
	n += copy(v.path[n:], "/wf.json")
	path := string(v.path[:n])
	// The directory is the fixture's from here, admitted or not.
	v.root_n = len(root)
	fd := posix.open(cstring(&v.path[0]), {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	if fd < 0 {return false}
	wrote := io.write(fd, text)
	closed := io.close(fd)
	if wrote != len(text) || !closed {return false}
	v.walks += 1
	root_fd, device, inode, reason := walk_root(root)
	if reason != .None {return false}
	close_fd(root_fd)
	fdev, finode, _, fsize, _, _, found := launch_file_meta(path)
	commit, committed := launch_grant_commit({})
	if !found || !committed {return false}
	v.intent = {
		req = {root = root, file = path, run_id = 1}, device = device, inode = inode,
		file_device = fdev, file_inode = finode, file_size = fsize,
		digest = sha256(transmute([]u8)text), grant_fp = commit,
	}
	v.alive = true
	lg.lg_init(&v.gate)
	return lg.lg_prepare(&v.gate, true) && lg.lg_publish(&v.gate, true) &&
		lg.lg_begin(&v.gate) && lg.lg_identify(&v.gate, true) && lg.lg_admit(&v.gate, true)
}

@(private = "file")
invocation_open :: proc(t: ^testing.T, v: ^Invocation, buf: ^[posix.PATH_MAX + 1]u8, suffix, text: string) -> bool {
	root := fixture_store(t, buf, suffix)
	return testing.expect(t, invocation_set(v, root, text), "invocation setup")
}

@(private = "file")
invocation_remove :: proc(v: ^Invocation) {
	if v.root_n == 0 {return}
	posix.unlink(cstring(&v.path[0]))
	v.path[v.root_n] = 0
	posix.rmdir(cstring(&v.path[0]))
}

@(private = "file")
refused_short_write :: proc(fd: posix.FD, text: string) -> int {return int(posix.write(fd, raw_data(text), len(text) - 1))}

// Closes all the same, so the refusal leaks no descriptor.
@(private = "file")
refused_close :: proc(fd: posix.FD) -> bool {
	posix.close(fd)
	return false
}

// The closes a setup made: every opened source is closed exactly once.
@(private = "file")
setup_closes: int

@(private = "file")
counted_close :: proc(fd: posix.FD) -> bool {
	setup_closes += 1
	return setup_close(fd)
}

@(private = "file")
counted_refused_close :: proc(fd: posix.FD) -> bool {
	setup_closes += 1
	return refused_close(fd)
}

@(test)
a_refused_invocation_setup_walks_no_root :: proc(t: ^testing.T) {
	Row :: struct {io: Setup_Io, ok: bool, walks: int}
	for row, index in ([?]Row{
		{{refused_short_write, counted_close}, false, 0},
		{{setup_write, counted_refused_close}, false, 0},
		{{setup_write, counted_close}, true, 1},
	}) {
		buf: [posix.PATH_MAX + 1]u8
		v: Invocation
		defer invocation_remove(&v)
		root := fixture_store(t, &buf, "/rh-setup-XXXXXX")
		setup_closes = 0
		ok := invocation_set(&v, root, "text", row.io)
		testing.expectf(t, ok == row.ok && v.walks == row.walks, "row %d: %v after %d walks", index, ok, v.walks)
		testing.expectf(t, setup_closes == 1, "row %d: %d closes", index, setup_closes)
		if !row.ok {
			testing.expectf(t, v.gate == (lg.Gate{}) && v.intent.req.file == "" && !v.alive, "row %d: something was admitted", index)
		}
	}
}

@(private = "file")
reads :: proc(t: ^testing.T, p: Platform, path: string, want: string) {
	snap := p.snapshot(p.ctx, path, context.allocator)
	testing.expectf(t, snap.status == .Ok && string(snap.bytes) == want, "snapshot %s: %v", path, snap.status)
	launch_snapshot_free(snap, context.allocator)
}

// Callbacks of two invocations in any order, as a nested call produces them.
// Nothing installs a signal handler.
@(test)
two_launch_contexts_never_share_state :: proc(t: ^testing.T) {
	OUTER :: "outer source"
	INNER :: "inner source!"
	a_buf, b_buf: [posix.PATH_MAX + 1]u8
	a, b: Invocation
	defer invocation_remove(&a)
	defer invocation_remove(&b)
	if !invocation_open(t, &a, &a_buf, "/rh-launch-a-XXXXXX", OUTER) {return}
	if !invocation_open(t, &b, &b_buf, "/rh-launch-b-XXXXXX", INNER) {return}
	outer_run := Launch_Run{intent = &a.intent, gate = &a.gate, live = invocation_live, live_ctx = &a, a = context.allocator}
	outer := launch_platform(&outer_run)
	reads(t, outer, a.intent.req.file, OUTER)
	{
		inner_run := Launch_Run{intent = &b.intent, gate = &b.gate, live = invocation_live, live_ctx = &b, a = context.allocator}
		inner := launch_platform(&inner_run)
		reads(t, inner, b.intent.req.file, INNER)
		// Each context reads only its own source.
		crossed := inner.snapshot(inner.ctx, a.intent.req.file, context.allocator)
		testing.expect_value(t, crossed.status, fr.Snapshot_Status.Io)
		b.alive = false
		testing.expect(t, inner.signalled(inner.ctx))
		testing.expect(t, !inner.before_create(inner.ctx, b.intent.device, b.intent.inode))
		inner.after_create(inner.ctx)
		testing.expect(t, b.gate.starts == 0 && !b.gate.ever_committed)
	}
	// The inner failure and return left the outer invocation as it was.
	reads(t, outer, a.intent.req.file, OUTER)
	testing.expect(t, !outer.signalled(outer.ctx))
	testing.expect(t, outer.before_create(outer.ctx, a.intent.device, a.intent.inode))
	outer.after_create(outer.ctx)
	testing.expect(t, a.gate.ever_committed && a.gate.starts == 1 && b.gate.starts == 0)
}

@(test)
two_standalone_contexts_never_share_state :: proc(t: ^testing.T) {
	a_buf, b_buf: [posix.PATH_MAX + 1]u8
	a, b: Invocation
	defer invocation_remove(&a)
	defer invocation_remove(&b)
	if !invocation_open(t, &a, &a_buf, "/rh-alone-a-XXXXXX", "first") {return}
	if !invocation_open(t, &b, &b_buf, "/rh-alone-b-XXXXXX", "second") {return}
	a_own := Standalone_Run{admit = invocation_admit, ctx = &a}
	b_own := Standalone_Run{admit = invocation_admit, ctx = &b}
	a_run := Launch_Run{intent = &a.intent, a = context.allocator, standalone = &a_own}
	b_run := Launch_Run{intent = &b.intent, a = context.allocator, standalone = &b_own}
	outer := standalone_platform(&a_run)
	inner := standalone_platform(&b_run)
	b.alive = false
	testing.expect(t, !inner.before_create(inner.ctx, b.intent.device, b.intent.inode))
	testing.expect(t, a.asked == 0 && b.asked == 1 && b.facts.bytes_unchanged && !b_own.started)
	testing.expect(t, outer.before_create(outer.ctx, a.intent.device, a.intent.inode))
	outer.after_create(outer.ctx)
	testing.expect(t, a.asked == 1 && a.facts.bytes_unchanged && a.facts.root_unchanged && a_own.started && !b_own.started)
	// The other store's identity is not this one's.
	testing.expect(t, !outer.before_create(outer.ctx, b.intent.device, b.intent.inode))
	testing.expect(t, !a.facts.root_unchanged && b.asked == 1)
}
