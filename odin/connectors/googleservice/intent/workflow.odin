package google_service_intent

import "core:crypto"
import "core:crypto/hmac"
import "../policy"
import "../spec"
import "../wire"

// A preview is bound to a stored snapshot and a step before either a physical
// run or a ticket exists. It cannot pass standalone verification.
sign_preview :: proc(id: ID, op: spec.ID, binding: policy.Binding, preview: Preview_Context,
                     fingerprint: Digest, request: wire.Request, now: i64, key: ^Key) -> (Plan, bool) {
	if preview == {} || now < 0 || now > max(i64) - TTL_SECONDS {return {}, false}
	plan := Plan{id = id, op = op, binding = binding, preview = preview, issued = now,
	             expires = now + TTL_SECONDS, fingerprint = fingerprint}
	tag, ok := authenticate(&plan, request, key)
	if !ok {return {}, false}
	plan.confirmation = tag
	return plan, true
}

// The worker must supply the real run and ticket. This tag belongs in the
// exclusive dispatch record; computing it is neither consumption nor send.
bind_dispatch :: proc(plan: ^Plan, preview: Preview_Context, current: policy.Binding,
                      request: wire.Request, confirmation: Digest, run, ticket: string,
                      now: i64, key: ^Key) -> (Digest, bool) {
	if plan == nil || preview == {} || plan.preview != preview || plan.binding != current ||
	   now < plan.issued || now >= plan.expires || run == "" || ticket == "" ||
	   len(run) > spec.MAX_ID_BYTES || len(ticket) > spec.MAX_ID_BYTES {return {}, false}
	actual, ok := authenticate(plan, request, key)
	given := confirmation
	if !ok || crypto.compare_constant_time(actual[:], plan.confirmation[:]) != 1 ||
	   crypto.compare_constant_time(actual[:], given[:]) != 1 {return {}, false}

	ctx: hmac.Context
	hmac.init(&ctx, .SHA256, key[:])
	frame(&ctx, "noko/google-service/workflow-dispatch")
	hmac.update(&ctx, plan.id[:])
	hmac.update(&ctx, actual[:])
	frame(&ctx, run)
	frame(&ctx, ticket)
	tag: Digest
	hmac.final(&ctx, tag[:])
	return tag, true
}
