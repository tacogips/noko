#+test
#+build darwin
package runstore

// Version 3 codec, the charge rule, chain refusals and interrupted
// publication of creation. Append cuts are driven through the private seams.

import fc "../flowcore"
import rs "../runstate"
import "core:sys/posix"
import "core:testing"

@(private = "file")
prompt_test_header :: proc() -> rs.Header {
	return {
		identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}},
		limit = 4, deadline_ms = 100000, stall_ms = 10, monitored = true, prompt_retry = true,
	}
}

@(private = "file")
prompt_test_anchor :: proc() -> Prompt_Anchor {
	return {manifest = {0 = 3}, final_limit = 200, step_ceiling = 6, max_replacements = 1}
}

// The same rows are the examples of proofs/PromptReceipt.lean.
@(test)
prompt_charge_boundary_vectors :: proc(t: ^testing.T) {
	Row :: struct {used: u64, limit, ceiling, renewal, sealed: u32, ok: bool}
	rows := [?]Row{
		{3, 4, 6, 0, 4, true},
		{3, 4, 6, 5, 5, false},
		{3, 4, 6, 0, 5, false},
		{4, 4, 6, 0, 4, false},
		{4, 4, 6, 4, 4, false},
		{4, 4, 6, 5, 5, true},
		{4, 4, 6, 6, 6, true},
		{4, 4, 6, 7, 7, false},
		{5, 4, 6, 5, 5, false},
		{4, 4, 6, 5, 6, false},
		{max(u64), 4, 6, 6, 6, false},
	}
	for row, i in rows {
		testing.expectf(t, prompt_charge_ok(row.used, row.limit, row.ceiling, row.renewal, row.sealed) == row.ok, "row %d", i)
	}
}

@(test)
prompt_header_and_receipt_are_canonical_and_versioned :: proc(t: ^testing.T) {
	header := prompt_test_header()
	bytes, ok := encode_prompt_header(header)
	if !testing.expect(t, ok) {return}
	testing.expect(t, bytes[8] == 3 && bytes[9] == 0 && bytes[10] == 0x40 && bytes[11] == 0x0c)
	decoded, good := decode_prompt_header(bytes[:])
	testing.expect(t, good && decoded == header)
	_, legacy := decode_header(bytes[:])
	testing.expect(t, !legacy, "a version 1 and 2 reader accepted version 3")
	for i in 0 ..< len(bytes) {
		bad := bytes
		bad[i] ~= 1
		_, accepted := decode_prompt_header(bad[:])
		testing.expectf(t, !accepted, "header byte %d", i)
	}
	old := header
	old.prompt_retry = false
	_, encoded := encode_prompt_header(old)
	testing.expect(t, !encoded)

	receipt: Prompt_Receipt
	receipt.identity = header.identity
	receipt.revision = 2
	receipt.kind = .Repair
	receipt.op = .Prompt_Retry
	receipt.rejection = .None
	receipt.consent = true
	receipt.retry_id = 9
	receipt.charge = 1
	raw := prompt_receipt_encode(receipt)
	testing.expect(t, string(raw[:8]) == PROMPT_RECEIPT_MAGIC && raw[8] == 1)
	again, fine := prompt_receipt_decode(raw[:])
	testing.expect(t, fine && again == receipt)
	padded := raw
	padded[len(padded) - 1] = 1
	_, loose := prompt_receipt_decode(padded[:])
	testing.expect(t, !loose, "nonzero padding")
	_, short := prompt_receipt_decode(raw[:len(raw) - 1])
	testing.expect(t, !short)
}

@(test)
prompt_chain_refuses_broken_links :: proc(t: ^testing.T) {
	header := prompt_test_header()
	start, ok := prompt_chain_start(header, prompt_test_anchor())
	if !testing.expect(t, ok) {return}
	record := rs.Record{identity = header.identity, expected = 1, revision = 2, now_ms = 5, event = {op = .Poll}}
	receipt: Prompt_Receipt
	receipt.identity = header.identity
	receipt.revision = 2
	receipt.journal_previous = start.journal
	receipt.receipt_previous = start.receipt
	receipt.record = prompt_record_digest(record)
	receipt.op = .Poll
	receipt.now_ms = 5

	chain := start
	testing.expect_value(t, prompt_chain_accept(&chain, record, receipt, {0 = 4}), Prompt_Chain_Reason.None)
	testing.expect(t, chain.revision == 2 && chain.journal == Digest{0 = 4})

	Case :: struct {receipt: Prompt_Receipt, want: Prompt_Chain_Reason}
	cases: [6]Case
	for &c in cases {c.receipt = receipt}
	cases[0].receipt.journal_previous[0] ~= 1
	cases[0].want = .Link
	cases[1].receipt.receipt_previous[0] ~= 1
	cases[1].want = .Link
	cases[2].receipt.identity.run_id = 8
	cases[2].want = .Identity
	cases[3].receipt.record[0] ~= 1
	cases[3].want = .Record
	cases[4].receipt.charge = 1
	cases[4].want = .Charge
	cases[5].receipt.engine_after = 1
	cases[5].want = .Engine
	for c, i in cases {
		unchanged := start
		testing.expectf(t, prompt_chain_accept(&unchanged, record, c.receipt, {0 = 4}) == c.want, "case %d", i)
		testing.expectf(t, unchanged == start, "state changed in case %d", i)
	}
}

@(private = "file")
prompt_cut_select :: proc "contextless" (dir, fd: i32) -> Reason {return .IO}

@(private = "file")
prompt_cut_sync :: proc "contextless" (fd: i32) -> Reason {return .IO}

// The rename and both barriers happen, then the acknowledgement is lost.
@(private = "file")
prompt_cut_ack :: proc "contextless" (dir, fd: i32) -> Reason {
	if r := native_select(dir, fd); r != .None {return r}
	return .IO
}

@(private = "file")
prompt_cut_cancel :: proc "contextless" (ctx: rawptr) -> bool {return true}

// The rename happened and neither post-rename barrier ran.
@(private = "file")
prompt_cut_renamed :: proc "contextless" (dir, fd: i32) -> Reason {
	if posix.renameat(posix.FD(dir), "pending", posix.FD(dir), "journal") != .OK {return .Invalid}
	return .IO
}

// The directory barrier ran and the volume barrier did not.
@(private = "file")
prompt_cut_dir_synced :: proc "contextless" (dir, fd: i32) -> Reason {
	if posix.renameat(posix.FD(dir), "pending", posix.FD(dir), "journal") != .OK {return .Invalid}
	if posix.fsync(posix.FD(dir)) != .OK {return .Invalid}
	return .IO
}

