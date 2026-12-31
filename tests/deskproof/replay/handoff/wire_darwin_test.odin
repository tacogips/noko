#+build darwin
package handoff

import "core:sys/posix"
import "core:testing"
import wh "../../../../odin/workerhost"

@(private)
Sync_Readback :: struct {
	site: Site,
	t: ^testing.T,
	dir: i32,
	seen: int,
	slotted: wh.Desktop_Slot_Record,
}

@(private)
observe_rename :: proc(user: rawptr, slot: u8, phase: wh.Desktop_Slot_Phase, point: wh.Desktop_Sync_Stage) {
	p := (^Sync_Readback)(user)
	testing.expect(p.t, same(p.site, "sync.slot", u8(0), slot))
	testing.expect(p.t, same(p.site, "sync.requested", wh.Desktop_Slot_Phase.Prepared, phase))
	expected := wh.Desktop_Slot_Phase.Intent
	if point == .Before_Directory_Sync || point == .After_Directory_Sync {expected = .Prepared}
	testing.expect(p.t, same(p.site, "sync.sequence", p.seen, int(point)))
	p.seen += 1
	actual, status := wh.desktop_slot_read(p.dir, slot)
	testing.expect(p.t, same(p.site, "sync.read", wh.Desktop_Slot_Read.Valid, status))
	testing.expect(p.t, same(p.site, "sync.phase", expected, actual.phase))
	stable := p.slotted
	stable.phase, stable.checksum = expected, actual.checksum
	testing.expect(p.t, same(p.site, "sync.record", stable, actual))
}

@(test)
handoff_rename_and_ack_are_separate_observations :: proc(t: ^testing.T) {
	s := Site{"handoff_rename_and_ack_are_separate_observations", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	f: Fixture
	defer testing.expect(t, close_fixture(s, &f, home))
	if !testing.expect(t, open_fixture(s, &f, home, context.allocator)) {return}
	idle, read := wh.desktop_slot_read(f.dir, 0)
	if !testing.expect(t, same(s, "slot.idle", wh.Desktop_Slot_Read.Valid, read)) {return}
	record := wh.Desktop_Record{
		slot = 0, ticket = 1, generation = 1,
		child = wh.desktop_pid(), child_birth = wh.desktop_birth(wh.desktop_pid()),
		binding = {app = {f.stamp.root.device, f.stamp.root.inode}, lifetime = idle.lifetime,
			mode = 2, store = {f.target.binding.root.device, f.target.binding.root.inode},
			number = 1, operation = {0 = 1}},
	}
	intent, written := wh.desktop_slot_write(f.dir, idle, wh.desktop_slot_record(record, .Intent))
	if !testing.expect(t, same(s, "slot.intent.write", true, written)) {return}
	_, early := wh.desktop_slot_write(f.dir, intent, wh.desktop_slot_record(record, .Confirmed))
	testing.expect(t, same(s, "slot.confirmed.before_prepare", false, early))
	still_intent, status := wh.desktop_slot_read(f.dir, 0)
	testing.expect(t, same(s, "slot.refusal.read", wh.Desktop_Slot_Read.Valid, status))
	testing.expect(t, same(s, "slot.refusal.record", intent, still_intent))

	s.step = 1
	probe := Sync_Readback{site = s, t = t, dir = f.dir, slotted = intent}
	prepared, saved := wh.desktop_slot_write(f.dir, intent, wh.desktop_slot_record(record, .Prepared), observe_rename, &probe)
	if !testing.expect(t, same(s, "slot.prepared.write", true, saved)) {return}
	testing.expect(t, same(s, "slot.prepared.hooks", 4, probe.seen))
	reopened, current := wh.desktop_slot_read(f.dir, 0, true)
	testing.expect(t, same(s, "slot.prepared.read", wh.Desktop_Slot_Read.Valid, current))
	testing.expect(t, same(s, "slot.prepared.record", prepared, reopened))

	s.step = 2
	pair, opened := wh.desktop_socket_pair()
	if !testing.expect(t, same(s, "ack.pair", true, opened)) {return}
	writer := wh.Desktop_Channel{fd = pair[0]}
	reader := wh.Desktop_Channel{fd = pair[1]}
	defer testing.expect(t, same(s, "ack.writer.close", true, wh.desktop_channel_close(&writer)))
	defer testing.expect(t, same(s, "ack.reader.close", true, wh.desktop_channel_close(&reader)))
	ack := wh.Desktop_Frame{record, .Prepared_Ack}
	if !testing.expect(t, same(s, "ack.queue", true, wh.desktop_queue(&writer, ack))) {return}
	before, queued := wh.desktop_receive(&reader)
	testing.expect(t, same(s, "ack.unflushed.io", wh.Desktop_IO.Waiting, queued))
	testing.expect(t, same(s, "ack.unflushed.frame", wh.Desktop_Frame{}, before))
	flushed := wh.desktop_flush(&writer)
	started := wh.now_ms()
	for flushed == .Waiting && wh.now_ms() - started < 1000 {
		wh.desktop_sleep()
		flushed = wh.desktop_flush(&writer)
	}
	if !testing.expect(t, same(s, "ack.flush", wh.Desktop_IO.Ready, flushed)) {return}
	got, received := wh.desktop_receive(&reader)
	started = wh.now_ms()
	for received == .Waiting && wh.now_ms() - started < 1000 {
		wh.desktop_sleep()
		got, received = wh.desktop_receive(&reader)
	}
	testing.expect(t, same(s, "ack.received.io", wh.Desktop_IO.Ready, received))
	testing.expect(t, same(s, "ack.received.frame", ack, got))

	s.step = 3
	testing.expect(t, same(s, "ack.reader.loss", true, wh.desktop_channel_close(&reader)))
	testing.expect(t, same(s, "ack.writer.quiet_after_loss", false, wh.desktop_quiet(&writer)))
	after_loss, read_loss := wh.desktop_slot_read(f.dir, 0)
	testing.expect(t, same(s, "slot.loss.read", wh.Desktop_Slot_Read.Valid, read_loss))
	testing.expect(t, same(s, "slot.loss.record", prepared, after_loss))
}
