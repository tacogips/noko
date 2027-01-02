#+test
package runhost

// Focused tests for the version two durable reconciliation host: the exact
// reconcile argv, the creation-only contract flag, the binding contract round
// trip, view ordering, the pause gate, the live loss path through a real store
// and the refusal to launch on repeated paused resume. Process fixtures that
// crash a real child live in tests/check.py.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

REC_A8 :: "aaaaaaaa"
REC_B8 :: "bbbbbbbb"
REC_UP8 :: "AAAAAAAA"
REC_S16 :: "0123456789abcdef"
REC_HEX_63 :: REC_A8 + REC_A8 + REC_A8 + REC_A8 + REC_A8 + REC_A8 + REC_A8 + "aaaaaaa"
REC_HEX_UPPER :: REC_UP8 + REC_UP8 + REC_UP8 + REC_UP8 + REC_UP8 + REC_UP8 + REC_UP8 + REC_UP8
REC_HEX_SPACE :: REC_A8 + REC_A8 + REC_A8 + REC_A8 + REC_A8 + REC_A8 + REC_A8 + "aaa a aa"
REC_HEX_A :: REC_A8 + REC_A8 + REC_A8 + REC_A8 + REC_A8 + REC_A8 + REC_A8 + REC_A8
REC_HEX_B :: REC_B8 + REC_B8 + REC_B8 + REC_B8 + REC_B8 + REC_B8 + REC_B8 + REC_B8
REC_HEX_SEQ :: REC_S16 + REC_S16 + REC_S16 + REC_S16
REC_MAX_U64 :: "18446744073709551615"
REC_OVER_U64 :: "18446744073709551616"

rec_base :: proc() -> [15]string {
	return {
		"--store", "/tmp/store-x", "--run-id", "42",
		"--revision", "5", "--digest", REC_HEX_SEQ,
		"--operation", REC_HEX_A, "--dispatch-revision", "3",
		"--dispatch-digest", REC_HEX_B, "--confirm-failure",
	}
}

rec_expect :: proc(t: ^testing.T, tail: []string, want: Parse_Kind, label: string) {
	_, kind := parse_request("reconcile", tail)
	testing.expectf(t, kind == want, "%s got %v", label, kind)
}

@(test)
reconcile_argv_exact_form :: proc(t: ^testing.T) {
	base := rec_base()
	req, kind := parse_request("reconcile", base[:])
	if !testing.expect(t, kind == .Ok && req.op == .Reconcile && req.run_id == 42 && req.root == "/tmp/store-x") {
		return
	}
	testing.expect(t, !req.pause_uncertain && !req.has_grant)
	rc := req.reconcile
	testing.expect(t, rc.head_revision == 5 && rc.dispatch_revision == 3)
	testing.expect(t, hex32_eq(rc.head_digest, REC_HEX_SEQ))
	testing.expect(t, hex32_eq(rc.operation, REC_HEX_A))
	testing.expect(t, hex32_eq(rc.dispatch_digest, REC_HEX_B))

	// The largest canonical numbers parse without wrap.
	m := base
	m[5] = REC_MAX_U64
	m[11] = REC_MAX_U64
	req, kind = parse_request("reconcile", m[:])
	testing.expect(t, kind == .Ok && req.reconcile.head_revision == max(u64) && req.reconcile.dispatch_revision == max(u64))

	// The existing resume grant grammar follows the fixed prefix.
	with_grant: [16]string
	copy(with_grant[:15], base[:])
	grant := [?]string{"--authorize-launch", "--claude", "/bin/claude", "--workdir", "/tmp", "--home", "/tmp", "--model", "m-1"}
	with_grant[15] = grant[0]
	_, kind = parse_request("reconcile", with_grant[:])
	testing.expect(t, kind == .Usage)
	full: [24]string
	copy(full[:15], base[:])
	copy(full[15:], grant[:])
	req, kind = parse_request("reconcile", full[:])
	testing.expect(t, kind == .Ok && req.has_grant && req.grant.model == "m-1" && req.grant.executable == "/bin/claude")

	// Sole help is the only help form. Help after the prefix is usage.
	_, kind = parse_request("reconcile", {"--help"})
	testing.expect(t, kind == .Help)
	rec_expect(t, {"--store", "/tmp/store-x", "--run-id", "42", "--help"}, .Usage, "prefix absent with help")
}

