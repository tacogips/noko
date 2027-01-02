#+build darwin
#+test
package runhost

// Focused host tests for the child reservation family. The store-backed cases
// drive the real coordinator, the real runstore and the real confirmed read
// with injected clock and capture. Process level discovery lives elsewhere.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import ss "../sessionsnapshot"
import sv "../sessionview"

@(private="file")
PARENT_DOC :: `{"format":"noko-local-v1","id":"parent","entryStepId":"a","nodes":[{"id":"lit","kind":"literal","text":"seed"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"lit"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}},{"fromStepId":"b","target":{"kind":"local","toStepId":"c"}}]}`
@(private="file")
CHILD_OK_DOC :: `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"lit","kind":"literal","text":"child-sink"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"lit"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`
@(private="file")
CHILD_FAIL_DOC :: `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"f","kind":"fail"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"f"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`
@(private="file")
SAME_ID_DOC :: `{"format":"noko-local-v1","id":"parent","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"lit","kind":"literal","text":"child-sink"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"lit"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`

@(private="file")
Fam_Ctx :: struct {
	cap:          Cap2,
	parent_doc:   string,
	child_doc:    string,
	// Checked releases; release fail_at (one based) reports failure.
	count: st.Release_Count,
}

@(private="file")
fam_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	return cap2_write(&(^Fam_Ctx)(ctx).cap, stream, data)
}

// The path names the document. "child" selects the child, anything else the parent.
@(private="file")
fam_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	c := (^Fam_Ctx)(ctx)
	doc := c.child_doc if path == "child" else c.parent_doc
	buf, err := make([]u8, len(doc), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(buf, doc)
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private="file")
fam_platform :: proc(c: ^Fam_Ctx) -> Platform {
	return {
		ctx = c, write = fam_write, snapshot = fam_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		release_probe = {count = &c.count},
	}
}

@(private="file")
fam_run :: proc(c: ^Fam_Ctx, argv: []string) -> int {
	verb := argv[0]
	req, kind := parse_family_request(verb, argv[1:])
	if kind != .Ok {return -1}
	c.cap.out_n, c.cap.err_n = 0, 0
	return family_execute(req, fam_platform(c), context.allocator)
}

@(private="file")
fam_stdout :: proc(c: ^Fam_Ctx) -> string {
	return string(c.cap.out_buf[:c.cap.out_n])
}

@(test)
family_parse_is_closed :: proc(t: ^testing.T) {
	req, kind := parse_family_request("run-child", {"--store", "/tmp/s", "--run-id", "7", "p.json", "c.json"})
	testing.expect(t, kind == .Ok && req.run_id == 7 && req.parent == "p.json" && req.child == "c.json" &&
		req.max_steps == fr.MAX_BUDGET && req.deadline_ms == fr.DEFAULT_DEADLINE_MS)
	req, kind = parse_family_request("run-child", {"--store", "/tmp/s", "--run-id", "7", "--deadline-ms", "900", "--max-steps", "6", "p", "c"})
	testing.expect(t, kind == .Ok && req.max_steps == 6 && req.deadline_ms == 900)
	_, kind = parse_family_request("run-child", {"--help"})
	testing.expect(t, kind == .Help)
	bad := [?][]string{
		{"--store", "/tmp/s", "--run-id", "7", "p"},
		{"--store", "/tmp/s", "--run-id", "7", "p", "c", "x"},
		{"--store", "/tmp/s", "--run-id", "7", "--max-steps", "0", "p", "c"},
		{"--store", "/tmp/s", "--run-id", "7", "--max-steps", "257", "p", "c"},
		{"--store", "/tmp/s", "--run-id", "7", "--max-steps", "6", "--max-steps", "6", "p", "c"},
		{"--store", "/tmp/s", "--run-id", "7", "--deadline-ms", "86399001", "p", "c"},
		{"--store", "/tmp/s", "--run-id", "07", "p", "c"},
		{"--store", "relative", "--run-id", "7", "p", "c"},
		{"--store", "/tmp/s", "--run-id", "7", "-p", "c"},
	}
	for tail in bad {
		_, kind = parse_family_request("run-child", tail)
		testing.expect(t, kind == .Usage)
	}
	for verb in ([2]string{"resume-child", "cancel-child"}) {
		req, kind = parse_family_request(verb, {"--store", "/tmp/s", "--run-id", "9"})
		testing.expect(t, kind == .Ok && req.run_id == 9)
		_, kind = parse_family_request(verb, {"--store", "/tmp/s", "--run-id", "9", "--max-steps", "3"})
		testing.expect(t, kind == .Usage)
		_, kind = parse_family_request(verb, {"--store", "/tmp/s", "--run-id", "9", "p"})
		testing.expect(t, kind == .Usage)
	}
	_, kind = parse_family_request("run-children", {"--help"})
	testing.expect(t, kind == .Usage)
}

