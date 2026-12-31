#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../../catalog"
import fp "../../flowplan"
import rh "../../runhost"

@(test)
social_workflow_cli_refuses_preview_overrides_and_wrong_arms :: proc(t: ^testing.T) {
	code, claimed := social_workflow_preview({"campaigns.status.update", "--plan"}, .TikTok_Business)
	testing.expect(t, code == 0 && !claimed)
	for args in ([][]string{
		{"campaigns.status.update", "--plan", "--snapshot=not-a-token"},
		{"campaigns.status.update", "--plan", "--snapshot", "01010101010101010101010101010101/social/3",
		 "--step", "selected", "--account", "bw", "--grant", "campaigns.status.update", "--status", "DISABLE"},
		{"campaigns.status.update", "--plan", "--snapshot", "01010101010101010101010101010101/social/3",
		 "--step", "selected", "--account", "bw", "--grant", "campaigns.status.update", "--allow-paid", "--allow-paid"},
	}) {
		exit, owned := social_workflow_preview(args, .TikTok_Business)
		testing.expect(t, owned && exit == 2)
	}

	view := fp.Native_View(fp.TikTok_Business_View{})
	grant := rh.Service_Grant(rh.X_Grant{})
	identity, bound := service_workflow_bind(nil, .TikTok_Business, view, &grant, {}, true)
	testing.expect(t, !bound && identity == {})
	job := rh.Native_Dispatch{op = .TikTok_Business, view = view}
	out: [128]u8
	n, result := service_workflow_run(nil, &job, out[:], context.allocator)
	testing.expect(t, n == 0 && result == .Refused && out == {})
}

@(private = "file")
Social_CLI_Preview_Probe :: struct {
	root: catalog.Verified_Root,
	grant: rh.Service_Grant,
	calls: int,
}

@(private = "file")
social_cli_preview_read :: proc(ctx: rawptr, preview: rh.Native_Connector_Preview, op: fp.Native_Op, view: fp.Native_View) -> int {
	probe := (^Social_CLI_Preview_Probe)(ctx)
	probe.calls += 1
	owner, err := catalog.open(probe.root, .Existing, context.allocator)
	if err != .None {return 1}
	if catalog.close(&owner) != .None {return 1}
	if preview.step != "selected" || preview.snapshot.id != "social-preview" || preview.step_index != 1 ||
	   op != .TikTok_Business || !rh.native_social_grant_matches(&probe.grant, op, view, true) {
		return 3
	}
	return 0
}

@(test)
social_workflow_cli_selects_registered_head_before_preview :: proc(t: ^testing.T) {
	parent, has_parent := os.lookup_env_alloc("TMPDIR", context.allocator)
	defer delete(parent)
	if !testing.expect(t, has_parent && len(parent) > 0 && parent[0] == '/', "run with a private TMPDIR") {return}
	path, err := os.make_directory_temp(parent, "social-preview-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(path)
	defer testing.expect(t, os.remove_all(path) == nil)
	c_path, allocated := strings.clone_to_cstring(path, context.allocator)
	if !testing.expect(t, allocated == nil) {return}
	defer delete(c_path)
	fd := posix.open(c_path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) {return}
	defer testing.expect(t, posix.close(fd) == .OK)
	st: posix.stat_t
	if !testing.expect(t, posix.fstat(fd, &st) == .OK) {return}
	root := catalog.Verified_Root{store_fd = i32(fd), config_fd = i32(fd), device = u64(st.st_dev), inode = u64(st.st_ino),
	                              config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
	owner, opened := catalog.open(root, .Init, context.allocator)
	if !testing.expect(t, opened == .None) {return}
	owns := true
	defer if owns {testing.expect(t, catalog.close(&owner) == .None)}

	source := `{"format":"noko-plan-2","id":"social-preview","entryStepId":"start","nodes":[{"id":"literal","kind":"literal","text":"go"},{"id":"pause","kind":"native","native":{"op":"tiktok-business.campaigns.status.update","version":1,"account":"bw","operands":{"advertiserId":"123","resourceId":"456","resourceFamily":"MANUAL","status":"DISABLE"}}}],"steps":[{"id":"start","nodeId":"literal"},{"id":"selected","nodeId":"pause"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"selected"}}]}`
	candidate, id, valid := register_candidate(transmute([]u8)source, "")
	if !testing.expect(t, valid) {return}
	defer delete(candidate)
	defer delete(id)
	items := [1]catalog.Change_Item{{id = id, bytes = candidate}}
	receipt, saved := catalog.apply(&owner, catalog.Caller{principal = "local", author = true},
		catalog.Request_ID{0 = 1}, {intent = .Import, items = items[:], reason = REGISTER_REASON}, context.allocator)
	if !testing.expect(t, saved == .None) {return}
	defer catalog.release_receipt(&receipt)
	if !testing.expect(t, len(receipt.items) == 1) {return}
	key := receipt.items[0].key
	owns = false
	if !testing.expect(t, catalog.close(&owner) == .None) {return}

	buffer: [rh.CATALOG_SNAPSHOT_MAX]u8
	token, written := snapshot_token(buffer[:], key)
	if !testing.expect(t, written) {return}
	preview, parsed := rh.native_social_preview_request(.TikTok_Business, {"campaigns.status.update", "--plan", "--snapshot", token,
		"--step", "selected", "--account", "bw", "--grant", "campaigns.status.update"})
	if !testing.expect(t, parsed) {return}
	coord, canonical := rh.catalog_token_parse(token)
	if !testing.expect(t, canonical) {return}
	probe := Social_CLI_Preview_Probe{root = root, grant = preview.grant}
	for fixture in ([]struct{step: string, stale: bool, status: int}{
		{"start", false, 3}, {"pause", false, 3}, {"selected", true, 3}, {"selected", false, 0},
	}) {
		lent := posix.dup(fd)
		if !testing.expect(t, lent >= 0) {return}
		owned_root := root
		owned_root.store_fd, owned_root.config_fd = i32(lent), i32(lent)
		selected := coord
		if fixture.stale {selected.sequence += 1}
		code := with_service_step_at_root(owned_root, selected, fixture.step, &probe, social_cli_preview_read)
		testing.expect_value(t, code, fixture.status)
		testing.expect(t, posix.fcntl(lent, .GETFD) < 0)
	}
	testing.expect_value(t, probe.calls, 1)
}

@(test)
social_cli_routes_saved_x_preview_and_foreground_meta_broker :: proc(t: ^testing.T) {
	for id in ([]string{"x", "youtube", "thread", "instagram", "tiktok-business",
	                     "google-marketing", "google-analytics", "meta-marketing"}) {
		family, route, installed := connector_social_route(id)
		testing.expect(t, installed && family != nil && route.id == id && route.run != nil && route.help != nil)
	}
	code, handled := connector_family_run({"x", "health"})
	testing.expect(t, handled && code == 0)
	// X must claim the saved preview syntax before standalone parsing, even
	// when a malformed snapshot means there is no catalog to open.
	code, handled = connector_family_run({"x", "create_post", "--plan", "--snapshot=invalid"})
	testing.expect(t, handled && code == 2)
	code, handled = connector_family_help({"meta-marketing", "broker", "--help"})
	testing.expect(t, handled && code == 0)
	code, handled = connector_family_run({"meta-marketing", "broker", "--writer-uid", "invalid"})
	testing.expect(t, handled && code == 2)
}
