#+build darwin
package statestephost

import statestep ".."
import policy "../../cachepolicy"
import memory "../../memory"
import records "../../records"
import client "../../records/client"
import owner "../../records/owner"
import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:sys/posix"

TX_ROWS :: records.PAGE_STATE_PREFIX + "flow-tx-v1/"
TX_CHUNK :: 256 * 1024

@(private)
Transaction_Scope :: struct {
	base, owner, action, delivery, args: string, // borrowed from the work arena
	data: string, // checked, exact staged bytes, if the action takes a value
}

@(private)
Transaction_Receipt :: struct {
	delivery, args, output: string,
}

@(private)
Transaction_Manifest :: struct {
	version:     int,
	owner:       string,
	receipt:     Transaction_Receipt,
	queue:       []memory.Queue_Item,
	generations: []memory.Snapshot_Generation,
	pins:        []memory.Snapshot_Pin,
	intent:      [2]memory.Intent_Slot,
}

@(private)
Transaction_Write :: struct {
	key, text: string,
	revision:  u64,
	immutable: bool,
}

@(private)
Transaction :: struct {
	w:        ^Work,
	store:    ^client.Client,
	current:  Transaction_Manifest,
	revision: u64,
	next:     Transaction_Manifest,
	spare:    memory.Transaction_Value,
	retired:  [2]memory.Intent_Reference,
}

@(private)
tx_member :: proc(v: policy.Value, name: string) -> policy.Value {
	item, _ := policy.member(v, name)
	return item
}

@(private)
tx_arg :: proc(w: ^Work, name: string) -> policy.Value {
	return tx_member(w.config, name)
}

@(private)
tx_number :: proc(w: ^Work, name: string, fallback: i64 = 0) -> i64 {
	value, ok := policy.integer(tx_arg(w, name))
	return value if ok else fallback
}

@(private)
tx_encode_hex :: proc(dst: []u8, src: string) {
	digits := "0123456789abcdef"
	for b, i in transmute([]u8)src {
		dst[2*i] = digits[b >> 4]
		dst[2*i+1] = digits[b & 15]
	}
}

@(private)
tx_hex :: proc(w: ^Work, src: string) -> string {
	if len(src) > max(int)/2 {return ""}
	data, err := make([]u8, 2*len(src), w.a)
	if err != nil {return ""}
	tx_encode_hex(data, src)
	return string(data)
}

@(private)
tx_nibble :: proc(c: u8) -> u8 {
	return c - '0' if c <= '9' else c - 'a' + 10
}

@(private)
tx_decode_hex :: proc(dst: []u8, text: string) -> bool {
	if len(dst) > max(int)/2 || !statestep.lower_hex(text, 2*len(dst)) {return false}
	for i in 0 ..< len(dst) {
		dst[i] = tx_nibble(text[2*i]) << 4 | tx_nibble(text[2*i+1])
	}
	return true
}

@(private)
tx_hash :: proc(w: ^Work, src: string) -> string {
	digest: [32]u8
	hash.hash_string_to_buffer(.SHA256, src, digest[:])
	return tx_hex(w, string(digest[:]))
}

// Every field has a byte length and a separator. A null field has length -1.
@(private)
tx_tuple :: proc(w: ^Work, values: []string, null_index := -1) -> string {
	b := strings.builder_make(w.a)
	for value, i in values {
		policy.write_int(&b, -1 if i == null_index else i64(len(value)))
		put(&b, ":", value)
	}
	return tx_hash(w, strings.to_string(b))
}

