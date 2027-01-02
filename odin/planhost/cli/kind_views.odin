package cli

// The "stepKinds" member of `workflow validate`: one row per node of a gated
// kind, present only when the plan has one.

import "core:strings"
import ds "../../datastep"
import fp "../../flowplan"
import statestep "../../statestep"

// The open part of the validate line. short latches the first write that did
// not fit, so a line missing text is never printed.
@(private)
Report :: struct {
	text:  strings.Builder,
	short: bool,
}

@(private)
report_add :: proc(r: ^Report, s: string) {
	if strings.write_string(&r.text, s) != len(s) {r.short = true}
}

// Node ids are validated identifiers, so they need no JSON escaping.
@(private)
write_step_kinds :: proc(out: ^Report, plan: ^fp.Plan, nodes: u32) -> bool {
	found := false
	for i in 0 ..< nodes {
		n, ok := fp.node(plan, fp.Node_Index(i))
		if !ok {return false}
		kind, op, callee := "", "", ""
		#partial switch n.kind {
		case .Sleep: kind = "sleep"
		case .Container: kind = "container"
		case .Data:
			view, known := fp.data(plan, fp.Node_Index(i))
			if !known {return false}
			kind, op = "data", ds.op_id(view.op)
		case .Records:
			view, known := fp.records(plan, fp.Node_Index(i))
			if !known {return false}
			kind, op = "records", statestep.op_id(view.op)
		case .Git:
			view, known := fp.git(plan, fp.Node_Index(i))
			if !known {return false}
			kind, op = "git", "noko/git-commit" if view.op == .Commit else "noko/git-push"
		case .Plugin:
			// The id is checked by the schema to need no JSON escaping.
			view, known := fp.plugin(plan, fp.Node_Index(i))
			if !known {return false}
			kind, op = "plugin", view.id
		case .Native:
			tag, _, known := fp.native(plan, fp.Node_Index(i))
			if !known {return false}
			kind, op = "native", fp.native_op_name(tag)
		case .Workflow:
			view, known := fp.workflow(plan, fp.Node_Index(i))
			if !known {return false}
			kind, callee = "workflow", view.id // a validated identifier
		}
		if kind == "" {continue}
		report_add(out, ",\"stepKinds\":[" if !found else ",")
		found = true
		report_add(out, "{\"node\":\"")
		report_add(out, n.id)
		report_add(out, "\",\"kind\":\"")
		report_add(out, kind)
		if op != "" {
			report_add(out, "\",\"op\":\"")
			report_add(out, op)
		}
		if callee != "" {
			report_add(out, "\",\"workflow\":\"")
			report_add(out, callee)
		}
		report_add(out, "\"}")
	}
	if found {report_add(out, "]")}
	return true
}
