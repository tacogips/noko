#+build darwin
package main

// `noko instance`: argument decoding, help and JSON output only. Every rule and
// all storage live in odin/instances. Operands are matched in the documented
// order and an invalid form exits 2 before stdin, a bind or any store access.

import ins "../../instances"
import pdfcli "../../pdfcli"
import flowrun "../../flowrun"
import "core:strconv"
import "core:strings"

INSTANCE_HELP :: `usage: noko instance <create|show|list|update|remove|serve|reload|run|executions|cancel> --store ROOT --profile P --scope user|project ...
Author named workflow instances in one private store. ROOT is an explicit
absolute 0700 directory of yours and is never inferred. Only run executes, and
a plan with agent nodes needs an explicit launch grant. Each verb has its own
help: noko instance VERB --help
  create  --identity I --workflow W --definition FILE --display-name N --if-revision R
  show    --identity I
  list    [--workflow W] [--after I] [--limit L]
  update  --identity I --display-name N --if-revision R
  remove  --identity I --if-revision R
  serve   --once --allow read|write [--definition FILE] [--historical]
  reload  --identity I --if-revision R --definition FILE
  run     --identity I --if-revision R [--wait] [[--max-steps N] [--deadline-ms N] GRANT]
  executions --identity I [--limit N]
  cancel  --identity I --if-revision R --session S [--reason LABEL]
`

INSTANCE_HELP_CREATE :: `usage: noko instance create --store ROOT --profile P --scope user|project --identity I --workflow W --definition FILE --display-name N --if-revision R
Bind a new instance to the workflow definition in FILE, an absolute private file
whose workflow id is exactly W. Compute and assistant agent steps are admitted;
dependencies and reviewers are not. An agent node has full access unless the
workflow states agentSandbox. R is 0 for a never used identity, or the tombstone
revision to recreate a removed one.
example: noko instance create --store /private/store --profile local --scope user --identity nightly --workflow report --definition /private/report.json --display-name "Nightly report" --if-revision 0
`

INSTANCE_HELP_SHOW :: `usage: noko instance show --store ROOT --profile P --scope user|project --identity I
Print one live instance. A removed identity answers NotFound with its tombstone
revision, which a recreate needs.
example: noko instance show --store /private/store --profile local --scope user --identity nightly
`

INSTANCE_HELP_LIST :: `usage: noko instance list --store ROOT --profile P --scope user|project [--workflow W] [--after I] [--limit L]
List live instances of one profile and scope in identity byte order. L is 1 to 32
and defaults to 32. Pass the last identity as --after while hasMore is true.
example: noko instance list --store /private/store --profile local --scope user --workflow report --limit 10
`

INSTANCE_HELP_UPDATE :: `usage: noko instance update --store ROOT --profile P --scope user|project --identity I --display-name N --if-revision R
Rename a live instance. R must equal its current revision. The workflow binding
never changes.
example: noko instance update --store /private/store --profile local --scope user --identity nightly --display-name "Daily report" --if-revision 1
`

INSTANCE_HELP_REMOVE :: `usage: noko instance remove --store ROOT --profile P --scope user|project --identity I --if-revision R
Remove a live instance at its current revision R. A tombstone keeps the next
revision so old writes stay stale.
example: noko instance remove --store /private/store --profile local --scope user --identity nightly --if-revision 2
`

INSTANCE_HELP_SERVE :: `usage: noko instance serve --store ROOT --profile P --scope user|project --once --allow read|write [--definition FILE] [--historical]
Serve exactly one authenticated GraphQL request on 127.0.0.1. ROOT, P and scope
are fixed at launch and no request can choose another store or file. read allows
only queries and write only mutations, which is your consent to change the store.
FILE is valid with write only and mounts createWorkflowInstance. stdin carries
exactly 64 lowercase hex characters and one LF, then EOF. The request sends it as
"Authorization: Bearer <secret>". stdout receives http://127.0.0.1:PORT/graphql.
The server stops after one request or 60 seconds (hard alarm at 61).
Queries: workflowInstance(identity) workflowInstances(workflow, after, limit)
Mutations: createWorkflowInstance(identity, workflow, displayName, ifRevision)
           updateWorkflowInstance(identity, displayName, ifRevision)
           deleteWorkflowInstance(identity, ifRevision)
With --historical the same five names take the older JSON shapes. Reads return
JSON and accept optional scope and workflowScope. createWorkflowInstance(input)
and updateWorkflowInstance(input) take identity, workflowId, ifRevision, scope,
workflowScope, displayName and configuration.environmentVariables. Omitted
members and variables are kept. Delete still requires ifRevision.
`

INSTANCE_USAGE :: "usage: noko instance <create|show|list|update|remove|serve|reload|run|executions|cancel> --store ROOT --profile P --scope user|project ... (see noko instance --help)\n"

