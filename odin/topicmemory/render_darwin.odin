#+build darwin
package topicmemory

import "core:fmt"
import wb "../workboard"

@(private)
receipt :: proc(fd: i32, input: ^Input, c: Change) -> Failure {
	buf: [512]u8
	topic := input.grant.topic
	actions, origins := Action_Names, Origin_Names
	result := fmt.bprintf(buf[:],
		"{{\"subject\":\"%s\",\"principal\":%d,\"policy\":%d,\"request\":%d,\"action\":\"%s\",\"origin\":\"%s\",\"head\":%d,\"revision\":%d}}\n",
		wb.topic_string(&topic), c.principal, c.policy, c.request, actions[c.action], origins[c.origin],
		c.next.current, c.next.revision)
	return .None if write_all(fd, result) else .IO
}

@(private)
render_read :: proc(s: ^Session, cmd: ^Command) -> Failure {
	h := &s.images[0].history
	selected := snapshot(h, h.head.current)
	input := &cmd.input
	if input.action == .Export {
		if !recheck(s) {return .Stale}
		return .None if write_all(cmd.out_fd, selected) else .IO
	}
	b := Buffer{limit = MAX_IMAGE, failure = .None}
	b.bytes.allocator = s.allocator
	tmp: [512]u8
	topic := input.grant.topic
	put(&b, fmt.bprintf(tmp[:], "{{\"subject\":\"%s\",\"principal\":%d,\"policy\":%d",
	                    wb.topic_string(&topic), u64(input.bot), u64(input.grant.revision)))
	#partial switch input.action {
	case .Show:
		put(&b, fmt.bprintf(tmp[:], ",\"head\":%d,\"revision\":%d,\"document\":", h.head.current, h.head.revision))
		quoted(&b, selected)
	case .History:
		put(&b, ",\"changes\":[")
		actions, origins := Action_Names, Origin_Names
		for c, i in h.changes {
			if i != 0 {put(&b, ",")}
			put(&b, fmt.bprintf(tmp[:],
				"{{\"revision\":%d,\"head\":%d,\"oldHead\":%d,\"policy\":%d,\"request\":%d,\"principal\":%d,\"action\":\"%s\",\"origin\":\"%s\",\"before\":",
				c.next.revision, c.next.current, c.old.current, c.policy, c.request, c.principal, actions[c.action], origins[c.origin]))
			quoted(&b, snapshot(h, c.old.current))
			put(&b, ",\"after\":")
			quoted(&b, snapshot(h, c.next.current))
			put(&b, "}")
			if b.failure != .None {return b.failure}
		}
		put(&b, "]")
	case .Diff:
		if input.from > h.head.revision || input.to > h.head.revision {return .Missing}
		before, after := at_revision(h, input.from), at_revision(h, input.to)
		put(&b, fmt.bprintf(tmp[:], ",\"from\":%d,\"to\":%d,\"before\":", input.from, input.to))
		quoted(&b, before)
		put(&b, ",\"after\":")
		quoted(&b, after)
		if f := render_changed(s, &b, before, after); f != .None {return f}
	case: return .Usage
	}
	put(&b, "}\n")
	if b.failure != .None {return b.failure}
	if !recheck(s) {return .Stale}
	return .None if write_all(cmd.out_fd, string(b.bytes[:])) else .IO
}

@(private)
at_revision :: proc(h: ^History, r: i64) -> string {
	return EMPTY if r == 0 else snapshot(h, h.changes[int(r)-1].next.current)
}

@(private)
section_rows :: proc(entries: []Entry, section: Section) -> []Entry {
	start := 0
	for start < len(entries) && entries[start].section < section {start += 1}
	end := start
	for end < len(entries) && entries[end].section == section {end += 1}
	return entries[start:end]
}

@(private)
render_changed :: proc(s: ^Session, b: ^Buffer, before, after: string) -> Failure {
	previous, _, pf := decode(before, s.redactor, true, s.allocator)
	next, _, nf := decode(after, s.redactor, true, s.allocator)
	if pf != .None {return pf}
	if nf != .None {return nf}
	put(b, ",\"changed\":{")
	headings := HEADINGS
	for section in Section {
		if section != .Instructions {put(b, ",")}
		quoted(b, headings[int(section)][3:])
		put(b, ":[")
		old, new := section_rows(previous[:], section), section_rows(next[:], section)
		first := true
		for entry, i in old {
			if i < len(new) && entry == new[i] {continue}
			if !first {put(b, ",")}
			quoted(b, entry.id)
			first = false
		}
		for entry in new {
			found := false
			for prev in old {
				if prev.id == entry.id {found = true; break}
			}
			if found {continue}
			if !first {put(b, ",")}
			quoted(b, entry.id)
			first = false
		}
		put(b, "]")
	}
	put(b, "}")
	return b.failure
}
