#+build darwin
#+test
package runhost

import "core:os"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rc "../recovery"
import rs "../runstate"
import st "../runstore"
import wp "../../tests/watchproof/witness"
import q "../../vendor/raven/quint-odin"

@(private)
wp_model_key :: proc(f: ^Watchproof_Fixture, key: rs.Key) -> wp.Key {
	serial := key.ticket.serial
	if serial == 0 || serial > len(f.history) {return {0, -1, 0}}
	item := -1
	kind := fr.plan_node_kind(f.s.binding.plan, key.ticket.step)
	if kind == .Agent {item = int(key.ticket.item)}
	if kind == .Pass {item = -2}
	for historical, i in f.history[serial - 1][:f.generations[serial - 1]] {
		if historical == key {return {serial, item, u32(i + 1)}}
	}
	return {serial, item, 0}
}

// The witness reserves route 1 for Codex. The persisted scalar uses the
// host's one-based Grant_Route, and the manifest uses its own wire enum.
@(private = "file")
wp_model_route :: proc(route: u32) -> u32 {
	return 1 if route == u32(fr.Grant_Route.Codex) + 1 else 0
}

@(private)
wp_historical_usage :: proc(f: ^Watchproof_Fixture, key: rs.Key, a: wp.Action) -> Adv {
	if key == {} {return .Error}
	s, fold := f.s, f.s.watch.current
	i := key.ticket.serial - 1
	ref := f.retired_images[i]
	n, reason := watch_read_blob(s.host_fd, s.device, ref, fold.image[:])
	if reason != .None || watch_line(fold, key.ticket) != nil {return .Error}
	want := rc.Restore_Expect{s.identity, f.retired_revisions[i], ref.hash}
	if rc.restore_watch(&fold.next, &fold.paired, fold.image[:n], want, s.header, fold.policy) != .Ok {
		return .Error
	}
	f.engine = rc.replay_watch_input(&fold.next, &fold.paired, s.head, {
		sample = {now_ms = a.at}, route = fold.route,
		request = {id = a.engine_id, op = .Usage, key = key, cost = {a.cost == "reported", a.value}},
	})
	if f.engine.committed || f.engine.effect != {} {return .Error}
	if f.engine.status == .Idle {return .Idle}
	return .Error
}

@(private)
wp_frozen_usage :: proc(f: ^Watchproof_Fixture, key: rs.Key, a: wp.Action) -> Adv {
	if key == {} {return .Error}
	s := f.s
	fold := s.watch.current
	line := watch_line(fold, key.ticket)
	if line == nil {return .Error}
	row := Watch_Settlement{
		key = key, cost = {a.cost == "reported", a.value},
		evidence = {reason = .Cancelled, cleanup = .Succeeded, turn_ran = true, terminal_receipt = true},
	}
	f.suffix_reason = watch_suffix_select(s, row)
	if f.suffix_reason != .None {return .Error}
	f.engine = rc.replay_watch_input(&line.engine, &fold.next, s.head, {
		sample = {now_ms = line.engine.last_ms}, route = fold.route,
		request = {id = a.engine_id, op = .Usage, key = key, cost = row.cost},
	})
	return .Committed
}

// Put a correctly chained duplicate into this private fixture, then
// remove it before the next action. The fresh fold must consume the first
// receipt and reject the second while preserving the selected head.
@(private = "file")
wp_probe_duplicate_suffix :: proc(t: ^testing.T, f: ^Watchproof_Fixture, a: wp.Action) -> bool {
	s := f.s
	suffix := s.watch.suffix
	key := wp_key(f, a.key)
	line := watch_line(s.watch.current, key.ticket)
	if !testing.expect(t, suffix.count == 1 && line != nil && line.suffix_settled) {return false}
	row := Watch_Settlement{
		key = key, cost = {a.cost == "reported", a.value}, image = line.image,
		evidence = {reason = .Cancelled, cleanup = .Succeeded, turn_ran = true, terminal_receipt = true},
	}
	bytes := watch_suffix_encode(s.stamp.digest, suffix.last, row)
	buf: [14]u8
	name := watch_suffix_name(&buf, suffix.count)
	name_buf, ok := name_buffer(name)
	if !testing.expect(t, ok) ||
	   !testing.expect_value(t, write_immutable(s.host_fd, name, bytes[:], s.device), st.Reason.None) {return false}
	rejected := wp_replay(t, f, suffix_verdict = .Corrupt)
	removed := posix.unlinkat(posix.FD(s.host_fd), cname_of(&name_buf), {})
	synced := posix.fsync(posix.FD(s.host_fd))
	return testing.expect(t, removed == .OK && synced == .OK, "remove duplicate suffix fixture") && rejected
}

