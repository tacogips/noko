#+build darwin
package topics_screen

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

import lc "../../localconfig"
import profiles "../profiles"
import screenfence "../fence"
import tc "../../taskcommand"
import tr "../../taskreconcile"
import trl "../../taskreconcile/local"
import "../../workhost"

// Installed by the executable that owns the local invocation. Neither a
// profile nor a service connection can install this handle.
Local_Work :: struct {
	xdg: string,
	uid: posix.uid_t,
	observer: workhost.Task_Run_Observer,
	epoch: u64, // atomic after construction; only the presentation owner advances it
	allocator: mem.Allocator,
}

local_work_open :: proc(xdg: string, a: mem.Allocator, observer := workhost.Task_Run_Observer{}) -> ^Local_Work {
	uid := posix.getuid()
	if uid != posix.geteuid() {return nil}
	local, failure := new(Local_Work, a)
	if failure != nil {return nil}
	config, allocation := strings.clone(xdg, a)
	if allocation != nil {
		free(local, a)
		return nil
	}
	local^ = {xdg = config, uid = uid, observer = observer, epoch = 1, allocator = a}
	return local
}

// The source, submission and host have joined before this owner is released.
local_work_free :: proc(local: ^Local_Work) {
	if local == nil {return}
	delete(local.xdg, local.allocator)
	free(local, local.allocator)
}

@(private)
work_epoch :: proc(local: ^Local_Work) -> u64 {
	return sync.atomic_load_explicit(&local.epoch, .Acquire)
}

@(private)
work_hide :: proc(local: ^Local_Work) {
	if local == nil {return}
	epoch := work_epoch(local)
	// Exhaustion disables this owner permanently.
	if epoch != 0 {sync.atomic_store_explicit(&local.epoch, 0 if epoch == max(u64) else epoch + 1, .Release)}
}

@(private)
Work_Selection :: struct {
	profile: lc.Profile_Name,
	revision: i64,
	generation: u64,
	store: trl.Work_Store_Identity,
	database: string,
}

@(private)
work_selection :: proc(local: ^Local_Work, home: string, a: mem.Allocator) -> (Work_Selection, bool) {
	if work_epoch(local) == 0 || posix.getuid() != local.uid || posix.geteuid() != local.uid {return {}, false}
	profile, allocation := new(profiles.Observed, a)
	if allocation != nil {return {}, false}
	profiles.observe(home, profile)
	// The legacy CLI store is local to HOME. It has no mapping for a named
	// profile, so no other active selection can open it as its own.
	if profiles.active_name(profile) != lc.CATALOG_DEFAULT_PROFILE {return {}, false}
	selection := Work_Selection{profile = profile.catalog.active, revision = profile.catalog.revision}
	switch profile.state {
	case .Absent:
	case .Ready:
		found := false
		for member in profile.catalog.members[:profile.catalog.count] {
			if member.name == selection.profile {
				selection.generation = member.generation
				found = true
				break
			}
		}
		if !found {return {}, false}
	case .Busy, .Refused:
		return {}, false
	}
	path, refusal := trl.resolve_database(home, local.xdg, a)
	if refusal != "" {return {}, false}
	identity, safe := trl.work_store_identity(path, a)
	if !safe {return {}, false}
	selection.database, selection.store = path, identity
	return selection, true
}

@(private)
Work_Result :: enum u8 {
	None,
	Refused,
	Waiting,
	Completed,
	Unconfirmed,
}

@(private)
Work_Prompt :: struct {
	key: u64,
	task, source, destination, next: string,
	store: trl.Work_Store_Identity,
	expires: tr.Instant,
	budget: int,
	suffix: []string,
	lines: []Work_Prompt_Line,
}

@(private)
Work_Submission :: struct {
	owner: ^Work_State, // lifetime: source closes admissions and joins before freeing owner
	thread: ^thread.Thread,
	storage: virtual.Arena,
	selection: Work_Selection,
	row: trl.Work_Panel_Row,
	epoch, generation: u64,
	// Guarded by owner.mutex after publication.
	cancelled, finished, prompted, approved: bool,
	shown: u64,
	result: Work_Result,
	prompt: Work_Prompt,
	commitment: [32]u8,
	issued: tr.Instant,
	tick: time.Tick,
	window: time.Duration,
}

