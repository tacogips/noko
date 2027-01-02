package runhost

import fr "../flowrun"
import rc "../recovery"
import rs "../runstate"
import st "../runstore"

@(private)
Watch_Proposal :: struct {
	input, usage: rc.Watch_Replay_Input,
	sequence: u64,
	replacement_expiry: u64, // live arbitration only
}

@(private)
Watch_Selection :: struct {
	before, attachment: st.Digest,
	record: rs.Record,
	visited: bool,
}

// The current cursor has already validated the prefix. The candidate scanner
// must prove that exact digest at the boundary and see exactly this new row.
@(private)
watch_candidate_row :: proc(ctx: rawptr, previous, _, evidence: st.Digest, r: rs.Record) -> bool {
	c := (^Watch_Selection)(ctx)
	if r.revision < c.record.revision {return !c.visited}
	if c.visited || r != c.record || previous != c.before || evidence != c.attachment {return false}
	c.visited = true
	return true
}

@(private)
watch_stage_scalar :: proc(f: ^Watch_Fold, input: rc.Watch_Replay_Input) -> (rs.Ref, st.Reason) {
	wire, valid := rc.encode_watch_input(input)
	if !valid {return {}, .Invalid}
	return watch_stage_blob(f.reader.dir, f.reader.device, wire[:], f.scratch[:])
}

@(private)
watch_stage_engine :: proc(f: ^Watch_Fold, e: ^rc.Engine) -> (rs.Ref, st.Reason) {
	n, _, valid := rc.export(e, f.image[:])
	if !valid {return {}, .Invalid}
	ref, reason := watch_stage_blob(f.reader.dir, f.reader.device, f.image[:n], f.scratch[:])
	when RUNHOST_DRIVER {
		if reason == .None {cut_point("watch_image_synced", cut.op, cut.attempt, cut.revision)}
	}
	return ref, reason
}

@(private)
watch_stage_reservations :: proc(f: ^Watch_Fold, after: ^rs.Workspace, record: rs.Record, row: ^st.Watch_Delta) -> st.Reason {
	for i in 0 ..< record.issued_count {
		key := record.issued[i]
		if fr.plan_node_kind(f.plan, key.ticket.step) != .Agent {continue}
		if rc.init(&f.next, after.header, f.policy, key, record.revision, record.now_ms) != .Ok {return .Invalid}
		image, reason := watch_stage_engine(f, &f.next)
		if reason != .None {return reason}
		row.changes[row.count] = {key = key, epoch = record.revision, engine_after = f.next.revision, after = image}
		row.count += 1
	}
	return .None
}

@(private)
watch_stage_decision :: proc(f: ^Watch_Fold, before: ^rs.Workspace, r: rs.Record, proposal: Watch_Proposal) -> (st.Watch_Change, st.Reason) {
	input := proposal.input
	key := r.event.key
	line := watch_line(f, key.ticket)
	entry, active := watch_active(before, key)
	if line == nil || line.key != key || !active {return {}, .Invalid}
	if input.sample != (rs.Sample{now_ms = r.now_ms}) || input.route != f.route {return {}, .Invalid}
	result := rc.replay_watch_input(&line.engine, &f.next, before, input)
	if !result.committed {return {}, .Invalid}
	debit, valid := watch_operation(r, input, result, &f.next)
	if !valid {return {}, .Invalid}
	input_ref, reason := watch_stage_scalar(f, input)
	if reason != .None {return {}, reason}
	engine := &f.next
	usage_ref: rs.Ref
	if proposal.usage != {} {
		usage := rc.replay_watch_input(engine, &f.paired, before, proposal.usage)
		if !usage.committed || usage.status != .Applied {return {}, .Invalid}
		usage_ref, reason = watch_stage_scalar(f, proposal.usage)
		if reason != .None {return {}, reason}
		engine = &f.paired
	}
	image, staged := watch_stage_engine(f, engine)
	if staged != .None {return {}, staged}
	epoch := r.revision if r.event.op == .Dispatch else entry.dispatch_revision
	change := st.Watch_Change{
		key = key, epoch = epoch, sequence = proposal.sequence,
		engine_before = line.engine.revision, engine_after = engine.revision,
		before = line.image, after = image, input = input_ref, accounting = usage_ref,
		decision = watch_decision_code(result), charge = u32(debit != .None),
	}
	return change, .None
}

// Build a frozen candidate and run the same fold that a fresh owner will run.
// The caller owns two separate heap folds and swaps them only after selection.
@(private)
watch_prepare_delta :: proc(current, provisional: ^Watch_Fold, before, after: ^rs.Workspace,
                            stamp: st.Stamp, record: rs.Record, proposal: Watch_Proposal,
                            selection: ^Watch_Selection) -> st.Reason {
	if current == nil || provisional == nil || current == provisional || selection == nil ||
	   before == nil || after == nil || before == after || current.plan == nil ||
	   stamp.identity != record.identity || stamp.revision != record.expected ||
	   after.revision != record.revision || record.issued_count > len(record.issued) {return .Invalid}
	selection^ = {}
	provisional^ = current^
	row := st.Watch_Delta{
		revision = record.revision, sample_ms = record.now_ms,
		previous = current.reader.previous, expected_head = stamp.digest,
	}
	// A scheduler stop supersedes a proposal. Its row never carries the
	// unselected claim, progress, delivery or charge.
	if record.event.op == .Reserve {
		if reason := watch_stage_reservations(provisional, after, record, &row); reason != .None {return reason}
	} else if proposal != {} && (record.terminal.cause == .None || record.event.op == .Complete) {
		change, reason := watch_stage_decision(provisional, before, record, proposal)
		if reason != .None {return reason}
		row.changes[0], row.count = change, 1
	}
	bytes, commitment, valid := st.encode_watch_delta(row, record)
	if !valid {return .Invalid}
	_, staged := watch_stage_blob(provisional.reader.dir, provisional.reader.device, bytes[:], provisional.scratch[:])
	if staged != .None {return staged}
	when RUNHOST_DRIVER {cut_point("watch_delta_synced", cut.op, cut.attempt, cut.revision)}
	// The candidate's successor hash is checked by runstore; the fold only
	// needs a nonzero image digest to distinguish a missing frame.
	if !watch_fold_record(provisional, before, after, stamp.digest, commitment, commitment, record) {return .Corrupt}
	selection^ = {before = stamp.digest, attachment = commitment, record = record}
	return .None
}
