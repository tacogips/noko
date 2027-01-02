#+build darwin
package operations_screen

import "core:mem"
import "core:sys/posix"

import appmodel "../../appmodel"
import appservice "../../appservice"
import approot "../../approot"
import x "../../instanceexecution"
import host "../../instancehost"
import ins "../../instances"
import rh "../../runhost"
import fence "../fence"
import profiles "../profiles"
import rq "request"

@(private)
LOCAL_FOLDER :: "/.noko/nokoapp/instances"

@(private)
Local_Verb :: enum u8 {
	Connect = 32,
	Overview,
	Select,
	Preview,
	Cancel,
	Confirm,
	History,
	First,
	Next,
	Refresh,
	Reset,
	Pages,
	Seek,
}

@(private)
Local_Code :: enum u8 { Refused, Done }

@(private)
Local_Row :: struct {
	subject: host.Subject,
	revision: u64,
}

@(private)
Local_Data :: struct {
	stamp, ticket: u64,
	profile: host.Profile,
	rows: []Local_Row,
	selected: Local_Row,
	inspection: host.Inspection,
	prompt: host.Proposal,
	history: x.Record,
	page: rh.Event_Page,
	page_status: host.Events_Status,
	page_index: rh.Instance_Page_Index,
	picking_page: bool,
	after: u64,
	active_session: u64,
	notice, problem: string,
}

@(private)
Local :: struct {
	enabled: bool,
	home: string, // lifetime: feed Env outlives this owner and its joined job
	root: string, // lifetime: over this owner's fixed path buffer
	path: [approot.MAX_PATH]u8,
	allocator: mem.Allocator,
	view: ins.View,
	profile: host.Profile,
	pin: ins.Root_Pin,
	stamp, ticket: u64,
	valid: bool,
	selected: Local_Row,
	offer, prompt, receipt: host.Proposal,
	cursor: rq.Cursor,
	page: rh.Event_Page,
	page_ready: bool,
	page_refused: x.Record,
	page_index: rh.Instance_Page_Index,
	picking_page: bool,
	history: [host.SLOT_LIMIT]x.Record,
	history_count: int,
	job: ^host.Job,
	started: host.Proposal,
	follow_job: bool,
	notice: string,
}

@(private)
local_open :: proc(home: string, a: mem.Allocator) -> (^Local, bool) {
	l, err := new(Local, a)
	if err != nil {return nil, false}
	l.home, l.allocator = home, a
	if len(home) > 0 && len(home) + len(LOCAL_FOLDER) < len(l.path) {
		n := copy(l.path[:], home)
		n += copy(l.path[n:], LOCAL_FOLDER)
		l.root = string(l.path[:n])
	}
	return l, true
}

@(private)
local_close :: proc(l: ^Local) {
	host.job_close(&l.job)
	ins.view_release(&l.view)
	free(l, l.allocator)
}

@(private)
observe_local :: proc(home: string) -> (host.Profile, string) {
	o, err := new(profiles.Observed)
	if err != nil {return {}, "Not enough memory."}
	defer free(o)
	profiles.observe(home, o)
	switch o.state {
	case .Ready, .Absent:
		name, ok := ins.text_make(profiles.active_name(o))
		if !ok {return {}, "The local profile is unavailable."}
		return {name, o.catalog.revision, o.state == .Absent}, ""
	case .Busy: return {}, "The local profile is in use. Select again after it is available."
	case .Refused: return {}, "The local profile is unavailable."
	}
	return {}, "The local profile is unavailable."
}

@(private)
check_profile :: proc(ctx: rawptr, wanted: host.Profile) -> bool {
	// lifetime: points at a stable owner. Only its immutable home is read off
	// the hub worker. Each observation acquires its own scratch.
	l := (^Local)(ctx)
	observed, problem := observe_local(l.home)
	return problem == "" && observed == wanted
}

@(private)
local_guard :: proc(l: ^Local) -> host.Guard {
	return {l, check_profile}
}

@(private)
clear_receipt :: proc(l: ^Local) {
	l.receipt, l.cursor, l.page, l.page_ready, l.page_refused = {}, {}, {}, false, {}
	l.page_index, l.picking_page = {}, false
}

