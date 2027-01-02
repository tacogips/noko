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
import sd "../sessiondiff"

// Confirmed reads of version two histories: keyed event rows and the shared
// binding, receipt and stream contract checks. Offline and synthetic. The
// end-to-end run lives in tests/run_reconcile/check.py.

@(private = "file")
rr_keyed :: proc(revision: u64, op: rs.Operation, serial: u32, attempt: u64, outcome := rs.Outcome.None, cause := rs.Cause.None) -> rs.Record {
	r := rs.Record{revision = revision, expected = revision - 1}
	r.event.op = op
	r.event.outcome = outcome
	r.event.key.ticket.serial = serial
	r.event.key.attempt = attempt
	r.terminal.cause = cause
	return r
}

@(test)
every_wait_loss_and_reconcile_record_is_one_keyed_row :: proc(t: ^testing.T) {
	acc: Page_Acc
	acc_init(&acc, 0, 8)
	acc_observe(&acc, 1, nil)
	records := [5]rs.Record{
		rr_keyed(2, .Park, 4, 6),
		rr_keyed(3, .Answer_True, 4, 6),
		rr_keyed(4, .Answer_False, 4, 6),
		rr_keyed(5, .Loss, 5, 7, .Lost),
		rr_keyed(6, .Reconcile, 5, 7, .Failed, .Failed),
	}
	// Two closures on one record never produce a second row.
	records[4].closed_count = 2
	for i in 0 ..< len(records) {
		acc_observe(&acc, u64(i) + 2, &records[i])
	}
	page, reason := acc_finish(&acc, 9, 6, true)
	testing.expect_value(t, reason, st.Reason.None)
	testing.expect_value(t, page.count, u32(5))
	for i in 0 ..< 5 {
		testing.expect(t, page.rows[i].has_key)
	}
	testing.expect_value(t, page.rows[0].serial, u32(4))
	testing.expect_value(t, page.rows[0].attempt, u64(6))
	testing.expect_value(t, page.rows[3].kind, rs.Operation.Loss)
	testing.expect_value(t, page.rows[3].outcome, rs.Outcome.Lost)
	testing.expect_value(t, page.rows[3].cause, rs.Cause.None)
	testing.expect_value(t, page.rows[4].kind, rs.Operation.Reconcile)
	testing.expect_value(t, page.rows[4].outcome, rs.Outcome.Failed)
	testing.expect_value(t, page.rows[4].cause, rs.Cause.Failed)
	testing.expect_value(t, page.rows[4].serial, u32(5))
	testing.expect_value(t, page.rows[4].attempt, u64(7))
	storage: [1 << 12]u8
	b := Builder{buf = storage[:], ok = true}
	format_event_page(&b, &page)
	testing.expect(t, b.ok)
	text := string(b.buf[:b.n])
	testing.expect(t, rr_has(text, "\"kind\":\"park\""))
	testing.expect(t, rr_has(text, "\"kind\":\"answer_true\""))
	testing.expect(t, rr_has(text, "\"kind\":\"answer_false\""))
	testing.expect(t, rr_has(text, "\"kind\":\"loss\""))
	testing.expect(t, rr_has(text, "\"kind\":\"reconcile\""))
	testing.expect(t, rr_has(text, "\"outcome\":\"lost\""))

	// Single record pages concatenate to the whole stream, then end empty.
	got := 0
	after := u64(0)
	for {
		one: Page_Acc
		acc_init(&one, after, 1)
		acc_observe(&one, 1, nil)
		for i in 0 ..< len(records) {
			acc_observe(&one, u64(i) + 2, &records[i])
		}
		p, pr := acc_finish(&one, 9, 6, true)
		testing.expect_value(t, pr, st.Reason.None)
		if p.count == 0 {break}
		testing.expect_value(t, p.rows[0].revision, u64(got) + 2)
		got += 1
		after = p.next_after
	}
	testing.expect_value(t, got, 5)
}

@(private = "file")
rr_has :: proc(hay, needle: string) -> bool {
	if len(needle) > len(hay) {return false}
	for i in 0 ..= len(hay) - len(needle) {
		if hay[i:i + len(needle)] == needle {return true}
	}
	return false
}

