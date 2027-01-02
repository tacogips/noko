#+test
package runstore

import "base:builtin"
import "base:runtime"
import "core:testing"
import fc "../flowcore"
import rp "../reviewpersist"
import rs "../runstate"

@(private = "file")
PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
Blob :: struct {
	ref: rs.Ref,
	data: []u8,
}

@(private = "file")
Journal :: struct {
	plan: ^fc.Plan,
	cur, scratch: ^rs.Review_Workspace,
	header: rs.Review_Header,
	clock: u64,
	records: [dynamic]rs.Review_Record,
	blobs: [8]Blob,
	blob_n: int,
}

@(private = "file")
digest :: proc(n: u8) -> (d: [32]u8) {
	d[0] = n
	return
}

@(private = "file")
journal_new :: proc(t: ^testing.T, initial: rp.Target) -> (j: ^Journal, ok: bool) {
	plan, code := fc.plan_compile(transmute([]u8)string(PLAN), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if code != .None || plan == nil {return nil, false}
	j = new(Journal)
	j.plan = plan
	j.cur, j.scratch = new(rs.Review_Workspace), new(rs.Review_Workspace)
	j.header = {
		base = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 16, deadline_ms = 1000},
		steps = {1, 2, 3, 4}, contract = {0 = 3},
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL, device = 5, inode = 6,
		initial = initial,
	}
	ok = rs.review_create(j.cur, plan, j.header)
	testing.expect(t, ok)
	return j, ok
}

@(private = "file")
journal_free :: proc(j: ^Journal) {
	for i in 0..<j.blob_n {delete(j.blobs[i].data)}
	delete(j.records)
	free(j.cur)
	free(j.scratch)
	fc.plan_release(&j.plan)
	free(j)
}

@(private = "file")
put :: proc(j: ^Journal, data: []u8) -> rs.Ref {
	stored := make([]u8, len(data))
	copy(stored, data)
	ref := review_payload_ref(data)
	j.blobs[j.blob_n] = {ref = ref, data = stored}
	j.blob_n += 1
	return ref
}

@(private = "file")
read :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (n: int, status: Reason) {
	j := cast(^Journal)ctx
	for i in 0..<j.blob_n {
		blob := j.blobs[i]
		if blob.ref != ref {continue}
		if len(dst) < len(blob.data) {return 0, .Bad_Result}
		copy(dst, blob.data)
		return len(blob.data), .None
	}
	return 0, .Missing_Result
}

@(private = "file")
drive :: proc(j: ^Journal, c: rs.Review_Command) -> rs.Review_Decision {
	j.clock += 1
	d := rs.review_prepare(j.cur, j.plan, j.header.base.identity, j.cur.revision, {now_ms = j.clock}, c, j.scratch)
	if d.status == .Prepared {
		builtin.append(&j.records, d.record)
		j.cur, j.scratch = j.scratch, j.cur
	}
	return d
}

@(private = "file")
role :: proc(t: ^testing.T, j: ^Journal, verdict: fc.Review_Verdict, e: rs.Review_Evidence) {
	key := drive(j, {event = {op = .Reserve}}).record.issued
	testing.expect_value(t, drive(j, {event = {op = .Dispatch, key = key, claim = 1}}).status, rs.Status.Prepared)
	pending, content := j.cur.gate.pending, j.cur.gate.revision
	payload := encode_review_payload(pending, verdict, key, 1, content, e)
	c := rs.Review_Command{
		event = {op = .Complete, key = key, claim = 1, content = content, outcome = .Success, verdict = verdict},
		evidence = e, output = put(j, payload[:]),
	}
	testing.expect_value(t, drive(j, c).status, rs.Status.Prepared)
}

// Verify and then reject. A typed rejection stores a set tagged with blob_tag
// while the record names the destination.
@(private = "file")
script :: proc(t: ^testing.T, j: ^Journal, destination, blob_tag: rp.Target) {
	verify := rs.Review_Evidence{input = digest(1), tree = digest(20), proof = digest(21), gate = j.header.initial}
	role(t, j, .Passed, verify)
	findings := []rp.Finding{{rule = "r1", location = "a/one.odin", severity = .High, defect = "d1"}}
	set, sum, err := rp.canonical_set(findings)
	defer delete(set)
	testing.expect_value(t, err, rp.Finding_Error.None)
	reject := verify
	if destination == .Invalid {
		reject.findings, reject.findings_ref = sum, put(j, set)
	} else {
		blob := rp.tagged_set(blob_tag, set, context.allocator)
		defer delete(blob)
		reject.destination = destination
		reject.findings, reject.findings_ref = rp.target_set_digest(destination, set), put(j, blob)
	}
	role(t, j, .Rejected, reject)
}