@(private)
Work_View :: struct {
	ready, open, busy, more: bool,
	epoch, stamp: u64,
	rows: []trl.Work_Panel_Row,
	prompt: Work_Prompt,
	result: Work_Result,
}

@(private)
Work_State :: struct {
	local: ^Local_Work, // lifetime: the executable retains it through the source join
	home: string,
	allocator: mem.Allocator,
	host: workhost.Task_Run_Host,
	mutex: sync.Mutex,
	changed: sync.Cond,
	// A submission is installed and removed by the source under mutex.
	job: ^Work_Submission,
	// Source thread only.
	storage: [2]virtual.Arena,
	live: int,
	view: Work_View,
	selection: Work_Selection,
	view_epoch, sequence, generation: u64,
	cursor: [trl.WORK_PANEL_ID_BYTES]u8,
	cursor_n: int,
	result: Work_Result,
}

@(private)
work_open :: proc(local: ^Local_Work, home: string, a: mem.Allocator) -> ^Work_State {
	if local == nil {return nil}
	w, allocation := new(Work_State, a)
	if allocation != nil {return nil}
	w.local, w.home, w.allocator = local, home, a
	for &arena in w.storage {
		if virtual.arena_init_growing(&arena) != nil {
			work_close(w)
			return nil
		}
	}
	if !workhost.task_run_host_start(&w.host, .Composed, local.observer,
		{data = w, issuer = "noko-app.local-work"}, rendezvous = work_decide) {
		work_close(w)
		return nil
	}
	return w
}

@(private)
work_cancel :: proc(w: ^Work_State) {
	sync.mutex_lock(&w.mutex)
	defer sync.mutex_unlock(&w.mutex)
	if w.job == nil {return}
	w.job.cancelled = true
	w.job.commitment = {}
	sync.cond_broadcast(&w.changed)
}

@(private)
work_release_job :: proc(w: ^Work_State) {
	sync.mutex_lock(&w.mutex)
	job := w.job
	w.job = nil
	sync.mutex_unlock(&w.mutex)
	if job == nil {return}
	if job.thread != nil {thread.destroy(job.thread)}
	virtual.arena_destroy(&job.storage)
	free(job, w.allocator)
}

@(private)
work_close :: proc(w: ^Work_State) {
	if w == nil {return}
	work_cancel(w)
	workhost.task_run_host_close(&w.host)
	work_release_job(w)
	workhost.task_run_host_join(&w.host)
	for &arena in w.storage {virtual.arena_destroy(&arena)}
	free(w, w.allocator)
}

@(private)
work_job_live :: proc(job: ^Work_Submission) -> bool {
	w := job.owner
	sync.mutex_lock(&w.mutex)
	defer sync.mutex_unlock(&w.mutex)
	return w.job == job && !job.cancelled && job.epoch == work_epoch(w.local)
}

// Used from the decision worker and at the existing writer commit gate.
@(private)
work_commit_live :: proc(data: rawptr) -> bool {
	job := (^Work_Submission)(data)
	if !work_job_live(job) {return false}
	w := job.owner
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return false}
	defer virtual.arena_destroy(&scratch)
	active, ok := work_selection(w.local, w.home, virtual.arena_allocator(&scratch))
	return ok && active == job.selection && work_job_live(job)
}

@(private)
work_prompt_live :: proc(job: ^Work_Submission) -> bool {
	age := time.tick_since(job.tick)
	now := workhost.task_run_now()
	return age >= 0 && age < job.window &&
		!tr.before(now, job.issued) && tr.before(now, job.prompt.expires)
}