@(private = "file")
pair_fixture :: proc(magic: string, contract: st.Contract) -> (binding: [BINDING_BYTES]u8, receipt: [RECEIPT_BYTES]u8, ok: bool) {
	boot := arr16(3)
	fp := arr32(4)
	id := test_key().identity
	header := rs.Header{identity = id, limit = 10, start_ms = 1000, deadline_ms = 100000}
	header.identity.policy = policy_digest(fp, boot, header.limit, header.start_ms, header.deadline_ms, header.stall_ms)
	binding, ok = build_binding_magic(magic, header, boot, fp, contract)
	if !ok {return}
	receipt, ok = encode_receipt(Receipt_Data{binding = binding, revision = 1, chain = arr32(5), run_id = header.identity.run_id})
	return
}

@(test)
shared_pair_check_reports_the_authenticated_contract :: proc(t: ^testing.T) {
	for contract in ([2]st.Contract{.V1, .V2}) {
		binding, receipt, ok := pair_fixture(BINDING_MAGIC, contract)
		testing.expect(t, ok)
		_, _, _, _, got, valid := session_pair_valid(&binding, &receipt, 7)
		testing.expect(t, valid)
		testing.expect_value(t, got, contract)
		// A mismatched requested ID is refused.
		_, _, _, _, _, wrong := session_pair_valid(&binding, &receipt, 8)
		testing.expect(t, !wrong)
	}
}

@(test)
version_two_never_pairs_with_model_or_profile_bindings :: proc(t: ^testing.T) {
	for magic in ([2]string{BINDING_MAGIC_V2, BINDING_MAGIC_V3}) {
		binding, receipt, ok := pair_fixture(magic, .V2)
		testing.expect(t, ok)
		_, _, _, _, _, valid := session_pair_valid(&binding, &receipt, 7)
		testing.expect(t, !valid)
		// The same bindings keep working under the version one contract.
		b1, r1, ok1 := pair_fixture(magic, .V1)
		testing.expect(t, ok1)
		_, _, _, _, c1, valid1 := session_pair_valid(&b1, &r1, 7)
		testing.expect(t, valid1)
		testing.expect_value(t, c1, st.Contract.V1)
	}
}

@(test)
stream_contract_must_match_the_binding :: proc(t: ^testing.T) {
	binding, receipt, ok := pair_fixture(BINDING_MAGIC, .V2)
	testing.expect(t, ok)
	data, header, _, _, contract, valid := session_pair_valid(&binding, &receipt, 7)
	testing.expect(t, valid)
	_ = data
	summary := st.Summary{identity = header.identity, revision = 1, digest = arr32(5), contract = contract}
	testing.expect(t, session_stream_matches(header, summary, header, Receipt_Data{revision = 1, chain = arr32(5)}, contract))
	summary.contract = .V1
	testing.expect(t, !session_stream_matches(header, summary, header, Receipt_Data{revision = 1, chain = arr32(5)}, contract))
}

@(private = "file")
monitored_pair :: proc(contract: st.Contract) -> (binding: [BINDING_BYTES]u8, receipt: [RECEIPT_BYTES]u8, ok: bool) {
	boot := arr16(3)
	fp := arr32(4)
	header := rs.Header{identity = test_key().identity, limit = 10, start_ms = 1000, deadline_ms = 100000, stall_ms = 500, monitored = true}
	header.identity.policy = policy_digest(fp, boot, header.limit, header.start_ms, header.deadline_ms, header.stall_ms)
	binding, ok = build_binding_magic(BINDING_MAGIC_V4, header, boot, fp, contract)
	if !ok {return}
	receipt, ok = encode_receipt(Receipt_Data{binding = binding, revision = 1, chain = arr32(5), run_id = header.identity.run_id})
	return
}

// The monitored committed reader is version one only. Its pair checks as V1
// and is refused as V2. Nothing is reinterpreted and no output is produced.
@(test)
monitored_pairs_are_version_one_only :: proc(t: ^testing.T) {
	binding, receipt, ok := monitored_pair(.V1)
	testing.expect(t, ok)
	if ok {
		_, header, _, _, contract, valid := session_pair_valid(&binding, &receipt, 7)
		testing.expect(t, valid)
		testing.expect(t, header.monitored)
		testing.expect_value(t, contract, st.Contract.V1)
	}
	// A monitored header cannot even be framed as version two, so no such
	// binding exists. Hand-assembled NOKOHST4 bytes over a version two
	// header are refused by every admission path with zero output. The contract
	// decoder reads the envelope only and is not an admission check.
	_, _, ok2 := monitored_pair(.V2)
	testing.expect(t, !ok2)
	plain, plain_receipt, okp := pair_fixture(BINDING_MAGIC, .V2)
	testing.expect(t, okp)
	forged := plain
	copy(forged[:8], BINDING_MAGIC_V4)
	digest := sha256(forged[:200])
	copy(forged[200:], digest[:])
	_, okr := encode_receipt(Receipt_Data{binding = forged, revision = 1, chain = arr32(5), run_id = 7})
	testing.expect(t, !okr)
	_, _, _, _, any_ok := decode_binding_any(forged[:])
	testing.expect(t, !any_ok)
	_, info_ok := decode_binding_info(forged[:])
	testing.expect(t, !info_ok)

	// Frame the forged binding by hand with a valid outer digest. The same
	// framing of the plain binding reproduces its admitted receipt.
	testing.expect(t, rr_reframe(plain_receipt, plain) == plain_receipt)
	framed := rr_reframe(plain_receipt, forged)
	decoded, decoded_ok := decode_receipt(framed[:])
	testing.expect(t, !decoded_ok)
	testing.expect(t, decoded == Receipt_Data{})
	got, _, _, _, _, valid2 := session_pair_valid(&forged, &framed, 7)
	testing.expect(t, !valid2)
	testing.expect(t, got == Receipt_Data{})
}

