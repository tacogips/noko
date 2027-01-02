#+build darwin
package main

import "core:strings"
import "core:sys/posix"
import know "../../knowledge"
import kc "../../knowledgecli"
import lc "../../localconfig"
import tui "../../tui"
import tc "../../tuicontrol"
import wb "../../workboard"
import bs "../../workboard/store"
import wc "../../workcli"

@(private)
inspect_work :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	#partial switch stamp.subject.kind {
	case .None:
		tui.inspect_add(page, "HOME notes", tc.inspect_key(.Notes))
		if ctx.cfg.board == "" {
			tui.inspect_add(page, "Explicit task board unconfigured")
		} else {
			inspect_item(page, tc.inspect_key(.Board), "Explicit board  %s", ctx.cfg.topic)
		}
		return .Ready
	case .Notes, .Note: return inspect_notes(ctx, stamp, stop, page)
	case .Board, .Task: return inspect_board(ctx, stamp, stop, page)
	}
	return .Refused
}

@(private)
Inspect_Notes_View :: struct {
	stop: tui.Inspect_Stop,
	page: ^tui.Inspect_Page,
	detail: bool,
	line_start: i64,
}

@(private)
inspect_note_row :: proc(user: rawptr, note: kc.Inspect_Note) -> bool {
	v := (^Inspect_Notes_View)(user)
	if tui.inspect_stopped(v.stop) {return false}
	if v.detail {
		if !inspect_line(v.page, "Note %d  revision %d  %s", note.id, note.revision, note.title) {return false}
		rest := note.body
		line: i64
		for rest != "" {
			if tui.inspect_stopped(v.stop) {return false}
			end := strings.index_byte(rest, '\n')
			if line >= v.line_start {
				if v.page.count == len(v.page.rows) - 1 {
					return tui.inspect_add(v.page, "More note text", tc.inspect_key(.More), line)
				}
				if !tui.inspect_add(v.page, rest if end < 0 else rest[:end]) {return false}
			}
			if end < 0 {break}
			rest = rest[end + 1:]
			line += 1
		}
		return true
	}
	if u64(note.id) > u64(max(i64)) {return false}
	key := tc.inspect_key(.Note, number = i64(note.id))
	key.identity[2] = note.revision
	return inspect_item(v.page, key, "%d  %s", note.id, note.title)
}

@(private)
inspect_notes :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	key := stamp.subject
	view := Inspect_Notes_View{stop, page, key.kind == .Note, stamp.cursor}
	if key.number < 0 || stamp.cursor < 0 {return .Refused}
	if view.detail {tui.inspect_add(page, "HOME notes")}
	after := know.Note_ID(stamp.cursor) if !view.detail else know.Note_ID(0)
	result := kc.inspect_notes(ctx.home, know.Note_ID(key.number), after, key.identity[2],
		key.identity[0], key.identity[1], &view, inspect_note_row, context.allocator)
	switch result.status {
	case .Ready:
	case .Busy: return .Busy
	case .Unconfigured: return .Unconfigured
	case .Removed: return .Removed
	case .Refused: return .Refused
	case .Failed: return .Failed
	}
	for i in 0 ..< page.count {
		page.rows[i].target.identity[0], page.rows[i].target.identity[1] = result.device, result.inode
	}
	if result.next > 0 && u64(result.next) <= u64(max(i64)) {
		more := tc.inspect_key(.More)
		more.identity[0], more.identity[1] = result.device, result.inode
		tui.inspect_add(page, "More notes", more, i64(result.next))
	}
	return .Ready
}

@(private)
inspect_board_error :: proc(why: wb.Reason) -> tui.Inspect_Status {
	#partial switch why {
	case .Missing_Task, .Missing_Topic: return .Removed
	case .Busy: return .Busy
	case .Unsafe_Path, .Scope_Mismatch, .Foreign_Store: return .Refused
	}
	return .Failed
}

