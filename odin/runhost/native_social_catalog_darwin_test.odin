#+build darwin
#+test
package runhost

import "base:intrinsics"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import ig "../connectors/instagram/spec"
import meta "../connectors/metamarketing/spec"
import fp "../flowplan"
import fr "../flowrun"

@(private = "file")
SOCIAL_TOKEN :: "01010101010101010101010101010101/social/3"
@(private = "file")
SOCIAL_READ :: "tiktok-business.campaigns.list@br"
@(private = "file")
SOCIAL_WRITE :: "tiktok-business.campaigns.status.update@bw"
@(private = "file")
SOCIAL_OUTPUT :: `{"requestId":"synthetic","data":{"campaignId":"456"}}`

@(private = "file")
Social_Catalog_Fixture :: struct {
	selection: Catalog_Selected,
	begins, checks, closes, result_syncs: int,
	revoke_after_sync: bool,
}

@(private = "file")
social_fixture_host :: proc(f: ^Social_Catalog_Fixture) -> Catalog_Host {
	return {
		ctx = f,
		begin = proc(ctx: rawptr, out: ^Catalog_Selected) -> Catalog_Status {
			v := (^Social_Catalog_Fixture)(ctx)
			v.begins += 1
			out^ = v.selection
			return .Ok
		},
		revalidate = proc(ctx: rawptr) -> Catalog_Status {
			(^Social_Catalog_Fixture)(ctx).checks += 1
			return .Ok
		},
		release = proc(ctx: rawptr) -> bool {
			(^Social_Catalog_Fixture)(ctx).closes += 1
			return true
		},
	}
}

// Only this test uses the fixture counters. The worker and coordinator
// share them through atomic access, and Execute joins before the next case.
@(private = "file")
social_fixture_wires: int
@(private = "file")
social_fixture_generation: u8
@(private = "file")
social_fixture_uncertain: bool

@(private = "file")
social_fixture_hooks :: proc() -> Social_Workflow_Adapters {
	return {tiktokbusiness = {
		preview = proc(_: fp.TikTok_Business_View, _: ^TikTok_Business_Grant, _: Native_Connector_Preview) -> int {
			return 0
		},
		bind = proc(v: fp.TikTok_Business_View, g: ^TikTok_Business_Grant,
		            preview: Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
			if v.account != g.account || preview.step != "selected" || preview.snapshot.id != "social" ||
			   preview.snapshot.sequence != 3 {return {}, false}
			if fresh && g.approval.apply != "" && sync.atomic_load(&social_fixture_wires) != 0 {return {}, false}
			binding, ok := native_social_preview_commitment(.TikTok_Business, preview)
			binding[0] ~= sync.atomic_load(&social_fixture_generation)
			return binding, ok
		},
		run = proc(d: ^Native_Dispatch, out: []u8, _: mem.Allocator) -> (int, Native_Result) {
			authority, valid := native_social_launch_commitment(d)
			if !valid || authority == {} || d.connector.ticket.step != 1 || !d.live(d.live_ctx) {return 0, .Refused}
			intrinsics.atomic_add(&social_fixture_wires, 1)
			if sync.atomic_load(&social_fixture_uncertain) {return 0, .Lost}
			return copy(out, SOCIAL_OUTPUT), .Ok
		},
	}}
}

