#+test
#+build darwin
package flows_screen

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

import appmodel "../../appmodel"
import appshell "../../appshell"
import flowcanvas "canvas"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import window "../../../vendor/emaki/odin/gekko/window"

// ---- the fake store ----------------------------------------------------------

@(private = "file")
DAILY :: `{"format":"noko-plan-1","id":"daily","entryStepId":"a","nodes":[{"id":"seed","kind":"literal","text":"q"}],"steps":[{"id":"a","nodeId":"seed"}],"transitions":[]}`

@(private = "file")
WAVE :: `{"format":"noko-local-v1","id":"wave","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"worker","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"worker"},{"id":"end","nodeId":"worker"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["a","b"],"concurrency":1}}}]}`

@(private = "file")
EMPTY :: `{"packages":[]}`

@(private = "file")
OFFER_APP :: `{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"1.0.0"}]}`

@(private = "file")
INSTALLED_APP :: `{"packages":[{"name":"app","version":"1.0.0","dependencies":[]}]}`

@(private = "file")
Fake :: struct {
	ids:                       [dynamic]Found,
	source:                    string, // of every definition
	definition_problem:        string,
	listings:                  [Listing]string,
	problems:                  [Part]string,
	stamps:                    [Part]u64,
	calls:                     [Part]int,
	definitions, installs:     int,
	report, warning, refusal:  string,
	installs_change_installed: bool,
	install_version:           [32]u8, // of the last install
	install_version_n:         int,
}

@(private = "file")
fake_stamp :: proc(user: rawptr, part: Part) -> Stamp {
	return {{inode = (^Fake)(user).stamps[part]}, {}}
}

@(private = "file")
fake_workflows :: proc(user: rawptr, a: mem.Allocator) -> ([]Found, string) {
	f := (^Fake)(user)
	f.calls[.Workflows] += 1
	if f.problems[.Workflows] != "" {return nil, f.problems[.Workflows]}
	out := make([]Found, len(f.ids), a)
	copy(out, f.ids[:])
	return out, ""
}

@(private = "file")
fake_definition :: proc(user: rawptr, id: string, a: mem.Allocator) -> (Definition, string) {
	f := (^Fake)(user)
	f.definitions += 1
	if f.definition_problem != "" {return {}, f.definition_problem}
	bytes := make([]u8, len(f.source), a)
	copy(bytes, f.source)
	return {bytes = bytes, sequence = 1, active = true}, ""
}

@(private = "file")
fake_packages :: proc(user: rawptr, listing: Listing, a: mem.Allocator) -> (string, string) {
	f := (^Fake)(user)
	part := Part.Installed if listing == .Installed else Part.Offered
	f.calls[part] += 1
	if f.problems[part] != "" {return "", f.problems[part]}
	text := f.listings[listing]
	return text if text != "" else EMPTY, ""
}

@(private = "file")
fake_install :: proc(user: rawptr, name, version: string, a: mem.Allocator) -> (string, string, string) {
	f := (^Fake)(user)
	f.installs += 1
	f.install_version_n = copy(f.install_version[:], version)
	if f.refusal != "" {return "", "", f.refusal}
	if f.installs_change_installed {
		f.listings[.Installed] = INSTALLED_APP
		f.stamps[.Installed] += 1
	}
	return f.report, f.warning, ""
}

@(private = "file")
store_of :: proc(f: ^Fake) -> Store {
	return {user = f, stamp = fake_stamp, workflows = fake_workflows, definition = fake_definition, packages = fake_packages, install = fake_install}
}

@(private = "file")
fake_done :: proc(f: ^Fake) {
	delete(f.ids)
}

@(private = "file")
opened :: proc(t: ^testing.T, f: ^Fake) -> ^Reader {
	r, ok := reader_open(store_of(f), context.allocator)
	testing.expect(t, ok)
	return r
}

// One read with its data, which is nil unless something was published.
@(private = "file")
read :: proc(r: ^Reader, full := false) -> (status: appmodel.Read_Status, data: ^Data) {
	draft := appmodel.Draft{allocator = context.temp_allocator}
	problem: appmodel.Problem
	status = reader_read(r, full, nil, &draft, &problem)
	if status == .Published || status == .More {data = (^Data)(draft.data)}
	return
}

// Reads until nothing is left to read; the last published data, or nil.
@(private = "file")
settle :: proc(r: ^Reader, full := false) -> (data: ^Data) {
	status, first := read(r, full)
	data = first
	for _ in 0 ..< 20 {
		if status != .More {break}
		next: ^Data
		status, next = read(r)
		if next != nil {data = next}
	}
	return
}

@(private = "file")
key_named :: proc(data: ^Data, name: string) -> u64 {
	for row in data.packages {
		if row.name == name {return row.key}
	}
	for row in data.workflows {
		if row.id == name {return row.key}
	}
	return 0
}

@(private = "file")
offer_named :: proc(data: ^Data, name: string) -> u64 {
	for row in data.packages {
		if row.name == name {return row.offer}
	}
	return 0
}

// The offer of a name in the reader's own rows.
@(private = "file")
merged_offer :: proc(r: ^Reader, name: string) -> u64 {
	for row in r.merged.packages {
		if row.name == name {return row.offer}
	}
	return 0
}

