// The collection checkpoint: a pure state machine over {id, version} items
// (docs/migration/noko-state-steps.md section 5.4), ported from the Rust
// collection_checkpoint.rs.
package statestep

import policy "../cachepolicy"
import "core:mem"
import "core:strconv"
import "core:strings"

MAX_ITEMS        :: 10_000
MAX_ITEM_TEXT    :: 1024
MAX_CURSOR_BYTES :: 16_384
MAX_ROW_STATE    :: 990_000

// All values borrow the allocator given to the call that made them.
Item :: struct {id, version: string}

Checkpoint :: struct {
	cursor:                policy.Value,
	complete:              bool,
	pending, acknowledged: []Item,
}

Change :: struct {
	acknowledge: bool,
	items:       []Item,
	cursor:      policy.Value, // ignored when acknowledging
	complete:    bool,
}

// The list of exactly {id, version} objects, at most MAX_ITEMS, without repeats.
checkpoint_items :: proc(v: policy.Value, a: mem.Allocator) -> ([]Item, Reason) {
	if v.kind != .Array {return nil, .Value}
	if len(v.items) > MAX_ITEMS {return nil, .Limit}
	items, err := make([]Item, len(v.items), a)
	if err != nil {return nil, .Out_Of_Memory}
	seen, serr := make(map[Item]bool, 2 * len(v.items) + 1, a)
	if serr != nil {return nil, .Out_Of_Memory}
	defer delete(seen)
	for element, i in v.items {
		if element.kind != .Object || len(element.members) != 2 {return nil, .Value}
		id, has_id := policy.member(element, "id")
		version, has_version := policy.member(element, "version")
		if !has_id || !has_version || !item_text_valid(id) || !item_text_valid(version) {return nil, .Value}
		item := Item{id.text, version.text}
		if item in seen {return nil, .Value}
		seen[item] = true
		items[i] = item
	}
	return items, .None
}

@(private)
item_text_valid :: proc(v: policy.Value) -> bool {
	return v.kind == .String && len(v.text) <= MAX_ITEM_TEXT && strings.trim_space(v.text) != ""
}

// Not a blank string, and at most MAX_CURSOR_BYTES in compact form.
cursor_valid :: proc(cursor: policy.Value, a: mem.Allocator) -> Reason {
	if cursor.kind == .String && strings.trim_space(cursor.text) == "" {return .Value}
	latch := policy.Latch{backing = a}
	text := policy.canonical(cursor, policy.latch_allocator(&latch))
	defer delete(text, a)
	if latch.failed {return .Out_Of_Memory}
	return .Value if len(text) > MAX_CURSOR_BYTES else .None
}

@(private)
unique_and_disjoint :: proc(pending, acknowledged: []Item, a: mem.Allocator) -> (bool, Reason) {
	total := len(pending) + len(acknowledged)
	seen, err := make(map[Item]bool, 2 * total + 1, a)
	if err != nil {return false, .Out_Of_Memory}
	defer delete(seen)
	for list in ([2][]Item{pending, acknowledged}) {
		for item in list {
			if item in seen {return false, .None}
			seen[item] = true
		}
	}
	return true, .None
}

// The stored row of one key. A row of another shape or key is Corrupt.
checkpoint_decode :: proc(text, key: string, a: mem.Allocator) -> (Checkpoint, Reason) {
	latch := policy.Latch{backing = a}
	root, ok := policy.parse(text, policy.latch_allocator(&latch))
	if latch.failed {return {}, .Out_Of_Memory}
	if !ok || root.kind != .Object || len(root.members) != 6 {return {}, .Corrupt}
	format, has_format := policy.member(root, "format")
	stored, has_key := policy.member(root, "key")
	cursor, has_cursor := policy.member(root, "cursor")
	complete, has_complete := policy.member(root, "acquisitionComplete")
	pending, has_pending := policy.member(root, "pending")
	acknowledged, has_acknowledged := policy.member(root, "acknowledged")
	if !has_format || !has_key || !has_cursor || !has_complete || !has_pending || !has_acknowledged {return {}, .Corrupt}
	number, number_ok := policy.integer(format)
	if !number_ok || number != 1 || stored.kind != .String || stored.text != key || complete.kind != .Bool {return {}, .Corrupt}
	c := Checkpoint{cursor = cursor, complete = complete.boolean}
	r: Reason
	c.pending, r = checkpoint_items(pending, a)
	if r != .None {return {}, r if r == .Out_Of_Memory else .Corrupt}
	c.acknowledged, r = checkpoint_items(acknowledged, a)
	if r != .None {return {}, r if r == .Out_Of_Memory else .Corrupt}
	disjoint, dr := unique_and_disjoint(c.pending, c.acknowledged, a)
	if dr != .None {return {}, dr}
	if !disjoint {return {}, .Corrupt}
	if cr := cursor_valid(cursor, a); cr != .None {return {}, cr if cr == .Out_Of_Memory else .Corrupt}
	return c, .None
}