// Replace the binding of a framed receipt and seal the outer digest again.
@(private = "file")
rr_reframe :: proc(receipt: [RECEIPT_BYTES]u8, binding: [BINDING_BYTES]u8) -> [RECEIPT_BYTES]u8 {
	out, bytes := receipt, binding
	body :: RECEIPT_BYTES - 32
	copy(out[8:8 + BINDING_BYTES], bytes[:])
	digest := sha256(out[:body])
	copy(out[body:], digest[:])
	return out
}

// The stream contract must equal the binding contract in both directions.
@(test)
cross_contract_streams_are_refused_both_ways :: proc(t: ^testing.T) {
	for contract in ([2]st.Contract{.V1, .V2}) {
		binding, receipt, ok := pair_fixture(BINDING_MAGIC, contract)
		testing.expect(t, ok)
		data, header, _, _, got, valid := session_pair_valid(&binding, &receipt, 7)
		testing.expect(t, valid)
		other := st.Contract.V2 if contract == .V1 else st.Contract.V1
		summary := st.Summary{identity = header.identity, revision = 1, digest = arr32(5), contract = contract}
		testing.expect(t, session_stream_matches(header, summary, header, data, got))
		summary.contract = other
		testing.expect(t, !session_stream_matches(header, summary, header, data, got))
		summary.contract = contract
		testing.expect(t, !session_stream_matches(header, summary, header, data, other))
	}
}

// A version one monitored page reads Replace_Reserve as a plain keyless row.
// The checked fold refuses Replace_Reserve, and in version one also
// Reconcile and Loss, and never produces a projection afterwards.
@(test)
replace_reserve_rows_and_fold_refusals :: proc(t: ^testing.T) {
	acc: Page_Acc
	acc_init(&acc, 0, 8)
	acc_observe(&acc, 1, nil)
	r := rr_keyed(2, .Replace_Reserve, 4, 6)
	acc_observe(&acc, 2, &r)
	page, reason := acc_finish(&acc, 9, 2, true)
	testing.expect_value(t, reason, st.Reason.None)
	testing.expect_value(t, page.count, u32(1))
	testing.expect_value(t, page.rows[0].kind, rs.Operation.Replace_Reserve)
	testing.expect(t, !page.rows[0].has_key)

	header := rs.Header{identity = test_key().identity, limit = 10, start_ms = 1000, deadline_ms = 100000}
	for op in ([]rs.Operation{.Replace_Reserve, .Reconcile, .Loss}) {
		for v2 in ([]bool{false, true}) {
			if v2 && op != .Replace_Reserve {continue}
			f: sd.Fold
			testing.expect(t, sd.fold_init_contract(&f, header, sd.Policy{limit = header.limit, deadline_ms = header.deadline_ms}, v2))
			testing.expect(t, sd.fold_step(&f, 1, nil))
			rec := rs.Record{revision = 2, expected = 1, identity = header.identity}
			rec.event.op = op
			testing.expect(t, !sd.fold_step(&f, 2, &rec))
			_, folded := sd.fold_finish(&f, rs.Terminal{}, 2)
			testing.expect(t, !folded)
		}
	}
}

// ---- Real committed reader over real stores -------------------------------

@(private = "file")
rt_run :: proc(tail: []string, snapshot: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot) -> Report {
	cap: Cap2
	req, kind := parse_request("run", tail)
	out: Report
	if kind != .Ok {return out}
	_ = execute(req, pd_platform(&cap, snapshot), context.allocator, &out)
	return out
}