@(private)
inspect_board :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	if ctx.cfg.board == "" {return .Unconfigured}
	dir, ok := wc.open_board_dir(ctx.cfg.board)
	if !ok {return .Refused}
	store, why := bs.open(dir)
	closed := posix.close(posix.FD(dir)) == .OK
	if why != .None {return inspect_board_error(why)}
	if !closed {
		bs.close(store)
		return .Failed
	}
	status := inspect_board_rows(ctx, stamp, stop, page, store)
	return status if bs.close_checked(store) else .Failed
}

@(private)
inspect_board_rows :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page, store: ^bs.Store) -> tui.Inspect_Status {
	device, inode := bs.identity(store)
	topic, valid := wb.topic_make(ctx.cfg.topic)
	if !valid {return .Refused}
	key := stamp.subject
	if key.kind == .Task && (key.identity[0] != device || key.identity[1] != inode || key.number <= 0) {return .Removed}
	query: bs.Query = bs.Lookup_Query{topic}
	if key.kind == .Task {query = bs.Detail_Query{wb.Task_ID(key.number)}}
	reply := bs.read(store, query)
	defer bs.reply_release(&reply)
	if reply.reason != .None {return inspect_board_error(reply.reason)}
	if tui.inspect_stopped(stop) {return .Refused}
	anchor := reply.anchor
	if key.kind == .Task {
		if reply.detail.row.topic != topic {return .Removed}
		anchor = wb.Task_ID(key.number)
	}
	if key.kind == .Board && reply.lookup == .Missing_Topic {return .Removed}
	inspect_line(page, "Explicit board  %s  version %d", ctx.cfg.topic, reply.version)
	if anchor == 0 {
		tui.inspect_add(page, "Topic has no task anchor")
		return .Ready
	}
	tree, tree_why := wb.tree(&reply.state, anchor, 8)
	defer wb.tree_release(&tree)
	if tree_why != .None {return inspect_board_error(tree_why)}
	truncated := tree.truncated
	for row in tree.nodes {
		if page.count >= 97 {truncated = true; break}
		if row.topic != topic || u64(row.id) > u64(max(i64)) {continue}
		parent, depth, in_tree := inspect_primary(&reply.state, row.id, anchor, tree.depth)
		if !in_tree {continue}
		task := tc.inspect_key(.Task, number = i64(row.id))
		task.identity = {device, inode, 0, 0, 0, 0, 0, 0}
		if key.kind == .Task && row.id == anchor {
			inspect_line(page, "Task %d  %s  %s  revision %d", row.id, row.title, wb.status_names[row.status], row.revision)
			if len(reply.detail.ancestors) > 0 {inspect_line(page, "Primary parent %d", reply.detail.ancestors[0])}
			if a := wb.attempt_index(&reply.state, anchor); a >= 0 {
				attempt := &reply.state.attempts[a]
				inspect_line(page, "Local attempt  %v  generation %d  lease deadline %d Unix ms",
					attempt.phase, attempt.generation, attempt.expiry_ms)
			}
			if m := wb.managed_index(&reply.state.handover, anchor); m >= 0 {
				lease := &reply.state.handover.tasks[m]
				if !lease.delegated {inspect_line(page, "Managed task  phase %v", lease.phase)}
			}
		} else {
			inspect_item(page, task, "%d  %s  %s  revision %d  parent %d  depth %d",
				row.id, row.title, wb.status_names[row.status], row.revision, parent, depth)
		}
	}
	pin, reason := lc.pin_dir(ctx.cfg.board)
	if reason != .None || pin.device != device || pin.inode != inode {return .Removed}
	return .Truncated if truncated else .Ready
}

@(private)
inspect_primary :: proc(state: ^wb.State, task, root: wb.Task_ID, max_depth: int) -> (wb.Task_ID, int, bool) {
	parent: wb.Task_ID
	current := task
	for depth in 0 ..= max_depth {
		if current == root {return parent, depth, true}
		at := wb.find_task(state, current)
		if at < 0 {return 0, 0, false}
		row := &state.tasks[at]
		index := wb.primary_index(row)
		if index < 0 {return 0, 0, false}
		current = row.locations[index].parent
		if depth == 0 {parent = current}
	}
	return 0, 0, false
}