@(private)
Watchproof_Rows :: struct {
	expected: q.List,
	fixture: ^Watchproof_Fixture,
	t: ^testing.T,
	fold: ^Watch_Fold,
	n: int,
	opened_at, opening_room, batch: u32,
	slots: [fr.MAX_CONCURRENCY]rs.Key,
	workers: [fr.MAX_CONCURRENCY]Watchproof_Worker,
	terminal: rs.Record,
}

@(private)
wp_check_row :: proc(ctx: rawptr, before, after: ^rs.Workspace, previous, selected, attachment: st.Digest, r: rs.Record) -> bool {
	scan := (^Watchproof_Rows)(ctx)
	fold, f, t := scan.fold, scan.fixture, scan.t
	if scan.n >= len(scan.expected) {return false}
	value, shaped := q.expect_record(scan.expected[scan.n])
	row, err := wp.decode_row(value)
	if shaped != nil || err != nil {return false}
	scan.n += 1
	if !watch_fold_record(fold, before, after, previous, selected, attachment, r) {return false}

	actual := wp.Trace_Row{sample = r.now_ms, cost = "none", key = {0, -1, 0}}
	key := r.event.key
	#partial switch r.event.op {
	case .Reserve:
		if r.issued_count == 0 {
			if r.terminal.cause != .Step_Limit || r.event != (rs.Event{op = .Reserve}) {return false}
			actual.kind = "Stop"
		} else {
			if r.issued_count != 1 {return false}
			key = r.issued[0]
			actual.kind, actual.issued_count = "Reserve", r.issued_count
			if fr.plan_node_kind(f.s.binding.plan, key.ticket.step) == .Agent {
				if key.ticket.item % f.width == 0 {
					scan.opened_at = key.ticket.item
					scan.opening_room = before.header.limit - before.scheduler.used
					scan.batch = min(f.width, f.count - key.ticket.item)
				}
				for &slot in scan.slots {
					if slot != {} {continue}
					slot = key
					break
				}
			}
		}
	case .Recover:
		if r.issued_count != 1 || r.closed_count != 0 {return false}
		actual.kind, key = "Recover", r.issued[0]
		entry, live := watch_active(after, key)
		if !live || entry.phase != .Reserved || entry.reservation_revision != r.revision ||
		   entry.dispatch_revision != 0 {return false}
	case .Stop:
		if !(r.event.reason == .Cancel && r.terminal.cause == .Cancelled ||
		     r.event.reason == .Watch_Budget && r.terminal.cause == .Step_Limit) {return false}
		actual.kind = "Stop"
	case .Complete:
		if r.event.outcome == .Timeout {
			if r.terminal.cause != .Timeout || r.terminal.decisive != key ||
			   r.closed_count == 0 || r.closed[0].disposition != .Failure ||
			   r.closed[0].failure != .Timeout {return false}
			actual.kind, key = "Stop", {}
		} else {
			if r.event.outcome != .Success || r.closed_count != 1 ||
			   r.closed[0].disposition != .Success {return false}
			actual.kind = "Complete"
			for &slot in scan.slots {if slot == key {slot = {}}}
		}
	case .Dispatch:
		actual.kind, actual.epoch = "Dispatch", r.revision - 1
	case .Watch_Meta:
	case .Replace_Reserve:
		if r.issued_count != 1 || r.issued[0].ticket != key.ticket {return false}
		actual.kind = "Replace_Reserve"
		for &slot in scan.slots {if slot == key {slot = r.issued[0]}}
	case: return false
	}

	delta := fold.reader.last
	if delta.count == 1 && delta.changes[0].input != {} {
		change := delta.changes[0]
		input, ok := watch_replay_scalar(fold, change.input, r)
		if !ok || change.key != key || change.sequence != 0 || input.route != fold.route {return false}
		actual.epoch, actual.engine_id = change.epoch - 1, input.request.id
		effect := rc.Effect_Kind(change.decision & 255)
		reason := rc.Reason((change.decision >> 8) & 255)
		status := rc.Status((change.decision >> 16) & 255)
		required := rc.Effect_Kind.None
		required_reason := rc.Reason.None
		#partial switch input.request.op {
		case .Claim:
			if r.event.op != .Dispatch || input.session != {} {return false}
			required = .Launch
		case .Start:
			if r.event.op != .Watch_Meta || input.session != {} {return false}
			actual.kind = "Start"
		case .Heartbeat:
			if r.event.op != .Watch_Meta || input.session.bound != change.epoch {return false}
			actual.kind, actual.route, actual.session = "Heartbeat", wp_model_route(input.route), u32(input.session.state)
		case .Tick:
			if r.event.op != .Watch_Meta {return false}
			if effect == .Send_Nudge {
				actual.kind, actual.route, actual.session = "Nudge", wp_model_route(input.route), u32(input.session.state)
				required = .Send_Nudge
			} else {
				actual.kind, required = "Stop_Attempt", .Stop_Attempt
				required_reason = .Stalled
			}
		case .Nudge_Result:
			if r.event.op != .Watch_Meta || input.request.nudge != .Delivered {return false}
			actual.kind, actual.route, actual.session = "Nudge_Result", wp_model_route(input.route), u32(input.session.state)
		case .Complete, .Stop_Confirmed:
			if input.session != {} {return false}
			if r.event.op == .Watch_Meta {actual.kind = "Watch_Meta"}
			actual.route, actual.session = wp_model_route(input.route), u32(input.session.state)
			actual.teardown = input.teardown.joined
			actual.cost = "unknown"
			if input.request.op == .Stop_Confirmed &&
			   input.teardown != (rc.Teardown{key = key, exited = true, joined = true, retired = true, effects = .None_Outstanding}) {return false}
			if input.request.op == .Complete && input.teardown != {} {return false}
		case: return false
		}
		if !testing.expectf(t, status == .Applied && reason == required_reason && effect == required &&
		                    change.charge == u32(effect == .Send_Nudge || r.event.op == .Replace_Reserve),
		                    "row %d %s status/reason/effect/charge got %v/%v/%v/%d",
		                    scan.n, actual.kind, status, reason, effect, change.charge) {return false}
		if change.accounting != {} {
			usage, decoded := watch_replay_scalar(fold, change.accounting, r)
			if !decoded || usage.request.op != .Usage || usage.request.key != key ||
			   usage.route != input.route || usage.sample != input.sample || usage.session != input.session ||
			   usage.teardown != input.teardown || usage.request.id != actual.engine_id + 1 {return false}
			actual.usage_id, actual.units = usage.request.id, usage.request.cost.units
			actual.cost = "reported" if usage.request.cost.present else "absent"
		}
		if change.engine_after != max(actual.engine_id, actual.usage_id) {return false}
	} else if delta.count != 0 {
		if r.event.op != .Reserve || delta.count != 1 || delta.changes[0].engine_after != rc.INIT_REVISION ||
		   delta.changes[0].key != key {return false}
	}
	if r.terminal.cause != .None {scan.terminal = r}
	if r.terminal.cause == .None && actual.kind != "Watch_Meta" {
		for slot, i in scan.slots {
			worker, ok := wp_worker(fold, after, slot)
			if !ok {return false}
			scan.workers[i] = worker
		}
	}
	actual.key = wp_model_key(f, key)
	return testing.expectf(t, r.revision == u64(scan.n) + 1 && actual == row,
	                       "selected row %d expected %v, got %v (scheduler %v)", scan.n, row, actual, r.event)
}