@(private = "file")
rt_events_kinds :: proc(t: ^testing.T, root: string, id: u64) -> (kinds: [32]rs.Operation, n: int, ok: bool) {
	page := new(Event_Page)
	defer free(page)
	got, reason := session_events(root, id, 0, SESSION_EVENTS_MAX_LIMIT)
	page^ = got
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	for i in 0 ..< int(page.count) {
		if n < len(kinds) {
			kinds[n] = page.rows[i].kind
			n += 1
		}
	}
	return kinds, n, true
}

@(private = "file")
rt_hex :: proc(v: [32]u8) -> string {
	digits := "0123456789abcdef"
	b: [64]u8
	for x, i in v {
		b[2 * i] = digits[x >> 4]
		b[2 * i + 1] = digits[x & 15]
	}
	return strings.clone(string(b[:]), context.temp_allocator)
}

@(private = "file")
rt_u64 :: proc(v: u64) -> string {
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

// Rewrite the host binding and receipt in place so they authenticate the
// other framing contract while the committed stream bytes stay untouched.
@(private = "file")
rt_swap_contract :: proc(t: ^testing.T, root: string, id: u64) -> bool {
	hex := id_hex(id)
	dir := strings.concatenate({root, "/h-", string(hex[:])}, context.temp_allocator)
	bpath := strings.concatenate({dir, "/binding"}, context.temp_allocator)
	rpath := strings.concatenate({dir, "/receipt"}, context.temp_allocator)
	braw, berr := os.read_entire_file(bpath, context.temp_allocator)
	rraw, rerr := os.read_entire_file(rpath, context.temp_allocator)
	if !testing.expect(t, berr == nil && rerr == nil) {return false}
	header, boot, fp, contract, ok := decode_binding_contract(braw)
	old, rok := decode_receipt(rraw)
	if !testing.expect(t, ok && rok) {return false}
	other := st.Contract.V2 if contract == .V1 else st.Contract.V1
	binding, bok := build_binding_magic(string(braw[:8]), header, boot, fp, other)
	if !testing.expect(t, bok) {return false}
	old.binding = binding
	receipt, eok := encode_receipt(old)
	if !testing.expect(t, eok) {return false}
	paths := [2]string{bpath, rpath}
	datas := [2][]u8{binding[:], receipt[:]}
	for i in 0 ..< 2 {
		c := strings.clone_to_cstring(paths[i], context.temp_allocator)
		info: posix.stat_t
		if !testing.expect_value(t, posix.stat(c, &info), posix.result.OK) {return false}
		mode := info.st_mode - posix.S_IFMT
		_ = posix.chmod(c, {.IRUSR, .IWUSR})
		werr := os.write_entire_file(paths[i], datas[i])
		_ = posix.chmod(c, mode)
		if !testing.expect(t, werr == nil) {return false}
	}
	return true
}

// A real monitored version one store read by the committed reader that
// bypasses the checked fold (it may carry Replace_Reserve). Status and events
// both succeed and the binding is authenticated as version one.
@(test)
real_monitored_v1_store_reads_through_the_committed_reader :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-rr-mon-XXXXXX")
	args := pd_run_args(root, "93")
	tail: [22]string
	copy(tail[:21], args[:])
	tail[21] = "wf.json"
	out := rt_run(tail[:], pd_agent_snapshot)
	if !testing.expect(t, out.kind == .View_Report && out.view.has_terminal) {return}
	receipt, reason := session_read(root, 93)
	testing.expect_value(t, reason, st.Reason.None)
	testing.expect_value(t, receipt.revision, out.view.revision)
	// A monitored read builds no fold, so refusing that allocation changes nothing.
	refuse: Fold_Refusal
	previous := context.allocator
	context.allocator = fold_refusing_allocator(&refuse)
	bare, bare_reason := session_read(root, 93)
	context.allocator = previous
	testing.expect(t, bare_reason == .None && bare == receipt && refuse.refused == 0)
	_, n, ok := rt_events_kinds(t, root, 93)
	testing.expect(t, ok && n > 0)
	header, _, _, contract, dok := decode_binding_contract(receipt.binding[:])
	testing.expect(t, dok && header.monitored)
	testing.expect_value(t, contract, st.Contract.V1)
	miss, mreason := session_read(root, 94)
	testing.expect(t, mreason != .None && miss == Receipt_Data{})
}

