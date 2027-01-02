#+build darwin
package main

import "core:crypto"
import "core:fmt"
import catalog "../../catalog"
import "core:mem/virtual"
import fp "../../flowplan"
import local "../../flowplan/local"
import sch "../../eventschedules"
import oc "../../occurrence"
import runhome "../../runhome"
import runhost "../../runhost"
import routine "../../routine"
import sf "../../schedulefire"
import ts "../../topics/store"
import js "../../topicjobs/store"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import evs "../../eventsserve"
import hookintake "../../hookintake"
import jobs "../../topicjobs"
import tm "../../topicmemory"

Topic_Job_Rights :: bit_set[jobs.Action]

Topic_Job_Selection :: struct {
	options: Topic_Job_Cli,
	rights: Topic_Job_Rights,
}

Topic_Job_Service :: struct {
	selected: Topic_Job_Selection,
	token: string, // borrows the serve frame's secret buffer
	grant: [32]u8,
	run_home: tm.Directory_ID,
}

@(private)
TOPIC_JOB_ROUTE :: "/events/schedules/topic"

topic_job_select :: proc(args: []string) -> (selection: Topic_Job_Selection, parsed: []string, ok: bool) {
	if len(args) < 2 || args[0] != "serve" || args[1] != "--topic-jobs" {return {}, args, true}
	if len(args) < 15 || args[3] != "--bot" || args[5] != "--topic" ||
	   args[7] != "--revision" || args[9] != "--job" || args[11] != "--generation" ||
	   args[13] != "--job-rights" || !tm.path_valid(args[2]) {
		return {}, nil, false
	}
	live := topic_job_subject(args[4], args[6], args[8], args[10]) or_return
	generation := tm.parse_number(args[12]) or_return
	if generation == 0 || args[14] == "" || strings.has_suffix(args[14], ",") {return {}, nil, false}
	live.generation = generation
	rights: Topic_Job_Rights
	remaining := args[14]
	for name in strings.split_iterator(&remaining, ",") {
		action := topic_job_action(name)
		#partial switch action {
		case .History, .Suggestions, .Run, .Feedback, .Accept, .Dismiss, .Fire:
			if action in rights {return {}, nil, false}
			rights += {action}
		case: return {}, nil, false
		}
	}
	if rights == {} {return {}, nil, false}
	tail, err := make([]string, len(args) - 14, context.temp_allocator)
	if err != nil {return {}, nil, false}
	tail[0] = args[0]
	copy(tail[1:], args[15:])
	return {{path = args[2], live = live}, rights}, tail, true
}

topic_job_listener_options :: proc(selection: Topic_Job_Selection, opts: evs.Options) -> bool {
	rights := selection.rights
	if rights == {} {return true}
	if opts.verb != .Serve || opts.help {return false}
	readers: Topic_Job_Rights = {.History, .Suggestions}
	if opts.read_only && rights - readers != {} {return false}
	if .Fire in rights && (opts.mock_scenario != "" || !opts.grant.authorized || opts.grant.limit != .Read_Only) {
		return false
	}
	return true
}

@(private)
topic_job_private_pipe :: proc() -> bool {
	info: posix.stat_t
	return posix.fstat(2, &info) == .OK && posix.S_ISFIFO(info.st_mode) &&
	       info.st_nlink == 0 && info.st_uid == posix.geteuid()
}

topic_job_service_prepare :: proc(run: ^Ees_Run, raw: ^[32]u8, hex: ^[64]u8, allocator: mem.Allocator) -> bool {
	svc := &run.jobs
	if svc.selected.rights == {} {return true}
	if !topic_job_private_pipe() {return false}
	if .Fire in svc.selected.rights {
		pin, ok := topic_job_grant(&run.agents, run.config, allocator)
		if !ok {return false}
		home, pinned := topic_job_directory_pin(run.agents.home)
		if !pinned {return false}
		svc.grant, svc.run_home = pin, home
	}
	crypto.rand_bytes(raw[:])
	digits := "0123456789abcdef"
	for b, i in raw {
		hex[2*i], hex[2*i+1] = digits[b>>4], digits[b&15]
	}
	svc.token = string(hex[:])
	return true
}

topic_job_ready :: proc(listener: ^hookintake.Listener, token, job_token: string, allocator: mem.Allocator) -> bool {
	if job_token != "" && !topic_job_private_pipe() {return false}
	ready := evs.writer(allocator, 384)
	if reserve(&ready.bytes, 384) != nil {return false}
	defer mem.zero_explicit(raw_data(ready.bytes), len(ready.bytes))
	evs.put(&ready, "{\"ready\":true,\"host\":\"127.0.0.1\",\"port\":")
	evs.put_integer(&ready, i64(listener.port))
	evs.put(&ready, ",\"url\":\"http://")
	evs.put(&ready, hookintake.listener_authority(listener))
	evs.put(&ready, "\",\"probe_token\":\"")
	evs.put(&ready, token)
	if job_token != "" {
		evs.put(&ready, "\",\"job_token\":\"")
		evs.put(&ready, job_token)
	}
	evs.put(&ready, "\"}\n")
	return !ready.failed && ees_write(.Err, string(ready.bytes[:]))
}

topic_job_http_admit :: proc(head: evs.Head, svc: ^Topic_Job_Service, authority, probe: string) -> (evs.Admission, bool) {
	if head.target != TOPIC_JOB_ROUTE {return evs.admit_request(head, authority, probe), false}
	if svc.selected.rights == {} {return {status = 404, error = "not_found"}, true}
	copy := head
	copy.target = "/events/emit"
	admitted := evs.admit_request(copy, authority, svc.token)
	if admitted.status == 0 && head.content_length > 64 * 1024 {
		return {status = 413, error = "payload_too_large"}, true
	}
	return admitted, true
}