// Every cut of one append leaves exactly the old or the new prefix selected and
// only the uncut append returns a stamp. A fresh owner reopens the same prefix.
@(test)
prompt_append_cuts_select_one_whole_prefix :: proc(t: ^testing.T) {
	pf_check_copy(t)
	Cut :: enum {None, Cancel, Sync, Select, Renamed, Dir_Synced, Lost_Ack}
	json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
	plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	for cut in Cut {
		path := [18]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 'p', 'a', 'c', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0}
		if !testing.expect(t, posix.mkdtemp(&path[0]) != nil) {return}
		root := posix.open(cstring(&path[0]), {.DIRECTORY})
		if !testing.expect(t, root >= 0) {return}
		defer posix.close(root)
		meta, ok := fd_metadata(i32(root))
		if !testing.expect(t, ok) {return}
		owner: Owner
		token, status := acquire(&owner, i32(root), meta.device, meta.inode)
		if !testing.expect(t, status.reason == .None) {return}
		defer close(&owner, token)
		out, scratch, a, b := new(rs.Workspace), new(rs.Workspace), new(rs.Workspace), new(rs.Workspace)
		defer {
			free(out)
			free(scratch)
			free(a)
			free(b)
		}
		header := prompt_test_header()
		anchor := prompt_test_anchor()
		binding := Binding{plan = plan, identity = header.identity}
		created, stamp := create_prompt(&owner, token, header, binding, anchor, out)
		if !testing.expect_value(t, created.status.reason, Reason.None) {return}

		sample := rs.Sample{now_ms = 5}
		command := rs.Command{event = {op = .Reserve}}
		decision := rs.prepare(out, plan, header.identity, 1, sample, command, scratch)
		if !testing.expect_value(t, decision.status, rs.Status.Prepared) {return}
		receipt: Prompt_Receipt
		receipt.kind = .Carry
		receipt.op = .Reserve
		receipt.now_ms = decision.record.now_ms

		cancel: Cancel_Check
		sync_fn: Sync_Fn
		select_fn: Select_Fn
		want := Reason.None
		revision := u64(2)
		switch cut {
		case .None:
		case .Cancel: cancel, want, revision = prompt_cut_cancel, .Cancelled, 1
		case .Sync: sync_fn, want, revision = prompt_cut_sync, .IO, 1
		case .Select: select_fn, want, revision = prompt_cut_select, .Unknown_Commit, 1
		case .Renamed: select_fn, want = prompt_cut_renamed, .Unknown_Commit
		case .Dir_Synced: select_fn, want = prompt_cut_dir_synced, .Unknown_Commit
		case .Lost_Ack: select_fn, want = prompt_cut_ack, .Unknown_Commit
		}
		result, successor := append_prompt_internal(&owner, token, stamp, out, binding, anchor, sample, command, decision.record, receipt, nil, nil, scratch, cancel, nil, select_fn, sync_fn)
		testing.expectf(t, result.status.reason == want, "%v reason %v", cut, result.status.reason)
		testing.expectf(t, (successor == Stamp{}) == (cut != .None), "%v stamp", cut)
		testing.expectf(t, owner.poisoned == (want == .Unknown_Commit), "%v owner", cut)

		head, _, summary, read := committed_prompt(i32(root), header, plan, anchor, nil, nil, nil, nil, a, b)
		testing.expectf(t, read.reason == .None && head != nil, "%v read %v", cut, read.reason)
		testing.expectf(t, summary.revision == revision, "%v revision %d", cut, summary.revision)

		// The reopen completes both barriers itself before it exposes the prefix.
		_ = close(&owner, token)
		owner = {}
		second, again := acquire(&owner, i32(root), meta.device, meta.inode)
		if !testing.expect(t, again.reason == .None) {return}
		rhead, _, rsummary, _, reopened := reopen_prompt(&owner, second, header, binding, anchor, nil, nil, nil, nil, a, b)
		testing.expectf(t, reopened.reason == .None && rhead != nil && rsummary == summary, "%v reopen %v", cut, reopened.reason)
		_ = close(&owner, second)
	}
}

// A cut before selection leaves no journal. A failed selection is unknown and
// poisons the owner. After the rename the journal holds exactly revision 1. No
// cut acknowledges a stamp.
@(test)
prompt_create_cuts_never_acknowledge :: proc(t: ^testing.T) {
	json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
	plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	Cut :: enum {Sync, Cancel, Select, Renamed, Dir_Synced, Lost_Ack}
	for cut in Cut {
		path := [18]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 'p', 'c', 't', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0}
		if !testing.expect(t, posix.mkdtemp(&path[0]) != nil) {return}
		root := posix.open(cstring(&path[0]), {.DIRECTORY})
		if !testing.expect(t, root >= 0) {return}
		defer posix.close(root)
		meta, ok := fd_metadata(i32(root))
		if !testing.expect(t, ok) {return}
		owner: Owner
		token, status := acquire(&owner, i32(root), meta.device, meta.inode)
		if !testing.expect(t, status.reason == .None) {return}
		defer close(&owner, token)
		out := new(rs.Workspace)
		defer free(out)
		header := prompt_test_header()
		cancel: Cancel_Check
		select_fn: Select_Fn
		sync_fn: Sync_Fn
		want := Reason.Unknown_Commit
		selected := false
		switch cut {
		case .Sync: sync_fn, want = prompt_cut_sync, .IO
		case .Cancel: cancel, want = prompt_cut_cancel, .Cancelled
		case .Select: select_fn = prompt_cut_select
		case .Renamed: select_fn, selected = prompt_cut_renamed, true
		case .Dir_Synced: select_fn, selected = prompt_cut_dir_synced, true
		case .Lost_Ack: select_fn, selected = prompt_cut_ack, true
		}
		anchor := prompt_test_anchor()
		result, stamp := create_prompt_internal(&owner, token, header, {plan = plan, identity = header.identity}, anchor, out, cancel, nil, select_fn, sync_fn)
		testing.expectf(t, result.status.reason == want, "%v reason %v", cut, result.status.reason)
		testing.expectf(t, stamp == (Stamp{}) && out.revision == 0, "%v stamp", cut)
		testing.expectf(t, owner.poisoned == (want == .Unknown_Commit), "%v owner", cut)
		info: posix.stat_t
		present := posix.fstatat(root, "0000000000000007/journal", &info, {.SYMLINK_NOFOLLOW}) == .OK
		testing.expectf(t, present == selected, "%v journal", cut)
		if !selected {continue}
		a, b := new(rs.Workspace), new(rs.Workspace)
		defer free(a)
		defer free(b)
		head, _, summary, read := committed_prompt(i32(root), header, plan, anchor, nil, nil, nil, nil, a, b)
		testing.expectf(t, read.reason == .None && head != nil && summary.revision == 1, "%v read %v", cut, read.reason)
	}
}