@(private)
Watchproof_Worker :: struct {
	key: rs.Key,
	epoch, engine_id, units: u64,
	phase, session: string,
}

@(private = "file")
wp_worker :: proc(fold: ^Watch_Fold, head: ^rs.Workspace, key: rs.Key) -> (Watchproof_Worker, bool) {
	if key == {} {return {phase = "empty", session = "Absent"}, true}
	line := watch_line(fold, key.ticket)
	entry, live := watch_active(head, key)
	if !live || line == nil || line.key != key {return {}, false}
	total := rc.inspect(&line.engine).totals
	worker := Watchproof_Worker{key = key, engine_id = line.engine.revision, units = total.units,
	                           phase = "reserved", session = "Absent"}
	if total.overflow {return {}, false}
	if entry.phase == .Reserved {return worker, entry.dispatch_revision == 0 && line.session == .Absent}
	if entry.phase != .Dispatched || entry.dispatch_revision == 0 || entry.dispatch_revision != line.epoch {return {}, false}
	worker.epoch = line.epoch - 1
	if line.session == .Live_Conversational {worker.session = "Live_Conversational"}
	if line.session != .Absent && line.session != .Live_Conversational {return {}, false}
	for attempt in line.engine.attempts[:line.engine.attempt_n] {
		if attempt.key != key {continue}
		#partial switch attempt.phase {
		case .Claimed: worker.phase = "dispatched"
		case .Started: worker.phase = "started"
		case .Stopping:
			#partial switch attempt.plan {
			case .Rerun: worker.phase = "Rerun"
			case .Handover: worker.phase = "Handover"
			case: return {}, false
			}
		case: return {}, false
		}
		return worker, true
	}
	return {}, false
}

