#+build darwin
package main

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import catalog "../../catalog"
import evs "../../eventsserve"
import fp "../../flowplan"
import pdfcli "../../pdfcli"
import routine "../../routine"
import jobs "../../topicjobs"
import js "../../topicjobs/store"
import tm "../../topicmemory"
import tp "../../topics"
import ts "../../topics/store"
import wb "../../workboard"

@(private)
Topic_Job_Field :: enum {
	Topics, Bot, Topic, Revision, Job, Profile, Target, Write, Operation, Request,
	Base, Generation, Limit, Cursor, Occurrence, Rating, Suggestion, Digest, Workflow, Token, Every,
}

Topic_Job_Cli :: struct {
	path: string,
	live: jobs.Authority,
	command: jobs.Request,
	cursor: jobs.Cursor,
	limit: int,
	workflow, token: string,
	every: u32,
	grant: evs.Options,
}

topic_job_action :: proc(text: string) -> jobs.Action {
	switch text {
	case "history": return .History
	case "suggestions": return .Suggestions
	case "bind": return .Bind
	case "rebind": return .Rebind
	case "revoke": return .Revoke
	case "run": return .Run
	case "feedback": return .Feedback
	case "accept": return .Accept
	case "dismiss": return .Dismiss
	case "fire": return .Fire
	}
	return .Invalid
}

topic_job_kind :: proc(text: string) -> jobs.Kind {
	switch text {
	case "upkeep": return .Upkeep
	case "look-around": return .Look_Around
	}
	return .Invalid
}

topic_job_hex :: proc(text: string, out: []u8) -> bool {
	if len(text) != 2 * len(out) {return false}
	for i in 0..<len(text) {
		c := text[i]
		if c >= '0' && c <= '9' {
			c -= '0'
		} else if c >= 'a' && c <= 'f' {
			c = c - 'a' + 10
		} else {
			return false
		}
		if i % 2 == 0 {out[i/2] = c << 4} else {out[i/2] |= c}
	}
	return true
}

@(private)
topic_job_hex_write :: proc(out: ^evs.Writer, bytes: []u8) {
	digits := "0123456789abcdef"
	for b in bytes {
		pair := [2]u8{digits[b >> 4], digits[b & 15]}
		evs.put(out, string(pair[:]))
	}
}

topic_job_cursor :: proc(text: string) -> (jobs.Cursor, bool) {
	wire: [48]u8
	if !topic_job_hex(text, wire[:]) {return {}, false}
	c: jobs.Cursor
	for i in 0..<8 {
		c.upper |= u64(wire[i]) << uint(8 * i)
		c.last |= u64(wire[8+i]) << uint(8 * i)
	}
	copy(c.scope[:], wire[16:])
	return c, c != {}
}

@(private)
topic_job_cursor_write :: proc(out: ^evs.Writer, cursor: jobs.Cursor) {
	if cursor == {} {evs.put(out, "null"); return}
	wire: [48]u8
	for i in 0..<8 {
		wire[i] = u8(cursor.upper >> uint(8*i))
		wire[8+i] = u8(cursor.last >> uint(8*i))
	}
	scope := cursor.scope
	copy(wire[16:], scope[:])
	evs.put(out, "\"")
	topic_job_hex_write(out, wire[:])
	evs.put(out, "\"")
}

topic_job_subject :: proc(bot, topic, revision, kind: string) -> (jobs.Authority, bool) {
	b, bot_ok := tm.parse_number(bot)
	id, topic_ok := wb.topic_make(topic)
	p, rev_ok := tm.parse_number(revision)
	k := topic_job_kind(kind)
	if !bot_ok || b == 0 || !topic_ok || !rev_ok || p == 0 || k == .Invalid {return {}, false}
	return {subject = {bot = tp.MainBot_ID(b), topic = id, kind = k}, policy = tp.Revision(p)}, true
}

