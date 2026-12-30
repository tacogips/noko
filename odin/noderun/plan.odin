package noderun

// Input decoding, admission of the closed built-in subset and generation of
// the plan (noko-local-v1, or noko-plan-2 for the kinds in data.odin). User data
// is only ever JSON-encoded into the plan.

import ds "../datastep"
import fpl "../flowplan"
import "core:mem"
import "core:strings"

MAX_INPUT_BYTES :: 1 << 20
// Four inputs of MAX_INPUT_BYTES each bound the aggregate at 4 MiB.
MAX_SOURCE_BYTES :: 1 << 20
MAX_LITERAL_BYTES :: 4096

// Decoding order, independent of argv order.
Field :: enum u8 {Variables, Config, Env, Sandbox_Options}

field_option :: proc "contextless" (f: Field) -> Option {
	switch f {
	case .Variables: return .Variables
	case .Config: return .Config
	case .Env: return .Env
	case .Sandbox_Options: return .Sandbox_Options
	}
	return .Variables
}

// Owns the parsed documents. Release once with inputs_destroy.
Inputs :: struct {
	docs:        [Field]Doc,
	present:     bit_set[Field; u8],
	has_timeout: bool,
	timeout_ms:  u64,
}

Prepared :: struct {
	kind:   fpl.Node_Kind,
	source: []u8, // owned exact plan bytes
	steps:  u32,  // issue budget
	op:     Maybe(ds.Op), // set for a data operation
	a:      mem.Allocator,
}

inputs_destroy :: proc(in_: ^Inputs) {
	for f in Field {
		json_destroy(&in_.docs[f])
	}
	in_^ = {}
}

prepared_destroy :: proc(p: ^Prepared) {
	if p.source != nil {
		mem.zero_explicit(raw_data(p.source), len(p.source))
		delete(p.source, p.a)
	}
	p^ = {}
}

// The failure of a read or size fault of one field.
input_failure :: proc "contextless" (f: Field) -> Failure {
	return .Sandbox_Options if f == .Sandbox_Options else .Read_Input
}

@(private)
positive_u64 :: proc "contextless" (s: string) -> (u64, bool) {
	v: u64
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, v != 0
}

// Decode one input and apply its shape rule. `data` is only borrowed.
decode_field :: proc(in_: ^Inputs, f: Field, data: []u8, a: mem.Allocator) -> Failure {
	bad: Failure = .Sandbox_Options if f == .Sandbox_Options else .Invalid_Input
	if len(data) > MAX_INPUT_BYTES || f in in_.present {
		return bad
	}
	doc := &in_.docs[f]
	switch json_parse(doc, data, a) {
	case .None:
	case .Invalid, .Limit: return bad
	case .Out_Of_Memory: return .Out_Of_Memory
	}
	in_.present += {f}
	root := doc.nodes[0]
	switch f {
	case .Variables:
		if root.kind != .Object {
			return .Variables_Not_Object
		}
	case .Config:
		// The config shape belongs to admission.
	case .Env:
		if root.kind != .Object {
			return .Env_Shape
		}
		for c := root.child; c >= 0; c = doc.nodes[c].sibling {
			if doc.nodes[c].kind != .Text {
				return .Env_Shape
			}
		}
	case .Sandbox_Options:
		if root.kind != .Object {
			return .Sandbox_Options
		}
		for c := root.child; c >= 0; c = doc.nodes[c].sibling {
			n := doc.nodes[c]
			timeout, positive := positive_u64(n.text)
			if n.key != "timeoutMs" || n.kind != .Number || !positive {
				return .Sandbox_Options
			}
			in_.has_timeout = true
			in_.timeout_ms = timeout
		}
	}
	return .None
}

// Exact public spellings of flowplan.Node_Kind. The switch below is checked
// for exhaustiveness by the compiler.
kind_name :: proc "contextless" (k: fpl.Node_Kind) -> string {
	switch k {
	case .Literal: return "literal"
	case .Pass: return "pass"
	case .Fail: return "fail"
	case .Agent: return "agent"
	case .Command: return "command"
	case .Sleep: return "sleep"
	case .Data: return "data"
	case .Container: return "container"
	case .Records: return "records"
	case .Git: return "git"
	case .Plugin: return "plugin"
	case .Workflow: return "workflow"
	case .Native: return "native"
	case .Media: return "media"
	}
	return ""
}

// Only grant-free native operations are supported. A data operation is named by
// its operation id, not by the kind. Gather needs a fan-out, so it is refused.
builtin_of :: proc "contextless" (id: string) -> (fpl.Node_Kind, bool) {
	if op, found := ds.op_of(id); found {
		return .Data, op != .Gather
	}
	for k in fpl.Node_Kind {
		if k != .Agent && k != .Command && k != .Data && k != .Container && k != .Records && k != .Git && k != .Plugin && k != .Workflow && k != .Native && k != .Media && kind_name(k) == id {
			return k, true
		}
	}
	return .Agent, false
}

