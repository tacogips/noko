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

reader_read :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	marks: Marks
	for which in Which {
		marks.stamps[which], marks.states[which] = r.store.stamp(r.store.user, r.home, which)
		if marks.states[which] == .Refused || marks.states[which] == .Failed {return unreadable(problem)}
	}
	if !full && r.published && marks == r.marks {return .Unchanged}
	if stop != nil && appservice.signal_stopped(stop) {return .Unchanged}
	r.count, r.skipped, r.cut = 0, 0, false
	current, rotated: File_State = .Missing, .Missing
	n, whole, state := r.store.tail(r.store.user, r.home, .Current, r.buffer)
	current = state
	if state == .Refused || state == .Failed {return unreadable(problem)}
	if state == .Read {
		if n < 0 || n > len(r.buffer) {return unreadable(problem)}
		if !whole {r.cut = true}
		scan(r, r.buffer[:n], whole)
	}
	// The rest comes from the rotated file, unless older current lines are hidden.
	if state == .Missing || (whole && r.count < MAX_ENTRIES) {
		m, all, other := r.store.tail(r.store.user, r.home, .Rotated, r.buffer)
		rotated = other
		if other == .Refused || other == .Failed {return unreadable(problem)}
		if other == .Read {
			if m < 0 || m > len(r.buffer) {return unreadable(problem)}
			if !all {r.cut = true}
			scan(r, r.buffer[:m], all)
		}
	} else if state == .Read && marks.states[.Rotated] == .Read {
		r.cut = true
	}
	data, ok := appmodel.draft_new(draft, Data)
	if !ok {
		appmodel.problem_set(problem, "Not enough memory.")
		return .Failed
	}
	entries, eerr := make([]Entry, r.count, draft.allocator)
	services, serr := make([]Service, MAX_SERVICES, draft.allocator)
	if eerr != nil || serr != nil {
		appmodel.problem_set(problem, "Not enough memory.")
		return .Failed
	}
	copy(entries, r.entries[:r.count])
	count := services_of(entries, services)
	data^ = {
		entries  = entries,
		services = services[:count],
		skipped  = r.skipped,
		cut      = r.cut,
		absent   = current == .Missing && rotated == .Missing,
	}
	r.published, r.marks = true, marks
	return .Published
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