@(private)
topic_job_cli_parse :: proc(args: []string) -> (parsed: Topic_Job_Cli, valid: bool) {
	if len(args) == 0 {return {}, false}
	action := topic_job_action(args[0])
	if action == .Invalid || action == .Fire {return {}, false}
	fields := [Topic_Job_Field]string{
		.Topics = "--topics", .Bot = "--bot", .Topic = "--topic", .Revision = "--revision", .Job = "--job",
		.Profile = "--profile", .Target = "--target", .Write = "--write", .Operation = "--operation",
		.Request = "--request", .Base = "--base", .Generation = "--generation", .Limit = "--limit",
		.Cursor = "--cursor", .Occurrence = "--occurrence", .Rating = "--rating",
		.Suggestion = "--suggestion", .Digest = "--digest", .Workflow = "--workflow",
		.Token = "--catalog-token", .Every = "--every",
	}
	read := action == .History || action == .Suggestions
	required: bit_set[Topic_Job_Field] = {.Topics, .Bot, .Topic, .Revision, .Job}
	optional: bit_set[Topic_Job_Field]
	if read {
		optional = {.Limit, .Cursor}
	} else {
		required += {.Profile, .Target, .Write, .Operation, .Request, .Base, .Generation}
	}
	#partial switch action {
	case .Bind, .Rebind: required += {.Workflow, .Token, .Every}
	case .Feedback: required += {.Occurrence, .Rating}
	case .Accept, .Dismiss: required += {.Suggestion, .Digest}
	}
	seen: bit_set[Topic_Job_Field]
	values: [Topic_Job_Field]string
	grant_args: [24]string
	grant_args[0] = "serve"
	grant_count := 1
	for i := 1; i < len(args); i += 1 {
		found := false
		for key, field in fields {
			if args[i] != key {continue}
			if field in seen || field not_in (required + optional) {return {}, false}
			seen += {field}
			if field != .Write {
				i += 1
				if i >= len(args) {return {}, false}
				values[field] = args[i]
			}
			found = true
			break
		}
		if found {continue}
		if action != .Bind && action != .Rebind {return {}, false}
		flag := args[i]
		count := 2
		switch flag {
		case "--authorize-launch": count = 1
		case "--claude", "--workdir", "--home", "--model", "--max-agent-sandbox", "--max-steps", "--deadline-ms":
		case: return {}, false
		}
		if i + count > len(args) || grant_count + count > len(grant_args) {return {}, false}
		grant_count += copy(grant_args[grant_count:], args[i:i+count])
		i += count - 1
	}
	if required & seen != required || !tm.path_valid(values[.Topics]) {return {}, false}
	live := topic_job_subject(values[.Bot], values[.Topic], values[.Revision], values[.Job]) or_return
	r := Topic_Job_Cli{path = values[.Topics], live = live, command = {action = action}, limit = 50}
	if read {
		if .Limit in seen {
			n := tm.parse_number(values[.Limit]) or_return
			if n == 0 || n > 100 {return {}, false}
			r.limit = int(n)
		}
		if .Cursor in seen {r.cursor = topic_job_cursor(values[.Cursor]) or_return}
		return r, true
	}
	prefix :: "noko.events.topic."
	op := values[.Operation]
	if !strings.has_prefix(op, prefix) || op[len(prefix):] != args[0] || values[.Profile] != "local" || values[.Target] != "local" {return {}, false}
	request := tm.parse_number(values[.Request]) or_return
	base := tm.parse_number(values[.Base]) or_return
	generation := tm.parse_number(values[.Generation]) or_return
	if request == 0 || base > u64(max(i64)) {return {}, false}
	if action == .Bind {
		if base != 0 || generation != 0 {return {}, false}
	} else if base == 0 || generation == 0 {return {}, false}
	r.live.generation, r.command.id, r.command.base = generation, request, i64(base)
	#partial switch action {
	case .Bind, .Rebind:
		r.workflow, r.token = values[.Workflow], values[.Token]
		r.every = routine.parse_every(values[.Every]) or_return
		snap := catalog.cli_snapshot(r.token) or_return
		if snap.id != r.workflow {return {}, false}
		opts, fault := evs.parse_args(grant_args[:grant_count])
		if fault.reason != "" || !opts.grant.authorized || opts.grant.limit != .Read_Only {return {}, false}
		r.grant = opts
	case .Feedback:
		r.command.target = tm.parse_number(values[.Occurrence]) or_return
		switch values[.Rating] {
		case "helpful": r.command.rating = .Helpful
		case "too-frequent": r.command.rating = .Too_Frequent
		case: return {}, false
		}
		if r.command.target == 0 {return {}, false}
	case .Accept, .Dismiss:
		r.command.target = tm.parse_number(values[.Suggestion]) or_return
		if r.command.target == 0 || !topic_job_hex(values[.Digest], r.command.digest[:]) {return {}, false}
	}
	return r, true
}