@(private = "file")
wp_integer :: proc(t: ^testing.T, state: q.Record, name: string, actual: $T) -> bool {
	want, err := q.expect_int(q.field_value(state, name), T)
	return testing.expectf(t, err == nil && want == actual, "%s expected %v, got %v", name, want, actual)
}

@(private = "file")
wp_string :: proc(t: ^testing.T, state: q.Record, name, actual: string) -> bool {
	want, err := q.expect_string(q.field_value(state, name))
	return testing.expectf(t, err == nil && want == actual, "%s expected %s, got %s", name, want, actual)
}

@(private = "file")
wp_bool :: proc(t: ^testing.T, state: q.Record, name: string, actual: bool) -> bool {
	want, err := q.expect_bool(q.field_value(state, name))
	return testing.expectf(t, err == nil && want == actual, "%s expected %v, got %v", name, want, actual)
}

@(private = "file")
wp_check_set :: proc(t: ^testing.T, state: q.Record, name: string, actual: []bool, count: int) -> bool {
	items, err := q.expect_set(q.field_value(state, name))
	if !testing.expectf(t, err == nil && len(items) == count, "%s count expected %d, got %d", name, len(items), count) {
		return false
	}
	for v in items {
		i, index_err := q.expect_int(v, int)
		if !testing.expectf(t, index_err == nil && i >= 0 && i < len(actual) && actual[i], "%s item %d", name, i) {return false}
	}
	return true
}

@(private = "file")
wp_check_cursor :: proc(t: ^testing.T, f: ^Watchproof_Fixture, state: q.Record, scan: ^Watchproof_Rows) -> bool {
	s := f.s
	next, done_n, dropped_n, live_n: u32
	done, dropped: [fr.MAX_BUDGET]bool
	for key in f.keys {
		if key == {} || fr.plan_node_kind(s.binding.plan, key.ticket.step) != .Agent {continue}
		next += 1
		if receipt, exists := rs.receipt(s.head, key.ticket); exists {
			if receipt.disposition == .Success {
				done[key.ticket.item] = true
				done_n += 1
			} else if s.head.terminal.cause != .None &&
			          (receipt.disposition == .Uncertain || receipt.disposition == .Unlaunched ||
			           receipt.disposition == .Failure && scan.terminal.event.outcome == .Timeout) {
				dropped[key.ticket.item] = true
				dropped_n += 1
			} else {return false}
		} else {live_n += 1}
	}
	if !wp_integer(t, state, "next", next) || !wp_check_set(t, state, "done", done[:], int(done_n)) ||
	   !wp_check_set(t, state, "dropped", dropped[:], int(dropped_n)) {return false}
	join := f.keys[f.count + 1]
	joined := join != {}
	if !wp_bool(t, state, "joined", joined) {return false}
	source := f.keys[0]
	phase := "empty"
	if source != {} {
		if receipt, exists := rs.receipt(s.head, source.ticket); exists && receipt.disposition == .Success {
			phase = "done"
		} else if active, live := watch_active(s.head, source); live {
			phase = "reserved" if active.phase == .Reserved else "dispatched"
		} else {return false}
	}
	if !wp_string(t, state, "source", phase) {return false}
	if j := s.watch.window; j != nil {
		cache := journal_cache(j, s.head)
		if cache == nil {return false}
		cursor := &cache.cursor.window
		if !testing.expect(t, cursor.next == next && cursor.done == done_n && cursor.dropped == dropped_n &&
		                   cursor.live == live_n && cursor.joined == joined, "native window cursor") {return false}
		for slot, i in cursor.slots {
			if !slot.busy {continue}
			worker := scan.workers[i]
			if !testing.expect(t, worker.key.ticket == slot.ticket && slot.started == (worker.epoch != 0),
			                   "window slot and dispatch") {return false}
		}
	} else if !testing.expect(t, s.head.scheduler.wave.next == next && s.head.scheduler.wave.done == done_n,
	                          "native static cursor") {return false}

	reservation: u64
	if joined {
		entry, live := watch_active(s.head, join)
		if !testing.expect(t, live && entry.phase == .Reserved && entry.dispatch_revision == 0) {return false}
		reservation = entry.reservation_revision - 1
	}
	join_key, je := wp.decode_key(q.field_value(state, "joinActive"))
	if !testing.expect(t, je == nil && join_key == wp_model_key(f, join)) ||
	   !wp_integer(t, state, "joinRevision", reservation) {return false}
	outputs, oe := q.expect_list(q.field_value(state, "outputs"))
	if !testing.expect(t, oe == nil && len(outputs) == (int(f.count) if joined else 0)) {return false}
	if !joined {return true}
	_, text, valid := watch_input(s, join)
	return testing.expect(t, valid) && wp_check_join_bytes(t, text, f.count, outputs)
}

