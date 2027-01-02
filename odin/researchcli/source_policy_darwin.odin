#+build darwin
package researchcli

import rs "../research"
import tp "../topics"
import tpstore "../topics/store"
import wb "../workboard"
import "core:sys/posix"

@(private)
Policy_Phase :: enum {Empty, Eligible, Gathered, Refused}

@(private)
Source_Policy :: struct {
	phase: Policy_Phase,
	general_queried: bool,
	capture: rs.Policy_Capture,
}

@(private)
policy_refuse :: proc(b: ^Binding) -> bool {
	b.policy = {phase = .Refused}
	return false
}

@(private)
policy_directory_matches :: proc(d: Dir, fd: i32) -> bool {
	st: posix.stat_t
	return fd >= 0 && posix.fstat(posix.FD(fd), &st) == .OK && directory_allowed(st, true) &&
		u64(u32(st.st_dev)) == d.device && u64(st.st_ino) == d.ino
}

@(private)
policy_directory_current :: proc(d: Dir) -> bool {
	if !policy_directory_matches(d, d.fd) {return false}
	now := walk(d.path, true)
	if now < 0 {return false}
	matches := policy_directory_matches(d, now)
	closed := posix.close(posix.FD(now)) == .OK
	return matches && closed
}

// Read exactly one image from the pinned descriptor. The path walk is
// solely an identity check, never a source of policy.
@(private)
policy_snapshot :: proc(b: ^Binding, out: ^[tp.MAX_TOPICS]rs.Policy_Topic) -> (int, bool) {
	dir := b.dirs[.Topics]
	if !policy_directory_current(dir) {return 0, false}
	rows: [tp.MAX_TOPICS]tp.View
	count, why := tpstore.list(dir.fd, tp.MainBot_ID(b.owner), &rows)
	if why != .None || !policy_directory_current(dir) {return 0, false}
	for row, i in rows[:count] {
		out[i] = {owner = b.owner, id = row.id, revision = u64(row.revision), active = row.life == .Active}
	}
	return count, true
}

@(private)
topic_active :: proc(b: ^Binding, id: wb.Topic_ID) -> bool {
	dir := b.dirs[.Topics]
	identity := rs.Policy_Identity{dir.device, dir.ino}
	#partial switch b.policy.phase {
	case .Empty:
		rows: [tp.MAX_TOPICS]rs.Policy_Topic
		count, read := policy_snapshot(b, &rows)
		if !read {return policy_refuse(b)}
		capture, ok := rs.policy_capture(rows[:count], identity, b.owner, id)
		if !ok {return policy_refuse(b)}
		b.policy = {phase = .Eligible, capture = capture}
		return true
	case .Eligible:
		general, _ := wb.topic_make(rs.GENERAL_TOPIC)
		if b.policy.general_queried || id != general {return policy_refuse(b)}
		b.policy.general_queried = true
		return rs.policy_general_allowed(&b.policy.capture)
	case .Gathered:
		if b.policy.capture.chosen.id != id || b.policy.capture.identity != identity {return policy_refuse(b)}
		rows: [tp.MAX_TOPICS]rs.Policy_Topic
		count, read := policy_snapshot(b, &rows)
		if !read || !rs.policy_validate(&b.policy.capture, rows[:count], identity, b.owner, id) {
			return policy_refuse(b)
		}
		return true
	}
	return false
}

@(private)
policy_admit :: proc(b: ^Binding, chosen: wb.Topic_ID) -> bool {
	return b.policy.phase == .Gathered && topic_active(b, chosen)
}