// record appends the items that are new; acknowledge moves pending items. The
// input is unchanged and the result may borrow it.
checkpoint_apply :: proc(c: Checkpoint, change: Change, a: mem.Allocator) -> (Checkpoint, Reason) {
	if len(change.items) > MAX_ITEMS {return {}, .Limit}
	// false: acknowledged before this call. true: pending.
	known, kerr := make(map[Item]bool, 2 * (len(c.pending) + len(c.acknowledged) + len(change.items)) + 1, a)
	if kerr != nil {return {}, .Out_Of_Memory}
	defer delete(known)
	for item in c.acknowledged {known[item] = false}
	for item in c.pending {known[item] = true}
	pending, perr := make([]Item, len(c.pending) + len(change.items), a)
	if perr != nil {return {}, .Out_Of_Memory}
	acknowledged, aerr := make([]Item, len(c.acknowledged) + len(change.items), a)
	if aerr != nil {return {}, .Out_Of_Memory}
	next := c
	n_pending, n_acknowledged := 0, copy(acknowledged, c.acknowledged)
	if change.acknowledge {
		done, derr := make(map[Item]bool, 2 * len(change.items) + 1, a)
		if derr != nil {return {}, .Out_Of_Memory}
		defer delete(done)
		for item in change.items {
			is_pending, found := known[item]
			if !found {return {}, .Missing}
			done[item] = true
			if is_pending {
				acknowledged[n_acknowledged] = item
				n_acknowledged += 1
			}
		}
		for item in c.pending {
			if item in done {continue}
			pending[n_pending] = item
			n_pending += 1
		}
	} else {
		n_pending = copy(pending, c.pending)
		for item in change.items {
			if item in known {continue}
			pending[n_pending] = item
			n_pending += 1
		}
		next.cursor, next.complete = change.cursor, change.complete
	}
	if n_pending > MAX_ITEMS {return {}, .Limit}
	next.pending = pending[:n_pending]
	// The oldest acknowledged items are forgotten first.
	next.acknowledged = acknowledged[max(0, n_acknowledged - MAX_ITEMS):n_acknowledged]
	return next, .None
}

@(private)
write_item :: proc(b: ^strings.Builder, item: Item) {
	strings.write_string(b, `{"id":`)
	policy.write_string(b, item.id)
	strings.write_string(b, `,"version":`)
	policy.write_string(b, item.version)
	strings.write_byte(b, '}')
}

@(private)
write_items :: proc(b: ^strings.Builder, items: []Item) {
	strings.write_byte(b, '[')
	for item, i in items {
		if i > 0 {strings.write_byte(b, ',')}
		write_item(b, item)
	}
	strings.write_byte(b, ']')
}

@(private)
write_row :: proc(b: ^strings.Builder, c: Checkpoint, key: string) {
	strings.write_string(b, `{"format":1,"key":`)
	policy.write_string(b, key)
	strings.write_string(b, `,"cursor":`)
	policy.write_canonical(b, c.cursor)
	strings.write_string(b, `,"acquisitionComplete":`)
	strings.write_string(b, "true" if c.complete else "false")
	strings.write_string(b, `,"pending":`)
	write_items(b, c.pending)
	strings.write_string(b, `,"acknowledged":`)
	write_items(b, c.acknowledged)
	strings.write_byte(b, '}')
}

// The stored row, at most MAX_ROW_STATE bytes. The oldest acknowledged items are
// dropped from c until it fits; pending items are never dropped.
checkpoint_encode :: proc(c: ^Checkpoint, key: string, a: mem.Allocator) -> (string, Reason) {
	latch := policy.Latch{backing = a}
	b := strings.builder_make(policy.latch_allocator(&latch))
	write_row(&b, c^, key)
	if latch.failed {
		strings.builder_destroy(&b)
		return "", .Out_Of_Memory
	}
	if strings.builder_len(b) > MAX_ROW_STATE {
		// Size the items once, then drop from the front.
		total := strings.builder_len(b)
		one := strings.builder_make(policy.latch_allocator(&latch))
		drop := 0
		for total > MAX_ROW_STATE && drop < len(c.acknowledged) {
			strings.builder_reset(&one)
			write_item(&one, c.acknowledged[drop])
			total -= strings.builder_len(one)
			if len(c.acknowledged) - drop > 1 {total -= 1}
			drop += 1
		}
		strings.builder_destroy(&one)
		c.acknowledged = c.acknowledged[drop:]
		strings.builder_reset(&b)
		write_row(&b, c^, key)
		if latch.failed || strings.builder_len(b) > MAX_ROW_STATE {
			strings.builder_destroy(&b)
			return "", .Out_Of_Memory if latch.failed else .Limit
		}
	}
	text, err := strings.clone(strings.to_string(b), a)
	strings.builder_destroy(&b)
	if err != nil {return "", .Out_Of_Memory}
	return text, .None
}

checkpoint_result :: proc(c: Checkpoint, revision: u64, a: mem.Allocator) -> (string, Reason) {
	latch := policy.Latch{backing = a}
	b := strings.builder_make(policy.latch_allocator(&latch))
	defer strings.builder_destroy(&b)
	pending := len(c.pending)
	strings.write_string(&b, `{"when":{"always":true,"acquire":`)
	strings.write_string(&b, "false" if c.complete else "true")
	strings.write_string(&b, `,"process":`)
	strings.write_string(&b, "true" if pending > 0 else "false")
	strings.write_string(&b, `},"payload":{"format":1,"revision":`)
	digits: [32]u8
	strings.write_string(&b, strconv.write_uint(digits[:], revision, 10))
	strings.write_string(&b, `,"cursor":`)
	policy.write_canonical(&b, c.cursor)
	strings.write_string(&b, `,"acquisitionComplete":`)
	strings.write_string(&b, "true" if c.complete else "false")
	strings.write_string(&b, `,"pending":`)
	write_items(&b, c.pending)
	strings.write_string(&b, `,"acknowledged":`)
	write_items(&b, c.acknowledged)
	strings.write_string(&b, `,"pendingCount":`)
	strings.write_string(&b, strconv.write_int(digits[:], i64(pending), 10))
	strings.write_string(&b, `,"processingComplete":`)
	strings.write_string(&b, "true" if pending == 0 else "false")
	strings.write_string(&b, "}}")
	if latch.failed {return "", .Out_Of_Memory}
	text, err := strings.clone(strings.to_string(b), a)
	if err != nil {return "", .Out_Of_Memory}
	return text, .None
}
