#+test
package runhost

// Admission, pin and binding of the durable window mode. Pure. No store, no
// process and no network. Allocation sweeps use a failing allocator.

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"

@(private = "file")
WIN_A :: `{"format":"noko-plan-1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},`
@(private = "file")
WIN_B :: `,{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"w"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":[`
@(private = "file")
PASS_W :: `{"id":"w","kind":"pass"}`
@(private = "file")
AGENT_W :: `{"id":"w","kind":"agent"}`
@(private = "file")
REVIEWER_W :: `{"id":"w","kind":"agent","role":"reviewer"}`
@(private = "file")
LEGACY_FANOUT :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
@(private = "file")
BOOT :: [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}

@(private = "file")
win_doc :: proc(worker, items: string, c: int) -> string {
	cc := "1" if c == 1 else "2"
	s, _ := strings.concatenate([]string{WIN_A, worker, WIN_B, items, `],"concurrency":`, cc, `,"window":true}}}]}`})
	return s
}

// A plan that declares its own issue cap, far below the default budget.
@(private = "file")
WIN_CAP :: 9
@(private = "file")
WIN_CAPPED_A :: `{"format":"noko-plan-1","id":"demo","entryStepId":"start","maxIssues":9,"nodes":[{"id":"seed","kind":"literal","text":"go"},`

@(private = "file")
win_doc_capped :: proc(worker, items: string, c: int) -> string {
	cc := "1" if c == 1 else "2"
	s, _ := strings.concatenate([]string{WIN_CAPPED_A, worker, WIN_B, items, `],"concurrency":`, cc, `,"window":true}}}]}`})
	return s
}

@(private = "file")
many :: proc(n: int) -> string {
	b := strings.builder_make()
	for i in 0 ..< n {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, `"x"`)
	}
	return strings.to_string(b)
}

@(private = "file")
cloned :: proc(s: string) -> string {
	c, _ := strings.clone(s)
	return c
}

@(private = "file")
test_grant :: proc() -> fr.Grant {
	args := [?]string{"--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home", "f"}
	dec, _ := fr.decide(args[:])
	return dec.grant
}

@(private = "file")
win_request :: proc(op: Operation, grant: bool) -> Request {
	req := Request {
		op = op, verb = operation_name(op), root = "/tmp/s", run_id = 7,
		max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS, durable_window = true,
	}
	if op == .Run {
		req.file = "/tmp/f.json"
	}
	if grant {
		req.has_grant = true
		req.grant = test_grant()
	}
	return req
}

@(private = "file")
Fail_Alloc :: struct {
	count, fail_at, live: int,
}

