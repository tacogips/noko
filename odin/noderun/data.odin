package noderun

// `node run` for the sleep and data kinds. Both need a durable run, so the
// generated plan is noko-plan-2: a literal holding the variables, then the step.

import ds "../datastep"
import fpl "../flowplan"
import "core:mem"

@(private)
sleep_config_ok :: proc(doc: ^Doc) -> bool {
	root := doc.nodes[0]
	if root.child < 0 {return false}
	member := doc.nodes[root.child]
	if member.sibling >= 0 || member.key != "durationMs" || member.kind != .Number {return false}
	v: u64
	for i in 0 ..< len(member.text) {
		c := member.text[i]
		if c < '0' || c > '9' {return false}
		v = v * 10 + u64(c - '0')
		if v > fpl.MAX_SLEEP_MS {return false}
	}
	return v > 0
}

// kind is .Sleep or .Data.
@(private)
prepare_step :: proc(req: ^Request, in_: ^Inputs, kind: fpl.Node_Kind, a: mem.Allocator) -> (p: Prepared, failure: Failure) {
	if !host_options_unused(req, in_) {
		return {}, .Unsupported
	}
	if kind == .Sleep && !object_empty(in_, .Variables) {
		return {}, .Unsupported
	}
	if .Config not_in in_.present || in_.docs[.Config].nodes[0].kind != .Object {
		return {}, .Invalid_Config
	}
	config := &in_.docs[.Config]
	op: Maybe(ds.Op)
	if kind == .Data {
		known, found := ds.op_of(req.id)
		if !found {
			return {}, .Unsupported
		}
		op = known
	} else if !sleep_config_ok(config) {
		return {}, .Invalid_Config
	}

	vars: [MAX_LITERAL_BYTES]u8
	defer mem.zero_explicit(raw_data(vars[:]), len(vars))
	v := Out{buf = vars[:], ok = true}
	if .Variables in in_.present {
		put_value(&v, &in_.docs[.Variables], 0)
	} else {
		put_text(&v, "{}")
	}
	if !v.ok {
		return {}, .Unsupported
	}

	// The config may be far larger than a literal, so the plan bound applies.
	buf, err := make([]u8, MAX_SOURCE_BYTES, a)
	if err != nil {
		return {}, .Out_Of_Memory
	}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
	}
	o := Out{buf = buf, ok = true}
	put_text(&o, `{"format":"noko-plan-2","id":"noko-node-`)
	put_text(&o, kind_name(kind))
	put_text(&o, `","entryStepId":"input","nodes":[{"id":"input","kind":"literal","text":`)
	put_string(&o, string(vars[:v.n]))
	put_text(&o, `},{"id":"node","kind":"`)
	put_text(&o, kind_name(kind))
	id, is_data := op.?
	if is_data {
		put_text(&o, `","data":{"op":"`)
		put_text(&o, ds.op_id(id))
		put_text(&o, `","config":`)
	} else {
		put_text(&o, `","sleep":`)
	}
	start := o.n
	put_value(&o, config, 0)
	end := o.n
	if is_data {
		put_text(&o, `}`)
	}
	put_text(&o, `}],"steps":[{"id":"input","nodeId":"input"},{"id":"node","nodeId":"node"}],`)
	put_text(&o, `"transitions":[{"fromStepId":"input","target":{"kind":"local","toStepId":"node"}}]}`)
	if !o.ok {
		return {}, .Unsupported
	}
	// Refuse here what the compiler would refuse, with the config's own code.
	if is_data {
		if end - start > ds.MAX_CONFIG_BYTES {
			return {}, .Invalid_Config
		}
		#partial switch ds.check_config(id, string(buf[start:end]), a) {
		case .None:
		case .Out_Of_Memory:
			return {}, .Out_Of_Memory
		case:
			return {}, .Invalid_Config
		}
	}
	source, serr := make([]u8, o.n, a)
	if serr != nil {
		return {}, .Out_Of_Memory
	}
	copy(source, buf[:o.n])
	return {kind = kind, op = op, source = source, steps = 2, a = a}, .None
}
