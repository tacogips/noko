package webeditor

RECEIPT_SLOTS :: 64
RECEIPT_LIMIT :: 32 * 1024
RECEIPT_ROW_MAX :: 160
RECEIPT_SEAL_LIMIT :: 128
RECEIPT_REPLY_MAX :: 512 + EXECUTIONS * 224
RECORDED_REPLY_MAX :: 512

Receipt_End :: enum u8 {
	Open,
	Succeeded,
	Failed,
	Cancelled,
}

Receipt_Row :: struct {
	serial, index: u16,
	step, node: Small,
	outcome: Outcome,
}

Receipt :: struct {
	slot: u8,
	label, profile, source: Small,
	device, inode: u64,
	revision: Revision,
	count: u16,
	end: Receipt_End,
	rows: [EXECUTIONS]Receipt_Row,
}

receipt_label :: proc(label: string) -> bool {
	return len(label) == 33 && label[0] == 'r' && receipt_hex(label[1:])
}

@(private)
receipt_hex :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		switch c {
		case '0' ..= '9', 'a' ..= 'f':
		case: return false
		}
	}
	return true
}

receipt_binding :: proc(r: ^Receipt, slot: int, profile: string, device, inode: u64) -> Status {
	if int(r.slot) != slot || text(&r.profile) != profile ||
	   r.device != device || r.inode != inode {return .Corrupt}
	return .Ok
}

receipt_admission :: proc(occupied: bool, free_slot, jobs, job_limit: int) -> Status {
	if occupied {return .Conflict}
	if free_slot < 0 || !fits(u64(jobs), 1, u64(job_limit)) {return .Unavailable}
	return .Ok
}

// used excludes the digest footer, which must still fit after the new row.
receipt_room :: proc(count, used: u64) -> bool {
	return fits(count, 1, EXECUTIONS) && fits(used, RECEIPT_ROW_MAX + REVISION_LEN, RECEIPT_LIMIT)
}

@(private)
receipt_pending :: proc(r: ^Receipt) -> bool {
	return r.count > 0 && r.rows[r.count - 1].outcome == .Pending
}

receipt_issue :: proc(r: ^Receipt, serial, index: u32, step, node: string) -> bool {
	if r.end != .Open || !receipt_room(u64(r.count), u64(receipt_size(r) - REVISION_LEN)) ||
	   receipt_pending(r) || serial != u32(r.count) + 1 || index >= STEPS_MAX ||
	   !public_id(step) || !public_id(node) {return false}
	for i in 0 ..< r.count {
		old := &r.rows[i]
		if u32(old.index) == index || text(&old.step) == step {return false}
	}
	r.rows[r.count] = {u16(serial), u16(index), small(step), small(node), .Pending}
	r.count += 1
	return true
}

receipt_settle :: proc(r: ^Receipt, serial: u32, outcome: Outcome, end: Receipt_End) -> bool {
	if r.end != .Open || r.count > EXECUTIONS || !receipt_pending(r) || serial != u32(r.count) {return false}
	if outcome == .Succeeded {
		if end != .Open && end != .Succeeded {return false}
	} else if outcome != .Failed || end != .Failed {
		return false
	}
	r.rows[r.count - 1].outcome = outcome
	r.end = end
	return true
}

receipt_stop :: proc(r: ^Receipt) -> bool {
	if r.end != .Open || r.count > EXECUTIONS || receipt_pending(r) {return false}
	r.end = .Cancelled
	return true
}

receipt_state :: proc(r: ^Receipt, sealed, active: bool) -> string {
	if sealed {
		#partial switch r.end {
		case .Succeeded: return "succeeded"
		case .Failed: return "failed"
		case .Cancelled: return "cancelled"
		}
	}
	if active && r.end == .Open {return "accepted" if r.count == 0 else "running"}
	return "uncertain"
}

receipt_outcome :: proc(r: ^Receipt, i: int, sealed: bool) -> Outcome {
	if !sealed && i == int(r.count) - 1 && (r.end == .Succeeded || r.end == .Failed) {return .Pending}
	return r.rows[i].outcome
}
