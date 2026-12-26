#+build darwin
// The reader of the service log. It runs on the worker thread only and never
// takes supervisor.lock.
package operations_screen

import "core:mem"
import "core:slice"
import "core:strings"

import appmodel "../../appmodel"
import appservice "../../appservice"

@(private)
Marks :: struct {
	stamps: [Which]Stamp,
	states: [Which]File_State,
}

Reader :: struct {
	store:     Store,
	home:      string, // lifetime: borrowed from Env, which outlives the hub
	allocator: mem.Allocator,
	buffer:    []u8, // lifetime: owned, MAX_TAIL long
	entries:   [MAX_ENTRIES]Entry, // newest first
	count:     int,
	skipped:   int,
	cut:       bool,
	published: bool,
	marks:     Marks, // of the published snapshot
}

reader_open :: proc(store: Store, home: string, a: mem.Allocator) -> (^Reader, bool) {
	r, err := new(Reader, a)
	if err != nil {return nil, false}
	r.store, r.home, r.allocator = store, home, a
	buffer, berr := make([]u8, MAX_TAIL, a)
	if berr != nil {
		reader_close(r)
		return nil, false
	}
	r.buffer = buffer
	return r, true
}

reader_close :: proc(r: ^Reader) {
	if r == nil {return}
	delete(r.buffer, r.allocator)
	free(r, r.allocator)
}

@(private)
value :: proc "contextless" (line: string, at: ^int) -> (text: Text, ok: bool) {
	start := at^
	for at^ < len(line) && line[at^] != '"' {
		switch line[at^] {
		case 'a' ..= 'z', '0' ..= '9', '_', '-':
		case:
			return
		}
		at^ += 1
	}
	n := at^ - start
	if n < 1 || n > len(text.bytes) || at^ >= len(line) {return}
	text.n = u8(copy(text.bytes[:], line[start:at^]))
	at^ += 1 // the closing quote
	return text, true
}

@(private)
literal :: proc "contextless" (line: string, at: ^int, want: string) -> bool {
	if len(line) - at^ < len(want) || line[at^:at^ + len(want)] != want {return false}
	at^ += len(want)
	return true
}

// {"detail":null|"x","event":"x","name":"x"} exactly as appservice writes it,
// without the newline.
parse_line :: proc "contextless" (line: string) -> (entry: Entry, ok: bool) {
	at := 0
	out: Entry
	if !literal(line, &at, `{"detail":`) {return}
	if !literal(line, &at, "null") {
		if !literal(line, &at, `"`) {return}
		detail, good := value(line, &at)
		if !good {return}
		out.detail = detail
	}
	if !literal(line, &at, `,"event":"`) {return}
	event, good := value(line, &at)
	if !good {return}
	if !literal(line, &at, `,"name":"`) {return}
	name, named := value(line, &at)
	if !named || !literal(line, &at, "}") || at != len(line) {return}
	out.event, out.name = event, name
	return out, true
}

// Adds the lines of a tail, newest first. The first piece of a tail that does
// not start the file and a last line without a newline are left out.
@(private)
scan :: proc(r: ^Reader, bytes: []u8, whole: bool) {
	text := string(bytes)
	if !whole {
		first := strings.index_byte(text, '\n')
		if first < 0 {return}
		text = text[first + 1:]
	}
	end := strings.last_index_byte(text, '\n')
	if end < 0 {return}
	text = text[:end] // without the torn last line
	for {
		start := strings.last_index_byte(text, '\n') + 1
		entry, ok := parse_line(text[start:])
		if r.count >= MAX_ENTRIES {
			r.cut = true
			return
		}
		if ok {
			r.entries[r.count] = entry
			r.count += 1
		} else {
			r.skipped += 1
		}
		if start == 0 {return}
		text = text[:start - 1]
	}
}

@(private)
unreadable :: proc(problem: ^appmodel.Problem) -> appmodel.Read_Status {
	appmodel.problem_set(problem, "The service log cannot be read.")
	return .Failed
}

// The log is rotated by a writer that the reader never locks: an attempt that
// meets a rotation is repeated this often, then left to the next poll.
MAX_ATTEMPTS :: 3

// The descriptors of one attempt.
@(private)
Handles :: struct {
	folder:     Log_Folder,
	has_folder: bool,
	fds:        [Which]i32,
	open:       [Which]bool,
}

// Closes every descriptor of the attempt, each once. False: a close failed.
@(private)
release :: proc(r: ^Reader, h: ^Handles) -> bool {
	ok := true
	for which in Which {
		if h.open[which] && !r.store.close(r.store.user, h.fds[which]) {ok = false}
	}
	if h.has_folder && !r.store.close(r.store.user, h.folder.fd) {ok = false}
	h^ = {}
	return ok
}

