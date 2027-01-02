package loopops

// Loop readiness of one authored workflow, matching the historical
// crates/core/noko-pkg/src/loop_readiness.rs order, paths and messages.

import "core:mem"
import "core:strings"
import lv "../loopviews"

CODE_READINESS :: "LOOP_READINESS"
CODE_PORTABILITY :: "LOOP_NOTIFICATION_PORTABILITY"
CHANNEL_PATH :: "workflow.loop.notifications.channels["
PORTABILITY_MESSAGE :: "command notification channels are not portable in packaged workflows; prefer webhook channels"

// Declaration order is the report order.
Check :: enum u8 {
	Evidence_Required,
	Artifact_Root_Policy,
	Gates,
	Plan_Required,
	Plan_Pattern,
	Mutation,
	Write_Roots,
	Scratch_Root,
	Commit,
	Push,
	Process,
	Nested_Riela,
	Nested_Codex,
	Allowed_Backends,
}

@(private)
Check_Text :: struct {
	path, message: string,
}

@(private, rodata)
check_texts := [Check]Check_Text{
	.Evidence_Required = {"workflow.loop.evidence.required", "required loop packages must require evidence"},
	.Artifact_Root_Policy = {"workflow.loop.evidence.artifactRootPolicy", "required loop packages must use runtime-owned evidence"},
	.Gates = {"workflow.loop.gates", "required loop packages must declare at least one review gate"},
	.Plan_Required = {"workflow.loop.implementationPlan.required", "required loop packages must require an implementation plan"},
	.Plan_Pattern = {"workflow.loop.implementationPlan.pathPattern", "required loop packages must declare an implementation plan path pattern"},
	.Mutation = {"workflow.loop.policies.mutation", "required loop packages must declare mutation policy"},
	.Write_Roots = {"workflow.loop.policies.mutation.allowedWriteRoots", "required loop packages must declare allowed write roots"},
	.Scratch_Root = {"workflow.loop.policies.mutation.scratchRoot", "required loop packages must declare a scratch root"},
	.Commit = {"workflow.loop.policies.mutation.commit", "required loop packages must declare commit policy"},
	.Push = {"workflow.loop.policies.mutation.push", "required loop packages must declare push policy"},
	.Process = {"workflow.loop.policies.process", "required loop packages must declare process policy"},
	.Nested_Riela = {"workflow.loop.policies.process.nestedRiela", "required loop packages must declare nested Riela policy"},
	.Nested_Codex = {"workflow.loop.policies.process.nestedCodex", "required loop packages must declare nested Codex policy"},
	.Allowed_Backends = {"workflow.loop.policies.process.allowedBackends", "required loop packages must declare allowed backends"},
}

// The readiness facts of one decoded workflow. commands holds the authored
// indices of command notification channels.
Loop_Metadata :: struct {
	present:                                        bool,
	evidence_required, runtime_owned, has_gates:    bool,
	plan_required, plan_pattern:                    bool,
	has_mutation, write_roots, scratch:             bool,
	commit, push:                                   bool,
	has_process, nested_riela, nested_codex:        bool,
	backends:                                       bool,
	commands:                                       []int,
}

Readiness_Outcome :: enum u8 {Evaluated, No_Loop_Metadata}

Readiness :: struct {
	outcome:  Readiness_Outcome,
	ready:    bool,
	issues:   [len(Check)]Check,
	n:        int,
	warnings: []int,
}

@(private)
note :: proc(r: ^Readiness, passed: bool, check: Check) {
	if passed { return }
	r.issues[r.n] = check
	r.n += 1
}

