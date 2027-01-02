#+build darwin
// Routine steps over the routine store. A write is keyed by the request id of
// its step, so that the store's receipt keeps a repeated attempt from acting
// twice (docs/migration/noko-state-steps.md section 5.7).
package statestephost

import statestep ".."
import policy "../../cachepolicy"
import routine "../../routine"
import store "../../routine/store"
import "core:strings"
import "core:time"

ROUTINE_OWNER :: "local"
ROUTINE_DEFAULT_LIMIT :: 100
STALE_TRIES :: 3
// A reader between the creation of routines.db and its schema sees Corrupt.
HALF_CREATED_WAIT :: 200 * time.Millisecond

@(private)
routine_reason :: proc(e: routine.Error) -> statestep.Reason {
	switch e {
	case .None: return .None
	case .Invalid: return .Config
	case .Missing, .Missing_Store: return .Missing
	// Request_Conflict is handled before this: the step already committed.
	case .Stale, .Request_Conflict: return .Conflict
	case .Transition: return .Transition
	case .Unapproved: return .Unapproved
	case .Exhausted: return .Limit
	case .Busy: return .Busy
	case .Unsafe: return .Unsafe
	case .Corrupt: return .Corrupt
	case .Time, .Storage, .Unknown: return .Storage
	case .Out_Of_Memory: return .Out_Of_Memory
	}
	return .Storage
}

@(private)
routine_definite :: proc(e: routine.Error) -> bool {
	#partial switch e {
	case .Unknown, .Storage, .Corrupt, .Out_Of_Memory: return false
	}
	return true
}

@(private)
status_name :: proc(s: routine.Status) -> string {
	switch s {
	case .Active: return "active"
	case .Disabled: return "disabled"
	case .Completed: return "completed"
	}
	return ""
}

@(private)
status_of :: proc(name: string) -> (routine.Status, bool) {
	for s in routine.Status {
		if status_name(s) == name {return s, true}
	}
	return .Active, false
}

@(private)
policy_name :: proc(p: routine.Policy) -> string {
	switch p {
	case .None: return ""
	case .Skip: return "skip"
	case .Cancel_Running: return "cancelRunning"
	case .Queue: return "queue"
	case .Concurrent: return "concurrent"
	}
	return ""
}

// `AUTHORITY/ID/N`, the spelling of --catalog-token.
parse_token :: proc(s: string) -> (authority: [16]u8, id: string, sequence: i64, ok: bool) {
	if len(s) < 35 || s[32] != '/' {return}
	nibble :: proc(c: u8) -> (u8, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		case 'A' ..= 'F': return c - 'A' + 10, true
		}
		return 0, false
	}
	for i in 0 ..< 16 {
		high, high_ok := nibble(s[2 * i])
		low, low_ok := nibble(s[2 * i + 1])
		if !high_ok || !low_ok {return}
		authority[i] = high * 16 + low
	}
	rest := s[33:]
	slash := strings.index_byte(rest, '/')
	if authority == {} || slash <= 0 || slash + 1 == len(rest) || !routine.workflow_valid(rest[:slash]) {return}
	for c in transmute([]u8)rest[slash + 1:] {
		if c < '0' || c > '9' || sequence > (max(i64) - i64(c - '0')) / 10 {return}
		sequence = sequence * 10 + i64(c - '0')
	}
	if sequence <= 0 {return}
	return authority, rest[:slash], sequence, true
}

@(private)
put_time :: proc(b: ^strings.Builder, ms: i64) {
	out: [routine.UTC_BYTES]u8
	if !routine.format_utc(ms, &out) {
		put(b, "null")
		return
	}
	put_quoted(b, string(out[:]))
}

@(private)
put_optional :: proc(b: ^strings.Builder, s: string, present: bool) {
	if present {put_quoted(b, s)} else {put(b, "null")}
}