@(private)
work_decide :: proc(data: rawptr, proposal: trl.Run_Successor_Proposal, commitment: [32]u8, started: time.Tick, window: time.Duration) -> workhost.Task_Run_Successor_Decision {
	w := (^Work_State)(data)
	// The sole submission calls this synchronously. Proposal strings remain
	// owned by its Work host job until the rendezvous is cleared.
	sync.mutex_lock(&w.mutex)
	job := w.job
	sync.mutex_unlock(&w.mutex)
	if job == nil || !work_commit_live(job) {return {}}
	source := proposal.source
	if source.task != job.row.task || source.session != job.row.source || source.handover != job.row.handover ||
	   source.version != job.row.version || source.fence != job.row.fence || source.prefix_visits < 0 ||
	   source.prefix_visits >= tc.MAX_STEP_VISITS || source.suffix_visits <= 0 ||
	   source.suffix_visits > tc.MAX_WORKFLOW_STEPS {return {}}

	a := virtual.arena_allocator(&job.storage)
	steps, valid := tc.json_parse(source.remaining, a)
	if !valid || steps.kind != .Array || len(steps.items) != source.suffix_visits {return {}}
	suffix, allocation := make([]string, len(steps.items), a)
	if allocation != nil {return {}}
	for step, i in steps.items {
		if step.kind != .String || step.text == "" {return {}}
		suffix[i] = step.text
	}
	if suffix[0] != source.resume {return {}}
	source_attempt, copied := strings.clone(source.attempt, a)
	if copied != nil {return {}}
	destination, dest_error := strings.clone(proposal.attempt, a)
	if dest_error != nil {return {}}
	lines, described := work_prompt_lines(job.row.task, source_attempt, destination, suffix, a)
	if !described {return {}}
	sync.mutex_lock(&w.mutex)
	defer sync.mutex_unlock(&w.mutex)
	if w.job != job || job.cancelled || job.epoch != work_epoch(w.local) || job.prompted {return {}}
	// The prompt borrows its lines from the job arena until the owner joins.
	job.prompt = {
		key = job.generation,
		task = job.row.task, source = source_attempt, destination = destination,
		next = suffix[0], suffix = suffix, lines = lines[:], store = job.selection.store, expires = proposal.expires,
		budget = tc.MAX_STEP_VISITS - source.prefix_visits,
	}
	job.issued, job.tick, job.window = proposal.issued, started, window
	job.prompted, job.commitment = true, commitment
	decision: workhost.Task_Run_Successor_Decision
	for !job.cancelled && job.epoch == work_epoch(w.local) && work_prompt_live(job) {
		if job.approved {
			decision = {true, job.commitment}
			break
		}
		remaining := job.window - time.tick_since(job.tick)
		if remaining <= 0 {break}
		_ = sync.cond_wait_with_timeout(&w.changed, &w.mutex, min(remaining, 100 * time.Millisecond))
	}
	job.prompt, job.commitment = {}, {}
	return decision
}

@(private)
Work_Prompt_Line :: struct {
	label, value: string,
	ordinal: int, // one-based suffix index; repeated chunks have index zero
}

@(private)
work_prompt_lines :: proc(task, source, destination: string, suffix: []string, a: mem.Allocator) ->
	([dynamic]Work_Prompt_Line, bool) {
	lines, allocation := make([dynamic]Work_Prompt_Line, a)
	if allocation != nil {return nil, false}
	if !work_prompt_field(&lines, "Task", task) ||
	   !work_prompt_field(&lines, "Source attempt", source) ||
	   !work_prompt_field(&lines, "Destination attempt", destination) ||
	   !work_prompt_field(&lines, "Next step", suffix[0]) {return nil, false}
	for step, i in suffix {
		first := len(lines)
		if !work_prompt_field(&lines, "", step) {return nil, false}
		lines[first].ordinal = i + 1
	}
	return lines, true
}

// Quote identifiers with byte escapes for controls and non-ASCII. Long
// identifiers remain distinguishable in the scrollable proposal.
@(private)
work_prompt_field :: proc(lines: ^[dynamic]Work_Prompt_Line, label, value: string) -> bool {
	if value == "" {return false}
	name := label
	for at := 0; at < len(value); {
		part: [36]u8
		n := 0
		for at < len(value) && n <= len(part) - 4 {
			byte := value[at]
			switch {
			case byte == '\\' || byte == '"':
				part[n], part[n+1] = '\\', byte
				n += 2
			case byte < 0x21 || byte > 0x7e:
				hex := "0123456789abcdef"
				part[n], part[n+1], part[n+2], part[n+3] = '\\', 'x', hex[byte >> 4], hex[byte & 15]
				n += 4
			case:
				part[n] = byte
				n += 1
			}
			at += 1
		}
		text, allocation := strings.clone(string(part[:n]), lines.allocator)
		if allocation != nil {return false}
		if _, error := append(lines, Work_Prompt_Line{label = name, value = text}); error != nil {return false}
		name = ""
	}
	return true
}

