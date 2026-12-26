#+build darwin
// The reader behind the screen. It runs on the worker thread only.
//
// The list is read when the store image, the folder, its device and inode or the
// active profile changed, or a change or refresh asks for it. The image is looked at again
// after the store was read: what moved meanwhile is not mixed into one
// publication. A list becomes the kept one only
// together with a publication, so a key of the screen never goes stale because
// a later step of a read failed.
package instances_screen

import "core:mem"
import "core:mem/virtual"
import "core:slice"

import appmodel "../../appmodel"
import appservice "../../appservice"
import appshell "../../appshell"
import execution "../../instanceexecution"
import instances "../../instances"
import screenfence "../fence"
import screenprofiles "../profiles"

@(private)
Want :: struct {
	set:      bool,
	scope:    instances.Scope,
	identity: instances.Text,
	// Where rows of that stamp have it, -1 not listed. Committed with a read
	// that completes; before that, only a hint.
	index:    int,
	stamp:    u64,
}

// What a stop key stands for: one active run of one instance in one folder.
@(private)
Stop_Of :: struct {
	root:              instances.Root_Pin,
	profile:           instances.Text,
	scope:             instances.Scope,
	identity:          instances.Text,
	session, revision: u64,
}

// A stop key shares a target key with the shell, and a session with its limit.
@(private)
MAX_STOP_KEY :: appshell.MAX_TARGET_KEY

Reader :: struct {
	store:       Store,
	home:        string, // lifetime: borrowed from Env, which outlives the hub
	allocator:   mem.Allocator,
	observed:    ^screenprofiles.Observed, // large, reused for each read
	rows:        [dynamic]Row, // the list of the last publication
	next:        [dynamic]Row, // the list being read
	profile:     instances.Text, // of rows
	has_profile: bool,
	folder:      Folder,
	stamp:       u64, // of rows
	image:       Stamp,
	root:        instances.Root_Pin, // of rows, the folder every change is pinned to
	valid:       bool, // the last read was complete
	published:   bool,
	want:        Want,
	visits:      int, // rows compared to find want, counted in tests
	detail:      Detail, // of the last publication
	detail_done: bool,
	stop_of:     Stop_Of, // of the last publication, zero when it offers no stop
	stop:        u64, // its key, 0 none
	stops:       u64, // the last key issued
	scratch:     virtual.Arena, // for the stop path, reset after each stop
}

reader_open :: proc(store: Store, home: string, a: mem.Allocator) -> (^Reader, bool) {
	r, err := new(Reader, a)
	if err != nil {return nil, false}
	r.store, r.home, r.allocator = store, home, a
	observed, oerr := new(screenprofiles.Observed, a)
	rows, rerr := make([dynamic]Row, 0, 0, a)
	next, nerr := make([dynamic]Row, 0, 0, a)
	r.observed, r.rows, r.next = observed, rows, next
	if oerr != nil || rerr != nil || nerr != nil || virtual.arena_init_growing(&r.scratch) != nil {
		reader_close(r)
		return nil, false
	}
	return r, true
}

reader_close :: proc(r: ^Reader) {
	if r == nil {return}
	virtual.arena_destroy(&r.scratch)
	free(r.observed, r.allocator)
	delete(r.rows)
	delete(r.next)
	free(r, r.allocator)
}

@(private)
error_text :: proc(why: instances.Error) -> string {
	#partial switch why {
	// Also a folder replaced under the pin, so no cause is named.
	case .Unsafe: return "The instances folder changed or is not safe to use."
	case .Corrupt, .Unsupported: return "The instance store cannot be read by this version."
	case .Busy: return "The instance store is in use by another command."
	case .Resource: return "Not enough memory."
	}
	return "The instances cannot be read."
}

@(private = "file")
CHANGED_WHILE_READ :: "The instances changed while they were read."