@(private)
Topic_Job_Body :: enum {Action, Bot, Topic, Revision, Job, Generation, Base, Request, Limit, Cursor, Occurrence, Rating, Suggestion, Digest}

@(private)
topic_job_decode :: proc(svc: ^Topic_Job_Service, doc: ^evs.Doc) -> (out: Topic_Job_Cli, failure: jobs.Failure) {
	if len(doc.nodes) == 0 || doc.nodes[0].kind != .Object {return {}, .Usage}
	names := [Topic_Job_Body]string{
		.Action = "action", .Bot = "bot", .Topic = "topic", .Revision = "revision", .Job = "job",
		.Generation = "generation", .Base = "base", .Request = "request", .Limit = "limit", .Cursor = "cursor",
		.Occurrence = "occurrence", .Rating = "rating", .Suggestion = "suggestion", .Digest = "digest",
	}
	seen: bit_set[Topic_Job_Body]
	text: [Topic_Job_Body]string
	for i := doc.nodes[0].first; i != 0; i = doc.nodes[i].sibling {
		node := &doc.nodes[i]
		found := false
		for name, field in names {
			if name != node.key {continue}
			if field in seen {return {}, .Usage}
			kind := evs.Kind.String
			switch field {
			case .Revision, .Bot, .Generation, .Base, .Request, .Limit, .Occurrence, .Suggestion:
				kind = .Number
			case .Action, .Topic, .Job, .Cursor, .Rating, .Digest:
			}
			if node.kind != kind {return {}, .Usage}
			seen += {field}
			text[field] = node.text
			found = true
			break
		}
		if !found {return {}, .Usage}
	}
	action := topic_job_action(text[.Action])
	if action == .Invalid {return {}, .Usage}
	if action not_in svc.selected.rights || action == .Fire {return {}, .Denied}
	subject, valid := topic_job_subject(text[.Bot], text[.Topic], text[.Revision], text[.Job])
	if !valid {return {}, .Usage}
	opts := svc.selected.options
	key := opts.live
	if subject.subject.bot != key.subject.bot || subject.subject.topic != key.subject.topic ||
	   subject.subject.kind != key.subject.kind || subject.policy != key.policy {return {}, .Denied}
	opts.command.action = action
	opts.limit = 50
	required: bit_set[Topic_Job_Body] = {.Action, .Bot, .Topic, .Revision, .Job}
	optional: bit_set[Topic_Job_Body]
	if action == .History || action == .Suggestions {
		optional = {.Limit, .Cursor}
		if .Limit in seen {
			n, ok := tm.parse_number(text[.Limit])
			if !ok || n == 0 || n > 100 {return {}, .Usage}
			opts.limit = int(n)
		}
		if .Cursor in seen {
			cursor, ok := topic_job_cursor(text[.Cursor])
			if !ok {return {}, .Usage}
			opts.cursor = cursor
		}
	} else {
		required += {.Base, .Generation, .Request}
		base, a := tm.parse_number(text[.Base])
		gen, b := tm.parse_number(text[.Generation])
		request, c := tm.parse_number(text[.Request])
		if !a || !b || !c || base == 0 || base > u64(max(i64)) || gen == 0 || request == 0 {
			return {}, .Usage
		}
		if gen != key.generation {return {}, .Denied}
		opts.command.base, opts.command.id = i64(base), request
	}
	#partial switch action {
	case .Feedback:
		required += {.Occurrence, .Rating}
		n, ok := tm.parse_number(text[.Occurrence])
		if !ok || n == 0 {return {}, .Usage}
		opts.command.target = n
		switch text[.Rating] {
		case "helpful": opts.command.rating = .Helpful
		case "too-frequent": opts.command.rating = .Too_Frequent
		case: return {}, .Usage
		}
	case .Accept, .Dismiss:
		required += {.Suggestion, .Digest}
		n, ok := tm.parse_number(text[.Suggestion])
		if !ok || n == 0 || !topic_job_hex(text[.Digest], opts.command.digest[:]) {return {}, .Usage}
		opts.command.target = n
	}
	if (seen & required) != required || seen - (optional + required) != {} {return {}, .Usage}
	return opts, .None
}

topic_job_service_request :: proc(svc: ^Topic_Job_Service, body: []u8, allocator: mem.Allocator) -> Ees_Reply {
	doc, parsed := evs.parse(body, allocator)
	if !parsed {return ees_error_reply(400, topic_job_failure(.Usage), allocator)}
	opts, failure := topic_job_decode(svc, &doc)
	if failure == .None {
		call := Topic_Job_Call{options = opts, now = routine_now(), out = evs.writer(allocator), service = true}
		failure = topic_job_execute(&call)
		if failure == .None {return {status = 200, body = string(call.out.bytes[:])}}
	}
	status := 500
	#partial switch failure {
	case .Usage: status = 400
	case .Denied: status = 403
	case .Missing: status = 404
	case .Conflict: status = 409
	case .Busy, .Unknown: status = 503
	}
	return ees_error_reply(status, topic_job_failure(failure), allocator)
}

// This row is private to the selected jobs capability and is never part of
// ordinary schedules status or intake. The stable firing lock lives here.
Topic_Job_Slot :: struct {
	lock: js.Fire_Lock,
	driver: Topic_Job_Driver,
	start: i64,
	tag: u32,
	state: sf.State,
	revision: i64,
	generation: u64,
}

