package main

import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../../../../odin/connectors/x"

@(test)
x_digest_fixture_approval_has_two_frames :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	tmp, found := os.lookup_env_alloc("TMPDIR", a)
	if !testing.expect(t, found && strings.starts_with(tmp, "/")) {return}
	path, made := os.make_directory_temp(tmp, "x-digest-frames-*", a)
	if !testing.expect(t, made == nil) {return}
	defer testing.expect(t, os.remove_all(path) == nil)
	name, allocated := strings.clone_to_cstring(path, a)
	if !testing.expect(t, allocated == nil) {return}
	if !testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	dir := posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, dir >= 0) {return}
	defer testing.expect(t, posix.close(dir) == .OK)
	state, joined := strings.concatenate({path, "/state.json"}, a)
	if !testing.expect(t, joined == nil) {return}

	reader, writer, opened := os.pipe()
	if !testing.expect(t, opened == nil) {return}
	defer testing.expect(t, os.close(reader) == nil)
	raw := `{"operation":"persist-state","upstream":[{"output":{"payload":{"maxFetchedPostId":"42"}}}]}`
	digest_fixture({path, dir}, {"persist", "file", "digest", "--account", "xr", "--grant", "digest",
		"--related-grant", "digest.persist-state@xr", "--select", "payload", "--read-grant", state,
		"--create-grant", state, "--plan"}, transmute([]u8)raw, a, writer)
	if !testing.expect(t, os.close(writer) == nil) {return}

	observed: [512]u8
	n, status := os.read_full(reader, observed[:])
	if !testing.expect(t, status == .EOF) {return}
	metadata, first_lf, frames := strings.partition(string(observed[:n]), "\n")
	payload, final_lf, trailing := strings.partition(frames, "\n")
	testing.expect_value(t, metadata, "0 Complete 0 true")
	if !testing.expect(t, first_lf == "\n" && final_lf == "\n" && trailing == "") {return}
	approval: struct {
		intent, confirm: string,
		issued, expires: i64,
	}
	if !testing.expect(t, json.unmarshal_string(payload, &approval, allocator = a) == nil) {return}
	testing.expect_value(t, len(approval.intent), 32)
	testing.expect_value(t, len(approval.confirm), 64)
	_, valid := x.workflow_approval(approval.intent, approval.confirm)
	testing.expect(t, valid)
	testing.expect_value(t, approval.issued, fixture_now)
	testing.expect_value(t, approval.expires, fixture_now + 300)
}
