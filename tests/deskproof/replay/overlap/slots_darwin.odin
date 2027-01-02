#+build darwin
package overlap

import "core:fmt"
import "core:mem"
import app "../../../../odin/appmodel"
import jobs "../../../../odin/desktopjobs"
import wh "../../../../odin/workerhost"

@(private)
physical_probe :: proc(s: Site, occupied: int) -> (state: app.Desktop_State, success: bool) {
	// This is the enqueue boundary. The separate slot-service fixture owns
	// recovery and spawn. No service starts and no descriptors are acquired.
	workspace: [4096]byte
	arena: mem.Arena
	mem.arena_init(&arena, workspace[:])
	stamp := app.Desktop_Stamp{
		owner = {0 = 1}, root = {device = 1, inode = 1},
		profile = {0 = 'l'}, profile_n = 1, selection_generation = 1,
	}
	job := jobs.Jobs{
		allocator = mem.arena_allocator(&arena), dir = -1, owner = -1, ready = true,
		authority = {user = &stamp, observe = proc(data: rawptr) -> app.Desktop_Stamp {
			return ((^app.Desktop_Stamp)(data))^
		}},
	}
	// The stack stamp and arena outlive all the public calls on this fixture.
	args := [?]string{"instance", "run"}
	digest, valid := jobs.desktop_operation(args[:])
	target, text_ok := app.desktop_text(IDENTITY)
	if !valid || !text_ok {return {}, fail(s, "slots.fixture", "valid args and target", args)}
	ad := app.Desktop_Admission{
		key = {stamp = stamp, section_generation = 1, expected_revision = 1, target = 1},
		choice = {mode = .Instance_Concurrent, instance = {identity = target},
			operation = digest, preview = {0 = 1}}, args = args[:],
	}
	for i in 0 ..< occupied {
		ad.ticket = u64(i + 1)
		preload := jobs.launch(&job, ad, nil)
		if !same(s, "slots.preload.state", app.Desktop_State.Pending, preload.state) ||
		   !same(s, "slots.preload.key", ad.key, preload.key) {return {}, false}
	}
	before := jobs.snapshot(&job, stamp)
	for row, i in before {
		want := jobs.Observation{}
		if i < occupied {
			want = {outcome = {key = ad.key, state = .Pending}, ticket = u64(i + 1),
				mode = ad.choice.mode, target = target, profile = {bytes = {0 = 'l'}, n = 1}, busy = true}
		}
		if !same(s, fmt.tprintf("slots.before[%d]", i), want, row) {return {}, false}
	}
	ad.ticket = u64(occupied + 1)
	out := jobs.launch(&job, ad, nil)
	if !same(s, "slots.launch.key", ad.key, out.key) ||
	   !same(s, "slots.launch.run", app.Run_Reference{}, out.run) {return {}, false}
	after := jobs.snapshot(&job, stamp)
	for row, i in after {
		want := before[i]
		if i == occupied && out.state == .Pending {
			want = {outcome = out, ticket = ad.ticket, mode = ad.choice.mode, target = target,
				profile = {bytes = {0 = 'l'}, n = 1}, busy = true}
		}
		if !same(s, fmt.tprintf("slots.after[%d]", i), want, row) {return {}, false}
	}
	// A wrong key must not affect any enqueued ticket. The exact stop is a
	// request while the slot is still pending, and cannot release it early.
	wrong := ad.key
	wrong.target += 1
	refused := jobs.stop(&job, 1, wrong)
	if !same(s, "slots.stop.wrong", app.Desktop_Outcome{key = wrong, state = .Stale}, refused) {
		return {}, false
	}
	requested := jobs.stop(&job, 1, ad.key)
	if !same(s, "slots.stop.exact", app.Desktop_Outcome{key = ad.key, state = .Requested}, requested) ||
	   !same(s, "slots.stop.snapshot", after, jobs.snapshot(&job, stamp)) {return {}, false}
	return out.state, true
}

#assert(wh.DESKTOP_SLOTS == 3)
