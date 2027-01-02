#+build darwin
package main

import "core:strconv"
import "core:sys/posix"
import approot "../../approot"
import ds "../../delegate/store"
import lc "../../localconfig"
import rh "../../runhome"
import host "../../runhost"
import rs "../../runstate"
import tui "../../tui"
import tc "../../tuicontrol"
import wb "../../workboard"
import wc "../../workcli"

@(private)
inspect_activity :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	#partial switch stamp.subject.kind {
	case .None:
		tui.inspect_add(page, "HOME drones", tc.inspect_key(.Drones))
		tui.inspect_add(page, "HOME run steps", tc.inspect_key(.Runs))
		if ctx.cfg.topics != "" {
			tui.inspect_add(page, "Explicit board drones", tc.inspect_key(.Board_Drones))
		} else {
			tui.inspect_add(page, "Board drone monitor unconfigured")
		}
		return .Ready
	case .Drones, .Drone: return inspect_drones(ctx, stamp, stop, page)
	case .Board_Drones, .Board_Drone: return inspect_board_drones(ctx, stamp, stop, page)
	case .Runs: return inspect_run_list(ctx, stamp, stop, page)
	case .Run, .Run_Step: return inspect_run(ctx, stamp, stop, page)
	}
	return .Refused
}

@(private)
inspect_drone_error :: proc(why: ds.Status) -> tui.Inspect_Status {
	switch why {
	case .Ok: return .Ready
	case .Absent: return .Unconfigured
	case .Busy: return .Busy
	case .Not_Found, .Stale: return .Removed
	case .Unsafe, .Foreign: return .Refused
	case .Io: return .Failed
	}
	return .Failed
}

@(private)
inspect_drones :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	h, status := open_home(false)
	if status != .Ok {return inspect_drone_error(status)}
	store, opened := ds.open_inspection(h.fd, h.path)
	result := inspect_drone_error(opened)
	if opened == .Ok {result = inspect_drone_rows(&h, &store, stamp, stop, page)}
	if !ds.close_checked(&store) {result = .Failed}
	if posix.close(posix.FD(h.fd)) != .OK {result = .Failed}
	delete(h.path)
	return result
}

@(private)
inspect_drone_rows :: proc(h: ^Home, store: ^ds.Store, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	st: posix.stat_t
	if posix.fstat(posix.FD(h.fd), &st) != .OK {return .Failed}
	selected := stamp.subject
	truncated := false
	device, inode := u64(u32(st.st_dev)), u64(st.st_ino)
	if selected.kind == .Drone {
		if selected.identity[0] != device || selected.identity[1] != inode {return .Removed}
		r, why := ds.get(store, tc.inspect_id(&selected))
		if why != .Ok {return inspect_drone_error(why)}
		tui.inspect_add(page, "HOME drone  standalone session")
		inspect_line(page, "%s  %s  %v  %v", r.id, r.topic, r.agent, r.state)
		inspect_line(page, "Cancellation requested %v  events %d  deadline %d Unix ms", r.cancel_requested, r.events, r.deadline_ms)
		tui.inspect_add(page, "Step journal unavailable for standalone drone")
	} else {
		rows, more, why := ds.recent(store, 100)
		if why != .Ok {return inspect_drone_error(why)}
		for r in rows {
			if tui.inspect_stopped(stop) {return .Refused}
			key := tc.inspect_key(.Drone, r.id)
			key.identity = {device, inode, 0, 0, 0, 0, 0, 0}
			inspect_item(page, key, "%s  %s  %v  %v  events %d", r.id, r.topic, r.agent, r.state, r.events)
		}
		truncated = more
	}
	pin, why := lc.pin_dir(h.path)
	if why != .None || pin.device != device || pin.inode != inode {return .Removed}
	return .Truncated if truncated else .Ready
}

@(private)
Inspect_Lease_View :: struct {
	page: ^tui.Inspect_Page,
	stop: tui.Inspect_Stop,
	detail: bool,
	last: wc.Delegation_Inspect_Row,
}

@(private)
inspect_lease_row :: proc(user: rawptr, row: wc.Delegation_Inspect_Row) -> bool {
	v := (^Inspect_Lease_View)(user)
	if tui.inspect_stopped(v.stop) {return false}
	v.last = row
	stored_name := row.name
	name := wb.name_string(&stored_name)
	if v.detail {
		inspect_line(v.page, "Task %d  %s  attempt %d  epoch %d", row.task, name, row.attempt, row.epoch)
		return inspect_line(v.page, "Phase %s  cancelled %v  deadline %d Unix s  board version %d",
			row.phase, row.cancelled, row.deadline, row.version)
	}
	if row.task > u64(max(i64)) {return false}
	key := tc.inspect_key(.Board_Drone, name, i64(row.task))
	key.identity = {row.device, row.inode, row.topic_device, row.topic_inode, row.attempt, row.epoch, 0, 0}
	return inspect_item(v.page, key, "Task %d  %s  %s  epoch %d", row.task, name, row.phase, row.epoch)
}