Instance_Command :: struct {
	target: ins.Target,
	op:     ins.Operation,
	serve:  bool,
	mode:       Instance_Mode,
	historical: bool,
	execution:  Instance_Execution_Request,
}

@(private = "file")
instance_help_of :: proc(verb: string) -> (string, bool) {
	switch verb {
	case "create": return INSTANCE_HELP_CREATE, true
	case "show":   return INSTANCE_HELP_SHOW, true
	case "list":   return INSTANCE_HELP_LIST, true
	case "update": return INSTANCE_HELP_UPDATE, true
	case "remove": return INSTANCE_HELP_REMOVE, true
	case "serve":  return INSTANCE_HELP_SERVE, true
	case "reload": return INSTANCE_HELP_RELOAD, true
	case "run":    return INSTANCE_HELP_RUN, true
	case "executions": return INSTANCE_HELP_EXECUTIONS, true
	case "cancel": return INSTANCE_HELP_CANCEL, true
	}
	return "", false
}

// Consume `flag VALUE` pairs in the given order.
@(private = "file")
instance_operands :: proc(rest: []string, flags: []string, values: []^string) -> bool {
	if len(rest) != 2 * len(flags) { return false }
	for flag, i in flags {
		if rest[2 * i] != flag { return false }
		values[i]^ = rest[2 * i + 1]
	}
	return true
}

// Strings borrow argv. help is non-empty for a help request.
instance_parse :: proc(tail: []string) -> (cmd: Instance_Command, help: string, ok: bool) {
	if len(tail) == 1 && tail[0] == "--help" { return {}, INSTANCE_HELP, true }
	if len(tail) == 2 && tail[1] == "--help" {
		text, known := instance_help_of(tail[0])
		return {}, text, known
	}
	if len(tail) < 7 || tail[1] != "--store" || tail[3] != "--profile" || tail[5] != "--scope" { return {}, "", false }
	cmd.target.root, cmd.target.profile = tail[2], tail[4]
	switch tail[6] {
	case "user": cmd.target.scope = .User
	case "project": cmd.target.scope = .Project
	case: return {}, "", false
	}
	if !ins.path_ok(cmd.target.root) || !ins.public_id(cmd.target.profile) { return {}, "", false }
	rest := tail[7:]
	if verb := instance_execution_verb(tail[0]); verb != .None {
		request, request_ok := instance_execution_parse(verb, rest)
		if !request_ok { return {}, "", false }
		cmd.execution = request
		return cmd, "", true
	}
	op := &cmd.op
	revision: string
	switch tail[0] {
	case "create":
		op.verb = .Create
		if !instance_operands(rest, {"--identity", "--workflow", "--definition", "--display-name", "--if-revision"},
		                      {&op.identity, &op.workflow, &op.definition, &op.display_name, &revision}) { return {}, "", false }
	case "show":
		op.verb = .Show
		if !instance_operands(rest, {"--identity"}, {&op.identity}) { return {}, "", false }
	case "list":
		op.verb = .List
		if len(rest) >= 2 && rest[0] == "--workflow" {
			op.workflow, op.has_workflow = rest[1], true
			rest = rest[2:]
		}
		if len(rest) >= 2 && rest[0] == "--after" {
			op.after, op.has_after = rest[1], true
			rest = rest[2:]
		}
		if len(rest) >= 2 && rest[0] == "--limit" {
			value, value_ok := ins.parse_revision(rest[1])
			if !value_ok || value < 1 || value > ins.PAGE_LIMIT { return {}, "", false }
			op.limit, op.has_limit = int(value), true
			rest = rest[2:]
		}
		if len(rest) != 0 { return {}, "", false }
	case "update":
		op.verb = .Update
		if !instance_operands(rest, {"--identity", "--display-name", "--if-revision"}, {&op.identity, &op.display_name, &revision}) { return {}, "", false }
	case "remove":
		op.verb = .Remove
		if !instance_operands(rest, {"--identity", "--if-revision"}, {&op.identity, &revision}) { return {}, "", false }
	case "serve":
		cmd.serve = true
		if len(rest) > 3 && rest[len(rest) - 1] == "--historical" {
			cmd.historical = true
			rest = rest[:len(rest) - 1]
		}
		if (len(rest) != 3 && len(rest) != 5) || rest[0] != "--once" || rest[1] != "--allow" { return {}, "", false }
		switch rest[2] {
		case "read": cmd.mode = .Read
		case "write": cmd.mode = .Write
		case: return {}, "", false
		}
		if len(rest) == 5 {
			if cmd.mode != .Write || rest[3] != "--definition" || !ins.path_ok(rest[4]) { return {}, "", false }
			op.definition = rest[4]
		}
		return cmd, "", true
	case:
		return {}, "", false
	}
	if op.verb == .Create || op.verb == .Update || op.verb == .Remove {
		value, value_ok := ins.parse_revision(revision)
		if !value_ok { return {}, "", false }
		op.expected = value
	}
	if !ins.operation_ok(op^) { return {}, "", false }
	return cmd, "", true
}