@(private = "file")
replay :: proc(j: ^Journal, image: []u8, header: rs.Review_Header) -> (reason: Reason, view: rs.Review_View) {
	a, b := new(rs.Review_Workspace), new(rs.Review_Workspace)
	defer {
		free(a)
		free(b)
	}
	head, _, why := review_replay_image(image, header, j.plan, read, j, a, b)
	if why == .None {view, _ = rs.review_view(head)}
	return why, view
}

@(test)
target_image_replays_both_formats_without_changing_legacy_layout :: proc(t: ^testing.T) {
	for initial in ([3]rp.Target{.Invalid, .Design, .Implementation}) {
		j, ok := journal_new(t, initial)
		if !ok {return}
		defer journal_free(j)
		destination := rp.Target.Invalid
		if initial == .Design {destination = .Implementation}
		if initial == .Implementation {destination = .Design}
		script(t, j, destination, destination)
		image, built := encode_review_image(j.header, j.records[:])
		defer delete(image)
		testing.expect(t, built && len(image) == REVIEW_HEADER_BYTES + SEAL_BYTES + 6*REVIEW_FRAME_BYTES)
		testing.expect_value(t, classify_journal(image), Journal_Kind.Review)
		reason, view := replay(j, image, j.header)
		live, _ := rs.review_view(j.cur)
		testing.expect_value(t, reason, Reason.None)
		testing.expect(t, view == live && view.target == destination)

		typed := initial != .Invalid
		testing.expect_value(t, string(image[:8]), "NOKORVW2" if typed else "NOKORVW1")
		testing.expect_value(t, image[8], u8(2) if typed else u8(1))
		testing.expect_value(t, image[160], u8(4))
		testing.expect_value(t, image[162], u8(initial))
		for i in 0..<6 {
			frame := image[REVIEW_HEADER_BYTES + i*REVIEW_FRAME_BYTES:][:REVIEW_FRAME_BYTES]
			testing.expect_value(t, string(frame[:8]), "NOKORVR2" if typed else "NOKORVR1")
			testing.expect(t, (frame[12] != 0) == typed && frame[13] == 0)
		}
		testing.expect_value(t, string(image[len(image)-SEAL_BYTES:][:8]), "NOKORVE2" if typed else "NOKORVE1")
		payload := j.blobs[0].data
		testing.expect(t, payload[3] == (u8(2) if typed else u8(1)) && payload[6] == u8(initial) && payload[7] == 0)

		// The same records under another initial gate are a different journal.
		other := j.header
		other.initial = .Design if initial != .Design else .Invalid
		crossed, _ := replay(j, image, other)
		testing.expect_value(t, crossed, Reason.Identity_Mismatch)
		swapped, rebuilt := encode_review_image(other, j.records[:])
		if rebuilt {
			defer delete(swapped)
			mixed, _ := replay(j, swapped, other)
			testing.expect_value(t, mixed, Reason.Corrupt)
		}
	}
}

@(private = "file")
refusing_allocator :: proc(
	data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	if mode == .Free {return nil, nil}
	return nil, .Out_Of_Memory
}

// Verify, then reject with exactly these stored bytes and this set digest. The
// reference and the hash are always right, so only the inner checks can refuse.
@(private = "file")
reject_with :: proc(t: ^testing.T, j: ^Journal, set: []u8, sum: [32]u8) {
	verify := rs.Review_Evidence{input = digest(1), tree = digest(20), proof = digest(21), gate = j.header.initial}
	role(t, j, .Passed, verify)
	reject := verify
	reject.findings, reject.findings_ref = sum, put(j, set)
	role(t, j, .Rejected, reject)
}