Topic_Job_Call :: struct {
	options: Topic_Job_Cli,
	root: i32,
	root_id: tm.Directory_ID,
	policy_file: posix.stat_t,
	result: jobs.Result,
	out: evs.Writer,
	now: i64,
	task: string,
	grant: [32]u8,
	projection: tm.Projection,
	memory: jobs.Memory_Pin,
	service: bool,
	// The callback owns any temporary catalog objects used for compilation.
}

topic_job_failure :: proc(f: jobs.Failure) -> string {
	switch f {
	case .Usage: return "invalid_topic_job_request"
	case .Denied: return "topic_job_forbidden"
	case .Missing: return "topic_job_missing"
	case .Conflict: return "topic_job_conflict"
	case .Busy: return "topic_job_busy"
	case .Unknown: return "topic_job_commit_unknown"
	case .Internal, .None, .Unsafe, .Corrupt, .Exhausted, .IO: return "topic_job_unavailable"
	}
	return "topic_job_unavailable"
}

topic_job_policy_current :: proc(root: i32, original: ^posix.stat_t) -> bool {
	now: posix.stat_t
	return posix.fstatat(posix.FD(root), ts.IMAGE_NAME, &now, {.SYMLINK_NOFOLLOW}) == .OK &&
	       now.st_dev == original.st_dev && now.st_ino == original.st_ino &&
	       now.st_uid == original.st_uid && now.st_mode == original.st_mode &&
	       now.st_nlink == original.st_nlink && now.st_size == original.st_size &&
	       now.st_ctim == original.st_ctim && now.st_mtim == original.st_mtim
}

@(private)
topic_job_recheck :: proc(data: rawptr) -> bool {
	call := (^Topic_Job_Call)(data)
	return tm.directory_current(call.options.path, call.root_id) && topic_job_policy_current(call.root, &call.policy_file) &&
	       (call.projection.current == nil || call.projection.current(call.projection.pin))
}

topic_job_u64 :: proc(out: ^evs.Writer, value: u64) {
	text: [20]u8
	evs.put(out, fmt.bprintf(text[:], "%d", value))
}