// The Rust view. This registry never starts a routine.
routine_view :: proc(b: ^strings.Builder, r: routine.Record) {
	digits: [32]u8
	put(b, `{"routineId":`)
	put_quoted(b, r.id)
	put(b, `,"name":`)
	put_quoted(b, r.name)
	put(b, `,"instruction":`)
	put_optional(b, r.instruction, r.has_instruction)
	put(b, `,"task":`)
	put_quoted(b, r.task)
	put(b, `,"schedule":"*/`, int_text(digits[:], i64(r.step_minutes)), ` * * * *"`)
	put(b, `,"timezone":`)
	put_optional(b, r.timezone, r.has_timezone)
	put(b, `,"workflowName":`)
	put_quoted(b, r.workflow)
	put(b, `,"completionCriteria":`)
	put_optional(b, r.criteria, r.has_criteria)
	put(b, `,"status":`)
	put_quoted(b, status_name(r.status))
	put(b, `,"createdAt":`)
	put_time(b, r.created_ms)
	put(b, `,"updatedAt":`)
	put_time(b, r.updated_ms)
	put(b, `,"completedAt":`)
	if r.status == .Completed {put_time(b, r.completed_ms)} else {put(b, "null")}
	put(b, `,"completionNote":`)
	put_optional(b, r.note, r.has_note)
	put(b, `,"lastRunAt":null,"runCount":0,"sourceId":"`, r.id, `-cron","bindingId":"`, r.id, `-binding"`)
	put(b, `,"deactivateWorkflowOnCompletion":`)
	put(b, "true" if r.deactivate else "false")
	put(b, `,"origin":null,"overlapPolicy":`)
	put_optional(b, policy_name(r.policy), r.policy != .None)
	put(b, `,"maxQueuedRuns":`)
	if r.policy == .Queue && r.cap != 0 {put(b, int_text(digits[:], i64(r.cap)))} else {put(b, "null")}
	put(b, `,"maxConcurrentRuns":`)
	if r.policy == .Concurrent && r.cap != 0 {put(b, int_text(digits[:], i64(r.cap)))} else {put(b, "null")}
	put(b, `,"botId":null}`)
}

@(private)
operation_of :: proc(op: statestep.Op) -> string {
	return statestep.op_id(op)[len("noko/routine-"):]
}

@(private)
put_head :: proc(w: ^Work, b: ^strings.Builder, status: string) {
	put(b, `{"status":`)
	put_quoted(b, status)
	put(b, `,"addon":`)
	put_quoted(b, statestep.op_id(w.r.op))
	put(b, `,"operation":`)
	put_quoted(b, operation_of(w.r.op))
	put(b, `,"stepId":`)
	put_quoted(b, w.r.step)
}

@(private)
routine_result :: proc(w: ^Work, r: routine.Record) -> End {
	b := strings.builder_make(w.a)
	put_head(w, &b, status_name(r.status) if w.r.op == .Routine_Update_Status else "ok")
	put(&b, `,"routineId":`)
	put_quoted(&b, r.id)
	put(&b, `,"routine":`)
	routine_view(&b, r)
	#partial switch w.r.op {
	case .Routine_Create: put(&b, `,"created":true`)
	case .Routine_Complete: put(&b, `,"completed":true`)
	}
	if w.r.op != .Routine_Get {put(&b, `,"diagnostics":[]`)}
	put(&b, "}")
	return done(strings.to_string(b))
}

@(private)
deleted_result :: proc(w: ^Work, id: string) -> End {
	b := strings.builder_make(w.a)
	put_head(w, &b, "ok")
	put(&b, `,"deleted":true,"routineId":`)
	put_quoted(&b, id)
	put(&b, `,"diagnostics":[]}`)
	return done(strings.to_string(b))
}

// A read, repeated while the store is locked or half created.
@(private)
routine_get :: proc(w: ^Work, root, id: string) -> (snapshot: store.Snapshot, err: routine.Error, over: End) {
	start := time.tick_now()
	for {
		if stopped(w) {return {}, .Busy, STOPPED}
		snapshot, err = store.get(root, ROUTINE_OWNER, id, w.a)
		if err != .Busy && err != .Corrupt {return}
		again, end := pause(w, start, LOCK_WAIT if err == .Busy else HALF_CREATED_WAIT)
		if again {continue}
		return snapshot, err, end
	}
}

