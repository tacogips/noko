#+build darwin
package handoff

import "core:mem/virtual"
import "core:sys/posix"
import "core:testing"
import app "../../../../odin/appmodel"
import jobs "../../../../odin/desktopjobs"

@(test)
handoff_pending_stop_is_exact :: proc(t: ^testing.T) {
	s := Site{"handoff_pending_stop_is_exact", 0}
	arena: virtual.Arena
	if !testing.expect_value(t, virtual.arena_init_growing(&arena), nil) {return}
	defer virtual.arena_destroy(&arena)
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	f: Fixture
	defer testing.expect(t, close_fixture(s, &f, home))
	if !testing.expect(t, open_fixture(s, &f, home, virtual.arena_allocator(&arena))) {return}

	steps := [?]Stimulus{
		{op = .offerPublish, key = 1},
		{op = .offerTake, key = 1},
		{op = .review, key = 1, arg = "Instance", review = PLAN_A},
		{op = .launch, key = 1, arg = "Instance"},
	}
	want := [?]Result{.Published, .Taken, .Affirmative, .Pending}
	for input, i in steps {
		s.step = i + 1
		output, ok := apply(s, &f, input)
		if !testing.expect(t, ok && same(s, "last.result", want[i], output.result)) {return}
	}
	before := jobs.snapshot(&f.table, f.stamp)
	s.step += 1
	other := f.key
	other.target += 1
	wrong := jobs.stop(&f.table, 1, other)
	testing.expect(t, same(s, "stop.wrong_key", app.Desktop_Outcome{key = other, state = .Stale}, wrong))
	wrong = jobs.stop(&f.table, 2, f.key)
	testing.expect(t, same(s, "stop.wrong_ticket", app.Desktop_Outcome{key = f.key, state = .Stale}, wrong))
	exact := jobs.stop(&f.table, 1, f.key)
	testing.expect(t, same(s, "stop.exact", app.Desktop_Outcome{key = f.key, state = .Requested}, exact))
	testing.expect(t, same(s, "stop.snapshot", before, jobs.snapshot(&f.table, f.stamp)))
	p, read := observe(s, &f)
	testing.expect(t, read)
	testing.expect(t, same(s, "stop.disk", Disk.Idle, p.disk))
}

@(test)
handoff_public_offer_serial_exhaustion :: proc(t: ^testing.T) {
	s := Site{"handoff_public_offer_serial_exhaustion", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	f: Fixture
	defer testing.expect(t, close_fixture(s, &f, home))
	if !testing.expect(t, open_fixture(s, &f, home, context.allocator)) {return}

	// The native limit fixture begins immediately below exhaustion. A
	// standalone replay starts from zero and cannot request this seed.
	f.table.offer_serial = SERIAL_MAX - 1
	s.step = 1
	first, ok := publish(s, &f, SERIAL_MAX)
	if !testing.expect(t, ok && same(s, "offer.ceiling.result", Result.Published, first)) {return}
	view := jobs.offer_snapshot(&f.table, f.stamp)
	testing.expect(t, same(s, "offer.ceiling.serial", SERIAL_MAX, view.serial))
	s.step = 2
	refused, retained := publish(s, &f, SERIAL_MAX + 1)
	testing.expect(t, retained && same(s, "offer.exhausted.result", Result.Refused, refused))
	testing.expect(t, same(s, "offer.exhausted.counter", SERIAL_MAX, f.table.offer_serial))
	testing.expect(t, same(s, "offer.exhausted.view", view, jobs.offer_snapshot(&f.table, f.stamp)))
}
