#+build darwin
#+test
package runhost

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

// Adversarial host matrix of window and reconcile bindings, see
// docs/migration/noko-reconcile-window-contracts.md. Every refusal has a
// passing control. Offline: the only workers are private synthetic scripts.

@(private = "file")
mx_header :: proc(monitored: bool) -> (header: rs.Header, boot: [16]u8, fp: [32]u8) {
	boot, fp = arr16(3), arr32(4)
	header = rs.Header{identity = test_key().identity, limit = 10, start_ms = 1000, deadline_ms = 100000, monitored = monitored}
	if monitored {header.stall_ms = 500}
	header.identity.policy = policy_digest(fp, boot, header.limit, header.start_ms, header.deadline_ms, header.stall_ms)
	return
}

@(private = "file")
mx_rehash_binding :: proc(binding: ^[BINDING_BYTES]u8) {
	digest := sha256(binding[:200])
	copy(binding[200:], digest[:])
}

@(private = "file")
Mx_Row :: struct {
	name, magic: string,
	monitored: bool,
	contract: st.Contract,
	mode: Binding_Mode,
}

@(private = "file", rodata)
MX_ROWS := [4]Mx_Row{
	{"plain", BINDING_MAGIC, false, .V1, .Legacy},
	{"monitored", BINDING_MAGIC_V4, true, .V1, .Legacy},
	{"window", BINDING_MAGIC_WINDOW, false, .V1, .Window},
	{"paused", BINDING_MAGIC, false, .V2, .Legacy},
}

@(test)
binding_rows_select_exactly_and_receipts_round_trip :: proc(t: ^testing.T) {
	for row in MX_ROWS {
		header, boot, fp := mx_header(row.monitored)
		binding, ok := build_binding_magic(row.magic, header, boot, fp, row.contract)
		if !testing.expectf(t, ok, "%s build", row.name) {continue}
		got, _, _, mode, any_ok := decode_binding_any(binding[:])
		testing.expectf(t, any_ok && mode == row.mode && got == header, "%s selector", row.name)
		// The window magic is never read by the contract reader.
		_, _, _, contract, contract_ok := decode_binding_contract(binding[:])
		testing.expectf(t, contract_ok == (row.mode == .Legacy), "%s contract reader", row.name)
		if contract_ok {testing.expect_value(t, contract, row.contract)}

		data := Receipt_Data{binding = binding, revision = 1, chain = arr32(5), run_id = header.identity.run_id}
		encoded, eok := encode_receipt(data)
		if !testing.expectf(t, eok, "%s receipt", row.name) {continue}
		decoded, dok := decode_receipt(encoded[:])
		testing.expectf(t, dok && decoded == data, "%s receipt round trip", row.name)
		encoded[260] ~= 1
		_, dok = decode_receipt(encoded[:])
		testing.expectf(t, !dok, "%s damaged receipt", row.name)
	}
}

@(test)
rehashed_forbidden_bindings_are_refused :: proc(t: ^testing.T) {
	Case :: struct {name, magic: string, monitored: bool, contract: st.Contract}
	cases := [?]Case{
		{"monitored magic over a plain header", BINDING_MAGIC_V4, false, .V1},
		{"monitored magic over version two", BINDING_MAGIC_V4, false, .V2},
		{"plain magic over a monitored header", BINDING_MAGIC, true, .V1},
		{"window magic over a monitored header", BINDING_MAGIC_WINDOW, true, .V1},
		{"window magic over version two", BINDING_MAGIC_WINDOW, false, .V2},
	}
	for c in cases {
		header, boot, fp := mx_header(c.monitored)
		binding, ok := build_binding_magic(c.magic, header, boot, fp, c.contract)
		if !testing.expectf(t, ok, "%s build", c.name) {continue}
		_, _, _, _, any_ok := decode_binding_any(binding[:])
		testing.expectf(t, !any_ok, "%s accepted", c.name)
		_, eok := encode_receipt(Receipt_Data{binding = binding, revision = 1, chain = arr32(5), run_id = header.identity.run_id})
		testing.expectf(t, !eok, "%s receipt", c.name)
	}

	// The monitored and the version two header carry the same version number.
	// Swapping only the embedded tag, with both digests redone, never turns one
	// into the other.
	header, boot, fp := mx_header(true)
	binding, ok := build_binding_magic(BINDING_MAGIC_V4, header, boot, fp)
	if !testing.expect(t, ok) {return}
	_, _, _, _, control := decode_binding_any(binding[:])
	testing.expect(t, control)
	copy(binding[8:16], "NOKORUN2")
	digest := sha256(binding[8:8 + 112])
	copy(binding[8 + 112:8 + st.HEADER_BYTES], digest[:])
	mx_rehash_binding(&binding)
	got, _, _, contract, swapped := decode_binding_contract(binding[:])
	testing.expect(t, swapped && contract == .V2 && !got.monitored)
	_, _, _, _, any_ok := decode_binding_any(binding[:])
	testing.expect(t, !any_ok)
}