Topic_Job_Attempt :: struct {
	slot: ^Topic_Job_Slot,
	run: ^Ees_Run,
	item: jobs.Occurrence,
	record: routine.Record,
}

@(private)
Topic_Job_Phase :: enum {Open, Snapshot, Tick, Mark, Reconcile, Spawn}

@(private)
Topic_Job_Pass :: struct {
	server: ^Ees_Server,
	slot: ^Topic_Job_Slot,
	run: ^Ees_Run,
	phase: Topic_Job_Phase,
	root: i32,
	root_id: tm.Directory_ID,
	policy_file: posix.stat_t,
	live: jobs.Authority,
	active_memory: bool,
	projection: tm.Projection,
	pin: jobs.Memory_Pin,
	owner: mem.Allocator,
	now: i64,
	outcome: jobs.Result,
	attempt: Topic_Job_Attempt,
	selected: bool,
	recorded: bool,
	checked_absent: bool,
	opening: bool,
	receipt: evs.Receipt,
	number: u64,
	ending: jobs.Outcome,
	state: sf.State,
	revision: i64,
	generation: u64,
	spawn_data: rawptr,
	spawn: proc(rawptr) -> bool,
	spawned: bool,
	request: ^evs.Agent_Request,
}

@(private)
topic_job_pass_recheck :: proc(data: rawptr) -> bool {
	pass := (^Topic_Job_Pass)(data)
	if pass.run.jobs.run_home != {} {
		config, known := tm.directory_id(pass.run.config.root_fd)
		if !known || !tm.directory_current(pass.run.config.root, config) ||
		   !tm.directory_current(pass.run.agents.home, pass.run.jobs.run_home) {return false}
	}
	return tm.directory_current(pass.run.jobs.selected.options.path, pass.root_id) &&
	       topic_job_policy_current(pass.root, &pass.policy_file) &&
	       (pass.projection.current == nil || pass.projection.current(pass.projection.pin))
}

@(private)
topic_job_copy_attempt :: proc(pass: ^Topic_Job_Pass, row: ^jobs.Binding, item: ^jobs.Occurrence) -> bool {
	record := row.record
	id, a := strings.clone(record.id, pass.owner)
	flow, b := strings.clone(record.workflow, pass.owner)
	payload, c := strings.clone(item.payload, pass.owner)
	inputs, e := strings.clone(item.inputs, pass.owner)
	receipt, d := strings.clone(item.event_receipt, pass.owner)
	if a != nil || b != nil || c != nil || d != nil || e != nil {return false}
	pass.attempt = {
		slot = pass.slot, run = pass.run,
		item = item^,
		record = {id = id, workflow = flow, link = record.link},
	}
	pass.attempt.item.payload, pass.attempt.item.event_receipt, pass.attempt.item.inputs = payload, receipt, inputs
	return true
}

@(private)
topic_job_binding_matches :: proc(pass: ^Topic_Job_Pass, row: ^jobs.Binding, allocator: mem.Allocator) -> bool {
	run := pass.run
	fixed := run.jobs.selected.options.live
	if !jobs.current(row, pass.live) || row.grant != run.jobs.grant ||
	   fixed.policy != pass.live.policy || fixed.generation != row.generation ||
	   !js.fire_current(pass.root, row.record.id, &pass.slot.lock) {return false}
	grant, current := topic_job_grant(&run.agents, run.config, allocator)
	return current && grant == row.grant
}

@(private)
topic_job_item_current :: proc(pass: ^Topic_Job_Pass, row: ^jobs.Binding, item: ^jobs.Occurrence,
                               allocator: mem.Allocator) -> jobs.Failure {
	if !jobs.pins_current(row, pass.live, item.pins) {return .Denied}
	doc, parsed := evs.parse(transmute([]u8)item.payload, allocator)
	if !parsed {return .Denied}
	pairs, offered := ees_routine_inputs(&doc, 0, allocator)
	if !offered {return .Denied}
	workflow: Ees_Workflow
	defer ees_workflow_release(&workflow)
	if f := topic_job_load(row.record.workflow, row.record.link, &pairs, allocator, &workflow); f != .None {return f}
	summary, valid := fp.summary(&workflow.plan)
	if !valid {return .Denied}
	inputs, encoded := topic_job_inputs_encode(pairs[:], allocator)
	if !encoded {return .IO}
	if inputs != item.inputs || summary.revision != item.pins.link.revision || summary.instance != item.pins.instance ||
	   local.access_refusal(&workflow.plan, &pass.run.agents.grant).refused {return .Conflict}
	return .None
}

@(private)
topic_job_open_image :: proc(pass: ^Topic_Job_Pass, row: ^jobs.Binding) -> jobs.Result {
	svc := &pass.run.jobs
	if .Fire not_in svc.selected.rights {
		return {.None if jobs.current(row, pass.live) else .Denied, 0, false}
	}
	if row.grant != svc.grant {return {.Denied, 0, false}}
	lock_id := js.Identity{row.fire_device, row.fire_inode}
	lock, failure := js.fire_open(pass.root, row.record.id, lock_id)
	if failure != .None {return {failure, 0, false}}
	pass.slot.lock = lock
	lock = {}
	if lock_id != {} {return {.None, 0, false}}
	row.fire_device, row.fire_inode = pass.slot.lock.id.device, pass.slot.lock.id.inode
	return {.None, 0, true}
}

