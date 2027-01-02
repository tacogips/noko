// Public identity of board items and comments. Internal numeric identifiers
// stay private to the board image. Every row has exactly one stable UUIDv7
// binding and every item has creation and status times in Unix nanoseconds.
// Pure: the clock sample and the random identifiers are supplied by the host.
package workboard

PUBLIC_ID_BYTES :: 36
Public_ID :: distinct [PUBLIC_ID_BYTES]u8

public_text :: proc(id: ^Public_ID) -> string {
	return string((cast(^[PUBLIC_ID_BYTES]u8)id)[:])
}

@(private)
hex_value :: proc(c: u8) -> (u8, bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	case c >= 'A' && c <= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

@(private)
HEX_DIGITS := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'}

@(private)
hyphen_at :: proc(i: int) -> bool {
	return i == 8 || i == 13 || i == 18 || i == 23
}

// Hyphenated, plain, braced and URN spellings in either case. The result is the
// canonical lowercase hyphenated form.
public_parse :: proc(text: string) -> (out: Public_ID, ok: bool) {
	body := text
	URN :: "urn:uuid:"
	if len(body) > len(URN) && body[:len(URN)] == URN {
		body = body[len(URN):]
	} else if len(body) > 2 && body[0] == '{' && body[len(body) - 1] == '}' {
		body = body[1:len(body) - 1]
	}
	hyphenated := len(body) == PUBLIC_ID_BYTES
	if !hyphenated && len(body) != 32 {return {}, false}
	at := 0
	for i in 0 ..< len(body) {
		if hyphenated && hyphen_at(i) {
			if body[i] != '-' {return {}, false}
			continue
		}
		v, good := hex_value(body[i])
		if !good {return {}, false}
		if hyphen_at(at) {
			out[at] = '-'
			at += 1
		}
		out[at] = HEX_DIGITS[v]
		at += 1
	}
	return out, at == PUBLIC_ID_BYTES
}

// UUIDv7: 48 bits of Unix milliseconds, then caller supplied random bytes.
public_make :: proc(unix_ms: u64, random: [10]u8) -> (out: Public_ID) {
	raw: [16]u8
	for i in 0 ..< 6 {raw[i] = u8(unix_ms >> uint(8 * (5 - i)))}
	for i in 0 ..< 10 {raw[6 + i] = random[i]}
	raw[6] = raw[6] & 0x0f | 0x70
	raw[8] = raw[8] & 0x3f | 0x80
	at := 0
	for b in raw {
		if hyphen_at(at) {
			out[at] = '-'
			at += 1
		}
		out[at], out[at + 1] = HEX_DIGITS[b >> 4], HEX_DIGITS[b & 15]
		at += 2
	}
	return
}

Item_Record :: struct {
	task:    Task_ID,
	public:  Public_ID,
	created: i64,
	updated: i64,
}

Comment_Record :: struct {
	comment: Comment_ID,
	public:  Public_ID,
}

// Both tables follow the ascending identifier order of the board tables.
Registry :: struct {
	items:    [dynamic]Item_Record,
	comments: [dynamic]Comment_Record,
}

registry_release :: proc(reg: ^Registry) {
	delete(reg.items)
	delete(reg.comments)
	reg^ = {}
}

// Complete one to one bindings. Uniqueness of public text is checked too.
registry_valid :: proc(s: ^State, reg: ^Registry) -> bool {
	if len(reg.items) != len(s.tasks) || len(reg.comments) != len(s.comments) {return false}
	seen := make(map[Public_ID]bool, len(reg.items) + len(reg.comments), s.allocator)
	defer delete(seen)
	for r, i in reg.items {
		if r.task != s.tasks[i].id || r.public in seen {return false}
		seen[r.public] = true
	}
	for r, i in reg.comments {
		if r.comment != s.comments[i].id || r.public in seen {return false}
		seen[r.public] = true
	}
	return true
}

public_task :: proc(reg: ^Registry, id: Public_ID) -> (Task_ID, bool) {
	for r in reg.items {
		if r.public == id {return r.task, true}
	}
	return 0, false
}

public_comment :: proc(reg: ^Registry, id: Public_ID) -> (Comment_ID, bool) {
	for r in reg.comments {
		if r.public == id {return r.comment, true}
	}
	return 0, false
}

item_record :: proc(reg: ^Registry, id: Task_ID) -> int {
	lo, hi := 0, len(reg.items)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		switch {
		case reg.items[mid].task == id: return mid
		case reg.items[mid].task < id: lo = mid + 1
		case: hi = mid
		}
	}
	return -1
}

// What one public read selects.
Public_Selection :: struct {
	all:    bool,
	parent: Task_ID, // ignored when all or one
	one:    Task_ID,
	filter: Maybe(Status),
}

// One clock sample and the identifiers for the rows one edit can add. An edit
// adds at most an anchor and an item, or one comment.
Stamp :: struct {
	now:   i64,
	fresh: [2]Public_ID,
}

// Bind every row the accepted edit appended. False leaves the candidate
// unusable, so the caller must discard it.
registry_bind :: proc(s: ^State, reg: ^Registry, stamp: Stamp) -> bool {
	stamp := stamp
	used := 0
	for i in len(reg.items) ..< len(s.tasks) {
		if used >= len(stamp.fresh) {return false}
		if _, err := append(&reg.items, Item_Record{s.tasks[i].id, stamp.fresh[used], stamp.now, stamp.now}); err != .None {return false}
		used += 1
	}
	for i in len(reg.comments) ..< len(s.comments) {
		if used >= len(stamp.fresh) {return false}
		if _, err := append(&reg.comments, Comment_Record{s.comments[i].id, stamp.fresh[used]}); err != .None {return false}
		used += 1
	}
	return true
}