// Every receipt field has one pinned offset and width. Together they tile the
// bytes after the version and everything past them is zero.
@(test)
prompt_receipt_offsets_are_pinned :: proc(t: ^testing.T) {
	Field :: struct {at, width: int, set: proc(r: ^Prompt_Receipt)}
	fill :: proc(bytes: []u8) {
		for &b in bytes {b = 0xff}
	}
	wide_key :: proc() -> rs.Key {
		return {identity = {run_id = max(u64)}, attempt = max(u64)}
	}
	fields := [?]Field{
		{10, 72, proc(r: ^Prompt_Receipt) {
			r.identity.run_id = max(u64)
			fill(r.identity.definition[:])
			fill(r.identity.policy[:])
		}},
		{82, 8, proc(r: ^Prompt_Receipt) {r.revision = max(u64)}},
		{90, 32, proc(r: ^Prompt_Receipt) {fill(r.journal_previous[:])}},
		{122, 32, proc(r: ^Prompt_Receipt) {fill(r.receipt_previous[:])}},
		{154, 32, proc(r: ^Prompt_Receipt) {fill(r.record[:])}},
		{186, 1, proc(r: ^Prompt_Receipt) {r.kind = .Repair}},
		{187, 1, proc(r: ^Prompt_Receipt) {r.op = .Prompt_Retry}},
		{188, 1, proc(r: ^Prompt_Receipt) {r.rejection = .Provider_Refusal}},
		{189, 1, proc(r: ^Prompt_Receipt) {r.cancel = true}},
		{190, 8, proc(r: ^Prompt_Receipt) {r.now_ms = max(u64)}},
		{198, 104, proc(r: ^Prompt_Receipt) {r.key = wide_key()}},
		{302, 8, proc(r: ^Prompt_Receipt) {r.engine_before = max(u64)}},
		{310, 8, proc(r: ^Prompt_Receipt) {r.engine_after = max(u64)}},
		{318, 8, proc(r: ^Prompt_Receipt) {r.engine_head = max(u64)}},
		{326, 4, proc(r: ^Prompt_Receipt) {r.image_size = max(u32)}},
		{330, 32, proc(r: ^Prompt_Receipt) {fill(r.image[:])}},
		{362, 32, proc(r: ^Prompt_Receipt) {fill(r.request_digest[:])}},
		{394, 8, proc(r: ^Prompt_Receipt) {r.request.id = max(u64)}},
		{402, 1, proc(r: ^Prompt_Receipt) {r.request.op = max(u8)}},
		{403, 104, proc(r: ^Prompt_Receipt) {r.request.key = wide_key()}},
		{507, 104, proc(r: ^Prompt_Receipt) {r.request.parent = wide_key()}},
		{611, 8, proc(r: ^Prompt_Receipt) {r.request.seq = max(u64)}},
		{619, 8, proc(r: ^Prompt_Receipt) {r.request.input_rev = max(u64)}},
		{627, 8, proc(r: ^Prompt_Receipt) {r.request.final_bytes = max(u64)}},
		{635, 1, proc(r: ^Prompt_Receipt) {r.request.outcome = max(u8)}},
		{636, 1, proc(r: ^Prompt_Receipt) {r.request.progress = max(u8)}},
		{637, 8, proc(r: ^Prompt_Receipt) {r.request.auth.request = max(u64)}},
		{645, 104, proc(r: ^Prompt_Receipt) {r.request.auth.key = wide_key()}},
		{749, 8, proc(r: ^Prompt_Receipt) {r.request.auth.input_rev = max(u64)}},
		{757, 4, proc(r: ^Prompt_Receipt) {r.request.auth.route = max(u32)}},
		{761, 8, proc(r: ^Prompt_Receipt) {r.request.auth.revision = max(u64)}},
		{769, 8, proc(r: ^Prompt_Receipt) {r.request.auth.grant_ref = max(u64)}},
		{777, 8, proc(r: ^Prompt_Receipt) {r.request.auth.charge_ref = max(u64)}},
		{785, 4, proc(r: ^Prompt_Receipt) {r.request.auth.units = max(u32)}},
		{789, 4, proc(r: ^Prompt_Receipt) {r.request.auth.limit = max(u32)}},
		{793, 1, proc(r: ^Prompt_Receipt) {r.status = max(u8)}},
		{794, 1, proc(r: ^Prompt_Receipt) {r.reason = max(u8)}},
		{795, 1, proc(r: ^Prompt_Receipt) {r.effect.kind = max(u8)}},
		{796, 1, proc(r: ^Prompt_Receipt) {r.effect.mode = max(u8)}},
		{797, 104, proc(r: ^Prompt_Receipt) {r.effect.key = wide_key()}},
		{901, 8, proc(r: ^Prompt_Receipt) {r.effect.input_rev = max(u64)}},
		{909, 8, proc(r: ^Prompt_Receipt) {r.effect.final_bytes = max(u64)}},
		{917, 4, proc(r: ^Prompt_Receipt) {r.launches = max(u32)}},
		{921, 4, proc(r: ^Prompt_Receipt) {r.charge = max(u32)}},
		{925, 32, proc(r: ^Prompt_Receipt) {fill(r.body[:])}},
		{957, 32, proc(r: ^Prompt_Receipt) {fill(r.assembly[:])}},
		{989, 32, proc(r: ^Prompt_Receipt) {fill(r.frame[:])}},
		{1021, 8, proc(r: ^Prompt_Receipt) {r.input_rev = max(u64)}},
		{1029, 8, proc(r: ^Prompt_Receipt) {r.frame_bytes = max(u64)}},
		{1037, 1, proc(r: ^Prompt_Receipt) {r.stop_refused = true}},
		{1038, 1, proc(r: ^Prompt_Receipt) {r.terminal_evidence = true}},
		{1039, 1, proc(r: ^Prompt_Receipt) {r.exited = true}},
		{1040, 1, proc(r: ^Prompt_Receipt) {r.joined = true}},
		{1041, 1, proc(r: ^Prompt_Receipt) {r.retired = true}},
		{1042, 1, proc(r: ^Prompt_Receipt) {r.cleanup_done = true}},
		{1043, 1, proc(r: ^Prompt_Receipt) {r.effects = max(u8)}},
		{1044, 8, proc(r: ^Prompt_Receipt) {r.retry_id = max(u64)}},
		{1052, 8, proc(r: ^Prompt_Receipt) {r.retry_head = max(u64)}},
		{1060, 1, proc(r: ^Prompt_Receipt) {r.consent = true}},
		{1061, 1, proc(r: ^Prompt_Receipt) {r.owner_ok = true}},
		{1062, 1, proc(r: ^Prompt_Receipt) {r.revoked = true}},
		{1063, 1, proc(r: ^Prompt_Receipt) {r.cancelled = true}},
		{1064, 1, proc(r: ^Prompt_Receipt) {r.expired = true}},
		{1065, 16, proc(r: ^Prompt_Receipt) {fill(r.boot[:])}},
		{1081, 32, proc(r: ^Prompt_Receipt) {fill(r.supplied_grant[:])}},
		{1113, 4, proc(r: ^Prompt_Receipt) {r.renewal = max(u32)}},
		{1117, 8, proc(r: ^Prompt_Receipt) {r.parked_revision = max(u64)}},
		{1125, 104, proc(r: ^Prompt_Receipt) {r.parent = wide_key()}},
		{1229, 104, proc(r: ^Prompt_Receipt) {r.successor = wide_key()}},
		{1333, 32, proc(r: ^Prompt_Receipt) {fill(r.intent[:])}},
		{1365, 4, proc(r: ^Prompt_Receipt) {r.limit = max(u32)}},
		{1369, 8, proc(r: ^Prompt_Receipt) {r.scheduler_used = max(u64)}},
		{1377, 8, proc(r: ^Prompt_Receipt) {r.monitor_charged = max(u64)}},
		{1385, 8, proc(r: ^Prompt_Receipt) {r.grant_ref = max(u64)}},
		{1393, 8, proc(r: ^Prompt_Receipt) {r.charge_ref = max(u64)}},
	}
	zero := prompt_receipt_encode({})
	next := 10
	for field in fields {
		testing.expectf(t, field.at == next, "gap before offset %d", field.at)
		next = field.at + field.width
		receipt: Prompt_Receipt
		field.set(&receipt)
		raw := prompt_receipt_encode(receipt)
		for b, i in raw {
			if i < field.at || i >= next {
				if b != zero[i] {testing.expectf(t, false, "offset %d also changes byte %d", field.at, i)}
			}
		}
		testing.expectf(t, raw[field.at] != zero[field.at] && raw[next - 1] != zero[next - 1], "offset %d width %d", field.at, field.width)
	}
	testing.expect_value(t, next, 1401)
	for b, i in zero[next:] {
		if b != 0 {testing.expectf(t, false, "nonzero tail byte %d", next + i)}
	}
	testing.expect(t, PROMPT_ENVELOPE_BYTES == 14 && PROMPT_DIGEST_OFFSET == 3104 && PROMPT_FRAME_BYTES == 3136)
}