@(private)
topic_job_pass_image :: proc(image: ^jobs.Image, allocator: mem.Allocator, data: rawptr) -> jobs.Result {
	pass := (^Topic_Job_Pass)(data)
	row := jobs.binding(image, pass.live.subject)
	if row == nil {return {.Missing, 0, false}}
	if pass.phase == .Open {return topic_job_open_image(pass, row)}
	if !js.fire_current(pass.root, row.record.id, &pass.slot.lock) {return {.Unsafe, 0, false}}
	// Internal recovery uses live policy and current binding generation. A
	// stale listener can fence or reconcile its old work without firing it.
	live := pass.live
	live.generation = row.generation
	switch pass.phase {
	case .Open:
		return {.Internal, 0, false}
	case .Snapshot:
		for &item in image.occurrences[:image.occurrence_count] {
			if item.subject == row.subject && (item.stage == .Claimed || item.stage == .Dispatched) {
				if pass.attempt.item.id != 0 {return {.Corrupt, 0, false}}
				if !topic_job_copy_attempt(pass, row, &item) {return {.IO, 0, false}}
			}
		}
		return {.None, 0, false}
	case .Mark, .Reconcile, .Spawn:
		return topic_job_effect_image(pass, image, row, allocator)
	case .Tick:
		matching := false
		fixed := pass.run.jobs.selected.options.live
		if live.active && row.policy == fixed.policy && row.generation == fixed.generation &&
		   row.grant == pass.run.jobs.grant {
			matching = topic_job_binding_matches(pass, row, allocator)
			if !matching {live.active = false}
		}
		fenced := jobs.fence(image, row, live)
		if fenced.failure != .None {return fenced}
		if !pass.active_memory || !matching {return fenced}
		return topic_job_tick_image(pass, image, row, allocator, fenced.changed)
	}
	return {.Internal, 0, false}
}

@(private)
topic_job_effect_image :: proc(pass: ^Topic_Job_Pass, image: ^jobs.Image, row: ^jobs.Binding,
                                allocator: mem.Allocator) -> jobs.Result {
	want := &pass.attempt.item
	item := jobs.occurrence(image, row.subject, want.id)
	if item == nil || item.attempt != want.attempt || item.pins != want.pins || item.payload != want.payload {
		return {.Conflict, 0, false}
	}
	#partial switch pass.phase {
	case .Mark:
		if !pass.opening && pass.ending == .Refused {
			return jobs.refuse_offer(image, row.subject, item.id, item.attempt)
		}
		match := jobs.Failure.None
		if pass.opening && pass.checked_absent && topic_job_binding_matches(pass, row, allocator) {
			match = topic_job_item_current(pass, row, item, allocator)
			if match == .Busy || match == .IO {return {match, 0, false}}
		} else if pass.opening {
			match = .Denied
		}
		if pass.opening && match != .None {
			if pass.checked_absent && !item.offer_started {
				result := jobs.fence_unoffered(image, row.subject, item.id, item.attempt)
				result.id = 0
				return result
			}
			return {.Denied, 0, false}
		}
		return jobs.offer_mark(image, row.subject, item.id, item.attempt, pass.opening)
	case .Reconcile:
		changed := false
		if item.stage == .Claimed {
			r := jobs.dispatched(image, row.subject, item.id, item.attempt, pass.receipt.receipt_id, pass.number)
			if r.failure != .None {return r}
			changed = r.changed
		}
		if item.event_receipt != pass.receipt.receipt_id || item.run_number != pass.number {return {.Conflict, 0, false}}
		if pass.ending == .None {return {.None, item.id, changed}}
		return jobs.finish(image, row.subject, item.id, item.attempt, item.event_receipt, item.run_number, pass.ending)
	case .Spawn:
		if pass.slot.driver.fault || item.stage != .Claimed || !item.offer_started || !topic_job_binding_matches(pass, row, allocator) ||
		   topic_job_item_current(pass, row, item, allocator) != .None || !topic_job_pass_recheck(pass) {
			return {.Denied, 0, false}
		}
		inputs, valid := topic_job_inputs_encode(pass.request.inputs, allocator)
		if !valid || inputs != item.inputs || !topic_job_spawn_request(pass, row, item) {return {.Denied, 0, false}}
		pass.spawned = pass.spawn(pass.spawn_data)
		return {.None, 0, false}
	}
	return {.Internal, 0, false}
}

@(private)
topic_job_pass_transaction :: proc(pass: ^Topic_Job_Pass) {
	write := pass.phase != .Snapshot && pass.phase != .Spawn &&
	         (pass.phase != .Open || .Fire in pass.run.jobs.selected.rights)
	pass.outcome = js.with_image(pass.root, write, false, pass, topic_job_pass_recheck, topic_job_pass_image)
}

@(private)
topic_job_pass_policy :: proc(data: rawptr, policy: ts.Scoped_Policy) {
	pass := (^Topic_Job_Pass)(data)
	if policy.device != pass.root_id.device || policy.inode != pass.root_id.inode {return}
	pass.live.policy = policy.revision
	pass.live.active = policy.life == .Active
	if pass.phase == .Open && .Fire not_in pass.run.jobs.selected.rights &&
	   policy.revision != pass.run.jobs.selected.options.live.policy {return}
	topic_job_pass_transaction(pass)
}

@(private)
topic_job_pass_projection :: proc(data: rawptr, selected: tm.Projection) -> tm.Failure {
	pass := (^Topic_Job_Pass)(data)
	if selected.source != pass.root_id || len(selected.selected) != 1 || !selected.current(selected.pin) {return .Denied}
	input := selected.selected[0]
	pass.active_memory, pass.live.active = true, true
	pass.projection = selected
	pass.pin = {input.revision, input.version, input.document_digest}
	topic_job_pass_transaction(pass)
	pass.projection = {}
	return .None
}