@(test)
family_workflow_ids_are_top_level :: proc(t: ^testing.T) {
	id, ok := workflow_id_of(transmute([]u8)string(PARENT_DOC))
	testing.expect(t, ok && string(id) == "parent")
	testing.expect(t, family_ids_differ(transmute([]u8)string(PARENT_DOC), transmute([]u8)string(CHILD_OK_DOC)))
	testing.expect(t, !family_ids_differ(transmute([]u8)string(PARENT_DOC), transmute([]u8)string(SAME_ID_DOC)))
	_, ok = workflow_id_of(transmute([]u8)string(`{"nodes":[{"id":"x"}]}`))
	testing.expect(t, !ok)
}

@(private="file")
fam_header :: proc() -> st.Family_Image_Header {
	input := ref_of(transmute([]u8)string("seed"))
	pins := st.Family_Pins{device = 3, inode = 4, boot = 5, policy_version = st.FAMILY_POLICY_VERSION, parent_length = 100, child_length = 90}
	return family_bind(7, transmute([]u8)string(PARENT_DOC), transmute([]u8)string(CHILD_OK_DOC), input, 1, 6, 1000, 2000, pins)
}

@(test)
family_receipt_is_canonical :: proc(t: ^testing.T) {
	header := fam_header()
	encoded, ok := st.encode_family_header(header)
	testing.expect(t, ok)
	r := Family_Receipt{binding = encoded, revision = 4, chain = arr32(9), phase = .Started}
	bytes, enc_ok := encode_family_receipt(r)
	testing.expect(t, enc_ok)
	back, dec_ok := decode_family_receipt(bytes[:])
	testing.expect(t, dec_ok && back == r)
	// Every single byte change is rejected.
	for i in 0 ..< len(bytes) {
		mutated := bytes
		mutated[i] ~= 1
		_, accepted := decode_family_receipt(mutated[:])
		testing.expect(t, !accepted)
	}
	_, short := decode_family_receipt(bytes[:len(bytes) - 1])
	testing.expect(t, !short)
	// A terminal for another identity is not encodable.
	r.terminal = {cause = .Failed, identity = {run_id = 8}}
	_, enc_ok = encode_family_receipt(r)
	testing.expect(t, !enc_ok)
	r.terminal, r.revision = {}, 0
	_, enc_ok = encode_family_receipt(r)
	testing.expect(t, !enc_ok)
}

@(test)
family_rows_render_bounded_and_explicit :: proc(t: ^testing.T) {
	row := Family_Row{
		family = true, id = 7, revision = 5, digest = arr32(1), definition = arr32(2), child_definition = arr32(3),
		terminal = .None, link = {phase = .Reserved, key = {attempt = 2}, ordinal = 1},
	}
	buf: [FAMILY_OUTPUT_BYTES]u8
	n, ok := render_family_rows(buf[:], row, false)
	text := string(buf[:n])
	testing.expect(t, ok && strings.has_suffix(text, "\n") && strings.has_prefix(text, "root sessionId=7 revision=5 digest=01"))
	testing.expect(t, strings.contains(text, "link=reserved terminal=-\nchild sessionId=7 ordinal=1 parent=7 definition=03"))
	testing.expect(t, strings.contains(text, "attempt=2 phase=reserved terminal=-\n"))
	n, ok = render_family_rows(buf[:], row, true)
	json := string(buf[:n])
	testing.expect(t, ok && strings.has_prefix(json, "{\"rows\":[{\"sessionId\":\"7\",\"role\":\"root\"") && strings.has_suffix(json, "}]}\n"))
	testing.expect(t, strings.contains(json, "\"terminal\":null"))
	// A singleton and a family without a call show one row.
	row.family = false
	n, ok = render_family_rows(buf[:], row, true)
	testing.expect(t, ok && !strings.contains(string(buf[:n]), "\"child\"") && strings.contains(string(buf[:n]), "\"link\":null"))
	row.family, row.link = true, {}
	n, ok = render_family_rows(buf[:], row, true)
	testing.expect(t, ok && !strings.contains(string(buf[:n]), "\"child\"") && strings.contains(string(buf[:n]), "\"link\":\"none\""))
	small: [16]u8
	_, ok = render_family_rows(small[:], row, true)
	testing.expect(t, !ok)
}

