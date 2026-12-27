package webeditor

@(private)
RECEIPT_MAGIC :: "noko-editor-receipt-v1\n"
@(private)
SEAL_MAGIC :: "noko-editor-receipt-seal-v1\n"
RECEIPT_SEAL_SIZE :: len(SEAL_MAGIC) + REVISION_LEN

@(private)
RECEIPT_FIXED :: len(RECEIPT_MAGIC) + 1 + 16 + 2 + 1 + REVISION_LEN * 2

receipt_size :: proc(r: ^Receipt) -> int {
	if r.count > EXECUTIONS {return RECEIPT_LIMIT + REVISION_LEN + 1}
	size := RECEIPT_FIXED + 3 + r.label.n + r.profile.n + r.source.n
	for i in 0 ..< r.count {
		row := &r.rows[i]
		size += 7 + row.step.n + row.node.n
	}
	return size
}

@(private)
receipt_valid :: proc(r: ^Receipt) -> bool {
	if r.slot >= RECEIPT_SLOTS || r.count > EXECUTIONS ||
	   !receipt_label(text(&r.label)) || !public_id(text(&r.profile)) ||
	   !public_id(text(&r.source)) || !receipt_hex(string(r.revision[:])) {return false}
	for i in 0 ..< r.count {
		row := &r.rows[i]
		if row.serial != i + 1 || row.index >= STEPS_MAX ||
		   !public_id(text(&row.step)) || !public_id(text(&row.node)) {return false}
		for j in 0 ..< i {
			prev := &r.rows[j]
			if prev.index == row.index || text(&prev.step) == text(&row.step) {return false}
		}
		if i + 1 < r.count && row.outcome != .Succeeded {return false}
	}
	last := r.rows[r.count - 1].outcome if r.count > 0 else Outcome.Pending
	switch r.end {
	case .Open: return last == .Pending || last == .Succeeded
	case .Succeeded: return r.count > 0 && last == .Succeeded
	case .Failed: return r.count > 0 && last == .Failed
	case .Cancelled: return r.count == 0 || last == .Succeeded
	}
	return false
}

@(private)
write_part :: proc(out: []u8, at: ^int, part: string) {
	out[at^] = u8(len(part))
	at^ += 1
	at^ += copy(out[at^:], part)
}

// The returned extent is borrowed from out.
receipt_encode :: proc(r: ^Receipt, out: []u8) -> (int, Revision, bool) {
	if !receipt_valid(r) {return 0, {}, false}
	size := receipt_size(r)
	if size > len(out) || size > RECEIPT_LIMIT {return 0, {}, false}
	at := copy(out, RECEIPT_MAGIC)
	out[at] = r.slot
	at += 1
	for value in ([2]u64{r.device, r.inode}) {
		encoded := u64_bytes(value)
		at += copy(out[at:], encoded[:])
	}
	write_part(out, &at, text(&r.label))
	write_part(out, &at, text(&r.profile))
	write_part(out, &at, text(&r.source))
	at += copy(out[at:], r.revision[:])
	out[at], out[at + 1], out[at + 2] = u8(r.count), u8(r.count >> 8), u8(r.end)
	at += 3
	for i in 0 ..< r.count {
		row := &r.rows[i]
		out[at], out[at + 1] = u8(row.serial), u8(row.serial >> 8)
		out[at + 2], out[at + 3] = u8(row.index), u8(row.index >> 8)
		out[at + 4] = u8(row.outcome)
		at += 5
		write_part(out, &at, text(&row.step))
		write_part(out, &at, text(&row.node))
	}
	sum := digest({"editor receipt snapshot v1", string(out[:at])})
	at += copy(out[at:], sum[:])
	return at, sum, at == size
}

@(private)
read_part :: proc(data: []u8, at: ^int) -> (Small, bool) {
	if at^ >= len(data) {return {}, false}
	n := int(data[at^])
	at^ += 1
	if n > ID_MAX || n > len(data) - at^ {return {}, false}
	value := small(string(data[at^:at^ + n]))
	at^ += n
	return value, true
}

// On failure the caller must discard the partially decoded scratch record.
receipt_decode :: proc(data: []u8, r: ^Receipt) -> (decoded: Revision, ok: bool) {
	if len(data) < RECEIPT_FIXED + 3 || len(data) > RECEIPT_LIMIT ||
	   string(data[:len(RECEIPT_MAGIC)]) != RECEIPT_MAGIC {return {}, false}
	body := data[:len(data) - REVISION_LEN]
	sum := digest({"editor receipt snapshot v1", string(body)})
	if string(sum[:]) != string(data[len(body):]) {return {}, false}
	r^ = {}
	at := len(RECEIPT_MAGIC)
	r.slot = body[at]
	at += 1
	r.device = take_u64(body, &at) or_return
	r.inode = take_u64(body, &at) or_return
	r.label = read_part(body, &at) or_return
	r.profile = read_part(body, &at) or_return
	r.source = read_part(body, &at) or_return
	if len(body) - at < REVISION_LEN + 3 {return {}, false}
	copy(r.revision[:], body[at:at + REVISION_LEN])
	at += REVISION_LEN
	r.count = u16(body[at]) | u16(body[at + 1]) << 8
	if r.count > EXECUTIONS || body[at + 2] > u8(Receipt_End.Cancelled) {return {}, false}
	r.end = Receipt_End(body[at + 2])
	at += 3
	for i in 0 ..< r.count {
		if len(body) - at < 5 || body[at + 4] > u8(Outcome.Failed) {return {}, false}
		row := &r.rows[i]
		row.serial = u16(body[at]) | u16(body[at + 1]) << 8
		row.index = u16(body[at + 2]) | u16(body[at + 3]) << 8
		row.outcome = Outcome(body[at + 4])
		at += 5
		row.step = read_part(body, &at) or_return
		row.node = read_part(body, &at) or_return
	}
	return sum, at == len(body) && receipt_valid(r)
}

receipt_seal :: proc(sum: Revision) -> (out: [RECEIPT_SEAL_SIZE]u8) {
	n := copy(out[:], SEAL_MAGIC)
	digest_bytes := sum
	copy(out[n:], digest_bytes[:])
	return
}

receipt_seal_matches :: proc(data: []u8, sum: Revision) -> bool {
	want := receipt_seal(sum)
	return string(data) == string(want[:])
}