@(private)
topic_job_pass_scope :: proc(pass: ^Topic_Job_Pass, project := false) -> jobs.Result {
	options := &pass.run.jobs.selected.options
	pass.active_memory = false
	pass.outcome = {.Denied, 0, false}
	root, failure := tm.open_directory(options.path)
	if failure != .None {return {.Missing if failure == .Missing else .Unsafe, 0, false}}
	id, known := tm.directory_id(root)
	if !known || (options.live.subject.inode != 0 &&
	   (options.live.subject.device != id.device || options.live.subject.inode != id.inode)) {
		_ = posix.close(posix.FD(root))
		return {.Unsafe, 0, false}
	}
	pass.root, pass.root_id = root, id
	if posix.fstatat(posix.FD(root), ts.IMAGE_NAME, &pass.policy_file, {.SYMLINK_NOFOLLOW}) != .OK {
		_ = posix.close(posix.FD(root))
		return {.Missing, 0, false}
	}
	pass.live = options.live
	pass.live.subject.device, pass.live.subject.inode = id.device, id.inode
	mt := tm.Failure.Denied
	if project {
		mt = tm.with_projection(options.path, pass.live.subject.bot, {{pass.live.subject.topic, pass.live.policy}},
			{&pass.live, topic_job_restrict_memory}, {}, pass, topic_job_pass_projection, context.allocator)
	}
	if mt != .None && pass.active_memory {
		pass.outcome = {.Unknown, 0, false}
	} else if mt != .None {
		why := ts.with_policy(root, pass.live.subject.bot, pass.live.subject.topic, pass, topic_job_pass_policy)
		if why == .Busy {pass.outcome = {.Busy, 0, false}}
	}
	closed := posix.close(posix.FD(root)) == .OK
	if !closed && pass.outcome.failure == .None {return {.Unknown, 0, false}}
	return pass.outcome
}

topic_job_scheduler_open :: proc(server: ^Ees_Server, now: i64) -> bool {
	if server.run.jobs.selected.rights == {} {return true}
	slot := &server.schedules.topic_job
	pass := Topic_Job_Pass{server = server, run = &server.run, slot = slot, phase = .Open}
	result := topic_job_pass_scope(&pass)
	if result.failure != .None {return false}
	subject := &server.run.jobs.selected.options.live.subject
	subject.device, subject.inode = pass.root_id.device, pass.root_id.inode
	if slot.lock.held {
		slot.start = now - 1
		slot.tag = ees_next_tag(&server.schedules)
		return slot.tag != 0
	}
	return true
}

@(private)
topic_job_queued :: proc(image: ^jobs.Image, subject: jobs.Subject, second: i64) -> ^jobs.Occurrence {
	for &item in image.occurrences[:image.occurrence_count] {
		if item.subject == subject && item.manual == {} && item.second == second && item.stage == .Queued {
			return &item
		}
	}
	return nil
}

@(private)
topic_job_clock :: proc(pass: ^Topic_Job_Pass, image: ^jobs.Image, row: ^jobs.Binding, spec: ^sf.Spec) -> sf.State {
	slot := pass.slot
	start := max(ees_routine_start(slot.start, row.record), row.watermark)
	if slot.revision == row.record.revision && slot.generation == row.generation {
		start = max(start, slot.state.last_checked)
	}
	state := sf.init(spec, start)
	old := &row.clock
	if old.has_current && topic_job_queued(image, row.subject, old.current) != nil {
		state.current, state.has_current, state.blocked = old.current, true, old.blocked
	}
	for second in old.queue[:old.queued] {
		if topic_job_queued(image, row.subject, second) == nil {continue}
		state.queue[state.queued] = second
		state.queued += 1
	}
	return state
}

@(private)
topic_job_tick_image :: proc(pass: ^Topic_Job_Pass, image: ^jobs.Image, row: ^jobs.Binding,
                             allocator: mem.Allocator, fenced: bool) -> jobs.Result {
	s := &pass.server.schedules
	spec, ok := ees_routine_spec(s, row.record)
	if !ok {return {.Corrupt, 0, false}}
	active := ees_agents_tagged(&pass.run.agents, pass.slot.tag)
	manual: ^jobs.Occurrence
	for &item in image.occurrences[:image.occurrence_count] {
		if item.subject != row.subject {continue}
		if item.stage == .Claimed || item.stage == .Dispatched {active = max(active, 1)}
		if manual == nil && item.stage == .Queued && item.manual.action == .Run {manual = &item}
	}
	state := topic_job_clock(pass, image, row, &spec)
	checked := state.last_checked
	free := ees_agents_free(&pass.run.agents) >= 0
	act, second := sf.tick(&state, &spec, pass.now, active, free)
	// The existing clock collapses to the newest due match and owns all
	// overlap decisions. Enumerate its bounded window for durable evidence.
	at := max(checked, pass.now - oc.MAX_AGE_SECONDS - 1)
	next, found, valid := sch.next_fire(spec.schedule, false, at)
	if !valid {return {.Corrupt, 0, false}}
	latest: i64 = -1
	for found && next <= pass.now && next <= state.last_checked {
		latest = next
		next, found, valid = sch.next_fire(spec.schedule, false, next)
		if !valid {return {.Corrupt, 0, false}}
	}
	changed := fenced
	if latest >= 0 {
		next, found, _ = sch.next_fire(spec.schedule, false, at)
		for found && next <= latest {
			skip := jobs.Outcome.Collapsed
			if next == latest {
				skip = .Overlap
				if state.has_current && state.current == next {skip = .None}
				for queued in state.queue[:state.queued] {
					if queued == next {skip = .None}
				}
			}
			item, built := topic_job_material(row, pass.pin, next, pass.now, allocator)
			if !built {return {.Denied, 0, false}}
			admitted := jobs.admit(image, pass.live, item, skip)
			if admitted.failure != .None {return admitted}
			changed ||= admitted.changed
			next, found, _ = sch.next_fire(spec.schedule, false, next)
		}
		row.watermark = max(row.watermark, state.last_checked)
	}
	if active == 0 && free && !pass.selected {
		candidate: ^jobs.Occurrence
		if act == .Fire {candidate = topic_job_queued(image, row.subject, second)}
		if manual != nil && (candidate == nil || row.prefer_manual) {candidate = manual}
		if candidate != nil {
			match := topic_job_item_current(pass, row, candidate, allocator)
			if match == .Busy || match == .IO {return {match, 0, false}}
			if match != .None {return jobs.fence_queued(image, row.subject, candidate.id)}
			claim := jobs.claim(image, pass.live, candidate.id)
			if claim.failure != .None {return claim}
			if candidate.stage == .Claimed {
				row.prefer_manual = candidate.manual == {}
				if candidate.manual == {} {sf.settle(&state, &spec, pass.now, false)}
				if !topic_job_copy_attempt(pass, row, candidate) {return {.IO, 0, false}}
			}
			changed ||= claim.changed
		}
	}
	if changed {row.clock = state}
	pass.state, pass.revision, pass.generation = state, row.record.revision, row.generation
	return {.None, 0, changed}
}

