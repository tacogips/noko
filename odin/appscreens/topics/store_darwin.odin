#+build darwin
// The production store: the default topic store, task board and agent task
// database below HOME/.noko/nokoapp. A read creates, writes and removes
// nothing (invariant T1); only the agent database may roll back a journal that
// a killed writer left, as every command that reads it does.
package topics_screen

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"

import appmodel "../../appmodel"
import approot "../../approot"
import appservice "../../appservice"
import delegatestore "../../delegate/store"
import tp "../../topics"
import ts "../../topics/store"
import wb "../../workboard"
import wblocal "../../workboard/localdb"

@(private)
BOT :: tp.MainBot_ID(1)

@(private = "file")
NOT_PRIVATE :: "the folder or file is not private to you."
@(private = "file")
DAMAGED :: "the data is damaged."
@(private = "file")
OTHER_VERSION :: "written by another version of Noko."
@(private = "file")
NO_MEMORY :: "not enough memory."
@(private = "file")
UNREADABLE :: "cannot be read."
@(private = "file")
UNCLOSED :: "a folder could not be closed."

// How the store releases its folders. Store.user points to one in a check and is
// nil in production.
@(private)
Folders :: struct {
	user:  rawptr, // lifetime: the maker's, as long as the store
	close: proc(user: rawptr, fd: i32) -> bool, // the number is gone either way
}

// One release of an owned folder. A failed one is never repeated.
@(private)
folder_close :: proc(user: rawptr, fd: i32) -> bool {
	if user == nil {return posix.close(posix.FD(fd)) == .OK}
	folders := (^Folders)(user)
	return folders.close(folders.user, fd)
}

// The result of a read once its folder is released: a refused release fails a
// read that had not failed already, and what it read is not taken.
@(private = "file")
close_read :: proc(user: rawptr, fd: i32, result: Part_Result, why: ^appmodel.Problem) -> Part_Result {
	if folder_close(user, fd) || result == .Failed {return result}
	appmodel.problem_set(why, UNCLOSED)
	return .Failed
}

@(private)
Part_Open :: enum u8 {
	Ready,
	Absent,
	Failed,
}

// Opens HOME/.noko/nokoapp/<name> without following a link and never creates.
// fd is owned by the caller and valid only on Ready. The application root is
// released before the folder is handed over.
@(private)
open_part :: proc(user: rawptr, home: string, name: cstring, why: ^appmodel.Problem) -> (fd: i32, result: Part_Open) {
	root, status, refusal := approot.open_explained(home, .App, false)
	switch status {
	case .Ready:
	case .Absent:
		return -1, .Absent
	case .No_Home:
		appmodel.problem_set(why, "HOME is not set.")
		return -1, .Failed
	case .Unsafe, .IO:
		if refusal.cause != .None {
			text := [appmodel.MAX_PROBLEM]u8{}
			n := copy(text[:], refusal.part)
			n += copy(text[n:], " ")
			n += copy(text[n:], approot.cause_text(refusal.cause))
			n += copy(text[n:], ".")
			appmodel.problem_set(why, string(text[:n]))
		} else {
			appmodel.problem_set(why, status == .Unsafe ? NOT_PRIVATE : UNREADABLE)
		}
		return -1, .Failed
	}
	fd, result = open_child(user, posix.FD(root), name, why)
	if !folder_close(user, root) {
		if result == .Ready {_ = folder_close(user, fd)} // failed already
		// The first diagnosis stays.
		if result != .Failed {appmodel.problem_set(why, UNCLOSED)}
		return -1, .Failed
	}
	return
}

@(private = "file")
open_child :: proc(user: rawptr, root: posix.FD, name: cstring, why: ^appmodel.Problem) -> (fd: i32, result: Part_Open) {
	child := posix.openat(root, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if child < 0 {
		#partial switch posix.errno() {
		case .ENOENT:
			return -1, .Absent
		case .ELOOP, .ENOTDIR:
			appmodel.problem_set(why, NOT_PRIVATE)
		case:
			appmodel.problem_set(why, UNREADABLE)
		}
		return -1, .Failed
	}
	st: posix.stat_t
	if posix.fstat(child, &st) != .OK ||
	   !approot.component_private(
		   {mode = u32(transmute(posix._mode_t)st.st_mode), uid = u32(st.st_uid), euid = u32(posix.geteuid())},
	   ) {
		_ = folder_close(user, i32(child)) // failed already
		appmodel.problem_set(why, NOT_PRIVATE)
		return -1, .Failed
	}
	return i32(child), .Ready
}

