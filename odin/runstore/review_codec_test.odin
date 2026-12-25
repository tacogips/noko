#+test
package runstore

import "base:builtin"
import "core:testing"
import fc "../flowcore"
import rp "../reviewpersist"
import rs "../runstate"

@(private = "file")
RV_PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

#assert(REVIEW_FRAME_BYTES == 14 + REVIEW_BODY_BYTES + 32)

@(private = "file")
Rv_Blob :: struct {
	ref: rs.Ref,
	data: []u8,
}

// The journal under test plus the blob store a reader resolves by reference.
@(private = "file")
Rv :: struct {
	plan: ^fc.Plan,
	cur, scratch: ^rs.Review_Workspace,
	header: rs.Review_Header,
	clock: u64,
	records: [dynamic]rs.Review_Record,
	blobs: [8]Rv_Blob,
	blob_n: int,
	damage: bool,
}

@(private = "file")
rv_digest :: proc(n: u8) -> (d: [32]u8) {
	d[0] = n
	return
}

@(private = "file")
rv_new :: proc(t: ^testing.T) -> (v: ^Rv, ok: bool) {
	plan, code := fc.plan_compile(transmute([]u8)string(RV_PLAN), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if code != .None || plan == nil {return nil, false}
	v = new(Rv)
	v.plan = plan
	v.cur, v.scratch = new(rs.Review_Workspace), new(rs.Review_Workspace)
	v.header = {
		base = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 16, deadline_ms = 1000},
		steps = {1, 2, 3, 4}, contract = {0 = 3},
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL, device = 5, inode = 6,
	}
	ok = rs.review_create(v.cur, plan, v.header)
	testing.expect(t, ok)
	return v, ok
}

@(private = "file")
rv_free :: proc(v: ^Rv) {
	for i in 0..<v.blob_n {delete(v.blobs[i].data)}
	delete(v.records)
	free(v.cur)
	free(v.scratch)
	fc.plan_release(&v.plan)
	free(v)
}

@(private = "file")
rv_put :: proc(v: ^Rv, data: []u8) -> rs.Ref {
	stored := make([]u8, len(data))
	copy(stored, data)
	ref := review_payload_ref(data)
	v.blobs[v.blob_n] = {ref = ref, data = stored}
	v.blob_n += 1
	return ref
}

@(private = "file")
rv_read :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (n: int, status: Reason) {
	v := cast(^Rv)ctx
	for i in 0..<v.blob_n {
		blob := v.blobs[i]
		if blob.ref != ref {continue}
		if len(dst) < len(blob.data) {return 0, .Bad_Result}
		copy(dst, blob.data)
		if v.damage {dst[0] ~= 1}
		return len(blob.data), .None
	}
	return 0, .Missing_Result
}

@(private = "file")
rv_drive :: proc(v: ^Rv, c: rs.Review_Command) -> rs.Review_Decision {
	v.clock += 1
	d := rs.review_prepare(v.cur, v.plan, v.header.base.identity, v.cur.revision, {now_ms = v.clock}, c, v.scratch)
	if d.status == .Prepared {
		builtin.append(&v.records, d.record)
		v.cur, v.scratch = v.scratch, v.cur
	}
	return d
}

// Complete one role. The durable payload and any finding set are stored by
// reference before the record that names them is prepared.
@(private = "file")
rv_complete :: proc(v: ^Rv, key: rs.Key, verdict: fc.Review_Verdict, e: rs.Review_Evidence, set: []u8) -> rs.Status {
	role, claim, content := v.cur.gate.pending, v.cur.conv.claim, v.cur.gate.revision
	payload := encode_review_payload(role, verdict, key, claim, content, e)
	out := rv_put(v, payload[:])
	if len(set) > 0 {rv_put(v, set)}
	c := rs.Review_Command{
		event = {op = .Complete, key = key, claim = claim, content = content, outcome = .Success, verdict = verdict},
		evidence = e, output = out,
	}
	return rv_drive(v, c).status
}

// Verify, a reservation that crosses a reopen, then a blocking rejection.
@(private = "file")
rv_script :: proc(t: ^testing.T, v: ^Rv) -> bool {
	d := rv_drive(v, {event = {op = .Reserve}})
	first := d.record.issued
	testing.expect_value(t, d.status, rs.Status.Prepared)
	testing.expect_value(t, rv_drive(v, {event = {op = .Dispatch, key = first, claim = 1}}).status, rs.Status.Prepared)
	verify := rs.Review_Evidence{input = rv_digest(1), tree = rv_digest(20), proof = rv_digest(21)}
	testing.expect_value(t, rv_complete(v, first, .Passed, verify, nil), rs.Status.Prepared)
	d = rv_drive(v, {event = {op = .Reserve}})
	testing.expect_value(t, d.status, rs.Status.Prepared)
	testing.expect_value(t, rv_drive(v, {event = {op = .Claim}}).status, rs.Status.Prepared)
	d = rv_drive(v, {event = {op = .Recover}})
	testing.expect_value(t, d.status, rs.Status.Prepared)
	second := d.record.issued
	testing.expect_value(t, rv_drive(v, {event = {op = .Dispatch, key = second, claim = 2}}).status, rs.Status.Prepared)
	findings := []rp.Finding{
		{rule = "r2", location = "b/two.odin", severity = .Low, defect = "d2"},
		{rule = "r1", location = "a/one.odin", severity = .High, defect = "d1"},
	}
	set, set_digest, err := rp.canonical_set(findings)
	defer delete(set)
	testing.expect_value(t, err, rp.Finding_Error.None)
	reject := verify
	reject.findings = set_digest
	reject.findings_ref = review_payload_ref(set)
	testing.expect_value(t, rv_complete(v, second, .Rejected, reject, set), rs.Status.Prepared)
	return len(v.records) == 8
}

