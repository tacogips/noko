package selection

import "core:time"
import fp "../../../../odin/flowplan"
import rh "../../../../odin/runhost"

@(private)
guard_variants := [?]string{"exact", "mixed_grant", "missing_active", "missing_live", "nil_cancel",
	"zero_start", "zero_deadline", "invalid_preview", "zero_policy", "zero_inode", "zero_run",
	"zero_serial", "nonzero_wave", "nonzero_item"}

@(private)
guard_probe :: proc(c: Trace_Context, d: ^Driver, input: Input) -> bool {
	if !is_service(input.saved) || input.selector != input.saved ||
	   !(contains(guard_variants[:], input.variant) || input.saved == SEND && input.variant == "absent_productivity_binding") {
		return failure(c, "inp.variant", "invalid guard action %v", input)
	}
	name: [128]byte
	tail: [48]string
	args: [64]string
	n := copy(args[:], []string{"--store", "/private/flowproof/unused", "--run-id", "1"})
	count := selector_args(input.selector, "exact", &name, &tail)
	n += copy(args[n:], tail[:count])
	req, parsed := rh.parse_request("resume", args[:n])
	if parsed != .Ok {return failure(c, "observed.grant", "canonical guard grant refused: %v", parsed)}
	grant := typed_grant(req.native)
	if grant.service == nil {return failure(c, "observed.grant.arm", "canonical guard grant is empty")}
	d.state.observed.grant = project_grant(grant, d.grant_operation[:])

	start := time.tick_now()
	cancel: rh.Native_Cancel
	dispatch := rh.Native_Dispatch{
		op = d.op, view = d.view, grant = &grant, started = start, deadline = time.tick_add(start, time.Second),
		active = proc(_: rawptr) -> bool {return false}, live = proc(_: rawptr) -> bool {return false}, cancel = &cancel,
		connector = {preview = d.pinned, policy = {0 = 1}, inode = 1, ticket = {run_id = 1, serial = 1, step = 1}},
	}
	if fp.native_productivity_operation(dispatch.op) {dispatch.service_binding = {0 = 1}}
	switch input.variant {
	case "mixed_grant": grant.gmail = .Gmail_Collect
	case "missing_active": dispatch.active = nil
	case "missing_live": dispatch.live = nil
	case "nil_cancel": dispatch.cancel = nil
	case "zero_start": dispatch.started = {}
	case "zero_deadline": dispatch.deadline = {}
	case "invalid_preview": dispatch.connector.preview = {}
	case "zero_policy": dispatch.connector.policy = {}
	case "zero_inode": dispatch.connector.inode = 0
	case "zero_run": dispatch.connector.ticket.run_id = 0
	case "zero_serial": dispatch.connector.ticket.serial = 0
	case "nonzero_wave": dispatch.connector.ticket.wave = 1
	case "nonzero_item": dispatch.connector.ticket.item = 1
	case "absent_productivity_binding": dispatch.service_binding = {}
	}
	legacy := grant
	legacy.service = nil
	p := dispatch.connector.preview
	t := dispatch.connector.ticket
	d.state.observed.dispatch = {
		serviceOnly = grant.service != nil && legacy == {},
		activePresent = dispatch.active != nil, livePresent = dispatch.live != nil,
		cancelPresent = dispatch.cancel != nil, startedPresent = dispatch.started != {},
		deadlinePresent = dispatch.deadline != {},
		previewValid = rh.catalog_coord_valid(p.snapshot) && rh.catalog_id_valid(p.step) && p.source != {} && p.instance != {},
		policyPresent = dispatch.connector.policy != {},
		inode = int(dispatch.connector.inode), runId = int(t.run_id), serial = int(t.serial),
		wave = int(t.wave), item = int(t.item), productivityBound = dispatch.service_binding != {},
	}
	d.state.observed.guardResult = "Accepted" if rh.native_service_dispatch_valid(&dispatch) else "Refused"
	return true
}