@(test)
native_social_selectors_refuse_mixed_and_surplus_argv :: proc(t: ^testing.T) {
	prefix := []string{"--store", "/private/synthetic", "--run-id", "27", "--catalog-snapshot", SOCIAL_TOKEN}
	for fixture in ([]struct{tail: []string, allowed: bool}{
		{{"--authorize-launch", "--connector-grant", SOCIAL_READ}, true},
		{{"--connector-grant", SOCIAL_READ}, false},
		{{"--authorize-launch", "--connector-grant", "tiktok-business.campaigns.list@br@other"}, false},
		{{"--authorize-launch", "--connector-grant", "tiktok-business.Campaigns.list@br"}, false},
		{{"--authorize-launch", "--connector-grant", SOCIAL_READ, "--connector-apply", SERVICE_TEST_ID}, false},
		{{"--authorize-launch", "--connector-grant", SOCIAL_READ, "--connector-confirm-status", "DISABLE"}, false},
		{{"--authorize-launch", "--connector-grant", SOCIAL_READ, "--connector-paid-send"}, false},
		{{"--authorize-launch", "--connector-grant", SOCIAL_READ, "--storage-grant", "objects.get"}, false},
		{{"--authorize-launch", "--connector-grant", SOCIAL_READ, "--param", "p=value"}, false},
		{{"--authorize-launch", "--connector-grant", SOCIAL_READ, "--connector-read-grant", "/a", "--connector-read-grant", "/a"}, false},
		{{"--authorize-launch", "--connector-grant", SOCIAL_READ, "--connector-read-grant", "/a/../b"}, false},
		{{"--authorize-launch", "--connector-grant", SOCIAL_READ, "--connector-related-grant", "campaigns.list@br"}, false},
		{{"--authorize-launch", "--connector-grant", SOCIAL_WRITE, "--connector-apply", SERVICE_TEST_ID,
		  "--connector-confirm", SERVICE_TEST_CONFIRM, "--connector-confirm-status", "DISABLE"}, true},
	}) {
		args: [32]string
		n := copy(args[:], prefix)
		n += copy(args[n:], fixture.tail)
		req, parsed := parse_request("run", args[:n])
		testing.expect(t, (parsed == .Ok) == fixture.allowed)
		if fixture.allowed {testing.expect(t, validate_request(req))}
	}

	for count in SOCIAL_MAX_FILE_GRANTS..=SOCIAL_MAX_FILE_GRANTS+1 {
		paths := [?]string{"/a", "/b", "/c", "/d", "/e", "/f", "/g", "/h",
		                   "/i", "/j", "/k", "/l", "/m", "/n", "/o", "/p", "/q"}
		args: [48]string
		n := copy(args[:], prefix)
		n += copy(args[n:], []string{"--authorize-launch", "--connector-grant", SOCIAL_READ})
		for path in paths[:count] {
			args[n], args[n+1] = "--connector-read-grant", path
			n += 2
		}
		req, parsed := parse_request("run", args[:n])
		testing.expect(t, (parsed == .Ok) == (count == SOCIAL_MAX_FILE_GRANTS))
		if parsed == .Ok {
			// A typed caller cannot hide surplus rights past the count.
			req.native.social.read.count = 0
			testing.expect(t, !validate_request(req))
		}
	}
}