@(test)
target_replay_collects_only_validated_finding_sets :: proc(t: ^testing.T) {
	findings := []rp.Finding{
		{rule = "r2", location = "b.odin", severity = .Low, defect = "second"},
		{rule = "r1", location = "a.odin", severity = .Critical, defect = "first"},
	}
	set, sum, err := rp.canonical_set(findings)
	defer delete(set)
	testing.expect_value(t, err, rp.Finding_Error.None)
	trailing := make([]u8, len(set) + 1)
	defer delete(trailing)
	copy(trailing, set)
	later, later_sum, later_err := rp.canonical_set({{rule = "r3", location = "c.odin", severity = .High, defect = "third"}})
	defer delete(later)
	testing.expect_value(t, later_err, rp.Finding_Error.None)

	// Wrong_Digest keeps a canonical set and a right reference. Twice and
	// Later_Missing reject a second time after a repair.
	Case :: enum {Good, Noncanonical, Missing, No_Memory, Wrong_Digest, Twice, Later_Missing}
	for which in Case {
		j, ok := journal_new(t, .Invalid)
		if !ok {return}
		defer journal_free(j)
		if which == .Noncanonical {
			reject_with(t, j, trailing, rp.set_digest(trailing))
		} else if which == .Wrong_Digest {
			reject_with(t, j, set, rp.set_digest(trailing))
		} else {
			reject_with(t, j, set, sum)
		}
		if which == .Twice || which == .Later_Missing {
			role(t, j, .Repaired, {input = digest(1), tree = digest(30)})
			verify := rs.Review_Evidence{input = digest(1), tree = digest(30), proof = digest(31)}
			role(t, j, .Passed, verify)
			reject := verify
			reject.findings, reject.findings_ref = later_sum, put(j, later)
			role(t, j, .Rejected, reject)
		}
		image, built := encode_review_image(j.header, j.records[:])
		defer delete(image)
		testing.expect(t, built)
		// The blobs are the verify payload, the set and the reject payload, then
		// the repair and verify payloads, the later set and its reject payload.
		if which == .Missing {j.blobs[1].ref = {}}
		if which == .Later_Missing {j.blobs[5].ref = {}}
		a, b := new(rs.Review_Workspace), new(rs.Review_Workspace)
		defer {
			free(a)
			free(b)
		}
		found := new(Review_Finding_Collector)
		defer free(found)
		found.allocator = context.allocator
		if which == .No_Memory {found.allocator = {procedure = refusing_allocator}}
		defer review_findings_release(found)
		_, _, why := review_replay_image(image, j.header, j.plan, read, j, a, b, found)
		switch which {
		case .Good:
			testing.expect_value(t, why, Reason.None)
			testing.expect_value(t, found.n, 1)
			if found.n == 1 && len(found.groups[0].rows) == 2 {
				rows := found.groups[0].rows
				testing.expect(t, rows[0] == findings[1] && rows[1] == findings[0])
				testing.expect_value(t, found.groups[0].ticket.serial, u32(2))
			} else {
				testing.expect(t, false, "expected one group of two rows")
			}
		case .Noncanonical:
			testing.expect_value(t, why, Reason.Bad_Result)
		case .Missing:
			testing.expect_value(t, why, Reason.Missing_Result)
		case .No_Memory:
			testing.expect_value(t, why, Reason.Limit)
			testing.expect(t, found.exhausted)
		case .Wrong_Digest:
			testing.expect_value(t, why, Reason.Bad_Result)
		case .Twice:
			testing.expect_value(t, why, Reason.None)
			testing.expect_value(t, found.n, 2)
			if found.n == 2 {
				testing.expect_value(t, found.groups[1].ticket.serial, u32(5))
				testing.expect(t, string(found.groups[1].set) == string(later))
			}
		case .Later_Missing:
			// The first group was collected and must not survive the refusal.
			testing.expect_value(t, why, Reason.Missing_Result)
		}
		if which != .Good && which != .Twice {testing.expect_value(t, found.n, 0)}
	}
}

@(test)
target_replay_rejects_a_set_with_the_wrong_tag :: proc(t: ^testing.T) {
	j, ok := journal_new(t, .Design)
	if !ok {return}
	defer journal_free(j)
	script(t, j, .Implementation, .Design)
	image, built := encode_review_image(j.header, j.records[:])
	defer delete(image)
	testing.expect(t, built)
	reason, _ := replay(j, image, j.header)
	testing.expect_value(t, reason, Reason.Bad_Result)
}