@(private)
run_list :: proc(w: ^Work, root: string) -> End {
	filter := store.Filter{limit = ROUTINE_DEFAULT_LIMIT}
	for source in ([2]policy.Value{w.config, w.input}) {
		if v, found := policy.member(source, "limit"); found {
			if n, ok := policy.integer(v); ok {
				// Out of range stays out of range, and the store refuses it.
				filter.limit = int(clamp(n, 0, routine.LIST_MAX + 1))
				break
			}
		}
	}
	if name, found := text_field(w, "status"); found {
		status, ok := status_of(name)
		if !ok {return failed(.Config)}
		filter.status, filter.has_status = status, true
	}
	if name, found := text_field(w, "workflowName"); found {filter.workflow = name}
	start := time.tick_now()
	page: store.Page
	for {
		if stopped(w) {return STOPPED}
		err: routine.Error
		page, err = store.list(root, ROUTINE_OWNER, filter, w.a)
		// No database yet means no routine.
		if err == .None || err == .Missing_Store {break}
		if err == .Busy || err == .Corrupt {
			again, over := pause(w, start, LOCK_WAIT if err == .Busy else HALF_CREATED_WAIT)
			if again {continue}
			if over.o == .Stopped {return over}
		}
		return failed(routine_reason(err))
	}
	b := strings.builder_make(w.a)
	put_head(w, &b, "ok")
	digits: [32]u8
	put(&b, `,"count":`, int_text(digits[:], i64(len(page.items))), `,"routines":[`)
	for item, i in page.items {
		if i > 0 {put(&b, ",")}
		routine_view(&b, item.record)
	}
	put(&b, "]}")
	return done(strings.to_string(b))
}

// Where the catalog snapshot of a nested read comes from.
@(private)
Link_Source :: enum u8 {
	None, // no catalog read
	Supplied, // the step's catalogToken and routine texts
	Saved, // the link and texts stored in the routine, as just read
}

// The one read outside the state directory that the Records grant carries: a
// routine command that leaves a routine active asks the catalog, through
// Request.link, to admit a definition. Every read is a row here, and no other
// operation, action or target status reads anything (noko-state-steps.md 5.7).
@(private)
NESTED_READS := [?]struct {op: statestep.Op, action: routine.Action, status: routine.Status, source: Link_Source} {
	{.Routine_Create, .Create, .Active, .Supplied},
	{.Routine_Update_Status, .Set_Status, .Active, .Saved},
}

@(private)
nested_read :: proc(op: statestep.Op, action: routine.Action, status: routine.Status) -> Link_Source {
	for row in NESTED_READS {
		if row.op == op && row.action == action && row.status == status {return row.source}
	}
	return .None
}

// One apply, made while the catalog is held when the command needs a link.
@(private)
Apply :: struct {
	root, request: string,
	command:       routine.Command,
	w:             ^Work,
	snapshot:      store.Snapshot,
	err:           routine.Error,
}

// lifetime: data is the Apply on the stack of routine_apply, which waits for the
// route link to return.
@(private)
apply_body :: proc(data: rawptr, link: ^routine.Link) {
	call := (^Apply)(data)
	now := time.to_unix_nanoseconds(time.now()) / 1_000_000
	call.snapshot, call.err = store.apply(call.root, ROUTINE_OWNER, call.request, call.command, now, link, call.w.a)
}

@(private)
routine_apply :: proc(w: ^Work, call: ^Apply, linked: bool, authority: [16]u8, workflow: string, sequence: i64,
	criteria, instruction: string) {
	if linked && w.r.link.with != nil {
		w.r.link.with(w.r.link.ctx, authority, workflow, sequence, criteria, instruction, call, apply_body)
	} else {
		apply_body(call, nil)
	}
}

@(private)
create_command :: proc(w: ^Work) -> (c: routine.Command, reason: statestep.Reason) {
	c.action = .Create
	name, has_name := text_field(w, "name")
	if !has_name {name, has_name = text_field(w, "routineName")}
	workflow, has_workflow := text_field(w, "workflowName")
	if !has_workflow {workflow, has_workflow = text_field(w, "workflow")}
	task, has_task := text_field(w, "task")
	token, has_token := text_field(w, "catalogToken")
	if !has_name || !has_workflow || !has_task || !has_token {return c, .Config}
	c.name, c.workflow, c.task = name, workflow, task
	authority, id, sequence, ok := parse_token(token)
	if !ok || id != workflow {return c, .Config}
	c.authority, c.sequence = authority, sequence
	schedule, has_schedule := text_field(w, "schedule")
	every, has_every := text_field(w, "every")
	if has_schedule == has_every {return c, .Config}
	if has_schedule {
		c.step_minutes, ok = routine.parse_schedule(schedule)
	} else {
		c.step_minutes, ok = routine.parse_every(every)
	}
	if !ok {return c, .Config}
	c.criteria, c.has_criteria = text_field(w, "completionCriteria")
	c.instruction, c.has_instruction = text_field(w, "instruction")
	c.timezone, c.has_timezone = text_field(w, "timezone")
	for source in ([2]policy.Value{w.config, w.input}) {
		if v, found := policy.member(source, "deactivateWorkflowOnCompletion"); found && v.kind == .Bool {
			// Neither source can authorize catalog activation changes.
			if v.boolean {return c, .Unsupported}
		}
	}
	return c, .None
}