@(private="file")
fam_store :: proc(t: ^testing.T, tmpl: ^[posix.PATH_MAX + 1]u8) -> string {
	return fixture_store(t, tmpl, "/rh-family-XXXXXX")
}

@(test)
family_run_reads_back_consumed_success :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fam_store(t, &tmpl)
	c := new(Fam_Ctx)
	defer free(c)
	c.parent_doc, c.child_doc = PARENT_DOC, CHILD_OK_DOC
	code := fam_run(c, {"run-child", "--store", root, "--run-id", "7", "--max-steps", "6", "parent", "child"})
	testing.expect(t, code == 0)
	out := fam_stdout(c)
	testing.expect(t, strings.contains(out, "\"link\":\"consumed\""))
	testing.expect(t, strings.contains(out, "\"terminal\":\"succeeded\""))
	testing.expect(t, strings.contains(out, "\"phase\":\"consumed\""))
	// The child ordinal is independent and starts at 1.
	testing.expect(t, strings.contains(out, "\"ordinal\":\"1\""))
	// The link stores the PARENT reservation: the literal step is parent
	// reservation 1 and the call is parent reservation 2.
	testing.expect(t, strings.contains(out, "\"attempt\":\"2\""))
	testing.expect(t, !strings.contains(out, "\"attempt\":\"1\""))
	// Confirmed read agrees with the live report and exposes no payload bytes.
	row, reason := family_read(root, 7)
	testing.expect(t, reason == .None)
	testing.expect(t, row.family)
	testing.expect(t, row.link.phase == .Consumed)
	testing.expect(t, row.terminal == .Succeeded)
	testing.expect(t, row.link.cause == .Succeeded)
	testing.expect(t, row.link.ordinal == 1)
	testing.expect(t, row.link.key.attempt == 2)
	testing.expect(t, row.link.key.ticket.serial == 2)
	testing.expect(t, !strings.contains(out, "child-sink") && !strings.contains(out, "seed"))
	// Resume of a settled run changes nothing and reports the same view.
	before := strings.clone(out, context.temp_allocator)
	code = fam_run(c, {"resume-child", "--store", root, "--run-id", "7"})
	testing.expect(t, code == 0 && fam_stdout(c) == before)
	// A terminal run cannot be cancelled.
	code = fam_run(c, {"cancel-child", "--store", root, "--run-id", "7"})
	testing.expect(t, code == 1)
	again, again_reason := family_read(root, 7)
	testing.expect(t, again_reason == .None && again == row)
	// A repeated run id is refused before any write.
	code = fam_run(c, {"run-child", "--store", root, "--run-id", "7", "parent", "child"})
	testing.expect(t, code == 1 && strings.contains(string(c.cap.err_buf[:c.cap.err_n]), "stale"))
}

@(test)
family_credit_five_stops_and_six_succeeds :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fam_store(t, &tmpl)
	c := new(Fam_Ctx)
	defer free(c)
	c.parent_doc, c.child_doc = PARENT_DOC, CHILD_OK_DOC
	code := fam_run(c, {"run-child", "--store", root, "--run-id", "5", "--max-steps", "5", "parent", "child"})
	testing.expect(t, code == 1)
	row, reason := family_read(root, 5)
	testing.expect(t, reason == .None && row.family && row.terminal == .Step_Limit && row.link.phase == .Consumed)
	code = fam_run(c, {"run-child", "--store", root, "--run-id", "6", "--max-steps", "6", "parent", "child"})
	testing.expect(t, code == 0)
	row, reason = family_read(root, 6)
	testing.expect(t, reason == .None && row.terminal == .Succeeded)
	// One unit fewer than the child start leaves a stopped root with no child.
	code = fam_run(c, {"run-child", "--store", root, "--run-id", "3", "--max-steps", "2", "parent", "child"})
	testing.expect(t, code == 1)
	row, reason = family_read(root, 3)
	testing.expect(t, reason == .None && row.terminal == .Step_Limit && row.link.phase == .Reserved)
}

