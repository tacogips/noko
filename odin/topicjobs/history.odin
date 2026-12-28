package topicjobs

import wb "../workboard"

@(private)
put_number :: proc "contextless" (out: []u8, at: ^int, value: u64) {
	for i in 0..<8 {out[at^ + i] = u8(value >> uint(i * 8))}
	at^ += 8
}

@(private)
put_subject :: proc(out: []u8, at: ^int, key: Subject) {
	for n in ([]u64{key.device, key.inode, u64(key.bot), u64(key.kind)}) {
		put_number(out, at, n)
	}
	topic := key.topic
	name := wb.topic_string(&topic)
	put_number(out, at, u64(len(name)))
	at^ += copy(out[at^:], name)
}

// Fixed-width integers and length-prefixed strings make this preview
// independent of string storage, struct padding and native byte order.
preview_digest :: proc(s: Suggestion) -> [32]u8 {
	wire: [512]u8
	at := copy(wire[:], "noko.topic-jobs.preview.v1")
	put_subject(wire[:], &at, s.subject)
	for n in ([]u64{s.id, s.feedback, s.occurrence, u64(s.base), u64(s.policy), s.generation,
	               u64(s.before), u64(s.before_cap), 1, 0, u64(s.link.sequence), u64(len(s.workflow))}) {
		put_number(wire[:], &at, n)
	}
	at += copy(wire[at:], s.workflow)
	link := s.link
	at += copy(wire[at:], link.authority[:])
	at += copy(wire[at:], link.revision[:])
	at += copy(wire[at:], link.instance[:])
	return wb.sha256(wire[:at])
}

Cursor :: struct {
	upper, last: u64,
	scope: [32]u8,
}

cursor_scope :: proc(subject: Subject, action: Action, upper, last: u64) -> [32]u8 {
	wire: [256]u8
	at := copy(wire[:], "noko.topic-jobs.cursor.v1")
	put_subject(wire[:], &at, subject)
	for n in ([]u64{u64(action), upper, last}) {put_number(wire[:], &at, n)}
	return wb.sha256(wire[:at])
}

Page :: struct {
	count: int,
	indices: [100]int,
	next: Cursor,
}

page :: proc(image: ^Image, live: Authority, action: Action, cursor: Cursor, limit: int) -> (Page, Failure) {
	if !authorized(binding(image, live.subject), live) {return {}, .Denied}
	if (action != .History && action != .Suggestions) || limit < 1 || limit > 100 {return {}, .Usage}
	upper, last := cursor.upper, cursor.last
	if cursor == {} {
		upper = image.last_id
	} else if last == 0 || last >= upper || upper > image.last_id ||
	          cursor.scope != cursor_scope(live.subject, action, upper, last) {
		return {}, .Usage
	}
	result: Page
	count := image.entry_count if action == .History else image.suggestion_count
	for i in 0..<count {
		seq: u64
		if action == .History {
			row := &image.entries[i]
			if row.subject != live.subject {continue}
			seq = row.sequence
		} else {
			row := &image.suggestions[i]
			if row.subject != live.subject || row.choice != .Pending {continue}
			seq = row.id
		}
		if seq <= last || seq > upper {continue}
		if result.count == limit {
			result.next = {upper, last, cursor_scope(live.subject, action, upper, last)}
			break
		}
		result.indices[result.count] = i
		result.count += 1
		last = seq
	}
	return result, .None
}
