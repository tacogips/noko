#+test
package flowplan

import "core:mem"
import "core:strings"
import "core:testing"
import x "../connectors/x/spec"

@(private = "file")
SOCIAL_TEST_EFFECT :: `{"op":"tiktok-business.campaigns.status.update","version":1,"account":"bw","operands":{"advertiserId":"123","resourceId":"456","resourceFamily":"MANUAL","status":"DISABLE"}}`

@(test)
native_social_saved_arm_owns_operands_and_round_trips :: proc(t: ^testing.T) {
	source, err := strings.clone(NATIVE_BEGIN + SOCIAL_TEST_EFFECT + NATIVE_END)
	if !testing.expect(t, err == nil) {return}
	defer delete(source)
	plan, diagnostic := compile(transmute([]u8)source, nil, context.allocator)
	defer release(&plan)
	if !testing.expect_value(t, diagnostic.code, Code.None) {return}
	mem.zero_slice(transmute([]u8)source)
	op, view, ok := native(&plan, 1)
	tag, version, operation, account := native_social_identity(view)
	row := native_social_row(tag, operation)
	_, exact_arm := view.(TikTok_Business_View)
	commitment, sealed := native_social_operands_digest(&plan, 1)
	testing.expect(t, ok && exact_arm && op == .TikTok_Business && tag == op && version == 1 &&
	               account == "bw" && row.name == "campaigns.status.update" && row.approval == .Required && sealed && commitment != {})
	testing.expect(t, !native_social_matches(.X, view) && !native_social_matches(.TikTok_Business, X_View{}))
	dst := transmute([]u8)source
	n, exported := export_source(&plan, dst)
	if !testing.expect(t, exported && n == len(dst)) {return}
	reopened, d := compile(dst, nil, context.allocator)
	defer release(&reopened)
	again, checked := native_social_operands_digest(&reopened, 1)
	testing.expect(t, d.code == .None && checked && again == commitment)
}