// HOME/.noko/nokoapp/<leaf> in buffer, NUL-terminated.
@(private)
app_path :: proc(home, leaf: string, buffer: ^[approot.MAX_PATH + 64]u8) -> (string, bool) {
	root: [approot.MAX_PATH]u8
	base, ok := approot.locate(home, .App, root[:])
	if !ok || len(base) + 1 + len(leaf) >= len(buffer) {return "", false}
	n := copy(buffer[:], base)
	n += copy(buffer[n:], "/")
	n += copy(buffer[n:], leaf)
	buffer[n] = 0
	return string(buffer[:n]), true
}

@(private = "file")
stamp :: proc(user: rawptr, home: string, part: Part) -> Stamp {
	leaf: string
	switch part {
	case .Topics: leaf = "topics/topics.img"
	case .Board: leaf = "tasks/tasks.sqlite"
	case .Agents: leaf = "drones/drones.db"
	}
	buffer: [approot.MAX_PATH + 64]u8
	path, ok := app_path(home, leaf, &buffer)
	if !ok {return {}}
	st: posix.stat_t
	if posix.lstat(cstring(raw_data(path)), &st) != .OK {return {}}
	return {
		present     = true,
		device      = u64(st.st_dev),
		inode       = u64(st.st_ino),
		size        = u64(st.st_size),
		seconds     = i64(st.st_mtim.tv_sec),
		nanoseconds = i64(st.st_mtim.tv_nsec),
	}
}

@(private = "file")
read_topics :: proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Topic_In, why: ^appmodel.Problem) -> Part_Result {
	fd, opened := open_part(user, home, "topics", why)
	switch opened {
	case .Ready:
	case .Absent: return .Read
	case .Failed: return .Failed
	}
	return close_read(user, fd, list_topics(fd, a, out, why), why)
}

@(private = "file")
list_topics :: proc(fd: i32, a: mem.Allocator, out: ^[]Topic_In, why: ^appmodel.Problem) -> Part_Result {
	// About 100 KB, too large for the stack.
	views, verr := new([tp.MAX_TOPICS]tp.View, a)
	if verr != nil {
		appmodel.problem_set(why, NO_MEMORY)
		return .Failed
	}
	directory, policy := disclosure_pin(fd, ts.IMAGE_NAME)
	n, reason := ts.list(fd, BOT, views, a)
	switch reason {
	case .None:
	case .Missing:
		return .Read
	case .Busy:
		return .Busy
	case .Unsafe:
		appmodel.problem_set(why, NOT_PRIVATE)
		return .Failed
	case .Corrupt:
		appmodel.problem_set(why, DAMAGED)
		return .Failed
	case .Unsupported:
		appmodel.problem_set(why, OTHER_VERSION)
		return .Failed
	case .Out_Of_Memory:
		appmodel.problem_set(why, NO_MEMORY)
		return .Failed
	case .Invalid, .Invalid_Topic, .Invalid_Title, .Wrong_Bot, .Duplicate, .Stale, .Stale_Order, .Scope_Mismatch, .No_Op,
	     .Illegal_Transition, .Not_Active, .Not_Due, .Bad_Deadline, .Clock_Regressed, .Conflict, .Limit, .Admission_Full,
	     .Overflow, .Cursor_Future, .Cursor_Expired, .IO, .Indeterminate, .Not_Repository, .Remote_Ref_Unsupported:
		appmodel.problem_set(why, UNREADABLE)
		return .Failed
	}
	after_dir, after_policy := disclosure_pin(fd, ts.IMAGE_NAME)
	if after_dir != directory || after_policy != policy {directory, policy = {}, {}}
	list, lerr := make([]Topic_In, n, a)
	if lerr != nil {
		appmodel.problem_set(why, NO_MEMORY)
		return .Failed
	}
	for &view, i in views[:n] {
		id, ierr := strings.clone(wb.topic_string(&view.id), a)
		title, terr := strings.clone(tp.view_title(&view), a)
		if ierr != nil || terr != nil {
			appmodel.problem_set(why, NO_MEMORY)
			return .Failed
		}
		list[i] = {id = id, title = title, life = view.life, pinned = view.pinned,
		           revision = view.revision, directory = directory, policy = policy}
	}
	out^ = list
	return .Read
}