// What a row shows of one instance, from a listing or from Show.
@(private = "file")
row_of :: proc(item: ^instances.Instance) -> Row {
	return {
		scope = item.scope,
		identity = item.identity,
		name = item.display_name,
		workflow = item.binding.workflow,
		workflow_scope = item.workflow_scope,
		revision = item.revision,
	}
}

// Appends the items of one scope to next. The caller releases result.
@(private)
append_rows :: proc(r: ^Reader, result: ^instances.Result, problem: ^appmodel.Problem) -> bool {
	if result.error != .None {
		appmodel.problem_set(problem, error_text(result.error))
		return false
	}
	total := len(r.next) + len(result.items)
	if total > MAX_ROWS {
		appmodel.problem_set(problem, "There are too many instances.")
		return false
	}
	if reserve(&r.next, total) != nil {
		appmodel.problem_set(problem, "Not enough memory.")
		return false
	}
	for &item in result.items {
		// Reserved above, so this cannot fail.
		append(&r.next, row_of(&item))
	}
	return true
}

// The environment values of a result do not stay in freed memory.
@(private)
release :: proc(result: ^instances.Result) {
	for &item in result.items {
		mem.zero_explicit(&item.env, size_of(item.env))
	}
	instances.result_release(result)
}

// False once a name no longer fits; the text then ends with the mark.
@(private)
names_add :: proc(out: ^Names, name: string, full: ^bool) {
	out.count += 1
	if full^ {return}
	separator := ", " if out.n > 0 else ""
	mark := "…"
	// Room for the mark stays free, so a later cut always fits.
	if out.n + len(separator) + len(name) > len(out.text) - len(mark) - 2 {
		out.n += copy(out.text[out.n:], separator)
		out.n += copy(out.text[out.n:], mark)
		full^ = true
		return
	}
	out.n += copy(out.text[out.n:], separator)
	out.n += copy(out.text[out.n:], name)
}

@(private)
environment_names :: proc(out: ^Names, env: ^instances.Env) {
	out^ = {}
	full := false
	at := 0
	for {
		entry, ok := instances.env_next(env, &at)
		if !ok {return}
		names_add(out, entry.name, &full)
	}
}

@(private)
key_names :: proc(out: ^Names, names: ^instances.Key_Names) {
	out^ = {}
	full := false
	for i in 0 ..< int(names.count) {
		names_add(out, instances.key_name(names, i), &full)
	}
}

@(private)
is_wanted :: proc(r: ^Reader, row: ^Row) -> bool {
	when ODIN_TEST {r.visits += 1}
	return row.scope == r.want.scope && row.identity == r.want.identity
}

// The place of the wanted instance in rows, -1 when not listed. kept says that
// rows are those of the current stamp, where the last answer still holds.
@(private)
find_wanted :: proc(r: ^Reader, rows: []Row, kept: bool) -> int {
	if !r.want.set {return -1}
	if kept && r.want.stamp == r.stamp {return r.want.index}
	at := r.want.index
	if at >= 0 && at < len(rows) && is_wanted(r, &rows[at]) {return at}
	for &row, i in rows {
		if is_wanted(r, &row) {return i}
	}
	return -1
}

// The details of the wanted instance, whose listed row is row. Empty when nothing
// is wanted, the instance is not listed (row nil) or it is gone. Show must give
// the instance of that row and of profile: another revision of it, or another
// profile's instance, is not published beside it.
@(private)
read_detail :: proc(r: ^Reader, row: ^Row, profile: ^instances.Text, root: instances.Root_Pin, out: ^Detail, problem: ^appmodel.Problem) -> bool {
	out^ = {}
	if row == nil {return true}
	want := r.want
	who := Who{
		profile  = instances.text_string(profile),
		scope    = want.scope,
		identity = instances.text_string(&want.identity),
		root     = root,
	}
	result := r.store.show(r.store.user, r.home, who, r.allocator)
	defer release(&result)
	if result.error == .Not_Found {return true}
	if result.error != .None || len(result.items) != 1 {
		appmodel.problem_set(problem, error_text(result.error))
		return false
	}
	if result.items[0].profile != profile^ || row_of(&result.items[0]) != row^ {
		appmodel.problem_set(problem, CHANGED_WHILE_READ)
		return false
	}
	environment_names(&out.environment, &result.items[0].env)
	if len(result.keys) == 1 {
		key_names(&out.variables, &result.keys[0].defaults)
		key_names(&out.nodes, &result.keys[0].patches)
	}
	#partial switch why := r.store.runs(r.store.user, r.home, who, out, r.allocator); why {
	case .None:
	case .Not_Found:
		out^ = {}
		return true
	case:
		out^ = {}
		appmodel.problem_set(problem, error_text(why))
		return false
	}
	out.present = true
	out.scope = want.scope
	out.identity = want.identity
	return true
}