@(test)
family_failed_child_fails_the_call :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fam_store(t, &tmpl)
	c := new(Fam_Ctx)
	defer free(c)
	c.parent_doc, c.child_doc = PARENT_DOC, CHILD_FAIL_DOC
	code := fam_run(c, {"run-child", "--store", root, "--run-id", "8", "parent", "child"})
	testing.expect(t, code == 1)
	row, reason := family_read(root, 8)
	// The call settled as failed, was consumed once and the last step never ran.
	testing.expect(t, reason == .None && row.family && row.link.cause == .Failed && row.link.phase == .Consumed && row.terminal == .Failed)
}

@(test)
family_admission_writes_nothing_on_a_bad_pair :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fam_store(t, &tmpl)
	c := new(Fam_Ctx)
	defer free(c)
	c.parent_doc, c.child_doc = PARENT_DOC, SAME_ID_DOC
	code := fam_run(c, {"run-child", "--store", root, "--run-id", "4", "parent", "child"})
	testing.expect(t, code == 1 && strings.contains(string(c.cap.err_buf[:c.cap.err_n]), "invalid_family"))
	// A shape the family cannot run: the child equals the single literal.
	c.child_doc = `{"format":"noko-local-v1","id":"solo","entryStepId":"a","nodes":[{"id":"lit","kind":"literal","text":"x"}],"steps":[{"id":"a","nodeId":"lit"}],"transitions":[]}`
	code = fam_run(c, {"run-child", "--store", root, "--run-id", "4", "parent", "child"})
	testing.expect(t, code == 1)
	_, reason := family_read(root, 4)
	testing.expect(t, reason != .None)
	// Resume of a missing run reports a store error and creates nothing.
	code = fam_run(c, {"resume-child", "--store", root, "--run-id", "4"})
	testing.expect(t, code == 1)
	_, reason = family_read(root, 4)
	testing.expect(t, reason != .None)
}

@(test)
family_read_falls_back_only_for_a_version_one_run :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fam_store(t, &tmpl)
	c := new(Fam_Ctx)
	defer free(c)
	c.parent_doc, c.child_doc = PARENT_DOC, CHILD_OK_DOC
	req, kind := parse_request("run", {"--store", root, "--run-id", "9", "parent"})
	testing.expect(t, kind == .Ok)
	out: Report
	code := execute(req, fam_platform(c), context.allocator, &out)
	testing.expect(t, code == 0)
	row, reason := family_read(root, 9)
	testing.expect(t, reason == .None && !row.family && row.terminal == .Succeeded && row.revision > 1)
	// The singleton status path still works and a family never answers it.
	_, status_reason := session_read(root, 9)
	testing.expect(t, status_reason == .None)
	code = fam_run(c, {"run-child", "--store", root, "--run-id", "10", "parent", "child"})
	testing.expect(t, code == 0)
	_, status_reason = session_read(root, 10)
	testing.expect(t, status_reason != .None)
	_, reason = family_read(root, 11)
	testing.expect(t, reason != .None)
}

@(test)
family_read_rejects_altered_host_evidence :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fam_store(t, &tmpl)
	c := new(Fam_Ctx)
	defer free(c)
	c.parent_doc, c.child_doc = PARENT_DOC, CHILD_OK_DOC
	testing.expect(t, fam_run(c, {"run-child", "--store", root, "--run-id", "12", "parent", "child"}) == 0)
	_, reason := family_read(root, 12)
	testing.expect(t, reason == .None)
	// A removed receipt blocks the read. Nothing is repaired by reading.
	dir := strings.clone_to_cstring(strings.concatenate({root, "/h-000000000000000c"}, context.temp_allocator), context.temp_allocator)
	path := strings.clone_to_cstring(strings.concatenate({string(dir), "/", FAMILY_FILE_RECEIPT}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, posix.unlink(path) == .OK)
	_, reason = family_read(root, 12)
	testing.expect(t, reason != .None)
	_, reason = family_read(root, 12)
	testing.expect(t, reason != .None)
	// Resume republishes the receipt from the validated history.
	testing.expect(t, fam_run(c, {"resume-child", "--store", root, "--run-id", "12"}) == 0)
	_, reason = family_read(root, 12)
	testing.expect(t, reason == .None)
	// Altering the immutable child bytes fails the pinned digest on reopen.
	child_path := strings.clone_to_cstring(strings.concatenate({string(dir), "/", FAMILY_FILE_CHILD}, context.temp_allocator), context.temp_allocator)
	fd := posix.open(child_path, {.WRONLY})
	testing.expect(t, fd >= 0)
	if fd >= 0 {
		flip := [1]u8{'X'}
		_ = posix.write(fd, &flip[0], 1)
		posix.close(fd)
	}
	testing.expect(t, fam_run(c, {"resume-child", "--store", root, "--run-id", "12"}) == 1)
}