// A search answer written whole into a buffer, or not at all.
@(private = "file")
Answer :: struct {
	buf:     []u8,
	n, hits: int,
	short:   bool, // something did not fit
}

@(private = "file")
put :: proc(w: ^Answer, parts: ..string) {
	for part in parts {
		if w.short || len(part) > len(w.buf) - w.n {
			w.short = true
			return
		}
		w.n += copy(w.buf[w.n:], part)
	}
}

// One hit. A repeat of a name has its own directory: name-repeat.
@(private = "file")
put_hit :: proc(w: ^Answer, name: string, repeat := 0) {
	digits: [24]u8
	suffix := fmt.bprintf(digits[:], "-%d", repeat) if repeat > 0 else ""
	put(w, "," if w.hits > 0 else `{"packages":[`)
	put(w, `{"name":"`, name, `","directory":"`, name, suffix, `","kind":"workflow","version":"1.0.0"}`)
	w.hits += 1
}

@(private = "file")
answer_text :: proc(w: ^Answer) -> (string, bool) {
	put(w, `]}`)
	return string(w.buf[:w.n]), !w.short
}

// A search answer of p0000 to p2045, then y, then z zs times: the first `hits`
// hits of that. p0000 is listed twice when twice. False when buf is too short.
@(private = "file")
search :: proc(buf: []u8, twice: bool, zs, hits: int) -> (string, bool) {
	w := Answer{buf = buf}
	name_buf: [8]u8
	for i in 0 ..< 2046 {
		name := fmt.bprintf(name_buf[:], "p%04d", i)
		if w.hits < hits {put_hit(&w, name)}
		if twice && i == 0 && w.hits < hits {put_hit(&w, name, 1)}
	}
	if w.hits < hits {put_hit(&w, "y")}
	for k in 0 ..< zs {
		if w.hits < hits {put_hit(&w, "z", k)}
	}
	return answer_text(&w)
}

// Reads the hit names out of a listing by its text alone, not by how it was
// written: there are `count` of them and the last ones are `tail`, in order.
@(private = "file")
listing_is :: proc(text: string, count: int, tail: []string) -> bool {
	KEY :: `"name":"`
	rest, n := text, 0
	for {
		at := strings.index(rest, KEY)
		if at < 0 {break}
		rest = rest[at + len(KEY):]
		end := strings.index_byte(rest, '"')
		if end < 0 {return false}
		from := count - len(tail)
		if n >= from && n < count && rest[:end] != tail[n - from] {return false}
		n += 1
		rest = rest[end:]
	}
	return n == count
}

// The answer of search, checked by listing_is. It lives in the temporary
// allocator, as long as the fake that lists it. False, and nothing to feed, when
// it is not the listing asked for.
@(private = "file")
listed :: proc(t: ^testing.T, twice: bool, zs, hits: int, tail: []string, loc := #caller_location) -> (string, bool) {
	buf, err := make([]u8, 256 * 1024, context.temp_allocator)
	if !testing.expect(t, err == nil, loc = loc) {return "", false}
	text, whole := search(buf, twice, zs, hits)
	if !testing.expect(t, whole, "the listing did not fit", loc = loc) {return "", false}
	if !testing.expect(t, listing_is(text, hits, tail), "not the listing asked for", loc = loc) {return "", false}
	// A wrong count or last name would be noticed.
	if !testing.expect(t, !listing_is(text, hits + 1, tail) && !listing_is(text, hits, {"unlisted"}), loc = loc) {return "", false}
	// The repeat of p0000 has its own directory.
	if twice {
		first := strings.contains(text, `"directory":"p0000","`) && strings.contains(text, `"directory":"p0000-1","`)
		if !testing.expect(t, first, loc = loc) {return "", false}
	}
	return text, true
}

// A buffer that is too short is reported, so no refusal is its doing.
@(private = "file")
short_listing_reported :: proc(t: ^testing.T) -> bool {
	buf: [100]u8
	_, whole := search(buf[:], true, 2, 2049)
	return testing.expect(t, !whole)
}

@(private = "file")
act :: proc(r: ^Reader, verb: u8, key: u64) -> u8 {
	return reader_act(r, {ticket = 1, verb = verb, key = key})
}

// ---- the reader --------------------------------------------------------------

@(test)
first_read_in_parts :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Installed = INSTALLED_APP, .Offered = OFFER_APP}}
	defer fake_done(&f)
	append(&f.ids, Found{"daily", 1})
	r := opened(t, &f)
	defer reader_close(r)
	status, data := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.More)
	testing.expect(t, data.notes[.Workflows].ready && !data.notes[.Installed].ready && !data.notes[.Offered].ready)
	status, data = read(r)
	testing.expect_value(t, status, appmodel.Read_Status.More)
	testing.expect(t, data.notes[.Installed].ready && !data.notes[.Offered].ready)
	status, data = read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	testing.expect(t, data.notes[.Offered].ready)
	testing.expect_value(t, f.calls, [Part]int{.Workflows = 1, .Installed = 1, .Offered = 1})
}

@(test)
unchanged_costs_nothing :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Installed = INSTALLED_APP, .Offered = OFFER_APP}}
	defer fake_done(&f)
	append(&f.ids, Found{"daily", 1})
	r := opened(t, &f)
	defer reader_close(r)
	settle(r)
	for _ in 0 ..< 10 {
		status, _ := read(r)
		testing.expect_value(t, status, appmodel.Read_Status.Unchanged)
	}
	testing.expect_value(t, f.calls, [Part]int{.Workflows = 1, .Installed = 1, .Offered = 1})
}

