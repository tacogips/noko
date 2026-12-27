#+build darwin
#+test
package connector_notion

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import auth "../auth"

// Apple's sanitizer runtime exports an older version check. Same shim as
// .agents/odin-safety/examples/asan_darwin.odin.
when .Address in ODIN_SANITIZER_FLAGS {
	@(export, link_name = "__asan_version_mismatch_check_v8")
	checkpoint_asan_version_check :: proc "c" () {}
}

@(private)
checkpoint_test_root_matches :: proc(ctx: rawptr, fd: i32) -> bool {
	named, st := auth.open((^string)(ctx)^, false)
	if st != .Ok {return false}
	a, _, aok := checkpoint_facts(posix.FD(fd), 0o040700)
	b, _, bok := checkpoint_facts(posix.FD(named.dir), 0o040700)
	return posix.close(posix.FD(named.dir)) == .OK && aok && bok && a == b
}

@(private)
checkpoint_store_failures :: proc(t: ^testing.T) {
	root, ready := private_root(t)
	if !ready {return}
	defer os.remove_all(root)
	dir, dir_status := auth.open(root, false)
	if !testing.expect_value(t, dir_status, auth.Status.Ok) {return}
	defer auth.close(&dir)
	path, path_error := strings.concatenate({root, "/credentials"}, context.temp_allocator)
	if !testing.expect(t, path_error == nil) {return}
	store, st := auth.open(path, true)
	if !testing.expect_value(t, st, auth.Status.Ok) {return}
	defer auth.close(&store)
	// lifetime: root, dir and store outlive the journal operations.
	env := Env{store = &store, checkpoint_root = {true, dir.dir, &root, checkpoint_test_root_matches}}
	p: Write_Plan
	defer write_close(&p)
	op, _ := write_find("publishPage")
	if !testing.expect_value(t, write_open(&p, op, CHECKPOINT_TEST_INPUT).status, Status.Ok) {return}

	{
		c: Checkpoint
		defer checkpoint_dispose_test(&c)
		if !testing.expect_value(t, checkpoint_prepare(&c, &p).status, Status.Ok) {return}
		{
			countdown := Countdown{backing = context.allocator}
			context.allocator = {countdown_proc, &countdown}
			f := checkpoint_open(&env, &c, false)
			testing.expect_value(t, f.status, Status.Memory)
			testing.expect(t, checkpoint_close(&c.journal))
		}
		if !testing.expect_value(t, checkpoint_open(&env, &c, false).status, Status.Ok) {
			testing.expect(t, checkpoint_close(&c.journal))
			return
		}
		c.journal.test.io_size = 7
		testing.expect(t, checkpoint_append(&env, &c, .Header, nil))
		testing.expect(t, c.journal.test.writes > 1, "short writes had to be completed")
		c.journal.test.fail_sync = true
		testing.expect(t, !checkpoint_append(&env, &c, .Issue, nil))
		testing.expect_value(t, c.state.phase, Checkpoint_Phase.Ready)
		testing.expect(t, !checkpoint_current(&env, &c.journal), "an uncertain issue cannot authorize send")
		c.journal.test.fail_close = true
		testing.expect(t, !checkpoint_close(&c.journal), "close failure was returned after releasing descriptors")
	}
	c: Checkpoint
	defer checkpoint_dispose_test(&c)
	if !testing.expect_value(t, checkpoint_prepare(&c, &p).status, Status.Ok) {return}
	f := checkpoint_open(&env, &c, true)
	if testing.expect_value(t, f.status, Status.Ok) {
		testing.expect(t, checkpoint_load(&env, &c), "reopen rereads and syncs the whole observed Issue")
		testing.expect_value(t, c.state.phase, Checkpoint_Phase.Issued)
		testing.expect(t, !c.state.live)
	}
	testing.expect(t, checkpoint_close(&c.journal))
}