@(private)
prepare_transaction :: proc(w: ^Work) -> statestep.Reason {
	if len(w.r.config) > statestep.MAX_CONFIG_BYTES {return .Limit}
	if reason := statestep.transaction_shape(w.r.op, w.config, false, w.a); reason != .None {return reason}
	if !statestep.unique_json(w.input, w.a) {return .Input}
	for m in w.input.members {
		if m.key == "rootDirectory" || m.key == "path" {return .Denied}
	}
	if !statestep.transaction_text(w.r.workflow, 512) || !statestep.transaction_text(w.r.node, 512) ||
	   !statestep.transaction_text(w.r.step, 512) || !statestep.lower_hex(string(w.r.request_id[:]), 32) {return .Denied}

	storage := tx_arg(w, "storage")
	family := statestep.family_of(w.r.op)
	kind := "queue"
	logical := tx_member(storage, "memoryId").text
	tag := "queue"
	node := w.r.node
	node_null := false
	if family == .Intent {
		kind = "intent"
		logical = tx_member(storage, "storeId").text
		tag = tx_member(storage, "scope").text
		node, node_null = "", true
		binding, err := strings.concatenate({logical, ":", tag}, w.a)
		if err != nil {return .Out_Of_Memory}
		count := 0
		for entry in w.r.allow {
			if entry.kind != .Intent {continue}
			count += 1
			if entry.name != binding {return .Denied}
		}
		if count != 1 {return .Denied}
	} else {
		allow_kind := statestep.Allow_Kind.Queue
		if family == .Snapshot {
			allow_kind = .Snapshot
			kind, tag = "snapshot", "checkpoint"
		}
		if !granted(w, allow_kind, logical) {return .Denied}
		if field, has := policy.member(storage, "workflowId"); has && field.text != w.r.workflow {return .Denied}
		if field, has := policy.member(storage, "nodeId"); has {
			node, node_null = field.text, field.kind == .Null
		}
		if field, has := policy.member(storage, "tag"); has {tag = field.text}
	}
	key := tx_tuple(w, {"flow-tx-v1", PRINCIPAL, w.r.dir, w.r.workflow, kind, logical, node, tag}, 6 if node_null else -1)
	base, err := strings.concatenate({TX_ROWS, key, "/"}, w.a)
	if err != nil {return .Out_Of_Memory}
	members, alloc := make([]policy.Member, len(w.config.members), w.a)
	if alloc != nil {return .Out_Of_Memory}
	budget := INPUT_LIMIT
	for m, i in w.config.members {
		members[i] = m
		if m.key == "storage" || m.key == "action" {continue}
		value, ok := render_value(w, m.value, &budget)
		if !ok {return .Template}
		members[i].value = value
	}
	w.config = object_of(w, members)
	if reason := statestep.transaction_shape(w.r.op, w.config, true, w.a); reason != .None {return reason}
	action := tx_arg(w, "action").text
	w.effect = statestep.effect_of(w.r.op, statestep.literal_load(w.r.op, w.config))
	w.scope = w.r.workflow
	rendered := tx_canonical(w, w.config)
	if len(rendered) > INPUT_LIMIT {return .Limit}
	w.tx = {base = base, action = action, delivery = string(w.r.request_id[:]),
	        args = tx_tuple(w, {key, statestep.op_id(w.r.op), action, w.r.node, w.r.step, rendered})}
	if family == .Queue && action == "enqueue" {
		w.tx.data = tx_canonical(w, tx_arg(w, "value"))
		if len(w.tx.data) > memory.QUEUE_MAX_VALUE {return .Limit}
	}
	if family == .Intent && action == "stage" {
		w.tx.data = tx_arg(w, "serializedJSON").text
		if len(w.tx.data) > memory.INTENT_MAX_VALUE {return .Limit}
		if _, ok := policy.parse(w.tx.data, w.a); !ok {return .Value}
	}
	if w.r.op == .Snapshot_Store {
		limit := int(tx_number(w, "maxPayloadBytes", statestep.SNAPSHOT_DEFAULT_BYTES))
		frame := min(limit + 10_000, 64 * 1024 * 1024)
		if len(rendered) > frame {return .Limit}
		if action == "commit" {
			w.tx.data = tx_canonical(w, tx_arg(w, "value"))
			metadata := len(policy.canonical(tx_arg(w, "context"), w.a)) + 512
			if len(w.tx.data) > limit || len(w.tx.data) > frame - metadata {return .Limit}
		}
	}
	return .None
}

// Sorted compact data with an explicit floating-point form. This preserves
// the pin's distinction between integer and floating-point JSON numbers.
@(private)
tx_canonical :: proc(w: ^Work, value: policy.Value) -> string {
	context.allocator = w.a
	b := strings.builder_make(w.a)
	tx_write_canonical(&b, value)
	return strings.to_string(b)
}