@(test)
stamp_reads_one_part :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Installed = INSTALLED_APP, .Offered = OFFER_APP}}
	defer fake_done(&f)
	r := opened(t, &f)
	defer reader_close(r)
	settle(r)
	f.stamps[.Installed] += 1
	status, _ := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.calls, [Part]int{.Workflows = 1, .Installed = 2, .Offered = 1})
}

@(test)
failure_keeps_rows :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Installed = INSTALLED_APP}}
	defer fake_done(&f)
	r := opened(t, &f)
	defer reader_close(r)
	settle(r) // one installed row
	f.problems[.Installed] = "boom"
	f.stamps[.Installed] += 1
	status, data := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	testing.expect_value(t, data.notes[.Installed].problem, "boom")
	testing.expect_value(t, len(data.packages), 1)
	testing.expect_value(t, f.calls[.Installed], 2)
	// The next call comes with the fifth read after the failure.
	for _ in 0 ..< 4 {
		status, _ = read(r)
		testing.expect_value(t, status, appmodel.Read_Status.Unchanged)
	}
	testing.expect_value(t, f.calls[.Installed], 2)
	status, _ = read(r)
	testing.expect_value(t, f.calls[.Installed], 3)
	testing.expect_value(t, status, appmodel.Read_Status.Unchanged) // the same failure
	f.problems[.Installed] = ""
	for _ in 0 ..< 4 {read(r)}
	testing.expect_value(t, f.calls[.Installed], 3)
	status, data = read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	testing.expect_value(t, data.notes[.Installed].problem, "")
	testing.expect_value(t, f.calls[.Installed], 4)
}

@(test)
keys_survive :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	append(&f.ids, Found{"b", 1}, Found{"d", 1})
	r := opened(t, &f)
	defer reader_close(r)
	data := settle(r)
	b, d := key_named(data, "b"), key_named(data, "d")
	testing.expect(t, b != 0 && d != 0 && b != d)

	clear(&f.ids)
	append(&f.ids, Found{"a", 1}, Found{"b", 1}, Found{"c", 1}, Found{"d", 1})
	f.stamps[.Workflows] += 1
	data = settle(r)
	a, c := key_named(data, "a"), key_named(data, "c")
	testing.expect_value(t, key_named(data, "b"), b)
	testing.expect_value(t, key_named(data, "d"), d)
	testing.expect(t, a != 0 && c != 0 && a != c && a != b && a != d && c != b && c != d)

	clear(&f.ids)
	append(&f.ids, Found{"d", 1})
	f.stamps[.Workflows] += 1
	data = settle(r)
	testing.expect_value(t, len(data.workflows), 1)
	testing.expect_value(t, key_named(data, "d"), d)

	append(&f.ids, Found{"b", 1})
	f.stamps[.Workflows] += 1
	data = settle(r)
	testing.expect_value(t, key_named(data, "b"), b)
	testing.expect_value(t, data.workflows[0].id, "b") // sorted by id
}

