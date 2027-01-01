package runhost

import fpl "../flowplan"
import fr "../flowrun"

Named_Value :: enum u8 {Invalid, Absent, Text, Object}

// Classify the decisive ordinary Finish of an admitted plan.
named_sink :: proc(p: ^fpl.Plan, i: fpl.Step_Index) -> (Named_Value, bool) {
	step, found := fpl.step(p, i)
	if !found {return .Invalid, false}
	kind, _ := named_finish(p, i, step)
	return kind, kind != .Invalid
}

// Inspect every potential non-worker Finish before reserve. The seed is
// nonempty only for Object and borrows the plan until release. Its JSON
// syntax must be validated by the caller while the plan is still live.
named_preflight :: proc(p: ^fpl.Plan) -> (object_seed: string, ok: bool) {
	sum, found := fpl.summary(p)
	if !found || u32(sum.entry) >= sum.steps {return "", false}
	seed := ""
	for i in 0 ..< sum.steps {
		index := fpl.Step_Index(i)
		step, readable := fpl.step(p, index)
		if !readable {return "", false}
		// Workers finish through their owning wave and cannot publish a sink.
		if step.role == .Worker || step.route != .Finish {continue}
		kind, text := named_finish(p, index, step)
		if kind == .Invalid {return "", false}
		if kind == .Object {seed = text}
	}
	return seed, true
}

@(private = "file")
named_finish :: proc(p: ^fpl.Plan, i: fpl.Step_Index, step: fpl.Step_View) -> (Named_Value, string) {
	if step.route != .Finish || !named_plain_step(step) {return .Invalid, ""}
	node, found := fpl.node(p, step.node)
	if !found {return .Invalid, ""}
	#partial switch node.kind {
	case .Fail:
		return .Absent, ""
	case .Literal:
		if _, authored := named_authored_text(p, step.node); authored {return .Text, ""}
	case .Pass:
		if seed, exact := named_object_seed(p, i); exact {return .Object, seed}
	}
	return .Invalid, ""
}

@(private = "file")
named_plain_step :: proc(step: fpl.Step_View) -> bool {
	return step.role == .Ordinary && step.projection == .Incoming &&
	       step.value_size == 0 && step.advisory_size == 0
}

@(private = "file")
named_authored_text :: proc(p: ^fpl.Plan, i: fpl.Node_Index) -> (string, bool) {
	if !fpl.authored_literal(p, i) {return "", false}
	text, d := fpl.literal(p, i)
	if d.code != .None || len(text) == 0 || len(text) > fr.MAX_TEXT_BYTES {return "", false}
	return text, true
}

@(private = "file")
named_object_seed :: proc(p: ^fpl.Plan, sink: fpl.Step_Index) -> (string, bool) {
	sum, found := fpl.summary(p)
	if !found || sum.steps != 2 || sum.edges != 1 || sum.entry == sink {return "", false}
	entry, readable := fpl.step(p, sum.entry)
	if !readable || !named_plain_step(entry) || entry.route != .Local || entry.first != 0 {
		return "", false
	}
	edge, has_edge := fpl.edge(p, entry.first)
	if !has_edge || edge.source != sum.entry || edge.destination != sink || edge.wave || edge.equals_size != 0 {
		return "", false
	}
	if _, status := fpl.question(p); status != .Absent {return "", false}
	return named_authored_text(p, entry.node)
}
