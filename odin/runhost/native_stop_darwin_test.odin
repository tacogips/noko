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

@(test)
native_service_stop_reaches_a_worker_during_binding_inspection :: proc(t: ^testing.T) {
	fixture: Native_Stop_Fixture
	// lifetime: the semaphore state and slot remain in this frame through join.
	slot := Native_Slot{
		adapter = {
			version = fp.PUBLIC_NATIVE_VERSION, ctx = &fixture, cancel = native_stop_fixture_signal,
			services = {
				ctx = &fixture,
				bind = proc(ctx: rawptr, _: fp.Native_Op, _: fp.Native_View, _: ^Service_Grant,
				            _: Native_Connector_Preview, _: bool) -> ([32]u8, bool) {
					f := (^Native_Stop_Fixture)(ctx)
					sync.post(&f.entered)
					f.observed = sync.wait_with_timeout(&f.released, 3*time.Second)
					return [32]u8{0 = 1}, true
				},
				run = proc(ctx: rawptr, _: ^Native_Dispatch, out: []u8, _: mem.Allocator) -> (int, Native_Result) {
					(^Native_Stop_Fixture)(ctx).observed = false
					return copy(out, "must not publish"), .Ok
				},
			},
		},
		op = .Resend, view = fp.Resend_View{},
		identity = [32]u8{0 = 1}, deadline = time.tick_add(time.tick_now(), 5*time.Second),
	}
	pool, err := new(fr.Effect_Pool)
	if !testing.expect(t, err == nil && pool != nil) {return}
	defer free(pool)
	defer fr.effect_pool_destroy(pool)
	if !testing.expect(t, fr.effect_pool_create(pool, context.allocator, 9, fr.native_now_ms(), 60000)) {return}
	job, started := fr.effect_pool_begin_command(pool, {kind = .Plugin}, {ctx = &slot, run = native_work, stop = native_stop})
	if !testing.expect(t, started && sync.wait_with_timeout(&fixture.entered, 3*time.Second)) {return}
	testing.expect_value(t, fr.effect_pool_stop_job(pool, job, fr.job_token(job), 0), fr.Stop_Result.Applied)
	fr.effect_pool_join(pool, job)
	testing.expect(t, fixture.observed && fixture.stops == 1 && job.nonlaunch && job.status == .Cancelled && job.n == 0)
}

@(test)
native_service_worker_publishes_only_a_whole_bounded_result :: proc(t: ^testing.T) {
	for size in ([2]int{fr.MAX_RESULT_BYTES, fr.MAX_RESULT_BYTES + 1}) {
		result_size := size
		// lifetime: result_size and slot outlive the pool's physical join.
		slot := Native_Slot{
			adapter = {
				version = fp.PUBLIC_NATIVE_VERSION, cancel = proc(_: rawptr, _: ^Native_Cancel) {},
				services = {
					ctx = &result_size,
					bind = proc(_: rawptr, _: fp.Native_Op, _: fp.Native_View, _: ^Service_Grant,
					            _: Native_Connector_Preview, _: bool) -> ([32]u8, bool) {
						return [32]u8{0 = 1}, true
					},
					run = proc(ctx: rawptr, _: ^Native_Dispatch, out: []u8, _: mem.Allocator) -> (int, Native_Result) {
						for i in 0..<len(out) {out[i] = 'x'}
						return (^int)(ctx)^, .Ok
					},
				},
			},
			op = .Resend, view = fp.Resend_View{}, identity = [32]u8{0 = 1},
			deadline = time.tick_add(time.tick_now(), 5*time.Second),
			connector = {ticket = {run_id = 9, serial = 1}},
		}
		pool, err := new(fr.Effect_Pool)
		if !testing.expect(t, err == nil && pool != nil) {return}
		defer free(pool)
		defer fr.effect_pool_destroy(pool)
		if !testing.expect(t, fr.effect_pool_create(pool, context.allocator, 9, fr.native_now_ms(), 60000)) {return}
		job, started := fr.effect_pool_begin_command(pool, {kind = .Plugin}, {ctx = &slot, run = native_work, stop = native_stop})
		if !testing.expect(t, started) {return}
		fr.effect_pool_join(pool, job)
		if size == fr.MAX_RESULT_BYTES {
			testing.expect(t, fr.job_verified(job) && job.n == size && job.out[0] == 'x' && job.out[size-1] == 'x')
		} else {
			testing.expect(t, !fr.job_verified(job) && !job.nonlaunch && job.n == 0)
		}
	}
}
