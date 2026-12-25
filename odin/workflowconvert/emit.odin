package workflowconvert

// The noko-plan-1 tree, the production compiler as its check, and convert.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import cli "../workflowcli"
import fp "../flowplan"

@(private)
object_node :: proc(a: mem.Allocator, key: string, members: ..Node) -> Node {
	children := make([dynamic]Node, 0, len(members), a)
	for child in members {
		append(&children, child)
	}
	return {kind = .Object, key = key, children = children}
}

@(private)
array_node :: proc(a: mem.Allocator, key: string, items: []Node) -> Node {
	children := make([dynamic]Node, 0, len(items), a)
	for item in items {
		append(&children, item)
	}
	return {kind = .Array, key = key, children = children}
}

@(private)
field_node :: proc(key, value: string) -> Node {
	return {kind = .String, key = key, text = value}
}

// An id that no used node or step has.
@(private)
input_id :: proc(a: mem.Allocator, taken: map[string]bool) -> string {
	if "input" not_in taken {
		return "input"
	}
	if "workflow-input" not_in taken {
		return "workflow-input"
	}
	// At most len(taken) candidates can be taken.
	for n := 2; n <= len(taken) + 2; n += 1 {
		id := fmt.aprintf("workflow-input-%d", n, allocator = a)
		if id not_in taken {
			return id
		}
	}
	return "workflow-input"
}

@(private)
stated_access :: proc(entry, payload: Node) -> string {
	if value := string_of(payload, "agentSandbox"); value != "" {
		return value
	}
	return string_of(entry, "agentSandbox")
}

// The document of a workflow without refusals: its reachable steps are a chain.
@(private)
emit_document :: proc(j: Judge, w: Workflow, g: ^Graph, texts: []Composed, id: string) -> (bytes: []u8, ok: bool) {
	a := j.s.a
	chain := make([dynamic]int, 0, len(g.steps), a)
	for at := g.entry; at >= 0 && len(chain) < len(g.steps); {
		if _, err := append(&chain, at); err != nil {
			return
		}
		out := g.steps[at].out[:]
		at = g.edges[out[0]].next if len(out) == 1 else -1
	}
	if len(chain) != g.reachable {
		return
	}
	taken := make(map[string]bool, 8, a)
	for at in chain {
		taken[g.steps[at].id] = true
		taken[g.steps[at].node] = true
	}
	start := input_id(a, taken)

	nodes := make([dynamic]Node, 0, len(chain) + 1, a)
	steps := make([dynamic]Node, 0, len(chain) + 1, a)
	transitions := make([dynamic]Node, 0, len(chain), a)
	append(&nodes, object_node(a, "",
		field_node("id", start), field_node("kind", "literal"),
		object_node(a, "text", field_node("param", "workflowInput"))))
	append(&steps, object_node(a, "", field_node("id", start), field_node("nodeId", start)))
	emitted := make(map[string]bool, 8, a)
	previous := start
	for at in chain {
		step := g.steps[at]
		found, known := g.node_of[step.node]
		if !known {
			return
		}
		node := g.nodes[found]
		if node.id not_in emitted {
			emitted[node.id] = true
			payload: Node
			if node.payload >= 0 {
				payload = w.payloads[node.payload].tree
			}
			agent := object_node(a, "", field_node("id", node.id), field_node("kind", "agent"))
			if access := stated_access(node.entry, payload); access != "" {
				append(&agent.children, field_node("agentSandbox", access))
			}
			append(&nodes, agent)
		}
		kind := "constant" if texts[at].constant else "prefix"
		value := texts[at].text
		if !texts[at].constant {
			value = join(a, value, INPUT_SUFFIX)
		}
		append(&steps, object_node(a, "",
			field_node("id", step.id), field_node("nodeId", node.id),
			object_node(a, "input", field_node("kind", kind), field_node("value", value))))
		append(&transitions, object_node(a, "",
			field_node("fromStepId", previous),
			object_node(a, "target", field_node("kind", "local"), field_node("toStepId", step.id))))
		previous = step.id
	}
	document := object_node(a, "",
		field_node("format", "noko-plan-1"),
		field_node("id", id),
		field_node("entryStepId", start),
		array_node(a, "parameters", {object_node(a, "",
			field_node("name", "workflowInput"), field_node("type", "text"), field_node("default", "{}"))}),
		array_node(a, "nodes", nodes[:]),
		array_node(a, "steps", steps[:]),
		array_node(a, "transitions", transitions[:]))
	out := strings.builder_make(a)
	cli.write_value(&out, document, true, 0)
	strings.write_byte(&out, '\n')
	// lifetime: the builder's buffer belongs to the arena.
	return out.buf[:], true
}

