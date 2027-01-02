package google_service_consumer

import "core:testing"
import admin "../../odin/connectors/googleservice/admin"
import intent "../../odin/connectors/googleservice/intent"
import policy "../../odin/connectors/googleservice/policy"
import poll "../../odin/connectors/googleservice/poll"
import spec "../../odin/connectors/googleservice/spec"
import wire "../../odin/connectors/googleservice/wire"

Fixture :: struct {
	binding: policy.Binding,
	fingerprint: intent.Digest,
	reads, sends, observations, revoke_at: int,
	consumed, lost_reply, storage_failure: bool,
}
observation :: proc(ctx: rawptr) -> intent.Observation {
	fixture := (^Fixture)(ctx)
	fixture.observations += 1
	binding := fixture.binding
	if fixture.observations >= fixture.revoke_at && fixture.revoke_at != 0 {
		binding.generation += 1
	}
	return {binding = binding, unix_time = 100, monotonic_time = 90}
}
fingerprint :: proc(ctx: rawptr) -> (intent.Digest, bool) {
	fixture := (^Fixture)(ctx)
	fixture.reads += 1
	return fixture.fingerprint, true
}
marker :: proc(ctx: rawptr, _: intent.ID) -> intent.Marker {
	fixture := (^Fixture)(ctx)
	return .Present if fixture.consumed else .Absent
}
consume :: proc(ctx: rawptr, _: intent.ID, _: intent.Digest) -> intent.Consumption {
	fixture := (^Fixture)(ctx)
	if fixture.consumed {return .Already_Consumed}
	fixture.consumed = true
	return .Uncertain if fixture.storage_failure else .Durable
}
send :: proc(ctx: rawptr, _: wire.Request) -> bool {
	fixture := (^Fixture)(ctx)
	fixture.sends += 1
	return !fixture.lost_reply
}

@(test)
live_admission_and_consumption :: proc(t: ^testing.T) {
	binding := policy.Binding{"demo", {0 = 1}, .Admin, 7}
	args := spec.Operands{fields = {.Project, .Billing_Account}, project = "p1", billing_account = "b1"}
	storage: wire.Storage
	request, built := admin.build(.Billing_Link, &args, &storage)
	testing.expect(t, built)
	key := intent.Key{0 = 1}
	context_binding := intent.Context{}
	plan, signed := intent.sign({0 = 9}, .Billing_Link, binding, context_binding, {0 = 1}, request, 100, &key)
	testing.expect(t, signed)
	testing.expect(t, intent.verify(&plan, .Billing_Link, binding, {}, request, plan.confirmation, 399, &key))
	testing.expect(t, !intent.verify(&plan, .Billing_Link, binding, {}, request, plan.confirmation, 400, &key))
	testing.expect(t, !intent.verify(&plan, .Billing_Link, binding, {}, request, plan.confirmation, 99, &key))
	changed := request
	changed.body = `{"billingAccountName":"billingAccounts/b2"}`
	testing.expect(t, !intent.verify(&plan, .Billing_Link, binding, {}, changed, plan.confirmation, 100, &key))
	changed_plan := plan
	changed_plan.fingerprint = {0 = 2}
	testing.expect(t, !intent.verify(&changed_plan, .Billing_Link, binding, {}, request, plan.confirmation, 100, &key))
	changed_plan = plan
	changed_plan.binding.generation += 1
	testing.expect(t, !intent.verify(&changed_plan, .Billing_Link, changed_plan.binding, {},
	                                request, plan.confirmation, 100, &key))
	changed_plan = plan
	changed_plan.issued += 1
	changed_plan.expires += 1
	testing.expect(t, !intent.verify(&changed_plan, .Billing_Link, binding, {},
	                                request, plan.confirmation, 101, &key))

	fixture := Fixture{binding = binding, fingerprint = {0 = 1}}
	boundary := intent.Boundary{&fixture, observation, marker, fingerprint, consume, send}
	apply :: proc(plan: ^intent.Plan, binding: policy.Binding, request: wire.Request, key: ^intent.Key,
	              boundary: intent.Boundary) -> intent.Status {
		return intent.apply(plan, .Billing_Link, "demo", "billing.link", binding, {},
		                    request, plan.confirmation, 91, key, boundary)
	}
	fixture.binding.role = .Writer
	testing.expect_value(t, apply(&plan, binding, request, &key, boundary), intent.Status.Denied)
	testing.expect_value(t, fixture.reads, 0)
	testing.expect_value(t, fixture.sends, 0)
	for cut in 1..=4 {
		fixture = {binding = binding, fingerprint = {0 = 1}, revoke_at = cut}
		result := apply(&plan, binding, request, &key, boundary)
		testing.expect_value(t, result, .Denied if cut < 4 else .Outcome_Unknown)
		testing.expect_value(t, fixture.reads, 0 if cut <= 2 else 1)
		testing.expect_value(t, fixture.consumed, cut == 4)
		testing.expect_value(t, fixture.sends, 0)
	}
	fixture = {binding = binding, fingerprint = {0 = 2}}
	testing.expect_value(t, apply(&plan, binding, request, &key, boundary), intent.Status.Drift)
	testing.expect_value(t, fixture.sends, 0)
	testing.expect(t, !fixture.consumed)
	fixture = {binding = binding, fingerprint = {0 = 1}, storage_failure = true}
	testing.expect_value(t, apply(&plan, binding, request, &key, boundary), intent.Status.Storage)
	testing.expect_value(t, fixture.sends, 0)
	fixture = {binding = binding, fingerprint = {0 = 1}, lost_reply = true}
	testing.expect_value(t, apply(&plan, binding, request, &key, boundary), intent.Status.Outcome_Unknown)
	testing.expect_value(t, apply(&plan, binding, request, &key, boundary), intent.Status.Replay)
	testing.expect_value(t, fixture.sends, 1)
}