@(private)
tx_write_canonical :: proc(b: ^strings.Builder, value: policy.Value) {
	#partial switch value.kind {
	case .Array:
		put(b, "[")
		for item, i in value.items {
			if i != 0 {put(b, ",")}
			tx_write_canonical(b, item)
		}
		put(b, "]")
	case .Object:
		put(b, "{")
		for member, i in policy.sorted_members(value.members) {
			if i != 0 {put(b, ",")}
			put_quoted(b, member.key)
			put(b, ":")
			tx_write_canonical(b, member.value)
		}
		put(b, "}")
	case .Float:
		if value.float == 0 && math.sign_bit(value.float) {
			put(b, "-0.0")
		} else {
			at := strings.builder_len(b^)
			policy.write_float(b, value.float)
			digits := strings.to_string(b^)[at:]
			if strings.index_byte(digits, '.') < 0 && strings.index_byte(digits, 'e') < 0 {put(b, ".0")}
		}
	case:
		policy.write_canonical(b, value)
	}
}

@(private)
tx_bind_directory :: proc(w: ^Work, fd: posix.FD, root: posix.stat_t, create: bool) -> statestep.Reason {
	child: posix.stat_t
	if posix.fstat(fd, &child) != .OK {return .Unsafe}
	binding := fmt.aprintf("%d/%d/%d/%d", u32(root.st_dev), u64(root.st_ino),
	                       u32(child.st_dev), u64(child.st_ino), allocator = w.a)
	w.tx.owner = tx_tuple(w, {"flow-tx-owner-v1", w.tx.base, binding})
	if create {return .None}
	// A missing lock beside data is unsafe. In an empty directory the owner
	// can report absence without opening a writable database or creating a lock.
	found_lock := false
	lock: posix.stat_t
	if posix.fstatat(fd, owner.LOCK_NAME, &lock, {.SYMLINK_NOFOLLOW}) == .OK {
		found_lock = true
	} else if posix.errno() != .ENOENT {
		return .Unsafe
	}
	database: posix.stat_t
	if posix.fstatat(fd, owner.DB_NAME, &database, {.SYMLINK_NOFOLLOW}) == .OK {
		// The lock might have appeared after the first probe.
		if found_lock || posix.fstatat(fd, owner.LOCK_NAME, &lock, {.SYMLINK_NOFOLLOW}) == .OK {return .None}
		return .Unsafe
	}
	if posix.errno() != .ENOENT {return .Unsafe}
	for name in ([?]cstring{owner.JOURNAL_NAME, owner.WAL_NAME, owner.SHM_NAME}) {
		st: posix.stat_t
		if posix.fstatat(fd, name, &st, {.SYMLINK_NOFOLLOW}) == .OK {
			// If initialization raced the probe, entrust the full validation to
			// the owner holding the lock.
			if posix.fstatat(fd, owner.DB_NAME, &database, {.SYMLINK_NOFOLLOW}) == .OK {return .None}
			return .Unsafe
		}
		if posix.errno() != .ENOENT {return .Unsafe}
	}
	// If a lock exists, only the real lock acquisition can prove absence.
	return .None if found_lock else .Missing
}

@(private)
tx_key :: proc(w: ^Work, suffix: string) -> string {
	key, err := strings.concatenate({w.tx.base, suffix}, w.a)
	return key if err == nil else ""
}

@(private)
tx_archive_key :: proc(w: ^Work, delivery: string) -> string {
	return tx_key(w, fmt.aprintf("receipt/%s", delivery, allocator = w.a))
}

@(private)
tx_value_key :: proc(w: ^Work, slot, chunk: int) -> string {
	return tx_key(w, fmt.aprintf("value/%d/%d", slot, chunk, allocator = w.a))
}

@(private)
tx_json :: proc(w: ^Work, value: $T) -> string {
	data, err := json.marshal(value, allocator = w.a)
	return string(data) if err == nil else ""
}

