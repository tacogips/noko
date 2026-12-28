#+build darwin
package topicmemory

import "core:mem"
import "core:mem/virtual"
import mr "../memoryrecords"
import tp "../topics"
import wb "../workboard"

@(private)
Action_Names :: [Action]string{
	.Unknown = "", .Show = "show", .History = "history", .Diff = "diff",
	.Export = "export", .Edit = "edit", .Undo = "undo", .Redo = "redo",
}

@(private)
Origin_Names :: [Origin]string{
	.Unknown = "", .User = "user", .Correction = "correction", .Review = "review",
}

@(private)
Flag :: enum {
	Topics, Bot, Topic, Revision, Profile, Target, Write, Operation,
	Expected, Head, Request, Origin, From, To,
}

@(private)
Flags :: [Flag]string{
	.Topics = "--topics", .Bot = "--bot", .Topic = "--topic", .Revision = "--revision",
	.Profile = "--profile", .Target = "--target", .Write = "--write", .Operation = "--operation",
	.Expected = "--expected", .Head = "--head", .Request = "--request", .Origin = "--origin",
	.From = "--from", .To = "--to",
}

@(private)
Input :: struct {
	path: string,
	bot: tp.MainBot_ID,
	grant: Grant_Request,
	action: Action,
	origin: Origin,
	expected, head, from, to: i64,
	request: u64,
}

@(private)
parse :: proc(args: []string, typed_review: bool) -> (Input, bool) {
	if len(args) == 0 {return {}, false}
	p: Input
	names := Action_Names
	for name, action in names {
		if action != .Unknown && args[0] == name {p.action = action}
	}
	if p.action == .Unknown {return {}, false}
	fields: [Flag]string
	seen: [Flag]bool
	flags := Flags
	for i := 1; i < len(args); {
		flag: Maybe(Flag)
		for word, which in flags {
			if args[i] == word {flag = which; break}
		}
		f, ok := flag.?
		if !ok || seen[f] {return {}, false}
		seen[f] = true
		i += 1
		if f != .Write {
			if i == len(args) {return {}, false}
			fields[f] = args[i]
			i += 1
		}
	}
	for f in Flag {
		required := f <= .Revision || (f >= .Profile && f <= .Request && is_write(p.action)) ||
		            (f >= .From && p.action == .Diff)
		if f == .Origin && is_write(p.action) {continue}
		if seen[f] != required {return {}, false}
	}
	bot, bot_ok := parse_number(fields[.Bot])
	rev, rev_ok := parse_number(fields[.Revision])
	topic, topic_ok := wb.topic_make(fields[.Topic])
	if !path_valid(fields[.Topics]) || !bot_ok || bot == 0 || !rev_ok || rev == 0 || !topic_ok {return {}, false}
	p.path, p.bot, p.grant = fields[.Topics], tp.MainBot_ID(bot), Grant_Request{topic, tp.Revision(rev)}
	if is_write(p.action) {
		p.origin = .Review if typed_review else .User
		if seen[.Origin] {
			switch fields[.Origin] {
			case "correction": if typed_review {return {}, false}; p.origin = .Correction
			case "review": p.origin = .Review
			case "user": if typed_review {return {}, false}
			case: return {}, false
			}
		}
		prefix := "noko.memory.topic."
		operation := fields[.Operation]
		name := names[p.action]
		base_length := len(prefix)+len(name)
		if len(operation) < base_length || operation[:len(prefix)] != prefix ||
		   operation[len(prefix):base_length] != name {return {}, false}
		suffix := ""
		switch p.origin {
		case .Correction: suffix = ".correction"
		case .Review: suffix = ".review"
		case .User:
		case .Unknown: return {}, false
		}
		if operation[base_length:] != suffix || fields[.Profile] != "local" || fields[.Target] != "local" {
			return {}, false
		}
		old_r, r_ok := parse_number(fields[.Expected])
		old_v, v_ok := parse_number(fields[.Head])
		request, n_ok := parse_number(fields[.Request])
		if !r_ok || !v_ok || !n_ok || request == 0 || old_r > u64(max(i64)) || old_v > u64(max(i64)) {return {}, false}
		p.expected, p.head, p.request = i64(old_r), i64(old_v), request
	}
	if p.action == .Diff {
		from, a_ok := parse_number(fields[.From])
		to, b_ok := parse_number(fields[.To])
		if !a_ok || !b_ok || from > u64(max(i64)) || to > u64(max(i64)) {return {}, false}
		p.from, p.to = i64(from), i64(to)
	}
	return p, !typed_review || is_write(p.action)
}

Run_Options :: struct {
	redactor: Redactor,
	restriction: Restriction,
	publish: Publish_Hook,
}