@(test)
family_binding_pins_the_store_and_policy :: proc(t: ^testing.T) {
	header := fam_header()
	testing.expect(t, st.family_image_header_valid(header))
	moved := header
	moved.pins.inode += 1
	testing.expect(t, !st.family_image_header_valid(moved))
	drift := header
	drift.family.root.limit = 5
	testing.expect(t, !st.family_image_header_valid(drift))
	rebound := drift
	st.family_bind_policy(&rebound.family, rebound.pins)
	testing.expect(t, st.family_image_header_valid(rebound) && rebound.family.root.identity.policy != header.family.root.identity.policy)
	testing.expect(t, header.family.child_policy != header.family.root.identity.policy)
	testing.expect(t, rs.family_header_valid(header.family))
}

@(test)
session_view_codes_follow_the_detecting_reason :: proc(t: ^testing.T) {
	want := [?]struct{reason: st.Reason, code: sv.Code}{
		{.None, .Ok}, {.Missing, .Missing}, {.Missing_Result, .Missing}, {.Incomplete, .Missing},
		{.Corrupt, .Corrupt}, {.Bad_Result, .Corrupt}, {.Identity_Mismatch, .Mixed}, {.Stale, .Stale},
		{.Policy, .Policy}, {.Unsupported, .Unsupported}, {.Limit, .Limit}, {.IO, .IO},
		{.Invalid, .IO}, {.Busy, .IO}, {.Ownership_Lost, .Stale}, {.Frozen, .IO}, {.Cancelled, .IO}, {.Unknown_Commit, .IO},
	}
	for w in want {
		testing.expectf(t, view_code(w.reason) == w.code, "%v maps to %v", w.reason, view_code(w.reason))
	}
	// Every reason has a code, so a new reason cannot fall through silently.
	for r in st.Reason {
		_ = view_code(r)
	}
}

