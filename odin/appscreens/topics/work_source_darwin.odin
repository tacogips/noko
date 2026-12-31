#+build darwin
package topics_screen

import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"

import appmodel "../../appmodel"
import screenfence "../fence"
import trl "../../taskreconcile/local"
import "../../workhost"

@(private)
Work_Verb :: enum u8 {
	None = 0,
	Open = 16,
	First,
	More,
	Start,
	Recover,
	Request,
	Presented,
	Allow,
	Cancel,
}

@(private)
work_copy_text :: proc(value: ^string, a: mem.Allocator) -> bool {
	cloned, allocation := strings.clone(value^, a)
	if allocation != nil {return false}
	value^ = cloned
	return true
}

@(private)
work_copy_prompt :: proc(prompt: ^Work_Prompt, a: mem.Allocator) -> bool {
	if prompt.key == 0 {return true}
	steps, allocation := slice.clone(prompt.suffix, a)
	if allocation != nil {return false}
	prompt.suffix = steps
	lines, line_error := slice.clone(prompt.lines, a)
	if line_error != nil {return false}
	prompt.lines = lines
	for &line in lines {
		if !work_copy_text(&line.value, a) {return false}
	}
	for &step in steps {
		if !work_copy_text(&step, a) {return false}
	}
	return work_copy_text(&prompt.task, a) && work_copy_text(&prompt.source, a) &&
		work_copy_text(&prompt.destination, a) && work_copy_text(&prompt.next, a)
}

@(private)
work_snapshot :: proc(w: ^Work_State, out: ^Work_View, a: mem.Allocator) -> bool {
	if w == nil {return true}
	out^ = w.view
	rows, allocation := slice.clone(out.rows, a)
	if allocation != nil {return false}
	out.rows = rows
	for &row in rows {
		if !work_copy_text(&row.task, a) || !work_copy_text(&row.source, a) ||
		   !work_copy_text(&row.handover, a) || !work_copy_text(&row.question, a) ||
		   !work_copy_text(&row.question_text, a) {return false}
	}
	return work_copy_prompt(&out.prompt, a)
}

@(private)
work_reset :: proc(w: ^Work_State) {
	work_cancel(w)
	w.view_epoch, w.cursor_n, w.result = 0, 0, .None
}

@(private)
work_read_job :: proc(w: ^Work_State, selection: Work_Selection, visible: bool, view: ^Work_View, a: mem.Allocator) {
	finished := false
	{
		sync.mutex_lock(&w.mutex)
		defer sync.mutex_unlock(&w.mutex)
		job := w.job
		if job == nil {return}
		finished = job.finished
		live := visible && !job.cancelled && job.selection == selection && job.epoch == view.epoch
		if live {
			if finished {
				w.result = job.result
			} else if job.prompt.key != 0 && !job.approved && work_prompt_live(job) {
				prompt := job.prompt
				if work_copy_prompt(&prompt, a) {view.prompt = prompt}
			}
		}
		view.busy = !finished
	}
	if finished {work_release_job(w)}
}

@(private)
work_view_equal :: proc(left, right: ^Work_View) -> bool {
	if left.ready != right.ready || left.open != right.open || left.busy != right.busy ||
	   left.epoch != right.epoch || left.more != right.more || left.result != right.result ||
	   left.prompt.key != right.prompt.key || len(left.rows) != len(right.rows) {return false}
	for row, i in left.rows {
		if row != right.rows[i] {return false}
	}
	return true
}