@(test)
merge_states :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {
		.Installed = `{"packages":[{"name":"a","version":"1.0.0"},{"name":"b","version":"1.0.0","dependencies":["x","y"]},{"name":"e","version":"1.0.0"},{"name":"f","version":"1.0.0"}]}`,
		.Offered = `{"packages":[{"name":"a","directory":"a","kind":"workflow","version":"1.0.0"},{"name":"b","directory":"b","kind":"workflow","version":"2.0.0"},{"name":"c","directory":"c","kind":"workflow","version":"1.0.0","title":"Cee","description":"does c","workflowIds":["one","two"],"tags":["t"]},{"name":"d","directory":"d","kind":"workflow"},{"name":"d","directory":"e","kind":"workflow"},{"name":"f","directory":"f","kind":"workflow","version":"2.0.0"},{"name":"f","directory":"g","kind":"workflow","version":"3.0.0"},{"name":"g","directory":"g","kind":"plugin"}]}`,
	}}
	defer fake_done(&f)
	r := opened(t, &f)
	defer reader_close(r)
	data := settle(r)
	names := [?]string{"a", "b", "c", "d", "e", "f", "g"}
	states := [?]Package_State{.Installed, .Other_Version, .Offered, .Ambiguous, .Installed, .Installed, .Unsupported}
	testing.expect_value(t, len(data.packages), len(names))
	for row, i in data.packages {
		testing.expect_value(t, row.name, names[i])
		testing.expectf(t, row.state == states[i], "%s: %v", row.name, row.state)
	}
	testing.expect_value(t, data.packages[1].needs, "x, y")
	testing.expect_value(t, data.packages[1].offered, "2.0.0")
	testing.expect_value(t, data.packages[1].installed, "1.0.0")
	testing.expect_value(t, data.packages[2].title, "Cee")
	testing.expect_value(t, data.packages[2].description, "does c")
	testing.expect_value(t, data.packages[2].workflows, "one, two")
	testing.expect_value(t, data.packages[2].tags, "t")
	testing.expect(t, !data.more_packages)

	// A listing of the wrong shape keeps the rows and says so.
	f.listings[.Offered] = `{"packages":[{"name":1}]}`
	f.stamps[.Offered] += 1
	data = settle(r)
	testing.expect_value(t, data.notes[.Offered].problem, "The package list cannot be read.")
	testing.expect_value(t, len(data.packages), len(names))

	// 2049 hits are all that was asked for: z may have more, so it is left out.
	if !short_listing_reported(t) {return}
	cut_listing, cut_ok := listed(t, true, 2, 2049, {"p2045", "y", "z"})
	full_listing, full_ok := listed(t, true, 2, 2048, {"p2044", "p2045", "y"})
	complete_listing, complete_ok := listed(t, false, 1, 2048, {"p2045", "y", "z"})
	if !cut_ok || !full_ok || !complete_ok {return}
	f.listings[.Installed] = EMPTY
	f.listings[.Offered] = cut_listing
	f.stamps[.Installed] += 1
	f.stamps[.Offered] += 1
	data = settle(r)
	testing.expect_value(t, len(data.packages), 2047)
	testing.expect_value(t, key_named(data, "z"), u64(0))
	testing.expect(t, offer_named(data, "y") != 0)
	testing.expect(t, data.more_packages)
	text: [96]u8
	testing.expect_value(t, count_text(text[:], data, .Packages), "Showing 2047 packages. The list is incomplete.")
	// One hit fewer: the same rows, and nothing is missing any more.
	f.listings[.Offered] = full_listing
	f.stamps[.Offered] += 1
	data = settle(r)
	testing.expect_value(t, len(data.packages), 2047)
	testing.expect(t, !data.more_packages)
	// A complete answer offers z.
	f.listings[.Offered] = complete_listing
	f.stamps[.Offered] += 1
	data = settle(r)
	testing.expect_value(t, len(data.packages), 2048)
	testing.expect(t, offer_named(data, "z") != 0)

	// One name fills the whole search: no row is kept, and the list is not
	// called empty.
	one_buf, one_err := make([]u8, 256 * 1024, context.temp_allocator)
	if !testing.expect(t, one_err == nil) {return}
	one := Answer{buf = one_buf}
	for i in 0 ..< 2049 {put_hit(&one, "z", i)}
	one_name, one_ok := answer_text(&one)
	if !testing.expect(t, one_ok) {return}
	if !testing.expect(t, listing_is(one_name, 2049, {"z", "z", "z"})) {return}
	if !testing.expect_value(t, strings.count(one_name, `"name":"z"`), 2049) {return}
	if !testing.expect(t, strings.contains(one_name, `"directory":"z-2048"`)) {return}
	f.listings[.Offered] = one_name
	f.stamps[.Offered] += 1
	data = settle(r)
	testing.expect_value(t, len(data.packages), 0)
	testing.expect(t, data.more_packages)
	testing.expect_value(t, count_text(text[:], data, .Packages), "Showing 0 packages. The list is incomplete.")
	testing.expect_value(t, no_packages_text(data), "The list is incomplete: a registry offers more than one search returns.")

	// An empty answer is an empty registry.
	f.listings[.Offered] = EMPTY
	f.stamps[.Offered] += 1
	data = settle(r)
	testing.expect_value(t, len(data.packages), 0)
	testing.expect(t, !data.more_packages)
	testing.expect_value(t, no_packages_text(data), "No packages. Add a registry with: noko package registry add")
}

@(test)
graph_of_selected :: proc(t: ^testing.T) {
	f := Fake{source = WAVE}
	defer fake_done(&f)
	append(&f.ids, Found{"wave", 1})
	r := opened(t, &f)
	defer reader_close(r)
	data := settle(r)
	key := key_named(data, "wave")
	testing.expect_value(t, act(r, VERB_SHOW, key), u8(Act_Code.Done))
	testing.expect_value(t, act(r, VERB_SHOW, 999), u8(Act_Code.Gone))
	data = settle(r)
	g := data.graph
	testing.expect_value(t, g.key, key)
	testing.expect_value(t, g.problem, "")
	testing.expect_value(t, len(g.steps), 3)
	names := [?]string{"start", "each", "end"}
	parts := [?]Step_Part{.Plain, .Worker, .Join}
	kinds := [?]Step_Kind{.Text, .Pass, .Pass}
	for s, i in g.steps {
		testing.expect_value(t, s.name, names[i])
		testing.expect_value(t, s.part, parts[i])
		testing.expect_value(t, s.kind, kinds[i])
		testing.expect_value(t, s.place.layer, u16(i))
	}
	testing.expect_value(t, len(g.edges), 2)
	testing.expect(t, g.edges[0] == {from = 0, to = 1} && g.edges[1] == {from = 1, to = 2})
	testing.expect_value(t, f.definitions, 1)
	read(r)
	testing.expect_value(t, f.definitions, 1)
	// The same version again is not read again; a new one is.
	f.stamps[.Workflows] += 1
	settle(r)
	testing.expect_value(t, f.definitions, 1)
	f.ids[0].sequence = 2
	f.stamps[.Workflows] += 1
	data = settle(r)
	testing.expect_value(t, f.definitions, 2)
	testing.expect_value(t, data.graph.row_sequence, i64(2))
	// A workflow that leaves the list takes its graph along.
	clear(&f.ids)
	f.stamps[.Workflows] += 1
	data = settle(r)
	testing.expect_value(t, data.graph.key, u64(0))
}