@(private)
topic_job_page :: proc(call: ^Topic_Job_Call, image: ^jobs.Image, allocator: mem.Allocator) -> jobs.Result {
	opts := &call.options
	page, fail := jobs.page(image, opts.live, opts.command.action, opts.cursor, opts.limit)
	if fail != .None {return {fail, 0, false}}
	out := &call.out
	evs.put(out, "{\"items\":[")
	for index, i in page.indices[:page.count] {
		if i > 0 {evs.put(out, ",")}
		if opts.command.action == .History {
			e := &image.entries[index]
			o := jobs.occurrence(image, opts.live.subject, e.occurrence)
			if o == nil {return {.Corrupt, 0, false}}
			evs.put(out, "{\"sequence\":")
			topic_job_u64(out, e.sequence)
			evs.put(out, ",\"occurrence\":")
			topic_job_u64(out, o.id)
			evs.put(out, ",\"stage\":")
			var_text: [24]u8
			evs.put_quoted(out, fmt.bprintf(var_text[:], "%v", e.stage))
			evs.put(out, ",\"outcome\":")
			evs.put_quoted(out, fmt.bprintf(var_text[:], "%v", e.outcome))
			evs.put(out, ",\"scheduledAt\":")
			evs.put_integer(out, o.second)
			evs.put(out, ",\"firedAt\":")
			evs.put_integer(out, o.fired_at)
			evs.put(out, ",\"receipt\":")
			evs.put_quoted(out, e.event_receipt)
			evs.put(out, ",\"run\":")
			topic_job_u64(out, e.run_number)
			evs.put(out, ",\"attempt\":")
			topic_job_u64(out, e.attempt)
			if e.stage == .Claimed && o.stage == .Claimed && o.offer_started {
				evs.put(out, ",\"publication\":\"unknown\"")
			}
			if e.stage == .Dispatched && o.stage == .Dispatched {
				evs.put(out, ",\"terminal\":\"unconfirmed\"")
			}
			evs.put(out, ",\"revision\":")
			topic_job_u64(out, u64(o.pins.policy))
			evs.put(out, ",\"base\":")
			evs.put_integer(out, o.pins.schedule)
			evs.put(out, ",\"generation\":")
			topic_job_u64(out, o.pins.generation)
			evs.put(out, ",\"inputDigest\":\"")
			topic_job_hex_write(out, o.pins.input_digest[:])
			evs.put(out, "\"")
			topic_job_safe_inputs(out, o.inputs, allocator)
		} else {
			s := &image.suggestions[index]
			evs.put(out, "{\"suggestion\":")
			topic_job_u64(out, s.id)
			evs.put(out, ",\"feedback\":")
			topic_job_u64(out, s.feedback)
			evs.put(out, ",\"occurrence\":")
			topic_job_u64(out, s.occurrence)
			evs.put(out, ",\"base\":")
			evs.put_integer(out, s.base)
			evs.put(out, ",\"revision\":")
			topic_job_u64(out, u64(s.policy))
			evs.put(out, ",\"generation\":")
			topic_job_u64(out, s.generation)
			evs.put(out, ",\"workflow\":")
			evs.put_quoted(out, s.workflow)
			evs.put(out, ",\"before\":\"queue\",\"after\":\"skip\",\"beforeCap\":")
			topic_job_u64(out, u64(s.before_cap))
			evs.put(out, ",\"afterCap\":0,\"digest\":\"")
			topic_job_hex_write(out, s.digest[:])
			evs.put(out, "\"")
		}
		evs.put(out, "}")
	}
	evs.put(out, "],\"cursor\":")
	topic_job_cursor_write(out, page.next)
	evs.put(out, "}\n")
	return {.IO if out.failed else .None, 0, false}
}

topic_job_plan_safe :: proc(plan: ^fp.Plan) -> bool {
	summary := fp.summary(plan) or_return
	if summary.agents == 0 || summary.commands != 0 || summary.plugins != 0 {return false}
	_, question := fp.question(plan)
	if question != .Absent {return false}
	for i in 0..<summary.nodes {
		node := fp.node(plan, fp.Node_Index(i)) or_return
		#partial switch node.kind {
		case .Agent:
			if node.access.level != .Read_Only || node.access.source != .Stated {return false}
		case .Literal, .Pass, .Fail, .Sleep:
		case: return false
		}
	}
	return true
}

// Only fixed metadata fields from the actual bound subset are public.
@(private)
topic_job_safe_inputs :: proc(out: ^evs.Writer, inputs: string, allocator: mem.Allocator) {
	doc, parsed := evs.parse(transmute([]u8)inputs, allocator)
	if !parsed {out.failed = true; return}
	evs.put(out, ",\"inputs\":{")
	comma := false
	for i := doc.nodes[0].first; i != 0; i = doc.nodes[i].sibling {
		n := &doc.nodes[i]
		switch n.key {
		case "timezone", "routineId", "scheduledAt", "scheduledLocalTime", "previousScheduledAt",
		     "previousScheduledLocalTime", "firedAt", "memoryRevision", "memoryVersion":
		case: continue
		}
		if comma {evs.put(out, ",")}
		evs.put_quoted(out, n.key)
		evs.put(out, ":")
		evs.put_quoted(out, n.text)
		comma = true
	}
	evs.put(out, "}")
}

topic_job_directory_pin :: proc(path: string) -> (tm.Directory_ID, bool) {
	fd, status := tm.open_directory(path)
	if status != .None {return {}, false}
	id, known := tm.directory_id(fd)
	closed := posix.close(posix.FD(fd)) == .OK
	return id, known && closed
}