// Optional loops are evaluated too. Warnings never change the verdict.
evaluate_readiness :: proc(meta: Loop_Metadata) -> (report: Readiness) {
	if !meta.present { return {outcome = .No_Loop_Metadata} } // absent-loop
	note(&report, meta.evidence_required, .Evidence_Required)
	note(&report, meta.runtime_owned, .Artifact_Root_Policy)
	note(&report, meta.has_gates, .Gates)
	note(&report, meta.plan_required, .Plan_Required)
	note(&report, meta.plan_pattern, .Plan_Pattern)
	if !meta.has_mutation {
		note(&report, false, .Mutation)
	} else {
		note(&report, meta.write_roots, .Write_Roots)
		note(&report, meta.scratch, .Scratch_Root)
		note(&report, meta.commit, .Commit)
		note(&report, meta.push, .Push)
	}
	if !meta.has_process {
		note(&report, false, .Process)
	} else {
		note(&report, meta.nested_riela, .Nested_Riela)
		note(&report, meta.nested_codex, .Nested_Codex)
		note(&report, meta.backends, .Allowed_Backends)
	}
	report.warnings = meta.commands
	report.ready = report.n == 0 // ready
	return
}

readiness_exit :: proc(report: Readiness) -> int {
	return EXIT_OK if report.outcome == .Evaluated && report.ready else EXIT_REFUSED
}

// The optional member of the wanted kind. A present member of another kind
// latches err.
@(private)
field :: proc(object: Json, name: string, kind: Json_Kind, err: ^Decode_Error) -> (Json, bool) {
	value, present := member(object, name)
	if !present { return {}, false }
	if value.kind != kind {
		err^ = .Invalid_Type
		return {}, false
	}
	return value, true
}

@(private)
flag_true :: proc(object: Json, name: string, err: ^Decode_Error) -> bool {
	value, present := field(object, name, .Bool, err)
	return present && value.boolean
}

@(private)
nonempty_text :: proc(object: Json, name: string, err: ^Decode_Error) -> bool {
	value, present := field(object, name, .String, err)
	return present && value.text != ""
}

@(private)
nonempty_strings :: proc(object: Json, name: string, err: ^Decode_Error) -> bool {
	value, present := field(object, name, .Array, err)
	if !present { return false }
	for item in value.items {
		if item.kind != .String { err^ = .Invalid_Type }
	}
	return len(value.items) > 0
}

@(private)
decode_policies :: proc(policies: Json, meta: ^Loop_Metadata, err: ^Decode_Error) {
	if mutation, found := field(policies, "mutation", .Object, err); found {
		meta.has_mutation = true
		meta.write_roots = nonempty_strings(mutation, "allowedWriteRoots", err)
		meta.scratch = nonempty_text(mutation, "scratchRoot", err)
		meta.commit = nonempty_text(mutation, "commit", err)
		meta.push = nonempty_text(mutation, "push", err)
	}
	if process, found := field(policies, "process", .Object, err); found {
		meta.has_process = true
		riela, noko := false, false
		for key in process.keys {
			if key == "nestedRiela" { riela = true }
			if key == "nestedNoko" { noko = true }
		}
		if riela && noko { err^ = .Invalid_Type }
		meta.nested_riela = nonempty_text(process, "nestedNoko" if noko else "nestedRiela", err)
		meta.nested_codex = nonempty_text(process, "nestedCodex", err)
		meta.backends = nonempty_strings(process, "allowedBackends", err)
	}
}

@(private)
decode_channels :: proc(notifications: Json, meta: ^Loop_Metadata, allocator: mem.Allocator, err: ^Decode_Error) {
	channels, found := field(notifications, "channels", .Array, err)
	if !found { return }
	commands, alloc_error := make([]int, len(channels.items), allocator)
	if alloc_error != nil {
		err^ = .Out_Of_Memory
		return
	}
	n := 0
	for channel, i in channels.items {
		if channel.kind != .Object {
			err^ = .Invalid_Type
			return
		}
		kind, typed := field(channel, "type", .String, err)
		if typed && kind.text == "command" {
			commands[n] = i
			n += 1
		}
	}
	meta.commands = commands[:n]
}