@(private = "file")
rv_replay :: proc(v: ^Rv, image: []u8, header: rs.Review_Header, reader: Result_Reader) -> (reason: Reason, summary: Review_Summary, view: rs.Review_View) {
	a, b := new(rs.Review_Workspace), new(rs.Review_Workspace)
	defer {
		free(a)
		free(b)
	}
	head, info, why := review_replay_image(image, header, v.plan, reader, v, a, b)
	if why == .None {view, _ = rs.review_view(head)}
	return why, info, view
}

@(test)
review_image_replays_to_the_live_head :: proc(t: ^testing.T) {
	v, ok := rv_new(t)
	if !ok {return}
	defer rv_free(v)
	testing.expect(t, rv_script(t, v))
	image, built := encode_review_image(v.header, v.records[:])
	defer delete(image)
	testing.expect(t, built && len(image) == REVIEW_HEADER_BYTES + SEAL_BYTES + 8*REVIEW_FRAME_BYTES)
	testing.expect_value(t, classify_journal(image), Journal_Kind.Review)
	reason, summary, view := rv_replay(v, image, v.header, rv_read)
	live, _ := rs.review_view(v.cur)
	testing.expect_value(t, reason, Reason.None)
	testing.expect(t, view == live && summary.revision == 9 && summary.claim == 2 && summary.identity == v.header.base.identity)
	testing.expect(t, summary.digest != Digest{} && summary.terminal.cause == .None)
	// The same bytes always produce the same image.
	again, rebuilt := encode_review_image(v.header, v.records[:])
	defer delete(again)
	testing.expect(t, rebuilt && string(again) == string(image))
}

@(test)
review_and_ordinary_journals_reject_each_other :: proc(t: ^testing.T) {
	v, ok := rv_new(t)
	if !ok {return}
	defer rv_free(v)
	testing.expect(t, rv_script(t, v))
	image, built := encode_review_image(v.header, v.records[:])
	defer delete(image)
	testing.expect(t, built)
	_, decoded := decode_header(image[:HEADER_BYTES])
	testing.expect(t, !decoded)
	_, _, enveloped := validate_image_envelope(image, 1, Digest{})
	testing.expect(t, !enveloped)

	plain, plain_ok := encode_header({identity = v.header.base.identity, limit = 4, deadline_ms = 100})
	testing.expect(t, plain_ok)
	testing.expect_value(t, classify_journal(plain[:]), Journal_Kind.Ordinary)
	_, review_decoded := decode_review_header(plain[:])
	testing.expect(t, !review_decoded)
	reason, _, _ := rv_replay(v, plain[:], v.header, rv_read)
	testing.expect_value(t, reason, Reason.Corrupt)
	testing.expect_value(t, classify_journal(nil), Journal_Kind.Unknown)
}

@(test)
review_header_detects_every_flipped_byte_and_binding :: proc(t: ^testing.T) {
	v, ok := rv_new(t)
	if !ok {return}
	defer rv_free(v)
	head, built := encode_review_header(v.header)
	testing.expect(t, built)
	back, decoded := decode_review_header(head[:])
	testing.expect(t, decoded && back == v.header)
	for i in 0..<REVIEW_HEADER_BYTES {
		damaged := head
		damaged[i] ~= 1
		_, accepted := decode_review_header(damaged[:])
		testing.expectf(t, !accepted, "flip at %d accepted", i)
	}
	bad := v.header
	bad.max_equal = 3
	_, other := encode_review_header(bad)
	testing.expect(t, !other)
	bad = v.header
	bad.inode = 0
	_, other = encode_review_header(bad)
	testing.expect(t, !other)
	_, short := decode_review_header(head[:REVIEW_HEADER_BYTES-1])
	testing.expect(t, !short)
}