// A verifier pin over the explicit route and underlying file identities.
topic_job_grant :: proc(agents: ^Ees_Agents, config: ^Ees_Config, allocator: mem.Allocator) -> ([32]u8, bool) {
	if !agents.granted || agents.limit != .Read_Only {return {}, false}
	out := evs.writer(allocator)
	for path in ([]string{config.root, agents.home, agents.grant.working_dir, agents.grant.home, agents.grant.executable}) {
		if !tm.path_valid(path) {return {}, false}
		file := path == agents.grant.executable
		fd: posix.FD
		if file {
			slash := strings.last_index_byte(path, '/')
			if slash <= 0 {return {}, false}
			parent, status := tm.open_directory(path[:slash])
			if status != .None {return {}, false}
			name, err := strings.clone_to_cstring(path[slash+1:], allocator)
			if err == nil {
				fd = posix.openat(posix.FD(parent), name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
			} else {
				fd = -1
			}
			closed := posix.close(posix.FD(parent)) == .OK
			if fd < 0 {return {}, false}
			if !closed {
				_ = posix.close(fd)
				return {}, false
			}
		} else {
			dir, status := tm.open_directory(path)
			if status != .None {return {}, false}
			fd = posix.FD(dir)
		}
		info: posix.stat_t
		ok := posix.fstat(fd, &info) == .OK
		closed := posix.close(fd) == .OK
		if !ok || !closed || info.st_uid != posix.geteuid() ||
		   transmute(u16)info.st_mode & 0o022 != 0 ||
		   (file && (!posix.S_ISREG(info.st_mode) || info.st_nlink != 1)) {return {}, false}
		evs.put_quoted(&out, path)
		topic_job_u64(&out, u64(u32(info.st_dev)))
		evs.put(&out, "/")
		topic_job_u64(&out, u64(info.st_ino))
		evs.put(&out, "/")
		if file {
			topic_job_u64(&out, u64(info.st_ctim.tv_sec))
			evs.put(&out, "/")
			topic_job_u64(&out, u64(info.st_ctim.tv_nsec))
		}
	}
	evs.put_quoted(&out, agents.grant.model)
	topic_job_u64(&out, u64(agents.max_steps))
	evs.put(&out, "/")
	topic_job_u64(&out, agents.deadline_ms)
	if out.failed {return {}, false}
	return wb.sha256(out.bytes[:]), true
}

// The selector supplied at bind names the catalog definition. An occurrence
// separately pins the instance compiled with its exact offered values.
topic_job_load :: proc(workflow: string, link: routine.Link, offered: ^[dynamic]evs.Pair,
                       allocator: mem.Allocator, out: ^Ees_Workflow) -> jobs.Failure {
	access, found := catalog_cli_root(.Read, "noko: events: ")
	if found != .Ready {return .Denied}
	defer catalog_close_root(access.root)
	owner, failure := catalog.open(access.root, .Existing, context.allocator)
	if failure == .Busy || failure == .In_Use {return .Busy}
	if failure != .None {return .Denied}
	load := Ees_Load.Changed
	if owner.root.authority == link.authority {
		load = ees_workflow_load(&owner, workflow, {}, out, allocator, offered, link.sequence)
	}
	if catalog.close(&owner) != .None {return .IO}
	#partial switch load {
	case .Missing, .Inactive, .Changed: return .Conflict
	case .Refused: return .Denied
	}
	return .None if load == .Ok && topic_job_plan_safe(&out.plan) else .Denied
}