@(test)
native_social_saved_schema_refuses_duplicate_unknown_and_reused_sources :: proc(t: ^testing.T) {
	for fixture in ([]struct{native: string, want: Code}{
		{`{"op":"tiktok-business.CAMPAIGNS.status.update","version":1,"account":"bw","operands":{}}`, .Unsupported},
		{`{"op":"tiktok-business.campaigns.status.update","version":2,"account":"bw","operands":{}}`, .Invalid_Value},
		{`{"op":"tiktok-business.campaigns.status.update","version":1,"account":"bw","operands":{"outer":[{"status":"DISABLE","st\u0061tus":"ENABLE"}]}}`, .Duplicate_Key},
		{`{"op":"tiktok-business.campaigns.status.update","version":1,"account":"bw","operands":{"advertiserId":"123","resourceId":"456","resourceFamily":"MANUAL","status":"DISABLE","confirm":"override"}}`, .Invalid_Value},
		{`{"op":"tiktok-business.campaigns.status.update","version":1,"account":"bw","operands":{"advertiserId":{"param":"account"},"resourceId":"456","resourceFamily":"MANUAL","status":"DISABLE"}}`, .Invalid_Value},
	}) {
		source, err := strings.concatenate({NATIVE_BEGIN, fixture.native, NATIVE_END}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		plan, d := compile(transmute([]u8)source, nil, context.allocator)
		defer release(&plan)
		testing.expect(t, plan == nil && d.code == fixture.want)
	}
	reused := NATIVE_BEGIN + SOCIAL_TEST_EFFECT +
		`}],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"},{"id":"again","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}},{"fromStepId":"p","target":{"kind":"local","toStepId":"again"}}]}`
	plan, d := compile(transmute([]u8)string(reused), nil, context.allocator)
	defer release(&plan)
	testing.expect(t, plan == nil && d.code == .Unsupported)
}

@(test)
native_social_saved_compile_releases_each_failed_allocation :: proc(t: ^testing.T) {
	source := NATIVE_BEGIN + SOCIAL_TEST_EFFECT + NATIVE_END
	audit: Compile_Allocation_Audit
	a := mem.Allocator{procedure = compile_audit_allocator, data = &audit}
	plan, d := compile(transmute([]u8)string(source), nil, a)
	if !testing.expect(t, plan != nil && d.code == .None) {
		release(&plan)
		return
	}
	release(&plan)
	testing.expect(t, audit.live == 0 && audit.attempts >= 5)
	for n in 1..=audit.attempts {
		fault := Compile_Allocation_Audit{fail_at = n}
		check := mem.Allocator{procedure = compile_audit_allocator, data = &fault}
		refused, reason := compile(transmute([]u8)string(source), nil, check)
		defer release(&refused)
		testing.expect(t, refused == nil && reason.code == .Out_Of_Memory && fault.live == 0)
	}
}

@(test)
native_x_saved_post_ids_borrow_owned_plan_storage :: proc(t: ^testing.T) {
	source, err := strings.clone(NATIVE_BEGIN +
		`{"op":"x.posts","version":1,"account":"xr","operands":{"ids":["123","456"],"select":"id,text"}}` + NATIVE_END)
	if !testing.expect(t, err == nil) {return}
	defer delete(source)
	plan, diagnostic := compile(transmute([]u8)source, nil, context.allocator)
	defer release(&plan)
	if !testing.expect_value(t, diagnostic.code, Code.None) {return}
	mem.zero_slice(transmute([]u8)source)
	op, view, found := native(&plan, 1)
	typed, matches := view.(X_View)
	if !testing.expect(t, found && matches && op == .X) {return}
	ids, selected := x.value(&typed.operands, "ids").([]string)
	testing.expect(t, selected && len(ids) == 2 && ids[0] == "123" && ids[1] == "456")
	testing.expect(t, typed.operands.select_fields.count == 2 && typed.operands.select_fields.fields[1] == "text")
}

@(test)
native_x_saved_local_and_media_keep_owned_literal_values :: proc(t: ^testing.T) {
	fixtures := [?]struct {source: string, id: x.ID, approval: bool}{
		{`{"op":"x.digest","version":1,"account":"xr","operands":{"input":{"operation":"no-digest-output","upstream":[]},"select":"payload"}}`, .digest, false},
		{`{"op":"x.collect","version":1,"account":"xr","operands":{"input":{"options":{"mode":"lookup","ids":["42"]},"userCache":true},"select":"payload"}}`, .collect, true},
		{`{"op":"x.update_stream_rules","version":1,"account":"xw","operands":{"origin":"api.twitter.com","credential":"oauth1","addJSON":"[]","dryRun":true,"select":{"summary":{"valid":true}}}}`, .update_stream_rules, false},
		{`{"op":"x.create_post","version":1,"account":"xw","operands":{"text":"fixture","attachments":[{"kind":"image","filePath":{"path":"/fixture/p.png","length":97,"sha256":"0900000000000000000000000000000000000000000000000000000000000000"}}],"select":"id"}}`, .create_post, true},
	}
	for row in fixtures {
		source, err := strings.concatenate({NATIVE_BEGIN, row.source, NATIVE_END})
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		plan, d := compile(transmute([]u8)source, nil, context.allocator)
		defer release(&plan)
		if !testing.expect(t, d.code == .None && plan != nil) {continue}
		mem.zero_slice(transmute([]u8)source)
		op, view, found := native(&plan, 1)
		v, typed := view.(X_View)
		if !testing.expect(t, op == .X && found && typed && v.operation == row.id) {continue}
		testing.expect_value(t, x.needs_approval(&v.operands), row.approval)
		#partial switch row.id {
		case .digest:
			input, present := v.operands.local.source.(x.Inline_Local_Input)
			testing.expect(t, present && strings.contains(string(input), "no-digest-output"))
		case .create_post:
			testing.expect(t, len(v.operands.attachments) == 1 &&
				v.operands.attachments[0].ref.path == "/fixture/p.png" && v.operands.attachments[0].ref.length == 97)
		case .update_stream_rules:
			testing.expect(t, v.choices.has_credential && v.choices.origin == .Twitter &&
				x.primary_right(&v.operands) == x.secondary_right(.Rules_Validate))
		}
	}
}
