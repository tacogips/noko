package flowplan

import x "../connectors/x/spec"

x_workflow_lookup :: proc(local: string) -> Social_Row {
	return x_workflow_row(x.resolve(local))
}

x_workflow_row :: proc(id: x.ID) -> Social_Row {
	row := x.get(id)
	if !x.routable(id) || row.effect == .Stream {return {}}
	return {id = u16(id), name = row.name, approval = row.effect == .Write}
}

// The literal decoder passes checked borrowed values here after field
// collection. This function is allocation-free and rejects forged operands.
x_workflow_operands :: proc(id: x.ID, values: [x.MAX_ARGS]x.Value, selection: x.Selection,
                            timeout_ms: u32, correlation: string) -> (x.Operands, bool) {
	if x_workflow_row(id).id == 0 {return {}, false}
	o := x.Operands{id, x.arguments(id, values), selection, timeout_ms, correlation}
	if x.validate(id, o) != .Valid {return {}, false}
	return o, true
}