@(private = "file")
fail_alloc_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location,
) -> (
	[]byte, mem.Allocator_Error,
) {
	fa := (^Fail_Alloc)(data)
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
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
window_flag_is_consumed_once_after_the_run_id :: proc(t: ^testing.T) {
	plain := [?]string{"--store", "/tmp/s", "--run-id", "7", "--durable-window", "/tmp/f.json"}
	req, kind, taken := parse_window_flag("run", plain[:])
	testing.expect(t, taken && kind == .Ok && req.durable_window && req.op == .Run)
	testing.expect(t, req.file == "/tmp/f.json" && req.run_id == 7 && req.root == "/tmp/s" && !req.has_grant)
	testing.expect_value(t, req.max_steps, u32(fr.MAX_BUDGET))

	full := [?]string{
		"--store", "/tmp/s", "--run-id", "7", "--durable-window", "--max-steps", "3", "--deadline-ms", "5000",
		"--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home", "/tmp/f.json",
	}
	req, kind, taken = parse_window_flag("run", full[:])
	testing.expect(t, taken && kind == .Ok && req.durable_window && req.has_grant)
	testing.expect(t, req.max_steps == 3 && req.deadline_ms == 5000)

	resume := [?]string{"--store", "/tmp/s", "--run-id", "7", "--durable-window"}
	req, kind, taken = parse_window_flag("resume", resume[:])
	testing.expect(t, taken && kind == .Ok && req.durable_window && req.op == .Resume && !req.has_grant && req.file == "")

	granted := [?]string{
		"--store", "/tmp/s", "--run-id", "7", "--durable-window",
		"--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home",
	}
	req, kind, taken = parse_window_flag("resume", granted[:])
	testing.expect(t, taken && kind == .Ok && req.has_grant && req.durable_window)
}

@(test)
window_flag_refusals_are_usage :: proc(t: ^testing.T) {
	bad := [?][]string {
		{"--store", "/tmp/s", "--run-id", "7", "--durable-window", "--durable-window", "/tmp/f.json"},
		{"--store", "/tmp/s", "--run-id", "7", "/tmp/f.json", "--durable-window"},
		{"--durable-window", "--store", "/tmp/s", "--run-id", "7", "/tmp/f.json"},
		{"--store", "/tmp/s", "--durable-window", "--run-id", "7", "/tmp/f.json"},
		{"--store", "/tmp/s", "--run-id", "7", "--durable-window"}, // run without a file
		{"--store", "/tmp/s", "--run-id", "7", "--durable-window", "--help"},
		{"--store", "/tmp/s", "--run-id", "07", "--durable-window", "/tmp/f.json"},
		{"--store", "rel", "--run-id", "7", "--durable-window", "/tmp/f.json"},
		{"--store", "/tmp/s", "--run-id", "7", "--durable-window", "--allow-model", "m", "/tmp/f.json"},
		{"--store", "/tmp/s", "--run-id", "7", "--durable-window", "--profile", "claude", "/a", "/b", "/tmp/f.json"},
		{"--store", "/tmp/s", "--run-id", "7", "--durable-window", "--default-profile", "claude", "/tmp/f.json"},
	}
	for tail in bad {
		_, kind, taken := parse_window_flag("run", tail)
		testing.expect(t, taken && kind == .Usage, "run form")
	}
	resume_bad := [?][]string {
		{"--store", "/tmp/s", "--run-id", "7", "--durable-window", "/tmp/f.json"},
		{"--store", "/tmp/s", "--run-id", "7", "--durable-window", "--max-steps", "3"},
		{"--store", "/tmp/s", "--run-id", "7", "--durable-window", "--deadline-ms", "3"},
		{"--store", "/tmp/s", "--run-id", "7", "--durable-window", "--help"},
		{"--store", "/tmp/s", "--run-id", "7", "/tmp/f.json", "--durable-window"},
	}
	for tail in resume_bad {
		_, kind, taken := parse_window_flag("resume", tail)
		testing.expect(t, taken && kind == .Usage, "resume form")
	}
	// Only run and resume take the flag.
	other := [?]string{"--store", "/tmp/s", "--run-id", "7", "--durable-window"}
	for verb in ([?]string{"status", "cancel", "continue", "model", "unknown"}) {
		_, kind, taken := parse_window_flag(verb, other[:])
		testing.expect(t, taken && kind == .Usage, verb)
	}
}

// The real entry admits the flag in every build.
@(test)
window_parse_request_admits_the_flag :: proc(t: ^testing.T) {
	good := [?]string{"--store", "/tmp/s", "--run-id", "7", "--durable-window", "/tmp/f.json"}
	resume := [?]string{"--store", "/tmp/s", "--run-id", "7", "--durable-window"}
	req, pkind := parse_request("run", good[:])
	rreq, rkind := parse_request("resume", resume[:])
	flagged := [?]string{"--store", "/tmp/s", "--run-id", "7", "--durable-window"}
	_, skind := parse_request("status", flagged[:])
	testing.expect_value(t, skind, Parse_Kind.Usage)
	testing.expect(t, pkind == .Ok && req.durable_window && req.op == .Run)
	testing.expect(t, rkind == .Ok && rreq.durable_window && rreq.op == .Resume)
}

@(test)
legacy_tails_do_not_see_the_window_hook :: proc(t: ^testing.T) {
	legacy := [?]string{"--store", "/tmp/s", "--run-id", "7", "/tmp/f.json"}
	_, _, taken := parse_window_flag("run", legacy[:])
	testing.expect(t, !taken)
	req, kind := parse_request("run", legacy[:])
	testing.expect(t, kind == .Ok && !req.durable_window && req.file == "/tmp/f.json")
	status := [?]string{"--store", "/tmp/s", "--run-id", "7"}
	req, kind = parse_request("status", status[:])
	testing.expect(t, kind == .Ok && !req.durable_window)
	req, kind = parse_request("cancel", status[:])
	testing.expect(t, kind == .Ok && !req.durable_window)
	// Status by ID with the flag stays a usage error.
	flagged := [?]string{"--store", "/tmp/s", "--run-id", "7", "--durable-window"}
	_, kind = parse_request("status", flagged[:])
	testing.expect_value(t, kind, Parse_Kind.Usage)
	_, kind = parse_request("cancel", flagged[:])
	testing.expect_value(t, kind, Parse_Kind.Usage)
}

@(test)
typed_window_requests_follow_the_same_rules :: proc(t: ^testing.T) {
	run, resume := win_request(.Run, false), win_request(.Resume, false)
	testing.expect(t, window_request_valid(run) && window_request_valid(resume))
	for op in ([?]Operation{.Status, .Cancel, .Continue, .Model_Inspect, .Model_Set}) {
		testing.expect(t, !window_request_valid(win_request(op, false)), "other verbs")
	}
	profile := run
	profile.profile_mode = true
	testing.expect(t, !window_request_valid(profile))
	allow := win_request(.Run, true)
	allow.allow_model = "other"
	testing.expect(t, !window_request_valid(allow))
	// A request without the mode is never touched.
	plain := win_request(.Run, false)
	plain.durable_window = false
	testing.expect(t, window_request_valid(plain))
	// The typed form admits the explicit mode before any allocation.
	run.verb, resume.verb = "run", "resume"
	run.root, resume.root = "/tmp/s", "/tmp/s"
	testing.expect(t, validate_request(run))
	testing.expect(t, validate_request(resume))
	plain.verb = "run"
	testing.expect(t, validate_request(plain))
}

@(test)
mode_agreement_covers_both_directions :: proc(t: ^testing.T) {
	status, cancel := win_request(.Status, false), win_request(.Cancel, false)
	status.durable_window, cancel.durable_window = false, false
	for mode in ([?]Binding_Mode{.Legacy, .Window}) {
		testing.expect(t, window_mode_agrees(status, mode) && window_mode_agrees(cancel, mode))
	}
	status.durable_window = true
	testing.expect(t, !window_mode_agrees(status, .Window) && !window_mode_agrees(status, .Legacy))
	flagged, unflagged := win_request(.Resume, false), win_request(.Resume, false)
	unflagged.durable_window = false
	testing.expect(t, window_mode_agrees(flagged, .Window) && !window_mode_agrees(flagged, .Legacy))
	testing.expect(t, window_mode_agrees(unflagged, .Legacy) && !window_mode_agrees(unflagged, .Window))
	cont := win_request(.Continue, false)
	cont.durable_window = false
	testing.expect(t, window_mode_agrees(cont, .Legacy) && !window_mode_agrees(cont, .Window))
	testing.expect(t, !window_mode_agrees(win_request(.Run, false), .Window))
}

@(private = "file")
test_header :: proc() -> rs.Header {
	return {
		identity = {run_id = 7, definition = {0 = 1, 1 = 2, 2 = 3}, policy = {0 = 4, 1 = 5, 2 = 6}},
		limit = 5,
		start_ms = 10,
		deadline_ms = 1000,
	}
}

@(test)
window_binding_has_its_own_version_and_integrity :: proc(t: ^testing.T) {
	grant_fp := grant_fingerprint(true, test_grant())
	b4, ok := build_window_binding(test_header(), BOOT, grant_fp)
	testing.expect(t, ok && binding_is_window(b4[:]))
	testing.expect_value(t, string(b4[:8]), "NOKOWIN1")
	h, boot, got, dok := decode_window_binding(b4[:])
	testing.expect(t, dok && h == test_header() && boot == BOOT && got == grant_fp)
	_, _, _, legacy_ok := decode_binding(b4[:])
	testing.expect(t, !legacy_ok, "the legacy reader never accepts the window magic")
	_, _, _, mode, aok := decode_binding_any(b4[:])
	testing.expect(t, aok && mode == .Window)

	b1, _ := build_binding(test_header(), BOOT, grant_fp)
	_, _, _, mode, aok = decode_binding_any(b1[:])
	testing.expect(t, aok && mode == .Legacy)
	_, _, _, win_from_v1 := decode_window_binding(b1[:])
	testing.expect(t, !win_from_v1)
	b2, _ := build_binding_v2(test_header(), BOOT, grant_fp)
	b3, _ := build_binding_v3(test_header(), BOOT, grant_fp)
	_, _, _, win_from_v2 := decode_window_binding(b2[:])
	_, _, _, win_from_v3 := decode_window_binding(b3[:])
	testing.expect(t, !win_from_v2 && !win_from_v3)

	// Cross wire with correct integrity hashes: monitored NOKOHST4 bytes, an
	// unassigned magic, and a correctly rehashed header of a foreign version
	// (2 monitored, 4 unassigned). Neither the window reader nor the combined
	// reader accepts them. The legacy envelope reader knows the monitored magic,
	// which the typed reader refuses without a monitored header.
	rehash :: proc(b: ^[BINDING_BYTES]u8) {
		d := sha256(b[:200])
		copy(b[200:], d[:])
	}
	for magic in ([?]string{"NOKOHST4", "NOKOHST9", "NOKOWIN2", "NOKORUN1"}) {
		bad := b4
		copy(bad[:8], magic)
		rehash(&bad)
		_, _, _, _, any_ok := decode_binding_any(bad[:])
		_, _, _, win_ok := decode_window_binding(bad[:])
		_, _, _, legacy_ok2 := decode_binding(bad[:])
		testing.expect(t, !any_ok && !win_ok && legacy_ok2 == (magic == "NOKOHST4"), magic)
		_, info_ok := decode_binding_info(bad[:])
		testing.expect(t, !info_ok, magic)
	}
	for other_version in ([?]u8{0, 1, 2, 4, 255}) {
		bad := b4
		bad[8 + 8] = other_version // image version of the embedded header
		hd := sha256(bad[8:8 + 112])
		copy(bad[8 + 112:], hd[:])
		rehash(&bad)
		_, _, _, win_ok := decode_window_binding(bad[:])
		_, _, _, _, any_ok := decode_binding_any(bad[:])
		testing.expect(t, (other_version == 1) == win_ok && win_ok == any_ok, "embedded header version")
	}

	for at in ([?]int{0, 7, 8, 100, 151, 152, 167, 168, 199, 200, 231}) {
		bad := b4
		bad[at] ~= 1
		_, _, _, _, bok := decode_binding_any(bad[:])
		testing.expect(t, !bok, "every byte is covered")
	}
	_, _, _, _, short := decode_binding_any(b4[:BINDING_BYTES - 1])
	testing.expect(t, !short)
	_, _, _, _, empty := decode_binding_any(nil)
	testing.expect(t, !empty)
}

@(test)
valid_windows_open_with_full_capacity_and_no_truncation :: proc(t: ^testing.T) {
	counts := [?]int{0, 1, 2, 9, 17, 254}
	for n in counts {
		for c in 1 ..= 2 {
			items := many(n)
			defer delete(items)
			doc := win_doc(PASS_W, items, c)
			defer delete(doc)
			pin, code := window_pin_open(transmute([]u8)doc, false, context.allocator)
			if !testing.expect_value(t, code, fr.Code.None) {
				continue
			}
			testing.expect(t, pin.count == u32(n) && pin.capacity == u32(c) && pin.agents == 0 && pin.max_issues == 256)
			testing.expect(t, pin.entry == 0)
			window_pin_release(&pin)
			testing.expect(t, pin.plan == nil && pin.owner.core == nil)
		}
	}
}

@(test)
oversize_and_malformed_windows_are_refused :: proc(t: ^testing.T) {
	over := many(255)
	defer delete(over)
	docs: [dynamic]string
	defer {
		for d in docs {
			delete(d)
		}
		delete(docs)
	}
	append(&docs, win_doc(PASS_W, over, 2))
	long, _ := strings.repeat("a", 4097)
	defer delete(long)
	quoted, _ := strings.concatenate([]string{`"`, long, `"`})
	defer delete(quoted)
	append(&docs, win_doc(PASS_W, quoted, 1))
	append(&docs, win_doc(REVIEWER_W, `"a"`, 1))
	append(&docs, win_doc(PASS_W, `"a",`, 1)) // malformed array
	append(&docs, win_doc(PASS_W, `1`, 1)) // not text
	append(&docs, cloned(LEGACY_FANOUT)) // no tag, wrong shape for this mode
	append(&docs, cloned("{}"))
	for d in docs {
		pin, code := window_pin_open(transmute([]u8)d, true, context.allocator)
		testing.expect(t, code != .None && pin.plan == nil && pin.owner.core == nil)
		window_pin_release(&pin)
	}
	// The exact 4096 byte operand is accepted.
	exact, _ := strings.repeat("a", 4096)
	defer delete(exact)
	one, _ := strings.concatenate([]string{`"`, exact, `"`})
	defer delete(one)
	doc := win_doc(PASS_W, one, 1)
	defer delete(doc)
	pin, code := window_pin_open(transmute([]u8)doc, false, context.allocator)
	testing.expect_value(t, code, fr.Code.None)
	window_pin_release(&pin)
}

@(test)
run_admission_requires_matching_authority_without_implicit_grants :: proc(t: ^testing.T) {
	pure := win_doc(PASS_W, `"a","b"`, 2)
	defer delete(pure)
	agent := win_doc(AGENT_W, `"a","b"`, 2)
	defer delete(agent)
	legacy := cloned(LEGACY_FANOUT)
	defer delete(legacy)

	pin, code := window_admit_run(transmute([]u8)pure, win_request(.Run, false), context.allocator)
	testing.expect_value(t, code, fr.Code.None)
	testing.expect(t, pin.agents == 0 && pin.count == 2)
	window_pin_release(&pin)
	pin, code = window_admit_run(transmute([]u8)pure, win_request(.Run, true), context.allocator)
	testing.expect(t, code == .Denied && pin.plan == nil, "a pure plan takes no grant")
	pin, code = window_admit_run(transmute([]u8)agent, win_request(.Run, false), context.allocator)
	testing.expect(t, code == .Denied && pin.plan == nil, "an agent plan needs a grant")
	pin, code = window_admit_run(transmute([]u8)agent, win_request(.Run, true), context.allocator)
	testing.expect_value(t, code, fr.Code.None)
	testing.expect_value(t, pin.agents, u32(1))
	window_pin_release(&pin)
	bad := win_request(.Run, true)
	bad.grant.home = ""
	pin, code = window_admit_run(transmute([]u8)agent, bad, context.allocator)
	testing.expect(t, code == .Denied && pin.plan == nil)
	// Wrong request shapes never reach the compiler.
	for req in ([?]Request{win_request(.Resume, false), win_request(.Status, false)}) {
		_, code = window_admit_run(transmute([]u8)pure, req, context.allocator)
		testing.expect_value(t, code, fr.Code.Usage)
	}
	plain := win_request(.Run, false)
	plain.durable_window = false
	_, code = window_admit_run(transmute([]u8)pure, plain, context.allocator)
	testing.expect_value(t, code, fr.Code.Usage)
	_, code = window_admit_run(transmute([]u8)legacy, win_request(.Run, false), context.allocator)
	testing.expect(t, code != .None)
	// An unflagged run never sees a window source, so it cannot start one.
	_, pcode := fr.plan_compile_durable(transmute([]u8)pure, context.allocator)
	testing.expect(t, pcode != .None)
}

@(test)
seal_and_unseal_pin_the_exact_bytes :: proc(t: ^testing.T) {
	src := win_doc(AGENT_W, `"a","b","c"`, 2)
	defer delete(src)
	other := win_doc(AGENT_W, `"a","b","d"`, 2)
	defer delete(other)
	bytes, other_bytes := transmute([]u8)src, transmute([]u8)other
	req := win_request(.Run, true)
	req.max_steps = 9
	pin, code := window_admit_run(bytes, req, context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {return}
	defer window_pin_release(&pin)
	seal, ok := window_seal(&pin, bytes, req, BOOT, 50)
	if !testing.expect(t, ok) {return}
	testing.expect(t, seal.header.identity.definition == sha256(bytes) && seal.header.limit == window_effective_limit(9, pin.max_issues) && seal.header.start_ms == 50)
	testing.expect(t, seal.grant_fp == grant_fingerprint(true, req.grant))
	testing.expect(t, rs.header_valid(seal.header))

	re, fail, ucode := window_unseal(seal.binding[:], bytes, 7, context.allocator)
	testing.expect(t, fail == .None && ucode == .None && re.header == seal.header && re.boot == BOOT)
	testing.expect(t, re.grant_fp == seal.grant_fp && re.pin.count == 3 && re.pin.capacity == 2)
	testing.expect(t, re.pin.revision == pin.revision && re.pin.instance == pin.instance)
	window_pin_release(&re.pin)

	// Changed source, wrong run, empty, truncated and legacy bindings.
	_, fail, _ = window_unseal(seal.binding[:], other_bytes, 7, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Source)
	_, fail, _ = window_unseal(seal.binding[:], nil, 7, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Source)
	_, fail, _ = window_unseal(seal.binding[:], bytes, 8, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Identity)
	_, fail, _ = window_unseal(nil, bytes, 7, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Binding)
	_, fail, _ = window_unseal(seal.binding[:BINDING_BYTES - 1], bytes, 7, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Binding)
	legacy, _ := build_binding(seal.header, BOOT, seal.grant_fp)
	_, fail, _ = window_unseal(legacy[:], bytes, 7, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Binding)

	// A forged pin with a valid checksum still fails the policy identity.
	forged := seal.header
	forged.identity.policy[0] ~= 1
	fb, _ := build_window_binding(forged, BOOT, seal.grant_fp)
	_, fail, _ = window_unseal(fb[:], bytes, 7, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Policy)
	other_boot := BOOT
	other_boot[0] ~= 1
	fb, _ = build_window_binding(seal.header, other_boot, seal.grant_fp)
	_, fail, _ = window_unseal(fb[:], bytes, 7, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Policy)
	other_fp := seal.grant_fp
	other_fp[31] ~= 1
	fb, _ = build_window_binding(seal.header, BOOT, other_fp)
	_, fail, _ = window_unseal(fb[:], bytes, 7, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Policy)
	// A header that names another source and keeps the old policy is refused.
	swapped := seal.header
	swapped.identity.definition = sha256(other_bytes)
	fb, _ = build_window_binding(swapped, BOOT, seal.grant_fp)
	_, fail, _ = window_unseal(fb[:], other_bytes, 7, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Policy)
	// Changed limits change the policy even with the same source.
	limited := seal.header
	limited.limit = seal.header.limit - 1
	fb, _ = build_window_binding(limited, BOOT, seal.grant_fp)
	_, fail, _ = window_unseal(fb[:], bytes, 7, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Policy)
	// Pinned bytes that no longer compile are a plan failure with a code.
	bad := transmute([]u8)string("{}")
	hb := seal.header
	hb.identity.definition = sha256(bad)
	fb, _ = build_window_binding(hb, BOOT, seal.grant_fp)
	_, fail, ucode = window_unseal(fb[:], bad, 7, context.allocator)
	testing.expect(t, fail == .Plan && ucode != .None)
}

@(test)
seal_limit_is_the_lower_of_request_and_plan_cap :: proc(t: ^testing.T) {
	src := win_doc_capped(AGENT_W, `"a","b","c"`, 2)
	defer delete(src)
	bytes := transmute([]u8)src
	req := win_request(.Run, true)
	pin, code := window_admit_run(bytes, req, context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {return}
	defer window_pin_release(&pin)
	cap := pin.max_issues
	if !testing.expect_value(t, cap, u32(WIN_CAP)) {return}
	if !testing.expect(t, cap > 1 && cap < u32(fr.MAX_BUDGET)) {return}

	// Omitted limit uses the default budget, and a higher one is capped.
	seal, ok := window_seal(&pin, bytes, req, BOOT, 5)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, seal.header.limit, cap)
	req.max_steps = cap + 1
	seal, ok = window_seal(&pin, bytes, req, BOOT, 5)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, seal.header.limit, cap)

	// A lower request stays as asked.
	req.max_steps = cap - 1
	seal, ok = window_seal(&pin, bytes, req, BOOT, 5)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, seal.header.limit, cap - 1)

	// A raised limit with a recomputed policy and checksum is still refused,
	// because the effective limit digest does not change above the cap.
	raised := seal.header
	raised.limit = cap + 1
	raised.identity.policy = window_policy_digest(
		&pin, seal.grant_fp, BOOT, raised.limit, raised.start_ms, raised.deadline_ms, raised.stall_ms,
	)
	fb, bok := build_window_binding(raised, BOOT, seal.grant_fp)
	if !testing.expect(t, bok) {return}
	_, fail, _ := window_unseal(fb[:], bytes, 7, context.allocator)
	testing.expect_value(t, fail, Window_Fail.Policy)
}