@(private)
Command :: struct {
	input: Input,
	in_fd, out_fd: i32,
	hook: Publish_Hook,
}

run :: proc(args: []string, in_fd, out_fd, err_fd: i32) -> int {
	return run_local(args, in_fd, out_fd, err_fd, {}, context.allocator)
}

run_local :: proc(args: []string, in_fd, out_fd, err_fd: i32, options: Run_Options, allocator: mem.Allocator) -> int {
	return run_command(args, in_fd, out_fd, err_fd, options, allocator, false)
}

// Only Review is ever derived at this entry point. The caller must provide a
// live narrower grant, which intersects with the local topic's live policy.
run_review :: proc(args: []string, in_fd, out_fd, err_fd: i32, options: Run_Options, allocator: mem.Allocator) -> int {
	if options.restriction.allows == nil {return report(err_fd, .Denied)}
	return run_command(args, in_fd, out_fd, err_fd, options, allocator, true)
}

@(private)
run_command :: proc(args: []string, in_fd, out_fd, err_fd: i32, options: Run_Options, allocator: mem.Allocator, review: bool) -> int {
	p, ok := parse(args, review)
	if !ok {return report(err_fd, .Usage)}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return report(err_fd, .Allocation)}
	defer virtual.arena_destroy(&arena)
	command := Command{p, in_fd, out_fd, options.publish}
	grants := [1]Grant_Request{p.grant}
	s := Session{
		path = p.path, bot = p.bot, grants = grants[:], action = p.action, origin = p.origin,
		allocator = virtual.arena_allocator(&arena), policy_allocator = allocator, restriction = options.restriction,
		redactor = options.redactor, user = &command, use = command_run,
	}
	return report(err_fd, with_session(&s))
}

@(private)
report :: proc(fd: i32, f: Failure) -> int {
	if f == .None {return 0}
	_ = write_all(fd, "noko memory topic: ")
	labels := [Failure]string{
		.Denied = "authority denied", .None = "", .Usage = "invalid usage",
		.Invalid = "invalid document", .Allocation = "out of memory", .Limit = "size limit",
		.Stale = "stale head or source", .Missing = "missing topic or version", .Conflict = "request conflict",
		.Unsafe = "unsafe storage", .Busy = "store busy", .Corrupt = "corrupt history", .IO = "I/O failure",
		.Uncertain = "publication uncertain",
	}
	_ = write_all(fd, labels[f])
	_ = write_all(fd, "\n")
	return 2 if f == .Usage else 1
}

@(private)
read_document :: proc(fd: i32, a: mem.Allocator) -> (string, Failure) {
	b := Buffer{limit = MAX_DOCUMENT, failure = .None}
	b.bytes.allocator = a
	block: [16384]u8 = ---
	for {
		n := io_chunk(fd, block[:], false)
		if n < 0 || n > len(block) {return "", .IO}
		if n == 0 {return string(b.bytes[:]), .None}
		put(&b, string(block[:n]))
		if b.failure != .None {return "", b.failure}
	}
}

@(private)
command_run :: proc(s: ^Session) -> Failure {
	c := (^Command)(s.user)
	if !is_write(c.input.action) {return render_read(s, c)}
	image := &s.images[0]
	h := &image.history
	change := Change{
		action = c.input.action, origin = c.input.origin, policy = u64(c.input.grant.revision),
		principal = u64(c.input.bot), request = c.input.request,
		old = mr.Head{c.input.head, h.head.last, c.input.expected},
	}
	if change.action == .Edit {
		raw, rf := read_document(c.in_fd, s.allocator)
		if rf != .None {return rf}
		f: Failure
		_, change.document, f = decode(raw, s.redactor, false, s.allocator)
		if f != .None {return f}
	}
	for prior in h.changes {
		if prior.request != change.request {continue}
		if prior.action != change.action || prior.origin != change.origin || prior.policy != change.policy ||
		   prior.principal != change.principal || prior.old.current != change.old.current ||
		   prior.old.revision != change.old.revision || prior.document != change.document {return .Conflict}
		if !recheck(s) {return .Stale}
		if f := barrier(s, image.fd, c.hook); f != .None {return f}
		if !recheck(s) {return .Stale}
		return receipt(c.out_fd, &c.input, prior)
	}
	f: Failure
	change.next, f = decide(h, change)
	if f != .None {return f}
	topic := c.input.grant.topic
	candidate, ef := candidate_image(image.bytes, s.root_id.device, s.root_id.inode, u64(s.bot),
	                                 wb.topic_string(&topic), change, s.allocator)
	if ef != .None {return ef}
	if f = publish(s, image, candidate, c.hook); f != .None {return f}
	return receipt(c.out_fd, &c.input, change)
}