@(test)
review_frame_rejects_noncanonical_bytes :: proc(t: ^testing.T) {
	v, ok := rv_new(t)
	if !ok {return}
	defer rv_free(v)
	testing.expect(t, rv_script(t, v))
	previous := Digest{0 = 1}
	frame, _, framed := encode_review_frame(v.records[0], previous)
	testing.expect(t, framed)
	back, _, decoded := decode_review_frame(frame[:], previous)
	testing.expect(t, decoded && back == v.records[0])
	_, _, wrong_chain := decode_review_frame(frame[:], Digest{})
	testing.expect(t, !wrong_chain)
	edits := [?]struct{at: int, value: u8}{
		{8, 2},
		{10, 0},
		{12, 1},
		{14 + 96, 99},
		{14 + 488, 2},
	}
	for edit, i in edits {
		damaged := frame
		damaged[edit.at] = edit.value
		// Recompute the chain so only the field itself can be at fault.
		sum := review_chain(previous, damaged[:14+REVIEW_BODY_BYTES])
		copy(damaged[14+REVIEW_BODY_BYTES:], sum[:])
		_, _, accepted := decode_review_frame(damaged[:], previous)
		testing.expectf(t, !accepted, "edit %d accepted", i)
	}
	invalid := v.records[0]
	invalid.event.op = rs.Review_Op(77)
	_, _, encoded := encode_review_frame(invalid, previous)
	testing.expect(t, !encoded)
}

@(test)
review_replay_rejects_tampered_records_and_payloads :: proc(t: ^testing.T) {
	v, ok := rv_new(t)
	if !ok {return}
	defer rv_free(v)
	testing.expect(t, rv_script(t, v))
	count := len(v.records)
	want := [?]Reason{.Corrupt, .Corrupt, .Corrupt, .Bad_Result, .Bad_Result, .Missing_Result, .Corrupt}
	for kind in 0..<len(want) {
		copied := make([]rs.Review_Record, count)
		copy(copied, v.records[:])
		switch kind {
		case 0: copied[4].claim = 3
		case 1: copied[2].verified = !copied[2].verified
		case 2: copied[0], copied[1] = copied[1], copied[0]
		case 3: copied[7].evidence.findings[0] ~= 1
		case 4: copied[2].evidence.tree[0] ~= 1
		case 5: copied[7].closed.output.hash[0] ~= 1
		case 6: copied[5].claim = 1
		}
		image, built := encode_review_image(v.header, copied)
		testing.expectf(t, built, "tamper %d not encodable", kind)
		reason, _, _ := rv_replay(v, image, v.header, rv_read)
		testing.expectf(t, reason == want[kind], "tamper %d got %v want %v", kind, reason, want[kind])
		delete(image)
		delete(copied)
	}
}

@(test)
review_replay_checks_binding_reader_and_image_shape :: proc(t: ^testing.T) {
	v, ok := rv_new(t)
	if !ok {return}
	defer rv_free(v)
	testing.expect(t, rv_script(t, v))
	image, built := encode_review_image(v.header, v.records[:])
	defer delete(image)
	testing.expect(t, built)

	other := v.header
	other.contract[0] ~= 1
	reason, _, _ := rv_replay(v, image, other, rv_read)
	testing.expect_value(t, reason, Reason.Identity_Mismatch)
	reason, _, _ = rv_replay(v, image, v.header, nil)
	testing.expect_value(t, reason, Reason.Missing_Result)
	v.damage = true
	reason, _, _ = rv_replay(v, image, v.header, rv_read)
	testing.expect_value(t, reason, Reason.Bad_Result)
	v.damage = false

	reason, _, _ = rv_replay(v, image[:len(image)-1], v.header, rv_read)
	testing.expect_value(t, reason, Reason.Corrupt)
	longer := make([]u8, len(image) + 1)
	defer delete(longer)
	copy(longer, image)
	reason, _, _ = rv_replay(v, longer, v.header, rv_read)
	testing.expect_value(t, reason, Reason.Corrupt)
	for at in ([?]int{REVIEW_HEADER_BYTES + 20, REVIEW_HEADER_BYTES + 3*REVIEW_FRAME_BYTES + 500, len(image) - 5}) {
		damaged := make([]u8, len(image))
		copy(damaged, image)
		damaged[at] ~= 1
		reason, _, _ = rv_replay(v, damaged, v.header, rv_read)
		testing.expectf(t, reason == .Corrupt, "flip at %d gave %v", at, reason)
		delete(damaged)
	}
}

@(test)
review_image_reaches_a_terminal_only_at_its_end :: proc(t: ^testing.T) {
	v, ok := rv_new(t)
	if !ok {return}
	defer rv_free(v)
	testing.expect(t, rv_script(t, v))
	testing.expect_value(t, rv_drive(v, {event = {op = .Stop, reason = .Internal}}).status, rs.Status.Prepared)
	image, built := encode_review_image(v.header, v.records[:])
	defer delete(image)
	testing.expect(t, built)
	reason, summary, view := rv_replay(v, image, v.header, rv_read)
	testing.expect_value(t, reason, Reason.None)
	testing.expect(t, summary.terminal.cause == .Internal && view.visits == 1)
	// A record after a terminal is not a journal.
	extra := make([]rs.Review_Record, len(v.records) + 1)
	defer delete(extra)
	copy(extra, v.records[:])
	extra[len(v.records)] = v.records[len(v.records)-1]
	extra[len(v.records)].expected += 1
	extra[len(v.records)].revision += 1
	padded, encoded := encode_review_image(v.header, extra)
	defer delete(padded)
	testing.expect(t, encoded)
	reason, _, _ = rv_replay(v, padded, v.header, rv_read)
	testing.expect_value(t, reason, Reason.Corrupt)
}