@(private)
inspect_board_drones :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	if ctx.cfg.topics == "" {return .Unconfigured}
	bot, valid := strconv.parse_u64(ctx.cfg.bot)
	topic, have_topic := wb.topic_make(ctx.cfg.topic)
	if !valid || !have_topic {return .Refused}
	key := stamp.subject
	v := Inspect_Lease_View{page = page, stop = stop, detail = key.kind == .Board_Drone}
	req := wc.Delegation_Inspection{user = &v, emit = inspect_lease_row}
	if v.detail {
		name, ok := wb.name_make(tc.inspect_id(&key))
		if !ok || key.number <= 0 {return .Refused}
		req.selected = {task = u64(key.number), name = name,
			device = key.identity[0], inode = key.identity[1],
			topic_device = key.identity[2], topic_inode = key.identity[3],
			attempt = key.identity[4], epoch = key.identity[5]}
		tui.inspect_add(page, "Explicit board drone")
	}
	status := wc.inspect_delegation(ctx.cfg.board, ctx.cfg.topics, bot, topic, &req)
	switch status {
	case .Ready, .Truncated:
		if v.last.task != 0 {
			if tui.inspect_stopped(stop) {return .Refused}
			board, board_error := lc.pin_dir(ctx.cfg.board)
			topics, topics_error := lc.pin_dir(ctx.cfg.topics)
			if board_error != .None || topics_error != .None ||
				board.device != v.last.device || board.inode != v.last.inode ||
				topics.device != v.last.topic_device || topics.inode != v.last.topic_inode {return .Removed}
		}
		return .Truncated if status == .Truncated else .Ready
	case .Busy: return .Busy
	case .Stale: return .Removed
	case .Failed: return .Failed
	case .Refused: return .Refused
	}
	return .Failed
}

@(private)
inspect_run_list :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	found, why := rh.numbers(ctx.home, context.allocator)
	defer delete(found)
	if why.reason != .None {return .Refused}
	if stamp.cursor < 0 || stamp.cursor > i64(len(found)) {return .Removed}
	start := int(stamp.cursor)
	end := min(len(found), start + 100)
	for run in found[start:end] {
		if tui.inspect_stopped(stop) {return .Refused}
		if run > u64(max(i64)) {continue}
		facts, failed := rh.inspect(ctx.home, run)
		if !facts.present && failed.reason == .None {continue}
		if !facts.private || failed.reason != .None {
			inspect_line(page, "Run %d  read refused", run)
			continue
		}
		path: [approot.MAX_PATH]u8
		root, ok := rh.root(ctx.home, run, path[:])
		if !ok {return .Failed}
		pin, reason := lc.pin_dir(root)
		if reason != .None {continue}
		key := tc.inspect_key(.Run, number = i64(run))
		key.identity = {pin.device, pin.inode, 0, 0, 0, 0, 0, 0}
		inspect_item(page, key, "Run %d  %s", run, "recorded" if facts.journal else "journal unavailable")
	}
	if end < len(found) {tui.inspect_add(page, "More runs", tc.inspect_key(.More), i64(end))}
	return .Ready
}

@(private)
Inspect_Run_View :: struct {
	page: ^tui.Inspect_Page,
	stop: tui.Inspect_Stop,
	selection: tc.Inspect_Key,
	origin: rs.Identity,
	revision: u64,
	model, truncated, removed: bool,
}

