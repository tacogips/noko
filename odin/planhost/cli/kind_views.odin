package cli

// The "stepKinds" member of `workflow validate`: one row per node of a gated
// kind, present only when the plan has one.

import "core:strings"
import ds "../../datastep"
import fp "../../flowplan"

// Node ids are validated identifiers, so they need no JSON escaping.
@(private)
write_step_kinds :: proc(out: ^strings.Builder, plan: ^fp.Plan, nodes: u32) -> bool {
	found := false
	for i in 0 ..< nodes {
		n, ok := fp.node(plan, fp.Node_Index(i))
		if !ok {return false}
		kind, op := "", ""
		#partial switch n.kind {
		case .Sleep: kind = "sleep"
		case .Data:
			view, known := fp.data(plan, fp.Node_Index(i))
			if !known {return false}
			kind, op = "data", ds.op_id(view.op)
		case .Plugin:
			// The id is checked by the schema to need no JSON escaping.
			view, known := fp.plugin(plan, fp.Node_Index(i))
			if !known {return false}
			kind, op = "plugin", view.id
		}
		if kind == "" {continue}
		strings.write_string(out, ",\"stepKinds\":[" if !found else ",")
		found = true
		strings.write_string(out, "{\"node\":\"")
		strings.write_string(out, n.id)
		strings.write_string(out, "\",\"kind\":\"")
		strings.write_string(out, kind)
		if op != "" {
			strings.write_string(out, "\",\"op\":\"")
			strings.write_string(out, op)
		}
		strings.write_string(out, "\"}")
	}
	if found {strings.write_string(out, "]")}
	return true
}