@(test)
scope_and_poll :: proc(t: ^testing.T) {
	testing.expect(t, policy.refresh_scope_ok(.Reader, policy.READ_SCOPE, nil))
	testing.expect(t, policy.refresh_scope_ok(.Writer, policy.WRITE_SCOPE, policy.WRITE_SCOPE))
	testing.expect(t, !policy.refresh_scope_ok(.Reader, policy.READ_SCOPE, policy.WRITE_SCOPE))
	testing.expect(t, !policy.refresh_scope_ok(.Writer, policy.WRITE_SCOPE, ""))
	testing.expect(t, !policy.refresh_scope_ok(.Writer, policy.READ_SCOPE, nil))

	storage: wire.Storage
	_, other := poll.start(.Services_Enable, "p1", "projects/p2/operations/job", 0, poll.LIMIT)
	testing.expect(t, !other)
	_, absolute := poll.start(.Services_Enable, "p1", "https://example.org/operations/job", 0, poll.LIMIT)
	testing.expect(t, !absolute)
	state, ok := poll.start(.Overrides_Update, "p1", "projects/p1/operations/job", 0, poll.LIMIT + 1)
	testing.expect(t, ok)
	testing.expect_value(t, state.deadline, poll.LIMIT)
	too_early, _ := poll.next(&state, true, poll.INTERVAL - 1, &storage)
	testing.expect_value(t, too_early, poll.Decision.Wait)
	denied, _ := poll.next(&state, false, poll.INTERVAL, &storage)
	testing.expect_value(t, denied, poll.Decision.Unknown)
	decision, request := poll.next(&state, true, poll.INTERVAL, &storage)
	testing.expect_value(t, decision, poll.Decision.Send)
	testing.expect_value(t, request, wire.Request{USAGE, "/v1beta1/projects/p1/operations/job", "", "", .Get})
	testing.expect_value(t, poll.observe(&state, true, poll.INTERVAL, "projects/p1/operations/other", true, false), poll.Result.Unknown)
	retry, _ := poll.next(&state, true, poll.INTERVAL * 2, &storage)
	testing.expect_value(t, retry, poll.Decision.Unknown)
}

@(test)
resource_poll_requires_readback :: proc(t: ^testing.T) {
	for operation in ([?]spec.ID{.Keys_Create, .Projects_Delete}) {
		state, ok := poll.start(operation, "p1", "operations/job", 0, poll.LIMIT)
		testing.expect(t, ok)
		storage: wire.Storage
		kind, request := poll.next(&state, true, poll.INTERVAL, &storage)
		testing.expect_value(t, kind, poll.Decision.Send)
		if operation == .Keys_Create {
			testing.expect_value(t, request.host, KEYS)
			testing.expect_value(t, request.path, "/v2/operations/job")
		} else {
			testing.expect_value(t, request.host, RESOURCE)
			testing.expect_value(t, request.path, "/v3/operations/job")
		}
		correlated := state
		testing.expect_value(t, poll.observe(&state, true, poll.INTERVAL, "operations/job", true, false), poll.Result.Unknown)
		testing.expect_value(t, poll.observe(&correlated, true, poll.INTERVAL, "operations/job", true, false, true), poll.Result.Complete)
	}
}

@(test)
preview_binds_only_to_real_dispatch :: proc(t: ^testing.T) {
	binding := policy.Binding{"demo", {0 = 1}, .Admin, 7}
	args := spec.Operands{fields = {.Project, .Billing_Account}, project = "p1", billing_account = "b1"}
	storage: wire.Storage
	request, built := admin.build(.Billing_Link, &args, &storage)
	if !testing.expect(t, built) {return}
	key := intent.Key{0 = 1}
	preview := intent.Preview_Context{"snapshot1", "source1", "instance1", "owner1", "step1"}
	plan, signed := intent.sign_preview({0 = 9}, .Billing_Link, binding, preview, {0 = 1}, request, 100, &key)
	if !testing.expect(t, signed) {return}
	testing.expect(t, !intent.verify(&plan, .Billing_Link, binding, {}, request, plan.confirmation, 100, &key))
	one, ok := intent.bind_dispatch(&plan, preview, binding, request, plan.confirmation, "r1", "t1", 100, &key)
	two, changed := intent.bind_dispatch(&plan, preview, binding, request, plan.confirmation, "r1", "t2", 100, &key)
	testing.expect(t, ok && changed && one != two)
	_, expired := intent.bind_dispatch(&plan, preview, binding, request, plan.confirmation, "r1", "t1", 400, &key)
	testing.expect(t, !expired)
	preview.step = "step2"
	_, rebound := intent.bind_dispatch(&plan, preview, binding, request, plan.confirmation, "r1", "t1", 100, &key)
	testing.expect(t, !rebound)
}