@(test)
reconcile_argv_rejects_bad_order_and_duplicates :: proc(t: ^testing.T) {
	base := rec_base()
	// Every adjacent pair of flag and value swapped out of order.
	for k in 0 ..< 4 {
		m := base
		a := 4 + 2 * k
		m[a], m[a + 2] = m[a + 2], m[a]
		m[a + 1], m[a + 3] = m[a + 3], m[a + 1]
		rec_expect(t, m[:], .Usage, "swapped pair")
	}
	// Confirmation is mandatory and last.
	rec_expect(t, base[:14], .Usage, "missing confirmation")
	m := base
	m[14] = "--confirm"
	rec_expect(t, m[:], .Usage, "misspelled confirmation")
	// One flag missing at every position.
	for k in 0 ..< 5 {
		short: [13]string
		at := 4 + 2 * k
		copy(short[:at], base[:at])
		copy(short[at:], base[at + 2:])
		rec_expect(t, short[:], .Usage, "missing flag")
	}
	// A flag name repeated in place of the next flag.
	for k in 0 ..< 4 {
		d := base
		d[4 + 2 * (k + 1)] = base[4 + 2 * k]
		rec_expect(t, d[:], .Usage, "duplicate in place")
	}
	// Repeated or extra tokens after the confirmation.
	dup: [17]string
	copy(dup[:15], base[:])
	dup[15], dup[16] = "--revision", "5"
	rec_expect(t, dup[:], .Usage, "duplicate after prefix")
	dup[15], dup[16] = "--confirm-failure", "x"
	rec_expect(t, dup[:], .Usage, "duplicate confirmation")
	extra: [16]string
	copy(extra[:15], base[:])
	extra[15] = "extra"
	rec_expect(t, extra[:], .Usage, "extra operand")
	extra[15] = "--max-steps"
	rec_expect(t, extra[:], .Usage, "budget override")
	extra[15] = "--deadline-ms"
	rec_expect(t, extra[:], .Usage, "deadline override")
	// The contract flag is a creation form only and never precedes a reconcile.
	pre: [16]string
	copy(pre[:4], base[:4])
	pre[4] = "--pause-uncertain"
	copy(pre[5:], base[4:])
	rec_expect(t, pre[:], .Usage, "pause flag on reconcile")
	// The flag order is fixed after the store and run id too.
	rec_expect(t, {"--run-id", "42", "--store", "/tmp/store-x"}, .Usage, "prefix order")
	rec_expect(t, base[:4], .Usage, "no decision fields")
}

@(test)
reconcile_argv_rejects_overflow_and_noncanonical :: proc(t: ^testing.T) {
	base := rec_base()
	bad_numbers := [?]string{REC_OVER_U64, "99999999999999999999", "184467440737095516150", "0", "05", "+5", "-1", "5 ", "", "1e3", "0x5"}
	for n in bad_numbers {
		for idx in ([?]int{5, 11}) {
			m := base
			m[idx] = n
			rec_expect(t, m[:], .Usage, n)
		}
	}
	bad_hex := [?]string{
		REC_HEX_63, REC_HEX_A + "a", "", REC_HEX_UPPER, REC_HEX_63 + "g", REC_HEX_63 + "-", REC_HEX_SPACE,
	}
	for h in bad_hex {
		for idx in ([?]int{7, 9, 13}) {
			m := base
			m[idx] = h
			rec_expect(t, m[:], .Usage, h)
		}
	}
	// Run id and root keep their existing canonical checks for this verb.
	m := base
	m[3] = "042"
	rec_expect(t, m[:], .Usage, "leading zero run id")
	m = base
	m[3] = REC_OVER_U64
	rec_expect(t, m[:], .Usage, "overflowing run id")
	m = base
	m[1] = "relative"
	rec_expect(t, m[:], .Usage, "relative root")
}