@(test)
graph_refused :: proc(t: ^testing.T) {
	f := Fake{definition_problem = "nope"}
	defer fake_done(&f)
	append(&f.ids, Found{"w", 1})
	r := opened(t, &f)
	defer reader_close(r)
	data := settle(r)
	key := key_named(data, "w")
	act(r, VERB_SHOW, key)
	data = settle(r)
	testing.expect_value(t, data.graph.key, key)
	testing.expect_value(t, data.graph.problem, "nope")
	testing.expect_value(t, len(data.graph.steps), 0)
	read(r)
	f.stamps[.Workflows] += 1
	settle(r)
	testing.expect_value(t, f.definitions, 1)
	settle(r, full = true)
	testing.expect_value(t, f.definitions, 2)
	f.ids[0].sequence = 2
	f.stamps[.Workflows] += 1
	settle(r)
	testing.expect_value(t, f.definitions, 3)

	// A definition that does not compile has its own text.
	f.definition_problem = ""
	f.source = "{}"
	f.ids[0].sequence = 3
	f.stamps[.Workflows] += 1
	data = settle(r)
	testing.expect_value(t, data.graph.problem, "The steps of this workflow cannot be read.")
	testing.expect_value(t, len(data.graph.steps), 0)
}

@(private = "file")
REPORT_ONE :: `{"command":"install","dryRun":false,"packages":[{"name":"app","version":"1.0.0","digest":"d"}]}`
@(private = "file")
REPORT_TWO :: `{"command":"install","dryRun":false,"packages":[{"name":"lib","version":"2.0.0","digest":"d"},{"name":"app","version":"1.0.0","digest":"d"}]}`
@(private = "file")
REPORT_THREE :: `{"command":"install","dryRun":false,"packages":[{"name":"lib","version":"2.0.0","digest":"d"},{"name":"mid","version":"2.0.0","digest":"d"},{"name":"app","version":"1.0.0","digest":"d"}]}`

@(test)
install_outcomes :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Offered = OFFER_APP}}
	defer fake_done(&f)
	r := opened(t, &f)
	defer reader_close(r)
	data := settle(r)
	key := key_named(data, "app")
	offer := offer_named(data, "app")
	testing.expect_value(t, offer >> 32, key)
	Case :: struct {
		report, warning, refusal: string,
		code:                     Act_Code,
		text:                     string,
	}
	cases := [?]Case {
		{REPORT_ONE, "", "", .Done, "Installed app 1.0.0."},
		{REPORT_TWO, "", "", .Done, "Installed app 1.0.0 and 1 package it needs."},
		{REPORT_THREE, "", "", .Done, "Installed app 1.0.0 and 2 packages it needs."},
		{REPORT_TWO, "store committed; database not synced: x", "", .Done, "Installed app 1.0.0 and 1 package it needs. store committed; database not synced: x"},
		{"", "", "missing dependency: lib", .Failed, "missing dependency: lib"},
	}
	serial := data.result.serial
	for c in cases {
		f.report, f.warning, f.refusal = c.report, c.warning, c.refusal
		listed := f.calls[.Installed]
		testing.expect_value(t, act(r, VERB_INSTALL, offer), u8(c.code))
		data = settle(r)
		testing.expect_value(t, data.result.text, c.text)
		testing.expect_value(t, data.result.code, c.code)
		testing.expect_value(t, data.result.key, key)
		testing.expect(t, data.result.serial > serial)
		serial = data.result.serial
		testing.expect(t, f.calls[.Installed] > listed)
	}
}