@(private)
wp_check_join_bytes :: proc(t: ^testing.T, text: string, count: u32, outputs: q.List = nil) -> bool {
	// Fixture payloads are distinct three-digit strings. Parse the observed
	// joined bytes, including delimiters and order.
	if !testing.expect(t, len(text) == 2 + int(count) * 5 + max(0, int(count) - 1) &&
	                   text[0] == '[' && text[len(text) - 1] == ']', "ordered join framing") {return false}
	for i in 0 ..< int(count) {
		at := i * 6 + 1
		if !testing.expect(t, text[at] == '"' && text[at + 4] == '"' &&
		                   (i == int(count) - 1 || text[at + 5] == ',')) {return false}
		item := 0
		for digit in text[at+1:at+4] {
			if digit < '0' || digit > '9' {return false}
			item = item * 10 + int(digit - '0')
		}
		if !testing.expect_value(t, item, i) {return false}
		if outputs != nil {
			modeled, err := q.expect_int(outputs[i], int)
			if !testing.expect(t, err == nil && modeled == item, "modeled ordered join output") {return false}
		}
	}
	return true
}

@(private = "file")
wp_check_slots :: proc(t: ^testing.T, f: ^Watchproof_Fixture, state: q.Record, workers: [fr.MAX_CONCURRENCY]Watchproof_Worker) -> bool {
	slots, err := q.expect_list(q.field_value(state, "slots"))
	if !testing.expect(t, err == nil && len(slots) == len(workers)) {return false}
	for original, i in workers {
		worker := original
		row, re := q.expect_record(slots[i])
		key, ke := wp.decode_key(q.field_value(row, "key"))
		if worker.key == {} {worker.phase, worker.session = "empty", "Absent"}
		if !testing.expectf(t, re == nil && ke == nil && key == wp_model_key(f, worker.key), "slot %d key", i) ||
		   !wp_integer(t, row, "index", i) || !wp_integer(t, row, "epoch", worker.epoch) ||
		   !wp_integer(t, row, "engineId", worker.engine_id) || !wp_integer(t, row, "lineUnits", worker.units) ||
		   !wp_string(t, row, "phase", worker.phase) || !wp_string(t, row, "session", worker.session) {return false}
	}
	return true
}

@(private = "file")
wp_check_totals :: proc(t: ^testing.T, f: ^Watchproof_Fixture, state: q.Record) -> bool {
	fold := f.s.watch.current
	totals := watch_fold_totals(fold)
	counts := fold.retired
	active_units: u64
	suffix, err := q.expect_set(q.field_value(state, "suffix"))
	if !testing.expect(t, err == nil && len(suffix) == f.s.watch.suffix.count) {return false}
	for &line in fold.lines {
		if line.key == {} {continue}
		got := rc.inspect(&line.engine).totals
		if !testing.expect(t, !got.overflow && got.units <= max(u64) - active_units, "exact active-line units") {return false}
		active_units += got.units
		counts.launches += got.launches
		counts.reported_n += got.reported_n
		counts.pending_n += got.pending_n
		counts.unreported_n += got.unreported_n
		counts.zero_n += got.zero_n
		found := false
		for raw in suffix {
			key, ke := wp.decode_key(raw)
			if ke != nil {return false}
			found = found || key == wp_model_key(f, line.key)
		}
		if !testing.expect_value(t, found, line.suffix_settled) {return false}
	}
	// Overflow leaves the aggregate units and counts unpublished. Individual
	// selected lineages and the retired ledger still have exact counts.
	if !totals.overflow && !testing.expect(t, totals.units == active_units + fold.retired.units &&
	   totals.launches == counts.launches && totals.reported_n == counts.reported_n &&
	   totals.pending_n == counts.pending_n && totals.unreported_n == counts.unreported_n &&
	   totals.zero_n == counts.zero_n) {return false}
	return wp_integer(t, state, "launched", counts.launches) &&
	       wp_integer(t, state, "reported", counts.reported_n) &&
	       wp_integer(t, state, "pending", counts.pending_n) &&
	       wp_integer(t, state, "unreported", counts.unreported_n) &&
	       wp_integer(t, state, "zero", counts.zero_n) &&
	       wp_integer(t, state, "retiredUnits", fold.retired.units) &&
	       wp_integer(t, state, "activeUnits", active_units) &&
	       wp_bool(t, state, "overflow", totals.overflow)
}