@(test)
session_views_read_family_singleton_and_missing_stores :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fam_store(t, &tmpl)
	c := new(Fam_Ctx)
	defer free(c)
	c.parent_doc, c.child_doc = PARENT_DOC, CHILD_OK_DOC
	testing.expect(t, fam_run(c, {"run-child", "--store", root, "--run-id", "7", "parent", "child"}) == 0)
	req, kind := parse_request("run", {"--store", root, "--run-id", "9", "parent"})
	testing.expect(t, kind == .Ok)
	out: Report
	testing.expect(t, execute(req, fam_platform(c), context.allocator, &out) == 0)

	// A consumed family answers the same rows as the CLI reader.
	row, reason := family_read(root, 7)
	testing.expect(t, reason == .None)
	view, code := session_view_read(root, 7, .Family)
	testing.expect(t, code == .Ok && view.family && view.id == 7 && view.revision == row.revision && view.terminal == "succeeded")
	testing.expect(t, view.link == "consumed" && view.has_child && view.child_phase == "consumed" && view.child_ordinal == 1 && view.child_attempt == 2 && view.child_terminal == "succeeded")
	result, result_code := session_view_read(root, 7, .Result)
	testing.expect(t, result_code == .Ok && result == view)
	// The singleton has no link and no child.
	single, single_code := session_view_read(root, 9, .Family)
	testing.expect(t, single_code == .Ok && !single.family && single.link == "" && !single.has_child && single.terminal == "succeeded")
	// Progress never reads a family as monitored and an ordinary run is unmonitored.
	_, progress_code := session_view_read(root, 9, .Progress)
	testing.expect_value(t, progress_code, sv.Code.Unmonitored)
	family_progress, family_progress_code := session_view_read(root, 7, .Progress)
	testing.expect(t, family_progress_code != .Ok && family_progress_code != .Unmonitored && family_progress == Session_View{})
	// A run that was never created is missing for every grant, with a zero view.
	for grant in ([]sv.Grant{.Family, .Result, .Progress}) {
		missing, missing_code := session_view_read(root, 99, grant)
		testing.expectf(t, missing_code == .Missing && missing == Session_View{}, "grant %v: %v", grant, missing_code)
	}
	_, none_code := session_view_read(root, 7, .None)
	testing.expect_value(t, none_code, sv.Code.Policy)
	_, zero_code := session_view_read(root, 0, .Family)
	testing.expect(t, zero_code != .Ok)
	// Reading does not change the answer. The reads are side-effect free.
	again, again_code := session_view_read(root, 7, .Family)
	testing.expect(t, again_code == .Ok && again == view)

	// A removed receipt is missing for the singleton and never repaired by reading.
	dir := strings.concatenate({root, "/h-0000000000000009"}, context.temp_allocator)
	path := strings.clone_to_cstring(strings.concatenate({dir, "/receipt"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, posix.unlink(path) == .OK)
	for grant in ([]sv.Grant{.Family, .Result, .Progress}) {
		_, broken_code := session_view_read(root, 9, grant)
		testing.expectf(t, broken_code == .Missing, "grant %v: %v", grant, broken_code)
	}
	after: posix.stat_t
	testing.expect(t, posix.stat(path, &after) != .OK)
}

@(test)
session_snapshot_reads_confirmed_roots_and_separates_absence :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fam_store(t, &tmpl)
	c := new(Fam_Ctx)
	defer free(c)
	c.parent_doc, c.child_doc = PARENT_DOC, CHILD_OK_DOC
	testing.expect(t, fam_run(c, {"run-child", "--store", root, "--run-id", "7", "parent", "child"}) == 0)
	req, kind := parse_request("run", {"--store", root, "--run-id", "9", "parent"})
	testing.expect(t, kind == .Ok)
	out: Report
	testing.expect(t, execute(req, fam_platform(c), context.allocator, &out) == 0)
	// A root entry must be a literal or fail node, so CHILD_FAIL_DOC is not admissible here.
	c.parent_doc = `{"format":"noko-local-v1","id":"parent","entryStepId":"a","nodes":[{"id":"lit","kind":"literal","text":"seed"},{"id":"f","kind":"fail"}],"steps":[{"id":"a","nodeId":"lit"},{"id":"b","nodeId":"f"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`
	req, kind = parse_request("run", {"--store", root, "--run-id", "11", "parent"})
	testing.expect(t, kind == .Ok)
	failed_out: Report
	testing.expect(t, execute(req, fam_platform(c), context.allocator, &failed_out) != 0)

	open_descriptors :: proc() -> (n: int) {
		for fd in 0 ..< 1024 {
			if posix.fcntl(posix.FD(fd), .GETFD) != -1 { n += 1 }
		}
		return
	}
	descriptors := open_descriptors()

	testing.expect_value(t, session_snapshot_read(root, 7), Snapshot_Read{outcome = .Confirmed, id = 7, cause = .Succeeded})
	testing.expect_value(t, session_snapshot_read(root, 9), Snapshot_Read{outcome = .Confirmed, id = 9, cause = .Succeeded})
	testing.expect_value(t, session_snapshot_read(root, 11), Snapshot_Read{outcome = .Confirmed, id = 11, cause = .Failed})
	testing.expect_value(t, session_snapshot_read(root, 99), Snapshot_Read{outcome = .Missing})
	testing.expect_value(t, session_snapshot_read(root, 0), Snapshot_Read{})
	absent_root := strings.concatenate({root, "/absent"}, context.temp_allocator)
	testing.expect_value(t, session_snapshot_read(absent_root, 7), Snapshot_Read{})

	// Every partial run is a store failure, never a missing session.
	receipt := strings.clone_to_cstring(strings.concatenate({root, "/h-0000000000000009/receipt"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, posix.unlink(receipt) == .OK)
	testing.expect_value(t, session_snapshot_read(root, 9), Snapshot_Read{})
	for partial, i in ([]string{"/h-000000000000000b", "/0000000000000007"}) {
		from := strings.clone_to_cstring(strings.concatenate({root, partial}, context.temp_allocator), context.temp_allocator)
		to := strings.clone_to_cstring(strings.concatenate({root, "/moved-a" if i == 0 else "/moved-b"}, context.temp_allocator), context.temp_allocator)
		testing.expect(t, posix.rename(from, to) == 0)
		testing.expect_value(t, session_snapshot_read(root, 11 if i == 0 else 7), Snapshot_Read{})
	}
	// Success, absence and every failure path close what they opened.
	testing.expect_value(t, open_descriptors(), descriptors)
}

// Replaces one store file with a new inode that holds the same bytes. It runs
// once from a frame observer, so the pins are held and the final check is next.
@(private="file")
Swap :: struct {
	path:    string, // empty replaces nothing
	done:    bool,
	swapped: bool,
}

@(private="file")
swap_now :: proc(s: ^Swap) {
	if s.done {return}
	s.done = true
	if len(s.path) == 0 {return}
	data, err := os.read_entire_file(s.path, context.temp_allocator)
	if err != nil {return}
	next := strings.concatenate({s.path, ".next"}, context.temp_allocator)
	if os.write_entire_file(next, data, {.Read_User, .Write_User}) != nil {return}
	from := strings.clone_to_cstring(next, context.temp_allocator)
	to := strings.clone_to_cstring(s.path, context.temp_allocator)
	s.swapped = posix.rename(from, to) == 0
}

@(private="file")
swap_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	swap_now((^Swap)(ctx))
}

@(private="file")
swap_family_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Family_Record) {
	swap_now((^Swap)(ctx))
}

