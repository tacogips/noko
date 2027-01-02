#+build darwin
#+test
package main

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import spec "../../connectors/tiktokbusiness/spec"
import fp "../../flowplan"
import rh "../../runhost"

// Run serially with a private TMPDIR because the CLI reads process HOME.
@(test)
tiktokbusiness_preview_preserves_missing_account_state :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	tmp, has_tmp := os.lookup_env_alloc("TMPDIR", a)
	if !testing.expect(t, has_tmp && strings.has_prefix(tmp, "/"), "requires private TMPDIR") {return}
	dir, err := os.make_directory_temp(tmp, "tiktok-preview-*", a)
	if !testing.expect(t, err == nil) {return}
	defer testing.expect(t, os.remove_all(dir) == nil)
	path, copied := strings.clone_to_cstring(dir, a)
	if !testing.expect(t, copied == nil) {return}
	resolved: [posix.PATH_MAX+1]u8
	real := posix.realpath(path, raw_data(resolved[:]))
	if !testing.expect(t, real != nil) {return}
	home := string(real)
	fd := posix.open(real, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) {return}
	defer testing.expect(t, posix.close(fd) == .OK)
	previous, had_home := os.lookup_env_alloc("HOME", a)
	if !testing.expect(t, os.set_env("HOME", home) == nil) {return}
	defer {
		if had_home {testing.expect(t, os.set_env("HOME", previous) == nil)}
		else {testing.expect(t, os.unset_env("HOME"))}
	}

	operation :: "campaigns.status.update"
	args := [?]string{"tiktok-business", operation, "--plan", "--account", "bw",
		"--advertiser-id", "123", "--resource-id", "456", "--resource-family", "MANUAL",
		"--status", "DISABLE", "--grant", operation}
	wrong := args
	wrong[len(wrong)-1] = "campaigns.list"
	code, handled := connector_family_run(wrong[:])
	testing.expect(t, handled && code == 2)
	st: posix.stat_t
	testing.expect(t, posix.fstatat(fd, ".noko", &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT)

	view := fp.TikTok_Business_View{version = spec.VERSION, operation = .Campaigns_Status_Update,
		account = "bw", operands = spec.Campaign_Update{advertiser = "123", resource = "456", family = "MANUAL", status = "DISABLE"}}
	grant := rh.TikTok_Business_Grant{operation = view.operation, account = view.account}
	preview := rh.Native_Connector_Preview{snapshot = {authority = {0 = 1}, id = "social-preview", sequence = 1},
		source = {0 = 1}, instance = {0 = 1}, step = "effect"}
	if !testing.expect(t, rh.tiktokbusiness_workflow_rights(view, &grant, true)) {return}
	if _, pinned := tiktokbusiness_preview_digest(preview); !testing.expect(t, pinned) {return}

	for fixture in ([?]struct{make_path: string, absent: cstring}{
		{"", ".noko"},
		{"/.noko/nokoapp", ".noko/nokoapp/credentials"},
		{"/.noko/nokoapp/credentials/tiktok-business", ".noko/nokoapp/tiktok-business"},
	}) {
		if fixture.make_path != "" {
			folder, joined := strings.concatenate({home, fixture.make_path}, a)
			if !testing.expect(t, joined == nil) {return}
			if !testing.expect(t, os.make_directory_all(folder, {.Read_User, .Write_User, .Execute_User}) == nil) {return}
		}
		code, handled = connector_family_run(args[:])
		testing.expect(t, handled && code == 3)
		testing.expectf(t, posix.fstatat(fd, fixture.absent, &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT,
			"direct preview created %s", fixture.absent)
		testing.expect_value(t, tiktokbusiness_workflow_preview(view, &grant, preview), 3)
		testing.expectf(t, posix.fstatat(fd, fixture.absent, &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT,
			"saved preview created %s", fixture.absent)
	}
}