@(test)
install_checks_offer :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Offered = OFFER_APP, .Installed = `{"packages":[{"name":"old","version":"1.0.0"}]}`}, report = REPORT_ONE}
	defer fake_done(&f)
	r := opened(t, &f)
	defer reader_close(r)
	variants := [?]string {
		`{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"2.0.0"}]}`,
		`{"packages":[{"name":"app","directory":"other","kind":"workflow","version":"1.0.0"}]}`,
		`{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"1.0.0"},{"name":"app","directory":"b","kind":"workflow","version":"1.0.0"}]}`,
		`{"packages":[]}`,
		`{"packages":[{"name":"app","directory":"app","kind":"plugin","version":"1.0.0"}]}`,
	}
	for variant in variants {
		f.listings[.Offered] = OFFER_APP
		f.stamps[.Offered] += 1
		settle(r, full = true)
		offer: u64
		for row in r.merged.packages {
			if row.name == "app" {offer = row.offer}
		}
		testing.expect(t, offer != 0)
		f.listings[.Offered] = variant
		testing.expect_value(t, act(r, VERB_INSTALL, offer), u8(Act_Code.Changed))
		data := settle(r)
		testing.expect_value(t, data.result.text, "The registry changed. Look at it again before you install.")
	}
	testing.expect_value(t, f.installs, 0)

	// A row that is not offered, and a key that is none.
	f.listings[.Offered] = OFFER_APP
	f.stamps[.Offered] += 1
	settle(r)
	old: u64
	for row in r.merged.packages {
		if row.name == "old" {old = row.key}
	}
	testing.expect_value(t, act(r, VERB_INSTALL, old << 32 | 1), u8(Act_Code.Gone))
	testing.expect_value(t, act(r, VERB_INSTALL, 9999), u8(Act_Code.Gone))
	testing.expect_value(t, f.installs, 0)

	// An offer of an earlier version is refused even when nothing else changed.
	f.listings[.Offered] = OFFER_APP
	f.stamps[.Offered] += 1
	settle(r) // the rows may be the same as before, and then nothing is published
	first := merged_offer(r, "app")
	f.listings[.Offered] = `{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"2.0.0"}]}`
	f.stamps[.Offered] += 1
	settle(r)
	second := merged_offer(r, "app")
	testing.expect(t, first != 0 && second != 0 && first != second)
	testing.expect_value(t, act(r, VERB_INSTALL, first), u8(Act_Code.Changed))
	testing.expect_value(t, f.installs, 0)
	settle(r)

	// z was unique in a complete answer; a cut one cannot show that any more.
	if !short_listing_reported(t) {return}
	complete_listing, complete_ok := listed(t, false, 1, 2048, {"p2045", "y", "z"})
	cut_listing, cut_ok := listed(t, true, 2, 2049, {"p2045", "y", "z"})
	if !complete_ok || !cut_ok {return}
	f.listings[.Installed] = EMPTY
	f.listings[.Offered] = complete_listing
	f.stamps[.Installed] += 1
	f.stamps[.Offered] += 1
	data := settle(r)
	z := offer_named(data, "z")
	testing.expect(t, z != 0)
	f.listings[.Offered] = cut_listing
	testing.expect_value(t, act(r, VERB_INSTALL, z), u8(Act_Code.Changed))
	testing.expect_value(t, f.installs, 0)
	f.stamps[.Offered] += 1
	data = settle(r)
	testing.expect_value(t, offer_named(data, "z"), u64(0))
	testing.expect(t, data.more_packages)
	// A complete earlier name is still installed.
	testing.expect_value(t, act(r, VERB_INSTALL, offer_named(data, "y")), u8(Act_Code.Done))
	testing.expect_value(t, f.installs, 1)
	// The store is told the version that was on screen.
	testing.expect_value(t, string(f.install_version[:f.install_version_n]), "1.0.0")
}

@(test)
offered_version_only :: proc(t: ^testing.T) {
	testing.expect(t, offer_matches("app", "1.0.0", "app", "1.0.0"))
	testing.expect(t, !offer_matches("app", "1.0.0", "app", "2.0.0"))
	testing.expect(t, !offer_matches("app", "1.0.0", "app", ""))
	testing.expect(t, offer_matches("app", "1.0.0", "lib", "3.0.0")) // a dependency
	testing.expect(t, offer_matches("app", "", "app", "2.0.0")) // none was shown
}

// ---- the screen in a shell ---------------------------------------------------

@(private = "file")
Rig :: struct {
	hub:    ^appmodel.Hub,
	reader: ^Reader,
	sh:     ^appshell.Shell,
}

@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig, f: ^Fake) {
	// No worker runs, so the source is never opened; feed does its work.
	hub, made := appmodel.hub_create({}, []appmodel.Source{SCREEN.source}, context.allocator)
	testing.expect(t, made)
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create([]appshell.Screen{SCREEN}, hub, desk, context.allocator)
	testing.expect(t, ok)
	r.hub, r.sh = hub, sh
	r.reader = opened(t, f)
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	appshell.shell_destroy(r.sh)
	appmodel.hub_destroy(r.hub)
	reader_close(r.reader)
}

@(private = "file")
turn :: proc(r: ^Rig) {
	_ = appshell.shell_turn({phase = .Live}, r.sh)
}

// What the worker and the turns of the main thread do until nothing is left.
@(private = "file")
feed :: proc(t: ^testing.T, r: ^Rig) {
	for _ in 0 ..< 20 {
		snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
		testing.expect(t, ok)
		problem: appmodel.Problem
		status := reader_read(r.reader, false, nil, &draft, &problem)
		if status == .Published || status == .More {
			appmodel.hub_publish(r.hub, 0, snapshot, draft)
		} else {
			appmodel.snapshot_free(snapshot, r.hub.allocator)
		}
		turn(r)
		if status != .More {break}
	}
}

// The worker runs the oldest queued action.
@(private = "file")
work :: proc(t: ^testing.T, r: ^Rig) {
	action, ok := appmodel.hub_begin_action(r.hub)
	testing.expect(t, ok)
	appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	turn(r)
}

@(private = "file")
draw :: proc(t: ^testing.T, r: ^Rig) {
	pixels, err := appshell.shell_capture(r.sh, 1380, 840, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
}

@(private = "file")
press :: proc(r: ^Rig, x, y: f64) {
	appshell.shell_pointer(r.sh, {kind = .Down, x = x, y = y})
	appshell.shell_pointer(r.sh, {kind = .Up, x = x, y = y})
}

@(private = "file")
state_of :: proc(r: ^Rig) -> ^Screen_State {
	return (^Screen_State)(r.sh.states[0])
}

@(private = "file")
drawn :: proc(r: ^Rig, text: string) -> bool {
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if label.text == text {return true}
	}
	return false
}