Topic_Job_Event :: struct {
	rule: Ees_Rule,
	envelope: evs.Envelope,
	doc: evs.Doc,
	raw: string,
}

topic_job_event :: proc(attempt: ^Topic_Job_Attempt, allocator: mem.Allocator) -> (Topic_Job_Event, bool) {
	item := &attempt.item
	id := attempt.record.id
	source := ees_join({id, "-topic-cron"}, allocator)
	rule := ees_join({id, "-topic-binding"}, allocator)
	if source == "" || rule == "" {return {}, false}
	for row in attempt.run.config.sources {
		if row.id == source || row.id == rule {return {}, false}
	}
	for row in attempt.run.config.rules {
		if row.id == rule || row.source == source {return {}, false}
	}
	key: [32]u8
	event: string
	if item.manual.action == .Run {
		event = fmt.bprintf(key[:], "manual-%d", item.id)
	} else {
		text, ok := oc.event_key(item.second, key[:])
		if !ok {return {}, false}
		event = text
	}
	event_name, err := strings.clone(event, allocator)
	if err != nil {return {}, false}
	doc, parsed := evs.parse(transmute([]u8)item.payload, allocator)
	if !parsed {return {}, false}
	env := evs.Envelope{source_id = source, event_id = event_name, occurred_at = item.second}
	rendered := evs.writer(allocator)
	evs.render_envelope(&doc, env, &rendered)
	if rendered.failed || evs.admit_envelope(env, source, len(rendered.bytes)) != .Ok {return {}, false}
	return {
		rule = {id = rule, source = source, workflow = attempt.record.workflow, routine = true,
		        authority = item.pins.link.authority, sequence = item.pins.link.sequence},
		envelope = env, doc = doc, raw = string(rendered.bytes[:]),
	}, true
}

@(private)
topic_job_receipt_matches :: proc(r: evs.Receipt, event: ^Topic_Job_Event) -> bool {
	name := evs.receipt_id(event.rule.source, event.envelope.event_id, event.rule.id)
	return r.source_id == event.rule.source && r.event_id == event.envelope.event_id &&
	       r.rule_id == event.rule.id && r.receipt_id == string(name[:]) && r.envelope == event.raw
}

@(private)
topic_job_recover_receipt :: proc(pass: ^Topic_Job_Pass, event: ^Topic_Job_Event, allocator: mem.Allocator) -> bool {
	guard: Ees_Guard
	_ = ees_guard_init(&guard, allocator)
	log: Ees_Log
	run := pass.run
	done := ees_log_open(&log, run.config.root_fd, false, .Serve, &run.agents, &guard, existing_only = true, try_once = true)
	if done != .Ok || log.needs_lf {
		_ = ees_log_close(&log)
		return false
	}
	pass.recorded = false
	name := evs.receipt_id(event.rule.source, event.envelope.event_id, event.rule.id)
	index, selected := evs.select_original(log.receipts[:], string(name[:]), event.rule.source)
	key := evs.Key{event.rule.source, event.envelope.event_id, event.rule.id}
	if selected == .Conflict || (selected == .Missing &&
	   evs.match_and_deduplicate(log.keys[:], key, .Serve, false).step == .Duplicate) {
		_ = ees_log_close(&log)
		return false
	}
	if selected == .Eligible {
		receipt := log.receipts[index]
		if !topic_job_receipt_matches(receipt, event) {
			_ = ees_log_close(&log)
			return false
		}
		id, id_error := strings.clone(receipt.receipt_id, allocator)
		detail, detail_error := strings.clone(receipt.detail, allocator)
		if id_error != nil || detail_error != nil {
			_ = ees_log_close(&log)
			return false
		}
		pass.recorded = true
		pass.receipt = {receipt_id = id, detail = detail, outcome = receipt.outcome}
	}
	if !ees_log_close(&log) {return false}
	pass.checked_absent = !pass.recorded
	return true
}