// The stop this publication offers: the newest run of the detail, while active.
@(private)
stop_offered :: proc(root: instances.Root_Pin, profile: instances.Text, detail: ^Detail) -> Stop_Of {
	if !detail.present || detail.run_count == 0 {return {}}
	run := detail.runs[0]
	if !execution.active(run.phase) || run.session > appshell.MAX_TARGET_KEY {return {}}
	return {root, profile, detail.scope, detail.identity, run.session, run.revision}
}

reader_read :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	r.store.profile(r.store.user, r.home, r.observed)
	profile := r.profile
	switch r.observed.state {
	case .Refused:
		problem^ = r.observed.problem
		r.valid = false
		return .Failed
	case .Busy:
		// The profile of the last good read stays.
		if !r.has_profile {
			appmodel.problem_set(problem, "The profiles are in use by another command.")
			return .Failed
		}
	case .Ready, .Absent:
		text, ok := instances.text_make(screenprofiles.active_name(r.observed))
		if !ok {
			appmodel.problem_set(problem, "The profile name is too long.")
			return .Failed
		}
		profile = text
	}
	// Before any read, so that a change during it is seen next time.
	place, image, root := r.store.place(r.store.user, r.home, problem)
	if place == .Refused {
		r.valid = false
		return .Failed
	}
	folder := Folder.Absent if place == .Absent else Folder.Ready
	stale := !r.valid || full || !r.has_profile || profile != r.profile || folder != r.folder || image != r.image || root != r.root
	when MUTANT == "read_always" {
		stale = true
	}
	if !stale && r.detail_done {return .Unchanged}
	// Stays false unless this read completes.
	r.valid = false

	if stale {
		clear(&r.next)
		if folder == .Ready {
			for scope in ([2]instances.Scope{.User, .Project}) {
				result := r.store.list(r.store.user, r.home, instances.text_string(&profile), scope, root, r.allocator)
				added := append_rows(r, &result, problem)
				release(&result)
				if !added {return .Failed}
				if stop != nil && appservice.signal_stopped(stop) {return .Unchanged}
			}
		}
	}
	rows := r.next[:] if stale else r.rows[:]
	// Equal rows of another folder are other rows: their keys must not carry over.
	changed := stale && (!r.published || profile != r.profile || root != r.root || !slice.equal(rows, r.rows[:]))
	wanted := find_wanted(r, rows, !changed)
	detail: Detail
	if !read_detail(r, &rows[wanted] if wanted >= 0 else nil, &profile, root, &detail, problem) {return .Failed}
	// Rows and detail are of one image of one folder: nothing is kept when either
	// moved while the store was read. r.valid stays false, so the next poll reads again.
	if stale || wanted >= 0 {
		after, moved, moved_root := r.store.place(r.store.user, r.home, problem)
		if after == .Refused {return .Failed}
		if after != place || moved != image || moved_root != root {
			appmodel.problem_set(problem, CHANGED_WHILE_READ)
			return .Failed
		}
	}

	if r.published && !changed && folder == r.folder && detail == r.detail {
		r.image = image
		r.want.index, r.want.stamp = wanted, r.stamp
		r.valid, r.detail_done = true, true
		return .Unchanged
	}
	data, made := appmodel.draft_new(draft, Data)
	if !made {
		appmodel.problem_set(problem, "Not enough memory.")
		return .Failed
	}
	copied, err := make([]Row, len(rows), draft.allocator)
	if err != nil {
		appmodel.problem_set(problem, "Not enough memory.")
		return .Failed
	}
	copy(copied, rows)
	if changed {
		r.stamp += 1
		r.rows, r.next = r.next, r.rows
		r.profile = profile
		r.root = root
		r.has_profile = true
	}
	offered := stop_offered(root, profile, &detail)
	if offered != r.stop_of {
		r.stop_of, r.stop = offered, 0
		if offered != (Stop_Of{}) && r.stops < MAX_STOP_KEY {
			r.stops += 1
			r.stop = r.stops
		}
	}
	r.folder, r.image, r.detail = folder, image, detail
	r.want.index, r.want.stamp = wanted, r.stamp
	r.published, r.valid, r.detail_done = true, true, true
	data^ = {stamp = r.stamp, profile = r.profile, folder = folder, rows = copied, detail = detail, stop = r.stop}
	return .Published
}