// The board is read in one transaction. Its state lives in the temporary
// allocator, which the hub empties after the job; what is kept is copied into a.
@(private = "file")
read_board :: proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Task_In, why: ^appmodel.Problem) -> Part_Result {
	session, opened := wblocal.open(home, false)
	switch opened {
	case .None:
	case .Missing:
		return .Read
	case .Busy:
		return .Busy
	case .Unsafe:
		appmodel.problem_set(why, NOT_PRIVATE)
		return .Failed
	case .Unsupported:
		appmodel.problem_set(why, OTHER_VERSION)
		return .Failed
	case .Corrupt:
		appmodel.problem_set(why, DAMAGED)
		return .Failed
	case .Out_Of_Memory:
		appmodel.problem_set(why, NO_MEMORY)
		return .Failed
	case .Home, .IO, .Indeterminate:
		appmodel.problem_set(why, UNREADABLE)
		return .Failed
	}
	defer wblocal.close(&session)
	state, registry, loaded := wblocal.load(&session, context.temp_allocator)
	switch loaded {
	case .None:
	case .Busy:
		return .Busy
	case .Corrupt:
		appmodel.problem_set(why, DAMAGED)
		return .Failed
	case .Unsupported:
		appmodel.problem_set(why, OTHER_VERSION)
		return .Failed
	case .Out_Of_Memory:
		appmodel.problem_set(why, NO_MEMORY)
		return .Failed
	case .Unsafe:
		appmodel.problem_set(why, NOT_PRIVATE)
		return .Failed
	case .Missing, .Home, .IO, .Indeterminate:
		appmodel.problem_set(why, UNREADABLE)
		return .Failed
	}
	// lifetime: both live in the temporary allocator until the job ends.
	defer wb.state_release(&state)
	defer wb.registry_release(&registry)
	rows, reason := wb.list(&state, nil, nil, context.temp_allocator)
	#partial switch reason {
	case .None:
	case .Out_Of_Memory:
		appmodel.problem_set(why, NO_MEMORY)
		return .Failed
	case .Corrupt_Graph:
		appmodel.problem_set(why, DAMAGED)
		return .Failed
	case:
		appmodel.problem_set(why, UNREADABLE)
		return .Failed
	}
	list, lerr := make([]Task_In, len(rows.rows), a)
	if lerr != nil {
		appmodel.problem_set(why, NO_MEMORY)
		return .Failed
	}
	for &row, i in rows.rows {
		topic := row.topic
		name, nerr := strings.clone(wb.topic_string(&topic), a)
		title, terr := strings.clone(cut_title(row.title), a)
		ident := ""
		if at := wb.item_record(&registry, row.id); at >= 0 {
			copied, cerr := strings.clone(wb.public_text(&registry.items[at].public), a)
			if cerr != nil {
				appmodel.problem_set(why, NO_MEMORY)
				return .Failed
			}
			ident = copied
		}
		if nerr != nil || terr != nil {
			appmodel.problem_set(why, NO_MEMORY)
			return .Failed
		}
		list[i] = {id = u64(row.id), public = ident, topic = name, title = title, kind = row.kind, status = row.status}
	}
	out^ = list
	return .Read
}

// Opens the agent database of an opened drones folder. .Ok gives a store that
// the caller closes.
@(private)
open_agents :: proc(fd: i32, home: string, access: delegatestore.Access) -> (delegatestore.Store, delegatestore.Status) {
	buffer: [approot.MAX_PATH + 64]u8
	path, ok := app_path(home, "drones", &buffer)
	if !ok {return {}, .Unsafe}
	return delegatestore.open(fd, path, access)
}

