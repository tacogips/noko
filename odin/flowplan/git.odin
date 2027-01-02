package flowplan

// The git node of noko-plan-2 (docs/migration/noko-git-steps.md section 4): its
// closed schema, lowering, graph rules and read accessor. The operations are in
// package gitstep.

import ds "../datastep"
import "core:strings"

Git_Op :: enum u8 {Commit, Push}

Git_View :: struct {
	op:       Git_Op,
	input_as: ds.Input_As,
	config:   string, // borrows the plan's source until release
}

@(private)
GIT_MAX_CONFIG :: 65536

@(private)
Git_Record :: struct {
	op, input_as, start, end: u32, // start and end: source offsets of the config object
}

@(private)
git_op_of :: proc(id: string) -> (Git_Op, bool) {
	switch id {
	case "noko/git-commit": return .Commit, true
	case "noko/git-push":   return .Push, true
	}
	return .Commit, false
}

// The consent of the plan itself: only the literal true.
@(private)
git_consent :: proc(s: ^Schema, i: u32) -> bool {
	#partial switch s.tape[i].kind {
	case .True:  return true
	case .False: return reject(s, i, .Invalid_Value)
	}
	return reject(s, i, .Wrong_Type)
}

@(private)
git_template :: proc(s: ^Schema, i: u32) -> bool {
	return s.tape[i].kind == .Text || reject(s, i, .Wrong_Type)
}

@(private)
git_files :: proc(s: ^Schema, i: u32) -> bool {
	if s.tape[i].kind == .Text {return true}
	if s.tape[i].kind != .Array {return reject(s, i, .Wrong_Type)}
	for j := i+1; j < s.tape[i].next; j = s.tape[j].next {
		if s.tape[j].kind != .Text {return reject(s, j, .Wrong_Type)}
	}
	return true
}

@(private)
schema_git :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	if !fields(s, i, {"op", "config", "inputAs"}, 2, &f) {return false}
	op, config, input_as := f.values[0], f.values[1], f.values[2]
	if s.tape[op].kind != .Text {return reject(s, op, .Wrong_Type)}
	id, known := git_op_of(decoded(s, op))
	if !known {return reject(s, op, .Unsupported)}
	t := s.tape[config]
	if t.kind != .Object {return reject(s, config, .Wrong_Type)}
	if t.end-t.start > GIT_MAX_CONFIG {return reject(s, config, .Invalid_Value)}
	c: Fields
	switch id {
	case .Commit:
		if !fields(s, config, {"allowCommit", "commitMessageTemplate", "committedFilesTemplate"}, 3, &c) {return false}
		if !git_consent(s, c.values[0]) || !git_template(s, c.values[1]) || !git_files(s, c.values[2]) {return false}
	case .Push:
		if !fields(s, config, {"allowPush", "expectedCommitHashTemplate"}, 2, &c) {return false}
		if !git_consent(s, c.values[0]) || !git_template(s, c.values[1]) {return false}
	}
	return input_as == 0 || choice(s, input_as, {"json", "text"})
}

// Checks the template syntax of the final merged node. The diagnostic names the
// config value itself, never a key inside it, which may be user text.
@(private)
lower_git :: proc(p: ^Preparation, b: ^Backing, node: int, obj: u32) -> Diagnostic {
	s := &p.schema
	member := lookup_member(s, obj, "git")
	config := lookup_member(s, member, "config")
	t := s.tape[config]
	op, _ := git_op_of(decoded(s, lookup_member(s, member, "op")))
	input_as := ds.Input_As.Json
	if stated := lookup_member(s, member, "inputAs"); stated != 0 && decoded(s, stated) == "text" {input_as = .Text}
	wrapped, err := strings.concatenate({`{"payload":`, string(s.source[t.start:t.end]), `}`}, p.allocator)
	if err != nil {return {code = .Out_Of_Memory, phase = .Resolution}}
	defer delete(wrapped, p.allocator)
	#partial switch ds.check_config(.Compose, wrapped, p.allocator) {
	case .None:
	case .Out_Of_Memory: return {code = .Out_Of_Memory, phase = .Resolution}
	case: return {code = .Invalid_Value, phase = .Resolution, at = locate(s, t.start)}
	}
	b.gits[node] = {u32(op), u32(input_as), t.start, t.end}
	return {}
}

// G1: a git step is never a fan-out worker. G2: a push step is not the entry and
// every edge into it is a plain or branch edge from a commit step.
@(private)
check_git :: proc(p: ^Preparation, b: ^Backing) -> Diagnostic {
	g := &b.graph
	for st, i in g.steps[:g.n_steps] {
		if g.nodes[st.node].kind != .Git {continue}
		good := st.role != .Worker
		if good && b.gits[st.node].op == u32(Git_Op.Push) {
			good = Step_Index(i) != g.entry
			for e in g.edges[:g.n_edges] {
				source := g.steps[e.source]
				joins := source.route == .Fanout && e.join == Step_Index(i)
				if e.destination != Step_Index(i) && !joins {continue}
				commit := g.nodes[source.node].kind == .Git && b.gits[source.node].op == u32(Git_Op.Commit)
				if joins || !commit || source.route != .Local && source.route != .Branch {good = false}
			}
		}
		if !good {return {code = .Role_Conflict, phase = .Graph, at = b.steps[i].at}}
	}
	return {}
}

git :: proc(p: ^Plan, i: Node_Index) -> (Git_View, bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_nodes || b.graph.nodes[i].kind != .Git {return {}, false}
	r := b.gits[i]
	return {Git_Op(r.op), ds.Input_As(r.input_as), string(b.source[r.start:r.end])}, true
}
