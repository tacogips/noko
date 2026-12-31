package resend_writer

import "core:mem"
import "../../auth"
import "../../secret"
import "../../transport"
import "../account"
import "../model"
import "../spec"
import "../storage"

@(private)
Dispatch :: struct {
	records: Records,
	session: ^account.Session,
	plan: ^Plan,
	observation: Observation,
}

@(private)
dispatch_live :: proc(ctx: rawptr) -> bool {
	send := (^Dispatch)(ctx)
	return records_ok(send.records, send.session) && within_time(send.plan, send.session) &&
		observation_live(send.plan.op, send.observation)
}

// The claim is committed before transport can send and is never removed.
// A successful HTTP reply is evidence only after its receipt is durable.
apply :: proc(records: Records, session: ^account.Session, client: ^transport.Client,
              args: ^spec.Selection, file: ^storage.File, workflow: Dispatch_Context = {}, observation: Observation = {}) -> Result {
	if args.mode != .Apply || !records_ok(records, session) || !observation_live(args.id, observation) {return {}}
	url: model.URL
	payload: Payload
	if !prepared(session, args, file, &url, &payload) {return {}}
	key: storage.Key
	defer mem.zero_explicit(&key, size_of(key))
	plan, okay := load_plan(records, session, args, &key)
	if !okay || plan.observation != observation.digest {return {}}
	dispatch, agrees := confirmed(&plan, session, args, file, &url, workflow, observation.binding)
	if !agrees || !input_live(args, file) {return {}}
	job := Dispatch{records, session, &plan, observation}
	if !dispatch_live(&job) {return {}}

	token, leased := account.lease(session)
	defer auth.lease_destroy(&token)
	if leased != .Ok || !dispatch_live(&job) || !input_live(args, file) {return {}}

	name: [96]u8
	claim := Claim{dispatch = dispatch}
	claim.authentication = claim_tag(&key, &plan, &claim.dispatch)
	if storage.write_once(records.dir, storage.leaf(&name, "claim-", plan.intent[:]), claim_bytes(&claim)) != .Durable {
		return {state = .Outcome_Unknown}
	}

	result := Result{state = .Pre_Send_Failure}
	if args.key != "" {
		// The key is scoped to account and tenant, independent of intent and login.
		// Even an identical new plan cannot silently replay an uncertain send.
		key_id := storage.frame_hash("resend/idempotency/v1", string(plan.scope[:]), args.key)
		evidence := storage.frame_hash("resend/idempotency/body/v1", spec.get(args.id).name, args.target,
			string(file.digest[:]))
		bound := storage.tag(&key, "resend/idempotency/v1", evidence[:])
		if storage.write_once(records.dir, storage.leaf(&name, "idempotency-", key_id[:]), bound[:]) != .Durable {
			if !save_receipt(records, &key, &plan, &result) {return {state = .Outcome_Unknown}}
			return result
		}
	}
	if !dispatch_live(&job) || !input_live(args, file) {
		if !save_receipt(records, &key, &plan, &result) {return {state = .Outcome_Unknown}}
		return result
	}

	remaining := account.remaining(session.env)
	rsp, failure := transport.perform(client, {
		method = .PATCH if args.id == .Emails_Update else .POST,
		url = string(url.buffer[:url.used]), body = file.bytes,
		headers = {{"Content-Type", "application/json"}}, idempotency_key = args.key,
		credential = transport.Credential{spec.HOST, "Authorization", "Bearer ", token.access},
		limits = {body = spec.MAX_BODY, error_body = 64 * 1024, total = remaining, attempts = 1},
		admission = {&job, dispatch_live}, cancel = session.env.cancel,
	})
	defer transport.response_destroy(&rsp)
	if failure.code == .None {
		result = answer(rsp.body, rsp.status, secret.expose(token.access), args, payload.messages)
	} else if failure.delivery != .Not_Sent {
		result.state = .Outcome_Unknown
	}
	if !dispatch_live(&job) {
		result.state = .Outcome_Unknown
		delete(result.output)
		result.output = nil
	}
	if !storage.records_live(records.app, records.dir) || !save_receipt(records, &key, &plan, &result) ||
				!records_ok(records, session) {
		result_destroy(&result)
		return {state = .Outcome_Unknown}
	}
	return result
}
