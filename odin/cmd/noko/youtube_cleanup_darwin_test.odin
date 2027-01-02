#+build darwin
#+test
package main

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import auth "../../connectors/auth"
import secret "../../connectors/secret"
import sa "../../connectors/socialauth"
import youtube "../../connectors/youtube"
import spec "../../connectors/youtube/spec"

@(test)
youtube_cli_cleanup_reports_close_failure_and_preserves_refusals :: proc(t: ^testing.T) {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if !testing.expect(t, base != "", "provide a private TMPDIR") {return}
	made, mkdir_err := os.make_directory_temp(base, "youtube-cleanup-*", context.temp_allocator)
	if !testing.expect(t, mkdir_err == nil) {return}
	defer testing.expect(t, os.remove_all(made) == nil)
	native, clone_err := strings.clone_to_cstring(made, context.temp_allocator)
	if !testing.expect(t, clone_err == nil) {return}
	resolved: [posix.PATH_MAX + 1]byte
	if !testing.expect(t, posix.realpath(native, raw_data(resolved[:])) != nil) {return}
	home := string(cstring(&resolved[0]))
	deadline := time.tick_add(time.tick_now(), 30*time.Second)
	local: youtube.Local
	opened := youtube.open_local(&local, home, deadline, nil, {}, true, false, false, context.allocator)
	defer testing.expect(t, youtube.close_local(&local))
	if !testing.expect(t, opened) {return}

	token, made_token := secret.make_secret("synthetic-cleanup-token")
	if !testing.expect(t, made_token) {return}
	defer secret.destroy(&token)
	local.accounts.provider.verify = proc(_: rawptr, _: sa.Identity, _: sa.Credential_Kind, _: secret.Secret, _: i64) -> bool {
		return true
	}
	scope := sa.profile_info(.YouTube_Reader).scopes
	policy := sa.Policy{version = sa.POLICY_VERSION, profile = .YouTube_Reader, origin = .YouTube, credential = .Bearer,
		account = "reader", owner = local.accounts.owner, issuer = "https://accounts.google.com", subject = "fixture",
		client = "fixture", scopes = scope, rights = {{sa.Operation(spec.ID.Channels), "channels"}},
		targets = {""}, roots = {""}, limits = {0, spec.RESPONSE_BYTES, 0, 1, 120}}
	_, installed := sa.login(&local.accounts, policy, {subject = policy.subject, client_id = policy.client, scopes = scope,
		access = token, expires_at = local.accounts.now(nil) + 600}, {})
	if !testing.expect_value(t, installed, auth.Status.Ok) {return}
	if !testing.expect(t, youtube.close_local(&local)) {return}

	request, parsed := youtube.parse_auth({"status", "--role", "reader", "--account", "reader"})
	if !testing.expect(t, parsed) {return}
	command, valid := spec.parse({"channels", "--account", "reader", "--grant", "channels",
		"--part", "id", "--mine", "true"})
	if !testing.expect(t, valid) {return}
	refused := command
	refused.account = "missing"
	seal := youtube.commitment({"fixture catalog step"})
	out: [2048]byte
	for fail_close in ([]bool{false, true}) {
		expected := 1 if fail_close else 0
		for adapter in 0..<4 {
			if !testing.expect(t, youtube.open_local(&local, home, deadline, nil, {}, false, false, false,
			                                        context.allocator)) {return}
			root := local.root
			if fail_close {
				// Force EBADF from the real closer while leaving the root usable.
				local.journal_open, local.journal = true, -1
			}
			switch adapter {
			case 0: testing.expect_value(t, youtube_auth_opened(&local, request), expected)
			case 1: testing.expect_value(t, youtube_preview_opened(&local, command, seal), expected)
			case 2: testing.expect_value(t, youtube_preview_opened(&local, refused, seal), 2)
			case 3: testing.expect_value(t, youtube_command_opened(&local, refused, out[:]), 2)
			}
			testing.expect(t, !local.root_open && !local.journal_open && !local.store_open && !local.oauth_open)
			testing.expect(t, posix.fcntl(root, .GETFD) < 0)
		}
	}
}
