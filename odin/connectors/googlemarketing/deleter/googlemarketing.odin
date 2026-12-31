package googlemarketing_deleter

import "core:mem"
import effects "../../soceffects"
import spec "../spec"
import wire "../wire"

build :: proc(id: spec.ID, operands: spec.Operands, a: mem.Allocator) -> (out: effects.Wire, ok: bool) {
	if spec.validate(id, operands) != .Valid {return {}, false}
	value, removal := operands.(spec.Removal)
	if !removal {return {}, false}
	row := spec.get(id)
	path := wire.ads_path(value.customer_id, row.path, a) or_return
	body := wire.join({`{"operations":[{"remove":"`, value.resource_name, `"}],"validateOnly":`,
		"true" if row.effect == .Validate else "false", "}"}, a) or_return
	return wire.base(row, path, body, value.customer_id, a)
}