@(private = "file")
wp_observe_refill :: proc(t: ^testing.T, f: ^Watchproof_Fixture, a: wp.Action, adv: Adv, prior: st.Stamp) -> bool {
	s := f.s
	if a.op == "Stutter" {return testing.expect(t, s.stamp == prior && f.engine.effect == {} && f.usage.effect == {})}
	f.status, f.reason = "Idle", "None"
	#partial switch adv {
	case .Idle:
	case .Committed:
		f.status = "Prepared"
		if a.op == "Frozen_Usage" {
			f.status = "Accounted"
			if !testing.expect(t, s.stamp == prior && f.engine.status == .Duplicate &&
			                   f.engine.effect == {} && f.engine.prior_effect == {}, "selected suffix usage ID and zero effect") {return false}
		} else if !testing.expect(t, s.stamp.revision > prior.revision && s.stamp.digest != prior.digest) {return false}
	case .Frozen:
		if a.op != "Reopen" {return false}
	case .Error:
		f.status = "Refused"
		if !testing.expect_value(t, s.stamp, prior) {return false}
		if !testing.expect(t, f.engine.effect == {} && f.usage.effect == {}, "refusal effects") {return false}
		code := string(f.out.code[:f.out.code_len])
		if f.scheduler == .Stale && a.op == "Complete" && a.slot == -1 && code == "invalid_validate" {
			f.reason = "Stale"
		} else if a.op == "Usage" && f.engine.status == .Conflict && f.engine.reason == .Usage_Conflict {
			f.status, f.reason = "Conflict", "Usage_Conflict"
		} else if a.op == "Frozen_Usage" && f.suffix_reason == .Invalid {
			if !wp_probe_duplicate_suffix(t, f, a) {return false}
			f.reason = "Corrupt"
		} else if a.op == "Complete" && code == "invalid_stage" && f.usage.status == .Invalid &&
		          f.usage.reason == .Usage_Overflow && !f.usage.committed {
			f.status, f.reason = "Invalid", "Usage_Overflow"
		} else if a.op == "Complete" && code == "corrupt_stage" && a.tamper == "none" {
			line := watch_line(s.watch.current, wp_key(f, a.key).ticket)
			if line == nil || !f.usage.committed || f.usage.status != .Applied {return false}
			total := rc.inspect(&s.watch.current.paired).totals
			if total.overflow || total.units <= max(u64) - s.watch.current.retired.units {return false}
			f.reason = "Retired_Add"
		} else if a.op == "Complete" && a.tamper != "none" {
			// A sibling key cannot settle on this engine. The other
			// substitutions are admissible Usage requests in isolation
			// and fail when the fold binds the pair.
			want := "invalid_stage" if a.tamper == "key" else "corrupt_stage"
			if !testing.expectf(t, code == want && f.usage.committed && f.usage.status == .Applied,
			                    "paired %s substitution expected %s, got %s", a.tamper, want, code) {return false}
			f.reason = "Corrupt"
		} else {return testing.expectf(t, false, "%s unexpected refusal %s engine %v usage %v", a.op, code, f.engine, f.usage)}
	case: return false
	}
	if a.op == "Reopen" {
		f.status = "Reopened"
		return testing.expect(t, s.stamp.cursor != prior.cursor && s.stamp.generation == prior.generation)
	}
	if adv == .Idle && !testing.expect(t, s.stamp == prior && f.engine.effect == {}, "idle leaves head and effects unchanged") {return false}
	switch a.op {
	case "Dispatch":
		if a.slot >= 0 {
			e := f.engine.effect
			key := wp_key(f, a.key)
			if !testing.expect(t, f.engine.committed && f.engine.status == .Applied && e.kind == .Launch &&
			                   e.key == key && e.input_rev != 0 && e.final_bytes != 0 &&
			                   e.ordinal == 0 && e.reason == .None, "claim launch right") {return false}
		}
	case "Start", "Heartbeat", "Nudge_Result":
		if !testing.expect(t, f.engine.committed && f.engine.status == .Applied && f.engine.effect == {},
		                   "keyed observation has zero effect") {return false}
	case "Complete":
		if a.slot >= 0 && !testing.expect(t, f.engine.committed && f.engine.status == .Applied && f.engine.effect == {} &&
		   (f.usage.committed == (a.cost != "unknown")) && f.usage.effect == {}, "completion and accounting have zero effect") {return false}
	case "Tick":
		if !testing.expect(t, f.engine.committed && f.engine.effect.key == wp_key(f, a.key), "tick effect key") {return false}
		if a.mode == "Nudge" {
			if !testing.expect(t, f.engine.effect.kind == .Send_Nudge && f.engine.effect.ordinal == 1) {return false}
			f.reason = "Applied" if f.budget == .Applied else "Root_Limit"
			return f.budget == .Applied || f.budget == .Root_Limit
		}
		if !testing.expect(t, f.engine.effect.kind == .Stop_Attempt && f.engine.effect.reason == .Stall) {return false}
		line := watch_line(s.watch.current, f.engine.effect.key.ticket)
		if line == nil {return false}
		idx := mon_attempt(&line.engine, f.engine.effect.key)
		return testing.expect(t, idx >= 0 && ((a.mode == "Rerun" && line.engine.attempts[idx].plan == .Rerun) ||
		                        (a.mode == "Handover" && line.engine.attempts[idx].plan == .Handover)))
	case "Stop_Confirmed":
		if !testing.expect(t, f.engine.committed && f.engine.status == .Applied && f.engine.effect == {},
		                   "confirmed stop has zero effect") {return false}
		#partial switch f.budget {
		case .Applied: f.reason = "Applied"
		case .Restart_Cap: f.reason = "Restart_Cap"
		case .Root_Limit: f.reason = "Root_Limit"
		case: return false
		}
	case "Cancel": f.reason = fmt_cause(s.head.terminal.cause)
	case "Reserve", "Join":
		if f.issue_denied && a.op == "Reserve" {f.reason = "Root_Limit"}
		else {f.reason = fmt_cause(s.head.terminal.cause)}
	case "Usage":
		if adv == .Idle && !testing.expect(t, f.engine.status == .Idle && f.engine.reason == .None && !f.engine.committed) {
			return false
		}
	}
	return true
}