@(private)
topic_job_bind :: proc(call: ^Topic_Job_Call, image: ^jobs.Image, allocator: mem.Allocator) -> jobs.Result {
	opts := &call.options
	snap, ok := catalog.cli_snapshot(opts.token)
	if !ok {return {.Usage, 0, false}}
	record := routine.Record{}
	old := jobs.binding(image, opts.live.subject)
	if opts.command.action == .Bind && old != nil {
		if old.provision == (jobs.Provision{opts.command, opts.live.policy, call.grant}) &&
		   old.record.task == call.task && old.record.workflow == snap.id && old.record.step_minutes == opts.every &&
		   old.record.link.authority == snap.authority && old.record.link.sequence == snap.sequence {
			return {.None, 1, false}
		}
		return {.Conflict, 0, false}
	}
	if opts.command.action == .Rebind {
		if old == nil {return {.Missing, 0, false}}
		if old.record.workflow != snap.id || old.record.step_minutes != opts.every ||
		   old.record.link.authority != snap.authority || old.record.link.sequence != snap.sequence {
			return {.Conflict, 0, false}
		}
		if old.change != {} && old.change.prior == opts.live.generation {
			if old.grant != call.grant {return {.Conflict, 0, false}}
			return jobs.grant_update(image, opts.live, opts.command)
		}
		record = old.record
	}
	offered := routine_offered_names({}, allocator)
	if len(offered) == 0 {return {.IO, 0, false}}
	if _, err := append(&offered, evs.Pair{"memoryRevision", "1"}, evs.Pair{"memoryVersion", "1"}); err != nil {
		return {.IO, 0, false}
	}
	link := routine.Link{authority = snap.authority, sequence = snap.sequence}
	workflow: Ees_Workflow
	defer ees_workflow_release(&workflow)
	if f := topic_job_load(snap.id, link, &offered, allocator, &workflow); f != .None {return {f, 0, false}}
	summary, known := fp.summary(&workflow.plan)
	if !known {return {.Denied, 0, false}}
	link.revision, link.instance = summary.revision, summary.instance
	if old != nil && opts.command.action == .Rebind {
		if record.link != link {return {.Conflict, 0, false}}
		result := jobs.grant_update(image, opts.live, opts.command)
		if result.changed {old.grant = call.grant}
		return result
	}
	random: [16]u8
	crypto.rand_bytes(random[:])
	id := evs.writer(allocator)
	topic_job_hex_write(&id, random[:])
	if id.failed {return {.IO, 0, false}}
	row, err := routine.decide({}, false, {
		action = .Create, name = "topic job", task = call.task, workflow = snap.id, step_minutes = opts.every,
		policy = .Queue, cap = 1, authority = snap.authority, sequence = snap.sequence,
	}, "local", string(id.bytes[:]), call.now, &link)
	if err != .None {return {.Usage, 0, false}}
	return jobs.binding_add(image, opts.live, row, call.grant, opts.command)
}

topic_job_material :: proc(row: ^jobs.Binding, memory: jobs.Memory_Pin, second, fired: i64,
                          allocator: mem.Allocator) -> (item: jobs.Occurrence, admitted: bool) {
	schedules: Ees_Schedules
	spec := ees_routine_spec(&schedules, row.record) or_return
	schedule := Ees_Schedule{routine = {record = row.record}, spec = spec}
	payload := evs.writer(allocator)
	ees_routine_payload(&schedule, second, fired, &payload)
	if payload.failed || len(payload.bytes) == 0 {return {}, false}
	pop(&payload.bytes)
	evs.put(&payload, ",\"memoryRevision\":\"")
	topic_job_u64(&payload, memory.revision)
	evs.put(&payload, "\",\"memoryVersion\":\"")
	topic_job_u64(&payload, memory.version)
	evs.put(&payload, "\"}")
	if payload.failed {return {}, false}
	doc, parsed := evs.parse(payload.bytes[:], allocator)
	if !parsed {return {}, false}
	pairs, offered := ees_routine_inputs(&doc, 0, allocator)
	if !offered {return {}, false}
	workflow: Ees_Workflow
	defer ees_workflow_release(&workflow)
	if topic_job_load(row.record.workflow, row.record.link, &pairs, allocator, &workflow) != .None {return {}, false}
	summary := fp.summary(&workflow.plan) or_return
	if row.record.link.revision != summary.revision {return {}, false}
	inputs, encoded := topic_job_inputs_encode(pairs[:], allocator)
	if !encoded {return {}, false}
	return {
		subject = row.subject, second = second, fired_at = fired, payload = string(payload.bytes[:]), inputs = inputs,
		pins = {policy = row.policy, generation = row.generation, schedule = row.record.revision,
		        link = row.record.link, memory = memory, input_digest = wb.sha256(transmute([]u8)inputs), instance = summary.instance},
	}, true
}

topic_job_inputs_encode :: proc(pairs: []evs.Pair, allocator: mem.Allocator) -> (string, bool) {
	out := evs.writer(allocator)
	evs.put(&out, "{")
	for pair, i in pairs {
		if i != 0 {evs.put(&out, ",")}
		evs.put_quoted(&out, pair.name)
		evs.put(&out, ":")
		evs.put_quoted(&out, pair.value)
	}
	evs.put(&out, "}")
	return string(out.bytes[:]), !out.failed
}