// An ordinary version one run rewritten to claim version two framing is
// refused with no receipt and no event rows.
@(test)
real_v1_store_with_v2_binding_is_refused_with_no_output :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-rr-v1-XXXXXX")
	out := rt_run({"--store", root, "--run-id", "95", "wf.json"}, bar_snapshot)
	if !testing.expect(t, out.kind == .View_Report && out.view.has_terminal) {return}
	r, reason := session_read(root, 95)
	testing.expect(t, reason == .None && r.revision == out.view.revision)
	if !rt_swap_contract(t, root, 95) {return}
	got, greason := session_read(root, 95)
	testing.expect(t, greason != .None)
	testing.expect(t, got == Receipt_Data{})
	page := new(Event_Page)
	defer free(page)
	p, preason := session_events(root, 95, 0, 8)
	page^ = p
	testing.expect(t, preason != .None)
	testing.expect(t, page.count == 0 && page.head_revision == 0 && !page.has_more)
}

// A real version two run with a lost effect, then its reconciliation. Loss
// and Reconcile are read through the checked fold and listed as rows. A
// binding rewritten to version one is then refused with no output.
@(test)
real_v2_store_reads_loss_and_reconcile_and_refuses_swap :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-rr-v2-XXXXXX")
	btmpl: [posix.PATH_MAX + 1]u8
	bin := fixture_store(t, &btmpl, "/rh-rr-v2-bin-XXXXXX")
	exe := strings.concatenate({bin, "/claude"}, context.temp_allocator)
	exec := strings.clone_to_cstring(exe, context.temp_allocator)
	binc := strings.clone_to_cstring(bin, context.temp_allocator)
	defer {
		posix.unlink(exec)
		posix.rmdir(binc)
	}
	script := "#!/bin/sh\nexit 0\n"
	if !testing.expect(t, os.write_entire_file(exe, transmute([]u8)script) == nil) {return}
	if !testing.expect_value(t, posix.chmod(exec, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK) {return}
	grant := [?]string{"--authorize-launch", "--claude", exe, "--workdir", "/tmp", "--home", "/tmp", "--model", "m-1"}
	run_tail: [15]string
	copy(run_tail[:6], []string{"--store", root, "--run-id", "96", "--pause-uncertain", "--authorize-launch"})
	copy(run_tail[6:], grant[1:])
	run_tail[14] = "wf.json"
	req, kind := parse_request("run", run_tail[:])
	if !testing.expect(t, kind == .Ok) {return}
	bp: Bar_Ctx
	out: Report
	_ = execute(req, rec_platform(&bp), context.allocator, &out)
	if !testing.expect(t, out.kind == .View_Report && out.view.v2 && out.view.paused && out.view.pending_count == 1) {return}
	v := out.view
	first := v.pending[0]

	kinds, n, ok := rt_events_kinds(t, root, 96)
	testing.expect(t, ok)
	saw_loss := false
	for i in 0 ..< n {saw_loss ||= kinds[i] == .Loss}
	testing.expect(t, saw_loss)

	rec_tail: [24]string
	copy(rec_tail[:15], []string{
		"--store", root, "--run-id", "96", "--revision", rt_u64(v.revision), "--digest", rt_hex(v.digest),
		"--operation", rt_hex(first.item.id), "--dispatch-revision", rt_u64(first.item.dispatch_revision),
		"--dispatch-digest", rt_hex(first.digest), "--confirm-failure",
	})
	copy(rec_tail[15:], grant[:])
	rreq, rkind := parse_request("reconcile", rec_tail[:])
	if !testing.expect(t, rkind == .Ok) {return}
	rbp: Bar_Ctx
	rout: Report
	_ = execute(rreq, rec_platform(&rbp), context.allocator, &rout)
	if !testing.expectf(t, rout.kind == .View_Report, "reconcile kind %v code %s", rout.kind, report_code(&rout)) {return}

	receipt, reason := session_read(root, 96)
	testing.expect_value(t, reason, st.Reason.None)
	testing.expect_value(t, receipt.revision, rout.view.revision)
	kinds, n, ok = rt_events_kinds(t, root, 96)
	testing.expect(t, ok)
	saw_loss = false
	saw_reconcile := false
	for i in 0 ..< n {
		saw_loss ||= kinds[i] == .Loss
		saw_reconcile ||= kinds[i] == .Reconcile
	}
	testing.expect(t, saw_loss && saw_reconcile)

	if !rt_swap_contract(t, root, 96) {return}
	got, greason := session_read(root, 96)
	testing.expect(t, greason != .None && got == Receipt_Data{})
	page := new(Event_Page)
	defer free(page)
	p, preason := session_events(root, 96, 0, 8)
	page^ = p
	testing.expect(t, preason != .None && page.count == 0 && page.head_revision == 0)
}
