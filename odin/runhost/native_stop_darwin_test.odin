#+build darwin
#+test
package runhost

import "core:mem"
import "core:sync"
import "core:testing"
import "core:time"
import fp "../flowplan"
import fr "../flowrun"

@(private = "file")
Native_Stop_Fixture :: struct {
	entered, released: sync.Sema,
	observed: bool, // written by the worker, read after join
	stops: int, // coordinator only
}

@(private = "file")
native_stop_fixture_identity :: proc(ctx: rawptr, op: fp.Native_Op, view: fp.Native_View) -> ([32]u8, bool) {
	return [32]u8{0 = 1}, true
}

@(private = "file")
native_stop_fixture_run :: proc(ctx: rawptr, dispatch: ^Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, Native_Result) {
	f := (^Native_Stop_Fixture)(ctx)
	sync.post(&f.entered)
	if !sync.wait_with_timeout(&f.released, 3*time.Second) {return 0, .Failed}
	f.observed = !dispatch.live(dispatch.live_ctx)
	return copy(out, `{"untrusted":true}`), .Ok
}

@(private = "file")
native_stop_fixture_signal :: proc(ctx: rawptr, state: ^Native_Cancel) {
	f := (^Native_Stop_Fixture)(ctx)
	f.stops += 1
	sync.post(&f.released)
}

@(test)
native_stop_reaches_the_owned_worker_before_join :: proc(t: ^testing.T) {
	for pool_stop in ([2]bool{false, true}) {
		fixture: Native_Stop_Fixture
		// lifetime: the fixture and native slot stay in this frame through the pool join.
		slot := Native_Slot{
			adapter = {version = fp.PUBLIC_NATIVE_VERSION, ctx = &fixture, identity = native_stop_fixture_identity,
				run = native_stop_fixture_run, cancel = native_stop_fixture_signal},
			op = .Public_Page, view = fp.Public_Page_View{url = "https://example.org/"},
			identity = [32]u8{0 = 1}, deadline = time.tick_add(time.tick_now(), 5*time.Second),
		}
		pool, err := new(fr.Effect_Pool)
		if !testing.expect(t, err == nil && pool != nil) {return}
		defer free(pool)
		defer fr.effect_pool_destroy(pool)
		if !testing.expect(t, fr.effect_pool_create(pool, context.allocator, 9, fr.native_now_ms(), 60000)) {return}
		job, started := fr.effect_pool_begin_command(pool, {kind = .Plugin}, {ctx = &slot, run = native_work, stop = native_stop})
		if !testing.expect(t, started) {return}
		if !testing.expect(t, sync.wait_with_timeout(&fixture.entered, 3*time.Second)) {return}
		token := fr.job_token(job)
		testing.expect_value(t, fr.effect_pool_stop_job(pool, job, token+1, 0), fr.Stop_Result.Stale_Token)
		testing.expect_value(t, fixture.stops, 0)
		if pool_stop {
			fr.effect_pool_request_stop(pool)
		} else {
			testing.expect_value(t, fr.effect_pool_stop_job(pool, job, token, 0), fr.Stop_Result.Applied)
		}
		fr.effect_pool_join(pool, job)
		testing.expect(t, fixture.observed && fixture.stops == 1)
		testing.expect(t, !fr.job_verified(job) && job.n == 0 && fr.job_token(job) == 0)
	}
}