@(private = "file")
wp_check_refill :: proc(t: ^testing.T, f: ^Watchproof_Fixture, state: q.Record) -> bool {
	head, err := wp.decode_head(state)
	s := f.s
	w := s.watch.current
	if !testing.expect(t, err == nil) ||
	   !testing.expect_value(t, head.rev + 1, s.head.revision) ||
	   !testing.expect(t, head.issued == w.budget.issued && head.issued == s.head.scheduler.used) ||
	   !testing.expect_value(t, head.nudges, w.budget.nudges) ||
	   !testing.expect_value(t, head.replacements, w.budget.replacements) ||
	   !wp_string(t, state, "status", f.status) || !wp_string(t, state, "reason", f.reason) ||
	   !wp_string(t, state, "term", fmt_cause(s.head.terminal.cause)) ||
	   !wp_string(t, state, "mode", "Window" if s.header.watch == .Window else "Normal") ||
	   !wp_string(t, state, "lane", f.lane) || !wp_integer(t, state, "size", f.count) ||
	   !wp_integer(t, state, "width", f.width) || !wp_integer(t, state, "limit", w.budget.limit) ||
	   !wp_integer(t, state, "cap", w.budget.replacement_cap) || !wp_integer(t, state, "reopens", f.reopens) {return false}
	scan := Watchproof_Rows{expected = head.rows, fixture = f, t = t}
	return wp_replay(t, f, &scan) && testing.expect_value(t, scan.n, len(head.rows)) &&
	       wp_integer(t, state, "openedAt", scan.opened_at) &&
	       wp_integer(t, state, "openingRoom", scan.opening_room) && wp_integer(t, state, "batch", scan.batch) &&
	       wp_check_slots(t, f, state, scan.workers) && wp_check_cursor(t, f, state, &scan) && wp_check_totals(t, f, state)
}

@(private = "file")
fmt_cause :: proc(cause: rs.Cause) -> string {
	#partial switch cause {
	case .None: return "None"
	case .Cancelled: return "Cancelled"
	case .Timeout: return "Timeout"
	case .Ambiguous: return "Ambiguous"
	case .Step_Limit: return "Step_Limit"
	}
	return "Unexpected"
}