// marks tells what r.published and r.marks become, only after a Published draft
// whose descriptors all closed.
reader_read :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	for _ in 0 ..< MAX_ATTEMPTS {
		if stop != nil && appservice.signal_stopped(stop) {return .Unchanged}
		h: Handles
		marks := Marks{states = {.Current = .Missing, .Rotated = .Missing}}
		status, again := read_attempt(r, &h, &marks, full, stop, draft, problem)
		if !release(r, &h) {return unreadable(problem)}
		if again {continue}
		if status == .Published {r.published, r.marks = true, marks}
		return status
	}
	// Still being replaced: what is shown stays and the next poll reads again.
	return .Unchanged
}

// Fills h, which the caller releases, and marks. again: the log was replaced
// under the attempt, which published nothing.
@(private)
read_attempt :: proc(r: ^Reader, h: ^Handles, marks: ^Marks, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> (status: appmodel.Read_Status, again: bool) {
	folder, found := r.store.folder(r.store.user, r.home)
	if found == .Refused || found == .Failed {return unreadable(problem), false}
	if found == .Read {
		h.folder, h.has_folder = folder, true
		for which in Which {
			fd, stamp, state := r.store.open(r.store.user, folder, which)
			switch state {
			case .Read:
				h.fds[which], h.open[which] = fd, true
				marks.stamps[which] = stamp
			case .Missing:
			case .Replaced:
				return .Unchanged, true
			case .Refused, .Failed:
				return unreadable(problem), false
			}
			marks.states[which] = state
		}
	}
	// A rotation between the two opens shows one file under both names.
	current, rotated := marks.stamps[.Current], marks.stamps[.Rotated]
	if h.open[.Current] && h.open[.Rotated] && current.device == rotated.device && current.inode == rotated.inode {
		return .Unchanged, true
	}
	if !full && r.published && marks^ == r.marks {return .Unchanged, false}
	if stop != nil && appservice.signal_stopped(stop) {return .Unchanged, false}
	r.count, r.skipped, r.cut = 0, 0, false
	whole := false
	if h.open[.Current] {
		n, all, state := r.store.tail(r.store.user, h.fds[.Current], current.size, r.buffer)
		if state != .Read || n < 0 || n > len(r.buffer) {return unreadable(problem), false}
		whole = all
		if !all {r.cut = true}
		scan(r, r.buffer[:n], all)
	}
	// The rest comes from the rotated file, unless older current lines are hidden.
	if h.open[.Rotated] {
		if !h.open[.Current] || (whole && r.count < MAX_ENTRIES) {
			n, all, state := r.store.tail(r.store.user, h.fds[.Rotated], rotated.size, r.buffer)
			if state != .Read || n < 0 || n > len(r.buffer) {return unreadable(problem), false}
			if !all {r.cut = true}
			scan(r, r.buffer[:n], all)
		} else {
			r.cut = true
		}
	}
	data, ok := appmodel.draft_new(draft, Data)
	if !ok {
		appmodel.problem_set(problem, "Not enough memory.")
		return .Failed, false
	}
	entries, eerr := make([]Entry, r.count, draft.allocator)
	services, serr := make([]Service, MAX_SERVICES, draft.allocator)
	if eerr != nil || serr != nil {
		appmodel.problem_set(problem, "Not enough memory.")
		return .Failed, false
	}
	copy(entries, r.entries[:r.count])
	count := services_of(entries, services)
	data^ = {
		entries  = entries,
		services = services[:count],
		skipped  = r.skipped,
		cut      = r.cut,
		absent   = !h.open[.Current] && !h.open[.Rotated],
	}
	return .Published, false
}

// The last event of each name and how often it restarted, ordered by name.
// entries are newest first, so the first one seen is the last.
@(private)
services_of :: proc(entries: []Entry, out: []Service) -> (count: int) {
	for &entry in entries {
		at := -1
		for &service, i in out[:count] {
			if text_of(&service.last.name) == text_of(&entry.name) {
				at = i
				break
			}
		}
		if at < 0 {
			if count >= len(out) {continue}
			at = count
			out[at] = {last = entry}
			count += 1
		}
		if text_of(&entry.event) == "restarted" {out[at].restarts += 1}
	}
	slice.sort_by(out[:count], proc(a, b: Service) -> bool {
		x, y := a, b
		return text_of(&x.last.name) < text_of(&y.last.name)
	})
	return
}