// Re-encode to enforce the closed, versioned wire layout, including exact
// member names, number types and absence of duplicate members.
@(private)
tx_decode :: proc(w: ^Work, text: string, dst: ^$T) -> bool {
	// json.unmarshal uses the supplied allocator and can leave partial work on
	// error. Everything belongs to the call arena and is discarded together.
	if json.unmarshal(transmute([]u8)text, dst, .JSON, w.a) != nil || w.latch.failed {return false}
	return tx_json(w, dst^) == text && !w.latch.failed
}

@(private)
tx_get :: proc(t: ^Transaction, key: string) -> (text: string, revision: u64, end: End, ok: bool) {
	w := t.w
	if w.latch.failed {return "", 0, NO_MEMORY, false}
	if stopped(w) {return "", 0, STOPPED, false}
	if t.store == nil {return "", 0, {}, true}
	got, status := client.call(t.store, {op = .Get, kind = .Internal, scope = w.scope, key = key}, nil, w.a)
	if status != .None {return "", 0, failed(status_reason(status)), false}
	if !got.exists {return "", 0, {}, true}
	if !got.live || got.entry.revision == 0 || got.entry.key != key ||
	   len(key) + len(got.entry.value) + len(got.entry.created) + len(got.entry.updated) > records.MAX_JSON {
		return "", 0, failed(.Corrupt), false
	}
	return got.entry.value, got.entry.revision, {}, true
}

@(private)
tx_row_ok :: proc(row: Transaction_Write) -> bool {
	return row.key != "" && len(row.key) <= records.MAX_KEY && row.text != "" &&
	       len(row.text) <= records.MAX_JSON - len(row.key) - 2*owner.MAX_STAMP
}

@(private)
tx_prepare_row :: proc(t: ^Transaction, row: ^Transaction_Write) -> (End, bool) {
	if t.w.latch.failed {return NO_MEMORY, false}
	if !tx_row_ok(row^) {return failed(.Limit), false}
	prior, rev, end, ok := tx_get(t, row.key)
	if !ok {return end, false}
	row.revision = rev
	if row.immutable && rev != 0 {
		if rev != 1 || prior != row.text {return failed(.Corrupt), false}
		row.key = ""
	}
	if rev >= u64(max(i64)) {return failed(.Limit), false}
	return {}, true
}

@(private)
tx_write :: proc(t: ^Transaction, row: Transaction_Write, publish: bool) -> (End, bool) {
	w := t.w
	if stopped(w) {return STOPPED, false}
	if w.latch.failed {return NO_MEMORY, false}
	if row.key == "" {return {}, true} // already archived, byte for byte
	saved, status := client.call(t.store, {op = .Set, kind = .Internal, scope = w.scope,
	                                     key = row.key, value = row.text, expected = row.revision}, nil, w.a)
	if status != .None {
		if publish {return records_refusal(w, status), false}
		return failed(status_reason(status)), false
	}
	if !saved.applied || !saved.live || saved.revision != row.revision + 1 {
		return (LOST if publish else failed(.Storage)), false
	}
	return {}, true
}

@(private)
tx_read_value :: proc(t: ^Transaction, value: memory.Transaction_Value) -> (string, End, bool) {
	w := t.w
	data, err := make([]u8, value.length, w.a)
	if err != nil {return "", NO_MEMORY, false}
	for offset := 0; offset < len(data); offset += TX_CHUNK {
		key := tx_value_key(w, value.slot, offset/TX_CHUNK)
		text, rev, end, ok := tx_get(t, key)
		if !ok {return "", end, false}
		finish := min(len(data), offset + TX_CHUNK)
		if rev == 0 || len(text) < 2 || text[0] != '"' || text[len(text)-1] != '"' ||
		   !tx_decode_hex(data[offset:finish], text[1:len(text)-1]) {return "", failed(.Corrupt), false}
	}
	if tx_hash(w, string(data)) != value.digest {
		return "", NO_MEMORY if w.latch.failed else failed(.Corrupt), false
	}
	if _, valid := policy.parse(string(data), w.a); !valid || w.latch.failed {
		return "", NO_MEMORY if w.latch.failed else failed(.Corrupt), false
	}
	return string(data), {}, true
}