// A family store holds run 7 and a singleton store holds run 9.
@(private="file")
snapshot_fixture :: proc(t: ^testing.T, tmpl: ^[posix.PATH_MAX + 1]u8, c: ^Fam_Ctx, id: u64) -> string {
	root := fam_store(t, tmpl)
	c.parent_doc, c.child_doc = PARENT_DOC, CHILD_OK_DOC
	if id == 7 {
		testing.expect(t, fam_run(c, {"run-child", "--store", root, "--run-id", "7", "parent", "child"}) == 0)
	} else {
		req, kind := parse_request("run", {"--store", root, "--run-id", "9", "parent"})
		testing.expect(t, kind == .Ok)
		out: Report
		testing.expect(t, execute(req, fam_platform(c), context.allocator, &out) == 0)
	}
	return root
}

@(test)
session_snapshot_rejects_a_file_replaced_before_the_final_check :: proc(t: ^testing.T) {
	Target :: struct {
		id:   u64,
		file: string,
	}
	targets := [?]Target{
		{9, "/h-0000000000000009/binding"}, {9, "/h-0000000000000009/receipt"}, {9, "/0000000000000009/journal"},
		{7, "/h-0000000000000007/fbind"}, {7, "/h-0000000000000007/frcpt"}, {7, "/0000000000000007/journal"},
	}
	for target in targets {
		tmpl: [posix.PATH_MAX + 1]u8
		c := new(Fam_Ctx)
		defer free(c)
		root := snapshot_fixture(t, &tmpl, c, target.id)
		want := Snapshot_Read{outcome = .Confirmed, id = target.id, cause = .Succeeded}

		// Control: the observer runs and changes nothing.
		control: Swap
		testing.expect_value(t, session_snapshot_read_observed(root, target.id, swap_observe, swap_family_observe, &control), want)
		testing.expect(t, control.done)

		swap := Swap{path = strings.concatenate({root, target.file}, context.temp_allocator)}
		got := session_snapshot_read_observed(root, target.id, swap_observe, swap_family_observe, &swap)
		testing.expectf(t, swap.swapped, "%s was not replaced", target.file)
		testing.expectf(t, got == Snapshot_Read{}, "%s: %v", target.file, got)
		// The same bytes are sound for a fresh read, so only the replacement failed.
		testing.expect_value(t, session_snapshot_read(root, target.id), want)
	}
}