// The production compiler is the independent check on the result.
@(private)
compile_document :: proc(j: Judge, bytes: []u8, scratch: mem.Allocator) -> bool {
	plan, diagnostic := fp.compile(bytes, nil, scratch)
	if diagnostic.code == .None {
		fp.release(&plan)
		return true
	}
	if diagnostic.code == .Out_Of_Memory {
		j.s.watched.failed = true
		return false
	}
	refuse(j, .Plan_Refused, "document", "", fmt.aprintf("%v", diagnostic.code, allocator = j.s.a))
	return false
}

// Every reachable step with a usable node gets its prompt, so one run lists
// every reason.
@(private)
compose_all :: proc(j: Judge, w: Workflow, g: ^Graph) -> []Composed {
	// The same backing array as w, addressable for the variable index of each.
	payloads := w.payloads
	texts, err := make([]Composed, len(g.steps), j.s.a)
	if err != nil {
		return nil
	}
	for step, i in g.steps {
		if !step.reachable {
			continue
		}
		at, known := g.node_of[step.node]
		if !known {
			continue
		}
		node := g.nodes[at]
		payload: Node
		variables: ^Variables
		if node.payload >= 0 {
			loaded := &payloads[node.payload]
			if loaded.code != .None {
				continue
			}
			payload, variables = loaded.tree, &loaded.variables
		} else if present(node.entry, "nodeFile") != nil {
			continue
		}
		texts[i], _ = compose(j, w.root, step, node.entry, payload, node.id, variables)
	}
	return texts
}

// Resolves and judges one workflow. Everything returned lives in s.a or in the
// loaded sources.
@(private)
judge_one :: proc(s: ^State, index: int, repeated: bool) -> (result: Result) {
	report := report_make(s.a)
	j := Judge{s, &report}
	loaded := s.loaded[index]
	result.source, result.id = index, loaded.id
	document: []u8
	if loaded.usable {
		if repeated {
			refuse(j, .Duplicate_Id, "workflow", "id")
		}
		s.replaced, s.scan_refused = 0, false
		stack: Stack
		workflow, problem := resolve(s, index, &stack)
		if problem.code != .None {
			refuse(j, problem.code, problem.where_, problem.field, problem.detail)
		} else if !s.watched.failed {
			g, judged := judge_workflow(j, workflow)
			texts: []Composed
			if judged && !s.watched.failed {
				texts = compose_all(j, workflow, &g)
			}
			if judged && len(report.refusals) == 0 && !s.watched.failed {
				bytes, emitted := emit_document(j, workflow, &g, texts, loaded.id)
				if !emitted {
					refuse(j, .Plan_Refused, "document", "", "no chain")
				} else if len(bytes) > MAX_FILE_BYTES {
					refuse(j, .Too_Large, "document", "")
				} else if compile_document(j, bytes, s.backing) {
					document = bytes
				}
			}
		}
	} else {
		for finding in loaded.findings {
			report_add(&report, finding.code, finding.where_, finding.field, finding.detail)
		}
	}
	if len(report.refusals) == 0 && document != nil {
		result.bytes = document
		report_add(&report, .Result_Limit, "workflow", "")
	}
	result.notes, result.refusals = report.notes, report.refusals
	return
}