@(private)
topic_job_resolve :: proc(call: ^Topic_Job_Call, image: ^jobs.Image, allocator: mem.Allocator) -> jobs.Result {
	opts := &call.options
	row := jobs.binding(image, opts.live.subject)
	if !jobs.current(row, opts.live) {return {.Denied, 0, false}}
	for &s in image.suggestions[:image.suggestion_count] {
		if s.subject != row.subject || s.id != opts.command.target || s.choice != .Pending {continue}
		if s.digest != opts.command.digest || s.base != opts.command.base {return {.Conflict, 0, false}}
		offered := routine_offered_names({}, allocator)
		if len(offered) == 0 {return {.IO, 0, false}}
		if _, err := append(&offered, evs.Pair{"memoryRevision", "1"}, evs.Pair{"memoryVersion", "1"}); err != nil {
			return {.IO, 0, false}
		}
		workflow: Ees_Workflow
		defer ees_workflow_release(&workflow)
		f := topic_job_load(s.workflow, s.link, &offered, allocator, &workflow)
		if f != .None {return {f, 0, false}}
		sum, valid := fp.summary(&workflow.plan)
		if !valid || sum.revision != s.link.revision || sum.instance != s.link.instance {return {.Conflict, 0, false}}
		break
	}
	return jobs.resolve(image, opts.live, opts.command, call.now)
}

@(private)
topic_job_apply :: proc(image: ^jobs.Image, allocator: mem.Allocator, data: rawptr) -> jobs.Result {
	call := (^Topic_Job_Call)(data)
	opts := &call.options
	action := opts.command.action
	if call.service && !jobs.current(jobs.binding(image, opts.live.subject), opts.live) {return {.Denied, 0, false}}
	switch action {
	case .History, .Suggestions:
		if jobs.binding(image, opts.live.subject) == nil {return {.Missing, 0, false}}
		return topic_job_page(call, image, allocator)
	case .Bind, .Rebind:
		return topic_job_bind(call, image, allocator)
	case .Revoke:
		return jobs.grant_update(image, opts.live, opts.command)
	case .Run:
		row := jobs.binding(image, opts.live.subject)
		if !jobs.current(row, opts.live) {return {.Denied, 0, false}}
		item := jobs.Occurrence{
			subject = opts.live.subject, second = call.now / 1000, fired_at = call.now / 1000,
			manual = opts.command,
		}
		for old in image.occurrences[:image.occurrence_count] {
			if old.subject == opts.live.subject && old.manual.id == opts.command.id {
				return jobs.admit(image, opts.live, item)
			}
		}
		material, ok := topic_job_material(row, call.memory, item.second, item.fired_at, allocator)
		if !ok {return {.Denied, 0, false}}
		material.manual = opts.command
		return jobs.admit(image, opts.live, material)
	case .Feedback:
		return jobs.feedback_record(image, opts.live, opts.command)
	case .Accept, .Dismiss:
		return topic_job_resolve(call, image, allocator)
	case .Invalid, .Fire:
		return {.Usage, 0, false}
	}
	return {.Internal, 0, false}
}

@(private)
topic_job_transaction :: proc(call: ^Topic_Job_Call) {
	action := call.options.command.action
	write := action != .History && action != .Suggestions
	call.result = js.with_image(call.root, write, action == .Bind, call, topic_job_recheck, topic_job_apply)
}

@(private)
topic_job_policy :: proc(data: rawptr, policy: ts.Scoped_Policy) {
	call := (^Topic_Job_Call)(data)
	live := &call.options.live
	if policy.device != live.subject.device || policy.inode != live.subject.inode ||
	   policy.revision != live.policy ||
	   (policy.life != .Active && call.options.command.action != .Revoke) {return}
	live.active = policy.life == .Active
	topic_job_transaction(call)
}

topic_job_restrict_memory :: proc(data: rawptr, subject: tp.Key, action: tm.Action, _: tm.Origin) -> bool {
	live := (^jobs.Authority)(data)
	return action == .Show && subject == tp.Key{live.subject.bot, live.subject.topic, live.policy}
}

@(private)
topic_job_project :: proc(data: rawptr, selected: tm.Projection) -> tm.Failure {
	call := (^Topic_Job_Call)(data)
	if selected.source != call.root_id || len(selected.selected) != 1 || !selected.current(selected.pin) {
		return .Denied
	}
	input := selected.selected[0]
	call.options.live.active = true
	call.projection = selected
	call.memory = {input.revision, input.version, input.document_digest}
	topic_job_transaction(call)
	call.projection = {}
	return .None
}

