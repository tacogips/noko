#+test
package flowplan

import "core:strings"
import "core:testing"
import ig "../connectors/instagram/spec"
import meta "../connectors/metamarketing/spec"

@(test)
instagram_saved_media_target_keys_preserve_source :: proc(t: ^testing.T) {
	for key in ([]string{"target-account", "account-id", "accountId"}) {
		source, err := strings.concatenate({
			NATIVE_BEGIN, `{"op":"instagram.media.list","version":1,"account":"ir","operands":{"login":"instagram","`,
			key, `":"123","limit":2,"cursor":"next_="}}`, NATIVE_END,
		}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		plan, diagnostic := compile(transmute([]u8)source, nil, context.allocator)
		defer release(&plan)
		if !testing.expect_value(t, diagnostic.code, Code.None) {continue}
		op, native_view, found := native(&plan, 1)
		view, typed := native_view.(Instagram_View)
		read, read_ok := view.operands.(ig.Read)
		testing.expect(t, found && typed && op == .Instagram && view.account == "ir")
		testing.expect(t, read_ok && read.id == .Media_List && read.login == .Instagram)
		testing.expect_value(t, read.selection.values[.Target_Account], "123")
		testing.expect_value(t, read.selection.values[.Limit], "2")
		testing.expect_value(t, read.selection.values[.After], "next_=")

		output: [1024]u8
		n, exported := export_source(&plan, output[:])
		if !testing.expect(t, exported && n == len(source) && string(output[:n]) == source) {continue}
		reopened, reopened_diagnostic := compile(output[:n], nil, context.allocator)
		defer release(&reopened)
		before, sealed := native_social_operands_digest(&plan, 1)
		after, resealed := native_social_operands_digest(&reopened, 1)
		testing.expect(t, reopened_diagnostic.code == .None && sealed && resealed && before == after)
	}
}

@(test)
instagram_saved_media_rejects_missing_login_and_target_synonyms :: proc(t: ^testing.T) {
	for operands in ([]string{
		`{"target-account":"123","limit":2}`,
		`{"account-id":"123","limit":2}`,
		`{"accountId":"123","limit":2}`,
		`{"login":"instagram","target-account":"123","account-id":"123"}`,
		`{"login":"instagram","accountId":"123","target-account":"123"}`,
		`{"login":"instagram","account-id":"123","accountId":"123"}`,
		`{"login":"instagram","accountId":"123","account\u0049d":"123"}`,
		`{"login":"instagram","accountId":123}`,
		`{"login":"instagram","accountID":"123"}`,
		`{"login":"instagram","accountId":"123","after":"next","cursor":"next"}`,
	}) {
		source, err := strings.concatenate({
			NATIVE_BEGIN, `{"op":"instagram.media.list","version":1,"account":"ir","operands":`,
			operands, "}", NATIVE_END,
		}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		plan, d := compile(transmute([]u8)source, nil, context.allocator)
		defer release(&plan)
		testing.expect(t, plan == nil && d.code != .None, operands)
	}
	outside := NATIVE_BEGIN + `{"op":"instagram.account.get","version":1,"account":"ir","operands":{"login":"instagram","accountId":"123"}}` + NATIVE_END
	plan, d := compile(transmute([]u8)string(outside), nil, context.allocator)
	defer release(&plan)
	testing.expect(t, plan == nil && d.code == .Invalid_Value)
}

@(test)
meta_instagram_saved_lookup_keeps_only_canonical_names :: proc(t: ^testing.T) {
	for fixture in ([]struct{canonical, alias, words: string, id: meta.ID}{
		{"ads.campaign.delete", "ads.campaigns.delete", "ads campaigns delete", .Campaign_Delete},
		{"ads.adset.delete", "ads.ad-sets.delete", "ads ad-sets delete", .Ad_Set_Delete},
		{"ads.ad.delete", "ads.ads.delete", "ads ads delete", .Ad_Delete},
		{"ads.adcreative.delete", "ads.ad-creatives.delete", "ads ad-creatives delete", .Creative_Delete},
		{"generic.delete", "graph.delete", "graph delete", .Generic_Delete},
	}) {
		row := native_social_local_lookup(.Meta_Marketing, fixture.canonical)
		testing.expect(t, row == (Social_Row{u16(fixture.id), fixture.canonical, .Required}))
		testing.expect(t, native_social_row(.Meta_Marketing, u16(fixture.id)) == row)
		testing.expect(t, native_social_local_lookup(.Meta_Marketing, fixture.alias) == {})
		testing.expect(t, native_social_local_lookup(.Meta_Marketing, fixture.words) == {})
	}
	testing.expect(t, native_social_lookup("instagram.upload") == (Social_Row{41, "upload", .Required}))
	testing.expect(t, native_social_lookup("instagram.publish.upload") == {})
	testing.expect(t, native_social_local_lookup(.Instagram, "publish upload") == {})
}

@(test)
metamarketing_saved_plan_review_cannot_lower :: proc(t: ^testing.T) {
	testing.expect(t, metamarketing_workflow_lookup("plan.reconcile") == {})
	testing.expect(t, metamarketing_workflow_row(.Plan_Reconcile) == {})
	testing.expect(t, native_social_row(.Meta_Marketing, 30) == {})
	testing.expect(t, native_social_lookup("meta-marketing.plan.reconcile") == {})
	for name in ([]string{"plan.reconcile", "plan reconcile"}) {
		source, err := strings.concatenate({
			NATIVE_BEGIN, `{"op":"meta-marketing.`, name, `","version":1,"account":"fw","operands":`,
			`{"targetAccount":"act_123","apiVersion":"v25.0","input":{"path":"p.json","length":19,"sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}`,
			"}", NATIVE_END,
		}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		plan, d := compile(transmute([]u8)source, nil, context.allocator)
		defer release(&plan)
		testing.expect(t, plan == nil && d.code != .None)
	}
	view := Native_View(Meta_Marketing_View{version = 1, operation = .Plan_Reconcile, account = "fw"})
	testing.expect(t, !native_social_matches(.Meta_Marketing, view))
}
