#+build darwin
package topicmemory

import "core:mem"
import "core:sys/posix"
import tp "../topics"
import ts "../topics/store"
import wb "../workboard"

// An injected host can narrow an already scoped operation. False always
// denies. The default root CLI has only the local private owner adapter.
Restriction :: struct {
	data: rawptr,
	allows: proc(data: rawptr, subject: tp.Key, action: Action, origin: Origin) -> bool,
}

@(private)
Session :: struct {
	path: string,
	root, dir: i32,
	root_id, dir_id: Directory_ID,
	policy_info: posix.stat_t,
	policy_fd: i32,
	bot: tp.MainBot_ID,
	grants: []Grant_Request,
	restriction: Restriction,
	action: Action,
	origin: Origin,
	images: [tp.MAX_TOPICS]Image,
	redactor: Redactor,
	allocator: mem.Allocator,
	policy_allocator: mem.Allocator,
	user: rawptr,
	use: proc(s: ^Session) -> Failure,
	failure: Failure,
	depth: int,
}

@(private)
allowed :: proc(s: ^Session, g: Grant_Request) -> bool {
	return s.restriction.allows == nil ||
	       s.restriction.allows(s.restriction.data, tp.Key{s.bot, g.topic, g.revision}, s.action, s.origin)
}

@(private)
recheck :: proc(s: ^Session) -> bool {
	for g in s.grants {
		if !allowed(s, g) {return false}
	}
	if !directory_current(s.path, s.root_id) {return false}
	policy_now, held: posix.stat_t
	if named(s.root, ts.IMAGE_NAME, &policy_now) != .None || !stat_same(&policy_now, &s.policy_info) ||
	   posix.fstat(posix.FD(s.policy_fd), &held) != .OK || !stat_same(&held, &s.policy_info) {return false}
	child: posix.stat_t
	f := named(s.root, MEMORY_CHILD, &child)
	if s.dir < 0 {return f == .Missing}
	if f != .None || ident(&child) != s.dir_id || !ts.private_directory(s.dir) {return false}
	for i in 0..<len(s.grants) {
		if !image_current(s, &s.images[i]) {return false}
	}
	return true
}

@(private)
check_grants :: proc(s: ^Session) -> Failure {
	g := s.grants[s.depth]
	if !allowed(s, g) {return .Denied}
	s.failure = .Denied
	why := ts.with_policy(s.root, s.bot, g.topic, s, policy_callback, s.policy_allocator)
	#partial switch why {
	case .None: return s.failure
	case .Busy: return .Busy
	case .Unsafe: return .Unsafe
	case .Corrupt: return .Corrupt
	case .Out_Of_Memory: return .Allocation
	}
	return .Denied
}

@(private)
policy_callback :: proc(data: rawptr, policy: ts.Scoped_Policy) {
	s := (^Session)(data)
	if policy.life != .Active || policy.revision != s.grants[s.depth].revision ||
	   policy.device != s.root_id.device || policy.inode != s.root_id.inode {return}
	s.depth += 1
	s.failure = check_grants(s) if s.depth < len(s.grants) else with_memory(s)
	s.depth -= 1
}

@(private)
with_session :: proc(s: ^Session) -> Failure {
	if s.bot == 0 || len(s.grants) == 0 || len(s.grants) > tp.MAX_TOPICS {return .Usage}
	previous: tp.Topic_ID
	for g, i in s.grants {
		id := g.topic
		text := wb.topic_string(&id)
		if !wb.topic_valid(id) || g.revision == 0 || (i > 0 && text <= wb.topic_string(&previous)) {return .Usage}
		previous = id
	}
	f: Failure
	s.root, f = open_directory(s.path)
	if f != .None {return f}
	id, ok := directory_id(s.root)
	if !ok {
		_ = posix.close(posix.FD(s.root))
		return .IO
	}
	s.root_id = id
	s.policy_fd, f = file_open(s.root, ts.IMAGE_NAME, s.root_id, &s.policy_info)
	if f == .None {
		f = check_grants(s)
		if posix.close(posix.FD(s.policy_fd)) != .OK && f == .None {f = .IO}
	}
	if posix.close(posix.FD(s.root)) != .OK && f == .None {f = .IO}
	return f
}