// An absent or null loop member is valid input with present == false.
decode_loop :: proc(data: []u8, allocator: mem.Allocator) -> (meta: Loop_Metadata, err: Decode_Error) {
	root := parse_json(data, allocator) or_return
	if root.kind != .Object { return {}, .Invalid_Type }
	loop, found := field(root, "loop", .Object, &err)
	if !found { return {}, err }
	meta.present = true
	_, _ = field(loop, "required", .Bool, &err)
	if evidence, ok := field(loop, "evidence", .Object, &err); ok {
		meta.evidence_required = flag_true(evidence, "required", &err)
		policy, typed := field(evidence, "artifactRootPolicy", .String, &err)
		meta.runtime_owned = typed && policy.text == "runtime-owned"
	}
	if gates, ok := field(loop, "gates", .Array, &err); ok { meta.has_gates = len(gates.items) > 0 }
	if plan, ok := field(loop, "implementationPlan", .Object, &err); ok {
		meta.plan_required = flag_true(plan, "required", &err)
		meta.plan_pattern = nonempty_text(plan, "pathPattern", &err)
	}
	if policies, ok := field(loop, "policies", .Object, &err); ok { decode_policies(policies, &meta, &err) }
	if notifications, ok := field(loop, "notifications", .Object, &err); ok {
		decode_channels(notifications, &meta, allocator, &err)
	}
	if err != .None { return {}, err }
	return meta, .None
}

@(private)
write_issue :: proc(out: ^strings.Builder, code, message, path: string) {
	strings.write_string(out, "{\"code\":\"")
	strings.write_string(out, code)
	strings.write_string(out, "\",\"message\":\"")
	strings.write_string(out, message)
	strings.write_string(out, "\",\"path\":\"")
	strings.write_string(out, path)
}

// Compact sorted-key JSON with one trailing newline. Every text is fixed.
render_readiness :: proc(out: ^strings.Builder, report: Readiness) {
	strings.write_string(out, "{\"issues\":[")
	issues := report.issues
	for check, i in issues[:report.n] {
		if i > 0 { strings.write_byte(out, ',') }
		text := check_texts[check]
		write_issue(out, CODE_READINESS, text.message, text.path)
		strings.write_string(out, "\"}")
	}
	strings.write_string(out, "],\"ready\":")
	strings.write_string(out, "true" if report.ready else "false")
	strings.write_string(out, ",\"warnings\":[")
	for index, i in report.warnings {
		if i > 0 { strings.write_byte(out, ',') }
		write_issue(out, CODE_PORTABILITY, PORTABILITY_MESSAGE, CHANNEL_PATH)
		strings.write_int(out, index)
		strings.write_string(out, "]\"}")
	}
	strings.write_string(out, "]}\n")
}

// ---- Baseline selection and diff rendering ------------------------------------

Baseline_Reason :: enum u8 {None, Missing_Baseline}

// An explicit ID wins. The stored row is used only without one.
select_baseline :: proc(has_explicit: bool, explicit: u64, has_stored: bool, stored: u64) -> (u64, Baseline_Reason) {
	if has_explicit { return explicit, .None }
	if has_stored { return stored, .None }
	return 0, .Missing_Baseline // missing-baseline
}

// The changes in traversal order. before and after are canonical JSON already.
render_changes :: proc(out: ^strings.Builder, changes: []lv.Change, allocator: mem.Allocator) -> bool {
	strings.write_byte(out, '[')
	for change, i in changes {
		if i > 0 { strings.write_byte(out, ',') }
		path, err := lv.canonical(lv.Node{kind = .String, text = change.path}, allocator)
		if err != .None { return false }
		strings.write_string(out, "{\"after\":")
		strings.write_string(out, change.after if change.has_after else "null")
		strings.write_string(out, ",\"before\":")
		strings.write_string(out, change.before if change.has_before else "null")
		strings.write_string(out, ",\"path\":")
		strings.write_string(out, path)
		strings.write_byte(out, '}')
	}
	strings.write_string(out, "]\n")
	return true
}