topic_job_execute :: proc(call: ^Topic_Job_Call) -> jobs.Failure {
	opts := &call.options
	fd, failure := tm.open_directory(opts.path)
	if failure != .None {return .Missing if failure == .Missing else .Unsafe}
	call.root = fd
	result := topic_job_authority(call)
	if posix.close(posix.FD(fd)) != .OK && result == .None {
		return .Unknown if call.result.changed else .IO
	}
	if result != .None {return result}
	if opts.command.action != .History && opts.command.action != .Suggestions {
		evs.put(&call.out, "{\"id\":")
		topic_job_u64(&call.out, call.result.id)
		evs.put(&call.out, "}\n")
	}
	return .IO if call.out.failed else .None
}

@(private)
topic_job_authority :: proc(call: ^Topic_Job_Call) -> jobs.Failure {
	dir, known := tm.directory_id(call.root)
	if !known {return .IO}
	call.root_id = dir
	if posix.fstatat(posix.FD(call.root), ts.IMAGE_NAME, &call.policy_file, {.SYMLINK_NOFOLLOW}) != .OK {return .Missing}
	live := &call.options.live
	if live.subject.inode != 0 && (live.subject.device != dir.device || live.subject.inode != dir.inode) {return .Denied}
	live.subject.device, live.subject.inode = dir.device, dir.inode
	call.result = {.Denied, 0, false}
	if call.options.command.action == .Run {
		f := tm.with_projection(call.options.path, live.subject.bot, {{live.subject.topic, live.policy}},
			{live, topic_job_restrict_memory}, {}, call, topic_job_project, context.allocator)
		if f != .None {return .Busy if f == .Busy else .Denied}
	} else {
		why := ts.with_policy(call.root, live.subject.bot, live.subject.topic, call, topic_job_policy)
		#partial switch why {
		case .None:
		case .Busy: return .Busy
		case .Missing: return .Missing
		case: return .Denied
		}
	}
	return call.result.failure
}

@(private)
topic_job_task :: proc(out: []u8) -> (string, bool) {
	at, attempts := 0, 0
	for at < len(out) {
		remaining := len(out) - at
		n := posix.read(0, &out[at], uint(remaining))
		if n == 0 {return string(out[:at]), routine.text_valid(string(out[:at]), routine.TEXT_MAX, true)}
		if n < 0 {
			if posix.errno() != .EINTR || attempts >= 64 {return "", false}
			attempts += 1
			continue
		}
		at += int(n)
	}
	return "", false
}

topic_jobs_main :: proc(args: []string) -> int {
	opts, valid := topic_job_cli_parse(args)
	if !valid {
		_ = ees_write(.Err, "usage: noko events schedules topic ACTION --topics DIR --bot B --topic topic:SLUG --revision P --job KIND\n")
		return 2
	}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return 1}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	call := Topic_Job_Call{options = opts, now = routine_now(), out = evs.writer(allocator)}
	task: [routine.TEXT_MAX+1]u8
	if opts.command.action == .Bind {
		text, ok := topic_job_task(task[:])
		if !ok {return ees_fail(.Serve, "invalid topic job task", 2)}
		call.task = text
	}
	if opts.command.action == .Bind || opts.command.action == .Rebind {
		agents: Ees_Agents
		if reason, exit := ees_agents_prepare(&agents, opts.grant, allocator); exit != 0 {
			return ees_fail(.Serve, reason, exit)
		}
		guard: Ees_Guard
		_ = ees_guard_init(&guard, allocator)
		config: Ees_Config
		reason := ees_load(&config, &guard)
		defer ees_close(&config)
		if reason != "" {return ees_fail(.Serve, "topic job execution root refused")}
		grant, ok := topic_job_grant(&agents, &config, allocator)
		if !ok {return ees_fail(.Serve, "topic job grant refused")}
		call.grant = grant
	}
	failure := topic_job_execute(&call)
	if failure != .None {return ees_fail(.Serve, topic_job_failure(failure))}
	return 0 if ees_write(pdfcli.Stream.Out, string(call.out.bytes[:])) else 1
}