@(test)
native_social_catalog_dispatch_resume_and_lost_reply :: proc(t: ^testing.T) {
	for scenario in ([]struct{native, selector: string, effect, uncertain, revoke: bool}{
		{`{"op":"tiktok-business.campaigns.list","version":1,"account":"br","operands":{"advertiserId":"123","ids":["456"]}}`, SOCIAL_READ, false, false, false},
		{`{"op":"tiktok-business.campaigns.status.update","version":1,"account":"bw","operands":{"advertiserId":"123","resourceId":"456","resourceFamily":"MANUAL","status":"DISABLE"}}`, SOCIAL_WRITE, true, false, false},
		{`{"op":"tiktok-business.campaigns.status.update","version":1,"account":"bw","operands":{"advertiserId":"123","resourceId":"456","resourceFamily":"MANUAL","status":"DISABLE"}}`, SOCIAL_WRITE, true, true, false},
		{`{"op":"tiktok-business.campaigns.status.update","version":1,"account":"bw","operands":{"advertiserId":"123","resourceId":"456","resourceFamily":"MANUAL","status":"DISABLE"}}`, SOCIAL_WRITE, true, false, true},
	}) {
		sync.atomic_store(&social_fixture_wires, 0)
		sync.atomic_store(&social_fixture_generation, 0)
		sync.atomic_store(&social_fixture_uncertain, scenario.uncertain)
		tmpl: [posix.PATH_MAX+1]u8
		store := fixture_store(t, &tmpl, "/rh-socflow-XXXXXX")
		if !testing.expect(t, store != "") {return}
		defer if os.exists(store) {testing.expect(t, os.remove_all(store) == nil)}
		source, err := strings.concatenate({
			`{"format":"noko-plan-2","id":"social","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"provider","kind":"native","native":`,
			scenario.native,
			`}],"steps":[{"id":"start","nodeId":"seed"},{"id":"selected","nodeId":"provider"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"selected"}}]}`,
		}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		input := transmute([]u8)source
		ad, diagnostic := admit_catalog_source(input, {}, false, true, context.allocator)
		defer admitted_release(&ad)
		if !testing.expect_value(t, diagnostic, "") {return}
		coord, valid := catalog_token_parse(SOCIAL_TOKEN)
		if !testing.expect(t, valid) {return}
		f := Social_Catalog_Fixture{selection = {coord, input, ad.revision, ad.instance}, revoke_after_sync = scenario.revoke}
		cat := social_fixture_host(&f)
		hooks := social_fixture_hooks()
		// lifetime: execute_catalog and execute release the catalog borrow and
		// physically join before these callback records go out of scope.
		platform := Platform{
			ctx = &f,
			barrier = proc(ctx: rawptr, point: Barrier_Point) {
				if point != .After_Result_Sync {return}
				f := (^Social_Catalog_Fixture)(ctx)
				f.result_syncs += 1
				if f.revoke_after_sync {sync.atomic_store(&social_fixture_generation, 1)}
			},
			write = proc(_: rawptr, _: fr.Stream, _: string) -> bool {return true},
			arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
			wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
			public_native = {version = fp.PUBLIC_NATIVE_VERSION, services = native_social_adapter(&hooks),
			                 cancel = proc(_: rawptr, _: ^Native_Cancel) {}},
		}
		preview, op, view, selected := native_service_preview(&ad.handle, coord, 1)
		if !testing.expect(t, selected && op == .TikTok_Business && preview.operands != {}) {return}
		if scenario.effect {
			preview_req, parsed := native_social_preview_request(op, {"campaigns.status.update", "--plan", "--snapshot", SOCIAL_TOKEN,
				"--step", "selected", "--account", "bw", "--grant", "campaigns.status.update"})
			if !testing.expect(t, parsed) {return}
			testing.expect_value(t, native_social_hooks_preview(&hooks, op, view, &preview_req.grant, preview), 0)
			wrong_preview := preview
			wrong_preview.operands = {}
			testing.expect_value(t, native_social_hooks_preview(&hooks, op, view, &preview_req.grant, wrong_preview), 3)
		}

		args: [24]string
		n := copy(args[:], []string{"--store", store, "--run-id", "27", "--authorize-launch", "--connector-grant", scenario.selector})
		if scenario.effect {
			n += copy(args[n:], []string{"--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM,
			                           "--connector-confirm-status", "DISABLE"})
		}
		args[n], args[n+1] = "--catalog-snapshot", SOCIAL_TOKEN
		run, parsed := parse_request("run", args[:n+2])
		resume, reopen := parse_request("resume", args[:n])
		if !testing.expect(t, parsed == .Ok && reopen == .Ok) {return}
		grant, allowed := native_selectors(run.native)
		if !testing.expect(t, allowed) {return}
		out: Report
		wrong_arm := Service_Grant(X_Grant{})
		_, matched := native_social_hooks_bind(&hooks, op, view, &wrong_arm, preview, true)
		testing.expect(t, !matched)
		missing := hooks
		missing.tiktokbusiness.run = nil
		_, installed := native_social_hooks_bind(&missing, op, view, &grant.service, preview, true)
		testing.expect(t, !installed)
		if scenario.effect {
			wrong := run
			wrong.native.assertions.status = "ENABLE"
			testing.expect_value(t, execute_catalog(wrong, &cat, platform, context.allocator, &out), 1)
			testing.expect(t, report_code(&out) == "denied" && sync.atomic_load(&social_fixture_wires) == 0)
		}

		_ = execute_catalog(run, &cat, platform, context.allocator, &out)
		if !testing.expect(t, sync.atomic_load(&social_fixture_wires) == 1 && f.begins == f.closes) {return}
		success := !scenario.uncertain && !scenario.revoke
		if scenario.revoke {
			testing.expect_value(t, f.result_syncs, 1)
			sync.atomic_store(&social_fixture_generation, 0)
		}
		if success {
			if !testing.expect(t, out.kind == .View_Report && out.view.terminal.cause == .Succeeded && out.view.receipt_count == 2) {return}
			testing.expect(t, out.view.receipts[1].output.hash == sha256(transmute([]u8)string(SOCIAL_OUTPUT)))
		}
		bare := resume
		bare.native = {}
		testing.expect_value(t, execute(bare, platform, context.allocator, &out), 1)
		testing.expect_value(t, report_code(&out), "denied")
		for _ in 0..<2 {
			_ = execute(resume, platform, context.allocator, &out)
			if success {
				testing.expect(t, out.kind == .View_Report && out.view.terminal.cause == .Succeeded && out.view.receipt_count == 2)
			} else {
				testing.expect(t, out.kind != .View_Report || !out.view.has_terminal || out.view.terminal.cause != .Succeeded)
				if out.kind == .View_Report && out.view.receipt_count >= 2 {
					testing.expect_value(t, out.view.receipts[1].output.size, 0)
				}
			}
			testing.expect_value(t, sync.atomic_load(&social_fixture_wires), 1)
		}
		sync.atomic_store(&social_fixture_generation, 1)
		testing.expect_value(t, execute(resume, platform, context.allocator, &out), 1)
		testing.expect_value(t, report_code(&out), "denied")
		sync.atomic_store(&social_fixture_generation, 0)
		if success {
			moved, move_err := strings.concatenate({store, "-moved"}, context.allocator)
			if !testing.expect(t, move_err == nil) {return}
			defer delete(moved)
			if !testing.expect(t, os.rename(store, moved) == nil) {return}
			defer testing.expect(t, os.remove_all(moved) == nil)
			resume.root = moved
			testing.expect_value(t, execute(resume, platform, context.allocator, &out), 1)
			testing.expect_value(t, report_code(&out), "denied")
		}
		testing.expect_value(t, sync.atomic_load(&social_fixture_wires), 1)
	}
}

@(test)
native_social_all_family_selectors_use_the_closed_arm :: proc(t: ^testing.T) {
	for fixture in ([]struct{selector: string, op: fp.Native_Op}{
		{"x.account_me@xr", .X},
		{"youtube.videos@yr", .YouTube},
		{"thread.me@tr", .Thread},
		{"instagram.media.list@ir", .Instagram},
		{SOCIAL_READ, .TikTok_Business},
		{"google-marketing.google-ads.agency-search@mr", .Google_Marketing},
		{"google-analytics.ga_account@ar", .Google_Analytics},
		{"meta-marketing.ads.campaigns.list@fr", .Meta_Marketing},
	}) {
		req, parsed := parse_request("run", {"--store", "/private/synthetic", "--run-id", "23", "--catalog-snapshot", SOCIAL_TOKEN,
			"--authorize-launch", "--connector-grant", fixture.selector})
		if !testing.expect(t, parsed == .Ok) {continue}
		grant, ok := native_selectors(req.native)
		social := social_grant_view(&grant.service)
		testing.expect(t, ok && social.op == fixture.op && social.id != 0 && native_service_only(&grant))
		testing.expect(t, !native_service_grant_matches(&grant.service, fixture.op, fp.Public_Page_View{}))
	}
}

@(test)
native_social_file_grants_follow_the_selected_family_root :: proc(t: ^testing.T) {
	for fixture in ([]struct{selector, path: string, effect, allowed: bool}{
		{"meta-marketing.plan.apply@mw", "plans/paused.json", true, true},
		{"meta-marketing.plan.apply@mw", "../paused.json", true, false},
		{"meta-marketing.plan.apply@mw", "/elsewhere/paused.json", true, false},
		{"instagram.moderate.reply@iw", "reply.json", true, true},
		{"instagram.moderate.reply@iw", "input/../reply.json", true, false},
		{"youtube.collect@yr", "batch.json", false, true},
		{"tiktok-business.reports.integrated@br", "reports/query.json", false, true},
		{"tiktok-business.campaigns.list@br", "reports/query.json", false, false},
	}) {
		args: [20]string
		n := copy(args[:], []string{"--store", "/private/synthetic", "--run-id", "29", "--catalog-snapshot", SOCIAL_TOKEN,
			"--authorize-launch", "--connector-grant", fixture.selector, "--connector-read-grant", fixture.path})
		if fixture.effect {
			n += copy(args[n:], []string{"--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM})
		}
		req, status := parse_request("run", args[:n])
		testing.expect(t, (status == .Ok) == fixture.allowed)
		if fixture.allowed {testing.expect(t, validate_request(req))}
	}
}

@(test)
native_meta_saved_review_refuses_selectors_and_forged_dispatch :: proc(t: ^testing.T) {
	snapshot, parsed := catalog_token_parse(SOCIAL_TOKEN)
	if !testing.expect(t, parsed) {return}
	preview := Native_Connector_Preview{snapshot = snapshot, step = "selected", step_index = 1,
		source = {0 = 1}, instance = {0 = 2}, operands = {0 = 3}}
	for fixture in ([]struct{operation: string, id: meta.ID}{
		{"ads.campaign.delete", .Campaign_Delete}, {"ads.adset.delete", .Ad_Set_Delete},
		{"ads.ad.delete", .Ad_Delete}, {"ads.adcreative.delete", .Creative_Delete}, {"generic.delete", .Generic_Delete},
	}) {
		req, accepted := native_social_preview_request(.Meta_Marketing, {fixture.operation,
			"--account", "fw", "--grant", fixture.operation, "--plan", "--snapshot", SOCIAL_TOKEN, "--step", "selected"})
		grant, typed := req.grant.(Meta_Marketing_Grant)
		testing.expect(t, accepted && typed && grant.operation == fixture.id && grant.account == "fw")
	}
	for operation in ([]string{"plan.reconcile", "plan reconcile", "ads.campaigns.delete", "ads.ad-sets.delete",
		"ads.ads.delete", "ads.ad-creatives.delete", "graph.delete"}) {
		selector, err := strings.concatenate({"meta-marketing.", operation, "@fw"}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(selector)
		for verb in ([]string{"run", "resume"}) {
			_, status := parse_request(verb, {"--store", "/private/synthetic", "--run-id", "29",
				"--authorize-launch", "--connector-grant", selector, "--connector-apply", SERVICE_TEST_ID,
				"--connector-confirm", SERVICE_TEST_CONFIRM})
			testing.expect(t, status != .Ok, selector)
		}
		_, accepted := native_social_preview_request(.Meta_Marketing, {operation, "--account", "fw", "--grant", operation,
			"--plan", "--snapshot", SOCIAL_TOKEN, "--step", "selected"})
		testing.expect(t, !accepted, selector)
	}

	// Sentinel callbacks make it observable if any forged case reaches an adapter.
	hooks := Social_Workflow_Adapters{metamarketing = {
		preview = proc(_: fp.Meta_Marketing_View, _: ^Meta_Marketing_Grant, _: Native_Connector_Preview) -> int {return 17},
		bind = proc(_: fp.Meta_Marketing_View, _: ^Meta_Marketing_Grant, _: Native_Connector_Preview, _: bool) -> ([32]u8, bool) {
			return {0 = 1}, true
		},
		run = proc(_: ^Native_Dispatch, out: []u8, _: mem.Allocator) -> (int, Native_Result) {
			out[0] = 'x'
			return 1, .Ok
		},
	}}
	view := fp.Meta_Marketing_View{version = 1, account = "fw", operation = .Campaign_Delete, operands = meta.Delete{id = "123"}}
	approval := Social_Approval{apply = SERVICE_TEST_ID, confirm = SERVICE_TEST_CONFIRM, assertions = {id = "123"}}
	service := Meta_Marketing_Grant{account = "fw", operation = .Campaign_Delete, approval = approval}
	grant := Native_Grant{service = service}
	cancel: Native_Cancel
	work := Native_Dispatch{
		op = .Meta_Marketing, view = view, grant = &grant,
		started = time.tick_now(), deadline = time.tick_now(),
		live_ctx = &cancel, cancel = &cancel, binding = {0 = 1}, service_binding = {0 = 1},
		live = proc(_: rawptr) -> bool {return true},
		active = proc(_: rawptr) -> bool {return true},
		connector = {preview = preview, policy = {0 = 4}, device = 5, inode = 6, ticket = {run_id = 29, serial = 1, step = 1}},
	}
	out: [16]u8
	n, result := native_social_hooks_run(&hooks, &work, out[:], context.allocator)
	if !testing.expect(t, n == 1 && result == .Ok && out[0] == 'x') {return}
	for operand in ([]meta.Operands{nil, view.operands, meta.Read{api_version = "v25.0", path = "act_123/campaigns"},
		meta.Write{target_account = "act_123", api_version = "v25.0", input = {path = "p.json", length = 19, sha256 = {0 = 1}}},
		meta.Offline{target_account = "act_123", path = "act_123/campaigns"}}) {
		forged := view
		forged.operation, forged.operands = .Plan_Reconcile, operand
		review := Meta_Marketing_Grant{account = "fw", operation = .Plan_Reconcile}
		preview_grant := Service_Grant(review)
		testing.expect(t, !metamarketing_workflow_rights(forged, &review, true))
		testing.expect_value(t, native_social_hooks_preview(&hooks, .Meta_Marketing, forged, &preview_grant, preview), 3)
		review.approval = approval
		review.rights = {reader_account = "fr", reader_grant = "graph.get", related_count = 1, related = {0 = {operation = "plan.apply", account = "fw"}},
			read = {count = 1, paths = {0 = "p.json"}}}
		testing.expect(t, !metamarketing_workflow_rights(forged, &review, false))
		for arm in ([]Service_Grant{review, service, Instagram_Grant{operation = .OEmbed, account = "fw"}}) {
			grant.service, work.view = arm, forged
			out = {}
			id, bound := native_social_hooks_bind(&hooks, .Meta_Marketing, forged, &grant.service, preview, false)
			n, result = native_social_hooks_run(&hooks, &work, out[:], context.allocator)
			testing.expect(t, !bound && id == {} && !native_service_dispatch_valid(&work))
			testing.expect(t, n == 0 && result == .Refused && out == {})
		}
	}
}

@(test)
native_instagram_saved_upload_keeps_exact_predecessor_status_right :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-2","id":"social","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"provider","kind":"native","native":{"op":"instagram.upload","version":1,"account":"iw","operands":{"login":"facebook","target-account":"123","input":{"path":"video","length":8,"sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"},"creation-id":"456","uri":"https://rupload.facebook.com/ig-api-upload/v26.0/456","offset":3,"predecessor":"12121212121212121212121212121212","upload-account":"up"}}}],"steps":[{"id":"start","nodeId":"seed"},{"id":"selected","nodeId":"provider"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"selected"}}]}`
	plan, diagnostic := fp.compile(transmute([]u8)string(source), nil, context.allocator)
	defer fp.release(&plan)
	if !testing.expect(t, diagnostic.code == .None) {return}
	op, view, found := fp.native(&plan, 1)
	if !testing.expect(t, found && op == .Instagram) {return}
	preview, parsed := native_social_preview_request(op, {"upload", "--plan", "--account", "iw", "--grant", "upload",
		"--snapshot", SOCIAL_TOKEN, "--step", "selected", "--read-grant", "video", "--reader-account", "iw", "--reader-grant", "upload"})
	testing.expect(t, parsed && native_social_grant_matches(&preview.grant, op, view, true))
	for selector in ([]string{"instagram.upload@iw", "instagram.publish.upload@iw", "instagram.publish upload@iw"}) {
		req, status := parse_request("run", {"--store", "/private/synthetic", "--run-id", "29",
			"--catalog-snapshot", SOCIAL_TOKEN, "--authorize-launch", "--connector-grant", selector,
			"--connector-read-grant", "video", "--connector-reader-account", "iw", "--connector-reader-grant", "upload",
			"--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM, "--connector-yes"})
		if !testing.expect(t, (status == .Ok) == (selector == "instagram.upload@iw")) {continue}
		if status != .Ok {continue}
		grant, selected := native_selectors(req.native)
		testing.expect(t, selected && native_social_grant_matches(&grant.service, op, view, false))
		rights := grant.service.(Instagram_Grant)
		surplus := rights
		surplus.rights.related_count, surplus.rights.related[0] = 1, {"upload", "iw"}
		bad_predecessor := rights
		bad_predecessor.rights.reader_grant = "publish.upload"
		without_yes := rights
		without_yes.approval.assertions.yes = false
		for denied in ([]Service_Grant{
			surplus,
			bad_predecessor,
			without_yes,
			Instagram_Grant{operation = .Upload, account = "iw", approval = rights.approval},
			Instagram_Grant{operation = .Upload, account = "other", rights = rights.rights, approval = rights.approval},
			Instagram_Grant{operation = .Publish, account = "iw", rights = rights.rights, approval = rights.approval},
		}) {
			wrong := denied
			testing.expect(t, !native_social_grant_matches(&wrong, op, view, false))
		}
		forged := view.(fp.Instagram_View)
		forged.version = ig.VERSION + 1
		testing.expect(t, !native_social_grant_matches(&grant.service, op, forged, false))
	}
}

@(private = "file")
meta_instagram_saved_dispatches: int
@(private = "file")
meta_instagram_saved_lost: bool

@(private = "file")
meta_instagram_saved_offline_run :: proc(d: ^Native_Dispatch, out: []u8, _: mem.Allocator) -> (int, Native_Result) {
	seal, sealed := native_social_launch_commitment(d)
	if !sealed || seal == {} || !d.live(d.live_ctx) || d.connector.preview.step != "selected" {return 0, .Refused}
	intrinsics.atomic_add(&meta_instagram_saved_dispatches, 1)
	if sync.atomic_load(&meta_instagram_saved_lost) {return 0, .Lost}
	return copy(out, SOCIAL_OUTPUT), .Ok
}

@(test)
native_meta_instagram_saved_dispatch_and_resume_offline :: proc(t: ^testing.T) {
	hooks := Social_Workflow_Adapters{
		instagram = {
			preview = proc(_: fp.Instagram_View, _: ^Instagram_Grant, _: Native_Connector_Preview) -> int {return 0},
			bind = proc(_: fp.Instagram_View, g: ^Instagram_Grant, p: Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
				if fresh && g.approval.apply != "" && sync.atomic_load(&meta_instagram_saved_dispatches) != 0 {return {}, false}
				return native_social_preview_commitment(.Instagram, p)
			},
			run = meta_instagram_saved_offline_run,
		},
		metamarketing = {
			preview = proc(_: fp.Meta_Marketing_View, _: ^Meta_Marketing_Grant, _: Native_Connector_Preview) -> int {return 0},
			bind = proc(_: fp.Meta_Marketing_View, g: ^Meta_Marketing_Grant, p: Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
				if fresh && g.approval.apply != "" && sync.atomic_load(&meta_instagram_saved_dispatches) != 0 {return {}, false}
				return native_social_preview_commitment(.Meta_Marketing, p)
			},
			run = meta_instagram_saved_offline_run,
		},
	}
	for fixture in ([]struct{op: fp.Native_Op, source, selector, wrong: string, rights: []string, effect, lost: bool}{
		{.Instagram, `{"op":"instagram.media.list","version":1,"account":"ir","operands":{"login":"instagram","accountId":"123","limit":2}}`,
		 "instagram.media.list@ir", "instagram.media.list@other", nil, false, false},
		{.Instagram, `{"op":"instagram.webhooks.decode","version":1,"account":"iv","operands":{"login":"facebook","target-account":"123","input":{"path":"hook.json","length":8,"sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"},"signature":"sha256=0000000000000000000000000000000000000000000000000000000000000000"}}`,
		 "instagram.webhooks.decode@iv", "instagram.webhooks.decode@other", {"--connector-body-grant", "hook.json"}, false, false},
		{.Instagram, `{"op":"instagram.subscriptions.subscribe","version":1,"account":"iw","operands":{"login":"facebook","target-account":"123","fields":["comments","story_insights"]}}`,
		 "instagram.subscriptions.subscribe@iw", "instagram.subscriptions.delete@iw", {"--connector-yes"}, true, true},
		{.Instagram, `{"op":"instagram.upload","version":1,"account":"iw","operands":{"login":"facebook","target-account":"123","input":{"path":"video","length":8,"sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"},"creation-id":"456","uri":"https://rupload.facebook.com/ig-api-upload/v26.0/456","offset":3,"predecessor":"12121212121212121212121212121212","upload-account":"up"}}`,
		 "instagram.upload@iw", "instagram.upload@other", {"--connector-yes", "--connector-read-grant", "video",
		  "--connector-reader-account", "iw", "--connector-reader-grant", "upload"}, true, false},
		{.Meta_Marketing, `{"op":"meta-marketing.ads.campaigns.list","version":1,"account":"fr","operands":{"id":"123"}}`,
		 "meta-marketing.ads.campaigns.list@fr", "meta-marketing.ads.campaigns.list@other", nil, false, false},
		{.Meta_Marketing, `{"op":"meta-marketing.plan.apply","version":1,"account":"fw","operands":{"targetAccount":"act_123","apiVersion":"v25.0","input":{"path":"p.json","length":19,"sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}}`,
		 "meta-marketing.plan.apply@fw", "meta-marketing.plan.apply@other",
		 {"--connector-read-grant", "p.json", "--connector-confirm-account", "act_123",
		  "--connector-confirm-path", "act_123/campaigns", "--connector-confirm-status", "PAUSED"}, true, true},
		{.Meta_Marketing, `{"op":"meta-marketing.ads.campaign.delete","version":1,"account":"fw","operands":{"id":"123"}}`,
		 "meta-marketing.ads.campaign.delete@fw", "meta-marketing.ads.ad.delete@fw",
		 {"--connector-confirm-id", "123"}, true, false},
	}) {
		sync.atomic_store(&meta_instagram_saved_dispatches, 0)
		sync.atomic_store(&meta_instagram_saved_lost, fixture.lost)
		tmpl: [posix.PATH_MAX + 1]u8
		store := fixture_store(t, &tmpl, "/rh-meta-ig-XXXXXX")
		if !testing.expect(t, store != "") {return}
		defer testing.expect(t, os.remove_all(store) == nil)
		source, err := strings.concatenate({
			`{"format":"noko-plan-2","id":"social","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"provider","kind":"native","native":`,
			fixture.source,
			`}],"steps":[{"id":"start","nodeId":"seed"},{"id":"selected","nodeId":"provider"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"selected"}}]}`,
		}, context.allocator)
		if !testing.expect(t, err == nil) {return}
		defer delete(source)
		input := transmute([]u8)source
		ad, diagnostic := admit_catalog_source(input, {}, false, true, context.allocator)
		defer admitted_release(&ad)
		if !testing.expect_value(t, diagnostic, "") {return}
		coord, valid := catalog_token_parse(SOCIAL_TOKEN)
		if !testing.expect(t, valid) {return}
		f := Social_Catalog_Fixture{selection = {coord, input, ad.revision, ad.instance}}
		cat := social_fixture_host(&f)
		// lifetime: catalog borrowing and adapter callbacks end before execute returns.
		platform := Platform{
			write = proc(_: rawptr, _: fr.Stream, _: string) -> bool {return true},
			arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
			wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
			public_native = {version = fp.PUBLIC_NATIVE_VERSION, services = native_social_adapter(&hooks),
			                 cancel = proc(_: rawptr, _: ^Native_Cancel) {}},
		}

		preview, op, view, found := native_service_preview(&ad.handle, coord, 1)
		if !testing.expect(t, found && op == fixture.op && preview.operands != {}) {return}
		args: [32]string
		n := copy(args[:], []string{"--store", store, "--run-id", "29", "--authorize-launch", "--connector-grant", fixture.selector})
		n += copy(args[n:], fixture.rights)
		if fixture.effect {
			n += copy(args[n:], []string{"--connector-apply", SERVICE_TEST_ID, "--connector-confirm", SERVICE_TEST_CONFIRM})
		}
		args[n], args[n+1] = "--catalog-snapshot", SOCIAL_TOKEN
		run, parsed := parse_request("run", args[:n+2])
		resume, reopen := parse_request("resume", args[:n])
		if !testing.expect(t, parsed == .Ok && reopen == .Ok) {return}
		selected, good := native_selectors(run.native)
		if !testing.expect(t, good && native_social_grant_matches(&selected.service, op, view, false)) {return}
		out: Report
		wrong := run
		wrong.native.connector = fixture.wrong
		if _, admitted := native_selectors(wrong.native); !testing.expectf(t, admitted,
			"foreign selector %s must be well formed", fixture.wrong) {return}
		if fixture.selector == "instagram.subscriptions.subscribe@iw" {
			invalid := run
			invalid.native.connector = "instagram.subscriptions.unsubscribe@iw"
			testing.expect_value(t, execute_catalog(invalid, &cat, platform, context.allocator, &out), 2)
			testing.expect_value(t, report_code(&out), "usage")
		}
		testing.expect_value(t, execute_catalog(wrong, &cat, platform, context.allocator, &out), 1)
		testing.expect_value(t, report_code(&out), "denied")
		stale := run
		stale.snapshot.sequence += 1
		testing.expect_value(t, execute_catalog(stale, &cat, platform, context.allocator, &out), 1)
		testing.expect_value(t, sync.atomic_load(&meta_instagram_saved_dispatches), 0)

		if fixture.selector == "instagram.media.list@ir" {
			// An authorized run must refuse a shared store before dispatch.
			if !testing.expect(t, os.chmod(store, os.perm(0o750)) == nil) {return}
			testing.expect_value(t, execute_catalog(run, &cat, platform, context.allocator, &out), 1)
			testing.expect_value(t, report_code(&out), "policy_acquire")
			testing.expect_value(t, sync.atomic_load(&meta_instagram_saved_dispatches), 0)
			testing.expect_value(t, f.closes, f.begins)
			if !testing.expect(t, os.chmod(store, os.perm(0o700)) == nil) {return}
		}
		exit := execute_catalog(run, &cat, platform, context.allocator, &out)
		dispatches := sync.atomic_load(&meta_instagram_saved_dispatches)
		if !testing.expectf(t, dispatches == 1 && f.begins == f.closes,
			"%s exit %d code %s dispatches %d catalog begins %d closes %d",
			fixture.selector, exit, report_code(&out), dispatches, f.begins, f.closes) {return}
		wrong = resume
		wrong.native.connector = fixture.wrong
		if fixture.selector == "instagram.subscriptions.subscribe@iw" {
			invalid := resume
			invalid.native.connector = "instagram.subscriptions.unsubscribe@iw"
			testing.expect_value(t, execute(invalid, platform, context.allocator, &out), 2)
			testing.expect_value(t, report_code(&out), "usage")
		}
		testing.expect_value(t, execute(wrong, platform, context.allocator, &out), 1)
		testing.expect_value(t, report_code(&out), "denied")
		for _ in 0..<2 {
			_ = execute(resume, platform, context.allocator, &out)
			succeeded := out.kind == .View_Report && out.view.has_terminal && out.view.terminal.cause == .Succeeded
			testing.expect(t, succeeded != fixture.lost)
			if succeeded {
				testing.expect(t, out.view.receipt_count == 2 &&
					out.view.receipts[1].output.hash == sha256(transmute([]u8)string(SOCIAL_OUTPUT)))
			}
			testing.expect_value(t, sync.atomic_load(&meta_instagram_saved_dispatches), 1)
		}
	}
}