@(private = "file")
wp_check_unconfigured :: proc(t: ^testing.T, f: ^Watchproof_Fixture, state: q.Record) -> bool {
	head, err := wp.decode_head(state)
	join, je := wp.decode_key(q.field_value(state, "joinActive"))
	outputs, oe := q.expect_list(q.field_value(state, "outputs"))
	suffix, se := q.expect_set(q.field_value(state, "suffix"))
	if !testing.expect(t, f.s == nil && err == nil && head.rev == 0 && head.issued == 0 &&
	                   head.nudges == 0 && head.replacements == 0 && je == nil && join == (wp.Key{0, -1, 0}) &&
	                   oe == nil && len(outputs) == 0 && se == nil && len(suffix) == 0) {return false}
	fields := [?]string{"next", "joinRevision", "openedAt", "openingRoom", "batch", "reopens",
	                       "launched", "pending", "reported", "unreported", "zero", "activeUnits", "retiredUnits"}
	for field in fields {
		if !wp_integer(t, state, field, u64(0)) {return false}
	}
	return wp_string(t, state, "lane", "none") && wp_string(t, state, "mode", "Normal") &&
	       wp_string(t, state, "source", "empty") && wp_string(t, state, "term", "None") &&
	       wp_string(t, state, "status", "Idle") && wp_string(t, state, "reason", "None") &&
	       wp_integer(t, state, "size", 3) && wp_integer(t, state, "width", 2) &&
	       wp_integer(t, state, "limit", 4) && wp_integer(t, state, "cap", 1) &&
	       wp_bool(t, state, "joined", false) && wp_bool(t, state, "overflow", false) &&
	       wp_check_slots(t, f, state, {}) && wp_check_set(t, state, "done", nil, 0) &&
	       wp_check_set(t, state, "dropped", nil, 0)
}

@(private = "file")
WP_REFILL_STATE_FIELDS := [?]string{
	"lane", "mode", "size", "width", "limit", "cap", "source", "next", "done", "dropped", "slots",
	"joined", "joinActive", "joinRevision", "outputs", "openedAt", "openingRoom", "batch",
	"head", "status", "reason", "term", "reopens", "launched", "pending", "reported",
	"unreported", "zero", "activeUnits", "retiredUnits", "overflow", "suffix",
}

@(private = "file")
watchproof_refill_witness_case :: proc(t: ^testing.T) {
	path := os.get_env_alloc("NOKO_WATCHPROOF_REFILL_ITF", context.allocator)
	defer delete(path)
	if !testing.expect(t, path != "", "set NOKO_WATCHPROOF_REFILL_ITF to a refill ITF file") {return}
	trace: q.Trace
	defer q.destroy_trace(&trace)
	err, io := q.read_trace(&trace, path, context.allocator)
	if !testing.expect(t, err == nil && io == nil && len(trace.states) >= 1) {return}

	dir_buf: [posix.PATH_MAX + 1]u8
	root := wp_root(t, &dir_buf)
	if root == "" {return}
	defer testing.expect(t, os.remove_all(root) == nil, "remove private watchproof store")
	f, alloc := new(Watchproof_Fixture)
	if !testing.expect(t, alloc == nil) {return}
	defer wp_close(t, f)
	for raw, step in trace.states {
		row, row_err := q.expect_record(raw)
		act, act_err := wp.decode_action(row, .Refill)
		state, state_err := q.expect_record(q.field_value(row, "s"))
		if !testing.expectf(t, row_err == nil && act_err == nil && state_err == nil &&
		                    q.require_exact_fields(state, WP_REFILL_STATE_FIELDS[:]) == nil,
		                    "%s step %d invalid ITF", path, step) {return}
		if step == 0 {
			if !testing.expect(t, act.op == "init") || !wp_check_unconfigured(t, f, state) {return}
			continue
		}
		if f.s == nil {
			if act.op == "Stutter" {
				if !wp_check_unconfigured(t, f, state) {return}
				continue
			}
			if !testing.expect(t, act.op == "configure" && (act.mode == "Window" || act.mode == "Normal")) ||
			   !wp_open(t, f, root, act.size, act.width, act.limit, act.mode == "Window") {return}
			f.lane, f.status, f.reason = act.lane, "Idle", "None"
			if !wp_check_refill(t, f, state) {
				testing.expectf(t, false, "%s step %d configure", path, step)
				return
			}
			continue
		}
		prior := f.s.stamp
		f.engine, f.usage, f.suffix_reason, f.budget, f.scheduler = {}, {}, .None, .Invalid, .Invalid
		adv: Adv
		handled: bool
		if act.op == "Reopen" {
			f.now = act.at
			adv, handled = wp_rebuild(t, f)
		} else {
			adv, handled = wp_apply_refill(f, act)
		}
		if !testing.expectf(t, handled, "%s step %d %s has no native action", path, step, act.op) ||
		   !wp_observe_refill(t, f, act, adv, prior) ||
		   !wp_check_refill(t, f, state) {
			testing.expectf(t, false, "%s step %d %s", path, step, act.op)
			return
		}
	}
}

when #config(NOKO_WATCHPROOF_REPLAY, false) {
	@(test)
	watchproof_refill_witness :: proc(t: ^testing.T) {
		watchproof_refill_witness_case(t)
	}

}
