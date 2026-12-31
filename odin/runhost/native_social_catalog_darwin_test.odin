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