// Every projected string is from a restricted public alphabet, so no value
// needs JSON escaping.
@(private = "file")
instance_json :: proc(b: ^strings.Builder, item: ^ins.Instance) {
	scope := "user" if item.scope == .User else "project"
	digits: [24]u8
	strings.write_string(b, `{"identity":"`)
	strings.write_string(b, ins.text_string(&item.identity))
	strings.write_string(b, `","profile":"`)
	strings.write_string(b, ins.text_string(&item.profile))
	strings.write_string(b, `","scope":"`)
	strings.write_string(b, scope)
	strings.write_string(b, `","workflowId":"`)
	strings.write_string(b, ins.text_string(&item.binding.workflow))
	strings.write_string(b, `","workflowScope":"`)
	strings.write_string(b, ins.workflow_scope_names[item.workflow_scope])
	strings.write_string(b, `","displayName":"`)
	strings.write_string(b, ins.text_string(&item.display_name))
	strings.write_string(b, `","workflowRevision":"`)
	instance_hex(b, item.binding.revision)
	strings.write_string(b, `","planInstance":"`)
	instance_hex(b, item.binding.instance)
	strings.write_string(b, `","revision":"`)
	strings.write_string(b, strconv.write_uint(digits[:], item.revision, 10))
	strings.write_byte(b, '"')
	// Names only, from a restricted alphabet. Values never leave the store here.
	if item.env.count > 0 {
		strings.write_string(b, `,"environmentVariables":[`)
		at, n := 0, 0
		for {
			entry, more := ins.env_next(&item.env, &at)
			if !more { break }
			if n > 0 { strings.write_byte(b, ',') }
			strings.write_byte(b, '"')
			strings.write_string(b, entry.name)
			strings.write_byte(b, '"')
			n += 1
		}
		strings.write_byte(b, ']')
	}
	strings.write_byte(b, '}')
}

instance_hex :: proc(b: ^strings.Builder, digest: [32]u8) {
	alphabet := "0123456789abcdef"
	for i in 0 ..< len(digest) {
		strings.write_byte(b, alphabet[digest[i] >> 4])
		strings.write_byte(b, alphabet[digest[i] & 15])
	}
}

@(private = "file")
instance_fail :: proc(r: ^ins.Result) -> int {
	digits: [24]u8
	_ = pdfcli.write_all(.Err, "noko: instance: ")
	_ = pdfcli.write_all(.Err, ins.error_names[r.error])
	if r.revision != 0 {
		_ = pdfcli.write_all(.Err, " revision=")
		_ = pdfcli.write_all(.Err, strconv.write_uint(digits[:], r.revision, 10))
	}
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

@(private = "file")
instance_run :: proc(cmd: Instance_Command) -> int {
	result := ins.execute(cmd.target, cmd.op)
	defer ins.result_release(&result)
	if result.error != .None { return instance_fail(&result) }
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	digits: [24]u8
	switch cmd.op.verb {
	case .Create, .Show, .Update:
		instance_json(&b, &result.items[0])
	case .List:
		strings.write_string(&b, `{"instances":[`)
		for &item, i in result.items {
			if i > 0 { strings.write_byte(&b, ',') }
			instance_json(&b, &item)
		}
		strings.write_string(&b, `],"hasMore":`)
		strings.write_string(&b, "true}" if result.has_more else "false}")
	case .Remove:
		strings.write_string(&b, `{"identity":"`)
		strings.write_string(&b, ins.text_string(&result.identity))
		strings.write_string(&b, `","removed":true,"revision":"`)
		strings.write_string(&b, strconv.write_uint(digits[:], result.revision, 10))
		strings.write_string(&b, `"}`)
	}
	strings.write_byte(&b, '\n')
	if !pdfcli.write_all(.Out, strings.to_string(b)) {
		_ = pdfcli.write_all(.Err, "noko: instance: IO\n")
		return 1
	}
	return 0
}

// Entry for argv after `instance`.
instance_main :: proc(tail: []string) -> int {
	flowrun.native_ignore_sigpipe()
	cmd, help, ok := instance_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, INSTANCE_USAGE)
		return 2
	}
	if help != "" { return 0 if pdfcli.write_all(.Out, help) else 1 }
	if cmd.serve { return instance_serve_main(cmd) }
	if cmd.execution.verb != .None { return instance_execution_main(cmd.target, cmd.execution) }
	return instance_run(cmd)
}
