// Authenticated plan data. Storage supplies private keys and unique IDs.
// State and fingerprint are obtained by an authorized provider read.
package google_service_intent

import "core:crypto"
import "core:crypto/hmac"
import "../policy"
import "../spec"
import "../wire"

TTL_SECONDS :: 300
ID :: distinct [16]u8
Digest :: distinct [32]u8
Key :: distinct [32]u8

Context :: struct {
	source, instance, owner, run, step, ticket: string,
}
Preview_Context :: struct {
	snapshot, source, instance, owner, step: string,
}
Plan :: struct {
	id: ID,
	op: spec.ID,
	binding: policy.Binding,
	workflow: Context,
	preview: Preview_Context,
	issued, expires: i64,
	fingerprint: Digest,
	confirmation: Digest,
}

sign :: proc(id: ID, op: spec.ID, binding: policy.Binding, workflow: Context,
             fingerprint: Digest, request: wire.Request, now: i64, key: ^Key) -> (Plan, bool) {
	if now < 0 || now > max(i64) - TTL_SECONDS {return {}, false}
	plan := Plan{id = id, op = op, binding = binding, workflow = workflow, issued = now,
	             expires = now + TTL_SECONDS, fingerprint = fingerprint}
	tag, ok := authenticate(&plan, request, key)
	if !ok {return {}, false}
	plan.confirmation = tag
	return plan, true
}

// Checks the presented confirmation and recomputed, normalized wire bytes.
// This is suitable for pre-lease checks. Fingerprint drift is checked after
// refetch, by the caller, before attempting durable consumption.
verify :: proc(plan: ^Plan, expected_op: spec.ID, binding: policy.Binding, workflow: Context,
               request: wire.Request, confirmation: Digest, now: i64, key: ^Key) -> bool {
	if plan == nil || plan.preview != {} || plan.op != expected_op || plan.binding != binding ||
	   plan.workflow != workflow || now < plan.issued || now >= plan.expires {
		return false
	}
	supplied := confirmation
	actual, ok := authenticate(plan, request, key)
	return ok && crypto.compare_constant_time(actual[:], plan.confirmation[:]) == 1 &&
	       crypto.compare_constant_time(actual[:], supplied[:]) == 1
}

@(private)
authenticate :: proc(plan: ^Plan, request: wire.Request, key: ^Key) -> (Digest, bool) {
	row := spec.get(plan.op)
	if key == nil || key^ == {} || plan.id == {} || !row.mutation || row.role != plan.binding.role ||
	   !spec.account_name(plan.binding.account) || plan.binding.login == {} || plan.binding.generation == 0 ||
	   plan.issued < 0 || plan.issued > max(i64) - TTL_SECONDS ||
	   plan.expires != plan.issued + TTL_SECONDS || request.host != spec.host(row.origin) ||
	   request.method != row.method || len(request.path) == 0 || request.path[0] != '/' ||
	   len(request.path) > wire.MAX_PATH_BYTES || len(request.query) > wire.MAX_QUERY_BYTES ||
	   len(request.body) > wire.MAX_REQUEST_BYTES {
		return {}, false
	}
	workflow_fields := [?]string{
		plan.workflow.source, plan.workflow.instance, plan.workflow.owner,
		plan.workflow.run, plan.workflow.step, plan.workflow.ticket,
	}
	for field in workflow_fields {
		if (plan.workflow != {} && field == "") || len(field) > spec.MAX_ID_BYTES {return {}, false}
	}
	ctx: hmac.Context
	hmac.init(&ctx, .SHA256, key[:])
	if plan.preview == {} {
		frame(&ctx, "noko/google-service/confirmed-plan")
	} else {
		if plan.workflow != {} {return {}, false}
		frame(&ctx, "noko/google-service/workflow-preview")
		for field in ([?]string{plan.preview.snapshot, plan.preview.source, plan.preview.instance,
		                       plan.preview.owner, plan.preview.step}) {
			if field == "" || len(field) > spec.MAX_ID_BYTES {return {}, false}
			frame(&ctx, field)
		}
	}
	numbers := [6]u64be{u64be(row.version), u64be(plan.op), u64be(plan.binding.generation),
	                     u64be(plan.issued), u64be(plan.expires), u64be(request.method)}
	hmac.update(&ctx, (cast(^[48]u8)&numbers)[:])
	hmac.update(&ctx, plan.id[:])
	hmac.update(&ctx, plan.binding.login[:])
	hmac.update(&ctx, plan.fingerprint[:])
	for field in workflow_fields {frame(&ctx, field)}
	for field in ([?]string{row.grant, plan.binding.account, request.host, request.path, request.query, request.body}) {
		frame(&ctx, field)
	}
	tag: Digest
	hmac.final(&ctx, tag[:])
	return tag, true
}

@(private)
frame :: proc(ctx: ^hmac.Context, value: string) {
	size := [1]u64be{u64be(len(value))}
	hmac.update(ctx, (cast(^[8]u8)&size)[:])
	hmac.update(ctx, transmute([]u8)value)
}