// The older wire layouts built by hand at literal offsets.
@(test)
prompt_older_formats_keep_golden_bytes :: proc(t: ^testing.T) {
	header := prompt_test_header()
	header.prompt_retry = false
	for version in u8(1) ..= 3 {
		h := header
		h.monitored = version >= 2
		h.prompt_retry = version == 3
		want: [HEADER_BYTES]u8
		copy(want[:8], "NOKORUN1")
		want[8] = version
		// Frame width 1088 for versions 1 and 2 and 3136 for version 3.
		want[10] = 0x40
		want[11] = version == 3 ? 0x0c : 0x04
		want[12] = 7
		want[20] = 1
		want[52] = 2
		want[84] = 4
		// Deadline 100000 is 0x0186a0.
		want[96], want[97], want[98] = 0xa0, 0x86, 0x01
		want[104] = 10
		digest := hash_bytes(want[:112])
		copy(want[112:], digest[:])
		got: [HEADER_BYTES]u8
		ok: bool
		if version == 3 {
			got, ok = encode_prompt_header(h)
		} else {
			got, ok = encode_header(h)
		}
		testing.expectf(t, ok && got == want, "header version %d", version)
	}

	record := rs.Record{identity = header.identity, expected = 1, revision = 2, now_ms = 5, event = {op = .Poll}}
	body: [1042]u8
	body[0] = 7
	body[8] = 1
	body[40] = 2
	body[72] = 1
	body[80] = 2
	body[88] = 5
	body[96] = 5 // Poll
	testing.expect(t, write_record_body(record) == body, "record body")

	// Zero previous digest, then the frame up to its own digest.
	chained: [32 + 1056]u8
	copy(chained[32:40], "NOKOREC1")
	chained[32 + 8] = 1
	chained[32 + 10], chained[32 + 11] = 0x12, 0x04 // 1042
	copy(chained[32 + 14:], body[:])
	want_digest := hash_bytes(chained[:])
	frame, digest, framed := encode_frame_envelope(body[:], {})
	testing.expect(t, framed && digest == want_digest)
	testing.expect(t, string(frame[:1056]) == string(chained[32:]) && string(frame[1056:]) == string(want_digest[:]))

	seal: [SEAL_BYTES]u8
	copy(seal[:8], "NOKOEND1")
	seal[8] = 2
	seal[16] = 9
	sum := hash_bytes(seal[:48])
	copy(seal[48:], sum[:])
	got_seal, sealed := encode_seal(2, {0 = 9})
	testing.expect(t, sealed && got_seal == seal, "seal")
}

PROMPT_FIX_PLAN :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

// A live prompt run on a private root. lifetime: the test frame. The owner
// points at itself and is never copied.
@(private = "file")
Prompt_Fix :: struct {
	path: [18]u8,
	root: posix.FD,
	owner: Owner,
	token: u64,
	plan: ^fc.Plan,
	header: rs.Header,
	anchor: Prompt_Anchor,
	binding: Binding,
	out, scratch, a, b: ^rs.Workspace,
	stamp: Stamp,
	copy_meta: Metadata,
	copy_bytes: [PF_IMAGE_BYTES]u8,
}

@(private = "file")
pf_close :: proc(f: ^Prompt_Fix) {
	if f.owner.live {close(&f.owner, f.token)}
	if f.root >= 0 {posix.close(f.root)}
	if f.plan != nil {fc.plan_release(&f.plan)}
	free(f.out)
	free(f.scratch)
	free(f.a)
	free(f.b)
}

@(private = "file")
pf_open :: proc(t: ^testing.T, f: ^Prompt_Fix) -> bool {
	f.root = -1
	f.path = {'.', 'r', 'a', 'v', 'e', 'n', '/', 'p', 'f', 'x', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0}
	if !testing.expect(t, posix.mkdtemp(&f.path[0]) != nil) {return false}
	f.root = posix.open(cstring(&f.path[0]), {.DIRECTORY})
	if !testing.expect(t, f.root >= 0) {return false}
	meta, ok := fd_metadata(i32(f.root))
	if !testing.expect(t, ok) {return false}
	status: Status
	f.token, status = acquire(&f.owner, i32(f.root), meta.device, meta.inode)
	if !testing.expect_value(t, status.reason, Reason.None) {return false}
	code: fc.Code
	f.plan, code = fc.plan_compile(transmute([]u8)string(PROMPT_FIX_PLAN), context.allocator)
	f.out, f.scratch, f.a, f.b = new(rs.Workspace), new(rs.Workspace), new(rs.Workspace), new(rs.Workspace)
	if !testing.expect(t, code == .None && f.plan != nil && f.out != nil && f.scratch != nil && f.a != nil && f.b != nil) {return false}
	f.header, f.anchor = prompt_test_header(), prompt_test_anchor()
	f.binding = {plan = f.plan, identity = f.header.identity}
	return true
}

@(private = "file")
pf_create :: proc(t: ^testing.T, f: ^Prompt_Fix) -> bool {
	if !pf_open(t, f) {return false}
	created, stamp := create_prompt(&f.owner, f.token, f.header, f.binding, f.anchor, f.out)
	f.stamp = stamp
	return testing.expect_value(t, created.status.reason, Reason.None)
}