@(test)
pause_uncertain_never_combines_with_a_durable_window :: proc(t: ^testing.T) {
	both := [?]string{
		"--store", "/tmp/s", "--run-id", "7", "--durable-window", "--pause-uncertain", "--authorize-launch",
		"--claude", "/tmp/x", "--workdir", "/tmp", "--home", "/tmp", "--model", "m-1", "/tmp/f.json",
	}
	_, kind, taken := parse_window_flag("run", both[:])
	testing.expect(t, taken && kind == .Usage)

	// Controls: each flag alone parses.
	paused_only: [15]string
	copy(paused_only[:4], both[:4])
	copy(paused_only[4:], both[5:])
	paused, pkind := parse_request("run", paused_only[:])
	testing.expect(t, pkind == .Ok && paused.pause_uncertain && !paused.durable_window)
	window_only: [15]string
	copy(window_only[:5], both[:5])
	copy(window_only[5:], both[6:])
	window, wkind, wtaken := parse_window_flag("run", window_only[:])
	testing.expect(t, wtaken && wkind == .Ok && window.durable_window && !window.pause_uncertain)

	// An unchecked request is refused by the typed rule, admission and sealing.
	testing.expect(t, window_request_valid(window))
	unchecked := window
	unchecked.pause_uncertain = true
	testing.expect(t, !window_request_valid(unchecked))
	_, code := window_admit_run(nil, unchecked, context.allocator)
	testing.expect_value(t, code, fr.Code.Usage)
	pin: Window_Pin
	_, sealed := window_seal(&pin, nil, unchecked, arr16(3), 1000)
	testing.expect(t, !sealed)

	// Reconcile is a legacy verb only.
	reconcile := Request{op = .Reconcile}
	testing.expect(t, window_mode_agrees(reconcile, .Legacy))
	testing.expect(t, !window_mode_agrees(reconcile, .Window))
	reconcile.durable_window = true
	testing.expect(t, !window_mode_agrees(reconcile, .Legacy))
}

@(private = "file")
mx_path :: proc(root: string, id: u64, host: bool, name: string) -> string {
	hex := id_hex(id)
	return strings.concatenate({root, "/h-" if host else "/", string(hex[:]), "/", name}, context.temp_allocator)
}

@(private = "file")
mx_read :: proc(t: ^testing.T, path: string) -> []u8 {
	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(t, err == nil, "read %s", path)
	return data
}

// Overwrite a private immutable file in place and restore its mode.
@(private = "file")
mx_write :: proc(t: ^testing.T, path: string, data: []u8) {
	c := strings.clone_to_cstring(path, context.temp_allocator)
	info: posix.stat_t
	if !testing.expect_value(t, posix.stat(c, &info), posix.result.OK) {return}
	mode := info.st_mode - posix.S_IFMT
	_ = posix.chmod(c, {.IRUSR, .IWUSR})
	werr := os.write_entire_file(path, data)
	_ = posix.chmod(c, mode)
	testing.expect(t, werr == nil)
}

// Number of launches the private worker script recorded.
@(private = "file")
mx_launches :: proc(path: string) -> int {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {return 0}
	n := 0
	for b in data {
		if b == '\n' {n += 1}
	}
	return n
}

@(private = "file")
MX_WINDOW_PLAN :: `{"format":"noko-plan-1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"w","kind":"agent"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"w"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["a","b"],"concurrency":2,"window":true}}}]}`