@(private)
work_result :: proc(data: rawptr, result: workhost.Task_Run_Result) {
	job := (^Work_Submission)(data)
	w := job.owner
	if !work_commit_live(job) {return}
	code := Work_Result.Refused
	switch {
	case result.confirmed && result.receipt.status == .Suspended: code = .Waiting
	case result.confirmed && result.receipt.status == .Completed: code = .Completed
	case result.message == workhost.TASK_SUCCESSOR_DENIED: code = .Refused
	case !result.confirmed: code = .Unconfirmed
	}
	// The source rechecks the selection when it publishes this value.
	job_result(w, job, code)
	if result.confirmed && work_job_live(job) && w.local.observer.notify != nil {
		w.local.observer.notify(w.local.observer.data, job.row.task,
			"local-work-waiting" if code == .Waiting else "local-work-result")
	}
}

@(private)
job_result :: proc(w: ^Work_State, job: ^Work_Submission, code: Work_Result) {
	sync.mutex_lock(&w.mutex)
	defer sync.mutex_unlock(&w.mutex)
	if !job.cancelled {job.result = code}
}

@(private)
work_submit :: proc(job: ^Work_Submission) {
	w := job.owner
	defer {
		sync.mutex_lock(&w.mutex)
		job.finished = true
		sync.cond_broadcast(&w.changed)
		sync.mutex_unlock(&w.mutex)
	}
	if !work_commit_live(job) {return}
	a := virtual.arena_allocator(&job.storage)
	database, row := job.selection.database, job.row
	admission := workhost.Admission{
		store = job.selection.store, version = row.version, fence = row.fence,
		gate = {data = job, enter = work_commit_live},
	}
	request: workhost.Task_Run_Local_Request
	switch row.action {
	case .Start:
		task, ready := trl.work_panel_start(database, job.selection.store, row, a)
		if !ready {return}
		request = workhost.Task_Run_Start_Request{database, row.task, task}
	case .Successor:
		request = workhost.Task_Run_Successor_Request{database, row.task, row.source, row.handover}
	case .Recover_Report:
		_, published, failure := workhost.recover(database, row.source, a, admission, row)
		if published {
			work_result(job, {confirmed = true, receipt = {status = .Suspended}})
		} else if failure != "" {
			job_result(w, job, .Unconfirmed)
		}
		return
	case .None, .Waiting:
		return
	}
	_ = workhost.invoke(&w.host, {request, job, work_result}, admission)
}

@(private)
work_start :: proc(w: ^Work_State, row: trl.Work_Panel_Row) -> bool {
	if w.job != nil || w.generation >= screenfence.MAX_STAMP {return false}
	job, allocation := new(Work_Submission, w.allocator)
	if allocation != nil {return false}
	if virtual.arena_init_growing(&job.storage) != nil {
		free(job, w.allocator)
		return false
	}
	a := virtual.arena_allocator(&job.storage)
	job.owner, job.selection, job.row, job.epoch = w, w.selection, row, w.view_epoch
	job.result = .Refused
	if !work_copy_text(&job.selection.database, a) || !work_copy_text(&job.row.task, a) ||
	   !work_copy_text(&job.row.source, a) || !work_copy_text(&job.row.handover, a) {
		virtual.arena_destroy(&job.storage)
		free(job, w.allocator)
		return false
	}
	job.row.question, job.row.question_text = "", ""
	w.generation += 1
	job.generation = screenfence.key_make(w.generation, 0)
	if job.generation == 0 {
		virtual.arena_destroy(&job.storage)
		free(job, w.allocator)
		return false
	}
	sync.mutex_lock(&w.mutex)
	w.job = job
	sync.mutex_unlock(&w.mutex)
	// lifetime: installed at a stable address until the source joins the thread.
	job.thread = thread.create_and_start_with_poly_data(job, work_submit)
	if job.thread == nil {
		work_release_job(w)
		return false
	}
	return true
}