@(private)
remove_instance :: proc(r: ^Reader, key: u64) -> Code {
	index, ok := screenfence.key_open(key, r.stamp, len(r.rows))
	if !ok {return .Stale}
	// Whatever follows, the list is read again.
	r.valid = false
	row := r.rows[index]
	profile := r.profile
	who := Who{
		profile  = instances.text_string(&profile),
		scope    = row.scope,
		identity = instances.text_string(&row.identity),
		root     = r.root,
	}
	if who.root.inode == 0 {return .Stale}
	// An instance with an active run is not removed. An error says nothing
	// about runs, so nothing is removed then either.
	history: Detail
	why := r.store.runs(r.store.user, r.home, who, &history, r.allocator)
	when MUTANT == "remove_unread" {
		why = .None
	}
	#partial switch why {
	case .None:
	case .Busy: return .Busy
	case .Not_Found: return .Stale
	case: return .Failed
	}
	if history.run_count > 0 && execution.active(history.runs[0].phase) {return .Running}
	#partial switch r.store.remove(r.store.user, r.home, who, row.revision, r.allocator) {
	case .None: return .Done
	case .Stale, .Not_Found: return .Stale
	case .Busy: return .Busy
	case .Indeterminate: return .Uncertain
	}
	return .Failed
}

// key: Data.stop of the publication the person answered.
@(private)
stop_run :: proc(r: ^Reader, key: u64) -> Code {
	if key == 0 || key != r.stop || !r.detail.present || r.detail.run_count == 0 {return .Stale}
	run := r.detail.runs[0]
	if !execution.active(run.phase) {return .Stale}
	of := r.stop_of
	who := Who{
		profile  = instances.text_string(&of.profile),
		scope    = of.scope,
		identity = instances.text_string(&of.identity),
		root     = of.root,
	}
	code := r.store.stop(r.store.user, r.home, who, run, virtual.arena_allocator(&r.scratch))
	free_all(virtual.arena_allocator(&r.scratch))
	r.valid = false
	return code
}

reader_act :: proc(r: ^Reader, action: appmodel.Action) -> u8 {
	switch action.verb {
	case VERB_SHOW:
		index, ok := screenfence.key_open(action.key, r.stamp, len(r.rows))
		if !ok {return u8(Code.Stale)}
		row := &r.rows[index]
		r.want = {set = true, scope = row.scope, identity = row.identity, index = index, stamp = r.stamp}
		r.detail_done = false
		return u8(Code.Done)
	case VERB_REMOVE:
		return u8(remove_instance(r, action.key))
	case VERB_STOP:
		return u8(stop_run(r, action.key))
	}
	return appmodel.CODE_UNSUPPORTED
}
