#+build darwin
package handoff

import "core:sys/posix"
import "core:testing"
import app "../../../../odin/appmodel"
import x "../../../../odin/instanceexecution"
import local "../../../../odin/instanceexecution/local"
import host "../../../../odin/instancehost"
import store "../../../../odin/instances"

@(private)
Reservation_Probe :: struct {
	prepare, publication, engine, create, start: int,
	planned, published: x.Record,
}

@(private)
offer_reserve :: proc(user: rawptr, row: x.Record) -> bool {
	p := (^Reservation_Probe)(user)
	p.prepare += 1
	p.planned = row
	return true
}

@(private)
interrupt_after_reserve :: proc(user: rawptr, row: x.Record) -> bool {
	p := (^Reservation_Probe)(user)
	p.publication += 1
	p.published = row
	return false
}

@(private)
notice_stage :: proc(user: rawptr, stage: host.Stage) {
	p := (^Reservation_Probe)(user)
	#partial switch stage {
	case .Create: p.create += 1
	case .Start: p.start += 1
	case .Engine: p.engine += 1
	}
}

@(private)
Store_Observation :: struct {
	next: u64,
	count: int,
	row: x.Record,
	retired: bool,
}

@(private)
read_reservation :: proc(user: rawptr, view: ^store.Key_View) -> store.Change {
	p := (^Store_Observation)(user)
	p.next, p.count = view.next, len(view.history)
	if p.count == 1 {p.row, p.retired = view.history[0].record, view.history[0].retired}
	return {}
}

@(test)
handoff_reservation_survives_missing_start_ack :: proc(t: ^testing.T) {
	s := Site{"handoff_reservation_survives_missing_start_ack", 0}
	buf: [posix.PATH_MAX]byte
	home, made := make_home(s, &buf)
	if !testing.expect(t, made) {return}
	f: Fixture
	defer testing.expect(t, close_fixture(s, &f, home))
	if !testing.expect(t, open_fixture(s, &f, home, context.allocator)) {return}

	instance := f.target.binding
	pin := store.Root_Pin{instance.root.device, instance.root.inode}
	selected := x.Digests{instance.digests.revision, instance.digests.instance}
	probe: Reservation_Probe
	guard := host.Desktop_Run{
		binding = {root = pin, birth = {instance.birth.revision, instance.birth.instance},
			row = instance.revision, selection = {instance.selected, instance.selection_revision, selected}},
		next = 1, user = &probe,
		alive = proc(_: rawptr) -> bool {return true},
		prepare = offer_reserve, reserved = interrupt_after_reserve,
	}
	hooks := host.Hooks{ctx = &probe, before = notice_stage}
	run := host.run_desktop(store_target(&f), IDENTITY, &guard, nil, nil, nil, hooks)
	want := x.Record{session = 1, revision = instance.revision, selected = selected, phase = .Starting}
	s.step = 1
	testing.expect(t, same(s, "reserve.outcome", host.Result{record = want, owned = true, failure = "Indeterminate"}, run))
	testing.expect(t, same(s, "reserve.callbacks", Reservation_Probe{
		prepare = 1, publication = 1, planned = want, published = want,
	}, probe))
	observed: Store_Observation
	err := store.execution_transact(store_target(&f), IDENTITY, false, &pin, &observed, read_reservation)
	testing.expect(t, same(s, "reserve.read", store.Error.None, err))
	testing.expect(t, same(s, "reserve.image", Store_Observation{next = 2, count = 1, row = want}, observed))

	// A second claimant with the same frozen next number must fail before
	// Prepare, publication, directory creation or engine dispatch.
	s.step = 2
	probe = {}
	again := host.run_desktop(store_target(&f), IDENTITY, &guard, nil, nil, nil, hooks)
	testing.expect(t, same(s, "reserve.retry", host.Result{failure = "Stale"}, again))
	testing.expect(t, same(s, "reserve.retry.callbacks", Reservation_Probe{}, probe))
	observed = {}
	err = store.execution_transact(store_target(&f), IDENTITY, false, &pin, &observed, read_reservation)
	testing.expect(t, same(s, "reserve.retry.read", store.Error.None, err))
	testing.expect(t, same(s, "reserve.retry.image", Store_Observation{next = 2, count = 1, row = want}, observed))

	// The adapter requires a separate exact exited-owner proof. A failed
	// proof must leave the reservation untouched.
	s.step = 3
	ref := app.Instance_Run{binding = instance, session = want.session}
	denied :: proc(_: rawptr, _: app.Instance_Run) -> bool {return false}
	row, recovered := local.recover_session_record(f.target.root, ref, denied, nil)
	testing.expect(t, same(s, "recover.denied.state", local.Session_State.Indeterminate, recovered))
	testing.expect(t, same(s, "recover.denied.record", x.Record{}, row))
	observed = {}
	err = store.execution_transact(store_target(&f), IDENTITY, false, &pin, &observed, read_reservation)
	testing.expect(t, same(s, "recover.denied.read", store.Error.None, err))
	testing.expect(t, same(s, "recover.denied.image", Store_Observation{next = 2, count = 1, row = want}, observed))
}
