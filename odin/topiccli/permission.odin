package topiccli

import th "../taskhandover"
import tp "../topics"
import wb "../workboard"
import "core:strings"
import "core:unicode/utf8"

Permission_Verb :: enum {Publish, Answer, Recover}

Permission_Request :: struct {
	verb: Permission_Verb,
	scope: tp.Permission_Scope,
	store, run, revision: string,
	option: bool,
	grant: []string, // borrowed argv, passed synchronously to the host
}

Permission_Code :: enum {
	Unavailable, Ok, Usage, Scope, Stale, Expired, Superseded, Cancelled,
	Duplicate, Indeterminate, Busy,
}

Permission_Result :: struct {
	code: Permission_Code,
	sequence: tp.Sequence,
}

@(private)
Permission_Flag :: enum {
	Store, Device, Inode, Bot, Topic, Task, Generation, Run, Question,
	Park, Digest, Profile, Target, Operation, Write, Expected, Option,
}

@(private)
PERMISSION_FLAGS := [Permission_Flag]string{
	.Store = "--store", .Device = "--device", .Inode = "--inode", .Bot = "--bot",
	.Topic = "--topic", .Task = "--task", .Generation = "--generation", .Run = "--run-id",
	.Question = "--question-id", .Park = "--if-revision", .Digest = "--digest",
	.Profile = "--profile", .Target = "--target", .Operation = "--operation",
	.Write = "--write", .Expected = "--expected", .Option = "--option",
}

PERMISSION_HELP :: `Usage: noko topic permission publish SCOPE WRITE
       noko topic permission answer SCOPE WRITE --option true|false GRANT
       noko topic permission recover SCOPE WRITE GRANT
SCOPE = --store DIR --device DEV --inode INO --bot BOT --topic topic:SLUG
        --task TASK --generation GEN --run-id RUN --question-id QUESTION
        --if-revision PARK --digest DIGEST
WRITE = --profile local --target local --operation noko.topic.permission.VERB --write --expected REVISION
GRANT is the original plain agent launch grant, starting with --authorize-launch.
After an indeterminate result, inspect activity and the run before retrying.
`

parse_permission :: proc(args: []string) -> (Permission_Request, bool) {
	if len(args) == 0 {return {}, false}
	req: Permission_Request
	switch args[0] {
	case "publish": req.verb = .Publish
	case "answer": req.verb = .Answer
	case "recover": req.verb = .Recover
	case: return {}, false
	}
	values: [Permission_Flag]string
	seen: bit_set[Permission_Flag]
	for i := 1; i < len(args); {
		arg := args[i]
		if arg == "--authorize-launch" {
			req.grant = args[i:]
			break
		}
		found := false
		for flag in Permission_Flag {
			if PERMISSION_FLAGS[flag] != arg {continue}
			if flag in seen {return {}, false}
			seen += {flag}
			i += 1
			if flag != .Write {
				if i == len(args) {return {}, false}
				values[flag] = args[i]
				i += 1
			}
			found = true
			break
		}
		if !found {return {}, false}
	}
	required := bit_set[Permission_Flag]{.Store, .Device, .Inode, .Bot, .Topic, .Task,
		.Generation, .Run, .Question, .Park, .Digest, .Profile, .Target, .Operation, .Write, .Expected}
	if req.verb == .Answer {required += {.Option}}
	if seen != required || (req.verb == .Publish) != (len(req.grant) == 0) {return {}, false}
	operation := values[.Operation]
	prefix := "noko.topic.permission."
	if !strings.has_prefix(operation, prefix) || operation[len(prefix):] != args[0] ||
	   values[.Profile] != "local" || values[.Target] != "local" {return {}, false}
	req.store, req.run, req.revision = values[.Store], values[.Run], values[.Park]
	if len(req.store) == 0 || len(req.store) > MAX_STORE || req.store[0] != '/' || !utf8.valid_string(req.store) {return {}, false}
	for c in transmute([]u8)req.store {
		if c == 0 {return {}, false}
	}
	p := &req.scope
	numeric := [7]Permission_Flag{.Device, .Inode, .Bot, .Generation, .Run, .Park, .Expected}
	for flag in numeric {
		n, ok := parse_u63(values[flag])
		if !ok || n == 0 {return {}, false}
		#partial switch flag {
		case .Device: p.device = n
		case .Inode: p.inode = n
		case .Bot: p.key.bot = tp.MainBot_ID(n)
		case .Generation: p.generation = n
		case .Run: p.run_id = n
		case .Park: p.park = n
		case .Expected: p.key.revision = tp.Revision(n)
		case: return {}, false
		}
	}
	topic, topic_ok := wb.topic_make(values[.Topic])
	if !topic_ok || !th.task_id_ok(values[.Task]) || !th.question_id_ok(values[.Question]) ||
	   !tp.permission_digest_ok(values[.Digest]) {return {}, false}
	p.key.topic = topic
	p.task_n = u8(copy(p.task[:], values[.Task]))
	copy(p.question[:], values[.Question])
	copy(p.digest[:], values[.Digest])
	if req.verb == .Answer {
		if values[.Option] != "true" && values[.Option] != "false" {return {}, false}
		req.option = values[.Option] == "true"
	}
	if !tp.permission_scope_valid(p) {return {}, false}
	return req, true
}

// The host supplies independently checked facts while the run owner is held.
Permission_Live :: struct {
	current, stopped, in_budget, same_source, terminal, pending, reserved: bool,
	answers, dispatches: int,
}

permission_live_code :: proc(f: Permission_Live, resume: bool) -> Permission_Code {
	if !f.current {return .Superseded}
	if f.stopped {return .Cancelled}
	if !f.in_budget {return .Expired}
	if !f.same_source {return .Stale}
	if resume {
		if f.dispatches != 0 {return .Duplicate}
		if f.terminal || f.answers != 1 || !f.reserved {return .Stale}
	} else {
		if f.answers != 0 {return .Duplicate}
		if f.terminal || !f.pending || !f.reserved {return .Stale}
	}
	return .Ok
}