@(private)
work_read :: proc(w: ^Work_State) -> bool {
	if w == nil {return false}
	spare := 1 - w.live
	virtual.arena_free_all(&w.storage[spare])
	a := virtual.arena_allocator(&w.storage[spare])
	epoch := work_epoch(w.local)
	active, ready := work_selection(w.local, w.home, a)
	if epoch != w.view_epoch || !ready || active != w.selection {work_reset(w)}
	view := Work_View{ready = ready, epoch = epoch, open = ready && w.view_epoch == epoch}
	if view.open {
		rows, identity, more, ok := trl.work_panel_rows(active.database, string(w.cursor[:w.cursor_n]), a)
		if ok && identity == active.store {
			scratch: virtual.Arena
			if virtual.arena_init_growing(&scratch) == nil {
				for &row in rows {
					if row.action != .Start {continue}
					arena := virtual.arena_allocator(&scratch)
					if !workhost.start_ready(active.database, identity, row, arena) {row.action = .None}
					virtual.arena_free_all(&scratch)
				}
				virtual.arena_destroy(&scratch)
			} else {
				ok = false
			}
		}
		current, still_ready := work_selection(w.local, w.home, a)
		if ok && identity == active.store && still_ready && current == active && work_epoch(w.local) == epoch {
			view.rows, view.more = rows, more
		} else {
			work_reset(w)
			view = {}
			active = {}
		}
	}
	work_read_job(w, active, view.open, &view, a)
	if view.open {view.result = w.result}
	if w.selection == active && work_view_equal(&w.view, &view) {return false}
	if w.sequence >= screenfence.MAX_STAMP {
		work_reset(w)
		view = {}
		active = {}
	} else {
		w.sequence += 1
		view.stamp = w.sequence
	}
	w.view, w.selection, w.live = view, active, spare
	return true
}

@(private)
work_action :: proc(w: ^Work_State, action: appmodel.Action) -> Act_Code {
	if w == nil || action.value_n != 0 || action.key == 0 {return .Refused}
	verb := Work_Verb(action.verb)
	epoch := work_epoch(w.local)
	if epoch == 0 || epoch != w.view.epoch {return .Gone}
	if verb == .Cancel {
		sync.mutex_lock(&w.mutex)
		defer sync.mutex_unlock(&w.mutex)
		job := w.job
		if job == nil || job.epoch != epoch || job.prompt.key != action.key || job.approved {return .Gone}
		job.cancelled, job.commitment = true, {}
		w.result = .Refused
		sync.cond_broadcast(&w.changed)
		return .Done
	}

	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return .Failed}
	defer virtual.arena_destroy(&scratch)
	current, ready := work_selection(w.local, w.home, virtual.arena_allocator(&scratch))
	if !ready || current != w.selection || work_epoch(w.local) != epoch {
		work_reset(w)
		return .Gone
	}
	if verb == .Presented || verb == .Allow {
		sync.mutex_lock(&w.mutex)
		defer sync.mutex_unlock(&w.mutex)
		job := w.job
		if job == nil || job.cancelled || job.approved || job.prompt.key != action.key ||
		   job.epoch != epoch || w.view.prompt.key != action.key || !work_prompt_live(job) {return .Gone}
		if verb == .Presented {
			if job.shown != 0 || action.ticket == 0 {return .Gone}
			job.shown = action.ticket
			return .Done
		}
		if job.shown == 0 || action.ticket <= job.shown {return .Gone}
		job.approved = true
		sync.cond_broadcast(&w.changed)
		return .Done
	}

	if w.job != nil {return .Busy}
	if verb == .Open || verb == .First || verb == .More {
		if action.key != screenfence.key_make(w.view.stamp, 0) {return .Gone}
		#partial switch verb {
		case .Open:
			if !w.view.ready || w.view.open {return .Refused}
			w.view_epoch, w.cursor_n = epoch, 0
		case .First:
			if !w.view.open || w.cursor_n == 0 {return .Refused}
			w.cursor_n = 0
		case .More:
			if !w.view.open || !w.view.more || len(w.view.rows) == 0 {return .Refused}
			last := w.view.rows[len(w.view.rows)-1].task
			if len(last) == 0 || len(last) > len(w.cursor) {return .Refused}
			w.cursor_n = copy(w.cursor[:], last)
		case:
		}
		return .Done
	}
	index, exact := screenfence.key_open(action.key, w.view.stamp, len(w.view.rows))
	if !exact || !w.view.open || epoch != w.view_epoch {return .Gone}
	row := w.view.rows[index]
	wanted := work_verb(row.action)
	if wanted == .None || wanted != verb {return .Refused}
	w.result = .None
	if !work_start(w, row) {return .Failed}
	return .Requested
}

@(private)
work_verb :: proc(action: trl.Work_Panel_Action) -> Work_Verb {
	switch action {
	case .Start: return .Start
	case .Recover_Report: return .Recover
	case .Successor: return .Request
	case .None, .Waiting: return .None
	}
	return .None
}