@(private)
tx_receipt_ok :: proc(receipt: Transaction_Receipt) -> bool {
	return statestep.lower_hex(receipt.delivery, 32) && statestep.lower_hex(receipt.args, 64) &&
	       len(receipt.output) > 0 && len(receipt.output)%2 == 0 &&
	       statestep.lower_hex(receipt.output, len(receipt.output))
}

@(private)
tx_receipt_decode :: proc(w: ^Work, r: Transaction_Receipt) -> End {
	data, err := make([]u8, len(r.output)/2, w.a)
	if err != nil {return NO_MEMORY}
	if !tx_decode_hex(data, r.output) {return failed(.Corrupt)}
	v, valid := policy.parse(string(data), w.a)
	if w.latch.failed {return NO_MEMORY}
	if !valid || v.kind != .Object || !statestep.unique_json(v, w.a) {
		return NO_MEMORY if w.latch.failed else failed(.Corrupt)
	}
	return done(string(data))
}

@(private)
tx_manifest_ok :: proc(w: ^Work, m: ^Transaction_Manifest) -> bool {
	if m.version != 1 || !statestep.lower_hex(m.owner, 64) || !tx_receipt_ok(m.receipt) {return false}
	empty_intent := [2]memory.Intent_Slot{}
	switch statestep.family_of(w.r.op) {
	case .Queue:
		return len(m.generations) == 0 && len(m.pins) == 0 && m.intent == empty_intent && queue_manifest_ok(m.queue)
	case .Snapshot:
		return len(m.queue) == 0 && m.intent == empty_intent && snapshot_manifest_ok(m.generations, m.pins)
	case .Intent:
		return len(m.queue) == 0 && len(m.generations) == 0 && len(m.pins) == 0 && intent_manifest_ok(&m.intent)
	case .Kv, .Page, .Cache, .Memory, .Routine: return false
	}
	return false
}

@(private)
tx_value_valid :: proc(value: memory.Transaction_Value, slots, limit: int) -> bool {
	return 0 <= value.slot && value.slot < slots && 0 < value.length && value.length <= limit &&
	       statestep.lower_hex(value.digest, 64)
}

@(private)
run_transaction :: proc(w: ^Work) -> End {
	allowed := client.Permissions{.Page, .Get}
	// Reads and mutations with a non-null expectation have no valid first
	// publication in an absent records store.
	create := w.effect != .Read && tx_arg(w, "expectedHead").kind == .Null &&
	          tx_arg(w, "selectedReference").kind == .Null
	if w.effect != .Read {allowed += {.Set}}
	variable: Records
	end, ok := records_open(w, &variable, allowed, create)
	if !ok {
		if !create && end.o == .Failed && end.reason == .Missing {
			if w.effect != .Read {return failed(.Conflict)}
			return tx_dispatch(&Transaction{w = w})
		}
		return end
	}
	return records_end(w, &variable, tx_run(&Transaction{w = w, store = variable.client}))
}

@(private)
tx_dispatch :: proc(t: ^Transaction) -> End {
	switch statestep.family_of(t.w.r.op) {
	case .Queue: return tx_queue(t)
	case .Snapshot: return tx_snapshot(t)
	case .Intent: return tx_intent(t)
	case .Kv, .Page, .Cache, .Memory, .Routine: return failed(.Config)
	}
	return failed(.Config)
}