@(private)
topic_job_terminal :: proc(pass: ^Topic_Job_Pass, allocator: mem.Allocator) -> jobs.Outcome {
	item := &pass.attempt.item
	if pass.receipt.outcome == .Failed && pass.number == 0 {return .Refused}
	if pass.receipt.outcome != .Dispatched || pass.number == 0 {return .None}
	home := pass.run.agents.home
	facts, reason := runhome.inspect(home, pass.number)
	if reason.reason != .None || !facts.private || !facts.journal {return .None}
	path_buf: [1025]u8
	path, named := runhome.root(home, pass.number, path_buf[:])
	if !named {return .None}
	report, err := new(runhost.Report, allocator)
	if err != nil {return .None}
	digits: [runhome.MAX_NAME]u8
	_ = runhost.status_summary({"--store", path, "--run-id", runhome.number_text(pass.number, &digits)}, report)
	view := &report.view
	if report.kind != .View_Report || !view.has_terminal || !view.has_snapshot ||
	   view.identity.run_id != pass.number || view.identity.definition != item.pins.link.revision {return .None}
	snapshot := view.snapshot[:view.snapshot_n]
	key, decoded := runhost.catalog_snapshot_decode(snapshot)
	if !decoded || key.id != pass.attempt.record.workflow ||
	   key.authority != item.pins.link.authority || key.sequence != item.pins.link.sequence {return .None}

	// The committed catalog binding ties the journal header to the exact
	// instance as well as the selected definition and catalog coordinate.
	binding_buf: [1100]u8
	binding_path := fmt.bprintf(binding_buf[:], "%s/h-%016x/binding", path, pass.number)
	binding, read := ees_read_argument(binding_path, true, allocator)
	if !read || len(binding) != runhost.BINDING_BYTES {return .None}
	header, _, _, decoded_binding := runhost.decode_binding_catalog(binding)
	if !decoded_binding || header.identity != view.identity ||
	   !runhost.catalog_binding_policy_ok(binding, snapshot, item.pins.link.revision, item.pins.instance) {return .None}
	switch view.terminal.cause {
	case .Succeeded: return .Succeeded
	case .Cancelled: return .Cancelled
	case .None: return .None
	case .Failed, .Step_Limit, .Timeout, .Stalled, .Ambiguous, .Exhausted, .Internal, .Out_Of_Memory: return .Failed
	}
	return .None
}

@(private)
topic_job_attempt_pass :: proc(pass: ^Topic_Job_Pass, allocator: mem.Allocator) -> bool {
	event, built := topic_job_event(&pass.attempt, allocator)
	if !built || !topic_job_recover_receipt(pass, &event, allocator) {return false}
	if pass.recorded {
		if pass.receipt.outcome == .Dispatched {
			number, ok := tm.parse_number(pass.receipt.detail)
			if !ok || number == 0 {return false}
			pass.number = number
		}
		pass.ending = topic_job_terminal(pass, allocator)
		if pass.attempt.item.stage == .Claimed || pass.ending != .None {
			pass.phase = .Reconcile
			_ = topic_job_pass_scope(pass)
		}
		return false
	}
	item := &pass.attempt.item
	if item.stage != .Claimed || item.offer_started {return false}
	when TOPIC_JOB_DRIVER {
		topic_job_driver_barrier(&pass.slot.driver, -4, -5)
		if pass.slot.driver.fault {return false}
	}
	pass.phase, pass.opening = .Mark, true
	mark := topic_job_pass_scope(pass)
	if mark.failure != .None || !mark.changed || mark.id != item.id {return false}
	done, fresh := ees_offer_topic_job(pass.server, &pass.attempt, &event, allocator)
	if done == .Busy || done == .Contended || done == .Stopped || done == .Full || done == .Too_Large {
		pass.opening = false
		pass.ending = .Refused if done == .Full || done == .Too_Large else .None
		_ = topic_job_pass_scope(pass)
	}
	if done == .Ok && fresh {_ = evs.limit_step(&pass.server.tracker)}
	return true
}

topic_job_scheduler_pass :: proc(server: ^Ees_Server, now: i64, allocator: mem.Allocator) -> bool {
	slot := &server.schedules.topic_job
	if !slot.lock.held || slot.driver.fault {return false}
	pass := Topic_Job_Pass{
		server = server, run = &server.run, slot = slot, phase = .Snapshot, owner = allocator, now = now,
	}
	snapshot := topic_job_pass_scope(&pass)
	if snapshot.failure != .None {return false}
	handed := pass.attempt.item.id != 0 && topic_job_attempt_pass(&pass, allocator)
	// Even while a child is held, new calendar decisions are recorded and
	// eligible queued work is fenced immediately on policy drift.
	pass.phase, pass.attempt = .Tick, {}
	pass.selected = handed
	result := topic_job_pass_scope(&pass, project = true)
	if result.failure != .None {return handed}
	if pass.revision != 0 {
		slot.state, slot.revision, slot.generation = pass.state, pass.revision, pass.generation
	}
	if handed || pass.attempt.item.id == 0 {return handed}
	return topic_job_attempt_pass(&pass, allocator)
}

topic_job_scheduler_close :: proc(slot: ^Topic_Job_Slot) {
	if !js.fire_close(&slot.lock) {_ = ees_write(.Err, "noko: topic job firing lock close failed\n")}
}

// Called inside the event writer, using only nonblocking policy and job locks.
// The original spawn callback runs while the current attempt is read-locked.
topic_job_guard_spawn :: proc(attempt: ^Topic_Job_Attempt, request: ^evs.Agent_Request,
                             data: rawptr, spawn: proc(rawptr) -> bool) -> bool {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return false}
	defer virtual.arena_destroy(&arena)
	pass := Topic_Job_Pass{
		run = attempt.run, slot = attempt.slot, phase = .Spawn, attempt = attempt^,
		owner = virtual.arena_allocator(&arena), spawn_data = data, spawn = spawn, request = request,
	}
	_ = topic_job_pass_scope(&pass)
	return pass.spawned
}