@(test)
seal_refuses_wrong_authority_and_mode :: proc(t: ^testing.T) {
	pure := win_doc(PASS_W, `"a"`, 1)
	defer delete(pure)
	bytes := transmute([]u8)pure
	pin, code := window_pin_open(bytes, false, context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {return}
	defer window_pin_release(&pin)
	_, ok := window_seal(&pin, bytes, win_request(.Run, true), BOOT, 1)
	testing.expect(t, !ok, "no grant for a pure plan")
	_, ok = window_seal(&pin, bytes, win_request(.Resume, false), BOOT, 1)
	testing.expect(t, !ok)
	plain := win_request(.Run, false)
	plain.durable_window = false
	_, ok = window_seal(&pin, bytes, plain, BOOT, 1)
	testing.expect(t, !ok)
	_, ok = window_seal(nil, bytes, win_request(.Run, false), BOOT, 1)
	testing.expect(t, !ok)
	seal, sok := window_seal(&pin, bytes, win_request(.Run, false), BOOT, 1)
	testing.expect(t, sok && seal.grant_fp == grant_fingerprint(false, {}))
	// Window and legacy policies differ for the same inputs.
	legacy := policy_digest(seal.grant_fp, BOOT, 256, 1, 300_000, 0)
	testing.expect(t, legacy != seal.header.identity.policy)
}

@(test)
resume_authority_checks_fresh_grants_against_the_seal :: proc(t: ^testing.T) {
	pure := win_doc(PASS_W, `"a"`, 1)
	defer delete(pure)
	agent := win_doc(AGENT_W, `"a"`, 1)
	defer delete(agent)
	ppin, _ := window_pin_open(transmute([]u8)pure, false, context.allocator)
	defer window_pin_release(&ppin)
	apin, _ := window_pin_open(transmute([]u8)agent, true, context.allocator)
	defer window_pin_release(&apin)
	grant := test_grant()
	sealed := grant_fingerprint(true, grant)
	none := grant_fingerprint(false, {})
	wrong := grant
	wrong.home = "/tmp/other"
	invalid := grant
	invalid.executable = "relative"

	testing.expect_value(t, window_resume_authority(&ppin, none, false, {}), Window_Authority.Pure)
	testing.expect_value(t, window_resume_authority(&ppin, none, true, grant), Window_Authority.Denied)
	testing.expect_value(t, window_resume_authority(&ppin, sealed, false, {}), Window_Authority.Denied)
	testing.expect_value(t, window_resume_authority(&apin, sealed, false, {}), Window_Authority.Absent)
	testing.expect_value(t, window_resume_authority(&apin, sealed, true, grant), Window_Authority.Granted)
	testing.expect_value(t, window_resume_authority(&apin, sealed, true, wrong), Window_Authority.Denied)
	testing.expect_value(t, window_resume_authority(&apin, sealed, true, invalid), Window_Authority.Denied)
	testing.expect_value(t, window_resume_authority(&apin, none, true, grant), Window_Authority.Denied)
	testing.expect_value(t, window_resume_authority(nil, sealed, true, grant), Window_Authority.Denied)
}

@(test)
allocation_failures_leave_nothing_behind :: proc(t: ^testing.T) {
	src := win_doc(AGENT_W, `"a","b"`, 2)
	defer delete(src)
	bytes := transmute([]u8)src
	req := win_request(.Run, true)
	good, gcode := window_admit_run(bytes, req, context.allocator)
	if !testing.expect_value(t, gcode, fr.Code.None) {return}
	seal, sok := window_seal(&good, bytes, req, BOOT, 1)
	window_pin_release(&good)
	if !testing.expect(t, sok) {return}

	done := false
	for at in 1 ..= 400 {
		fa := Fail_Alloc{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_proc, data = &fa}
		pin, code := window_pin_open(bytes, true, a)
		if code == .None {
			window_pin_release(&pin)
			testing.expect_value(t, fa.live, 0)
			done = true
			break
		}
		testing.expect(t, pin.plan == nil && pin.owner.core == nil)
		testing.expect_value(t, fa.live, 0)
	}
	testing.expect(t, done, "the sweep reaches a success")

	done = false
	for at in 1 ..= 400 {
		fa := Fail_Alloc{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_proc, data = &fa}
		re, fail, code := window_unseal(seal.binding[:], bytes, 7, a)
		if fail == .None {
			window_pin_release(&re.pin)
			testing.expect_value(t, fa.live, 0)
			done = true
			break
		}
		testing.expect(t, fail == .Plan && code != .None && re.pin.plan == nil)
		testing.expect_value(t, fa.live, 0)
	}
	testing.expect(t, done, "the unseal sweep reaches a success")
}

@(test)
window_records_reopen_with_their_generation :: proc(t: ^testing.T) {
	source := win_doc(AGENT_W, `"a","b"`, 2)
	defer delete(source)
	bytes := transmute([]u8)source
	request := win_request(.Run, true)
	pin, code := window_admit_run(bytes, request, context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {return}
	defer window_pin_release(&pin)
	seal, sealed := window_seal(&pin, bytes, request, BOOT, 50)
	if !testing.expect(t, sealed) {return}
	for rule in ([2]Access_Rule{.Locked_V1, .Node_Access_V2}) {
		header := seal.header
		header.identity.policy = window_policy_digest(
			&pin, seal.grant_fp, BOOT, header.limit, header.start_ms, header.deadline_ms, header.stall_ms, rule,
		)
		binding, built := build_window_binding(header, BOOT, seal.grant_fp)
		if !testing.expect(t, built) {return}
		re, fail, _ := window_unseal(binding[:], bytes, request.run_id, context.allocator)
		if !testing.expect_value(t, fail, Window_Fail.None) {return}
		testing.expectf(t, re.rule == rule, "T15-legacy-locked: window %v read as %v", rule, re.rule)
		window_pin_release(&re.pin)
	}
}