@(private)
inspect_run_rows :: proc(user: rawptr, snapshot: ^host.Inspection_Projection) -> bool {
	v := (^Inspect_Run_View)(user)
	if tui.inspect_stopped(v.stop) {return false}
	v.origin, v.revision, v.model = snapshot.origin, snapshot.run.revision, snapshot.model
	page := v.page
	key := v.selection
	chosen := tc.inspect_id(&key)
	if key.kind == .Run_Step && (key.digest != snapshot.origin.definition || key.provenance != snapshot.origin.policy) {
		v.removed = true
		return false
	}
	inspect_line(page, "HOME run %d  %s  journal revision %d  phase %v",
		snapshot.run.id, snapshot.run.workflow_id, snapshot.run.revision, snapshot.run.cause)
	if snapshot.run.wait_pending {tui.inspect_add(page, "Waiting for an answer")}
	if chosen == "" {
		for i in 0 ..< host.inspection_step_count(snapshot) {
			step := host.inspection_step_id(snapshot, u32(i))
			if page.count >= 98 {v.truncated = true; break}
			pick := tc.inspect_key(.Run_Step, step, key.number)
			pick.identity, pick.digest, pick.provenance = key.identity, snapshot.origin.definition, snapshot.origin.policy
			inspect_item(page, pick, "Step %s", step)
		}
		return true
	}
	found := false
	for i in 0 ..< host.inspection_step_count(snapshot) {
		if host.inspection_step_id(snapshot, u32(i)) == chosen {found = true; break}
	}
	if !found {
		v.removed = true
		return false
	}
	inspect_line(page, "Step %s", chosen)
	count, graph := host.inspection_dependency_count(snapshot)
	if !graph {tui.inspect_add(page, "Dependencies unavailable")}
	dependencies := 0
	for i in 0 ..< count {
		direct, join, ok := host.inspection_dependency_at(snapshot, i)
		if !ok {return false}
		edges := [2]host.Inspection_Dependency{direct, join}
		for edge in edges {
			if edge.destination != chosen {continue}
			if dependencies == 16 {v.truncated = true; break}
			inspect_line(page, "Depends on %s", edge.origin)
			dependencies += 1
		}
		if dependencies == 16 {break}
	}
	if graph && dependencies == 0 {tui.inspect_add(page, "No incoming dependencies")}
	attempts := 0
	#reverse for a in snapshot.trace.entries[:snapshot.trace.count] {
		if host.inspection_step_id(snapshot, a.ticket.step) != chosen {continue}
		if attempts == 24 {v.truncated = true; break}
		inspect_line(page, "Ticket %d  attempt %d  phase %v", a.ticket.serial, a.attempt, a.phase)
		attempts += 1
	}
	if attempts == 0 {tui.inspect_add(page, "No recorded attempts")}
	for i in 0 ..< snapshot.event_count {
		event, ok := host.inspection_event_at(snapshot, i)
		if !ok {return false}
		if event.serial != 0 && host.inspection_step_id(snapshot, event.step) != chosen {continue}
		inspect_line(page, "Event %d  %d ms  %v  ticket %d  attempt %d",
			event.revision, event.at, event.operation, event.serial, event.attempt)
	}
	return true
}

@(private)
inspect_run_model :: proc(user: rawptr, model: ^host.Model_Snapshot) -> bool {
	v := (^Inspect_Run_View)(user)
	if tui.inspect_stopped(v.stop) || host.snapshot_origin(model) != v.origin ||
	   host.snapshot_journal_revision(model) != v.revision {return false}
	key := v.selection
	if tc.inspect_id(&key) == "" {return true}
	for i in 0 ..< host.snapshot_step_count(model) {
		item, ok := host.snapshot_step_at(model, i)
		if !ok {return false}
		if item.step != tc.inspect_id(&key) {continue}
		inspect_line(v.page, "Desired route %s  profile %s", item.desired.adapter, item.desired.profile)
		if item.has_last {inspect_line(v.page, "Last dispatched route %s  profile %s", item.last.adapter, item.last.profile)}
		break
	}
	return true
}

@(private)
inspect_run :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	key := stamp.subject
	if key.number <= 0 {return .Removed}
	id := u64(key.number)
	facts, failed := rh.inspect(ctx.home, id)
	if failed.reason != .None {return .Failed}
	if !facts.present {return .Removed}
	if !facts.private {return .Refused}
	path: [approot.MAX_PATH]u8
	root, ok := rh.root(ctx.home, id, path[:])
	if !ok {return .Failed}
	pin, reason := lc.pin_dir(root)
	if reason != .None || pin.device != key.identity[0] || pin.inode != key.identity[1] {return .Removed}
	if !facts.journal {
		if key.kind == .Run_Step {return .Removed}
		tui.inspect_add(page, "Journal and dependencies unavailable")
		return .Ready
	}
	v := Inspect_Run_View{page = page, stop = stop, selection = key}
	switch host.run_inspection(root, id, context.allocator, inspect_run_rows, &v) {
	case .Confirmed:
	case .Plan_Absent:
		if key.kind == .Run_Step {return .Removed}
		tui.inspect_add(page, "Frozen plan unavailable; dependencies unavailable")
		return .Ready
	case .Failed:
		return .Removed if v.removed else .Refused
	}
	if v.model && !host.model_inspect_read(root, id, context.allocator, inspect_run_model, &v) {return .Refused}
	pins := [1]lc.Dir_Pin{pin}
	if !lc.pins_unchanged(pins[:]) {return .Removed}
	return .Truncated if v.truncated else .Ready
}