// The options that only an agent or a sandbox would use.
@(private)
host_options_unused :: proc(req: ^Request, in_: ^Inputs) -> bool {
	if !object_empty(in_, .Env) || .Mock_Scenario in req.present {
		return false
	}
	if .Sandbox in req.present && req.values[.Sandbox] != "auto" {
		return false
	}
	return !in_.has_timeout
}

@(private)
object_empty :: proc(in_: ^Inputs, f: Field) -> bool {
	if f not_in in_.present {
		return true
	}
	root := in_.docs[f].nodes[0]
	return root.kind == .Object && root.child < 0
}

// Admission after decoding. The plan is generated only for a supported
// request. No file, scenario or store is touched here.
prepare :: proc(req: ^Request, in_: ^Inputs, a: mem.Allocator) -> (p: Prepared, failure: Failure) {
	if .Plugins in req.present || .Authorize_Launch in req.present {
		return {}, .Unsupported
	}
	kind, known := builtin_of(req.id)
	if !known {
		return {}, .Unsupported
	}
	if kind == .Sleep || kind == .Data {
		return prepare_step(req, in_, kind, a)
	}
	literal := ""
	if kind == .Literal {
		if .Config not_in in_.present {
			return {}, .Invalid_Config
		}
		doc := &in_.docs[.Config]
		root := doc.nodes[0]
		if root.kind != .Object || root.child < 0 || doc.nodes[root.child].sibling >= 0 {
			return {}, .Invalid_Config
		}
		text := doc.nodes[root.child]
		if text.key != "text" || text.kind != .Text || len(text.text) > MAX_LITERAL_BYTES ||
		   len(strings.trim_space(text.text)) == 0 || strings.index_byte(text.text, 0) >= 0 {
			return {}, .Invalid_Config
		}
		literal = text.text
	} else if !object_empty(in_, .Config) {
		return {}, .Invalid_Config
	}
	if kind != .Pass && !object_empty(in_, .Variables) {
		return {}, .Unsupported
	}
	if !host_options_unused(req, in_) {
		return {}, .Unsupported
	}

	// The pass input is the canonical variables object.
	vars: [MAX_LITERAL_BYTES]u8
	defer mem.zero_explicit(raw_data(vars[:]), len(vars))
	if kind == .Pass {
		o := Out{buf = vars[:], ok = true}
		if .Variables in in_.present {
			put_value(&o, &in_.docs[.Variables], 0)
		} else {
			put_text(&o, "{}")
		}
		if !o.ok {
			return {}, .Unsupported
		}
		literal = string(vars[:o.n])
	}

	// Worst case JSON escaping is six bytes per byte, plus the fixed frame.
	buf, err := make([]u8, 6 * MAX_LITERAL_BYTES + 1024, a)
	if err != nil {
		return {}, .Out_Of_Memory
	}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
	}
	o := Out{buf = buf, ok = true}
	put_text(&o, `{"format":"noko-local-v1","id":"noko-node-`)
	put_text(&o, kind_name(kind))
	put_text(&o, `","entryStepId":"`)
	put_text(&o, "input" if kind == .Pass else "node")
	put_text(&o, `","nodes":[`)
	#partial switch kind {
	case .Literal:
		put_text(&o, `{"id":"node","kind":"literal","text":`)
		put_string(&o, literal)
		put_text(&o, `}],"steps":[{"id":"node","nodeId":"node"}],"transitions":[]}`)
	case .Pass:
		put_text(&o, `{"id":"input","kind":"literal","text":`)
		put_string(&o, literal)
		put_text(&o, `},{"id":"node","kind":"pass"}],"steps":[{"id":"input","nodeId":"input"},{"id":"node","nodeId":"node"}],`)
		put_text(&o, `"transitions":[{"fromStepId":"input","target":{"kind":"local","toStepId":"node"}}]}`)
	case .Fail:
		put_text(&o, `{"id":"node","kind":"fail"}],"steps":[{"id":"node","nodeId":"node"}],"transitions":[]}`)
	case:
		return {}, .Unsupported
	}
	if !o.ok || o.n > MAX_SOURCE_BYTES {
		return {}, .Unsupported
	}
	source, serr := make([]u8, o.n, a)
	if serr != nil {
		return {}, .Out_Of_Memory
	}
	copy(source, buf[:o.n])
	return {kind = kind, source = source, steps = 2 if kind == .Pass else 1, a = a}, .None
}