topic_job_dispatch_matches :: proc(attempt: ^Topic_Job_Attempt, workflow: ^Ees_Workflow,
                                  pairs: []evs.Pair, allocator: mem.Allocator) -> bool {
	if !topic_job_plan_safe(&workflow.plan) {return false}
	sum := fp.summary(&workflow.plan) or_return
	inputs, ok := topic_job_inputs_encode(pairs, allocator)
	return ok && sum.instance == attempt.item.pins.instance &&
	       sum.revision == attempt.item.pins.link.revision &&
	       inputs == attempt.item.inputs
}

// Verification-only inherited pipes. Production binaries never read these
// variables. Each clock command is acknowledged after the production pass.
TOPIC_JOB_DRIVER :: #config(TOPIC_JOB_DRIVER, false)

Topic_Job_Driver :: struct {
	input, output: posix.FD,
	now, pending, hold: i64,
	active, ack, fault: bool,
}

@(private)
topic_job_driver_read :: proc(driver: ^Topic_Job_Driver, wait_ms: i32) -> (i64, bool) {
	poll := posix.pollfd{fd = driver.input, events = {.IN}}
	n := posix.poll(&poll, 1, wait_ms)
	if n == 0 {return 0, false}
	if n < 0 || .IN not_in poll.revents {
		driver.fault = true
		return 0, false
	}
	value: i64le
	if posix.read(driver.input, cast([^]u8)&value, size_of(value)) != size_of(value) {
		driver.fault = true
		return 0, false
	}
	return i64(value), true
}

@(private)
topic_job_driver_ack :: proc(driver: ^Topic_Job_Driver, value: i64) -> bool {
	wire := i64le(value)
	return posix.write(driver.output, cast([^]u8)&wire, size_of(wire)) == size_of(wire)
}

@(private)
topic_job_driver_barrier :: proc(d: ^Topic_Job_Driver, command, notice: i64) {
	if d.hold != command {return}
	d.hold = 0
	if !topic_job_driver_ack(d, notice) {d.fault = true; return}
	resume, read := topic_job_driver_read(d, 10000)
	d.fault = !read || resume != -3
}

topic_job_driver_open :: proc(server: ^Ees_Server) -> bool {
	when TOPIC_JOB_DRIVER {
		if .Fire not_in server.run.jobs.selected.rights {return true}
		input, a := tm.parse_number(ees_env("NOKO_TOPIC_JOBS_CLOCK_IN"))
		output, b := tm.parse_number(ees_env("NOKO_TOPIC_JOBS_CLOCK_OUT"))
		if !a || !b || input < 3 || output < 3 || input == output ||
		   input > u64(max(i32)) || output > u64(max(i32)) {return false}
		driver := &server.schedules.topic_job.driver
		driver^ = {input = posix.FD(input), output = posix.FD(output), active = true}
		in_info, out_info: posix.stat_t
		if posix.fstat(driver.input, &in_info) != .OK || posix.fstat(driver.output, &out_info) != .OK ||
		   !posix.S_ISFIFO(in_info.st_mode) || !posix.S_ISFIFO(out_info.st_mode) ||
		   in_info.st_nlink != 0 || out_info.st_nlink != 0 {return false}
		initial, read := topic_job_driver_read(driver, 5000)
		if !read || initial < 1 || initial > routine.MAX_MS / 1000 {return false}
		driver.now = initial
		// lifetime: server owns the slot until the listener loop has exited.
		server.schedules.clock_user = driver
		server.schedules.clock = proc(data: rawptr) -> i64 {return (^Topic_Job_Driver)(data).now}
		server.run.agents.hook_user = driver
		server.run.agents.launch_hook = proc(data: rawptr, point: Ees_Launch_Point) {
			if point == .Published {topic_job_driver_barrier((^Topic_Job_Driver)(data), -1, -2)}
		}
	}
	return true
}

topic_job_driver_sample :: proc(slot: ^Topic_Job_Slot) {
	when TOPIC_JOB_DRIVER {
		d := &slot.driver
		if !d.active || d.fault {return}
		value, ready := topic_job_driver_read(d, 0)
		if !ready {return}
		if value == -1 || value == -4 {
			d.hold = value
		} else if value >= 1 && value <= routine.MAX_MS / 1000 {
			d.now = value
		} else {
			d.fault = true
		}
		d.pending, d.ack = value, true
	}
}

topic_job_driver_step :: proc(slot: ^Topic_Job_Slot) -> bool {
	when TOPIC_JOB_DRIVER {
		d := &slot.driver
		if d.ack && !d.fault {
			d.fault = !topic_job_driver_ack(d, d.pending)
		}
		d.ack = false
		return !d.fault
	}
	return true
}

@(private)
topic_job_spawn_request :: proc(pass: ^Topic_Job_Pass, row: ^jobs.Binding, item: ^jobs.Occurrence) -> bool {
	request := pass.request
	agents := &pass.run.agents
	snapshot := catalog.cli_snapshot(request.snapshot) or_return
	path_buf: [1025]u8
	path := runhome.root(agents.home, request.run_id, path_buf[:]) or_return
	return request.store == path && snapshot.id == row.record.workflow &&
	       snapshot.authority == item.pins.link.authority && snapshot.sequence == item.pins.link.sequence &&
	       request.claude == agents.grant.executable && request.workdir == agents.grant.working_dir &&
	       request.home == agents.grant.home && request.model == agents.grant.model &&
	       request.deadline_ms == agents.deadline_ms && request.max_steps == agents.max_steps
}
