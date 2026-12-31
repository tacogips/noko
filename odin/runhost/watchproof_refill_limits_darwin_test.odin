#+build darwin
#+test
package runhost

import "core:os"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rc "../recovery"
import rs "../runstate"

@(private = "file")
wp_drain_issue :: proc(t: ^testing.T, f: ^Watchproof_Fixture, item: u32) -> (rs.Key, bool) {
	f.now += 1
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Reserve}}), Adv.Committed) {return {}, false}
	key := f.keys[item + 1]
	if !testing.expect(t, key != {} && key.ticket.item == item && key.ticket.serial == item + 2) {return {}, false}
	f.now += 1
	if !testing.expect_value(t, wp_claim(f, key), Adv.Committed) {return {}, false}
	f.now += 1
	return key, testing.expect_value(t, wp_keyed(f, key, .Start), Adv.Committed)
}

@(private = "file")
wp_drain_limit :: proc(t: ^testing.T, count: u32, window: bool) {
	maximum: u32 = fr.WINDOW_MAX_ITEMS if window else fr.MAX_ITEMS
	if !testing.expect(t, count >= 2 && count <= maximum) {return}
	buf: [posix.PATH_MAX + 1]u8
	root := wp_root(t, &buf)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil)
	f, err := new(Watchproof_Fixture)
	if !testing.expect(t, err == nil) {return}
	defer wp_close(t, f)
	limit := count + 2
	if !wp_open(t, f, root, count, 2, limit, window) {return}
	first, started := wp_seed_started(t, f)
	if !started {return}

	// Keep worker zero live while repeatedly filling the other slot. Wait
	// for the actual issued key and drain each successor before moving on.
	for item in u32(1) ..< count {
		key, ok := wp_drain_issue(t, f, item)
		if !ok {return}
		f.now += 1
		if !testing.expect_value(t, wp_complete(f, key, {true, u64(item)}, true, "none"), Adv.Committed) {return}
	}
	if !testing.expect(t, len(rs.active_view(f.s.head)) == 1 && rs.active_view(f.s.head)[0].key == first) {return}
	f.now += 1
	if !testing.expect_value(t, wp_complete(f, first, {present = true}, true, "none"), Adv.Committed) {return}
	f.now += 1
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Reserve}}), Adv.Committed) {return}
	s := f.s
	join := f.keys[count + 1]
	if !testing.expect(t, join.ticket.serial == limit && s.head.scheduler.used == limit &&
	                   s.watch.current.budget.issued == limit && s.watch.current.budget.nudges == 0 &&
	                   s.watch.current.budget.replacements == 0) {return}
	kind, input, ready := watch_input(s, join)
	if !testing.expect(t, kind == .Pass && ready) || !wp_check_join_bytes(t, input, count) {return}
	sink := ref_of(transmute([]u8)input)
	if !wp_replay(t, f) {return}

	for generation in u32(2) ..= 3 {
		f.now += 1
		adv, ok := wp_rebuild(t, f)
		rotated := f.keys[count + 1]
		entry, live := watch_active(s.head, rotated)
		if !testing.expect(t, ok && adv == .Committed && live && rotated.ticket == join.ticket &&
		                   rotated.attempt > join.attempt && f.generations[count + 1] == generation &&
		                   entry.reservation_revision == s.head.revision && entry.dispatch_revision == 0 &&
		                   s.watch.current.budget.issued == limit, "maximum join recovery has zero debit") {return}
		join = rotated
		_, joined_input, valid := watch_input(s, join)
		if !testing.expect(t, valid && ref_of(transmute([]u8)joined_input) == sink) {return}
	}
	f.now += 1
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Dispatch, key = join}}), Adv.Committed) {return}
	f.now += 1
	if !testing.expect_value(t, wp_advance(f, {event = {op = .Complete, key = join, outcome = .Success}}), Adv.Committed) {return}
	totals := rc.Totals{units = u64(count) * u64(count - 1) / 2, launches = count, reported_n = count, zero_n = 1}
	if !testing.expect(t, s.head.terminal.cause == .Succeeded && s.head.terminal.used == limit &&
	                   s.head.terminal.sink == sink && s.head.terminal.uncertain_count == 0) ||
	   !testing.expect_value(t, watch_fold_totals(s.watch.current), totals) {return}
	_ = wp_replay(t, f)
}

when #config(NOKO_WATCHPROOF_REPLAY, false) {
	@(test)
	watchproof_refill_maximum_static_drain :: proc(t: ^testing.T) {
		wp_drain_limit(t, fr.MAX_ITEMS, false)
	}

	@(test)
	watchproof_refill_maximum_window_drain :: proc(t: ^testing.T) {
		wp_drain_limit(t, fr.WINDOW_MAX_ITEMS, true)
	}
}