// Copies findings out of the memory of one workflow. Equal texts are copied
// once. spare slots stay free: a publication that fails adds one refusal.
@(private)
keep_findings :: proc(kept: ^map[string]string, findings: []Finding, spare: int, a: mem.Allocator) -> [dynamic]Finding {
	keep :: proc(kept: ^map[string]string, text: string, a: mem.Allocator) -> string {
		if text == "" {
			return ""
		}
		if found, known := kept[text]; known {
			return found
		}
		copy_of := strings.clone(text, a)
		kept[text] = copy_of
		return copy_of
	}
	out := make([dynamic]Finding, 0, len(findings) + spare, a)
	for f in findings {
		append(&out, Finding{f.code, keep(kept, f.where_, a), keep(kept, f.field, a), keep(kept, f.detail, a)})
	}
	return out
}

// The work of one workflow runs on its own memory, which is returned before the
// next one, so a base is held once however many children it has.
@(private)
convert_one :: proc(s: ^State, index: int, repeated: bool) -> (result: Result) {
	// lifetime: work and watch live in this frame; only copies in the arena leave it.
	work := scratch_make(s.backing)
	defer scratch_release(&work)
	watch := Watched{backing = {scratch_proc, &work}}
	arena, arena_watch := s.a, s.watched
	temporary := mem.Allocator{watched_proc, &watch}
	s.a, s.watched = temporary, &watch
	context.allocator = temporary
	judged := judge_one(s, index, repeated)
	s.a, s.watched = arena, arena_watch
	if !watch.failed {
		// Allocated by the first text that is kept.
		kept: map[string]string
		kept.allocator = temporary
		result.source, result.id = judged.source, judged.id
		result.notes = keep_findings(&kept, judged.notes[:], 0, arena)
		// Only a result with bytes can fail to be published.
		result.refusals = keep_findings(&kept, judged.refusals[:], 1 if judged.bytes != nil else 0, arena)
		if judged.bytes != nil {
			owned, err := make([]u8, len(judged.bytes), arena)
			if err == nil {
				copy(owned, judged.bytes)
				result.bytes = owned
			}
		}
	}
	if watch.failed {
		arena_watch.failed = true
	}
	return
}

// lifetime: everything reachable from results belongs to a, which must be an
// arena that outlives them. sources and files are borrowed for the call.
// scratch holds the work of one workflow at a time and is empty again on return.
convert :: proc(sources: []Source, files: Files, a, scratch: mem.Allocator) -> (results: []Result, ok: bool) {
	return convert_measured(sources, files, a, scratch, nil)
}

@(private)
convert_measured :: proc(sources: []Source, files: Files, a, scratch: mem.Allocator, stats: ^Stats) -> (results: []Result, ok: bool) {
	if len(sources) > MAX_SOURCES || files.read == nil || scratch.procedure == nil {
		return nil, false
	}
	// lifetime: the wrapper belongs to the arena a, like everything that uses it.
	watched, allocation := new(Watched, a)
	if allocation != nil {
		return nil, false
	}
	watched.backing = a
	wrapped := mem.Allocator{watched_proc, watched}
	context.allocator = wrapped

	state := State{sources = sources, files = files, a = wrapped, watched = watched, backing = scratch}
	list := make([dynamic]Result, wrapped)
	loaded, err := make([]Loaded, len(sources), wrapped)
	if err == nil {
		state.loaded = loaded
		for i in 0 ..< len(sources) {
			state.loaded[i] = load_source(&state, i)
			if watched.failed {
				break
			}
		}
	}
	if !watched.failed {
		ids := make(map[string]int, 16, wrapped)
		for source, i in sources {
			if !source.only_base && state.loaded[i].usable {
				ids[state.loaded[i].id] += 1
			}
		}
		for source, i in sources {
			if source.only_base {
				continue
			}
			repeated := state.loaded[i].usable && ids[state.loaded[i].id] > 1
			append(&list, convert_one(&state, i, repeated))
			if watched.failed {
				break
			}
		}
	}
	if stats != nil {
		stats^ = state.stats
	}
	// The one place that reports a failed allocation.
	if watched.failed do return nil, false
	for &result in list {
		(^runtime.Raw_Dynamic_Array)(&result.notes).allocator = a
		(^runtime.Raw_Dynamic_Array)(&result.refusals).allocator = a
	}
	// lifetime: the list and everything in it belong to the arena a.
	// safety: the arena is destroyed as a whole and nothing deletes this slice.
	return list[:], true // safety: arena-owned, never passed to delete
}