@(test)
session_snapshot_rejects_unsupported_journal_layouts :: proc(t: ^testing.T) {
	Layout :: enum {Window, Unknown_Version, Unknown_Magic}
	for id in ([]u64{7, 9}) {
		for layout in Layout {
			// A family image has its own header. The window layout is singleton only.
			if id == 7 && layout == .Window {continue}
			tmpl: [posix.PATH_MAX + 1]u8
			c := new(Fam_Ctx)
			defer free(c)
			root := snapshot_fixture(t, &tmpl, c, id)
			path := strings.concatenate({root, "/0000000000000007/journal" if id == 7 else "/0000000000000009/journal"}, context.temp_allocator)
			data, err := os.read_entire_file(path, context.temp_allocator)
			if !testing.expect(t, err == nil && len(data) > st.HEADER_BYTES) {continue}
			testing.expect_value(t, session_snapshot_read(root, id).outcome, ss.Outcome.Confirmed)
			switch layout {
			case .Window:
				header, mode, ok := st.decode_image_header(data[:st.HEADER_BYTES])
				testing.expect(t, ok && mode == .Normal)
				window, encoded := st.encode_window_header(header)
				testing.expect(t, encoded)
				copy(data, window[:])
			case .Unknown_Version:
				data[8], data[9] = 0xff, 0xff
			case .Unknown_Magic:
				data[7] = '9'
			}
			testing.expect(t, os.write_entire_file(path, data) == nil)
			// A store failure, never a missing session or a downgraded answer.
			got := session_snapshot_read(root, id)
			testing.expectf(t, got == Snapshot_Read{}, "run %d %v: %v", id, layout, got)
		}
	}
}

@(test)
session_views_report_the_damaged_family_file :: proc(t: ^testing.T) {
	Damage :: enum {Absent, Symlink, Truncated}
	want := [Damage]sv.Code{.Absent = .Missing, .Symlink = .Policy, .Truncated = .Corrupt}
	names := [2]string{FAMILY_FILE_BINDING, FAMILY_FILE_RECEIPT}
	for file in names {
		for damage in Damage {
			tmpl: [posix.PATH_MAX + 1]u8
			root := fam_store(t, &tmpl)
			c := new(Fam_Ctx)
			defer free(c)
			c.parent_doc, c.child_doc = PARENT_DOC, CHILD_OK_DOC
			testing.expect(t, fam_run(c, {"run-child", "--store", root, "--run-id", "7", "parent", "child"}) == 0)
			path := strings.concatenate({root, "/h-0000000000000007/", file}, context.temp_allocator)
			cpath := strings.clone_to_cstring(path, context.temp_allocator)
			switch damage {
			case .Absent:
				testing.expect(t, posix.unlink(cpath) == .OK)
			case .Symlink:
				// A link is refused whether or not its target exists.
				testing.expect(t, posix.unlink(cpath) == .OK)
				testing.expect(t, posix.symlink("absent-target", cpath) == .OK)
			case .Truncated:
				fd := posix.open(cpath, {.WRONLY})
				testing.expect(t, fd >= 0)
				testing.expect(t, posix.ftruncate(fd, 1) == .OK)
				posix.close(fd)
			}
			for grant in ([]sv.Grant{.Family, .Result}) {
				view, code := session_view_read(root, 7, grant)
				testing.expectf(t, code == want[damage] && view == Session_View{}, "%s %v: %v", file, damage, code)
			}
		}
	}
}

// A family command that printed its row but did not release everything exits
// nonzero, with the same single row and nothing written again.
@(test)
family_command_reports_a_failed_release_beside_its_row :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fam_store(t, &tmpl)
	c := new(Fam_Ctx)
	defer free(c)
	c.parent_doc, c.child_doc = PARENT_DOC, CHILD_OK_DOC
	testing.expect_value(t, fam_run(c, {"run-child", "--store", root, "--run-id", "7", "--max-steps", "6", "parent", "child"}), 0)
	c.count.calls = 0
	testing.expect_value(t, fam_run(c, {"resume-child", "--store", root, "--run-id", "7"}), 0)
	clean := strings.clone(fam_stdout(c), context.temp_allocator)
	// Lock and owner root, then the host and root of the session.
	if !testing.expect_value(t, c.count.calls, 4) {return}
	row, reason := family_read(root, 7)
	testing.expect_value(t, reason, st.Reason.None)
	for k in 1 ..= 4 {
		c.count = {fail_at = k}
		testing.expectf(t, fam_run(c, {"resume-child", "--store", root, "--run-id", "7"}) == 1, "release %d exits zero", k)
		testing.expect_value(t, fam_stdout(c), clean)
		testing.expect_value(t, c.count.calls, 4)
		testing.expect(t, strings.contains(string(c.cap.err_buf[:c.cap.err_n]), "cleanup_failed"))
		c.count.fail_at = 0
		after, after_reason := family_read(root, 7)
		testing.expect(t, after_reason == .None && after == row)
	}
}