@(private = "file")
canvas_height :: proc(r: ^Rig) -> f32 {
	v := appshell.View{shell = r.sh, section = 0, area = {200, 0, 1180, 840}, theme = &r.sh.theme}
	return areas_of(state_of(r), &v).canvas.height
}

// Row i of a list covers y 64 + 44 i to 108 + 44 i, x 200 to 520. The tabs
// cover y 16 to 48. The controls cover y 118 to 146: left 537, up 573, down
// 609, right 645, minus 681, plus 773, reset 809 and the map button 877.
@(private = "file")
LIST_X :: 300.0
@(private = "file")
CONTROL_Y :: 132.0

@(test)
one_show_at_a_time :: proc(t: ^testing.T) {
	f := Fake{source = DAILY}
	defer fake_done(&f)
	append(&f.ids, Found{"a", 1}, Found{"b", 1}, Found{"c", 1})
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	press(&r, LIST_X, 86)
	press(&r, LIST_X, 130)
	press(&r, LIST_X, 174)
	testing.expect_value(t, r.hub.queued, 1)
	first, ok := appmodel.hub_begin_action(r.hub)
	testing.expect(t, ok && first.verb == VERB_SHOW)
	appmodel.hub_finish_action(r.hub, first, reader_act(r.reader, first))
	turn(&r)
	testing.expect_value(t, r.hub.queued, 1)
	second, got := appmodel.hub_begin_action(r.hub)
	testing.expect(t, got && second.verb == VERB_SHOW)
	testing.expect_value(t, second.key, r.reader.parts[.Workflows].bundle.workflows[2].key)
	testing.expect(t, first.key != second.key)
	appmodel.hub_finish_action(r.hub, second, reader_act(r.reader, second))
	turn(&r)
	feed(t, &r)
	testing.expect_value(t, r.hub.queued, 0)
}

@(test)
install_by_click :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Offered = OFFER_APP}, report = REPORT_ONE, installs_change_installed = true}
	defer fake_done(&f)
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	press(&r, 1304, 32) // Packages
	draw(t, &r)
	press(&r, LIST_X, 86)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Install"))

	// The reader moves to 2.0.0 and its draft is dropped: the screen still shows
	// 1.0.0, and a click there installs nothing.
	f.listings[.Offered] = `{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"2.0.0"}]}`
	f.stamps[.Offered] += 1
	_ = settle(r.reader)
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 1)
	work(t, &r)
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "The registry changed. Look at it again before you install."))
	testing.expect_value(t, f.installs, 0)
	// The offer moves while the button is held: the release is no click.
	appshell.shell_pointer(r.sh, {kind = .Down, x = 600, y = 144})
	f.listings[.Offered] = `{"packages":[{"name":"app","directory":"moved","kind":"workflow","version":"2.0.0"}]}`
	f.stamps[.Offered] += 1
	feed(t, &r)
	draw(t, &r)
	appshell.shell_pointer(r.sh, {kind = .Up, x = 600, y = 144})
	testing.expect_value(t, r.hub.queued, 0)
	f.listings[.Offered] = OFFER_APP
	f.stamps[.Offered] += 1
	feed(t, &r)
	draw(t, &r)

	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_RETURN})
	testing.expect_value(t, r.hub.queued, 0)
	// Name at baseline 86, versions at 110; the button covers y 128 to 160.
	press(&r, 600, 144)
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 1)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Installing app…"))
	work(t, &r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Installing app…")) // the result is not published yet
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Installed app 1.0.0."))
	testing.expect(t, drawn(&r, "Run it with: noko package run app --scope user"))
	testing.expect(t, !drawn(&r, "Installing app…"))
	testing.expect_value(t, f.installs, 1)
}

// Publishes a workflow "demo" with this graph, as the worker would.
@(private = "file")
publish_graph :: proc(t: ^testing.T, r: ^Rig, steps: int, pairs: [][2]u16) {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	testing.expect(t, ok)
	data, made := appmodel.draft_new(&draft, Data)
	testing.expect(t, made)
	a := draft.allocator
	edges := make([]flowcanvas.Edge, len(pairs), a)
	for p, i in pairs {edges[i] = {from = p.x, to = p.y}}
	places := make([]flowcanvas.Place, steps, a)
	world, laid := flowcanvas.layout(steps, 0, edges, places)
	testing.expect(t, laid)
	list := make([]Step, steps, a)
	for &s, i in list {
		s = {name = fmt.aprintf("s%02d", i, allocator = a), kind = .Agent, place = places[i]}
	}
	rows := make([]Workflow, 1, a)
	rows[0] = {key = 1, id = "demo", sequence = 1}
	data.workflows = rows
	data.notes[.Workflows].ready = true
	data.graph = {key = 1, row_sequence = 1, sequence = 1, active = true, entry = 0, world = world, steps = list, edges = edges}
	appmodel.hub_publish(r.hub, 0, snapshot, draft)
	turn(r)
}