@(private = "file")
store_problem :: proc(status: delegatestore.Status, why: ^appmodel.Problem) -> Part_Result {
	switch status {
	case .Ok, .Absent:
		return .Read
	case .Busy:
		return .Busy
	case .Unsafe:
		appmodel.problem_set(why, NOT_PRIVATE)
	case .Foreign:
		appmodel.problem_set(why, OTHER_VERSION)
	case .Io, .Not_Found, .Stale:
		appmodel.problem_set(why, UNREADABLE)
	}
	return .Failed
}

@(private = "file")
read_agents :: proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Agent_In, more: ^bool, why: ^appmodel.Problem) -> Part_Result {
	fd, opened := open_part(user, home, "drones", why)
	switch opened {
	case .Ready:
	case .Absent: return .Read
	case .Failed: return .Failed
	}
	return close_read(user, fd, list_agents(fd, home, a, out, more, why), why)
}

// The store is closed on return, before the caller releases its folder.
@(private = "file")
list_agents :: proc(fd: i32, home: string, a: mem.Allocator, out: ^[]Agent_In, more: ^bool, why: ^appmodel.Problem) -> Part_Result {
	directory, database := disclosure_pin(fd, delegatestore.DATABASE)
	store, status := open_agents(fd, home, .Read)
	if status != .Ok {return store_problem(status, why)}
	records, older, read := delegatestore.recent(&store, MAX_AGENTS)
	current := delegatestore.named_database(&store)
	closed := delegatestore.close_checked(&store)
	if read != .Ok {return store_problem(read, why)}
	if !closed {
		appmodel.problem_set(why, UNCLOSED)
		return .Failed
	}
	after_dir, after_db := disclosure_pin(fd, delegatestore.DATABASE)
	if !current || after_dir != directory || after_db.id != database.id {directory, database = {}, {}}
	list, lerr := make([]Agent_In, len(records), a)
	if lerr != nil {
		appmodel.problem_set(why, NO_MEMORY)
		return .Failed
	}
	for record, i in records {
		// lifetime: the strings of recent live in the temporary allocator, which
		// the hub empties after the job. Only copies are kept.
		id, ierr := strings.clone(record.id, a)
		topic, terr := strings.clone(record.topic, a)
		reason, rerr := strings.clone(record.reason, a)
		dir, derr := strings.clone(record.working_dir, a)
		if ierr != nil || terr != nil || rerr != nil || derr != nil {
			appmodel.problem_set(why, NO_MEMORY)
			return .Failed
		}
		// The message, answer and detail are not read into the snapshot (T10).
		list[i] = {
			drone       = pinned_drone(id, directory, database.id),
			id          = id,
			topic       = topic,
			reason      = reason,
			working_dir = dir,
			agent       = record.agent,
			state       = record.state,
			cancelling  = record.cancel_requested,
			elapsed_ms  = record.elapsed_ms,
		}
	}
	out^, more^ = list, older
	return .Read
}

// Lost only when the run lock is free and a read after the probe still shows
// the task active. It never settles the record: the next drone command does.
@(private = "file")
owner :: proc(user: rawptr, home, id: string) -> Owner {
	why: appmodel.Problem
	fd, opened := open_part(user, home, "drones", &why)
	if opened != .Ready {return .Alive}
	found := probe_owner(fd, home, id)
	// A probe whose folder was not released proves nothing.
	if !folder_close(user, fd) {return .Alive}
	return found
}

@(private = "file")
probe_owner :: proc(fd: i32, home, id: string) -> Owner {
	buffer: [64]u8
	name, ok := delegatestore.run_lock_name(&buffer, id)
	if !ok || delegatestore.lock_probe(fd, name) != .Free {return .Alive}
	store, status := open_agents(fd, home, .Read)
	if status != .Ok {return .Alive}
	defer delegatestore.close(&store)
	record, got := delegatestore.get(&store, id)
	if got == .Ok && (record.state == .Starting || record.state == .Running) {return .Lost}
	return .Alive
}