@(private)
clear_selection :: proc(l: ^Local) {
	l.selected, l.offer, l.prompt = {}, {}, {}
	l.history_count, l.follow_job = 0, false
	clear_receipt(l)
}

@(private)
local_row :: proc(row: ^ins.Instance, profile: host.Profile, pin: ins.Root_Pin) -> Local_Row {
	return {subject = {
		profile = profile, root = pin, scope = row.scope, identity = row.identity, workflow = row.binding.workflow,
		birth = {row.binding.revision, row.binding.instance},
	}, revision = row.revision}
}

@(private)
catalog :: proc(l: ^Local) -> (ins.View, host.Profile, ins.Root_Pin, string) {
	profile, problem := observe_local(l.home)
	if problem != "" {return {}, {}, {}, problem}
	fd, status, _ := approot.open_explained(l.home, .App, false)
	switch status {
	case .Ready:
		if posix.close(posix.FD(fd)) != .OK {return {}, {}, {}, "The local folder could not be closed."}
	case .Absent: return {}, profile, {}, ""
	case .No_Home, .Unsafe, .IO: return {}, {}, {}, "The local folder is unavailable."
	}
	if l.root == "" {return {}, {}, {}, "The local folder is unavailable."}
	st: posix.stat_t
	if posix.lstat(cstring(&l.path[0]), &st) != .OK {
		if posix.errno() == .ENOENT {return {}, profile, {}, ""}
		return {}, {}, {}, "The instances folder is unavailable."
	}
	if !posix.S_ISDIR(st.st_mode) {return {}, {}, {}, "The instances folder is unavailable."}
	pin := ins.Root_Pin{u64(u32(st.st_dev)), u64(st.st_ino)}
	view := ins.read_view(l.root, ins.text_string(&profile.name), {}, &pin, l.allocator)
	if view.error != .None || !check_profile(l, profile) {
		ins.view_release(&view)
		return {}, {}, {}, "The local catalog changed or is unavailable."
	}
	return view, profile, pin, ""
}

@(private)
local_publish :: proc(l: ^Local, data: ^Data, a: mem.Allocator) -> bool {
	l.valid = false
	if l.stamp == fence.MAX_STAMP {
		clear_selection(l)
		return false
	}
	l.stamp += 1
	out, err := new(Local_Data, a)
	if err != nil {clear_selection(l); return false}
	data.local = out
	out.stamp, out.ticket = l.stamp, l.ticket
	view, profile, pin, problem := catalog(l)
	defer ins.view_release(&view)
	if problem != "" {
		clear_selection(l)
		out.problem = problem
		return true
	}
	if profile != l.profile || pin != l.pin {
		clear_selection(l)
		l.notice = ""
	}
	rows, rows_err := make([]Local_Row, len(view.items), a)
	if rows_err != nil {clear_selection(l); return false}
	picked: Local_Row
	for &row, i in view.items {
		rows[i] = local_row(&row, profile, pin)
		if rows[i] == l.selected {picked = rows[i]}
	}
	if picked.revision == 0 {clear_selection(l)}
	out.rows, out.profile, out.selected = rows, profile, picked
	if picked.revision != 0 {
		host.inspect(l.root, picked.subject, picked.revision, local_guard(l), &out.inspection)
		if out.inspection.failure != "" {
			clear_selection(l)
			out.selected = {}
			out.problem = "The selected instance changed or is unavailable. Select it again."
		}
		l.history, l.history_count = out.inspection.history, out.inspection.count
		for record in l.history[:l.history_count] {
			if x.active(record.phase) {out.active_session = record.session; break}
		}
		l.offer = out.inspection.proposal
		if l.job != nil {l.offer, out.inspection.proposal = {}, {}}
		if l.receipt.record.session != 0 {
			out.history, out.after = l.receipt.record, l.cursor.after
			for record in l.history[:l.history_count] {
				if rq.matches(l.receipt.record, record) {out.history = record; break}
			}
			out.page, l.cursor, out.page_status = host.read_events(l.root, l.receipt, l.cursor,
				rh.SESSION_EVENTS_DEFAULT_LIMIT, local_guard(l), &out.page_index)
			l.page, l.page_ready = out.page, out.page_status == .Ready
			l.page_index = out.page_index
			if out.page_status == .Stale || out.page_status == .Unavailable {
				clear_receipt(l)
				l.page_refused = out.history
			}
		} else if l.page_refused.session != 0 {
			out.history, out.page_status = l.page_refused, .Unavailable
		}
	}
	if l.follow_job && l.started.subject == picked.subject && picked.revision != 0 {
		out.notice = l.notice
	}
	if !check_profile(l, profile) {
		clear_selection(l)
		out^ = {stamp = l.stamp, ticket = l.ticket, problem = "The local profile changed. Select again."}
		return true
	}
	out.prompt, out.picking_page = l.prompt, l.picking_page
	ins.view_release(&l.view)
	l.view, view = view, {}
	l.profile, l.pin, l.valid = profile, pin, true
	return true
}