@(private)
tx_run :: proc(t: ^Transaction) -> End {
	w := t.w
	key := tx_key(w, "manifest")
	raw, revision, end, ok := tx_get(t, key)
	if !ok {return end}
	t.revision = revision
	if revision != 0 {
		if !tx_decode(w, raw, &t.current) || !tx_manifest_ok(w, &t.current) {
			return NO_MEMORY if w.latch.failed else failed(.Corrupt)
		}
		if t.current.owner != w.tx.owner {return failed(.Denied)}
		receipt := tx_receipt_decode(w, t.current.receipt)
		if receipt.o != .Done {return receipt}
		if w.effect != .Read && t.current.receipt.delivery == w.tx.delivery {
			return receipt if t.current.receipt.args == w.tx.args else failed(.Conflict)
		}
	}
	if w.effect != .Read {
		archive, rev, e, found := tx_get(t, tx_archive_key(w, w.tx.delivery))
		if !found {return e}
		if rev != 0 {
			payload: Transaction_Archive
			if revision == 0 || rev != 1 || !tx_decode(w, archive, &payload) || payload.owner != w.tx.owner {
				return NO_MEMORY if w.latch.failed else failed(.Corrupt)
			}
			receipt := payload.receipt
			if receipt.delivery != w.tx.delivery || !tx_receipt_ok(receipt) {return failed(.Corrupt)}
			answer := tx_receipt_decode(w, receipt)
			if answer.o != .Done {return answer}
			return answer if receipt.args == w.tx.args else failed(.Conflict)
		}
	}
	if revision == 0 && (tx_arg(w, "expectedHead").kind != .Null || tx_arg(w, "selectedReference").kind != .Null) {
		return failed(.Conflict)
	}
	t.next = t.current // immutable slices; each transitioning handler copies changed metadata
	end = tx_dispatch(t)
	if w.latch.failed {return NO_MEMORY}
	if w.effect == .Read || end.o != .Done {return end}
	if revision >= u64(max(i64)) {return failed(.Limit)}
	if len(end.text) > w.r.limit {
		buf: [MIN_OUT]u8
		n := statestep.render_omitted(buf[:], w.r.op)
		text, err := strings.clone(string(buf[:n]), w.a)
		if err != nil {return NO_MEMORY}
		end = done(text)
	}
	t.next.version = 1
	t.next.owner = w.tx.owner
	t.next.receipt = {w.tx.delivery, w.tx.args, tx_hex(w, end.text)}
	if w.latch.failed {return NO_MEMORY}
	if !tx_manifest_ok(w, &t.next) {return failed(.Corrupt)}
	// The result will be decoded as stored evidence after a restart. Validate
	// it here so a result exceeding the JSON depth cannot become unreplayable.
	checked := tx_receipt_decode(w, t.next.receipt)
	if checked.o == .Failed {return failed(.Limit)}
	if checked.o != .Done {return checked}
	manifest := Transaction_Write{key = key, text = tx_json(w, t.next), revision = revision}
	if w.latch.failed {return NO_MEMORY}
	if !tx_row_ok(manifest) {return failed(.Limit)}
	return tx_publish(t, manifest, end)
}

@(private)
Transaction_Archive :: struct {
	owner: string,
	receipt: Transaction_Receipt,
}

@(private)
tx_publish :: proc(t: ^Transaction, manifest: Transaction_Write, result: End) -> End {
	w := t.w
	chunks := (t.spare.length + TX_CHUNK - 1) / TX_CHUNK
	rows, err := make([]Transaction_Write, chunks + 3, w.a)
	if err != nil {return NO_MEMORY}
	count := 0
	if t.revision != 0 {
		receipt := t.current.receipt
		rows[count] = {key = tx_archive_key(w, receipt.delivery),
		               text = tx_json(w, Transaction_Archive{w.tx.owner, receipt}),
		               immutable = true}
		count += 1
	}
	for reference in t.retired {
		if reference.version == 0 {continue}
		rows[count] = tx_issued_row(w, reference)
		count += 1
	}
	for i in 0 ..< chunks {
		offset := i*TX_CHUNK
		hex := tx_hex(w, w.tx.data[offset:min(offset + TX_CHUNK, t.spare.length)])
		text, build_error := strings.concatenate({"\"", hex, "\""}, w.a)
		if build_error != nil {return NO_MEMORY}
		rows[count] = {key = tx_value_key(w, t.spare.slot, i), text = text}
		count += 1
	}
	for i in 0 ..< count {
		if end, ok := tx_prepare_row(t, &rows[i]); !ok {return end}
	}
	for row in rows[:count] {
		if end, ok := tx_write(t, row, false); !ok {return end}
	}
	if end, ok := tx_write(t, manifest, true); !ok {return end}
	return result
}