// false only for an explicit "conditionMet": false.
@(private)
condition_met :: proc(w: ^Work) -> bool {
	for source in ([2]policy.Value{w.config, w.input}) {
		if v, found := policy.member(source, "conditionMet"); found && v.kind == .Bool {return v.boolean}
	}
	return true
}

@(private)
run_write :: proc(w: ^Work, root, id: string, command: routine.Command) -> End {
	request := w.r.request_id
	call := Apply{root = root, request = string(request[:]), command = command, w = w}
	start := time.tick_now()
	stale := 0
	for {
		if stopped(w) {return STOPPED}
		call.command = command
		// Decided again on every attempt: a saved link is read with its row.
		source := nested_read(w.r.op, command.action, command.status)
		linked := source == .Supplied
		authority := command.authority
		workflow := command.workflow
		sequence := command.sequence
		criteria, instruction := command.criteria, command.instruction
		if command.action != .Create {
			prior, err, over := routine_get(w, root, id)
			if over.o == .Stopped {return over}
			#partial switch err {
			case .None:
				call.command.expected = prior.record.revision
				if source == .Saved {
					linked = true
					authority, sequence = prior.record.link.authority, prior.record.link.sequence
					workflow = prior.record.workflow
					criteria, instruction = prior.record.criteria, prior.record.instruction
				}
			// The receipt is looked up before the row, so apply decides.
			case .Missing: call.command.expected = 1
			case: return failed(routine_reason(err))
			}
		}
		if w.latch.failed {return NO_MEMORY}
		if stopped(w) {return STOPPED}
		routine_apply(w, &call, linked, authority, workflow, sequence, criteria, instruction)
		#partial switch call.err {
		case .None:
			if command.action == .Delete {return deleted_result(w, call.snapshot.record.id)}
			return routine_result(w, call.snapshot.record)
		case .Stale:
			stale += 1
			if stale < STALE_TRIES {continue}
		case .Busy:
			again, over := pause(w, start)
			if again {continue}
			if over.o == .Stopped {return over}
		case .Request_Conflict:
			// Only this step has this request id, so it has already committed.
			if command.action == .Delete {return deleted_result(w, id)}
			current, err, over := routine_get(w, root, id)
			if over.o == .Stopped || err != .None {
				omitted: [MIN_OUT]u8
				n := statestep.render_omitted(omitted[:], w.r.op)
				text, cerr := strings.clone(string(omitted[:n]), w.a)
				return done(text) if cerr == nil else LOST
			}
			return routine_result(w, current.record)
		}
		if !routine_definite(call.err) {return LOST}
		return failed(routine_reason(call.err))
	}
}

@(private)
run_routine :: proc(w: ^Work) -> End {
	// An unmet condition has no effect, so nothing is opened.
	if w.r.op == .Routine_Complete && !condition_met(w) {
		id, found := text_field(w, "routineId")
		b := strings.builder_make(w.a)
		put_head(w, &b, "ok")
		put(&b, `,"completed":false,"routineId":`)
		put_quoted(&b, id if found else "-")
		put(&b, `,"reason":"completion condition not met; routine stays active"}`)
		return done(strings.to_string(b))
	}
	command: routine.Command
	id := ""
	#partial switch w.r.op {
	case .Routine_List:
	case .Routine_Create:
		reason: statestep.Reason
		command, reason = create_command(w)
		if reason != .None {return failed(reason)}
	case:
		found: bool
		id, found = text_field(w, "routineId")
		if !found {return failed(.Config)}
		command.target = id
		#partial switch w.r.op {
		case .Routine_Update_Status:
			name, has := text_field(w, "status")
			status, ok := status_of(name)
			if !has || !ok {return failed(.Config)}
			command.action, command.status = .Set_Status, status
		case .Routine_Complete:
			command.action = .Complete
			command.note, command.has_note = text_field(w, "note")
		case .Routine_Delete:
			command.action = .Delete
		}
	}
	root, reason := area(w, "routines")
	if reason != .None {return failed(reason)}
	#partial switch w.r.op {
	case .Routine_List: return run_list(w, root)
	case .Routine_Get:
		snapshot, err, over := routine_get(w, root, id)
		if over.o == .Stopped {return over}
		// No database yet: as for an unknown id.
		if err != .None {return failed(routine_reason(err))}
		return routine_result(w, snapshot.record)
	}
	return run_write(w, root, id, command)
}