@(private)
local_poll :: proc(l: ^Local) {
	if result, done := host.job_poll(&l.job); done {
		l.notice = result.failure
		if result.failure == "" {
			l.notice = "Execution finished." if result.owned else "Existing execution found. This window did not start it."
			if l.follow_job && l.selected.subject == l.started.subject {
				clear_receipt(l)
				l.receipt = {l.started.subject, result.record}
			}
		} else if result.owned && l.follow_job && l.selected.subject == l.started.subject {
			clear_receipt(l)
			l.receipt = l.started
		}
	}
}

@(private)
local_action :: proc(l: ^Local, action: appmodel.Action, stop: ^appservice.Signal) -> Local_Code {
	if action.value_n != 0 || (stop != nil && appservice.signal_stopped(stop)) {return .Refused}
	local_poll(l)
	l.ticket = action.ticket
	verb := Local_Verb(action.verb)
	#partial switch verb {
	case .Connect:
		l.enabled, l.prompt = true, {}
		return .Done
	case .Overview:
		l.enabled, l.prompt = false, {}
		return .Done
	case .Refresh:
		l.prompt = {}
		return .Done
	case .Reset:
		l.enabled = true
		clear_selection(l)
		return .Done
	}
	if !l.enabled || !l.valid {return .Refused}
	if !check_profile(l, l.profile) {clear_selection(l); return .Refused}
	slot, valid := fence.key_open(action.key, l.stamp, fence.MAX_INDEX)
	if !valid {return .Refused}
	switch verb {
	case .Select:
		if slot >= len(l.view.items) {return .Refused}
		clear_selection(l)
		l.selected = local_row(&l.view.items[slot], l.profile, l.pin)
	case .Preview:
		if slot != 0 || l.offer.record.session == 0 || l.job != nil {return .Refused}
		l.prompt = l.offer
		clear_receipt(l)
	case .Cancel:
		if slot != 0 {return .Refused}
		l.prompt = {}
	case .Confirm:
		if slot != 0 || l.prompt.record.session == 0 || l.job != nil {return .Refused}
		proposal := l.prompt
		l.prompt, l.offer = {}, {}
		l.job, valid = host.job_start(l.root, proposal, local_guard(l), {}, l.allocator)
		if !valid {return .Refused}
		l.started, l.notice, l.follow_job = proposal, "Checking the confirmed request…", true
	case .History:
		if slot >= l.history_count {return .Refused}
		clear_receipt(l)
		l.follow_job = false
		l.receipt = {l.selected.subject, l.history[slot]}
	case .First, .Next:
		if slot != 0 || !l.page_ready {return .Refused}
		if verb == .Next {
			if l.page.next_after <= l.cursor.after {return .Refused}
			// Advancing from the last nonempty page also permits the final empty page.
			l.cursor.after = l.page.next_after
		} else {
			l.cursor.after = 0
		}
		l.page, l.page_ready, l.picking_page = {}, false, false
	case .Pages:
		if slot != 0 || !l.page_ready {return .Refused}
		l.picking_page = !l.picking_page
	case .Seek:
		if !l.picking_page || !l.page_ready || slot >= l.page_index.count {return .Refused}
		l.cursor.after = l.page_index.after[slot]
		l.page, l.page_ready, l.picking_page = {}, false, false
	case .Connect, .Overview, .Refresh, .Reset:
		return .Refused
	}
	return .Done
}