@(test)
canvas_controls :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	publish_graph(t, &r, 7, {{0, 1}, {1, 2}, {1, 3}, {1, 4}, {2, 5}, {3, 5}, {4, 5}, {5, 6}})
	draw(t, &r)
	press(&r, LIST_X, 86)
	testing.expect_value(t, r.hub.queued, 0) // the graph is there already
	draw(t, &r)
	testing.expect(t, drawn(&r, "Version 1, 7 steps"))
	testing.expect(t, drawn(&r, "Run it with: noko run demo"))
	testing.expect_value(t, state_of(&r).view, flowcanvas.Viewport{pan = {0, 0}, zoom = 100})
	testing.expect_value(t, canvas_height(&r), f32(530))
	for want in ([]i64{120, 240, 360, 480, 485}) {
		press(&r, 661, CONTROL_Y)
		testing.expect_value(t, state_of(&r).view.pan.x, want)
	}
	press(&r, 697, CONTROL_Y)
	testing.expect_value(t, state_of(&r).view.zoom, i64(85))
	press(&r, 841, CONTROL_Y)
	testing.expect_value(t, state_of(&r).view, flowcanvas.Viewport{pan = {0, 0}, zoom = 100})
	// The middle of the map, x 1168 to 1364 and y 690 to 804: world (672, 176).
	draw(t, &r)
	press(&r, 1266, 747)
	testing.expect_value(t, state_of(&r).view.pan, [2]i64{243, 0})
	press(&r, 921, CONTROL_Y)
	draw(t, &r)
	testing.expect(t, state_of(&r).hide_map)
	testing.expect(t, drawn(&r, "Show map"))
	testing.expect_value(t, canvas_height(&r), f32(660))
}

@(test)
edge_budget :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	// 5 layers of 9 steps with every edge between neighbouring layers.
	pairs: [324][2]u16
	n := 0
	for layer in 0 ..< 4 {
		for a in 0 ..< 9 {
			for b in 0 ..< 9 {
				pairs[n] = {u16(layer * 9 + a), u16((layer + 1) * 9 + b)}
				n += 1
			}
		}
	}
	publish_graph(t, &r, 45, pairs[:])
	draw(t, &r)
	press(&r, LIST_X, 86)
	draw(t, &r)
	for _ in 0 ..< 3 {press(&r, 697, CONTROL_Y)}
	testing.expect_value(t, state_of(&r).view.zoom, i64(65))
	draw(t, &r)
	testing.expect(t, r.sh.frame.quads <= appshell.MAX_QUADS)
	testing.expect_value(t, r.sh.frame.dropped, 0)
	noted := false
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if strings.has_suffix(label.text, "not drawn.") && !strings.has_prefix(label.text, "0 ") {noted = true}
	}
	testing.expect(t, noted)
	// Rows 0 to 7 are in view; row 8 starts below the canvas.
	for i in 0 ..< 45 {
		name: [8]u8
		text := fmt.bprintf(name[:], "s%02d", i)
		testing.expectf(t, drawn(&r, text) == (i % 9 < 8), "%s drawn: %v", text, drawn(&r, text))
	}
}

// ---- failed allocations ------------------------------------------------------

@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    ^int, // allocations that still succeed, shared
	failed:  ^bool,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
	x := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if x.left^ <= 0 {
			x.failed^ = true
			return nil, .Out_Of_Memory
		}
		x.left^ -= 1
	}
	return x.backing.procedure(x.backing.data, mode, size, alignment, old, old_size, location)
}

// Fails the allocations of open, read and act from the first, second and each
// later one on. Bundles use their own virtual arenas, which cannot be failed.
@(test)
allocation_failures :: proc(t: ^testing.T) {
	passed := false
	for limit in 0 ..< 600 {
		left, failed := limit, false
		reader_memory := Failing{context.allocator, &left, &failed}
		draft_memory := Failing{context.temp_allocator, &left, &failed}
		f := Fake{source = WAVE, listings = #partial {.Offered = OFFER_APP}, report = REPORT_ONE}
		append(&f.ids, Found{"wave", 1})
		defer fake_done(&f)
		r, ok := reader_open(store_of(&f), mem.Allocator{failing_proc, &reader_memory})
		if ok {
			read_all := proc(r: ^Reader, memory: ^Failing) {
				for _ in 0 ..< 8 {
					draft := appmodel.Draft{allocator = {failing_proc, memory}}
					problem: appmodel.Problem
					status := reader_read(r, false, nil, &draft, &problem)
					if status != .More && status != .Failed {break}
				}
			}
			read_all(r, &draft_memory)
			if b := r.parts[.Workflows].bundle; b != nil && len(b.workflows) == 1 {
				reader_act(r, {verb = VERB_SHOW, key = b.workflows[0].key})
				read_all(r, &draft_memory)
			}
			if r.merged != nil && len(r.merged.packages) == 1 {
				reader_act(r, {verb = VERB_INSTALL, key = r.merged.packages[0].offer})
				read_all(r, &draft_memory)
			}
			// With memory again a later read succeeds.
			left = 1 << 30
			data := settle(r, full = true)
			if data != nil {testing.expect_value(t, len(data.workflows), 1)}
			testing.expectf(t, r.parts[.Workflows].bundle != nil && r.merged != nil, "limit %d", limit)
			if r.parts[.Workflows].bundle != nil && r.merged != nil {
				testing.expectf(t, r.parts[.Workflows].bundle.workflows[0].key != 0 && r.merged.packages[0].key != 0, "limit %d: a row has no key", limit)
			}
			testing.expect(t, !r.dirty)
			reader_close(r)
		}
		if ok && !failed {
			passed = true
			break
		}
		free_all(context.temp_allocator)
	}
	testing.expect(t, passed)
}
