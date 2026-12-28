// Fixed-width little-endian history envelope. Only edit rows contain bytes.
package topicmemory

import "core:crypto/sha2"
import "core:encoding/endian"
import "core:mem"
import "core:mem/virtual"

@(private) MAGIC :: "NOKOTM01"
@(private) MAX_IMAGE :: 256 * 1024 * 1024
@(private) ROW_BYTES :: 9 * 8

@(private)
image_prefix :: proc(b: ^Buffer, device, inode, bot: u64, topic: string) {
	put(b, MAGIC)
	number(b, device)
	number(b, inode)
	number(b, bot)
	number(b, u64(len(topic)))
	put(b, topic)
}

@(private)
number :: proc(b: ^Buffer, value: u64) {
	wire := u64le(value)
	put(b, string((cast(^[8]u8)&wire)^[:]))
}

@(private)
take_number :: proc(data: ^string) -> u64 {
	// Each caller checks the fixed header or row length before reading.
	value, _ := endian.get_u64(transmute([]u8)data^[:8], .Little)
	data^ = data^[8:]
	return value
}

@(private)
encode_row :: proc(b: ^Buffer, c: Change) {
	number(b, u64(c.action))
	number(b, u64(c.origin))
	number(b, c.policy)
	number(b, c.request)
	number(b, u64(c.old.current))
	number(b, u64(c.old.revision))
	number(b, u64(c.next.current))
	number(b, u64(c.next.revision))
	number(b, u64(len(c.document)))
	put(b, c.document)
}

@(private)
replay_image :: proc(data: string, device, inode, bot: u64, topic: string, redactor: Redactor, h: ^History, a: mem.Allocator) -> Failure {
	if len(data) < len(MAGIC)+32+len(topic)+ROW_BYTES+32 {return .Corrupt}
	payload := data[:len(data)-32]
	digest := image_digest(transmute([]u8)payload)
	if string(digest[:]) != data[len(payload):] || payload[:len(MAGIC)] != MAGIC {return .Corrupt}
	tail := payload[len(MAGIC):]
	if take_number(&tail) != device || take_number(&tail) != inode || take_number(&tail) != bot ||
	   take_number(&tail) != u64(len(topic)) || tail[:len(topic)] != topic {return .Corrupt}
	tail = tail[len(topic):]
	h.changes.allocator = a
	h.versions.allocator = a
	requests: map[u64]bool
	requests.allocator = a
	defer delete(requests)
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return .Allocation}
	defer virtual.arena_destroy(&scratch)
	for tail != "" {
		if len(tail) < ROW_BYTES {return .Corrupt}
		action, origin := take_number(&tail), take_number(&tail)
		if action < u64(Action.Edit) || action > u64(Action.Redo) ||
		   origin < u64(Origin.User) || origin > u64(Origin.Review) {return .Corrupt}
		c := Change{action = Action(action), origin = Origin(origin), principal = bot}
		c.policy, c.request = take_number(&tail), take_number(&tail)
		old_v, old_r := take_number(&tail), take_number(&tail)
		next_v, next_r := take_number(&tail), take_number(&tail)
		length := take_number(&tail)
		if old_v != u64(h.head.current) || old_r != u64(h.head.revision) ||
		   length > min(u64(len(tail)), MAX_DOCUMENT) || c.request in requests {return .Corrupt}
		if len(h.changes) > 0 && c.policy < h.changes[len(h.changes)-1].policy {return .Corrupt}
		c.old = h.head
		c.document = tail[:int(length)]
		tail = tail[int(length):]
		if c.action == .Edit {
			_, _, f := decode(c.document, redactor, true, virtual.arena_allocator(&scratch))
			if f != .None {return .Allocation if f == .Allocation else .Corrupt}
			virtual.arena_free_all(&scratch)
		} else if length != 0 {return .Corrupt}
		next, f := decide(h, c)
		if f != .None || next_v != u64(next.current) || next_r != u64(next.revision) {return .Corrupt}
		c.next = next
		if _, failed := map_insert(&requests, c.request, true); failed != nil {return .Allocation}
		if f = remember(h, c); f != .None {return f}
	}
	return .None
}

// The principal is bound in the header and the old last-version counter is
// reconstructed during replay. No duplicate current snapshot is serialized.
@(private)
candidate_image :: proc(previous: string, device, inode, bot: u64, topic: string, change: Change, a: mem.Allocator) -> (string, Failure) {
	b := Buffer{limit = MAX_IMAGE-32, failure = .None}
	b.bytes.allocator = a
	if previous == "" {
		image_prefix(&b, device, inode, bot, topic)
	} else {
		put(&b, previous[:len(previous)-32])
	}
	encode_row(&b, change)
	if b.failure != .None {return "", b.failure}
	digest := image_digest(b.bytes[:])
	b.limit = MAX_IMAGE
	put(&b, string(digest[:]))
	return string(b.bytes[:]), b.failure
}

@(private)
image_digest :: proc(data: []u8) -> (digest: [32]u8) {
	c: sha2.Context_256
	sha2.init_256(&c)
	sha2.update(&c, data)
	sha2.final(&c, digest[:])
	return
}