// One reservation on the created run, through the private seams.
@(private = "file")
pf_append :: proc(t: ^testing.T, f: ^Prompt_Fix, select_fn: Select_Fn = nil, writer_close: Release = native_release, writer_ctx: rawptr = nil) -> (result: Commit_Result, successor: Stamp) {
	sample := rs.Sample{now_ms = 5}
	command := rs.Command{event = {op = .Reserve}}
	decision := rs.prepare(f.out, f.plan, f.header.identity, 1, sample, command, f.scratch)
	if !testing.expect_value(t, decision.status, rs.Status.Prepared) {return}
	receipt: Prompt_Receipt
	receipt.kind, receipt.op, receipt.now_ms = .Carry, .Reserve, decision.record.now_ms
	return append_prompt_internal(&f.owner, f.token, f.stamp, f.out, f.binding, f.anchor, sample, command, decision.record, receipt, nil, nil, f.scratch, nil, nil, select_fn, nil, writer_close, writer_ctx)
}

// A run at revision 2.
@(private = "file")
pf_appended :: proc(t: ^testing.T, f: ^Prompt_Fix) -> bool {
	if !pf_create(t, f) {return false}
	result, successor := pf_append(t, f)
	f.out, f.scratch = f.scratch, f.out
	f.stamp = successor
	return testing.expect_value(t, result.status.reason, Reason.None)
}

@(private = "file")
pf_wiped :: proc(f: ^Prompt_Fix) -> bool {
	return f.a.revision == 0 && f.b.revision == 0 && f.a.header == (rs.Header{}) && f.b.header == (rs.Header{})
}

@(private = "file")
PF_IMAGE_BYTES :: HEADER_BYTES + PROMPT_FRAME_BYTES + SEAL_BYTES

@(private = "file")
PF_JOURNAL :: "0000000000000007/journal"

@(private = "file")
PF_SWAP :: "0000000000000007/swap"

// One synthetic interruption after the first byte, then short native IO.
@(private = "file")
pf_copy_transfer :: proc(fd: posix.FD, data: []u8, base: int, write: bool, interrupted: ^bool) -> bool {
	done := 0
	retries := 0
	for done < len(data) {
		at := base + done
		n: int
		eintr := at == 1 && !interrupted^
		if eintr {
			interrupted^ = true
			n = -1
		} else {
			n, eintr = native_transfer(i32(fd), data[done:done+1], i64(at), write)
		}
		if eintr && retries < 16 {
			retries += 1
			continue
		}
		if n <= 0 || n > 1 {return false}
		done += n
		retries = 0
	}
	return true
}

@(private = "file")
pf_image :: proc(fd: posix.FD, bytes: ^[PF_IMAGE_BYTES]u8) -> (Metadata, bool) {
	meta, stat_ok := fd_metadata(i32(fd))
	if !stat_ok || meta.size != PF_IMAGE_BYTES {return {}, false}
	count, ok := transfer_all(i32(fd), bytes[:], 0, false, native_transfer)
	if !ok || count != len(bytes) {return {}, false}
	tail: [1]u8
	for _ in 0 ..= 16 {
		n, eintr := native_transfer(i32(fd), tail[:], PF_IMAGE_BYTES, false)
		if !eintr {return meta, n == 0}
	}
	return {}, false
}

@(private = "file")
pf_copy_bytes :: proc(from, to: posix.FD) -> bool {
	buffer: [128]u8
	read_interrupt, write_interrupt: bool
	for offset := 0; offset < PF_IMAGE_BYTES; offset += len(buffer) {
		data := buffer[:min(len(buffer), PF_IMAGE_BYTES-offset)]
		if !pf_copy_transfer(from, data, offset, false, &read_interrupt) ||
		   !pf_copy_transfer(to, data, offset, true, &write_interrupt) {return false}
	}
	return read_interrupt && write_interrupt
}

@(private = "file")
pf_checked_image :: proc(root: posix.FD, name: cstring, want: Metadata, bytes: ^[PF_IMAGE_BYTES]u8) -> bool {
	fd := posix.openat(root, name, {.NOFOLLOW})
	if fd < 0 {return false}
	actual: [PF_IMAGE_BYTES]u8
	meta, read := pf_image(fd, &actual)
	closed := posix.close(fd) == .OK
	return closed && read && meta.device == want.device && meta.inode == want.inode && actual == bytes^
}