@(private = "file")
code_of :: proc(status: delegatestore.Status) -> Act_Code {
	switch status {
	case .Ok: return .Done
	case .Not_Found, .Absent: return .Gone
	case .Busy: return .Busy
	case .Unsafe, .Foreign, .Io, .Stale: return .Failed
	}
	return .Failed
}

@(private = "file")
cancel :: proc(user: rawptr, home, id: string) -> Act_Code {
	why: appmodel.Problem
	fd, opened := open_part(user, home, "drones", &why)
	switch opened {
	case .Ready:
	case .Absent: return .Gone
	case .Failed: return .Failed
	}
	code := ask_cancel(fd, home, id)
	return closed_action(user, fd, code)
}

// The code of an action once its folder is released. An applied one stays
// applied: it is told apart and neither repeated nor called failed.
@(private = "file")
closed_action :: proc(user: rawptr, fd: i32, code: Act_Code) -> Act_Code {
	if folder_close(user, fd) {return code}
	#partial switch code {
	case .Done: return .Done_Unclosed
	case .Requested: return .Requested_Unclosed
	}
	return code
}

@(private = "file")
ask_cancel :: proc(fd: i32, home, id: string) -> Act_Code {
	store, status := open_agents(fd, home, .Write)
	if status != .Ok {return code_of(status)}
	defer delegatestore.close(&store)
	state, asked := delegatestore.request_cancel(&store, id)
	if asked != .Ok {return code_of(asked)}
	// A queued task is cancelled at once; an active one only gets the request.
	return .Requested if state == .Starting || state == .Running else .Done
}

@(private = "file")
pause :: proc(user: rawptr, home, topic: string, pausing: bool) -> Act_Code {
	why: appmodel.Problem
	fd, opened := open_part(user, home, "topics", &why)
	switch opened {
	case .Ready:
	case .Absent: return .Gone
	case .Failed: return .Failed
	}
	return closed_action(user, fd, apply_pause(fd, topic, pausing))
}

@(private = "file")
apply_pause :: proc(fd: i32, topic: string, pausing: bool) -> Act_Code {
	id, ok := wb.topic_make(topic)
	if !ok {return .Gone}
	op: tp.Op = tp.Pause{}
	if !pausing {
		now := time.time_to_unix(time.now())
		if now < 0 {return .Failed}
		op = tp.Resume{now = tp.Tick(now)}
	}
	// The revision is read under the exclusive lock, so the change applies to
	// the topic as it is, not as it was drawn.
	result := ts.apply_default(fd, BOT, id, op, context.temp_allocator)
	switch result.reason {
	case .None, .No_Op: return .Done
	case .Missing: return .Gone
	case .Busy: return .Busy
	case .Not_Due: return .Not_Due
	case .Illegal_Transition, .Clock_Regressed, .Bad_Deadline, .Stale: return .Refused
	case .Invalid, .Invalid_Topic, .Invalid_Title, .Wrong_Bot, .Duplicate, .Stale_Order, .Scope_Mismatch, .Not_Active,
	     .Conflict, .Limit, .Admission_Full, .Overflow, .Cursor_Future, .Cursor_Expired, .Unsafe, .Unsupported,
	     .Corrupt, .Out_Of_Memory, .IO, .Indeterminate, .Not_Repository, .Remote_Ref_Unsupported:
		return .Failed
	}
	return .Failed
}

production_store :: proc() -> Store {
	return {stamp = stamp, topics = read_topics, board = read_board, agents = read_agents, owner = owner, cancel = cancel, pause = pause}
}

@(private)
source_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {
	r, ok := reader_open(production_store(), env.home, a)
	if ok {
		r.work = work_open((^Local_Work)(env.local_work), env.home, a)
		r.detail_host = (^Detail_Host)(env.topic_disclosure)
	}
	return r, ok
}

@(private)
source_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	return reader_read((^Reader)(state), full, stop, draft, problem)
}

@(private)
source_act :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> u8 {
	return reader_act((^Reader)(state), action)
}

@(private)
source_close :: proc(state: rawptr) {
	reader_close((^Reader)(state))
}
