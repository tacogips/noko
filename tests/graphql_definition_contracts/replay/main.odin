// Replays Quint ITF traces through the public GraphQL contract over the memory
// host, whose cursor moves are the production definitionedit and
// definitionretention decisions. An external consumer of public names only.
package main

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import dg "../../../odin/definitiongraphql"
import memory "../../../odin/definitiongraphql/memoryhost"

Bench :: struct {
	arena: virtual.Arena,
	host:  memory.Host,
	api:   dg.Api,
}

number :: proc(v: json.Value) -> i64 {
	#partial switch x in v {
	case json.Integer: return i64(x)
	case json.Float: return i64(x)
	case json.Object:
		digits := x["#bigint"].(json.String) or_else ""
		n: i64
		for c in digits {
			if c < '0' || c > '9' {os.exit(2)}
			n = n * 10 + i64(c - '0')
		}
		return n
	}
	os.exit(2)
}

object :: proc(v: json.Value) -> json.Object {
	o, ok := v.(json.Object)
	if !ok {os.exit(2)}
	return o
}

text :: proc(v: json.Value) -> string {
	s, ok := v.(json.String)
	if !ok {os.exit(2)}
	return s
}

flag :: proc(v: json.Value) -> bool {
	b, ok := v.(json.Boolean)
	if !ok {os.exit(2)}
	return b
}

array :: proc(v: json.Value) -> json.Array {
	a, ok := v.(json.Array)
	if !ok {os.exit(2)}
	return a
}

pairs :: proc(v: json.Value) -> json.Array {
	return array(object(v)["#map"])
}

workflow :: proc(wf: string) -> string {
	return memory.SAFE if wf == "a" else memory.OTHER
}

fail :: proc(path: string, step: int, field: string) -> ! {
	fmt.printfln("STATE_MISMATCH trace=%s step=%d field=%s", path, step, field)
	os.exit(1)
}

// A new Api over the same host is a host process restart.
connect :: proc(bench: ^Bench, author, source: bool) {
	grants := dg.Grants{.Read}
	if author {grants += {.Author}}
	if source {grants += {.Source}}
	dg.init(&bench.api, {id = "replay", grants = grants}, memory.hooks(&bench.host))
}

// Decimal value of one member in a successful response.
member :: proc(body, name: string) -> i64 {
	at := strings.index(body, name)
	if at < 0 {os.exit(2)}
	n: i64
	for c in body[at + len(name):] {
		if c == '"' && n == 0 {continue}
		if c < '0' || c > '9' {break}
		n = n * 10 + i64(c - '0')
	}
	return n
}

edit :: proc(bench: ^Bench, event: json.Object) -> (status: string, version, revision: i64) {
	a := bench.host.allocator
	kind := text(event["kind"])
	wf := workflow(text(event["wf"]))
	request := number(event["request"])
	fences := fmt.aprintf(
		"workflowName: \"%s\", expectedVersionId: \"%d\", expectedRevision: %d, requestId: \"r%d\"",
		wf, number(event["version"]), number(event["revision"]), request, allocator = a,
	)
	pieces: []string
	switch kind {
	case "Prompt":
		extra := fmt.aprintf(", nodeId: \"n\", field: \"prompt\", text: \"t%d\"", request, allocator = a)
		pieces = {"mutation { updateWorkflowDefinitionPrompt(input: {", fences, extra, "}) { version { versionId revision } } }"}
	case "Undo": pieces = {"mutation { undoWorkflowDefinition(input: {", fences, "}) { version { versionId revision } } }"}
	case "Redo": pieces = {"mutation { redoWorkflowDefinition(input: {", fences, "}) { version { versionId revision } } }"}
	case "Import": pieces = {"mutation { importWorkflowDefinition(input: {", fences, ", force: true, reason: \"replay\"}) { version { versionId revision } } }"}
	case: os.exit(2)
	}
	query := strings.concatenate(pieces, a)
	quoted := dg.json_write({kind = .String, text = query}, a)
	body := strings.concatenate({`{"query":`, quoted, `}`}, a)
	before := bench.host.publications
	response, err := dg.execute(&bench.api, dg.principal(&bench.api), transmute([]u8)body, a)
	if err != .None {os.exit(2)}
	answer := string(response.body)
	if response.outcome == .Data {
		status = "Replayed" if bench.host.publications == before else "Applied"
		return status, member(answer, `"versionId":`), member(answer, `"revision":`)
	}
	switch {
	case strings.contains(answer, "scope_insufficient"): status = "Denied"
	case strings.contains(answer, "revision_out_of_range"): status = "Full"
	case strings.contains(answer, "definition_conflict_or_invalid"): status = "Refused"
	case: status = "Unexpected"
	}
	return status, 0, 0
}

compare :: proc(bench: ^Bench, observed: json.Object, path: string, step: int) {
	for pair in pairs(observed["flows"]) {
		p := array(pair)
		want := object(p[1])
		have := memory.find(&bench.host, workflow(text(p[0])))
		branch := array(want["branch"])
		if i64(have.index) != number(want["index"]) {fail(path, step, "cursor")}
		if len(have.branch) != len(branch) {fail(path, step, "branch")}
		for item, i in branch {
			if have.branch[i] != number(item) {fail(path, step, "branch")}
		}
		if have.revision != number(want["revision"]) {fail(path, step, "revision")}
	}
	if i64(bench.host.publications) != number(observed["published"]) {fail(path, step, "effect")}
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file_from_path(path, context.allocator)
	if read_err != nil {os.exit(2)}
	document, err := json.parse(data, parse_integers = true)
	if err != .None {os.exit(2)}
	states := array(object(document)["states"])
	if len(states) == 0 {os.exit(2)}
	bench := new(Bench)
	if virtual.arena_init_growing(&bench.arena) != nil {os.exit(2)}
	defer {virtual.arena_destroy(&bench.arena); free(bench)}
	for item, step in states {
		observed := object(item)
		event := object(observed["observed"])
		op := text(event["op"])
		if step == 0 {
			if op != "init" {os.exit(2)}
			start: i64 = 1
			for pair in pairs(observed["flows"]) {
				p := array(pair)
				if text(p[0]) == "a" {start = number(object(p[1])["revision"])}
			}
			memory.init(&bench.host, virtual.arena_allocator(&bench.arena), start)
			for name in ([2]string{memory.SAFE, memory.OTHER}) {
				memory.set_source(&bench.host, name, `{"name":"source","prompt":"from-source"}`)
			}
			connect(bench, true, true)
		} else {
			status, version, revision := "Applied", i64(0), i64(0)
			switch op {
			case "edit": status, version, revision = edit(bench, event)
			case "prune":
				flow := memory.find(&bench.host, workflow(text(event["wf"])))
				pruned := memory.prune(&bench.host, flow.name, flow.branch[flow.index], flow.revision, 1)
				status = "Applied" if pruned == .Applied else "Refused"
			case "grants": connect(bench, flag(event["author"]), flag(event["source"]))
			case "restart": connect(bench, .Author in bench.api.principal.grants, .Source in bench.api.principal.grants)
			case: os.exit(2)
			}
			if status != text(event["status"]) {fail(path, step, "status")}
			if version != number(event["outVersion"]) {fail(path, step, "version")}
			if revision != number(event["outRevision"]) {fail(path, step, "revision")}
		}
		compare(bench, observed, path, step)
	}
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	// Traces are few and small, the process owns them until exit.
	for path in os.args[1:] {replay(path)}
	fmt.printfln("replayed %d traces", len(os.args) - 1)
}