@(private = "file")
mx_window_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	buf, err := make([]u8, len(MX_WINDOW_PLAN), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(buf, MX_WINDOW_PLAN)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(test)
window_store_refuses_substitutions_without_launch :: proc(t: ^testing.T) {
	tmpl, btmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-mx-win-XXXXXX")
	bin := fixture_store(t, &btmpl, "/rh-mx-win-bin-XXXXXX")
	exe := strings.concatenate({bin, "/worker"}, context.temp_allocator)
	starts := strings.concatenate({bin, "/starts"}, context.temp_allocator)
	script := `#!/bin/sh
/bin/cat >/dev/null
printf 'x\n' >> "$HOME/starts"
printf '%s\n' '{"type":"system","subtype":"init","session_id":"sess-1","model":"claude-test-1","permissionMode":"bypassPermissions"}'
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"session_id":"sess-1","result":"ok","total_cost_usd":0.5,"usage":{"input_tokens":3,"cache_creation_input_tokens":4,"cache_read_input_tokens":5,"output_tokens":2},"modelUsage":{"claude-test-1":{"contextWindow":200000}},"stop_reason":"end_turn"}'
`
	if !testing.expect(t, os.write_entire_file(exe, transmute([]u8)script) == nil) {return}
	cexe := strings.clone_to_cstring(exe, context.temp_allocator)
	if !testing.expect_value(t, posix.chmod(cexe, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK) {return}

	grant := [?]string{"--authorize-launch", "--claude", exe, "--workdir", bin, "--home", bin}
	run_tail: [13]string
	copy(run_tail[:], []string{"--store", root, "--run-id", "7", "--durable-window"})
	copy(run_tail[5:], grant[:])
	run_tail[12] = "wf.json"
	run, rkind, _ := parse_window_flag("run", run_tail[:])
	if !testing.expect(t, rkind == .Ok) {return}

	bp: Bar_Ctx
	platform := rec_platform(&bp)
	platform.snapshot = mx_window_snapshot
	out: Report
	_ = execute(run, platform, context.allocator, &out)
	if !testing.expectf(t, out.kind == .View_Report && out.view.has_terminal && out.view.terminal.cause == .Succeeded, "run %v %s", out.kind, report_code(&out)) {return}
	revision := out.view.revision
	testing.expect_value(t, mx_launches(starts), 2)

	resume := run
	resume.op, resume.verb, resume.file = .Resume, operation_name(.Resume), ""
	bpath := mx_path(root, 7, true, "binding")
	jpath := mx_path(root, 7, false, "journal")
	binding: [BINDING_BYTES]u8
	copy(binding[:], mx_read(t, bpath))
	journal := mx_read(t, jpath)
	testing.expect(t, string(binding[:8]) == BINDING_MAGIC_WINDOW && string(journal[:8]) == "NOKORUN1" && journal[8] == 3)
	header, boot, fp, decoded := decode_window_binding(binding[:])
	if !testing.expect(t, decoded) {return}

	refused :: proc(t: ^testing.T, req: Request, platform: Platform, what: string) {
		out: Report
		code := execute(req, platform, context.allocator, &out)
		testing.expectf(t, code != 0 && out.kind != .View_Report, "%s accepted", what)
	}

	// The wrong mode, in particular a legacy verb on a window run.
	legacy := resume
	legacy.durable_window = false
	refused(t, legacy, platform, "legacy resume")
	paused := resume
	paused.pause_uncertain = true
	refused(t, paused, platform, "paused window resume")

	// Rehashed bindings: a version two header, a plain magic and another boot.
	v2, v2ok := build_binding_magic(BINDING_MAGIC_WINDOW, header, boot, fp, .V2)
	plain, plok := build_binding_magic(BINDING_MAGIC, header, boot, fp)
	other_boot := boot
	other_boot[0] ~= 1
	moved, mok := build_window_binding(header, other_boot, fp)
	if !testing.expect(t, v2ok && plok && mok) {return}
	mx_write(t, bpath, v2[:])
	refused(t, resume, platform, "version two window binding")
	mx_write(t, bpath, plain[:])
	refused(t, resume, platform, "plain magic, window verb")
	refused(t, legacy, platform, "plain magic, legacy verb")
	_, reason := session_read(root, 7)
	testing.expect(t, reason != .None)
	mx_write(t, bpath, moved[:])
	refused(t, resume, platform, "substituted boot")
	mx_write(t, bpath, binding[:])
	testing.expect(t, string(mx_read(t, jpath)) == string(journal))

	// A damaged later frame refuses the whole history.
	damaged := make([]u8, len(journal), context.temp_allocator)
	copy(damaged, journal)
	damaged[len(damaged) - st.SEAL_BYTES - 1] ~= 1
	mx_write(t, jpath, damaged)
	refused(t, resume, platform, "damaged frame")
	mx_write(t, jpath, journal)

	// A substituted grant.
	substituted := resume
	substituted.grant.home = root
	refused(t, substituted, platform, "substituted grant")

	// Control: the sealed run resumes unchanged and nothing launched again.
	again: Report
	_ = execute(resume, platform, context.allocator, &again)
	testing.expectf(t, again.kind == .View_Report && again.view.revision == revision, "control %v %s", again.kind, report_code(&again))
	testing.expect(t, string(mx_read(t, jpath)) == string(journal))
	testing.expect_value(t, mx_launches(starts), 2)
}

@(private = "file")
mx_hex :: proc(v: [32]u8) -> string {
	digits := "0123456789abcdef"
	b: [64]u8
	for x, i in v {
		b[2 * i] = digits[x >> 4]
		b[2 * i + 1] = digits[x & 15]
	}
	return strings.clone(string(b[:]), context.temp_allocator)
}

@(private = "file")
mx_u64 :: proc(v: u64) -> string {
	b: [20]u8
	n := len(b)
	x := v
	for {
		n -= 1
		b[n] = u8('0' + x % 10)
		x /= 10
		if x == 0 {break}
	}
	return strings.clone(string(b[n:]), context.temp_allocator)
}

@(test)
paused_store_refuses_window_substitution_and_later_damage :: proc(t: ^testing.T) {
	tmpl, btmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-mx-v2-XXXXXX")
	bin := fixture_store(t, &btmpl, "/rh-mx-v2-bin-XXXXXX")
	exe := strings.concatenate({bin, "/claude"}, context.temp_allocator)
	count := strings.concatenate({bin, "/launches"}, context.temp_allocator)
	script := strings.concatenate({"#!/bin/sh\necho launched >> '", count, "'\nexit 0\n"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(exe, transmute([]u8)script) == nil) {return}
	cexe := strings.clone_to_cstring(exe, context.temp_allocator)
	if !testing.expect_value(t, posix.chmod(cexe, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK) {return}

	grant := [?]string{"--authorize-launch", "--claude", exe, "--workdir", "/tmp", "--home", "/tmp", "--model", "m-1"}
	run_tail: [15]string
	copy(run_tail[:], []string{"--store", root, "--run-id", "96", "--pause-uncertain"})
	copy(run_tail[5:], grant[:])
	run_tail[14] = "wf.json"
	run, rkind := parse_request("run", run_tail[:])
	if !testing.expect(t, rkind == .Ok) {return}
	bp: Bar_Ctx
	out: Report
	_ = execute(run, rec_platform(&bp), context.allocator, &out)
	if !testing.expect(t, out.kind == .View_Report && out.view.v2 && out.view.paused && out.view.pending_count == 1) {return}
	v := out.view
	first := v.pending[0]
	testing.expect_value(t, mx_launches(count), 1)
	jpath := mx_path(root, 96, false, "journal")
	journal := mx_read(t, jpath)

	// A paused run is never a window run, checked or unchecked.
	resume_tail: [13]string
	copy(resume_tail[:], []string{"--store", root, "--run-id", "96"})
	copy(resume_tail[4:], grant[:])
	resume, skind := parse_request("resume", resume_tail[:])
	if !testing.expect(t, skind == .Ok) {return}
	resume.durable_window = true
	refused: Report
	code := execute(resume, rec_platform(&bp), context.allocator, &refused)
	testing.expect(t, code != 0 && refused.kind != .View_Report)

	rec_tail: [24]string
	copy(rec_tail[:], []string{
		"--store", root, "--run-id", "96", "--revision", mx_u64(v.revision), "--digest", mx_hex(v.digest),
		"--operation", mx_hex(first.item.id), "--dispatch-revision", mx_u64(first.item.dispatch_revision),
		"--dispatch-digest", mx_hex(first.digest), "--confirm-failure",
	})
	copy(rec_tail[15:], grant[:])
	reconcile, ckind := parse_request("reconcile", rec_tail[:])
	if !testing.expect(t, ckind == .Ok) {return}
	substituted := reconcile
	substituted.grant.home = root
	denied: Report
	code = execute(substituted, rec_platform(&bp), context.allocator, &denied)
	testing.expect(t, code != 0 && denied.kind != .View_Report)
	testing.expect(t, string(mx_read(t, jpath)) == string(journal))

	// Damage beyond the first page publishes no row and no receipt.
	damaged := make([]u8, len(journal), context.temp_allocator)
	copy(damaged, journal)
	damaged[len(damaged) - st.SEAL_BYTES - 1] ~= 1
	mx_write(t, jpath, damaged)
	page := new(Event_Page)
	defer free(page)
	p, preason := session_events(root, 96, 0, 1)
	page^ = p
	testing.expect(t, preason != .None && page.count == 0 && page.head_revision == 0 && !page.has_more)
	got, greason := session_read(root, 96)
	testing.expect(t, greason != .None && got == Receipt_Data{})
	mx_write(t, jpath, journal)

	// Controls: the reads work again and the exact reconcile commits once.
	p, preason = session_events(root, 96, 0, 1)
	page^ = p
	testing.expect(t, preason == .None && page.count == 1)
	_, greason = session_read(root, 96)
	testing.expect_value(t, greason, st.Reason.None)
	done: Report
	_ = execute(reconcile, rec_platform(&bp), context.allocator, &done)
	testing.expectf(t, done.kind == .View_Report && done.view.has_terminal, "reconcile %v %s", done.kind, report_code(&done))
	testing.expect_value(t, mx_launches(count), 1)
}
