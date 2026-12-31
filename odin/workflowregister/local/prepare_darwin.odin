#+build darwin
package workflowregister_local

import "core:strings"
import catalog "../../catalog"
import wc "../../workflowcopy"
import reg ".."

// The candidate document for the target ID. Only the root "id" token may
// change and a legacy or repeated identifier refuses. The caller owns it.
register_candidate :: proc(source: []u8, target: string) -> (bytes: []u8, id: string, ok: bool) {
	source_id := reg.document_id(source, context.allocator) or_return
	id = target if target != "" else source_id
	out, err := wc.render(source, source_id, id, context.allocator)
	if err != .None || !wc.rename_is_confined(source, out, source_id, id) {
		delete(out)
		delete(source_id)
		return nil, "", false
	}
	owned, clone_err := strings.clone(id)
	delete(source_id)
	if clone_err != nil {
		delete(out)
		return nil, "", false
	}
	return out, owned, true
}

// Current head facts. Deleted heads are told apart from absent workflows.
register_facts :: proc(owner: ^catalog.Owner, id: string, overwrite: bool) -> (facts: reg.Register_Facts, head: catalog.Snapshot, err: catalog.Error) {
	caller := catalog.Caller{principal = "local", read = true}
	facts.overwrite = overwrite
	detail, derr := catalog.detail(owner, caller, id, {}, false, context.allocator)
	defer catalog.release_detail(&detail)
	#partial switch derr {
	case .None:
		facts.exists = true
		facts.live = detail.kind != .Delete
		facts.user_owned = detail.current
		head = {authority = detail.authority, id = id, sequence = detail.sequence}
		return facts, head, .None
	case .Missing:
		reply, rerr := catalog.read(owner, caller, catalog.Query{kind = .Versions, id = id, limit = 1}, context.allocator)
		if rerr != .None {return {}, {}, rerr}
		defer catalog.release_reply(&reply)
		facts.exists = reply.count > 0
		return facts, {}, .None
	}
	return {}, {}, derr
}

