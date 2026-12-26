package workflowhttp

import "core:mem"
import fr "../flowrun"
import hg "../httpgrant"
import "../httpturns"
import policy "../agentpolicy"

RUN_ID :: u64(1)
PLAN_ID :: u64(1)
OWNER_EPOCH :: u64(1)
EXECUTION_ID :: u64(1)

// The caps of one turn. The deadline is clamped again to the run at issue.
TURN_LIMITS :: policy.Limits{deadline_ms = 300_000, stream_bytes = 1_048_576, result_bytes = fr.MAX_TEXT_BYTES, events = 4096}

Grant :: struct {
	provider, model, endpoint: string,
}

turn_of :: proc(node_id: string, g: Grant) -> fr.Turn_Request {
	r := policy.Request{vendor = g.provider, model = g.model, workspace_id = 1, operation = .Turn, output = .Text, permission = .Deny_All, endpoint = g.endpoint}
	permit := policy.Http_Permit{allow = true, endpoint = g.endpoint}
	l := policy.Launcher{id = 1, revision = 1, vendor = g.provider, model = g.model, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = TURN_LIMITS, http = permit}
	w := policy.Workspace{id = 1, revision = 1, launcher_id = 1, isolated = true, operations = {.Turn}, outputs = {.Text}, ceilings = TURN_LIMITS, http = permit}
	p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 1, launcher_revision = 1, workspace_revision = 1, operations = {.Turn}, outputs = {.Text}, ceilings = TURN_LIMITS, http = permit}
	return {node_id = node_id, request = r, authority = p, launcher = l, workspace = w, limits = TURN_LIMITS}
}

// One request and one offer per distinct agent node, in step order.
bind_nodes :: proc(plan: ^fr.Plan, g: Grant, turns: []fr.Turn_Request, offers: []fr.Turn_Offer) -> (n: int, code: fr.Code) {
	next: for s in 0 ..< plan.n_steps {
		if fr.plan_node_kind(plan, u32(s)) != .Agent {
			continue
		}
		id := fr.plan_node_id(plan, u32(s))
		for t in turns[:n] {
			if t.node_id == id {
				continue next
			}
		}
		if n >= len(turns) || n >= len(offers) {
			return 0, .Limit
		}
		turns[n] = turn_of(id, g)
		offers[n] = {node_id = id, handle = handle_of(n)}
		n += 1
	}
	return n, .None if n > 0 else .Denied
}

// The bound requests and offers of one admitted plan.
// lifetime: every string borrows the plan or the grant. Both must outlive the
// run that uses it.
@(private)
Bound :: struct {
	turns:  [fr.MAX_TURN_NODES]fr.Turn_Request,
	offers: [fr.MAX_TURN_NODES]fr.Turn_Offer,
	n:      int,
}

@(private)
bind_plan :: proc(plan: ^fr.Plan, g: Grant, bound: ^Bound) -> (code: fr.Code) {
	bound.n, code = bind_nodes(plan, g, bound.turns[:], bound.offers[:])
	return code
}

// Runs an admitted plan. `host` is borrowed through the call, and every worker
// is joined before the return.
run_plan :: proc(plan: ^fr.Plan, cfg: fr.Run_Config, host: fr.Host, g: Grant, credential: string, revoke: httpturns.Revoke, a: mem.Allocator) -> fr.Run_Result {
	bound: Bound
	if code := bind_plan(plan, g, &bound); code != .None {
		return {code = code, a = a}
	}
	return run_bound(plan, &bound, cfg, host, g, credential, revoke, a)
}

// run_plan for nodes that were already bound from this plan and grant. `bound`
// is borrowed through the call.
@(private)
run_bound :: proc(plan: ^fr.Plan, bound: ^Bound, cfg: fr.Run_Config, host: fr.Host, g: Grant, credential: string, revoke: httpturns.Revoke, a: mem.Allocator) -> fr.Run_Result {
	b := Broker{provider = g.provider, model = g.model, endpoint = g.endpoint, credential = credential, nodes = u64(bound.n), end_ms = host.now_ms(host.ctx) + cfg.deadline_ms}
	ctx := fr.Turn_Context {
		broker      = hg.Broker{ctx = &b, issuer = ISSUER, lease = broker_lease, attest = broker_attest, redeem = broker_redeem},
		offers      = bound.offers[:bound.n],
		revoke      = revoke,
		plan        = PLAN_ID,
		owner_epoch = OWNER_EPOCH,
		execution   = EXECUTION_ID,
		clock_id    = CLOCK_ID,
	}
	return fr.run_with_turns(plan, cfg, host, bound.turns[:bound.n], ctx, a)
}
