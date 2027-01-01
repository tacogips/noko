#+test
package reader_probe

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import auth "../../auth"
import sa "../../socialauth"

@(test)
reader_probe_installs_and_binds_reader_policy :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	tmp, found := os.lookup_env_alloc("TMPDIR", a)
	if !testing.expect(t, found && strings.starts_with(tmp, "/"), "set an isolated TMPDIR") {return}
	profile, made := os.make_directory_temp(tmp, "x-reader-fixture-*", a)
	if !testing.expect(t, made == nil, "create private fixture directory") {return}
	defer testing.expect(t, os.remove_all(profile) == nil, "remove fixture directory")
	path, joined := strings.concatenate({profile, "/credentials"}, a)
	if !testing.expect(t, joined == nil, "join credential store path") {return}
	store, opened := auth.open(path, true)
	if !testing.expect_value(t, opened, auth.Status.Ok) {return}
	defer auth.close(&store)
	env := fixture_env(&store, time.tick_add(time.tick_now(), 12*time.Second))
	if !testing.expect_value(t, setup(&env), auth.Status.Ok) {return}

	right := sa.Right{16, "stream.sample"}
	need := sa.Need{profile = .X_Reader, origin = .X, credential = .Bearer, account = "xr",
		right = right, grant = right, limits = {response_bytes = 1024*1024*1024, requests = 15, seconds = 8}}
	binding, status := sa.bind(&env, need, a)
	defer sa.binding_destroy(&binding)
	if !testing.expect_value(t, status, auth.Status.Ok) {return}
	lease, leased := sa.lease(&env, &binding)
	defer sa.lease_destroy(&lease)
	testing.expect_value(t, leased, auth.Status.Ok)

	need.limits.requests += 1
	refused, denied := sa.bind(&env, need, a)
	defer sa.binding_destroy(&refused)
	testing.expect_value(t, denied, auth.Status.Conflict)
	testing.expect(t, !refused.valid)

	filtered_right := sa.Right{17, "stream.filtered"}
	filtered_need := sa.Need{profile = .X_Reader, origin = .X, credential = .Bearer, account = "xr",
		right = filtered_right, grant = filtered_right, limits = {response_bytes = 1024*1024*1024, requests = 10, seconds = 8}}
	filtered, filtered_status := sa.bind(&env, filtered_need, a)
	defer sa.binding_destroy(&filtered)
	if !testing.expect_value(t, filtered_status, auth.Status.Ok) {return}
	testing.expect(t, filtered.valid)

	filtered_need.account = "other-reader"
	missing, missing_status := sa.bind(&env, filtered_need, a)
	defer sa.binding_destroy(&missing)
	testing.expect_value(t, missing_status, auth.Status.Absent)
	testing.expect(t, !missing.valid)
}