@(test)
pause_flag_is_creation_only_and_first :: proc(t: ^testing.T) {
	req, kind := parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "--pause-uncertain", "--max-steps", "12", "wf.json"})
	testing.expect(t, kind == .Ok && req.pause_uncertain && req.max_steps == 12 && req.file == "wf.json" && req.run_id == 9)
	req, kind = parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "wf.json"})
	testing.expect(t, kind == .Ok && !req.pause_uncertain)
	// Not first, repeated, or on any reopen verb.
	_, kind = parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "--max-steps", "12", "--pause-uncertain", "wf.json"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "--pause-uncertain", "--pause-uncertain", "wf.json"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_request("run", {"--store", "/tmp/store-x", "--run-id", "9", "--pause-uncertain"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_request("status", {"--store", "/tmp/store-x", "--run-id", "9", "--pause-uncertain"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_request("cancel", {"--store", "/tmp/store-x", "--run-id", "9", "--pause-uncertain"})
	testing.expect(t, kind == .Usage)
	_, kind = parse_request("resume", {"--store", "/tmp/store-x", "--run-id", "9", "--pause-uncertain"})
	testing.expect(t, kind == .Usage)
}

@(test)
binding_contract_round_trip :: proc(t: ^testing.T) {
	id := test_key().identity
	header := rs.Header{identity = id, limit = 10, start_ms = 1000, deadline_ms = 100000}
	boot := arr16(3)
	fp := arr32(4)
	v1, ok1 := build_binding(header, boot, fp)
	v2, ok2 := build_binding(header, boot, fp, .V2)
	if !testing.expect(t, ok1 && ok2) {
		return
	}
	testing.expect(t, v1 != v2)
	h1, b1, f1, c1, d1 := decode_binding_contract(v1[:])
	testing.expect(t, d1 && c1 == .V1 && h1 == header && b1 == boot && f1 == fp)
	h2, b2, f2, c2, d2 := decode_binding_contract(v2[:])
	testing.expect(t, d2 && c2 == .V2 && h2 == header && b2 == boot && f2 == fp)
	// The plain decoder reports the same fields and never a contract.
	hp, bp, fpp, dp := decode_binding(v2[:])
	testing.expect(t, dp && hp == header && bp == boot && fpp == fp)
	// The binding hashes the contract, so the two bindings never alias.
	v1_again, _ := build_binding(header, boot, fp, .V1)
	testing.expect(t, v1_again == v1)
	// Every single bit of every byte is covered by the magic, header or checksum.
	for variant in 0 ..< 2 {
		good := v1 if variant == 0 else v2
		for i in 0 ..< BINDING_BYTES {
			bad := good
			bad[i] ~= 0x01
			_, _, _, _, ok := decode_binding_contract(bad[:])
			if ok {
				testing.expectf(t, false, "variant %d byte %d accepted", variant, i)
				return
			}
		}
		_, _, _, _, ok := decode_binding_contract(good[:BINDING_BYTES - 1])
		testing.expect(t, !ok)
	}
	// A model or profile binding keeps its own magic and reports version one.
	m2, mok := build_binding_v2(header, boot, fp)
	testing.expect(t, mok && binding_is_v2(m2[:]))
	_, _, _, mc, md := decode_binding_contract(m2[:])
	testing.expect(t, md && mc == .V1)
}

rec_view :: proc(paused: bool, terminal: bool, count: int) -> Report {
	out: Report
	out.kind = .View_Report
	out.op = .Status
	out.verb = "status"
	v := &out.view
	key := test_key()
	v.identity = key.identity
	v.revision = 9
	v.digest = arr32(0xab)
	v.v2 = true
	v.paused = paused
	if terminal {
		v.terminal = {identity = key.identity, revision = 9, cause = .Failed, decisive = key}
		v.has_terminal = true
	}
	v.pending_count = count
	for i in 0 ..< count {
		k := test_key()
		k.ticket.serial = u32(3 + i)
		v.pending[i] = {
			item = {key = k, id = arr32(u8(0x11 * (i + 1))), dispatch_revision = u64(6 + 2 * i)},
			digest = arr32(u8(0x21 * (i + 1))),
		}
	}
	return out
}

rec_index :: proc(hay: string, digest: [32]u8) -> int {
	d := digest
	buf: [64]u8
	n := hex_lower(buf[:], d[:])
	return strings.index(hay, string(buf[:n]))
}

rec_render :: proc(out: ^Report, cap: ^Cap2) -> int {
	return render_report(out, Platform{ctx = cap, write = cap2_write}, context.allocator)
}

@(test)
version_two_report_orders_pending_by_ticket :: proc(t: ^testing.T) {
	cap: Cap2
	out := rec_view(true, false, 2)
	code := rec_render(&out, &cap)
	got := string(cap.out_buf[:cap.out_n])
	testing.expect(t, code == 0)
	testing.expect(t, strings.contains(got, "\"contract\":\"2\",\"state\":\"paused_uncertain\",\"pending\":["))
	first := rec_index(got, arr32(0x11))
	second := rec_index(got, arr32(0x22))
	first_digest := rec_index(got, arr32(0x21))
	second_digest := rec_index(got, arr32(0x42))
	testing.expect(t, first >= 0 && second > first)
	testing.expect(t, first_digest > first && first_digest < second)
	testing.expect(t, second_digest > second)
	// The pending array is the last field and closes the object.
	testing.expect(t, strings.has_suffix(got, "}]}\n"))

	// A paused resume reports the same view and exits 1 without a terminal.
	cap = {}
	out = rec_view(true, false, 2)
	out.op = .Resume
	out.verb = "resume"
	code = rec_render(&out, &cap)
	testing.expect(t, code == 1 && strings.contains(string(cap.out_buf[:cap.out_n]), "\"state\":\"paused_uncertain\""))

	// Running, terminal and empty pending lists render their own states.
	cap = {}
	out = rec_view(false, false, 0)
	_ = rec_render(&out, &cap)
	got = string(cap.out_buf[:cap.out_n])
	testing.expect(t, strings.contains(got, "\"state\":\"running\",\"pending\":[]}"))
	cap = {}
	out = rec_view(false, true, 0)
	_ = rec_render(&out, &cap)
	testing.expect(t, strings.contains(string(cap.out_buf[:cap.out_n]), "\"state\":\"terminal\",\"pending\":[]}"))

	// A version one view never carries the version two fields.
	cap = {}
	out = rec_view(false, false, 0)
	out.view.v2 = false
	_ = rec_render(&out, &cap)
	got = string(cap.out_buf[:cap.out_n])
	testing.expect(t, !strings.contains(got, "contract") && !strings.contains(got, "pending"))

	// A reconciled failure is the only failed terminal that exits 0.
	cap = {}
	out = rec_view(false, true, 0)
	out.op = .Reconcile
	out.verb = "reconcile"
	testing.expect(t, rec_render(&out, &cap) == 1)
	cap = {}
	out.reconciled = true
	testing.expect(t, rec_render(&out, &cap) == 0)
}

REC_LITERAL_PLAN :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

@(test)
pause_gate_needs_a_live_slot_per_open_dispatch :: proc(t: ^testing.T) {
	a := context.allocator
	plan, pcode := fr.plan_compile(transmute([]u8)string(REC_LITERAL_PLAN), a)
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
	testing.expect(t, !has_orphan_dispatch(&s))
	testing.expect(t, apply_manual(&s, {event = {op = .Reserve}}, 1000).status == .Prepared)
	// A reservation alone is never an open effect.
	testing.expect(t, !has_orphan_dispatch(&s))
	key := rs.active_view(s.head)[0].key
	testing.expect(t, apply_manual(&s, {event = {op = .Dispatch, key = key}}, 1000).status == .Prepared)
	rev := s.head.revision
	// A committed dispatch with no slot has no launch right in this process.
	testing.expect(t, has_orphan_dispatch(&s))
	good := Envelope{slot_generation = 7, owner_token = 5, key = key, dispatch_revision = rev}
	s.slots[0] = {in_use = true, env = good}
	testing.expect(t, !has_orphan_dispatch(&s))
	// A slot that disagrees on the key, revision or use does not cover it.
	moved := good
	moved.dispatch_revision += 1
	s.slots[0].env = moved
	testing.expect(t, has_orphan_dispatch(&s))
	other := good
	other.key.attempt += 1
	s.slots[0].env = other
	testing.expect(t, has_orphan_dispatch(&s))
	s.slots[0].env = good
	s.slots[0].in_use = false
	testing.expect(t, has_orphan_dispatch(&s))
	// The second slot can hold the right as well.
	s.slots[1] = {in_use = true, env = good}
	testing.expect(t, !has_orphan_dispatch(&s))

	// Pausing discards every slot and reports a view. It appends nothing.
	s.slots[0] = {in_use = true, env = moved}
	before := s.head.revision
	pause_and_report(&s, &out)
	testing.expect(t, out.kind == .View_Report && out.view.revision == before && s.head.revision == before)
	testing.expect(t, !s.slots[0].in_use && !s.slots[1].in_use && s.slots[0].job == nil)
	testing.expect(t, !out.view.v2)
}

REC_AGENT_PLAN :: `{"format":"noko-local-v1","id":"t","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"ask","nodeId":"ag"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"ask"}}]}`

rec_agent_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	src := transmute([]u8)string(REC_AGENT_PLAN)
	buf, err := make([]u8, len(src), a)
	if err != nil {
		return {status = .Out_Of_Memory}
	}
	copy(buf, src)
	return {status = .Ok, bytes = buf, backing = buf}
}

rec_hits :: proc(bp: ^Bar_Ctx, point: Barrier_Point) -> int {
	n := 0
	for i in 0 ..< bp.n {
		if bp.points[i] == point {
			n += 1
		}
	}
	return n
}

rec_platform :: proc(bp: ^Bar_Ctx) -> Platform {
	return Platform {
		ctx = bp, write = bar_write, snapshot = rec_agent_snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		barrier = bar_hit,
	}
}

// A real version two store and a real launched worker. The granted executable
// is a fixture that records each launch and exits without a readable
// acknowledgement, so the child exists but never produces a verified reply.
// That is a loss, unlike a proven nonlaunch. The coordinator must commit a Loss
// for the open dispatch, drain, and report the paused view. Exactly one child
// ever starts: the repeated resumes launch nothing.
@(test)
lost_effect_pauses_and_repeated_resume_never_launches :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-pause-XXXXXX")
	btmpl: [posix.PATH_MAX + 1]u8
	bin := fixture_store(t, &btmpl, "/rh-pause-bin-XXXXXX")
	exe := strings.concatenate({bin, "/claude"}, context.temp_allocator)
	count := strings.concatenate({bin, "/launches"}, context.temp_allocator)
	exec := strings.clone_to_cstring(exe, context.temp_allocator)
	countc := strings.clone_to_cstring(count, context.temp_allocator)
	binc := strings.clone_to_cstring(bin, context.temp_allocator)
	defer {
		posix.unlink(exec)
		posix.unlink(countc)
		posix.rmdir(binc)
	}
	script := strings.concatenate({"#!/bin/sh\necho launched >> '", count, "'\nexit 0\n"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(exe, transmute([]u8)script) == nil, "fixture executable") {
		return
	}
	if !testing.expect_value(t, posix.chmod(exec, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK) {
		return
	}
	launches :: proc(path: string) -> int {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil {
			return 0
		}
		n := 0
		for b in data {
			if b == '\n' {
				n += 1
			}
		}
		return n
	}
	grant := [?]string{"--authorize-launch", "--claude", exe, "--workdir", "/tmp", "--home", "/tmp", "--model", "m-1"}
	run_tail: [15]string
	copy(run_tail[:6], []string{"--store", root, "--run-id", "91", "--pause-uncertain", "--authorize-launch"})
	copy(run_tail[6:], grant[1:])
	run_tail[14] = "wf.json"
	req, kind := parse_request("run", run_tail[:])
	if !testing.expect(t, kind == .Ok && req.pause_uncertain && req.has_grant) {
		return
	}
	bp: Bar_Ctx
	out: Report
	code := execute(req, rec_platform(&bp), context.allocator, &out)
	if !testing.expectf(t, out.kind == .View_Report, "run kind %v code %s", out.kind, report_code(&out)) {
		return
	}
	v := out.view
	testing.expect(t, code == 1 && v.v2 && v.paused && !v.has_terminal)
	if !testing.expect(t, v.pending_count == 1) {
		return
	}
	first := v.pending[0]
	testing.expect(t, first.item.lost)
	testing.expect(t, v.revision == first.item.dispatch_revision + 1)
	testing.expect(t, first.digest != st.Digest{})
	testing.expect(t, rec_hits(&bp, .After_Dispatch) >= 2)
	// The child really started, exactly once.
	testing.expect_value(t, launches(count), 1)

	resume_tail: [13]string
	copy(resume_tail[:4], []string{"--store", root, "--run-id", "91"})
	copy(resume_tail[4:], grant[:])
	for round in 0 ..< 2 {
		rreq, rkind := parse_request("resume", resume_tail[:])
		if !testing.expect(t, rkind == .Ok && !rreq.pause_uncertain) {
			return
		}
		rbp: Bar_Ctx
		rout: Report
		rcode := execute(rreq, rec_platform(&rbp), context.allocator, &rout)
		if !testing.expectf(t, rout.kind == .View_Report, "round %d kind %v code %s", round, rout.kind, report_code(&rout)) {
			return
		}
		rv := rout.view
		testing.expect(t, rcode == 1 && rv.v2 && rv.paused && !rv.has_terminal)
		testing.expect(t, rv.revision == v.revision && rv.digest == v.digest && rv.used == v.used)
		testing.expect(t, rv.pending_count == 1 && rv.pending[0] == first)
		// No scheduling step ran. Nothing was reserved, dispatched or settled.
		testing.expect(t, rec_hits(&rbp, .After_Reserve) == 0 && rec_hits(&rbp, .After_Dispatch) == 0)
		testing.expect(t, rec_hits(&rbp, .After_Receipt_Commit) == 0 && rec_hits(&rbp, .After_Result_Sync) == 0)
			testing.expect_value(t, launches(count), 1)
	}

	// Status agrees, exits 0 and also leaves the history alone.
	sreq, skind := parse_request("status", {"--store", root, "--run-id", "91"})
	testing.expect(t, skind == .Ok)
	sbp: Bar_Ctx
	sout: Report
	scode := execute(sreq, rec_platform(&sbp), context.allocator, &sout)
	testing.expect(t, scode == 0 && sout.kind == .View_Report && sout.view.paused)
	testing.expect(t, sout.view.revision == v.revision && sout.view.digest == v.digest)
	testing.expect(t, sout.view.pending_count == 1 && sout.view.pending[0] == first)
}
