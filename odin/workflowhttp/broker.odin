package workflowhttp

// The in-process broker of one `workflow run --http`. It attests one provider,
// model and exact base for the agent nodes of one plan and lends the one
// credential inside a redemption. The ledger of odin/httpgrant decides that an
// attempt is issued and redeemed once. The broker only bounds the total.
//
// lifetime: the Broker lives on the frame of run_plan. Every field but `spent`
// is written before the first worker and read-only until every worker joined.

import "core:sync"
import hg "../httpgrant"

ISSUER :: u64(1)
CLOCK_ID :: u64(1)

Broker :: struct {
	provider, model, endpoint: string, // borrowed from argv
	credential:                string, // borrowed from the caller's buffer, which wipes it
	nodes:                     u64, // handles 1 to nodes are valid
	end_ms:                    u64,
	spent:                     u32, // atomic
}

handle_of :: proc "contextless" (index: int) -> hg.Handle {
	return {ISSUER, u64(index) + 1, 1}
}

@(private)
handle_ok :: proc "contextless" (b: ^Broker, h: hg.Handle) -> bool {
	return h.issuer == ISSUER && h.generation == 1 && h.id >= 1 && h.id <= b.nodes
}

// Without the identity nothing can be attested.
broker_lease :: proc(ctx: rawptr, h: hg.Handle) -> (hg.Lease, bool) {
	return {}, false
}

broker_attest :: proc(ctx: rawptr, h: hg.Handle, id: hg.Identity) -> (hg.Lease, bool) {
	b := (^Broker)(ctx)
	if !handle_ok(b, h) || id.run != RUN_ID || id.plan != PLAN_ID || id.owner_epoch != OWNER_EPOCH || id.execution != EXECUTION_ID {
		return {}, false
	}
	return {handle = h, identity = id, provider = b.provider, model = b.model, endpoint = b.endpoint, clock_id = CLOCK_ID, end_ms = b.end_ms}, true
}

broker_redeem :: proc(ctx: rawptr, h: hg.Handle, use: hg.Redeem_Use, user: rawptr) -> bool {
	b := (^Broker)(ctx)
	if !handle_ok(b, h) || use == nil || len(b.credential) == 0 {
		return false
	}
	if sync.atomic_add(&b.spent, 1) >= hg.MAX_ATTEMPTS {
		return false
	}
	use(user, b.credential)
	return true
}