// The copy is proven independently of the replay verdict.
@(private = "file")
pf_copy_journal :: proc(t: ^testing.T, f: ^Prompt_Fix) -> bool {
	from := posix.openat(f.root, PF_JOURNAL, {.NOFOLLOW})
	if !testing.expect(t, from >= 0) {return false}
	to := posix.openat(f.root, PF_SWAP, {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
	prepared := false
	closed_to := true
	if testing.expect(t, to >= 0) {
		prepared = pf_prepare_replacement(t, f, from, to)
		closed_to = testing.expect(t, posix.close(to) == .OK, "close prepared image")
	}
	closed_from := testing.expect(t, posix.close(from) == .OK, "close original image")
	return prepared && closed_to && closed_from
}

@(private = "file")
pf_prepare_replacement :: proc(t: ^testing.T, f: ^Prompt_Fix, from, to: posix.FD) -> bool {
	original, valid := pf_image(from, &f.copy_bytes)
	if !testing.expect(t, valid, "fixture source image has the exact revision-two size") {return false}
	if !testing.expect(t, pf_copy_bytes(from, to), "short transfers and interruptions complete") {return false}
	reread, actual: [PF_IMAGE_BYTES]u8
	source, source_ok := pf_image(from, &reread)
	if !testing.expect(t, source_ok && source.device == original.device &&
		source.inode == original.inode && reread == f.copy_bytes, "original image unchanged") {return false}
	copied, read := pf_image(to, &actual)
	if !testing.expect(t, read, "replacement image has the exact size and EOF") {return false}
	f.copy_meta = copied
	return testing.expect(t, actual == reread && original.device == copied.device &&
		original.inode != copied.inode, "replacement has identical bytes and a distinct inode")
}

@(private = "file")
pf_check_copy :: proc(t: ^testing.T) {
	f: Prompt_Fix
	defer pf_close(&f)
	if !pf_appended(t, &f) || !pf_copy_journal(t, &f) {return}
	testing.expect(t, pf_checked_image(f.root, PF_SWAP, f.copy_meta, &f.copy_bytes))
	testing.expect(t, !pf_checked_image(f.root, PF_JOURNAL, f.copy_meta, &f.copy_bytes), "omitted rename")
	fd := posix.openat(f.root, PF_SWAP, {.RDWR, .NOFOLLOW})
	if !testing.expect(t, fd >= 0) {return}
	defer testing.expect(t, posix.close(fd) == .OK)
	b := f.copy_bytes[0] ~ 1
	testing.expect_value(t, posix.pwrite(fd, &b, 1, 0), 1)
	testing.expect(t, !pf_checked_image(f.root, PF_SWAP, f.copy_meta, &f.copy_bytes), "wrong byte")
	testing.expect_value(t, posix.ftruncate(fd, 1), posix.result.OK)
	testing.expect(t, !pf_checked_image(f.root, PF_SWAP, f.copy_meta, &f.copy_bytes), "short image")
}

// Puts a same-header image under the journal name once it has been synced.
@(private = "file")
pf_swap_after_sync :: proc "contextless" (file, directory: i32) -> Reason {
	if r := sync_selected(file, directory); r != .None {return r}
	if posix.renameat(posix.FD(directory), "swap", posix.FD(directory), "journal") != .OK {return .Invalid}
	return .None
}

@(private = "file")
pf_replace_lock :: proc "contextless" (root: posix.FD) -> bool {
	if posix.renameat(root, "owner.lock", root, "lock.aside") != .OK {return false}
	fd := posix.openat(root, "owner.lock", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
	return fd >= 0 && posix.close(fd) == .OK
}

@(private = "file")
pf_lock_lost_during_replay :: proc(ctx: rawptr, prior, next: ^rs.Workspace, record: ^rs.Record, receipt: ^Prompt_Receipt, chain: ^Prompt_Chain) -> Reason {
	f := cast(^Prompt_Fix)ctx
	return pf_replace_lock(f.root) ? .None : .IO
}

// The cursor names the journal that was synced, or nothing is published.
@(test)
prompt_reopen_keeps_one_pinned_image :: proc(t: ^testing.T) {
	Case :: enum {Stable, Swapped_Image, Replaced_Lock, Close_Image, Close_Directory, Close_Both, Exhausted_Cursor}
	for which in Case {
		f: Prompt_Fix
		defer pf_close(&f)
		if !pf_appended(t, &f) {return}
		barrier: Barrier = sync_selected
		observe: Prompt_Observer
		release := Release_Fixture{}
		want := Reason.None
		switch which {
		case .Stable:
		case .Swapped_Image:
			if !pf_copy_journal(t, &f) {return}
			barrier, want = pf_swap_after_sync, .Ownership_Lost
		case .Replaced_Lock: observe, want = pf_lock_lost_during_replay, .Ownership_Lost
		case .Close_Image: release.fail, want = 1, .IO
		case .Close_Directory: release.fail, want = 2, .IO
		case .Close_Both: release.fail, want = 3, .IO
		case .Exhausted_Cursor:
			f.owner.cursor, want = max(u64), .Limit
		}
		head, chain, summary, stamp, status := reopen_prompt_through(&f.owner, f.token, f.header, f.binding, f.anchor, nil, nil, observe, &f, f.a, f.b, barrier, release_fixture, &release)
		testing.expectf(t, status.reason == want, "%v: %v", which, status.reason)
		if which == .Swapped_Image {
			testing.expect(t, pf_checked_image(f.root, PF_JOURNAL, f.copy_meta, &f.copy_bytes), "synced swap selected the prepared image")
		}
		if which == .Stable {
			testing.expect(t, head != nil && summary.revision == 2 && stamp.revision == 2 && f.owner.recovery_required)
			testing.expect(t, release.calls == 2 && !release.kinds[0] && release.kinds[1])
			continue
		}
		testing.expectf(t, head == nil && chain == (Prompt_Chain{}) && summary == (Summary{}) && stamp == (Stamp{}) && status.revision == 0, "%v published", which)
		testing.expectf(t, pf_wiped(&f) && f.owner.active_stamp == (Stamp{}) && f.owner.workspace == nil, "%v kept", which)
		testing.expectf(t, f.owner.poisoned == (want == .Ownership_Lost), "%v owner", which)
	}
}

@(private = "file")
Pf_Replace :: enum {None, Journal, Directory, Lock}

// lifetime: the test frame.
@(private = "file")
Pf_After :: struct {
	f: ^Prompt_Fix,
	what: Pf_Replace,
	changed: bool,
}

@(private = "file")
pf_after_walk :: proc(ctx: rawptr) {
	after := cast(^Pf_After)ctx
	root := after.f.root
	switch after.what {
	case .None: after.changed = true
	case .Journal: after.changed = posix.renameat(root, PF_SWAP, root, PF_JOURNAL) == .OK
	case .Directory: after.changed = posix.renameat(root, "0000000000000007", root, "aside") == .OK
	case .Lock: after.changed = pf_replace_lock(root)
	}
}

@(private = "file")
pf_named_stat :: proc(root: posix.FD, name: cstring) -> (posix.stat_t, bool) {
	meta: posix.stat_t
	ok := sys_lstatat(root, name, &meta) == .OK
	return meta, ok
}

@(private = "file")
pf_same_name :: proc(root: posix.FD, name: cstring, want: posix.stat_t) -> bool {
	got, valid := pf_named_stat(root, name)
	return valid && got.st_dev == want.st_dev && got.st_ino == want.st_ino
}

// The check approves only what is still selected after its walk, and only a
// lost binding revokes the live owner.
@(test)
prompt_owner_check_confirms_after_the_walk :: proc(t: ^testing.T) {
	for what in Pf_Replace {
		f: Prompt_Fix
		defer pf_close(&f)
		if !pf_appended(t, &f) || !pf_copy_journal(t, &f) {return}
		before, exists := pf_named_stat(f.root, "0000000000000007")
		lock, locked := pf_named_stat(f.root, "owner.lock")
		if !testing.expect(t, exists && locked) {return}
		after := Pf_After{f = &f, what = what}
		release := Release_Fixture{}
		got := check_prompt_owner_through(&f.owner, f.token, f.stamp, f.out, f.anchor, pf_after_walk, &after, release_fixture, &release)
		if !testing.expect(t, after.changed, "the requested replacement ran successfully") {return}
		if what == .Journal {
			testing.expect(t, pf_checked_image(f.root, PF_JOURNAL, f.copy_meta, &f.copy_bytes), "walk swap selected the prepared image")
		} else if what == .Directory {
			testing.expect(t, pf_same_name(f.root, "aside", before) &&
				pf_checked_image(f.root, "aside/swap", f.copy_meta, &f.copy_bytes), "run directory moved to aside")
			_, still := pf_named_stat(f.root, "0000000000000007")
			testing.expect(t, !still && posix.errno() == .ENOENT)
		} else if what == .Lock {
			new_lock, created := pf_named_stat(f.root, "owner.lock")
			testing.expect(t, created && new_lock.st_dev == lock.st_dev && new_lock.st_ino != lock.st_ino &&
				pf_same_name(f.root, "lock.aside", lock), "owner lock replaced with a distinct inode")
		}
		lost := what != .None
		testing.expectf(t, got == (lost ? Reason.Ownership_Lost : .None), "%v: %v", what, got)
		testing.expectf(t, f.owner.poisoned == lost && (f.owner.active_stamp == (Stamp{})) == lost, "%v owner", what)
		testing.expectf(t, release.calls == 2, "%v: %d releases", what, release.calls)
	}

	f: Prompt_Fix
	defer pf_close(&f)
	if !pf_appended(t, &f) {return}
	testing.expect_value(t, check_prompt_owner(&f.owner, f.token + 1, f.stamp, f.out, f.anchor), Reason.Ownership_Lost)
	testing.expect(t, !f.owner.poisoned && f.owner.active_stamp == f.stamp)
	stale := f.stamp
	stale.cursor -= 1
	testing.expect_value(t, check_prompt_owner(&f.owner, f.token, stale, f.out, f.anchor), Reason.Stale)
	for mask in u8(1) ..= 3 {
		release := Release_Fixture{fail = mask}
		got := check_prompt_owner_through(&f.owner, f.token, f.stamp, f.out, f.anchor, nil, nil, release_fixture, &release)
		testing.expectf(t, got == .IO && release.calls == 2 && !f.owner.poisoned, "close mask %d: %v", mask, got)
	}
	testing.expect_value(t, check_prompt_owner(&f.owner, f.token, f.stamp, f.out, f.anchor), Reason.None)
}

@(private = "file")
pf_failed_close :: proc "contextless" (fd: i32, ctx: rawptr) -> bool {
	posix.close(posix.FD(fd))
	return false
}

// Closes the writer, then takes pending away or puts another file in its place.
// lifetime: the test frame.
@(private = "file")
Pf_Substitute :: struct {
	root: posix.FD,
	replace: bool,
}

@(private = "file")
pf_substitute_pending :: proc "contextless" (fd: i32, ctx: rawptr) -> bool {
	s := cast(^Pf_Substitute)ctx
	if posix.close(posix.FD(fd)) != .OK {return false}
	if posix.unlinkat(s.root, "0000000000000007/pending", {}) != .OK {return false}
	if !s.replace {return true}
	other := posix.openat(s.root, "0000000000000007/pending", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
	return other >= 0 && posix.close(other) == .OK
}

// Nothing is selected unless the writer closed and the same candidate reopens.
// prompt_cut_select would report an unknown commit if it were reached.
@(test)
prompt_selection_follows_a_checked_writer_close :: proc(t: ^testing.T) {
	Fault :: enum {Close, Missing, Substituted}
	for fault in Fault {
		for appending in ([2]bool{false, true}) {
			f: Prompt_Fix
			defer pf_close(&f)
			if appending {
				if !pf_create(t, &f) {return}
			} else {
				if !pf_open(t, &f) {return}
			}
			sub := Pf_Substitute{root = f.root, replace = fault == .Substituted}
			close_fn: Release = pf_substitute_pending
			if fault == .Close {close_fn = pf_failed_close}
			result: Commit_Result
			stamp: Stamp
			if appending {
				result, stamp = pf_append(t, &f, prompt_cut_select, close_fn, &sub)
			} else {
				result, stamp = create_prompt_internal(&f.owner, f.token, f.header, f.binding, f.anchor, f.out, nil, nil, prompt_cut_select, nil, close_fn, &sub)
			}
			want := fault == .Close ? Reason.IO : .Ownership_Lost
			testing.expectf(t, result.status.reason == want && stamp == (Stamp{}), "%v append %v: %v", fault, appending, result.status.reason)
			testing.expectf(t, f.owner.poisoned == (fault != .Close), "%v append %v owner", fault, appending)
			head, _, summary, read := committed_prompt(i32(f.root), f.header, f.plan, f.anchor, nil, nil, nil, nil, f.a, f.b)
			if appending {
				testing.expectf(t, read.reason == .None && head != nil && summary.revision == 1, "%v kept journal: %v", fault, read.reason)
			} else {
				testing.expectf(t, read.reason == .Incomplete && head == nil, "%v absent journal: %v", fault, read.reason)
			}
		}
	}
}

// lifetime: the test frame.
@(private = "file")
Pf_Detach :: struct {
	root: posix.FD,
	renamed: bool,
}

// Takes the pinned journal's name away, leaving the lock and the directory.
@(private = "file")
pf_detach_journal :: proc(ctx: rawptr) {
	d := cast(^Pf_Detach)ctx
	d.renamed = posix.renameat(d.root, "0000000000000007/journal", d.root, "0000000000000007/spare") == .OK
}

// An append that finds its journal detached before the cleanup revokes the
// owner it validated. prompt_cut_select would report an unknown commit if the
// publication were reached. A wrong token revokes nothing.
@(test)
prompt_append_revokes_on_early_binding_loss :: proc(t: ^testing.T) {
	f: Prompt_Fix
	defer pf_close(&f)
	if !pf_create(t, &f) {return}
	sample := rs.Sample{now_ms = 5}
	command := rs.Command{event = {op = .Reserve}}
	decision := rs.prepare(f.out, f.plan, f.header.identity, 1, sample, command, f.scratch)
	if !testing.expect_value(t, decision.status, rs.Status.Prepared) {return}
	receipt: Prompt_Receipt
	receipt.kind, receipt.op, receipt.now_ms = .Carry, .Reserve, decision.record.now_ms

	refused, none := append_prompt_internal(&f.owner, f.token + 1, f.stamp, f.out, f.binding, f.anchor, sample, command, decision.record, receipt, nil, nil, f.scratch, nil, nil, prompt_cut_select, nil)
	testing.expect(t, refused.status.reason == .Ownership_Lost && none == (Stamp{}))
	testing.expect(t, !f.owner.poisoned && f.owner.active_stamp == f.stamp && f.owner.workspace == f.out)

	// A regular private pending file that the cleanup would otherwise unlink.
	pending := posix.openat(f.root, "0000000000000007/pending", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, pending >= 0) {return}
	left, described := fd_metadata(i32(pending))
	testing.expect(t, posix.close(pending) == .OK)
	if !testing.expect(t, described) {return}

	decision = rs.prepare(f.out, f.plan, f.header.identity, 1, sample, command, f.scratch)
	if !testing.expect_value(t, decision.status, rs.Status.Prepared) {return}
	detach := Pf_Detach{root = f.root}
	result, successor := append_prompt_internal(&f.owner, f.token, f.stamp, f.out, f.binding, f.anchor, sample, command, decision.record, receipt, nil, nil, f.scratch, nil, nil, prompt_cut_select, nil, native_release, nil, pf_detach_journal, &detach)
	if !testing.expect(t, detach.renamed) {return}
	testing.expectf(t, result.status.phase == .Validate && result.status.reason == .Ownership_Lost, "%v %v", result.status.phase, result.status.reason)
	testing.expect(t, successor == (Stamp{}) && result.status.revision == 0)
	testing.expect(t, f.owner.poisoned && f.owner.active_stamp == (Stamp{}))
	testing.expect(t, f.owner.workspace == nil && f.owner.plan == nil)
	testing.expect(t, f.scratch.revision == 0 && f.scratch.header == (rs.Header{}))

	after := posix.openat(f.root, "0000000000000007/pending", {})
	if !testing.expect(t, after >= 0) {return}
	defer posix.close(after)
	kept, read := fd_metadata(i32(after))
	testing.expect(t, read && kept.inode == left.inode && kept.size == 0)
	selected := posix.openat(f.root, "0000000000000007/journal", {})
	testing.expect(t, selected < 0)
	if selected >= 0 {posix.close(selected)}
}

// A read whose descriptors do not close publishes nothing and leaves the
// borrowed root open. An earlier failure keeps its reason.
@(test)
prompt_committed_read_settles_both_descriptors :: proc(t: ^testing.T) {
	f: Prompt_Fix
	defer pf_close(&f)
	if !pf_appended(t, &f) {return}
	for mask in u8(1) ..= 3 {
		release := Release_Fixture{fail = mask}
		head, chain, summary, status := committed_prompt_through(i32(f.root), f.header, f.plan, f.anchor, nil, nil, nil, nil, f.a, f.b, release_fixture, &release)
		testing.expectf(t, status.reason == .IO && status.revision == 0, "mask %d: %v", mask, status.reason)
		testing.expectf(t, head == nil && chain == (Prompt_Chain{}) && summary == (Summary{}) && pf_wiped(&f), "mask %d published", mask)
		testing.expectf(t, release.calls == 2 && !release.kinds[0] && release.kinds[1], "mask %d releases", mask)
		_, open := fd_metadata(i32(f.root))
		testing.expect(t, open)
	}
	head, _, summary, status := committed_prompt(i32(f.root), f.header, f.plan, f.anchor, nil, nil, nil, nil, f.a, f.b)
	testing.expect(t, status.reason == .None && head != nil && summary.revision == 2)

	fd := posix.openat(f.root, "0000000000000007/journal", {.RDWR})
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(fd)
	byte_at: [1]u8
	testing.expect(t, posix.pread(fd, &byte_at[0], 1, HEADER_BYTES + 40) == 1)
	byte_at[0] ~= 0xff
	testing.expect(t, posix.pwrite(fd, &byte_at[0], 1, HEADER_BYTES + 40) == 1)
	release := Release_Fixture{fail = 3}
	_, _, _, damaged := committed_prompt_through(i32(f.root), f.header, f.plan, f.anchor, nil, nil, nil, nil, f.a, f.b, release_fixture, &release)
	testing.expect_value(t, damaged.reason, Reason.Corrupt)
}

// reopen_prompt retires the cursor before it judges its arguments, so a refusal
// leaves nothing in the storage it was handed. A wrong token retires nothing.
@(test)
prompt_reopen_refusal_wipes_retired_workspaces :: proc(t: ^testing.T) {
	Case :: enum {No_Plan, Foreign_Identity, Alias, No_First, No_Second}
	for which in Case {
		f: Prompt_Fix
		defer pf_close(&f)
		if !pf_appended(t, &f) {return}
		// f.out is the live head; f.a holds a copy of it.
		f.a^ = f.out^
		head, _, summary, stamp, status := reopen_prompt(&f.owner, f.token + 1, f.header, f.binding, f.anchor, nil, nil, nil, nil, f.out, f.a)
		testing.expectf(t, status.reason == .Ownership_Lost && head == nil, "%v wrong token: %v", which, status.reason)
		testing.expectf(t, f.out.revision == 2 && f.a.revision == 2 && f.owner.workspace == f.out && !f.owner.poisoned, "%v wrong token wiped", which)

		binding := f.binding
		a, b := f.out, f.a
		switch which {
		case .No_Plan: binding.plan = nil
		case .Foreign_Identity: binding.identity.run_id += 1
		case .Alias: b = a
		case .No_First: a, b = nil, f.out
		case .No_Second: b = nil
		}
		chain: Prompt_Chain
		head, chain, summary, stamp, status = reopen_prompt(&f.owner, f.token, f.header, binding, f.anchor, nil, nil, nil, nil, a, b)
		testing.expectf(t, status.reason == .Invalid && head == nil && chain == (Prompt_Chain{}) && summary == (Summary{}) && stamp == (Stamp{}), "%v: %v", which, status.reason)
		testing.expectf(t, f.owner.workspace == nil, "%v kept the cursor", which)
		for supplied in ([2]^rs.Workspace{a, b}) {
			if supplied == nil {continue}
			testing.expectf(t, supplied.revision == 0 && supplied.header == (rs.Header{}), "%v kept a head", which)
		}
	}

	f: Prompt_Fix
	defer pf_close(&f)
	if !pf_appended(t, &f) {return}
	head, _, summary, _, status := reopen_prompt(&f.owner, f.token, f.header, f.binding, f.anchor, nil, nil, nil, nil, f.a, f.b)
	testing.expect(t, status.reason == .None && head != nil && summary.revision == 2 && f.owner.recovery_required)
}

// Paired create releases the pinned candidate and the directory after the
// selection, a paired append the pin, the source image and the directory. The
// writer has its own checked close and still selects nothing when it fails.
@(test)
prompt_late_close_failures_keep_the_pair_and_reach_owner_close :: proc(t: ^testing.T) {
	for create_fail in 0 ..= 2 {
		f: Prompt_Fix
		defer pf_close(&f)
		if !pf_open(t, &f) {return}
		fault: Release_Count
		late_arm(&f.owner, &fault, create_fail)
		created, stamp := create_prompt(&f.owner, f.token, f.header, f.binding, f.anchor, f.out)
		if !testing.expect_value(t, created.status.reason, Reason.None) {return}
		testing.expect(t, fault.calls == 2 && stamp.digest == created.digest)
		head, _, summary, read := committed_prompt(i32(f.root), f.header, f.plan, f.anchor, nil, nil, nil, nil, f.a, f.b)
		testing.expect(t, read.reason == .None && head != nil && summary.digest == created.digest)
		f.owner.release_probe = {}
		testing.expect_value(t, close(&f.owner, f.token).reason, Reason.IO if create_fail != 0 else Reason.None)
	}
	for append_fail in 1 ..= 3 {
		f: Prompt_Fix
		defer pf_close(&f)
		if !pf_create(t, &f) {return}
		fault: Release_Count
		late_arm(&f.owner, &fault, append_fail)
		result, successor := pf_append(t, &f)
		if !testing.expect_value(t, result.status.reason, Reason.None) {return}
		testing.expect(t, fault.calls == 3 && successor.revision == 2 && successor.digest == result.digest)
		head, _, summary, read := committed_prompt(i32(f.root), f.header, f.plan, f.anchor, nil, nil, nil, nil, f.a, f.b)
		testing.expect(t, read.reason == .None && head != nil && summary.revision == 2 && summary.digest == result.digest)
		f.owner.release_probe = {}
		testing.expect_value(t, close(&f.owner, f.token).reason, Reason.IO)
	}
	f: Prompt_Fix
	defer pf_close(&f)
	if !pf_create(t, &f) {return}
	result, successor := pf_append(t, &f, writer_close = pf_failed_close)
	testing.expect(t, result.status.reason == .IO && successor == (Stamp{}))
	_, _, summary, read := committed_prompt(i32(f.root), f.header, f.plan, f.anchor, nil, nil, nil, nil, f.a, f.b)
	testing.expect(t, read.reason == .None && summary.revision == 1)
}
