#+test
#+build darwin
package flows_screen

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import appmodel "../../appmodel"
import appservice "../../appservice"
import appshell "../../appshell"
import approot "../../approot"
import catalog "../../catalog"
import jobs "../../desktopjobs"
import pkgcli "../../pkgcli"
import pkglocal "../../pkgstore/local"
import fp "../../flowplan"
import runhome "../../runhome"
import webhost "../../webhost"
import ww "../../webworkers"
import screenprofiles "../profiles"
import settings "../settings"
import flowcanvas "canvas"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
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
	definition_sequence:       i64, // of the steps returned; 0: the listed one
	off:                       bool, // the workflows are switched off
	activations:               int,
	activation_sequence:       i64, // the version the switch is read for; 0: the listed one
	deny_list, deny_definition: bool, // that copy gets no memory
	report, warning, refusal:  string,
	installs_change_installed: bool,
	install_version:           [32]u8, // of the last install
	install_version_n:         int,
	own_sources:               bool, // offers are sources, not derived from the listing
	sources:                   []pkgcli.Offer, // lifetime: borrowed from the test frame
	offer_reads:               int, // paired readings
	paired:                    []pkgcli.Listed_Offer, // the reading as it is; lifetime: borrowed from the test
	next_paired:               []pkgcli.Listed_Offer, // the roots after that reading
	refuse_after_reading:      ^Failing, // set: its allocator refuses once the rows are given
	installed_offer:           pkgcli.Offer, // of the last install, in the temp allocator
	// Set: every install answers what the production conversion makes of it.
	native:                    ^pkglocal.Outcome, // lifetime: owned by the test, outlives the reader
	reply_allocator:           mem.Allocator, // optional allocator for reply conversion
	listing_allocator:         mem.Allocator, // optional scratch for fake listing conversion
}

@(private = "file")
FAKE_NO_MEMORY :: "fake: no memory"

@(private = "file")
no_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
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
	memory := mem.Allocator{procedure = no_memory} if f.deny_list else a
	out, err := make([]Found, len(f.ids), memory)
	if err != nil {return nil, FAKE_NO_MEMORY}
	copy(out, f.ids[:])
	return out, ""
}

@(private = "file")
fake_definition :: proc(user: rawptr, id: string, a: mem.Allocator) -> (Definition, string) {
	f := (^Fake)(user)
	f.definitions += 1
	if f.definition_problem != "" {return {}, f.definition_problem}
	memory := mem.Allocator{procedure = no_memory} if f.deny_definition else a
	bytes, err := make([]u8, len(f.source), memory)
	if err != nil {return {}, FAKE_NO_MEMORY}
	copy(bytes, f.source)
	sequence := f.definition_sequence
	if sequence == 0 {
		for row in f.ids {
			if row.id == id {sequence = row.sequence}
		}
	}
	return {bytes = bytes, sequence = sequence, active = !f.off}, ""
}

@(private = "file")
fake_activation :: proc(user: rawptr, id: string, a: mem.Allocator) -> (Activation, string) {
	f := (^Fake)(user)
	f.activations += 1
	sequence := f.activation_sequence
	if sequence == 0 {
		for row in f.ids {
			if row.id == id {sequence = row.sequence}
		}
	}
	return {active = !f.off, known = true, sequence = sequence}, ""
}

@(private = "file")
fake_held :: proc(user: rawptr) -> bool {
	return false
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

// A copy of one row that listing_destroy releases. False: no memory, and row
// holds what was copied.
@(private = "file")
fake_row :: proc(row: ^pkgcli.Listed_Offer, from: pkgcli.Listed_Offer, a: mem.Allocator) -> bool {
	texts := [8]string{from.offer.registry, from.offer.root, from.offer.directory, from.offer.kind, from.offer.name, from.offer.version, from.title, from.description}
	to := [8]^string{&row.offer.registry, &row.offer.root, &row.offer.directory, &row.offer.kind, &row.offer.name, &row.offer.version, &row.title, &row.description}
	for text, i in texts {
		kept, err := strings.clone(text, a)
		if err != nil {return false}
		to[i]^ = kept
	}
	lists := [2][]string{from.tags, from.workflow_ids}
	for list, k in lists {
		made, err := make([]string, len(list), a)
		if err != nil {return false}
		if k == 0 {row.tags = made} else {row.workflow_ids = made}
		for text, i in list {
			kept, cerr := strings.clone(text, a)
			if cerr != nil {return false}
			made[i] = kept
		}
	}
	row.choice = from.choice
	row.search_json_bytes = from.search_json_bytes
	return true
}

// The rows of the offered listing text, in the temporary allocator. Without
// own_sources each row is installable from registry r at /registry; with them a
// row takes the one source of its name, version, directory and kind, and is
// Ambiguous without exactly one.
@(private = "file")
fake_listed :: proc(f: ^Fake, scratch := context.temp_allocator) -> ([]pkgcli.Listed_Offer, string) {
	text := f.listings[.Offered]
	if text == "" {text = EMPTY}
	// The type check of a whole listing that the click also makes.
	if _, readable := still_offered(text, "", "", "", {}, context.temp_allocator); !readable {return nil, CANNOT_READ_PACKAGES}
	parsed, err := json.parse(transmute([]u8)text, .JSON, true, context.temp_allocator)
	if err != nil {return nil, CANNOT_READ_PACKAGES}
	list := parsed.(json.Object)["packages"].(json.Array)
	out, made := make([]pkgcli.Listed_Offer, len(list), scratch)
	if made != nil || len(out) != len(list) {return nil, FAKE_NO_MEMORY}
	strings_of :: proc(value: json.Value, scratch: mem.Allocator) -> ([]string, bool) {
		items, _ := value.(json.Array)
		if len(items) == 0 {return nil, true}
		texts, err := make([]string, len(items), scratch)
		if err != nil || len(texts) != len(items) {return nil, false}
		for item, i in items {texts[i] = string(item.(json.String))}
		return texts, true
	}
	for item, i in list {
		row := item.(json.Object)
		name, _ := row["name"].(json.String)
		directory, _ := row["directory"].(json.String)
		kind, _ := row["kind"].(json.String)
		version, _ := row["version"].(json.String)
		title, _ := row["title"].(json.String)
		description, _ := row["description"].(json.String)
		tags, tags_ok := strings_of(row["tags"], scratch)
		if !tags_ok {return nil, FAKE_NO_MEMORY}
		ids, ids_ok := strings_of(row["workflowIds"], scratch)
		if !ids_ok {return nil, FAKE_NO_MEMORY}
		listed := pkgcli.Listed_Offer{
			offer = {"r", "/registry", string(directory), string(kind), string(name), string(version)},
			title = string(title), description = string(description),
			tags = tags, workflow_ids = ids, search_json_bytes = len(text),
			choice = .Installable,
		}
		if f.own_sources {
			matches := 0
			for o in f.sources {
				if o.name != listed.offer.name || o.version != listed.offer.version || o.directory != listed.offer.directory || o.kind != listed.offer.kind {continue}
				listed.offer.registry, listed.offer.root = o.registry, o.root
				matches += 1
			}
			if matches != 1 {
				listed.offer.registry, listed.offer.root, listed.choice = "", "", .Ambiguous
			}
		}
		out[i] = listed
	}
	return out, ""
}

@(private = "file")
fake_offered :: proc(user: rawptr, a: mem.Allocator) -> ([]pkgcli.Listed_Offer, string) {
	f := (^Fake)(user)
	f.calls[.Offered] += 1
	f.offer_reads += 1
	if f.problems[.Offered] != "" {return nil, f.problems[.Offered]}
	source := f.paired
	if source == nil {
		problem: string
		source, problem = fake_listed(f, f.listing_allocator if f.listing_allocator.procedure != nil else context.temp_allocator)
		if problem != "" {return nil, problem}
	}
	out, err := make([]pkgcli.Listed_Offer, len(source), a)
	if err != nil {return nil, FAKE_NO_MEMORY}
	for from, i in source {
		if !fake_row(&out[i], from, a) {
			pkgcli.listing_destroy(out, a)
			return nil, FAKE_NO_MEMORY
		}
	}
	if f.next_paired != nil {f.paired, f.next_paired = f.next_paired, nil}
	if f.refuse_after_reading != nil {f.refuse_after_reading.left^ = 0}
	return out, ""
}

@(private = "file")
fake_install :: proc(user: rawptr, offer: pkgcli.Offer, a: mem.Allocator) -> (string, string, string, bool) {
	f := (^Fake)(user)
	f.installs += 1
	f.install_version_n = copy(f.install_version[:], offer.version)
	texts := [6]string{offer.registry, offer.root, offer.directory, offer.kind, offer.name, offer.version}
	for &text in texts {
		kept, err := strings.clone(text, context.temp_allocator)
		if err != nil {return "", "", FAKE_NO_MEMORY, false}
		text = kept
	}
	f.installed_offer = {texts[0], texts[1], texts[2], texts[3], texts[4], texts[5]}
	if f.native != nil {return install_reply(f.native, f.reply_allocator if f.reply_allocator.procedure != nil else a)}
	if f.refusal != "" {return "", "", f.refusal, false}
	if f.installs_change_installed {
		f.listings[.Installed] = INSTALLED_APP
		f.stamps[.Installed] += 1
	}
	return f.report, f.warning, "", false
}

@(private = "file")
store_of :: proc(f: ^Fake) -> Store {
	return {user = f, stamp = fake_stamp, workflows = fake_workflows, definition = fake_definition, activation = fake_activation, held = fake_held, packages = fake_packages, offered = fake_offered, install = fake_install}
}

@(private = "file")
fake_done :: proc(f: ^Fake) {
	delete(f.ids)
}

// Adds rows to the fake. False, and a failed test, when one did not fit.
@(private = "file")
seed :: proc(t: ^testing.T, f: ^Fake, rows: ..Found, loc := #caller_location) -> bool {
	for row in rows {
		n, err := append(&f.ids, row)
		if !testing.expect(t, err == nil && n == 1, "the fixture row was not added", loc = loc) {return false}
	}
	return true
}

// A reader over the fake, or ok false and nothing kept.
@(private = "file")
open_fake :: proc(f: ^Fake, a := context.allocator) -> (^Reader, bool) {
	return reader_open(store_of(f), a)
}

@(private = "file")
opened :: proc(t: ^testing.T, f: ^Fake, a := context.allocator, loc := #caller_location) -> (^Reader, bool) {
	r, ok := open_fake(f, a)
	testing.expect(t, ok, "the reader did not open", loc = loc)
	return r, ok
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

// Reads until nothing is left to read: the last published data, or nil when
// nothing was. ok false, and a failed test, when a read failed or More never
// ended.
@(private = "file")
settle :: proc(t: ^testing.T, r: ^Reader, full := false, loc := #caller_location) -> (data: ^Data, ok: bool) {
	status, first := read(r, full)
	data = first
	for _ in 0 ..< 20 {
		if status != .More {break}
		next: ^Data
		status, next = read(r)
		if next != nil {data = next}
	}
	ok = testing.expectf(t, status == .Published || status == .Unchanged, "the reads ended %v", status, loc = loc)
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
	if r.merged == nil {return 0}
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
	if !seed(t, &f, Found{"daily", 1}) {return}
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	status, data := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.More)
	if !testing.expect(t, data != nil) {return}
	testing.expect(t, data.notes[.Workflows].ready && !data.notes[.Installed].ready && !data.notes[.Offered].ready)
	status, data = read(r)
	testing.expect_value(t, status, appmodel.Read_Status.More)
	if !testing.expect(t, data != nil) {return}
	testing.expect(t, data.notes[.Installed].ready && !data.notes[.Offered].ready)
	status, data = read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	if !testing.expect(t, data != nil) {return}
	testing.expect(t, data.notes[.Offered].ready)
	testing.expect_value(t, f.calls, [Part]int{.Workflows = 1, .Installed = 1, .Offered = 1})
}

@(test)
unchanged_costs_nothing :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Installed = INSTALLED_APP, .Offered = OFFER_APP}}
	defer fake_done(&f)
	if !seed(t, &f, Found{"daily", 1}) {return}
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	if _, ok := settle(t, r); !ok {return}
	for _ in 0 ..< 10 {
		status, _ := read(r)
		testing.expect_value(t, status, appmodel.Read_Status.Unchanged)
	}
	testing.expect_value(t, f.calls, [Part]int{.Workflows = 1, .Installed = 1, .Offered = 1})

	// An idle read finds the selection without a search, first and last alike.
	for count in ([2]int{100, 4096}) {
		if !idle_selection(t, count) {return}
	}
}

// Reads with nothing new: at most one workflow row is looked at, and the store
// is asked for nothing.
@(private = "file")
idle_is_bounded :: proc(t: ^testing.T, f: ^Fake, r: ^Reader, loc := #caller_location) -> bool {
	calls, definitions, activations := f.calls, f.definitions, f.activations
	for _ in 0 ..< 3 {
		r.visits = 0
		status, _ := read(r)
		testing.expect_value(t, status, appmodel.Read_Status.Unchanged, loc = loc)
		if !testing.expectf(t, r.visits == 1, "an idle read looked at %d rows", r.visits, loc = loc) {return false}
	}
	testing.expect_value(t, f.calls, calls, loc = loc)
	testing.expect_value(t, f.definitions, definitions, loc = loc)
	testing.expect_value(t, f.activations, activations, loc = loc)
	return true
}

// Selects the row named id and reads its graph. 0: it failed.
@(private = "file")
select_named :: proc(t: ^testing.T, r: ^Reader, data: ^Data, id: string, loc := #caller_location) -> u64 {
	key := key_named(data, id)
	if !testing.expect(t, key != 0, loc = loc) {return 0}
	testing.expect_value(t, act(r, VERB_SHOW, key), u8(Act_Code.Done), loc = loc)
	shown, ok := settle(t, r, loc = loc)
	if !ok || !testing.expect(t, shown != nil && shown.graph.key == key, loc = loc) {return 0}
	return key
}

@(private = "file")
idle_selection :: proc(t: ^testing.T, count: int) -> bool {
	f := Fake{source = DAILY}
	defer fake_done(&f)
	// Named w0000 up, so that the order of the rows is the order here.
	for i in 0 ..< count {
		if !seed(t, &f, Found{fmt.tprintf("w%04d", i), 1}) {return false}
	}
	r, ready := opened(t, &f)
	if !ready {return false}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.workflows) == count) {return false}
	last := fmt.tprintf("w%04d", count - 1)
	for id in ([2]string{"w0000", last}) {
		data, ok = settle(t, r, full = true)
		if !ok {return false}
		// A full read that found nothing new publishes nothing.
		key: u64
		for row in r.parts[.Workflows].bundle.workflows {
			if row.id == id {key = row.key}
		}
		if !testing.expect(t, key != 0 && act(r, VERB_SHOW, key) == u8(Act_Code.Done)) {return false}
		if _, shown := settle(t, r); !shown {return false}
		if !testing.expect(t, r.graph != nil && r.graph.graph.key == key) {return false}
		if !idle_is_bounded(t, &f, r) {return false}
	}
	// Moved: without the first row the selected last one is one place up. (One
	// more row would pass the limit of 4096.)
	ordered_remove(&f.ids, 0)
	f.stamps[.Workflows] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.workflows) == count - 1) {return false}
	key := key_named(data, last)
	testing.expect_value(t, data.wanted, key)
	testing.expect_value(t, data.graph.key, key)
	if !idle_is_bounded(t, &f, r) {return false}
	// Removed: nothing is wanted. Back: a click finds the row again.
	ordered_remove(&f.ids, len(f.ids) - 1)
	f.stamps[.Workflows] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.workflows) == count - 2) {return false}
	testing.expect_value(t, data.wanted, u64(0))
	testing.expect_value(t, data.graph.key, u64(0))
	if !seed(t, &f, Found{last, 1}) {return false}
	f.stamps[.Workflows] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return false}
	if !testing.expect_value(t, select_named(t, r, data, last), key) {return false}
	return idle_is_bounded(t, &f, r)
}

@(test)
stamp_reads_one_part :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Installed = INSTALLED_APP, .Offered = OFFER_APP}}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	if _, ok := settle(t, r); !ok {return}
	f.stamps[.Installed] += 1
	status, _ := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.calls, [Part]int{.Workflows = 1, .Installed = 2, .Offered = 1})
}

@(test)
failure_keeps_rows :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Installed = INSTALLED_APP}}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	if _, ok := settle(t, r); !ok {return} // one installed row
	f.problems[.Installed] = "boom"
	f.stamps[.Installed] += 1
	status, data := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	if !testing.expect(t, data != nil) {return}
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
	if !testing.expect(t, data != nil) {return}
	testing.expect_value(t, data.notes[.Installed].problem, "")
	testing.expect_value(t, f.calls[.Installed], 4)
}

@(test)
keys_survive :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !seed(t, &f, Found{"b", 1}, Found{"d", 1}) {return}
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	b, d := key_named(data, "b"), key_named(data, "d")
	testing.expect(t, b != 0 && d != 0 && b != d)

	clear(&f.ids)
	if !seed(t, &f, Found{"a", 1}, Found{"b", 1}, Found{"c", 1}, Found{"d", 1}) {return}
	f.stamps[.Workflows] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	a, c := key_named(data, "a"), key_named(data, "c")
	testing.expect_value(t, key_named(data, "b"), b)
	testing.expect_value(t, key_named(data, "d"), d)
	testing.expect(t, a != 0 && c != 0 && a != c && a != b && a != d && c != b && c != d)

	clear(&f.ids)
	if !seed(t, &f, Found{"d", 1}) {return}
	f.stamps[.Workflows] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.workflows) == 1) {return}
	testing.expect_value(t, key_named(data, "d"), d)

	if !seed(t, &f, Found{"b", 1}) {return}
	f.stamps[.Workflows] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.workflows) == 2) {return}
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
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	names := [?]string{"a", "b", "c", "d", "e", "f", "g"}
	states := [?]Package_State{.Installed, .Other_Version, .Offered, .Ambiguous, .Installed, .Installed, .Unsupported}
	if !testing.expect_value(t, len(data.packages), len(names)) {return}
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
	// a, b, e and f are installed; a, b, c, d, f and g are offered.
	testing.expect_value(t, data.installed, 4)
	testing.expect_value(t, data.offered, 6)

	// A listing of the wrong shape keeps the rows and says so.
	f.listings[.Offered] = `{"packages":[{"name":1}]}`
	f.stamps[.Offered] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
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
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, len(data.packages), 2047)
	testing.expect_value(t, key_named(data, "z"), u64(0))
	testing.expect(t, offer_named(data, "y") != 0)
	testing.expect(t, data.more_packages)
	text: [96]u8
	testing.expect_value(t, count_text(text[:], data, .Packages), "Showing 2047 packages. The list is incomplete.")
	// One hit fewer: the same rows, and nothing is missing any more.
	f.listings[.Offered] = full_listing
	f.stamps[.Offered] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, len(data.packages), 2047)
	testing.expect(t, !data.more_packages)
	// A complete answer offers z.
	f.listings[.Offered] = complete_listing
	f.stamps[.Offered] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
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
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, len(data.packages), 0)
	testing.expect(t, data.more_packages)
	testing.expect_value(t, count_text(text[:], data, .Packages), "Showing 0 packages. The list is incomplete.")
	testing.expect_value(t, no_packages_text(data), "The list is incomplete: a registry offers more than one search returns.")

	// An empty answer is an empty registry.
	f.listings[.Offered] = EMPTY
	f.stamps[.Offered] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, len(data.packages), 0)
	testing.expect(t, !data.more_packages)
	testing.expect_value(t, no_packages_text(data), "No packages. Check your local user registries, then press Cmd-R to refresh.")
	if !update_guidance_follows_source(t) {return}
	if !only_workflow_packages_install(t) {return}
	if !equal_keys_take_no_source(t) {return}
	_ = indexless_is_browse_only(t)
}

// The pane of the one package "app" that rows list: what it says, that it shows
// no source, and that nothing can be installed from it.
@(private = "file")
pane_without_source :: proc(t: ^testing.T, rows: []pkgcli.Listed_Offer, state: Package_State, label, sentence, description: string) -> bool {
	f := Fake{paired = rows, listings = #partial {.Installed = EMPTY}}
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return false}
	defer rig_close(&r)
	if !feed(t, &r) || !draw(t, &r) {return false}
	press(&r, 1304, 32) // Packages
	if !draw(t, &r) {return false}
	press(&r, LIST_X, 86)
	if !draw(t, &r) {return false}
	data, has := appmodel.model_data(&r.sh.model, ID, Data)
	if !testing.expect(t, has && len(data.packages) == 1) {return false}
	row := data.packages[0]
	testing.expect_value(t, row.state, state)
	testing.expect_value(t, row.offer, u64(0))
	testing.expect_value(t, row.registry, "")
	testing.expect_value(t, row.root, "")
	testing.expect(t, drawn(&r, label), label)
	testing.expect(t, drawn(&r, sentence), sentence)
	testing.expect(t, drawn(&r, description), description)
	testing.expect_value(t, labels_with(&r, "Registry:"), 0)
	testing.expect_value(t, install_targets(&r), 0)
	testing.expect_value(t, r.hub.queued, 0)
	return testing.expect_value(t, f.installs, 0)
}

// A row of a registry without an index has the keys of an indexed row of
// another registry. In either order neither source is shown under the
// description of the other, and nothing is installed. A lone browse-only row
// says why it cannot be installed.
@(private = "file")
equal_keys_take_no_source :: proc(t: ^testing.T) -> bool {
	indexed := pkgcli.Listed_Offer{offer = {"r1", "/a", "app", "workflow", "app", "1.0.0"}, description = "indexed", choice = .Installable, search_json_bytes = 200}
	browsed := pkgcli.Listed_Offer{offer = {"", "", "app", "workflow", "app", "1.0.0"}, description = "browsed", choice = .Browse_Only, search_json_bytes = 200}
	for order in ([2][2]pkgcli.Listed_Offer{{indexed, browsed}, {browsed, indexed}}) {
		rows := order
		if !pane_without_source(t, rows[:], .Ambiguous, "Ambiguous", "More than one entry has this name.", rows[0].description) {return false}
	}
	alone := [1]pkgcli.Listed_Offer{browsed}
	return pane_without_source(t, alone[:], .Unindexed, "Browse only", NO_INDEX, "browsed")
}

// The one package of a settled reading of r.
@(private = "file")
only_package :: proc(t: ^testing.T, r: ^Reader, loc := #caller_location) -> (row: Package, ok: bool) {
	data, settled := settle(t, r, full = true, loc = loc)
	if !settled || !testing.expect(t, data != nil && len(data.packages) == 1, loc = loc) {return}
	return data.packages[0], true
}

// The production reading of a private home: a registry root without an index is
// listed with its metadata and offers nothing; with an index the same package
// is offered from that root.
@(private = "file")
indexless_is_browse_only :: proc(t: ^testing.T) -> bool {
	home, made := private_home(t)
	if !made {return false}
	for folder in ([]string{".noko", ".noko/workflow-packages", "c", "c/packages"}) {
		at, err := strings.clone_to_cstring(fmt.tprintf("%s/%s", home, folder), context.temp_allocator)
		if !testing.expect(t, err == nil && posix.mkdir(at, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return false}
	}
	made_package := pkgcli.run({"init", fmt.tprintf("%s/c/packages/app", home)}, home, "")
	defer pkgcli.outcome_destroy(&made_package)
	if !testing.expect_value(t, made_package.code, 0) {return false}
	config := fmt.tprintf(`{{"registries":[{{"id":"r","url":"https://github.com/o/r","localPath":"%s/c"}}]}}`, home)
	if !put_file(t, fmt.tprintf("%s/.noko/workflow-packages/registries.json", home), config) {return false}

	n: Native
	if !testing.expect(t, native_open(&n, home, context.allocator)) {return false}
	defer native_close(&n)
	f: Fake
	defer fake_done(&f)
	rig: Rig
	if !rig_open(t, &rig, &f) {return false}
	defer rig_close(&rig)
	r, opened_reader := reader_open(native_store(&n), context.allocator)
	if !testing.expect(t, opened_reader) {return false}
	reader_close(rig.reader)
	rig.reader = r
	row, read_ok := only_package(t, r)
	if !read_ok {return false}
	testing.expect_value(t, row.name, "app")
	testing.expect_value(t, row.offered, "0.1.0")
	testing.expect_value(t, row.directory, "packages/app")
	testing.expect_value(t, row.kind, "workflow")
	testing.expect_value(t, row.state, Package_State.Unindexed)
	testing.expect_value(t, row.offer, u64(0))
	testing.expect_value(t, row.registry, "")
	testing.expect_value(t, row.root, "")
	testing.expect_value(t, act(r, VERB_INSTALL, row.key << 32 | 1), u8(Act_Code.Gone))

	index := `{"packages":[{"name":"app","directory":"packages/app","version":"0.1.0"}]}`
	if !put_file(t, fmt.tprintf("%s/c/registry-index.json", home), index) {return false}
	row, read_ok = only_package(t, r)
	if !read_ok {return false}
	testing.expect_value(t, row.state, Package_State.Offered)
	testing.expect(t, row.offer != 0)
	testing.expect_value(t, row.registry, "r")
	if !testing.expect_value(t, row.root, fmt.tprintf("%s/c", n.real)) {return false}
	return native_search_sizes(t, &rig, &n)
}

// Compare the paired measurement directly to independently encoded stdout.
@(private = "file")
verified_search_size :: proc(t: ^testing.T, n: ^Native, limit: string, nmax: u64, want_rows: int, exact := "") -> (int, bool) {
	result := pkgcli.run({"search", "--scope", "user", "--output", "json", "--limit", limit}, n.real, n.real)
	defer pkgcli.outcome_destroy(&result)
	if !testing.expectf(t, result.code == 0 && strings.has_suffix(result.out, "\n"), "search: %d %s", result.code, result.err) {return 0, false}
	if exact != "" {testing.expect_value(t, result.out, exact)}
	rows, found := pkgcli.find_listing({user_scope = true}, n.real, n.real, limit = nmax)
	defer pkgcli.listing_destroy(rows)
	if !testing.expect(t, found == .Found && len(rows) == want_rows) {return 0, false}
	for row in rows {
		if !testing.expect_value(t, row.search_json_bytes, len(result.out)) {return 0, false}
	}
	return len(result.out), true
}

@(private = "file")
native_search_sizes :: proc(t: ^testing.T, rig: ^Rig, n: ^Native) -> bool {
	index := fmt.tprintf("%s/c/registry-index.json", n.real)
	SMALL :: `{"packages":[{"name":"app","directory":"packages/app","version":"0.1.0","description":"clé/\\\"\b\t\n\f\r\u0001","integrity":{"z":[false,null,2,1.25,{"\u0002":"é"}],"a":true}}]}`
	EXACT :: `{"packages":[{"addons":[],"backends":[],"dependencies":[],"description":"clé/\\\"\b\t\n\f\r\u0001","directory":"packages/app","integrity":{"a":true,"z":[false,null,2,1.25,{"\u0002":"é"}]},"kind":"workflow","name":"app","plugins":[],"requiredEnvironment":[],"tags":[],"version":"0.1.0","workflowIds":[]}]}` + "\n"
	if !put_file(t, index, SMALL) {return false}
	if _, ok := verified_search_size(t, n, "1", 1, 1, EXACT); !ok {return false}
	tail := strings.builder_make(context.temp_allocator)
	strings.write_string(&tail, SMALL[:len(SMALL)-2])
	for i in 1 ..< MAX_ROWS_PER_LISTING {
		fmt.sbprintf(&tail, `,{{"name":"p%04d","directory":"p%04d","description":"escaped \n é"}}`, i, i)
	}
	strings.write_string(&tail, "]}")
	if !put_file(t, index, strings.to_string(tail)) {return false}
	if _, ok := verified_search_size(t, n, "1", 1, 1, EXACT); !ok {return false}
	if _, ok := verified_search_size(t, n, "2049", MAX_ROWS_PER_LISTING, MAX_ROWS_PER_LISTING); !ok {return false}
	data, listed := settle(t, rig.reader, full = true)
	if !listed || !testing.expect(t, data != nil && len(data.packages) == MAX_PACKAGES && data.more_packages) {return false}
	testing.expect_value(t, key_named(data, "p2048"), u64(0))

	PREFIX :: `{"packages":[{"name":"app","directory":"packages/app","version":"0.1.0","description":"`
	SUFFIX :: `"}]}`
	if !put_file(t, index, PREFIX + SUFFIX) {return false}
	base, ok := verified_search_size(t, n, "2049", MAX_ROWS_PER_LISTING, 1)
	if !ok {return false}
	// The native Offered stamp watches configuration, so an index-only write
	// needs an explicit refresh.
	rig.reader.parts[.Offered].stale = true
	if !feed(t, rig) || !draw(t, rig) {return false}
	press(rig, 1304, 32) // Packages
	if !draw(t, rig) {return false}
	press(rig, LIST_X, 86) // app
	if !draw(t, rig) {return false}
	previous: u64
	for size in ([3]int{MAX_JSON - 1, MAX_JSON, MAX_JSON + 1}) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return false}
		defer virtual.arena_destroy(&arena)
		a := virtual.arena_allocator(&arena)
		padding, pad_err := strings.repeat("x", size - base, a)
		if !testing.expect(t, pad_err == nil && len(padding) == size - base) {return false}
		input, input_err := strings.concatenate({PREFIX, padding, SUFFIX}, a)
		if !testing.expect(t, input_err == nil && len(input) <= MAX_JSON) {return false}
		if !put_file(t, index, input) {return false}
		bytes, measured := verified_search_size(t, n, "2049", MAX_ROWS_PER_LISTING, 1)
		if !measured || !testing.expect_value(t, bytes, size) {return false}
		// The native Offered stamp watches registry configuration. Refresh the
		// part explicitly after changing only the index, as a user refresh does.
		rig.reader.parts[.Offered].stale = true
		if !feed(t, rig) || !draw(t, rig) {return false}
		merged := rig.reader.merged
		if !testing.expect(t, merged != nil && len(merged.packages) == 1) {return false}
		row := &merged.packages[0]
		if !testing.expect(t, row.name == "app" && row.state == .Offered) {return false}
		fits := size <= MAX_JSON
		testing.expectf(t, (row.offer != 0) == fits, "offer availability disagrees with response size %d", size)
		testing.expect_value(t, install_targets(rig), 1 if fits else 0)
		if fits {
			previous = row.offer
			continue
		}
		before, after := strings.builder_make(a), strings.builder_make(a)
		tree_text(t, n.real, &before)
		testing.expect(t, previous != 0)
		testing.expect_value(t, act(rig.reader, VERB_INSTALL, previous), u8(Act_Code.Changed))
		testing.expect_value(t, rig.hub.queued, 0)
		tree_text(t, n.real, &after)
		testing.expect(t, strings.to_string(before) == strings.to_string(after), "the refused install changed the home")
	}
	return true
}

// An installed package whose offer is another version: the pane says that an
// update follows the installed source, promises no version and offers no
// button. The versions and the source line stay.
@(private = "file")
update_guidance_follows_source :: proc(t: ^testing.T) -> bool {
	f := Fake{listings = #partial {
		.Installed = INSTALLED_APP,
		.Offered = `{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"2.0.0"}]}`,
	}}
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return false}
	defer rig_close(&r)
	if !feed(t, &r) || !draw(t, &r) {return false}
	press(&r, 1304, 32) // Packages
	if !draw(t, &r) {return false}
	press(&r, LIST_X, 86)
	if !draw(t, &r) {return false}
	testing.expect(t, drawn(&r, "An update follows the installed source, which may differ: noko package update app --scope user"))
	testing.expect(t, !drawn(&r, "Update it with: noko package update app --scope user"))
	testing.expect(t, drawn(&r, "Offered 2.0.0, installed 1.0.0"))
	testing.expect(t, drawn(&r, "Registry: r, /registry"))
	return testing.expect_value(t, install_targets(&r), 0)
}

// A combined package may list workflows, and still cannot be installed here.
@(private = "file")
only_workflow_packages_install :: proc(t: ^testing.T) -> bool {
	f := Fake{listings = #partial {
		.Installed = EMPTY,
		.Offered = `{"packages":[{"name":"both","directory":"both","kind":"combined","version":"1.0.0","workflowIds":["daily"]},{"name":"plug","directory":"plug","kind":"plugin","version":"1.0.0"},{"name":"work","directory":"work","kind":"workflow","version":"1.0.0"}]}`,
	}}
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return false}
	defer rig_close(&r)
	if !feed(t, &r) || !draw(t, &r) {return false}
	press(&r, 1304, 32) // Packages
	if !draw(t, &r) {return false}
	GUIDE :: "This screen installs only workflow packages."
	// The rows are 44 high from 64.
	for y, i in ([3]f64{86, 130, 174}) {
		press(&r, LIST_X, y)
		if !draw(t, &r) {return false}
		testing.expect_value(t, install_targets(&r), 1 if i == 2 else 0)
		testing.expect_value(t, times_drawn(&r, GUIDE), 0 if i == 2 else 1)
		testing.expect_value(t, labels_with(&r, "holds no workflow"), 0)
		testing.expect_value(t, times_drawn(&r, "Workflows: daily"), 1 if i == 0 else 0)
	}
	return true
}

@(test)
graph_of_selected :: proc(t: ^testing.T) {
	f := Fake{source = WAVE}
	defer fake_done(&f)
	if !seed(t, &f, Found{"wave", 1}) {return}
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	key := key_named(data, "wave")
	testing.expect_value(t, act(r, VERB_SHOW, key), u8(Act_Code.Done))
	testing.expect_value(t, act(r, VERB_SHOW, 999), u8(Act_Code.Gone))
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	g := data.graph
	testing.expect_value(t, g.key, key)
	testing.expect_value(t, g.problem, "")
	if !testing.expect_value(t, len(g.steps), 3) {return}
	names := [?]string{"start", "each", "end"}
	parts := [?]Step_Part{.Plain, .Worker, .Join}
	kinds := [?]Step_Kind{.Text, .Pass, .Pass}
	for s, i in g.steps {
		testing.expect_value(t, s.name, names[i])
		testing.expect_value(t, s.part, parts[i])
		testing.expect_value(t, s.kind, kinds[i])
		testing.expect_value(t, s.place.layer, u16(i))
	}
	if !testing.expect_value(t, len(g.edges), 2) {return}
	testing.expect(t, g.edges[0] == {from = 0, to = 1} && g.edges[1] == {from = 1, to = 2})
	testing.expect_value(t, f.definitions, 1)
	read(r)
	testing.expect_value(t, f.definitions, 1)
	// The same version again is not read again; a new one is.
	f.stamps[.Workflows] += 1
	if _, settled := settle(t, r); !settled {return}
	testing.expect_value(t, f.definitions, 1)
	f.ids[0].sequence = 2
	f.stamps[.Workflows] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, f.definitions, 2)
	testing.expect_value(t, data.graph.row_sequence, i64(2))

	// The new list is published before its graph, which is still of version 2.
	f.ids[0].sequence = 3
	f.stamps[.Workflows] += 1
	f.definition_sequence = 2 // and the steps read next are the old ones
	status, next := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.More)
	if !testing.expect(t, next != nil) {return}
	if !testing.expect_value(t, len(next.workflows), 1) {return}
	testing.expect_value(t, next.workflows[0].sequence, i64(3))
	testing.expect_value(t, next.graph.row_sequence, i64(2))
	_, next = read(r)
	if !testing.expect(t, next != nil) {return}
	testing.expect_value(t, next.graph.row_sequence, i64(3))
	testing.expect_value(t, next.graph.problem, CHANGED_UNDER)
	testing.expect_value(t, len(next.graph.steps), 0)
	testing.expect_value(t, f.definitions, 3)
	// Read again after the wait, not before.
	f.definition_sequence = 0
	f.source = DAILY
	for _ in 0 ..< 4 {
		status, _ = read(r)
		testing.expect_value(t, status, appmodel.Read_Status.Unchanged)
	}
	testing.expect_value(t, f.definitions, 3)
	_, next = read(r)
	if !testing.expect(t, next != nil) {return}
	testing.expect_value(t, f.definitions, 4)
	testing.expect_value(t, next.graph.problem, "")
	if !testing.expect_value(t, len(next.graph.steps), 1) {return}
	testing.expect_value(t, next.graph.steps[0].name, "a")
	// A workflow that leaves the list takes its graph along.
	clear(&f.ids)
	f.stamps[.Workflows] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, data.graph.key, u64(0))
}

@(test)
graph_refused :: proc(t: ^testing.T) {
	f := Fake{definition_problem = "nope"}
	defer fake_done(&f)
	if !seed(t, &f, Found{"w", 1}) {return}
	left, failed := max(int), false
	memory := Failing{context.allocator, &left, &failed}
	r, ready := opened(t, &f, mem.Allocator{failing_proc, &memory})
	if !ready {return}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	key := key_named(data, "w")
	act(r, VERB_SHOW, key)
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, data.graph.key, key)
	testing.expect_value(t, data.graph.problem, "nope")
	testing.expect_value(t, len(data.graph.steps), 0)
	read(r)
	f.stamps[.Workflows] += 1
	if _, settled := settle(t, r); !settled {return}
	testing.expect_value(t, f.definitions, 1)
	if _, settled := settle(t, r, full = true); !settled {return}
	testing.expect_value(t, f.definitions, 2)
	f.ids[0].sequence = 2
	f.stamps[.Workflows] += 1
	if _, settled := settle(t, r); !settled {return}
	testing.expect_value(t, f.definitions, 3)

	// A definition that does not compile has its own text.
	f.definition_problem = ""
	f.source = "{}"
	f.ids[0].sequence = 3
	f.stamps[.Workflows] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, data.graph.problem, "The steps of this workflow cannot be read.")
	testing.expect_value(t, len(data.graph.steps), 0)

	// The source is right again at the same version, and the graph of the retry
	// click gets no memory: the request is kept and said so.
	f.source = DAILY
	act(r, VERB_SHOW, key)
	calls := f.definitions
	left = 0
	_, data = read(r)
	left = max(int)
	if !testing.expect(t, data != nil) {return}
	testing.expect_value(t, data.starved, key)
	testing.expect_value(t, f.definitions, calls + 1)
	for _ in 0 ..< 4 {
		status, _ := read(r)
		testing.expect_value(t, status, appmodel.Read_Status.Unchanged)
	}
	testing.expect_value(t, f.definitions, calls + 1)
	_, data = read(r)
	if !testing.expect(t, data != nil) {return}
	testing.expect_value(t, f.definitions, calls + 2)
	testing.expect_value(t, data.starved, u64(0))
	testing.expect_value(t, data.graph.problem, "")
	testing.expect_value(t, len(data.graph.steps), 1)

	// A full refresh with no memory at all keeps the rows and the graph, settles,
	// and does not spin.
	left = 0
	data, ok = settle(t, r, full = true)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, data.starved, key)
	testing.expect_value(t, len(data.workflows), 1)
	testing.expect_value(t, len(data.graph.steps), 1)
	testing.expect_value(t, data.notes[.Workflows].problem, NO_MEMORY)
	for _ in 0 ..< 12 {
		status, _ := read(r)
		testing.expect(t, status != .More)
	}
	left = max(int)
	data, ok = settle(t, r, full = true)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, data.starved, u64(0))
	testing.expect_value(t, data.notes[.Workflows].problem, "")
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
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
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
		data, ok = settle(t, r)
		if !ok || !testing.expect(t, data != nil) {return}
		testing.expect_value(t, data.result.text, c.text)
		testing.expect_value(t, data.result.code, c.code)
		testing.expect_value(t, data.result.key, key)
		testing.expect(t, data.result.serial > serial)
		serial = data.result.serial
		testing.expect(t, f.calls[.Installed] > listed)
	}
}

@(private = "file")
Reply_Allocation :: struct {calls, bytes: int}

@(private = "file")
deny_reply_copy :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
	request := (^Reply_Allocation)(data)
	request.calls += 1
	request.bytes = size
	return nil, .Out_Of_Memory
}

// A command that fails without a word may have committed. The screen says that
// it does not know, reads both listings again and installs only once. The other
// replies of the command read as before, and every stream is released once. A
// lost reply is told from its static text without memory: recovery, a partial
// change, a refusal and each kind of committed install stay distinct.
@(test)
install_reply_publication :: proc(t: ^testing.T) {
	Case :: struct {
		code:     int,
		out, err: string,
		want:     Act_Code,
		text:     string,
		// lost: err is the static text of the package store and no memory is left
		// for the conversion.
		lost, committed, unsynced, recovery, deny_copy: bool,
	}
	cases := [?]Case {
		{code = 1, want = .Unknown, text = INSTALL_UNKNOWN},
		{code = 1, err = "package: missing dependency: lib\n", want = .Failed, text = "missing dependency: lib"},
		{code = 0, out = REPORT_ONE, want = .Done, text = "Installed app 1.0.0."},
		{code = 0, out = REPORT_ONE, err = "package: store committed; database not synced: x\n", want = .Done, text = "Installed app 1.0.0. store committed; database not synced: x"},
	}
	lost := [?]Case {
		{code = 1, err = pkglocal.LOST_RECOVERY, want = .Failed, text = "recovery required; the diagnosis was lost; check the store", recovery = true},
		{code = 1, err = pkglocal.LOST_RECOVERY, want = .Failed, text = "recovery required; the diagnosis was lost; check the store", committed = true, unsynced = true, recovery = true},
		{code = 1, err = pkglocal.LOST_PARTIAL, want = .Failed, text = "changes were made before the command failed; check the store; the diagnosis was lost", committed = true},
		{code = 1, err = pkglocal.LOST_REPLY, want = .Failed, text = "out of memory; the reply was lost"},
		{code = 0, err = pkglocal.LOST_UNSYNCED, want = .Done, text = "Installed app 1.0.0. store committed; database not synced; part of the reply was lost", committed = true, unsynced = true},
		{code = 0, out = REPORT_ONE, err = pkglocal.LOST_COMMITTED, want = .Done, text = "Installed app 1.0.0. changes committed; part of the reply was lost", committed = true},
	}
	DIAGNOSIS :: "package: missing dependency: lib\n"
	owned := [?]Case{
		{code = 1, err = DIAGNOSIS, want = .Failed, text = "recovery required; the diagnosis was lost; check the store", recovery = true, deny_copy = true},
		{code = 1, err = DIAGNOSIS, want = .Failed, text = "changes were made before the command failed; check the store; the diagnosis was lost", committed = true, deny_copy = true},
		{code = 1, err = DIAGNOSIS, want = .Failed, text = "recovery required; the diagnosis was lost; check the store", recovery = true, committed = true, deny_copy = true},
		{code = 1, err = DIAGNOSIS, want = .Failed, text = "The package command failed.", deny_copy = true},
		{code = 1, err = DIAGNOSIS, want = .Failed, text = "missing dependency: lib", recovery = true, committed = true},
	}
	all: [len(cases) + len(lost) + len(owned)]Case
	copy(all[:], cases[:])
	for c, i in lost {
		all[len(cases) + i] = c
		all[len(cases) + i].lost = true
	}
	copy(all[len(cases) + len(lost):], owned[:])
	for c in all {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		a := mem.tracking_allocator(&track)
		result := pkglocal.Outcome{code = c.code, lost = c.lost, committed = c.committed, unsynced = c.unsynced, recovery = c.recovery}
		// installed_of moves stdout out of the outcome, so it is kept here too.
		report: string
		defer {
			pkglocal.outcome_destroy(&result, a)
			if raw_data(report) in track.allocation_map {delete(report, a)}
			testing.expect_value(t, len(track.allocation_map), 0)
		}
		oerr, eerr: mem.Allocator_Error
		if c.out != "" {result.out, oerr = strings.clone(c.out, a)}
		if c.lost {
			result.err = c.err // static: outcome_destroy does not release it
		} else if c.err != "" {
			result.err, eerr = strings.clone(c.err, a)
		}
		if !testing.expect(t, oerr == nil && eerr == nil) {return}
		report = result.out

		diagnosis := result.err
		denied: Reply_Allocation
		f := Fake{listings = #partial {.Offered = OFFER_APP}, native = &result}
		if c.lost {f.reply_allocator = {procedure = no_memory}}
		if c.deny_copy {f.reply_allocator = {deny_reply_copy, &denied}}
		defer fake_done(&f)
		r, ready := opened(t, &f)
		if !ready {return}
		defer reader_close(r)
		data, ok := settle(t, r)
		if !ok || !testing.expect(t, data != nil) {return}
		key, serial := key_named(data, "app"), data.result.serial

		testing.expect_value(t, act(r, VERB_INSTALL, offer_named(data, "app")), u8(c.want))
		if c.deny_copy {
			testing.expect_value(t, denied.calls, 1)
			testing.expect_value(t, denied.bytes, len("missing dependency: lib"))
		}
		if c.code != 0 && !c.lost && c.err != "" {
			testing.expect(t, raw_data(result.err) == raw_data(diagnosis) && raw_data(diagnosis) in track.allocation_map)
			testing.expect_value(t, result.err, c.err)
		}
		// After the act: it reads Offered itself before it installs.
		installed, offered := f.calls[.Installed], f.calls[.Offered]
		status, first := read(r)
		testing.expect_value(t, status, appmodel.Read_Status.Published)
		if !testing.expect(t, first != nil) {return}
		testing.expect_value(t, first.result.code, c.want)
		testing.expect_value(t, first.result.text, c.text)
		testing.expect_value(t, first.result.key, key)
		testing.expect_value(t, first.result.serial, serial + 1)
		testing.expect(t, first.result.relisted)
		testing.expect_value(t, f.calls[.Installed], installed + 1)
		testing.expect_value(t, f.calls[.Offered], offered + 1)
		status, _ = read(r)
		testing.expect_value(t, status, appmodel.Read_Status.Unchanged)
		testing.expect_value(t, f.installs, 1)
	}
}

// An install says when both listings were tried again: not with Offered held
// back, also when no row changed or a read fails as before, and never for an
// earlier install.
@(test)
install_is_relisted :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Offered = OFFER_APP}, report = REPORT_ONE}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	offer := offer_named(data, "app")

	// The same rows: one publication after both reads.
	testing.expect_value(t, act(r, VERB_INSTALL, offer), u8(Act_Code.Done))
	installed, offered := f.calls[.Installed], f.calls[.Offered]
	status, first := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	if !testing.expect(t, first != nil) {return}
	testing.expect_value(t, first.result.serial, u64(1))
	testing.expect(t, first.result.relisted)
	testing.expect_value(t, f.calls[.Installed], installed + 1)
	testing.expect_value(t, f.calls[.Offered], offered + 1)

	// A read that fails with the same words as before counts as tried.
	f.problems[.Installed] = "package digest mismatch"
	f.stamps[.Installed] += 1
	if _, settled := settle(t, r); !settled {return}
	testing.expect_value(t, act(r, VERB_INSTALL, offer), u8(Act_Code.Done))
	installed = f.calls[.Installed]
	status, first = read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	if !testing.expect(t, first != nil) {return}
	testing.expect_value(t, first.result.serial, u64(2))
	testing.expect(t, first.result.relisted)
	testing.expect_value(t, first.notes[.Installed].problem, "package digest mismatch")
	testing.expect_value(t, f.calls[.Installed], installed + 1)

	// Changed Installed rows are published early, while Offered is not yet read.
	f.problems[.Installed] = ""
	f.installs_change_installed = true
	testing.expect_value(t, act(r, VERB_INSTALL, offer), u8(Act_Code.Done))
	offered = f.calls[.Offered]
	status, first = read(r)
	testing.expect_value(t, status, appmodel.Read_Status.More)
	if !testing.expect(t, first != nil) {return}
	testing.expect_value(t, first.result.serial, u64(3))
	testing.expect(t, !first.result.relisted, "Offered was not tried yet")
	testing.expect_value(t, f.calls[.Offered], offered)
	status, first = read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	if !testing.expect(t, first != nil) {return}
	testing.expect(t, first.result.relisted)
	testing.expect_value(t, f.calls[.Offered], offered + 1)
	status, _ = read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Unchanged)
}

@(test)
install_checks_offer :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Offered = OFFER_APP, .Installed = `{"packages":[{"name":"old","version":"1.0.0"}]}`}, report = REPORT_ONE}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return}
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
		if _, settled := settle(t, r, full = true); !settled {return}
		offer := merged_offer(r, "app")
		testing.expect(t, offer != 0)
		f.listings[.Offered] = variant
		testing.expect_value(t, act(r, VERB_INSTALL, offer), u8(Act_Code.Changed))
		data, ok := settle(t, r)
		if !ok || !testing.expect(t, data != nil) {return}
		testing.expect_value(t, data.result.text, "The registry changed. Look at it again before you install.")
	}
	testing.expect_value(t, f.installs, 0)

	// A row that is not offered, and a key that is none.
	f.listings[.Offered] = OFFER_APP
	f.stamps[.Offered] += 1
	if _, settled := settle(t, r); !settled {return}
	old: u64
	if !testing.expect(t, r.merged != nil) {return}
	for row in r.merged.packages {
		if row.name == "old" {old = row.key}
	}
	testing.expect_value(t, act(r, VERB_INSTALL, old << 32 | 1), u8(Act_Code.Gone))
	testing.expect_value(t, act(r, VERB_INSTALL, 9999), u8(Act_Code.Gone))
	testing.expect_value(t, f.installs, 0)

	// An offer of an earlier version is refused even when nothing else changed.
	f.listings[.Offered] = OFFER_APP
	f.stamps[.Offered] += 1
	if _, settled := settle(t, r); !settled {return} // the rows may be the same as before, and then nothing is published
	first := merged_offer(r, "app")
	f.listings[.Offered] = `{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"2.0.0"}]}`
	f.stamps[.Offered] += 1
	if _, settled := settle(t, r); !settled {return}
	second := merged_offer(r, "app")
	testing.expect(t, first != 0 && second != 0 && first != second)
	testing.expect_value(t, act(r, VERB_INSTALL, first), u8(Act_Code.Changed))
	testing.expect_value(t, f.installs, 0)
	if _, settled := settle(t, r); !settled {return}

	// z was unique in a complete answer; a cut one cannot show that any more.
	if !short_listing_reported(t) {return}
	complete_listing, complete_ok := listed(t, false, 1, 2048, {"p2045", "y", "z"})
	cut_listing, cut_ok := listed(t, true, 2, 2049, {"p2045", "y", "z"})
	if !complete_ok || !cut_ok {return}
	f.listings[.Installed] = EMPTY
	f.listings[.Offered] = complete_listing
	f.stamps[.Installed] += 1
	f.stamps[.Offered] += 1
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	z := offer_named(data, "z")
	testing.expect(t, z != 0)
	f.listings[.Offered] = cut_listing
	testing.expect_value(t, act(r, VERB_INSTALL, z), u8(Act_Code.Changed))
	testing.expect_value(t, f.installs, 0)
	f.stamps[.Offered] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, offer_named(data, "z"), u64(0))
	testing.expect(t, data.more_packages)
	// A complete earlier name is still installed.
	testing.expect_value(t, act(r, VERB_INSTALL, offer_named(data, "y")), u8(Act_Code.Done))
	testing.expect_value(t, f.installs, 1)
	// The store is told the version that was on screen.
	testing.expect_value(t, string(f.install_version[:f.install_version_n]), "1.0.0")

	// The one complete hit is found first and last.
	APP :: `{"name":"app","directory":"app","kind":"workflow","version":"1.0.0"}`
	B :: `{"name":"b","directory":"b","kind":"workflow","version":"1.0.0"}`
	for variant, i in ([2]string{`{"packages":[` + APP + `,` + B + `]}`, `{"packages":[` + B + `,` + APP + `]}`}) {
		offer, shown := offer_again(t, r, &f)
		if !shown {return}
		f.listings[.Offered] = variant
		testing.expect_value(t, act(r, VERB_INSTALL, offer), u8(Act_Code.Done))
		testing.expect_value(t, f.installs, 2 + i)
		if _, settled := settle(t, r); !settled {return}
	}

	// A malformed row of another name refuses the whole listing.
	tails := [?]string {
		`{"name":""}`,
		`7`,
		`{"name":"zz","version":3}`,
		`{"name":"zz","directory":[]}`,
		`{"name":"zz","kind":true}`,
		`{"name":"zz","title":1}`,
		`{"name":"zz","description":{}}`,
		`{"name":"zz","workflowIds":"x"}`,
		`{"name":"zz","tags":["x",1]}`,
	}
	// Without memory for a malformed listing nothing is changed or asked for.
	{
		offer, shown := offer_again(t, r, &f)
		if !shown {return}
		before, serial := f.listings[.Offered], r.serial
		_, _, built := install_listing(r, &f, offer, {`{"packages":[`, APP, `,`, tails[0], `]}`}, mem.Allocator{procedure = no_memory})
		testing.expect(t, !built, "the listing was built without memory")
		testing.expect_value(t, f.listings[.Offered], before)
		testing.expect_value(t, f.installs, 3)
		testing.expect_value(t, r.serial, serial)
	}
	for tail in tails {
		offer, shown := offer_again(t, r, &f)
		if !shown {return}
		_, code, built := install_listing(r, &f, offer, {`{"packages":[`, APP, `,`, tail, `]}`}, context.temp_allocator)
		if !testing.expect(t, built, "the listing was not built") {return}
		testing.expect_value(t, code, u8(Act_Code.Failed))
		after, settled := settle(t, r)
		if !settled || !testing.expect(t, after != nil) {return}
		testing.expect_value(t, after.result.text, CANNOT_READ_PACKAGES)
		testing.expect_value(t, f.installs, 3)
		// The reading of a whole listing refused it too.
		testing.expect_value(t, after.notes[.Offered].problem, CANNOT_READ_PACKAGES)
	}
	if !changed_texts_refuse(t) {return}
	_ = install_search_boundaries(t)
}

// The paired reader and the independent click reader get separate inputs.
@(private = "file")
install_search_boundaries :: proc(t: ^testing.T) -> bool {
	padding, err := strings.repeat(" ", MAX_JSON + 1 - len(OFFER_APP), context.temp_allocator)
	if !testing.expect(t, err == nil) {return false}
	over, concatenate_err := strings.concatenate({OFFER_APP, padding}, context.temp_allocator)
	if !testing.expect(t, concatenate_err == nil && len(over) == MAX_JSON + 1) {return false}
	rows := [1]pkgcli.Listed_Offer{{
		offer = {"r", "/registry", "app", "workflow", "app", "1.0.0"},
		choice = .Installable,
	}}
	f := Fake{paired = rows[:], report = REPORT_ONE}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return false}
	defer reader_close(r)
	for size, i in ([2]int{MAX_JSON - 1, MAX_JSON}) {
		rows[0].search_json_bytes = size
		f.listings[.Offered] = over[:size]
		f.stamps[.Offered] += 1
		if _, ok := settle(t, r, full = true); !ok {return false}
		token := merged_offer(r, "app")
		if !testing.expect(t, token != 0) {return false}
		testing.expect_value(t, act(r, VERB_INSTALL, token), u8(Act_Code.Done))
		testing.expect_value(t, f.installs, i + 1)
		testing.expect_value(t, f.installed_offer, rows[0].offer)
		if _, ok := settle(t, r); !ok {return false}
	}
	inconsistent := [2]pkgcli.Listed_Offer{rows[0], {
		offer = {"r", "/registry", "other", "workflow", "other", "1.0.0"},
		choice = .Installable, search_json_bytes = MAX_JSON - 1,
	}}
	testing.expect(t, !search_response_fits(inconsistent[:]))
	inconsistent[0].search_json_bytes = 0
	testing.expect(t, !search_response_fits(inconsistent[:1]))
	testing.expect(t, !search_response_fits(nil))

	old := merged_offer(r, "app")
	f.listings[.Offered] = over
	testing.expect_value(t, act(r, VERB_INSTALL, old), u8(Act_Code.Failed))
	testing.expect_value(t, string(r.result_text[:r.result_n]), CANNOT_READ_PACKAGES)
	testing.expect_value(t, f.installs, 2)
	if _, ok := settle(t, r); !ok {return false}

	rows[0].search_json_bytes = len(over)
	f.stamps[.Offered] += 1
	if _, ok := settle(t, r); !ok {return false}
	testing.expect_value(t, merged_offer(r, "app"), u64(0))
	before, paired := f.calls, f.offer_reads
	testing.expect_value(t, act(r, VERB_INSTALL, old), u8(Act_Code.Changed))
	testing.expect_value(t, act(r, VERB_INSTALL, old & ~u64(0xffff_ffff)), u8(Act_Code.Changed))
	testing.expect_value(t, f.calls, before)
	testing.expect_value(t, f.offer_reads, paired)
	testing.expect_value(t, f.installs, 2)
	if _, ok := settle(t, r); !ok {return false}

	// An installed-only change and the missing-key retry cannot restore a token.
	f.listings[.Installed] = `{"packages":[{"name":"other","version":"1.0.0"}]}`
	f.stamps[.Installed] += 1
	paired = f.offer_reads
	status, refreshed := read(r)
	if !testing.expect(t, (status == .Published || status == .More) && refreshed != nil) {return false}
	testing.expect(t, key_named(refreshed, "other") != 0)
	testing.expect_value(t, f.offer_reads, paired)
	testing.expect_value(t, merged_offer(r, "app"), u64(0))
	if !testing.expect(t, r.merged != nil && len(r.merged.packages) == 2) {return false}
	row := &r.merged.packages[0]
	if !testing.expect_value(t, row.name, "app") {return false}
	key := row.key
	row.key = 0 // same retained row as after a failed key allocation
	f.stamps[.Offered] += 1
	if _, ok := settle(t, r); !ok {return false}
	testing.expect(t, package_of(r, key) != nil)
	testing.expect_value(t, merged_offer(r, "app"), u64(0))

	rows[0].search_json_bytes = MAX_JSON
	f.listings[.Offered] = over[:MAX_JSON]
	f.stamps[.Offered] += 1
	if _, ok := settle(t, r); !ok {return false}
	token := merged_offer(r, "app")
	testing.expect(t, token != 0 && token != old)
	before, paired = f.calls, f.offer_reads
	testing.expect_value(t, act(r, VERB_INSTALL, old), u8(Act_Code.Changed))
	testing.expect_value(t, f.calls, before)
	testing.expect_value(t, f.offer_reads, paired)
	return testing.expect_value(t, f.installs, 2)
}

// An offer whose displayed texts changed is another offer: the old click is
// Changed, also before the listing was read again, and a new click installs.
@(private = "file")
changed_texts_refuse :: proc(t: ^testing.T) -> bool {
	BASE :: `{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"1.0.0","title":"T","description":"d","workflowIds":["one"],"tags":["q"]}]}`
	variants := [?]string {
		`{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"1.0.0","title":"U","description":"d","workflowIds":["one"],"tags":["q"]}]}`,
		`{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"1.0.0","title":"T","description":"e","workflowIds":["one"],"tags":["q"]}]}`,
		`{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"1.0.0","title":"T","description":"d","workflowIds":["two"],"tags":["q"]}]}`,
		`{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"1.0.0","title":"T","description":"d","workflowIds":["one"],"tags":["r"]}]}`,
		`{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"1.0.0","description":"d","workflowIds":["one"],"tags":["q"]}]}`,
	}
	f := Fake{listings = #partial {.Offered = BASE, .Installed = EMPTY}, report = REPORT_ONE}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return false}
	defer reader_close(r)
	for variant in variants {
		for refreshed in ([2]bool{false, true}) {
			f.listings[.Offered] = BASE
			f.stamps[.Offered] += 1
			if _, settled := settle(t, r, full = true); !settled {return false}
			offer := merged_offer(r, "app")
			if !testing.expect(t, offer != 0) {return false}
			installs := f.installs
			f.listings[.Offered] = variant
			if refreshed {
				f.stamps[.Offered] += 1
				if _, settled := settle(t, r); !settled {return false}
				testing.expect(t, merged_offer(r, "app") != offer, variant)
			}
			testing.expect_value(t, act(r, VERB_INSTALL, offer), u8(Act_Code.Changed))
			testing.expect_value(t, f.installs, installs)
			if _, settled := settle(t, r); !settled {return false}
			testing.expect_value(t, act(r, VERB_INSTALL, merged_offer(r, "app")), u8(Act_Code.Done))
			testing.expect_value(t, f.installs, installs + 1)
			if _, settled := settle(t, r); !settled {return false}
		}
	}
	// A change past the cut is not a change of what was shown: 480 bytes of
	// title are kept, and the difference is byte 481.
	long, err := strings.repeat("t", 480, context.temp_allocator)
	if !testing.expect(t, err == nil) {return false}
	HEAD :: `{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"1.0.0","title":"`
	f.listings[.Offered] = fmt.tprintf(`%s%sa"}}]}}`, HEAD, long)
	f.stamps[.Offered] += 1
	if _, settled := settle(t, r, full = true); !settled {return false}
	offer := merged_offer(r, "app")
	if !testing.expect(t, offer != 0) {return false}
	installs := f.installs
	f.listings[.Offered] = fmt.tprintf(`%s%sb"}}]}}`, HEAD, long)
	testing.expect_value(t, act(r, VERB_INSTALL, offer), u8(Act_Code.Done))
	return testing.expect_value(t, f.installs, installs + 1)
}

// The fake offers the joined parts and offer is installed. ok false, with
// nothing changed or asked for, when they could not be joined.
@(private = "file")
install_listing :: proc(r: ^Reader, f: ^Fake, offer: u64, parts: []string, a: mem.Allocator) -> (text: string, code: u8, ok: bool) {
	joined, err := strings.concatenate(parts, a)
	if err != nil {return "", 0, false}
	f.listings[.Offered] = joined
	return joined, act(r, VERB_INSTALL, offer), true
}

// app is offered and read again; its offer as the reader has it.
@(private = "file")
offer_again :: proc(t: ^testing.T, r: ^Reader, f: ^Fake) -> (u64, bool) {
	f.listings[.Offered] = OFFER_APP
	f.stamps[.Offered] += 1
	if _, settled := settle(t, r, full = true); !settled {return 0, false}
	offer := merged_offer(r, "app")
	return offer, testing.expect(t, offer != 0)
}

// Rechecking one offer allocates what parsing its listing does and nothing else:
// no row, text or list is kept, joined or sorted.
@(test)
recheck_keeps_nothing :: proc(t: ^testing.T) {
	TEXT :: `{"packages":[{"name":"b","directory":"b","kind":"workflow","version":"1.0.0","title":"B","description":"d","workflowIds":["x","y"],"tags":["q"]},{"name":"a","directory":"a","kind":"workflow","version":"1.0.0","title":"A","workflowIds":["z"]}]}`
	counted :: proc(t: ^testing.T, how: int) -> i64 {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return -1}
		defer virtual.arena_destroy(&arena)
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, virtual.arena_allocator(&arena))
		defer mem.tracking_allocator_destroy(&track)
		a := mem.tracking_allocator(&track)
		switch how {
		case 0:
			_, err := json.parse(transmute([]u8)string(TEXT), .JSON, true, a)
			testing.expect(t, err == nil)
		case 1:
			same, ok := still_offered(TEXT, "a", "1.0.0", "a", {title = "A", workflows = "z"}, a)
			testing.expect(t, ok && same)
		case 2:
			rows, ok := parse_listing(TEXT, a, a)
			testing.expect(t, ok && len(rows) == 2)
		}
		return track.total_allocation_count
	}
	parsed, rechecked, listed_rows := counted(t, 0), counted(t, 1), counted(t, 2)
	testing.expect(t, parsed > 0)
	testing.expect_value(t, rechecked, parsed)
	testing.expect(t, listed_rows > parsed)
}

// One refused command whose allocation number `refuse` fails: stdout, stderr,
// then the reason. -1 refuses none. Nothing of it is left in track.
@(private = "file")
refused_listing :: proc(t: ^testing.T, track: ^mem.Tracking_Allocator, refuse: int) {
	// lifetime: once is a local of this call; a borrows it until the streams and
	// the reason are released below.
	once := Once{mem.tracking_allocator(track), refuse, 0}
	a := mem.Allocator{once_proc, &once}
	text, problem: string
	{
		refused := pkgcli.Outcome{code = 1}
		defer pkgcli.outcome_destroy(&refused, a)
		serr, eerr: mem.Allocator_Error
		refused.out, serr = strings.clone("partial", a)
		testing.expect_value(t, serr != nil, refuse == 0)
		if serr != nil {return}
		refused.err, eerr = strings.clone("package: boom\n", a)
		testing.expect_value(t, eerr != nil, refuse == 1)
		if eerr != nil {return}
		text, problem = listing_of(&refused, .Installed, a)
	}
	// Both streams are gone, so a live reason is the only allocation that can be.
	testing.expect_value(t, once.seen, 3)
	testing.expect_value(t, text, "")
	testing.expect_value(t, problem, "The package command failed." if refuse == 2 else "boom")
	owned := raw_data(problem) in track.allocation_map
	testing.expect_value(t, owned, refuse != 2)
	testing.expect_value(t, len(track.allocation_map), 1 if owned else 0)
	// The static reason is not of a and must not be freed.
	if owned {delete(problem, a)}
}

// A successful listing changes owner without a copy, stays readable until its
// scratch is reset, and the rows kept from it stay after that.
@(test)
listing_output_moves_once :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)
	kept, scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&kept) == nil) {return}
	defer virtual.arena_destroy(&kept)
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)

	result: pkgcli.Outcome
	defer pkgcli.outcome_destroy(&result, a)
	oerr: mem.Allocator_Error
	result.out, oerr = strings.clone(OFFER_APP, a)
	if !testing.expect(t, oerr == nil) {return}
	out := result.out
	before := track.total_allocation_count
	text, problem := listing_of(&result, .Offered, a)
	testing.expect_value(t, problem, "")
	testing.expect(t, raw_data(text) == raw_data(out))
	testing.expect_value(t, track.total_allocation_count, before)
	testing.expect_value(t, result.out, "")
	pkgcli.outcome_destroy(&result, a)
	testing.expect_value(t, text, OFFER_APP)

	rows, parsed := parse_listing(text, virtual.arena_allocator(&kept), virtual.arena_allocator(&scratch))
	delete(text, a)
	virtual.arena_free_all(&scratch)
	if !testing.expect(t, parsed && len(rows) == 1) {return}
	testing.expect_value(t, rows[0].name, "app")
	testing.expect_value(t, rows[0].version, "1.0.0")
	testing.expect_value(t, len(track.allocation_map), 0)

	// A refusal keeps only its reason, and every refused allocation unwinds.
	for refuse in -1 ..< 3 {
		refused_listing(t, &track, refuse)
		testing.expect_value(t, len(track.allocation_map), 0)
	}

	// No registry is an empty offer and no problem.
	{
		absent := pkgcli.Outcome{code = 1}
		defer pkgcli.outcome_destroy(&absent, a)
		nerr: mem.Allocator_Error
		absent.err, nerr = strings.clone("package: no local registry roots found\n", a)
		if !testing.expect(t, nerr == nil) {return}
		text, problem = listing_of(&absent, .Offered, a)
		testing.expect_value(t, text, EMPTY)
		testing.expect_value(t, problem, "")
	}
	testing.expect_value(t, len(track.allocation_map), 0)
}

// The warning of a synced commit that could not be cloned.
@(private = "file")
COMMITTED_LOST :: "changes committed; part of the reply was lost"

@(private = "file")
Install_End :: enum {
	Stopped, // before the conversion, or before the screen answered
	Left, // after the conversion, both strings live
	Installed,
}

@(private = "file")
Install_Case :: struct {
	stderr:        string,
	refuse:        int, // the allocation of the outcome or the warning that fails; -1: none
	report:        string, // REPORT_ONE when ""
	denied, leave: bool, // no memory once the outcome is made; return after the conversion
	synced:        bool, // stderr is a warning of a commit whose database is in step
	end:           Install_End,
	warning, text: string,
}

// One committed install, from its outcome to the result on the screen. Nothing
// of it is left in track, however it ends.
@(private = "file")
install_case :: proc(t: ^testing.T, track: ^mem.Tracking_Allocator, c: Install_Case) -> Install_End {
	// lifetime: once is a local of this call; a borrows it until the outcome and
	// the moved strings are released below.
	once := Once{mem.tracking_allocator(track), c.refuse, 0}
	a := mem.Allocator{once_proc, &once}
	result := pkglocal.Outcome{committed = true, unsynced = c.stderr != "" && !c.synced}
	defer pkglocal.outcome_destroy(&result, a)
	oerr, eerr: mem.Allocator_Error
	result.out, oerr = strings.clone(c.report if c.report != "" else REPORT_ONE, a)
	testing.expect_value(t, oerr != nil, c.refuse == 0)
	if oerr != nil {return .Stopped}
	if c.stderr != "" {
		result.err, eerr = strings.clone(c.stderr, a)
		testing.expect_value(t, eerr != nil, c.refuse == 1)
		if eerr != nil {return .Stopped}
	}
	report := result.out
	out, warning := installed_of(&result, mem.Allocator{procedure = no_memory} if c.denied else a)
	// Only what is still live: UNSYNCED is static, and never in track. The fake
	// and the reader below are done with both before this runs.
	defer {
		if raw_data(warning) in track.allocation_map {delete(warning, a)}
		if raw_data(out) in track.allocation_map {delete(out, a)}
	}
	testing.expect(t, raw_data(out) == raw_data(report), "the report was copied")
	testing.expect_value(t, result.out, "")
	testing.expect_value(t, warning, c.warning)
	// The outcome goes first: what was moved out of it stays.
	pkglocal.outcome_destroy(&result, a)
	cloned := c.warning != "" && c.warning != UNSYNCED && c.warning != COMMITTED_LOST
	testing.expect(t, raw_data(out) in track.allocation_map, "the report is not live")
	testing.expect_value(t, raw_data(warning) in track.allocation_map, cloned)
	testing.expect_value(t, len(track.allocation_map), 2 if cloned else 1)
	asked := 1
	if c.stderr != "" {asked = 2 if c.denied else 3}
	testing.expect_value(t, once.seen, asked)
	if c.leave {return .Left}

	f := Fake{listings = #partial {.Offered = OFFER_APP}, report = out, warning = warning}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return .Stopped}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return .Stopped}
	testing.expect_value(t, act(r, VERB_INSTALL, offer_named(data, "app")), u8(Act_Code.Done))
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return .Stopped}
	testing.expect_value(t, data.result.code, Act_Code.Done)
	testing.expect_value(t, data.result.text, c.text)
	testing.expect_value(t, f.installs, 1)
	return .Installed
}

// A committed install keeps its report and says that the database lacks it, also
// when no memory is left for the warning.
@(test)
unsynced_install_keeps_warning :: proc(t: ^testing.T) {
	WARNING :: "package: store committed; database not synced: x\n"
	CLONED :: "store committed; database not synced: x"
	FULL :: "Installed app 1.0.0. store committed; database not synced: x"
	SHORT :: "Installed app 1.0.0. store committed; database not synced"
	CLEAN :: "Installed app 1.0.0."
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	cases := [?]Install_Case {
		{stderr = WARNING, refuse = 0, end = .Stopped}, // no report
		{stderr = WARNING, refuse = 1, end = .Stopped}, // no stderr
		{stderr = WARNING, refuse = 2, end = .Installed, warning = UNSYNCED, text = SHORT},
		{stderr = WARNING, refuse = -1, denied = true, end = .Installed, warning = UNSYNCED, text = SHORT},
		{stderr = WARNING, refuse = -1, end = .Installed, warning = CLONED, text = FULL},
		{stderr = WARNING, refuse = -1, leave = true, end = .Left, warning = CLONED},
		{refuse = -1, denied = true, end = .Installed, text = CLEAN},
		{refuse = -1, end = .Installed, text = CLEAN},
		// A synced commit never says that the sync failed.
		{stderr = "package: checked out; removing the previous destination failed\n", synced = true, refuse = 2, end = .Installed, warning = COMMITTED_LOST, text = "Installed app 1.0.0. " + COMMITTED_LOST},
	}
	for c in cases {
		testing.expect_value(t, install_case(t, &track, c), c.end)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
	long_versions(t, &track)
}

// The report of app with this version.
@(private = "file")
versioned :: proc(version: string) -> string {
	return fmt.tprintf(`{{"command":"install","dryRun":false,"packages":[{{"name":"app","version":"%s","digest":"d"}}]}}`, version)
}

// The sentence before the warning is "Installed app V." and the space: 16 bytes
// around V. The result has 800 bytes, the two warnings take 39 and 36 of them.
@(private = "file")
long_versions :: proc(t: ^testing.T, track: ^mem.Tracking_Allocator) {
	WARNING :: "package: store committed; database not synced: x\n"
	CLONED :: "store committed; database not synced: x"
	long, lerr := strings.repeat("v", 749, context.temp_allocator)
	wide, werr := strings.repeat("\u00e9", 500, context.temp_allocator) // 1000 bytes
	if !testing.expect(t, lerr == nil && werr == nil) {return}
	cases := [?]Install_Case {
		// 745 + 16 + 39 = 800 fits; one byte more does not.
		{stderr = WARNING, refuse = -1, report = versioned(long[:745]), end = .Installed, warning = CLONED, text = fmt.tprintf("Installed app %s. %s", long[:745], CLONED)},
		{stderr = WARNING, refuse = -1, report = versioned(long[:746]), end = .Installed, warning = CLONED, text = "Installed. " + CLONED},
		// The warning that could not be cloned: 748 + 16 + 36 = 800.
		{stderr = WARNING, refuse = 2, report = versioned(long[:748]), end = .Installed, warning = UNSYNCED, text = fmt.tprintf("Installed app %s. %s", long[:748], UNSYNCED)},
		{stderr = WARNING, refuse = 2, report = versioned(long[:749]), end = .Installed, warning = UNSYNCED, text = "Installed. " + UNSYNCED},
		{stderr = WARNING, refuse = -1, report = versioned(wide), end = .Installed, warning = CLONED, text = "Installed. " + CLONED},
		{stderr = WARNING, refuse = 2, report = versioned(wide), end = .Installed, warning = UNSYNCED, text = "Installed. " + UNSYNCED},
		// Nothing to warn of, and still no half character.
		{refuse = -1, report = versioned(wide), end = .Installed, text = "Installed."},
	}
	for c in cases {
		testing.expect_value(t, install_case(t, track, c), c.end)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
}

// The detail pane of the one package of f: what it says and no install target.
// duplicated: the listing holds the name more than once.
@(private = "file")
pane_of_ambiguous :: proc(t: ^testing.T, f: ^Fake, duplicated: bool, loc := #caller_location) -> bool {
	r: Rig
	if !rig_open(t, &r, f) {return false}
	defer rig_close(&r)
	if !feed(t, &r) || !draw(t, &r) {return false}
	press(&r, 1304, 32) // Packages
	if !draw(t, &r) {return false}
	press(&r, LIST_X, 86)
	if !draw(t, &r) {return false}
	testing.expect_value(t, install_targets(&r), 0, loc = loc)
	testing.expect_value(t, labels_with(&r, "More than one"), 1 if duplicated else 0, loc = loc)
	testing.expect_value(t, labels_with(&r, "package install"), 1 if duplicated else 0, loc = loc)
	// The command takes the first match of a registry, so the condition is told.
	CONDITION :: "Only if a registry has one such entry: noko package install app --registry ID --scope user"
	testing.expect_value(t, times_drawn(&r, CONDITION), 1 if duplicated else 0, loc = loc)
	return testing.expect_value(t, drawn(&r, UNRESOLVED_OFFER), !duplicated, loc = loc)
}

// An install names the source that was listed: another source of the same row is
// another offer, and a row without exactly one source cannot be installed. Only a
// name that is listed twice is called a duplicate.
@(test)
install_names_the_listed_source :: proc(t: ^testing.T) {
	first := [1]pkgcli.Offer{{"r", "/a", "app", "workflow", "app", "1.0.0"}}
	second := [1]pkgcli.Offer{{"r", "/b", "app", "workflow", "app", "1.0.0"}}
	both := [2]pkgcli.Offer{first[0], second[0]}
	f := Fake{listings = #partial {.Offered = OFFER_APP}, own_sources = true, sources = first[:], report = REPORT_ONE}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	if _, ok := settle(t, r); !ok {return}
	old := merged_offer(r, "app")
	testing.expect(t, old != 0)

	// The listing is the same; the root behind it is not.
	f.sources = second[:]
	f.stamps[.Offered] += 1
	if _, ok := settle(t, r); !ok {return}
	testing.expect_value(t, act(r, VERB_INSTALL, old), u8(Act_Code.Changed))
	testing.expect_value(t, f.installs, 0)
	if _, ok := settle(t, r); !ok {return}
	current := merged_offer(r, "app")
	testing.expect(t, current != 0 && current != old)
	asked := f.offer_reads
	testing.expect_value(t, act(r, VERB_INSTALL, current), u8(Act_Code.Done))
	// The click never looks an identity up.
	testing.expect_value(t, f.offer_reads, asked)
	testing.expect_value(t, f.installs, 1)
	testing.expect_value(t, f.installed_offer, second[0])

	for sources in ([2][]pkgcli.Offer{both[:], nil}) {
		f.sources = sources
		f.stamps[.Offered] += 1
		data, ok := settle(t, r)
		if !ok || !testing.expect(t, data != nil) {return}
		testing.expect_value(t, offer_named(data, "app"), u64(0))
		for row in data.packages {
			testing.expect_value(t, row.state, Package_State.Ambiguous)
		}
		testing.expect_value(t, act(r, VERB_INSTALL, current), u8(Act_Code.Gone))
		testing.expect_value(t, f.installs, 1)
		if !pane_of_ambiguous(t, &f, false) {return}
	}

	APP :: `{"name":"app","directory":"app","kind":"workflow","version":"1.0.0"}`
	twice := Fake{listings = #partial {.Offered = `{"packages":[` + APP + `,` + APP + `]}`}}
	defer fake_done(&twice)
	if !pane_of_ambiguous(t, &twice, true) {return}

	// Two directories of one registry, and one directory in two registries.
	OTHER :: `{"name":"app","directory":"other","kind":"workflow","version":"1.0.0"}`
	one_registry := [2]pkgcli.Offer{{"r", "/a", "app", "workflow", "app", "1.0.0"}, {"r", "/a", "other", "workflow", "app", "1.0.0"}}
	two_registries := [2]pkgcli.Offer{{"r1", "/a", "app", "workflow", "app", "1.0.0"}, {"r2", "/b", "app", "workflow", "app", "1.0.0"}}
	for sources, i in ([2][]pkgcli.Offer{one_registry[:], two_registries[:]}) {
		listing := `{"packages":[` + APP + `,` + OTHER + `]}` if i == 0 else `{"packages":[` + APP + `,` + APP + `]}`
		each := Fake{listings = #partial {.Offered = listing}, own_sources = true, sources = sources}
		defer fake_done(&each)
		if !pane_of_ambiguous(t, &each, true) {return}
	}
	_ = paired_reading_never_mixes(t)
}

// The roots change right after a reading, to a package with the same name,
// version, directory and kind. What is published is one reading or the other,
// never the texts of one with the source of the other. The reading is released
// once, whether its copy is used, equal to the rows before, or refused.
@(private = "file")
paired_reading_never_mixes :: proc(t: ^testing.T) -> bool {
	first := [1]pkgcli.Listed_Offer{{offer = {"r", "/a", "app", "workflow", "app", "1.0.0"}, title = "A", choice = .Installable, search_json_bytes = 100}}
	second := [1]pkgcli.Listed_Offer{{offer = {"r", "/b", "app", "workflow", "app", "1.0.0"}, title = "B", choice = .Installable, search_json_bytes = 100}}
	f := Fake{paired = first[:], next_paired = second[:]}
	defer fake_done(&f)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	left, failed := max(int), false
	memory := Failing{mem.tracking_allocator(&track), &left, &failed}
	r, opened_reader := reader_open(store_of(&f), mem.Allocator{failing_proc, &memory})
	if !testing.expect(t, opened_reader) {return false}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.packages) == 1) {return false}
	testing.expect_value(t, data.packages[0].title, "A")
	testing.expect_value(t, data.packages[0].root, "/a")
	testing.expect_value(t, f.offer_reads, 1)
	testing.expect_value(t, f.calls[.Offered], 1)
	old := data.packages[0].offer
	testing.expect(t, old != 0)

	f.stamps[.Offered] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.packages) == 1) {return false}
	testing.expect_value(t, data.packages[0].title, "B")
	testing.expect_value(t, data.packages[0].root, "/b")
	testing.expect(t, data.packages[0].offer != 0 && data.packages[0].offer != old)
	testing.expect_value(t, act(r, VERB_INSTALL, old), u8(Act_Code.Changed))
	testing.expect_value(t, f.installs, 0)
	if _, settled := settle(t, r); !settled {return false}

	// The same rows again: the copy is dropped.
	held, readings := len(track.allocation_map), f.offer_reads
	f.stamps[.Offered] += 1
	if _, settled := settle(t, r); !settled {return false}
	testing.expect_value(t, f.offer_reads, readings + 1)
	testing.expect_value(t, len(track.allocation_map), held)

	// No memory for the copy: the rows stay and the reading is tried again.
	f.refuse_after_reading = &memory
	f.stamps[.Offered] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.packages) == 1) {return false}
	testing.expect(t, failed)
	testing.expect_value(t, data.notes[.Offered].problem, NO_MEMORY)
	testing.expect_value(t, data.packages[0].title, "B")
	testing.expect_value(t, len(track.allocation_map), held)
	f.refuse_after_reading = nil
	left = max(int)
	cleared := false
	for _ in 0 ..< RETRY_READS {
		_, next := read(r)
		if next != nil && next.notes[.Offered].problem == "" {cleared = true}
	}
	testing.expect(t, cleared, "the refused reading was not tried again")
	testing.expect_value(t, len(track.allocation_map), held)
	return testing.expect_value(t, len(track.bad_free_array), 0)
}

// Writes one file of a private folder that already has its parents.
@(private = "file")
put_file :: proc(t: ^testing.T, path, text: string) -> bool {
	cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
	if !testing.expect(t, err == nil) {return false}
	fd := posix.open(cpath, {.WRONLY, .CREAT, .TRUNC}, {.IRUSR, .IWUSR})
	if !testing.expectf(t, fd >= 0, "cannot create %s", path) {return false}
	written := posix.write(fd, raw_data(text), len(text))
	closed := posix.close(fd)
	return testing.expect(t, written == len(text) && closed == .OK)
}

// Every path below folder with the bytes of its files, in name order.
@(private = "file")
tree_text :: proc(t: ^testing.T, folder: string, out: ^strings.Builder) {
	cpath, err := strings.clone_to_cstring(folder, context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	dir := posix.opendir(cpath)
	if !testing.expect(t, dir != nil) {return}
	names := make([dynamic]string, context.temp_allocator)
	for {
		entry := posix.readdir(dir)
		if entry == nil {break}
		name := string(cstring(&entry.d_name[0]))
		if name == "." || name == ".." {continue}
		kept, clone_err := strings.clone(name, context.temp_allocator)
		if !testing.expect(t, clone_err == nil) {break}
		append(&names, kept)
	}
	posix.closedir(dir)
	slice.sort(names[:])
	for name in names {
		path := fmt.tprintf("%s/%s", folder, name)
		at, path_err := strings.clone_to_cstring(path, context.temp_allocator)
		if !testing.expect(t, path_err == nil) {return}
		status: posix.stat_t
		if !testing.expect(t, posix.lstat(at, &status) == .OK) {return}
		fmt.sbprintf(out, "%s\n", path)
		if posix.S_ISDIR(status.st_mode) {
			tree_text(t, path, out)
		} else if posix.S_ISREG(status.st_mode) {
			fd := posix.open(at, {})
			if !testing.expect(t, fd >= 0) {return}
			chunk: [4096]u8
			for {
				n := posix.read(fd, raw_data(chunk[:]), len(chunk))
				if n <= 0 {break}
				strings.write_bytes(out, chunk[:n])
			}
			posix.close(fd)
		}
	}
}

// The production install, with the configured root swapped after the listing.
@(test)
native_install_refuses_a_swapped_source :: proc(t: ^testing.T) {
	home, made := private_home(t)
	if !made {return}
	for folder in ([]string{".noko", ".noko/workflow-packages", "a", "a/app", "b", "b/app"}) {
		at, err := strings.clone_to_cstring(fmt.tprintf("%s/%s", home, folder), context.temp_allocator)
		if !testing.expect(t, err == nil && posix.mkdir(at, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	}
	for root, i in ([]string{"a", "b"}) {
		index := `{"packages":[{"name":"app","directory":"app","version":"1.0.0"}]}`
		digest := "sha256:0561a0d3cf45a3c30639a70ea12e09b7554a5d462c560a3a65a42f34ed672143" if i == 0 else "sha256:c1815ce8ffdf41e49fd1f23d346f5a3698bdd39b09fba7f76766eae04d71a98d"
		manifest := fmt.tprintf(`{{"name":"app","version":"1.0.0","workflowDirectory":".","dependencies":[],"integrity":{{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":"%s"}}}}`, digest)
		definition := `{"id":"app","nodes":[]}` if i == 0 else `{"id":"app","nodes":[],"description":"other"}`
		if !put_file(t, fmt.tprintf("%s/%s/registry-index.json", home, root), index) {return}
		if !put_file(t, fmt.tprintf("%s/%s/app/noko-package.json", home, root), manifest) {return}
		if !put_file(t, fmt.tprintf("%s/%s/app/workflow.json", home, root), definition) {return}
	}
	config := fmt.tprintf("%s/.noko/workflow-packages/registries.json", home)
	registries :: proc(home, root: string) -> string {
		return fmt.tprintf(`{{"registries":[{{"id":"r","url":"https://github.com/o/r","localPath":"%s/%s"}}]}}`, home, root)
	}
	if !put_file(t, config, registries(home, "a")) {return}

	n: Native
	if !testing.expect(t, native_open(&n, home, context.allocator)) {return}
	defer native_close(&n)
	store := native_store(&n)
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	rows, problem := store.offered(&n, a)
	defer pkgcli.listing_destroy(rows, a)
	if !testing.expect_value(t, problem, "") || !testing.expect_value(t, len(rows), 1) {return}
	testing.expect_value(t, rows[0].choice, pkgcli.Offer_Choice.Installable)
	testing.expect_value(t, rows[0].offer.root, fmt.tprintf("%s/a", n.real))

	if !put_file(t, config, registries(home, "b")) {return}
	before, after := strings.builder_make(a), strings.builder_make(a)
	tree_text(t, home, &before)
	_, _, refusal, unknown := store.install(&n, rows[0].offer, a)
	testing.expect(t, strings.contains(refusal, "package offer changed since it was shown"), refusal)
	testing.expect(t, !unknown)
	tree_text(t, home, &after)
	testing.expect(t, strings.to_string(before) == strings.to_string(after), "the refused install changed the home")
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

// The hub, shell and reader of one screen, or ok false with nothing kept.
@(private = "file")
rig_try :: proc(r: ^Rig, f: ^Fake, a := context.allocator) -> bool {
	// No worker runs, so the source is never opened; feed does its work.
	hub, made := appmodel.hub_create({}, []appmodel.Source{SCREEN.source}, a)
	if !made {return false}
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create([]appshell.Screen{SCREEN}, hub, desk, a)
	if !ok {
		appmodel.hub_destroy(hub)
		return false
	}
	reader, open := open_fake(f, a)
	if !open {
		appshell.shell_destroy(sh)
		appmodel.hub_destroy(hub)
		return false
	}
	r^ = {hub = hub, reader = reader, sh = sh}
	return true
}

@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig, f: ^Fake, loc := #caller_location) -> bool {
	return testing.expect(t, rig_try(r, f), "the rig did not open", loc = loc)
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

// One read of the worker, finished the way the worker finishes it, so that the
// health and the served ticket of the section are its own. broken: the draft
// gets no memory. acquired false: there was no snapshot, so nothing was read or
// completed. No turn of the main thread follows.
@(private = "file")
try_complete :: proc(r: ^Rig, broken := false) -> (status: appmodel.Read_Status, acquired: bool) {
	snapshot, draft, made := appmodel.snapshot_begin(r.hub)
	if !made {return .Failed, false}
	if broken {draft.allocator = {procedure = no_memory}}
	problem: appmodel.Problem
	status = reader_read(r.reader, false, nil, &draft, &problem)
	appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
	return status, true
}

@(private = "file")
complete :: proc(t: ^testing.T, r: ^Rig, broken := false) -> (status: appmodel.Read_Status, ok: bool) {
	status, ok = try_complete(r, broken)
	testing.expect(t, ok, "no snapshot")
	return
}

// How the reads of one feed ended.
@(private = "file")
Fed :: enum {
	Settled,
	No_Snapshot, // nothing was read
	Failed,
	Unsettled, // More never ended
}

// What the worker and the turns of the main thread do until nothing is left.
@(private = "file")
try_feed :: proc(r: ^Rig, broken := false) -> Fed {
	for _ in 0 ..< 20 {
		status, acquired := try_complete(r, broken)
		if !acquired {return .No_Snapshot}
		turn(r)
		#partial switch status {
		case .More:
		case .Failed: return .Failed
		case: return .Settled
		}
	}
	return .Unsettled
}

@(private = "file")
feed :: proc(t: ^testing.T, r: ^Rig, loc := #caller_location) -> bool {
	fed := try_feed(r)
	return testing.expectf(t, fed == .Settled, "the reads ended %v", fed, loc = loc)
}

// The worker runs the oldest queued action. False when there is none: nothing is
// run or finished.
@(private = "file")
try_work :: proc(r: ^Rig) -> bool {
	action, ok := appmodel.hub_begin_action(r.hub)
	if !ok {return false}
	appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	turn(r)
	return true
}

@(private = "file")
work :: proc(t: ^testing.T, r: ^Rig, loc := #caller_location) -> bool {
	return testing.expect(t, try_work(r), "no action is queued", loc = loc)
}

@(private = "file")
draw :: proc(t: ^testing.T, r: ^Rig) -> bool {
	return draw_at(t, r, 1380, 840)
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
	if !seed(t, &f, Found{"a", 1}, Found{"b", 1}, Found{"c", 1}) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !feed(t, &r) {return}
	if !draw(t, &r) {return}
	rows := r.reader.parts[.Workflows].bundle
	if !testing.expect(t, rows != nil && len(rows.workflows) == 3) {return}
	third := rows.workflows[2].key
	press(&r, LIST_X, 86)
	press(&r, LIST_X, 130)
	press(&r, LIST_X, 174)
	testing.expect_value(t, r.hub.queued, 1)
	first, ok := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, ok) {return}
	appmodel.hub_finish_action(r.hub, first, reader_act(r.reader, first))
	testing.expect_value(t, first.verb, VERB_SHOW)
	turn(&r)
	testing.expect_value(t, r.hub.queued, 1)
	second, got := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, got) {return}
	appmodel.hub_finish_action(r.hub, second, reader_act(r.reader, second))
	testing.expect_value(t, second.verb, VERB_SHOW)
	testing.expect_value(t, second.key, third)
	testing.expect(t, first.key != second.key)
	turn(&r)
	if !feed(t, &r) {return}
	testing.expect_value(t, r.hub.queued, 0)

	// The shown workflow leaves and comes back: it is asked for once more.
	shown :: proc(t: ^testing.T, r: ^Rig, key: u64) {
		data, ok := appmodel.model_data(&r.sh.model, ID, Data)
		if testing.expect(t, ok) {testing.expect_value(t, data.graph.key, key)}
	}
	relist :: proc(t: ^testing.T, f: ^Fake, ids: ..string) -> bool {
		clear(&f.ids)
		for id in ids {
			if !seed(t, f, Found{id, 1}) {return false}
		}
		f.stamps[.Workflows] += 1
		return true
	}
	c := second.key
	if !relist(t, &f, "a", "b") {return}
	if !feed(t, &r) {return}
	testing.expect_value(t, r.hub.queued, 0)
	if !relist(t, &f, "a", "b", "c") {return}
	if !feed(t, &r) {return}
	testing.expect_value(t, r.hub.queued, 1)
	if !work(t, &r) {return}
	if !feed(t, &r) {return}
	testing.expect_value(t, r.hub.queued, 0)
	shown(t, &r, c)

	// It leaves while its show is on the way: the Gone answer posts nothing for
	// the rows on screen, and the return posts once.
	if !draw(t, &r) {return}
	press(&r, LIST_X, 130)
	testing.expect_value(t, r.hub.queued, 1)
	b := state_of(&r).selected[.Workflows]
	if !relist(t, &f, "a", "c") {return}
	if !feed(t, &r) {return}
	if !work(t, &r) {return}
	testing.expect_value(t, r.hub.queued, 0)
	if !feed(t, &r) {return}
	testing.expect_value(t, r.hub.queued, 0)
	if !relist(t, &f, "a", "b", "c") {return}
	if !feed(t, &r) {return}
	testing.expect_value(t, r.hub.queued, 1)
	if !work(t, &r) {return}
	if !feed(t, &r) {return}
	testing.expect_value(t, r.hub.queued, 0)
	shown(t, &r, b)

	// Removal and return are both published before one turn.
	if !relist(t, &f, "a", "c") {return}
	removal, first_done := complete(t, &r)
	if !first_done || !testing.expect_value(t, removal, appmodel.Read_Status.Published) {return}
	if !relist(t, &f, "a", "b", "c") {return}
	back, second_done := complete(t, &r)
	if !second_done || !testing.expect_value(t, back, appmodel.Read_Status.Published) {return}
	turn(&r)
	testing.expect_value(t, r.hub.queued, 1)
	if !work(t, &r) {return}
	if !feed(t, &r) {return}
	testing.expect_value(t, r.hub.queued, 0)
	shown(t, &r, b)

	// Packages is chosen and the Workflows rows are still in the scene: a click on
	// another of them selects and asks nothing. It does after Workflows returns.
	if !draw(t, &r) {return}
	hidden, hidden_at := state_of(&r).selected[.Workflows], state_of(&r).at[.Workflows]
	press(&r, 1304, 32) // Packages
	press(&r, LIST_X, 86) // a, of the Workflows frame
	testing.expect_value(t, state_of(&r).selected[.Workflows], hidden)
	testing.expect_value(t, state_of(&r).at[.Workflows], hidden_at)
	testing.expect_value(t, r.hub.queued, 0)
	if !draw(t, &r) {return}
	press(&r, 1176, 32) // Workflows
	if !draw(t, &r) {return}
	press(&r, LIST_X, 86)
	testing.expect(t, state_of(&r).selected[.Workflows] != hidden)
	testing.expect_value(t, r.hub.queued, 1)
	if !work(t, &r) {return}
	if !feed(t, &r) {return}
}

@(private = "file")
times_drawn :: proc(r: ^Rig, text: string) -> (n: int) {
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if label.text == text {n += 1}
	}
	return
}

// app is selected and has a result. Its row leaves an empty list and then a list
// of another package: the result stays, once, with no button. It does not follow
// another selection, and it is there again with the row. The offer of before is
// left on screen.
@(private = "file")
result_outlives_its_row :: proc(t: ^testing.T, r: ^Rig, f: ^Fake) -> bool {
	CHANGED :: "The registry changed. Look at it again before you install."
	NONE :: "No packages. Check your local user registries, then press Cmd-R to refresh."
	offered := f.listings[.Offered]
	app := state_of(r).selected[.Packages]
	testing.expect(t, app != 0)
	offer :: proc(t: ^testing.T, r: ^Rig, f: ^Fake, text: string) -> bool {
		f.listings[.Offered] = text
		f.stamps[.Offered] += 1
		return feed(t, r) && draw(t, r)
	}

	if !offer(t, r, f, EMPTY) {return false}
	testing.expect_value(t, times_drawn(r, CHANGED), 1)
	testing.expect_value(t, times_drawn(r, NONE), 1)
	testing.expect_value(t, labels_with(r, "package registry add"), 0)
	testing.expect(t, !drawn(r, "Install"))

	if !offer(t, r, f, `{"packages":[{"name":"zed","directory":"zed","kind":"workflow","version":"1.0.0"}]}`) {return false}
	testing.expect_value(t, times_drawn(r, CHANGED), 1)
	testing.expect(t, !drawn(r, NONE))
	testing.expect(t, !drawn(r, "Install"))
	testing.expect_value(t, state_of(r).selected[.Packages], app)

	// zed is another selection: it has its button and no result.
	press(r, LIST_X, 86)
	if !draw(t, r) {return false}
	testing.expect(t, state_of(r).selected[.Packages] != app)
	testing.expect(t, drawn(r, "Install"))
	testing.expect(t, !drawn(r, CHANGED))

	if !offer(t, r, f, offered) {return false}
	press(r, LIST_X, 86)
	if !draw(t, r) {return false}
	testing.expect_value(t, state_of(r).selected[.Packages], app)
	testing.expect(t, drawn(r, "Install"))
	testing.expect_value(t, times_drawn(r, CHANGED), 1)
	testing.expect_value(t, r.hub.queued, 0)
	return testing.expect_value(t, f.installs, 0)
}

@(private = "file")
install_targets :: proc(r: ^Rig) -> (n: int) {
	for command in ui.window_commands(&r.sh.scene) {
		if command.kind == .Target && u64(command.id) >> 56 == u64(KIND_INSTALL) {n += 1}
	}
	return
}

// A retry after a refusal. Until a newer result is published the refusal is not
// shown, also when the row is gone, and no other row offers a button that could
// not do anything. A post the hub refuses keeps what was shown.
@(private = "file")
retry_hides_refusal :: proc(t: ^testing.T) -> bool {
	CHANGED :: "The registry changed. Look at it again before you install."
	DONE :: "Installed app 1.0.0."
	GONE :: "This package is not offered any more."
	INSTALLING :: "Installing app\u2026"
	WAIT :: "Wait for the current install to finish."
	BOTH :: `{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"1.0.0"},{"name":"zed","directory":"zed","kind":"workflow","version":"1.0.0"}]}`
	MOVED :: `{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"2.0.0"},{"name":"zed","directory":"zed","kind":"workflow","version":"1.0.0"}]}`
	ZED :: `{"packages":[{"name":"zed","directory":"zed","kind":"workflow","version":"1.0.0"}]}`
	f := Fake{listings = #partial {.Offered = BOTH}, report = REPORT_ONE}
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return false}
	defer rig_close(&r)
	if !feed(t, &r) || !draw(t, &r) {return false}
	press(&r, 1304, 32) // Packages
	if !draw(t, &r) {return false}
	press(&r, LIST_X, 86) // app
	if !draw(t, &r) {return false}
	// Workflows is chosen and the package rows are still in the scene: a click on
	// another of them selects nothing. It does after Packages returns.
	app, app_at := state_of(&r).selected[.Packages], state_of(&r).at[.Packages]
	press(&r, 1176, 32) // Workflows
	press(&r, LIST_X, 130) // zed, of the Packages frame
	testing.expect_value(t, state_of(&r).selected[.Packages], app)
	testing.expect_value(t, state_of(&r).at[.Packages], app_at)
	testing.expect_value(t, r.hub.queued, 0)
	if !draw(t, &r) {return false}
	press(&r, 1304, 32) // Packages
	if !draw(t, &r) {return false}
	press(&r, LIST_X, 130)
	testing.expect(t, state_of(&r).selected[.Packages] != app)
	if !draw(t, &r) {return false}
	press(&r, LIST_X, 86) // app
	if !draw(t, &r) {return false}
	// The registry moves and the screen has not seen it: the reader refuses.
	f.listings[.Offered] = MOVED
	f.stamps[.Offered] += 1
	if _, settled := settle(t, r.reader); !settled {return false}
	press(&r, 600, 144)
	if !work(t, &r) || !feed(t, &r) || !draw(t, &r) {return false}
	testing.expect_value(t, times_drawn(&r, CHANGED), 1)
	testing.expect_value(t, f.installs, 0)

	// The hub has no room: nothing is under way, so the refusal stays.
	r.hub.room = 0
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 0)
	if !draw(t, &r) {return false}
	testing.expect_value(t, times_drawn(&r, CHANGED), 1)
	testing.expect(t, drawn(&r, "Too many requests are waiting. Try again."))
	r.hub.room = appmodel.MAX_ACTIONS

	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 1)
	if !draw(t, &r) {return false}
	testing.expect_value(t, times_drawn(&r, CHANGED), 0)
	testing.expect(t, drawn(&r, INSTALLING))
	testing.expect_value(t, install_targets(&r), 0)

	// Another offer while waiting: no button and no refusal.
	press(&r, LIST_X, 130) // zed
	if !draw(t, &r) {return false}
	testing.expect(t, drawn(&r, WAIT))
	testing.expect(t, !drawn(&r, "Install"))
	testing.expect(t, !drawn(&r, CHANGED))
	testing.expect_value(t, install_targets(&r), 0)
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 1)
	press(&r, LIST_X, 86)
	if !draw(t, &r) {return false}

	// The outcome alone: the result on hand is still the refusal.
	if !work(t, &r) || !draw(t, &r) {return false}
	testing.expect_value(t, f.installs, 1)
	testing.expect_value(t, times_drawn(&r, CHANGED), 0)
	testing.expect(t, drawn(&r, INSTALLING))
	// The publication: the fresh result, and every button again.
	if !feed(t, &r) || !draw(t, &r) {return false}
	testing.expect_value(t, times_drawn(&r, DONE), 1)
	testing.expect_value(t, times_drawn(&r, CHANGED), 0)
	testing.expect(t, !drawn(&r, INSTALLING))
	testing.expect_value(t, install_targets(&r), 1)
	testing.expect_value(t, r.hub.queued, 0)
	press(&r, LIST_X, 130)
	if !draw(t, &r) {return false}
	testing.expect_value(t, install_targets(&r), 1)
	press(&r, LIST_X, 86)
	if !draw(t, &r) {return false}

	// The row leaves while its retry is on the way: the path without a row does
	// not show the result of before either.
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 1)
	f.listings[.Offered] = ZED
	f.stamps[.Offered] += 1
	if !feed(t, &r) || !draw(t, &r) {return false}
	testing.expect_value(t, times_drawn(&r, DONE), 0)
	if !work(t, &r) || !draw(t, &r) {return false}
	testing.expect_value(t, times_drawn(&r, DONE), 0)
	if !feed(t, &r) || !draw(t, &r) {return false}
	testing.expect_value(t, times_drawn(&r, GONE), 1)
	return testing.expect_value(t, f.installs, 1)
}

// The labels of the last frame that hold this text.
@(private = "file")
labels_with :: proc(r: ^Rig, text: string) -> (n: int) {
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if strings.contains(label.text, text) {n += 1}
	}
	return
}

// The warning of a committed install is on screen once, also behind a sentence
// far wider than the pane, and with the row gone. A later clean install shows
// none.
@(private = "file")
warning_has_its_line :: proc(t: ^testing.T) -> bool {
	WARNING :: "store committed; database not synced: x"
	LEAD :: "database not synced"
	// 745 bytes of version: the sentence with WARNING is 800 bytes, all the
	// result holds. 1000 bytes of version do not fit and are left out.
	long, lerr := strings.repeat("v", 745, context.temp_allocator)
	wide, werr := strings.repeat("\u00e9", 500, context.temp_allocator)
	if !testing.expect(t, lerr == nil && werr == nil) {return false}
	Case :: struct {
		report, warning, head: string,
	}
	warned := [?]Case {
		{REPORT_ONE, WARNING, "Installed app 1.0.0."},
		{versioned(long), WARNING, fmt.tprintf("Installed app %s.", long)},
		{versioned(wide), WARNING, "Installed."},
	}
	f := Fake{listings = #partial {.Offered = OFFER_APP}}
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return false}
	defer rig_close(&r)
	if !feed(t, &r) || !draw(t, &r) {return false}
	press(&r, 1304, 32) // Packages
	if !draw(t, &r) {return false}
	press(&r, LIST_X, 86)
	if !draw(t, &r) {return false}

	installed :: proc(t: ^testing.T, r: ^Rig, f: ^Fake, c: Case) -> bool {
		f.report, f.warning = c.report, c.warning
		installs, listed, offered := f.installs, f.calls[.Installed], f.calls[.Offered]
		press(r, 600, 144)
		if !work(t, r) || !feed(t, r) || !draw(t, r) {return false}
		testing.expect_value(t, f.installs, installs + 1)
		testing.expect(t, f.calls[.Installed] > listed && f.calls[.Offered] > offered, "both were not listed again")
		data, ok := appmodel.model_data(&r.sh.model, ID, Data)
		if !testing.expect(t, ok) {return false}
		testing.expect_value(t, data.result.code, Act_Code.Done)
		said := c.head if c.warning == "" else fmt.tprintf("%s %s", c.head, c.warning)
		testing.expect_value(t, data.result.text, said)
		testing.expect_value(t, data.result.warning_at, 0 if c.warning == "" else len(c.head) + 1)
		return true
	}

	for c in warned {
		if !installed(t, &r, &f, c) {return false}
		testing.expect_value(t, times_drawn(&r, WARNING), 1)
		testing.expect_value(t, labels_with(&r, LEAD), 1)
	}
	testing.expect_value(t, times_drawn(&r, "Installed."), 1)

	f.listings[.Offered] = EMPTY
	f.stamps[.Offered] += 1
	if !feed(t, &r) || !draw(t, &r) {return false}
	testing.expect_value(t, install_targets(&r), 0)
	testing.expect_value(t, times_drawn(&r, "Installed."), 1)
	testing.expect_value(t, times_drawn(&r, WARNING), 1)
	testing.expect_value(t, labels_with(&r, LEAD), 1)

	f.listings[.Offered] = OFFER_APP
	f.stamps[.Offered] += 1
	if !feed(t, &r) || !draw(t, &r) {return false}
	if !installed(t, &r, &f, {REPORT_ONE, "", "Installed app 1.0.0."}) {return false}
	testing.expect_value(t, times_drawn(&r, "Installed app 1.0.0."), 1)
	return testing.expect_value(t, labels_with(&r, LEAD), 0)
}

@(test)
install_by_click :: proc(t: ^testing.T) {
	if !retry_hides_refusal(t) || !warning_has_its_line(t) {return}
	if !listings_close_install(t, true) || !listings_close_install(t, false) {return}
	f := Fake{listings = #partial {.Offered = OFFER_APP}, report = REPORT_ONE, installs_change_installed = true}
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !feed(t, &r) {return}
	if !draw(t, &r) {return}
	press(&r, 1304, 32) // Packages
	if !draw(t, &r) {return}
	press(&r, LIST_X, 86)
	if !draw(t, &r) {return}
	testing.expect(t, drawn(&r, "Install"))
	// The window ends 5 points into the button, 10 points before its title:
	// there is nothing to press.
	if !draw_at(t, &r, 542, 840) {return}
	testing.expect(t, !drawn(&r, "Install"))
	testing.expect_value(t, install_targets(&r), 0)
	press(&r, 539, 144)
	testing.expect_value(t, r.hub.queued, 0)
	if !draw(t, &r) {return}
	testing.expect_value(t, install_targets(&r), 1)

	// The reader moves to 2.0.0 and its draft is dropped: the screen still shows
	// 1.0.0, and a click there installs nothing.
	f.listings[.Offered] = `{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"2.0.0"}]}`
	f.stamps[.Offered] += 1
	if _, settled := settle(t, r.reader); !settled {return}
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 1)
	if !work(t, &r) {return}
	if !feed(t, &r) {return}
	if !draw(t, &r) {return}
	testing.expect(t, drawn(&r, "The registry changed. Look at it again before you install."))
	testing.expect_value(t, f.installs, 0)
	if !result_outlives_its_row(t, &r, &f) {return}
	// The offer moves while the button is held: the release is no click.
	appshell.shell_pointer(r.sh, {kind = .Down, x = 600, y = 144})
	f.listings[.Offered] = `{"packages":[{"name":"app","directory":"moved","kind":"workflow","version":"2.0.0"}]}`
	f.stamps[.Offered] += 1
	if !feed(t, &r) {return}
	if !draw(t, &r) {return}
	appshell.shell_pointer(r.sh, {kind = .Up, x = 600, y = 144})
	testing.expect_value(t, r.hub.queued, 0)
	f.listings[.Offered] = OFFER_APP
	f.stamps[.Offered] += 1
	if !feed(t, &r) {return}
	if !draw(t, &r) {return}

	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_RETURN})
	testing.expect_value(t, r.hub.queued, 0)
	// Name at baseline 86, versions at 110; the button covers y 128 to 160.
	// The button of the frame before stays in the scene until the next build:
	// neither on the other tab nor before the screen is drawn again does it post.
	press(&r, 1176, 32) // Workflows
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 0)
	press(&r, 1304, 32) // Packages
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 0)
	if !draw(t, &r) {return}
	press(&r, 600, 144)
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 1)
	if !draw(t, &r) {return}
	testing.expect(t, drawn(&r, "Installing app…"))
	if !work(t, &r) {return}
	if !draw(t, &r) {return}
	testing.expect(t, drawn(&r, "Installing app…")) // the result is not published yet
	if !feed(t, &r) {return}
	if !draw(t, &r) {return}
	testing.expect(t, drawn(&r, "Installed app 1.0.0."))
	testing.expect(t, drawn(&r, "Run it with: noko package run app --scope user"))
	testing.expect(t, !drawn(&r, "Installing app…"))
	testing.expect_value(t, f.installs, 1)

	// A warned install advises neither run nor update, for a warning that names
	// the database or any other, while the row of another package does.
	if !warned_row_advises_nothing(t, "store committed; database not synced: x", "1.0.0") {return}
	if !warned_row_advises_nothing(t, "The answer of the package command was lost.", "1.0.0") {return}
	if !warned_row_advises_nothing(t, "store committed; database not synced: x", "0.9.0") {return}
	_ = warned_row_advises_nothing(t, "", "1.0.0")
}

// app is installed by a click and then listed at version installed_version,
// beside zed, which was installed before. warning is that of the install.
@(private = "file")
warned_row_advises_nothing :: proc(t: ^testing.T, warning, installed_version: string) -> bool {
	RUN :: "Run it with: noko package run app --scope user"
	f := Fake{listings = #partial {.Offered = OFFER_APP}, report = REPORT_ONE, warning = warning}
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return false}
	defer rig_close(&r)
	if !feed(t, &r) || !draw(t, &r) {return false}
	press(&r, 1304, 32) // Packages
	if !draw(t, &r) {return false}
	press(&r, LIST_X, 86)
	if !draw(t, &r) {return false}
	press(&r, 600, 144)
	f.listings[.Installed] = fmt.tprintf(
		`{{"packages":[{{"name":"app","version":"%s"}},{{"name":"zed","version":"1.0.0"}}]}}`,
		installed_version,
	)
	f.stamps[.Installed] += 1
	if !work(t, &r) || !feed(t, &r) || !draw(t, &r) {return false}
	testing.expect_value(t, f.installs, 1)
	advised := labels_with(&r, "package run app") + labels_with(&r, "package update app")
	testing.expect_value(t, advised, 0 if warning != "" else 1)
	if warning == "" {
		testing.expect(t, drawn(&r, RUN))
	} else {
		testing.expect_value(t, times_drawn(&r, warning), 1)
	}

	press(&r, LIST_X, 130) // zed
	if !draw(t, &r) {return false}
	testing.expect(t, drawn(&r, "Run it with: noko package run zed --scope user"))
	return testing.expect_value(t, labels_with(&r, "database"), 0)
}

// The install stays the only one until both listings were tried since it, however
// its outcome and the publication of the first listing arrive.
@(private = "file")
listings_close_install :: proc(t: ^testing.T, outcome_first: bool) -> bool {
	BOTH :: `{"packages":[{"name":"app","directory":"app","kind":"workflow","version":"1.0.0"},{"name":"zed","directory":"zed","kind":"workflow","version":"1.0.0"}]}`
	f := Fake{listings = #partial {.Offered = BOTH}, report = REPORT_ONE, installs_change_installed = true}
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return false}
	defer rig_close(&r)
	if !feed(t, &r) || !draw(t, &r) {return false}
	press(&r, 1304, 32) // Packages
	if !draw(t, &r) {return false}
	press(&r, LIST_X, 86) // app
	if !draw(t, &r) {return false}
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 1)
	action, begun := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, begun, "no action is queued") {return false}
	code := reader_act(r.reader, action)
	if outcome_first {
		appmodel.hub_finish_action(r.hub, action, code)
		turn(&r)
	}
	// The changed Installed rows alone: Offered was not read yet.
	offered := f.calls[.Offered]
	status, acquired := try_complete(&r)
	if !testing.expect(t, acquired && status == .More, "the first listing was not published alone") {return false}
	turn(&r)
	if !outcome_first {
		appmodel.hub_finish_action(r.hub, action, code)
		turn(&r)
	}
	testing.expect_value(t, f.calls[.Offered], offered)
	if !draw(t, &r) {return false}
	testing.expect_value(t, times_drawn(&r, "Installed app 1.0.0."), 1)
	testing.expect(t, !drawn(&r, "Installing app\u2026"))
	press(&r, LIST_X, 130) // zed
	if !draw(t, &r) {return false}
	testing.expect(t, drawn(&r, "Wait for the current install to finish."))
	testing.expect_value(t, install_targets(&r), 0)
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 0)
	// Both listings were tried: one more install is admitted.
	if !feed(t, &r) || !draw(t, &r) {return false}
	testing.expect_value(t, f.calls[.Offered], offered + 1)
	testing.expect_value(t, install_targets(&r), 1)
	press(&r, 600, 144)
	testing.expect_value(t, r.hub.queued, 1)
	return work(t, &r)
}

// Publishes a workflow "demo" with this graph, as the worker would. graph_row is
// the version the graph was read for.
@(private = "file")
publish_graph :: proc(t: ^testing.T, r: ^Rig, steps: int, pairs: [][2]u16, sequence := i64(1), graph_row := i64(1), problem := "") -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !testing.expect(t, ok, "no snapshot") {return false}
	data, made := appmodel.draft_new(&draft, Data)
	a := draft.allocator
	edges, eerr := make([]flowcanvas.Edge, len(pairs), a)
	places, perr := make([]flowcanvas.Place, steps, a)
	list, lerr := make([]Step, steps, a)
	rows, rerr := make([]Workflow, 1, a)
	if !testing.expect(t, made && eerr == nil && perr == nil && lerr == nil && rerr == nil, "no memory for the fixture") {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
		return false
	}
	for p, i in pairs {edges[i] = {from = p.x, to = p.y}}
	world, laid := flowcanvas.layout(steps, 0, edges, places)
	named := true
	if laid {
		for &s, i in list {
			s = {name = fmt.aprintf("s%02d", i, allocator = a), kind = .Agent, place = places[i]}
			named &&= s.name != ""
		}
	}
	if !testing.expect(t, laid && named, "the fixture was not built") {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
		return false
	}
	rows[0] = {key = 1, id = "demo", sequence = sequence}
	data.workflows = rows
	data.notes[.Workflows].ready = true
	data.wanted = 1
	data.graph = {key = 1, row_sequence = graph_row, sequence = graph_row, active = true, entry = 0, problem = problem, world = world, steps = list, edges = edges}
	appmodel.hub_publish(r.hub, 0, snapshot, draft)
	turn(r)
	return true
}

// Publishes these workflows, key k named flow%04d of k, and packages 1 to
// packages, all offered.
@(private = "file")
publish_rows :: proc(t: ^testing.T, r: ^Rig, keys: []u64, packages: int) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !testing.expect(t, ok, "no snapshot") {return false}
	data, made := appmodel.draft_new(&draft, Data)
	a := draft.allocator
	rows, rerr := make([]Workflow, len(keys), a)
	offers, perr := make([]Package, packages, a)
	if !testing.expect(t, made && rerr == nil && perr == nil, "no memory for the fixture") {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
		return false
	}
	named := true
	for key, i in keys {
		rows[i] = {key = key, id = fmt.aprintf("flow%04d", key, allocator = a), sequence = 1}
		named &&= rows[i].id != ""
	}
	for &p, i in offers {
		p = {key = u64(i + 1), offer = u64(i + 1) << 32 | 1, name = fmt.aprintf("pkg%04d", i, allocator = a), offered = "1.0.0", offers = 1, state = .Offered}
		named &&= p.name != ""
	}
	if !testing.expect(t, named, "the fixture was not named") {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
		return false
	}
	data.workflows, data.packages, data.offered = rows, offers, packages
	for &note in data.notes {note.ready = true}
	appmodel.hub_publish(r.hub, 0, snapshot, draft)
	turn(r)
	return true
}

// A rectangle drawn in the last frame.
@(private = "file")
has_rect :: proc(r: ^Rig, want: ui.Rect) -> bool {
	for command in ui.window_commands(&r.sh.scene) {
		if command.rect == want {return true}
	}
	return false
}

@(private = "file")
draw_at :: proc(t: ^testing.T, r: ^Rig, width, height: f64) -> bool {
	pixels, err := appshell.shell_capture(r.sh, width, height, 1)
	paint.release(&pixels)
	return testing.expect_value(t, err, paint.Error.None)
}

// Between the click on Packages and the next build the controls and the map of
// the canvas are still in the scene. They change nothing there, and work again on
// their own tab.
@(private = "file")
hidden_canvas_takes_no_click :: proc(t: ^testing.T) -> bool {
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return false}
	defer rig_close(&r)
	if !publish_graph(t, &r, 7, DEMO) || !draw(t, &r) {return false}
	press(&r, LIST_X, 86)
	if !draw(t, &r) {return false}
	press(&r, 661, CONTROL_Y) // Right
	s := state_of(&r)
	before := s.view
	testing.expect_value(t, before, flowcanvas.Viewport{pan = {120, 0}, zoom = 100})
	press(&r, 1304, 32) // Packages, not drawn yet
	Point :: [2]f64
	// Right, zoom out, map toggle and the map.
	for at in ([4]Point{{661, CONTROL_Y}, {697, CONTROL_Y}, {921, CONTROL_Y}, {1266, 747}}) {
		press(&r, at.x, at.y)
		testing.expect_value(t, s.view, before)
		testing.expect(t, !s.hide_map)
	}
	press(&r, 1176, 32) // Workflows
	if !draw(t, &r) {return false}
	press(&r, 661, CONTROL_Y)
	testing.expect_value(t, s.view.pan.x, i64(240))
	press(&r, 1266, 747)
	testing.expect_value(t, s.view.pan, [2]i64{243, 0})
	press(&r, 697, CONTROL_Y)
	testing.expect_value(t, s.view.zoom, i64(85))
	press(&r, 921, CONTROL_Y)
	return testing.expect(t, s.hide_map)
}

@(private = "file")
DEMO := [][2]u16{{0, 1}, {1, 2}, {1, 3}, {1, 4}, {2, 5}, {3, 5}, {4, 5}, {5, 6}}

@(test)
canvas_controls :: proc(t: ^testing.T) {
	if !hidden_canvas_takes_no_click(t) {return}
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !publish_graph(t, &r, 7, DEMO) {return}
	if !draw(t, &r) {return}
	press(&r, LIST_X, 86)
	testing.expect_value(t, r.hub.queued, 0) // the graph is there already
	if !draw(t, &r) {return}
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
	if !draw(t, &r) {return}
	press(&r, 1266, 747)
	testing.expect_value(t, state_of(&r).view.pan, [2]i64{243, 0})
	press(&r, 921, CONTROL_Y)
	if !draw(t, &r) {return}
	testing.expect(t, state_of(&r).hide_map)
	testing.expect(t, drawn(&r, "Show map"))
	testing.expect_value(t, canvas_height(&r), f32(660))

	// A resize brings no data. A pan that is still valid stays.
	press(&r, 921, CONTROL_Y)
	press(&r, 841, CONTROL_Y)
	press(&r, 661, CONTROL_Y)
	if !draw_at(t, &r, 1500, 840) {return}
	testing.expect_value(t, state_of(&r).view.pan.x, i64(120))
	if !draw(t, &r) {return}
	for _ in 0 ..< 4 {press(&r, 661, CONTROL_Y)}
	testing.expect_value(t, state_of(&r).view, flowcanvas.Viewport{pan = {485, 0}, zoom = 100})
	// A canvas of 1344 points shows the whole world, 485 + 859: no pan is left.
	if !draw_at(t, &r, 1865, 840) {return}
	testing.expect_value(t, state_of(&r).view, flowcanvas.Viewport{pan = {0, 0}, zoom = 100})
	testing.expect(t, drawn(&r, "s00"))
	// The map frame covers the whole map, which is 212 from the right.
	testing.expect(t, has_rect(&r, {1653, 690, 196, 2}))
	testing.expect(t, !state_of(&r).hide_map)

	// The row is version 2 and the graph is version 1: nothing of the graph and
	// none of its controls or errors are shown.
	for problem in ([2]string{"", "stale problem"}) {
		if !publish_graph(t, &r, 7, DEMO, 2, 1, problem) {return}
		if !draw(t, &r) {return}
		testing.expect(t, !drawn(&r, "s00") && !drawn(&r, "Reset") && !drawn(&r, "Version 2, 7 steps"))
		testing.expect(t, !drawn(&r, "stale problem"))
		testing.expect(t, drawn(&r, "Loading…"))
	}

	// A canvas without any size homes nothing; the first one with a size does.
	small: Rig
	if !rig_open(t, &small, &f) {return}
	defer rig_close(&small)
	if !draw_at(t, &small, 1380, 300) {return}
	if !publish_graph(t, &small, 7, DEMO) {return}
	if !draw_at(t, &small, 1380, 300) {return}
	press(&small, LIST_X, 86)
	if !draw_at(t, &small, 1380, 300) {return}
	testing.expect_value(t, state_of(&small).selected[.Workflows], u64(1))
	testing.expect_value(t, state_of(&small).view_key, u64(0))
	if !draw(t, &small) {return}
	testing.expect_value(t, state_of(&small).view_key, u64(1))
}

@(test)
edge_budget :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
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
	if !publish_graph(t, &r, 45, pairs[:]) {return}
	if !draw(t, &r) {return}
	press(&r, LIST_X, 86)
	if !draw(t, &r) {return}
	for _ in 0 ..< 3 {press(&r, 697, CONTROL_Y)}
	testing.expect_value(t, state_of(&r).view.zoom, i64(65))
	if !draw(t, &r) {return}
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
		if !seed(t, &f, Found{"wave", 1}) {return}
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
			data, _ := settle(t, r, full = true) // a failed read fails the test there
			if data != nil {testing.expect_value(t, len(data.workflows), 1)}
			testing.expectf(t, r.parts[.Workflows].bundle != nil && r.merged != nil, "limit %d", limit)
			if r.parts[.Workflows].bundle != nil && len(r.parts[.Workflows].bundle.workflows) > 0 && r.merged != nil && len(r.merged.packages) > 0 {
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

// Refuses one allocation, the `refuse`th, and allows every later one.
@(private = "file")
Once :: struct {
	backing:      mem.Allocator,
	refuse, seen: int,
}

@(private = "file")
once_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
	x := (^Once)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		x.seen += 1
		if x.seen - 1 == x.refuse {return nil, .Out_Of_Memory}
	}
	return x.backing.procedure(x.backing.data, mode, size, alignment, old, old_size, location)
}

// The destination's first allocation arms the scratch allocator, which then
// refuses one growth past 64 bytes and allows everything else. Arming there
// leaves the JSON parse alone.
@(private = "file")
Growth :: struct {
	backing:        mem.Allocator,
	armed, refused: bool,
}

@(private = "file")
arming_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
	x := (^Growth)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		x.armed = true
	}
	return x.backing.procedure(x.backing.data, mode, size, alignment, old, old_size, location)
}

@(private = "file")
growth_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
	x := (^Growth)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if x.armed && !x.refused && size > 64 {
			x.refused = true
			return nil, .Out_Of_Memory
		}
	}
	return x.backing.procedure(x.backing.data, mode, size, alignment, old, old_size, location)
}

// A joined list is whole or cut at a character, never a part that a refused
// allocation left behind, and a bad item past the cut still refuses it.
@(test)
joined_list_is_bounded :: proc(t: ^testing.T) {
	long: [600]u8
	for &c in long {c = 'x'}
	xs := string(long[:])
	object :: proc(t: ^testing.T, items: ..string) -> (row: json.Object, made: bool) {
		list, jerr := strings.join(items, ",", context.temp_allocator)
		if !testing.expect(t, jerr == nil) {return}
		text, cerr := strings.concatenate({`{"d":[`, list, `]}`}, context.temp_allocator)
		if !testing.expect(t, cerr == nil) {return}
		value, perr := json.parse_string(text, .JSON, true, context.temp_allocator)
		if !testing.expectf(t, perr == .None, "%s: %v", text, perr) {return}
		row, made = value.(json.Object)
		testing.expectf(t, made, "%s is no object", text)
		return
	}
	quoted :: proc(t: ^testing.T, text: string) -> (string, bool) {
		out, err := strings.concatenate({`"`, text, `"`}, context.temp_allocator)
		return out, testing.expect(t, err == nil)
	}
	// What comes before "é" and what is kept of it: ", é" is 4 bytes and the
	// limit is 480.
	cases := [?]struct {
		first:     int,
		tail_kept: string,
	}{{476, ", é"}, {477, ", "}, {478, ", "}, {479, ","}, {480, ""}, {600, ""}}
	for c in cases {
		first, quoted_ok := quoted(t, xs[:c.first])
		if !quoted_ok {return}
		row, made := object(t, first, `"é"`)
		if !made {return}
		want, werr := strings.concatenate({xs[:min(c.first, 480)], c.tail_kept}, context.temp_allocator)
		if !testing.expect(t, werr == nil) {return}
		got, ok := joined_of(row, "d", context.temp_allocator)
		testing.expectf(t, ok && got == want, "%d: %d bytes, want %d", c.first, len(got), len(want))
	}
	// A wrong type after the cut.
	whole, quoted_ok := quoted(t, xs)
	if !quoted_ok {return}
	tail, tail_made := object(t, whole, "7")
	if !tail_made {return}
	_, typed := joined_of(tail, "d", context.temp_allocator)
	testing.expect(t, !typed)
	// Absent and null are empty. Another type is refused.
	row, made := object(t)
	if !made {return}
	got, ok := joined_of(row, "other", context.temp_allocator)
	testing.expect(t, ok && got == "")
	value, perr := json.parse_string(`{"n":null,"s":"a"}`, .JSON, true, context.temp_allocator)
	if !testing.expect(t, perr == .None) {return}
	other, is_object := value.(json.Object)
	if !testing.expect(t, is_object) {return}
	got, ok = joined_of(other, "n", context.temp_allocator)
	testing.expect(t, ok && got == "")
	_, ok = joined_of(other, "s", context.temp_allocator)
	testing.expect(t, !ok)
	// One allocation, the copy that is kept. Refused it refuses, and then works.
	row, made = object(t, `"lib"`, `"other"`)
	if !made {return}
	// lifetime: once is a local of this test; a borrows it for the two calls below.
	once := Once{context.temp_allocator, 0, 0}
	a := mem.Allocator{once_proc, &once}
	got, ok = joined_of(row, "d", a)
	testing.expect(t, !ok && got == "")
	got, ok = joined_of(row, "d", a)
	testing.expect(t, ok && got == "lib, other")
	testing.expect_value(t, once.seen, 2)

	// The hook by itself: a 64-byte builder that cannot grow keeps what fits,
	// and the next allocation works.
	// lifetime: probe is a local of this test, borrowed by hooked while it runs.
	probe := Growth{backing = context.temp_allocator, armed = true}
	hooked := mem.Allocator{growth_proc, &probe}
	b, berr := strings.builder_make(0, 64, hooked)
	if !testing.expect(t, berr == nil) {return}
	strings.write_string(&b, "lib, ")
	written, short := strings.write_string(&b, xs)
	testing.expect(t, probe.refused && short == .Out_Of_Memory)
	testing.expect_value(t, written, 59)
	after, after_err := make([]u8, 128, hooked)
	testing.expect(t, after_err == nil && len(after) == 128)

	// A scratch that cannot grow while a listing is read must not shorten what
	// is kept: "lib, " and 475 of the x make 480 bytes.
	text, terr := strings.concatenate({`{"packages":[{"name":"app","dependencies":["lib","`, xs, `"]}]}`}, context.temp_allocator)
	if !testing.expect(t, terr == nil) {return}
	wanted: [480]u8
	copy(wanted[:], "lib, ")
	for &c in wanted[5:] {c = 'x'}
	// lifetime: growth is a local of this test; both allocators borrow it only
	// while parse_listing runs, and the rows live in the temporary allocator.
	growth := Growth{backing = context.temp_allocator}
	rows, parsed := parse_listing(text, {arming_proc, &growth}, {growth_proc, &growth})
	testing.expect(t, growth.armed)
	if !testing.expect(t, parsed && len(rows) == 1) {return}
	testing.expectf(t, rows[0].needs == string(wanted[:]), "kept %d bytes, want 480", len(rows[0].needs))
}

// A listing with a bad item late in a list keeps the last good rows.
@(test)
malformed_tail_keeps_rows :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Installed = INSTALLED_APP}}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	if _, ok := settle(t, r); !ok {return}
	f.listings[.Installed] = `{"packages":[{"name":"app","version":"2.0.0","dependencies":["lib",7]}]}`
	f.stamps[.Installed] += 1
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, data.notes[.Installed].problem, CANNOT_READ_PACKAGES)
	if !testing.expect_value(t, len(data.packages), 1) {return}
	testing.expect_value(t, data.packages[0].installed, "1.0.0")
}

// ---- fixtures ----------------------------------------------------------------

// A fixture that cannot be built says so before anything is judged by it.
@(test)
fixtures_fail_loudly :: proc(t: ^testing.T) {
	f := Fake{source = DAILY}
	defer fake_done(&f)
	if !seed(t, &f, Found{"a", 1}) {return}
	_, open := open_fake(&f, mem.Allocator{procedure = no_memory})
	testing.expect(t, !open)

	// Each allocation of a rig refused from there on: it says so and keeps nothing.
	built := false
	for limit in 0 ..< 256 {
		left, failed := limit, false
		memory := Failing{context.allocator, &left, &failed}
		rig: Rig
		if rig_try(&rig, &f, mem.Allocator{failing_proc, &memory}) {
			rig_close(&rig)
			if !failed {
				built = true
				break
			}
		}
	}
	testing.expect(t, built)

	if !refused_snapshot(t) || !fixture_listing_allocations(t) {return}

	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	f.deny_list = true
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect(t, !data.notes[.Workflows].ready)
	testing.expect_value(t, data.notes[.Workflows].problem, FAKE_NO_MEMORY)
	testing.expect_value(t, len(data.workflows), 0)

	f.deny_list, f.deny_definition = false, true
	f.stamps[.Workflows] += 1
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	if !testing.expect(t, data != nil && len(data.workflows) == 1) {return}
	act(r, VERB_SHOW, data.workflows[0].key)
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect_value(t, data.graph.problem, FAKE_NO_MEMORY)

	// The control: with memory the same calls give rows and steps.
	f.deny_definition = false
	act(r, VERB_SHOW, data.workflows[0].key)
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil) {return}
	testing.expect(t, data.notes[.Workflows].ready)
	testing.expect_value(t, data.graph.problem, "")
	testing.expect_value(t, len(data.graph.steps), 1)
}

// Deny exactly one request so a later array can still be allocated.
@(private = "file")
fail_one_listing_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
	memory := (^Failing)(data)
	bytes, err := failing_proc(data, mode, size, alignment, old, old_size, location)
	if memory.failed^ && memory.left^ == 0 {memory.left^ = max(int)}
	return bytes, err
}

// The conversion's temporary arrays are separate from the JSON parser and the
// owned copy. A failure anywhere in the conversion publishes no rows.
@(private = "file")
fixture_listing_allocations :: proc(t: ^testing.T) -> bool {
	TWO :: `{"packages":[{"name":"a","tags":["red","blue"],"workflowIds":["one"]},{"name":"b","tags":["green"],"workflowIds":["two","three"]}]}`
	for limit in 0 ..= 5 {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return false}
		defer virtual.arena_destroy(&arena)
		left, failed := limit, false
		memory := Failing{virtual.arena_allocator(&arena), &left, &failed}
		pending := [1]pkgcli.Listed_Offer{{offer = {name = "later"}, search_json_bytes = len(TWO)}}
		f := Fake{listings = #partial {.Offered = TWO}, next_paired = pending[:], listing_allocator = {fail_one_listing_allocation, &memory}}
		rows, problem := fake_offered(&f, context.allocator)
		defer pkgcli.listing_destroy(rows)
		testing.expect_value(t, f.installs, 0)
		if limit < 5 {
			testing.expect(t, failed && rows == nil && f.paired == nil && len(f.next_paired) == 1,
				"a failed temporary allocation exposed a partial listing")
			testing.expect_value(t, problem, FAKE_NO_MEMORY)
			continue
		}
		if !testing.expect(t, !failed && left == 0 && problem == "" && len(rows) == 2 && f.next_paired == nil) {return false}
		testing.expect_value(t, rows[0].offer.name, "a")
		testing.expect_value(t, rows[1].offer.name, "b")
		testing.expect(t, slice.equal(rows[0].tags, []string{"red", "blue"}))
		testing.expect(t, slice.equal(rows[0].workflow_ids, []string{"one"}))
		testing.expect(t, slice.equal(rows[1].tags, []string{"green"}))
		testing.expect(t, slice.equal(rows[1].workflow_ids, []string{"two", "three"}))
	}
	for text in ([2]string{`{"packages":[{"name":"a"}]}`, `{"packages":[{"name":"a","tags":[],"workflowIds":[]}]}`}) {
		f := Fake{listings = #partial {.Offered = text}}
		rows, problem := fake_offered(&f, context.allocator)
		defer pkgcli.listing_destroy(rows)
		if !testing.expect(t, problem == "" && len(rows) == 1) {return false}
		testing.expect(t, len(rows[0].tags) == 0 && len(rows[0].workflow_ids) == 0)
	}
	return true
}

// A rig whose memory runs out after setup gets no snapshot: nothing is read,
// published, posted or finished.
@(private = "file")
refused_snapshot :: proc(t: ^testing.T) -> bool {
	f := Fake{source = DAILY}
	defer fake_done(&f)
	if !seed(t, &f, Found{"a", 1}) {return false}
	left, failed := max(int), false
	memory := Failing{context.allocator, &left, &failed}
	r: Rig
	if !testing.expect(t, rig_try(&r, &f, mem.Allocator{failing_proc, &memory})) {return false}
	defer rig_close(&r)
	left = 0
	testing.expect_value(t, try_feed(&r), Fed.No_Snapshot)
	testing.expect(t, failed)
	testing.expect(t, !try_work(&r))
	testing.expect_value(t, f.calls, [Part]int{})
	testing.expect_value(t, f.definitions + f.activations + f.installs, 0)
	testing.expect(t, r.hub.pending[0] == nil)
	testing.expect_value(t, r.hub.queued + r.hub.running + r.hub.outcome_count, 0)
	left = max(int)

	// A snapshot that was got and cannot be published is a failed read.
	testing.expect_value(t, try_feed(&r, broken = true), Fed.Failed)
	testing.expect_value(t, f.calls[.Workflows], 1)

	// The control.
	if !feed(t, &r) {return false}
	data, has := appmodel.model_data(&r.sh.model, ID, Data)
	return testing.expect(t, has && len(data.workflows) == 1)
}

// ---- the health of reads -----------------------------------------------------

@(test)
feed_keeps_diagnosis :: proc(t: ^testing.T) {
	f := Fake{listings = #partial {.Installed = INSTALLED_APP}}
	f.problems[.Offered] = "offered broke"
	defer fake_done(&f)
	if !seed(t, &f, Found{"a", 1}) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	rows :: proc(r: ^Rig) -> (^Data, bool) {
		return appmodel.model_data(&r.sh.model, ID, Data)
	}
	shown :: proc(r: ^Rig) -> string {
		health := &r.sh.model.health[0]
		return appmodel.problem_text(&health.problem) if health.failed else ""
	}

	// The first read cannot publish.
	status, ok := complete(t, &r, broken = true)
	if !ok {return}
	turn(&r)
	testing.expect_value(t, status, appmodel.Read_Status.Failed)
	testing.expect_value(t, shown(&r), NO_MEMORY)
	_, has := rows(&r)
	testing.expect(t, !has)

	if !feed(t, &r) {return}
	data, got := rows(&r)
	if !testing.expect(t, got && len(data.workflows) == 1 && len(data.packages) == 1) {return}
	testing.expect_value(t, shown(&r), "")
	testing.expect_value(t, data.notes[.Installed].problem, "")
	testing.expect_value(t, data.notes[.Offered].problem, "offered broke")
	key := data.packages[0].key

	// A failed read keeps the rows and their parts.
	f.problems[.Installed] = "installed broke"
	f.stamps[.Installed] += 1
	status, ok = complete(t, &r, broken = true)
	if !ok {return}
	turn(&r)
	testing.expect_value(t, status, appmodel.Read_Status.Failed)
	testing.expect_value(t, shown(&r), NO_MEMORY)
	data, got = rows(&r)
	if !testing.expect(t, got && len(data.packages) == 1) {return}
	testing.expect_value(t, data.packages[0].key, key)
	testing.expect_value(t, data.notes[.Installed].problem, "")

	// The change is still to be published, so a read that finds nothing new is
	// given directly: it clears the health and touches no row.
	snapshot, draft, made := appmodel.snapshot_begin(r.hub)
	if !testing.expect(t, made) {return}
	appmodel.read_complete(r.hub, 0, snapshot, draft, .Unchanged, {})
	turn(&r)
	testing.expect_value(t, shown(&r), "")
	data, got = rows(&r)
	if !testing.expect(t, got && len(data.packages) == 1) {return}
	testing.expect_value(t, data.packages[0].key, key)

	if !feed(t, &r) {return}
	data, got = rows(&r)
	if !testing.expect(t, got && len(data.packages) == 1) {return}
	testing.expect_value(t, data.packages[0].key, key)
	testing.expect_value(t, data.notes[.Installed].problem, "installed broke")
	testing.expect_value(t, data.notes[.Offered].problem, "offered broke")

	f.problems[.Installed] = ""
	f.stamps[.Installed] += 1
	if !feed(t, &r) {return}
	data, got = rows(&r)
	if !testing.expect(t, got) {return}
	testing.expect_value(t, data.notes[.Installed].problem, "")
}

// ---- activation --------------------------------------------------------------

@(test)
activation_follows_catalog :: proc(t: ^testing.T) {
	RUN :: "Run it with: noko run a"
	OFF :: "Switched off. Switch it on with: noko workflow activate a"
	f := Fake{source = DAILY}
	defer fake_done(&f)
	if !seed(t, &f, Found{"a", 1}) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !feed(t, &r) {return}
	if !draw(t, &r) {return}
	press(&r, LIST_X, 86)
	if !work(t, &r) {return}
	if !feed(t, &r) {return}
	if !draw(t, &r) {return}
	testing.expect(t, drawn(&r, RUN))
	testing.expect_value(t, f.definitions, 1)
	testing.expect_value(t, f.activations, 0)
	view, world := state_of(&r).view, state_of(&r).view_world

	// Switched off and on again at the same version.
	for off, i in ([2]bool{true, false}) {
		f.off = off
		f.stamps[.Workflows] += 1
		if !feed(t, &r) {return}
		if !draw(t, &r) {return}
		testing.expect(t, drawn(&r, OFF if off else RUN) && !drawn(&r, RUN if off else OFF))
		testing.expect_value(t, f.activations, i + 1)
		status, ok := complete(t, &r)
		testing.expect(t, ok && status == .Unchanged)
		testing.expect_value(t, f.activations, i + 1)
	}
	testing.expect_value(t, f.definitions, 1)
	testing.expect_value(t, state_of(&r).view, view)
	testing.expect_value(t, state_of(&r).view_world, world)

	// The catalog moves to version 2 between the list and the switch. With the
	// switch off, the bit of version 2 differs from the drawn one.
	f.off = true
	f.stamps[.Workflows] += 1
	if !feed(t, &r) {return}
	f.off, f.activation_sequence = false, 2
	f.stamps[.Workflows] += 1
	if !switch_withheld(t, &r) {return}
	// The list and the steps of version 2 are read after the wait, with no new
	// stamp.
	f.ids[0].sequence, f.activation_sequence, f.source = 2, 0, WAVE
	if !reread_on_fifth(t, &r, 2, 3) {return}

	// The same when the bit is the drawn one.
	f.activation_sequence = 3
	f.stamps[.Workflows] += 1
	if !switch_withheld(t, &r) {return}
	f.activation_sequence = 0
	if !reread_on_fifth(t, &r, 2, 3) {return}
	catalog_generation_actions(t)
}

// One read in which the switch is of another version than the drawn steps: no
// advice of either kind, and the list says why.
@(private = "file")
switch_withheld :: proc(t: ^testing.T, r: ^Rig, loc := #caller_location) -> bool {
	status, ok := complete(t, r)
	if !ok {return false}
	turn(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published, loc = loc)
	if !draw(t, r) {return false}
	data, has := appmodel.model_data(&r.sh.model, ID, Data)
	if !testing.expect(t, has, loc = loc) {return false}
	testing.expect_value(t, data.notes[.Workflows].problem, CHANGED_UNDER, loc = loc)
	testing.expect(t, !drawn(r, "Run it with: noko run a") && !drawn(r, "Switched off. Switch it on with: noko workflow activate a"), loc = loc)
	return true
}

// Four quiet polls, then the list and the graph again. No advice is drawn until
// both are of version sequence.
@(private = "file")
reread_on_fifth :: proc(t: ^testing.T, r: ^Rig, sequence: i64, steps: int, loc := #caller_location) -> bool {
	RUN :: "Run it with: noko run a"
	for _ in 0 ..< 4 {
		status, ok := complete(t, r)
		if !ok {return false}
		turn(r)
		if !testing.expect_value(t, status, appmodel.Read_Status.Unchanged, loc = loc) {return false}
	}
	status, ok := complete(t, r)
	if !ok {return false}
	turn(r)
	if !testing.expect_value(t, status, appmodel.Read_Status.More, loc = loc) {return false}
	if !draw(t, r) {return false}
	testing.expect(t, !drawn(r, RUN), loc = loc)
	if !feed(t, r, loc = loc) || !draw(t, r) {return false}
	data, has := appmodel.model_data(&r.sh.model, ID, Data)
	if !testing.expect(t, has && len(data.workflows) == 1, loc = loc) {return false}
	testing.expect_value(t, data.notes[.Workflows].problem, "", loc = loc)
	testing.expect_value(t, data.workflows[0].sequence, sequence, loc = loc)
	testing.expect_value(t, data.graph.row_sequence, sequence, loc = loc)
	testing.expect_value(t, len(data.graph.steps), steps, loc = loc)
	testing.expect(t, drawn(r, RUN), loc = loc)
	return true
}

// ---- cost --------------------------------------------------------------------

// At most 19 rows meet the list, and a few lookups of the selection come with
// them: nothing here may grow with the number of rows.
@(private = "file")
COST :: 28

@(private = "file")
within_cost :: proc(t: ^testing.T, r: ^Rig, what: string, count: int, loc := #caller_location) {
	visits := state_of(r).visits
	testing.expectf(t, visits > 0 && visits <= COST, "%s of %d rows visited %d", what, count, visits, loc = loc)
}

@(test)
cost_is_visible_rows :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	keys, err := make([]u64, 4096)
	if !testing.expect(t, err == nil) {return}
	defer delete(keys)
	for &key, i in keys {key = u64(i + 1)}
	list := ui.Rect{200, 64, 320, 776}
	for size in ([2][2]int{{100, 100}, {4096, 2048}}) {
		r: Rig
		if !rig_open(t, &r, &f) {return}
		defer rig_close(&r)
		if !publish_rows(t, &r, keys[:size[0]], size[1]) {return}
		if !draw(t, &r) {return}
		for tab in Tab {
			if tab == .Packages {press(&r, 1304, 32)}
			if !draw(t, &r) {return}
			count := size[0] if tab == .Workflows else size[1]
			for index in ([2]int{1, count - 3}) {
				s := state_of(&r)
				appshell.list_reveal(&s.lists[tab], list, count, ROW, index)
				r.sh.dirty = true
				if !draw(t, &r) {return}
				row := appshell.list_row(&s.lists[tab], list, ROW, index)
				press(&r, LIST_X, f64(row.top) + 10)
				testing.expect_value(t, s.selected[tab], u64(index + 1))
				if !draw(t, &r) {return}

				s.visits = 0
				r.sh.dirty = true
				if !draw(t, &r) {return}
				within_cost(t, &r, "a redraw", count)

				s.visits = 0
				appshell.shell_scroll(r.sh, {x = LIST_X, y = 400, dy = -20, precise = true})
				r.sh.dirty = true
				if !draw(t, &r) {return}
				within_cost(t, &r, "a scroll", count)

				s.visits = 0
				appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_DOWN})
				testing.expect_value(t, s.selected[tab], u64(index + 2))
				if !draw(t, &r) {return}
				within_cost(t, &r, "an arrow", count)
			}
		}
	}
}

@(test)
index_follows_rows :: proc(t: ^testing.T) {
	arrow_at_an_end_redraws(t)
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !publish_rows(t, &r, {1, 2, 3}, 0) {return}
	if !draw(t, &r) {return}
	press(&r, LIST_X, 130)
	s := state_of(&r)
	testing.expect_value(t, s.selected[.Workflows], u64(2))
	testing.expect_value(t, s.at[.Workflows], 1)
	// Reordered, removed and back: the key stays and the index follows it.
	if !publish_rows(t, &r, {3, 1, 2}, 0) {return}
	testing.expect_value(t, s.at[.Workflows], 2)
	if !publish_rows(t, &r, {3, 1}, 0) {return}
	testing.expect_value(t, s.at[.Workflows], -1)
	testing.expect_value(t, s.selected[.Workflows], u64(2))
	if !draw(t, &r) {return}
	testing.expect(t, drawn(&r, "Select a workflow to see its steps."))
	if !publish_rows(t, &r, {2, 3, 1}, 0) {return}
	testing.expect_value(t, s.at[.Workflows], 0)
	// Down stops on the last row, and Up leaves it.
	for _ in 0 ..< 4 {appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_DOWN})}
	testing.expect_value(t, s.selected[.Workflows], u64(1))
	testing.expect_value(t, s.at[.Workflows], 2)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_UP})
	testing.expect_value(t, s.selected[.Workflows], u64(3))
	testing.expect_value(t, s.at[.Workflows], 1)
}

// ---- a catalog that does not close -------------------------------------------

@(private = "file")
refusal: catalog.Error
@(private = "file")
close_calls: int
@(private = "file")
closed_without_folders: int // owner closes that found a folder gone

// Each folder that was released, with the catalogs opened by then and whether
// it was still open.
@(private = "file")
Released :: struct {
	fd:    i32,
	opens: int,
	live:  bool,
}

@(private = "file")
releases: [64]Released
@(private = "file")
release_n: int
// lifetime: counting_release borrows the current Native through its final close.
@(private = "file")
watched: ^Native
// The folder release, counted from 0, that reports a failure; -1 none. The
// descriptor is closed all the same.
@(private = "file")
fail_release: int
@(private = "file")
release_errors: int // closes that really failed
// The folders of the last owner that was closed.
@(private = "file")
owner_folders: [2]i32 // store, config
@(private = "file")
list_stamp: u64
@(private = "file")
unclean: bool // the next closes consume the owner and report a fault

@(private = "file")
is_folder :: proc(fd: i32) -> bool {
	st: posix.stat_t
	return posix.fstat(posix.FD(fd), &st) == .OK && posix.S_ISDIR(st.st_mode)
}

@(private = "file")
refusing_close :: proc(o: ^catalog.Owner) -> (catalog.Close_State, catalog.Error) {
	close_calls += 1
	owner_folders = {o.root.store_fd, o.root.config_fd}
	// The owner is closed while the folders under it are still open.
	if !is_folder(o.root.store_fd) || !is_folder(o.root.config_fd) {closed_without_folders += 1}
	if refusal != .None {return .Retained, refusal}
	state, err := catalog.close_checked(o)
	// The real owner is consumed, then reported as closed with a fault.
	if unclean && state == .Closed {return .Cleanup_Failed, .Write_Failed}
	return state, err
}

@(private = "file")
counting_release :: proc(fd: i32) -> bool {
	if release_n < len(releases) {releases[release_n] = {fd, watched.opens, is_folder(fd)}}
	failed := release_n == fail_release
	release_n += 1
	if posix.close(posix.FD(fd)) != .OK {
		release_errors += 1
		return false
	}
	return !failed
}

// Both folders of the catalog opened as number opens were released exactly once
// since from, each while it was open. A later catalog may reuse the numbers.
@(private = "file")
released_once :: proc(from: int, fds: [2]i32, opens: int) -> bool {
	count: [2]int
	for c in releases[from:min(release_n, len(releases))] {
		if c.opens != opens {continue}
		for fd, i in fds {
			if c.fd == fd {
				if !c.live {return false}
				count[i] += 1
			}
		}
	}
	return count == {1, 1}
}

@(private = "file")
watched_open :: proc(t: ^testing.T, home: string) -> (^Native, bool) {
	if !testing.expect(t, watched == nil) {return nil, false}
	a := context.allocator
	n, err := new(Native, a)
	if !testing.expect(t, err == nil && n != nil) {return nil, false}
	opened := false
	defer if !opened {free(n, a)}
	if !testing.expect(t, native_open(n, home, a)) {return nil, false}
	n.close_owner, n.close_folder = refusing_close, counting_release
	watched = n
	opened = true
	return n, true
}

@(private = "file")
watched_close :: proc(t: ^testing.T, n: ^Native) {
	refusal = .None
	native_close(n)
	released := testing.expect_value(t, n.held, Held.None)
	watched = nil
	// A retained catalog still needs its backing and both folders.
	if released {free(n, n.allocator)}
}

// A new private folder under TMPDIR.
@(private = "file")
private_home :: proc(t: ^testing.T) -> (string, bool) {
	base := posix.getenv("TMPDIR")
	resolved: [posix.PATH_MAX]u8
	if !testing.expect(t, base != nil && posix.realpath(base, raw_data(resolved[:])) != nil, "TMPDIR is unusable") {return "", false}
	buf: [posix.PATH_MAX]u8
	spelled := fmt.bprintf(buf[:len(buf) - 1], "%s/flows.XXXXXX", string(cstring(raw_data(resolved[:]))))
	if !testing.expect(t, len(spelled) < len(buf) - 1 && posix.mkdtemp(raw_data(buf[:])) != nil, "no private folder") {return "", false}
	home, err := strings.clone(string(cstring(raw_data(buf[:]))), context.temp_allocator)
	if !testing.expect(t, err == nil && home != "") {return "", false}
	return home, true
}

// A new private home with an empty catalog.
@(private = "file")
catalog_home :: proc(t: ^testing.T) -> (string, bool) {
	home, made := private_home(t)
	if !made {return "", false}
	// An owner that refuses to close keeps both folders.
	owned := false
	config, config_status := approot.open(home, .Catalog_Config, true)
	if !testing.expect(t, config_status == .Ready, "no config folder") {return "", false}
	defer if !owned {testing.expect(t, posix.close(posix.FD(config)) == .OK)}
	store, store_status := approot.open(home, .Catalog_Store, true)
	if !testing.expect(t, store_status == .Ready, "no store folder") {return "", false}
	defer if !owned {testing.expect(t, posix.close(posix.FD(store)) == .OK)}
	cs, ds: posix.stat_t
	if !testing.expect(t, posix.fstat(posix.FD(config), &cs) == .OK && posix.fstat(posix.FD(store), &ds) == .OK) {return "", false}
	owner, err_open := catalog.open({store_fd = store, config_fd = config, device = u64(ds.st_dev), inode = u64(ds.st_ino), config_device = u64(cs.st_dev), config_inode = u64(cs.st_ino)}, .Init, context.allocator)
	if !testing.expect_value(t, err_open, catalog.Error.None) {return "", false}
	closed := catalog.close(&owner)
	owned = closed != .None
	return home, testing.expect_value(t, closed, catalog.Error.None)
}

// The parts of a store over the empty catalog that stay out of the way: one row
// the catalog does not have, a stamp the test moves and no package.
@(private = "file")
one_row :: proc(user: rawptr, a: mem.Allocator) -> ([]Found, string) {
	rows, err := make([]Found, 1, a)
	if err != nil {return nil, FAKE_NO_MEMORY}
	rows[0] = {"missing", 1}
	return rows, ""
}

@(private = "file")
moved_stamp :: proc(user: rawptr, part: Part) -> Stamp {
	return {{inode = list_stamp if part == .Workflows else 0}, {}}
}

@(private = "file")
no_listed_packages :: proc(user: rawptr, listing: Listing, a: mem.Allocator) -> (string, string) {
	return EMPTY, ""
}

@(private = "file")
daily_definition :: proc(user: rawptr, id: string, a: mem.Allocator) -> (Definition, string) {
	bytes, err := make([]u8, len(DAILY), a)
	if err != nil {return {}, FAKE_NO_MEMORY}
	copy(bytes, DAILY)
	return {bytes = bytes, sequence = 1, active = true}, ""
}

// The native store, so that its catalog closes, under a settled reader with the
// one row selected.
@(private = "file")
quiet_store :: proc(n: ^Native) -> Store {
	store := native_store(n)
	store.stamp, store.workflows, store.packages = moved_stamp, one_row, no_listed_packages
	return store
}

// count polls that bring nothing and leave the catalog alone.
@(private = "file")
quiet :: proc(t: ^testing.T, n: ^Native, r: ^Reader, count: int, loc := #caller_location) -> bool {
	closes, released, opens := close_calls, release_n, n.opens
	for _ in 0 ..< count {
		status, _ := read(r)
		if !testing.expect_value(t, status, appmodel.Read_Status.Unchanged, loc = loc) {return false}
	}
	same := close_calls == closes && release_n == released && n.opens == opens
	return testing.expect(t, same, "a quiet poll used the catalog", loc = loc)
}

// The fifth poll after a refusal tries the held owner again. While it refuses,
// nothing is opened and nothing new is shown.
@(private = "file")
refused_again :: proc(t: ^testing.T, n: ^Native, r: ^Reader, loc := #caller_location) -> bool {
	if !quiet(t, n, r, 4, loc) {return false}
	closes, released, opens := close_calls, release_n, n.opens
	status, _ := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Unchanged, loc = loc)
	testing.expect_value(t, close_calls, closes + 1, loc = loc)
	testing.expect_value(t, release_n, released, loc = loc)
	testing.expect_value(t, n.opens, opens, loc = loc)
	return testing.expect_value(t, n.held, Held.Refused, loc = loc)
}

// Four quiet polls, and on the fifth the owner closes, then its folders, then a
// new catalog opens. The published data of that poll, or nil.
@(private = "file")
closed_on_fifth :: proc(t: ^testing.T, n: ^Native, r: ^Reader, loc := #caller_location) -> (^Data, bool) {
	if !quiet(t, n, r, 4, loc) {return nil, false}
	released, opens := release_n, n.opens
	fds := [2]i32{n.kept.store, n.kept.config}
	refusal = .None
	status, data := read(r)
	ok := testing.expect_value(t, status, appmodel.Read_Status.Published, loc = loc)
	ok &&= testing.expect_value(t, n.held, Held.None, loc = loc)
	ok &&= testing.expect_value(t, n.opens, opens + 1, loc = loc)
	ok &&= testing.expect(t, released_once(released, fds, opens), "the folders were not released once", loc = loc)
	ok &&= testing.expect(t, data != nil, loc = loc)
	return data, ok
}

// A refused close after the steps were read, with nothing else due.
@(private = "file")
detail_close_refused :: proc(t: ^testing.T, home: string) -> bool {
	n, opened := watched_open(t, home)
	if !opened {return false}
	defer watched_close(t, n)
	defer refusal = .None
	r, ready := reader_open(quiet_store(n), context.allocator)
	if !testing.expect(t, ready) {return false}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.workflows) == 1) {return false}
	testing.expect_value(t, act(r, VERB_SHOW, data.workflows[0].key), u8(Act_Code.Done))
	refusal = .Busy
	status, shown := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	if !testing.expect(t, shown != nil) {return false}
	testing.expect_value(t, shown.graph.problem, GONE_AND_REFUSED)
	if !testing.expect_value(t, n.held, Held.Refused) {return false}
	if !refused_again(t, n, r) {return false}
	// The blocked retry told the same: the retained graph is the first one.
	if !testing.expect(t, r.graph != nil) {return false}
	testing.expect_value(t, r.graph.graph.problem, GONE_AND_REFUSED)
	cleared, closed := closed_on_fifth(t, n, r)
	if !closed {return false}
	testing.expect_value(t, cleared.graph.problem, "This workflow is no longer registered.")
	return quiet(t, n, r, 12)
}

// A refused close after the switch was asked: the list says so until it closes,
// and the same failure is not cleared and shown again.
@(private = "file")
activation_close_refused :: proc(t: ^testing.T, home: string) -> bool {
	n, opened := watched_open(t, home)
	if !opened {return false}
	defer watched_close(t, n)
	defer refusal = .None
	store := quiet_store(n)
	store.definition = daily_definition
	r, ready := reader_open(store, context.allocator)
	if !testing.expect(t, ready) {return false}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.workflows) == 1) {return false}
	testing.expect_value(t, act(r, VERB_SHOW, data.workflows[0].key), u8(Act_Code.Done))
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.graph.steps) == 1) {return false}
	refusal = .Busy
	list_stamp += 1
	status, shown := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	if !testing.expect(t, shown != nil) {return false}
	testing.expect_value(t, shown.notes[.Workflows].problem, CLOSE_REFUSED)
	testing.expect_value(t, len(shown.workflows), 1)
	testing.expect_value(t, len(shown.graph.steps), 1)
	if !testing.expect_value(t, n.held, Held.Refused) {return false}
	if !refused_again(t, n, r) {return false}
	cleared, closed := closed_on_fifth(t, n, r)
	if !closed {return false}
	testing.expect_value(t, cleared.notes[.Workflows].problem, "")
	return quiet(t, n, r, 12)
}

// Shutting down closes a held owner and then its folders.
@(private = "file")
shutdown_closes_held :: proc(t: ^testing.T, home: string) -> bool {
	n, opened := watched_open(t, home)
	if !opened {return false}
	defer watched_close(t, n)
	defer refusal = .None
	store := native_store(n)
	refusal = .Busy
	_, problem := store.workflows(store.user, context.temp_allocator)
	testing.expect_value(t, problem, CLOSE_REFUSED)
	if !testing.expect_value(t, n.held, Held.Refused) {return false}
	released, opens := release_n, n.opens
	fds := [2]i32{n.kept.store, n.kept.config}
	refusal = .None
	native_close(n)
	testing.expect_value(t, n.held, Held.None)
	return testing.expect(t, released_once(released, fds, opens), "the folders were not released once")
}

// The releases since from are the two folders of the last owner, each open when
// it was released and released once.
@(private = "file")
both_released :: proc(t: ^testing.T, from: int, loc := #caller_location) -> bool {
	if !testing.expect_value(t, release_n, from + 2, loc = loc) {return false}
	store, config := releases[from], releases[from + 1]
	same := store.fd == owner_folders[0] && config.fd == owner_folders[1] && store.live && config.live
	return testing.expect(t, same, "the folders were not released once", loc = loc)
}

// Nothing is closed or released again, by a later release or at shutdown.
@(private = "file")
nothing_again :: proc(t: ^testing.T, n: ^Native, loc := #caller_location) -> bool {
	closes, released := close_calls, release_n
	testing.expect_value(t, release_kept(n), "", loc = loc)
	native_close(n)
	testing.expect_value(t, release_n, released, loc = loc)
	return testing.expect_value(t, close_calls, closes, loc = loc)
}

// A folder that fails to close, the store's or the config's, is reported after
// both were tried, and no number is tried twice.
@(private = "file")
folder_close_reported :: proc(t: ^testing.T, home: string) -> bool {
	defer fail_release, refusal = -1, .None
	// The control, then each folder.
	for failing in -1 ..< 2 {
		n, opened := watched_open(t, home)
		if !opened {return false}
		defer watched_close(t, n)
		store := native_store(n)
		release_n, refusal = 0, .None
		fail_release = failing
		_, problem := store.workflows(store.user, context.temp_allocator)
		testing.expect_value(t, problem, "" if failing < 0 else FOLDERS_UNCLOSED)
		testing.expect_value(t, n.held, Held.None)
		if !both_released(t, 0) || !nothing_again(t, n) {return false}
	}
	// The same when a held owner closes: by itself, and before the next open.
	for failing in 0 ..< 2 {
		n, opened := watched_open(t, home)
		if !opened {return false}
		defer watched_close(t, n)
		store := native_store(n)
		release_n, refusal, fail_release = 0, .Busy, -1
		_, problem := store.workflows(store.user, context.temp_allocator)
		testing.expect_value(t, problem, CLOSE_REFUSED)
		testing.expect_value(t, release_n, 0)
		refusal, fail_release = .None, failing
		if failing == 0 {
			problem = release_kept(n)
		} else {
			_, problem = store.workflows(store.user, context.temp_allocator)
		}
		testing.expect_value(t, problem, FOLDERS_UNCLOSED)
		testing.expect_value(t, n.held, Held.None)
		testing.expect_value(t, n.opens, 1)
		testing.expect_value(t, [2]i32{n.kept.store, n.kept.config}, [2]i32{-1, -1})
		if !both_released(t, 0) || !nothing_again(t, n) {return false}
	}
	return testing.expect_value(t, release_errors, 0)
}

// The exits of an open that found no catalog: the config folder alone, then
// both folders without a catalog in them.
@(private = "file")
partial_open_reported :: proc(t: ^testing.T) -> bool {
	home, made := private_home(t)
	if !made {return false}
	defer fail_release = -1
	areas := [2]approot.Area{.Catalog_Config, .Catalog_Store}
	for area, i in areas {
		fd, status := approot.open(home, area, true)
		if !testing.expect(t, status == .Ready, "no folder") {return false}
		if !testing.expect(t, posix.close(posix.FD(fd)) == .OK) {return false}
		folders := i + 1
		// The control, then each folder that was opened.
		for failing in -1 ..< folders {
			n, opened := watched_open(t, home)
			if !opened {return false}
			defer watched_close(t, n)
			store := native_store(n)
			release_n, fail_release = 0, failing
			closes := close_calls
			found, problem := store.workflows(store.user, context.temp_allocator)
			testing.expect_value(t, problem, "" if failing < 0 else FOLDERS_UNCLOSED)
			testing.expect_value(t, len(found), 0)
			testing.expect_value(t, n.opens, 0)
			testing.expect_value(t, close_calls, closes)
			if !testing.expect_value(t, release_n, folders) {return false}
			for released in releases[:folders] {testing.expect(t, released.live)}
			if folders == 2 {testing.expect(t, releases[0].fd != releases[1].fd)}
			if !nothing_again(t, n) {return false}
		}
	}
	return testing.expect_value(t, release_errors, 0)
}

@(private = "file")
GONE_AND_REFUSED :: "This workflow is no longer registered. The workflow catalog could not be closed. Noko tries again."

// A read that failed and a cleanup that failed after it are both told, and
// nothing is handed out.
@(private = "file")
diagnosis_keeps_both :: proc(t: ^testing.T, home: string) -> bool {
	UNREADABLE :: "The workflow catalog cannot be read."
	BOTH :: "The workflow catalog cannot be read. A workflow catalog folder could not be closed."
	defer fail_release, refusal, probe_answers = -1, .None, {}
	// A probe that fails: alone, then with each of the two folders.
	for failing in -1 ..< 2 {
		n, opened := watched_open(t, home)
		if !opened {return false}
		defer watched_close(t, n)
		n.probe, probe_answers = answered_probe, {.EIO, .EIO}
		store := native_store(n)
		release_n, fail_release, refusal = 0, failing, .None
		found, problem := store.workflows(store.user, context.temp_allocator)
		testing.expect_value(t, problem, UNREADABLE if failing < 0 else BOTH)
		testing.expect_value(t, len(found), 0)
		testing.expect_value(t, n.opens, 0)
		testing.expect_value(t, n.held, Held.None)
		testing.expect_value(t, release_n, 2)
		// Without memory for both, the one that needs an action is told.
		if failing >= 0 {
			release_n = 0
			_, problem = store.workflows(store.user, {procedure = no_memory})
			testing.expect_value(t, problem, FOLDERS_UNCLOSED)
			testing.expect_value(t, release_n, 2)
		}
		fail_release, probe_answers = -1, {}
		_, problem = store.workflows(store.user, context.temp_allocator)
		testing.expect_value(t, problem, "")
		testing.expect_value(t, n.opens, 1)
	}
	// A missing workflow and a catalog that is busy when it closes.
	n, opened := watched_open(t, home)
	if !opened {return false}
	defer watched_close(t, n)
	store := native_store(n)
	release_n, fail_release, refusal = 0, -1, .Busy
	def, problem := store.definition(store.user, "missing", context.temp_allocator)
	testing.expect_value(t, problem, GONE_AND_REFUSED)
	testing.expect_value(t, len(def.bytes), 0)
	if !testing.expect_value(t, n.held, Held.Refused) {return false}
	testing.expect_value(t, release_n, 0)
	fds := [2]i32{n.kept.store, n.kept.config}
	refusal = .None
	testing.expect_value(t, release_kept(n), "")
	testing.expect_value(t, release_n, 2)
	testing.expect(t, released_once(0, fds, n.opens), "the folders were not released once")
	_, problem = store.definition(store.user, "missing", context.temp_allocator)
	testing.expect_value(t, problem, "This workflow is no longer registered.")
	return testing.expect_value(t, release_errors, 0)
}

@(private = "file")
active_head :: proc(o: ^catalog.Owner, id: string, a: mem.Allocator) -> (catalog.Registry_Detail, catalog.Error) {
	return {head = {sequence = 7, active = true}}, .None
}

// A consumed owner whose own descriptors did not close: the fault is told, both
// folders are tried once, nothing read is handed out and nothing is retried.
// Directly after a read, and when a busy owner is closed later, by shutdown's
// release_kept or before the next open.
@(private = "file")
unclean_close_reported :: proc(t: ^testing.T, home: string) -> bool {
	defer fail_release, refusal, unclean = -1, .None, false
	// failing 0: a folder fails too.
	for failing in -1 ..< 1 {
		want := OWNER_UNCLOSED if failing < 0 else BOTH_UNCLOSED
		n, opened := watched_open(t, home)
		if !opened {return false}
		defer watched_close(t, n)
		n.reads.head = active_head
		store := native_store(n)
		release_n, fail_release, refusal, unclean = 0, failing, .None, true
		closes := close_calls
		now, problem := store.activation(store.user, "daily", context.temp_allocator)
		testing.expect_value(t, problem, want)
		testing.expect_value(t, now, Activation{})
		testing.expect_value(t, n.held, Held.None)
		testing.expect_value(t, close_calls, closes + 1)
		if !both_released(t, 0) || !nothing_again(t, n) {return false}
	}
	// The read's own diagnosis stays in front.
	{
		n, opened := watched_open(t, home)
		if !opened {return false}
		defer watched_close(t, n)
		store := native_store(n)
		release_n, fail_release, refusal, unclean = 0, -1, .None, true
		def, problem := store.definition(store.user, "missing", context.temp_allocator)
		testing.expect_value(t, problem, "This workflow is no longer registered. A workflow catalog file could not be closed.")
		testing.expect_value(t, len(def.bytes), 0)
		if !both_released(t, 0) || !nothing_again(t, n) {return false}
	}
	// After Busy.
	for through_read in ([2]bool{false, true}) {
		for failing in -1 ..< 1 {
			want := OWNER_UNCLOSED if failing < 0 else BOTH_UNCLOSED
			n, opened := watched_open(t, home)
			if !opened {return false}
			defer watched_close(t, n)
			store := native_store(n)
			release_n, fail_release, refusal, unclean = 0, -1, .Busy, false
			_, problem := store.workflows(store.user, context.temp_allocator)
			testing.expect_value(t, problem, CLOSE_REFUSED)
			testing.expect_value(t, release_n, 0)
			refusal, fail_release, unclean = .None, failing, true
			closes := close_calls
			if through_read {
				_, problem = store.workflows(store.user, context.temp_allocator)
			} else {
				problem = release_kept(n)
			}
			testing.expect_value(t, problem, want)
			testing.expect_value(t, n.held, Held.None)
			testing.expect_value(t, n.opens, 1)
			testing.expect_value(t, close_calls, closes + 1)
			testing.expect_value(t, [2]i32{n.kept.store, n.kept.config}, [2]i32{-1, -1})
			if !both_released(t, 0) || !nothing_again(t, n) {return false}
		}
	}
	return testing.expect_value(t, release_errors, 0)
}

// One attempt to close the held owner, and nothing opened or released.
@(private = "file")
still_held :: proc(t: ^testing.T, n: ^Native, problem, want: string, closes, released, opens: int, loc := #caller_location) -> bool {
	testing.expect_value(t, problem, want, loc = loc)
	testing.expect_value(t, close_calls, closes + 1, loc = loc)
	testing.expect_value(t, release_n, released, loc = loc)
	testing.expect_value(t, n.opens, opens, loc = loc)
	return testing.expect_value(t, n.held, Held.Refused, loc = loc)
}

// The diagnosis of a refused owner belongs to the read that failed, lives in
// Native and goes with the owner.
@(private = "file")
refusal_is_remembered :: proc(t: ^testing.T, home: string) -> bool {
	defer fail_release, refusal = -1, .None
	n, opened := watched_open(t, home)
	if !opened {return false}
	defer watched_close(t, n)
	store := native_store(n)
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return false}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	release_n, fail_release, refusal = 0, -1, .Busy

	def, problem := store.definition(store.user, "missing", a)
	testing.expect_value(t, problem, GONE_AND_REFUSED)
	testing.expect_value(t, len(def.bytes), 0)
	if !testing.expect_value(t, n.held, Held.Refused) {return false}
	opens := n.opens

	free_all(a)
	closes := close_calls
	def, problem = store.definition(store.user, "missing", a)
	testing.expect_value(t, len(def.bytes), 0)
	if !still_held(t, n, problem, GONE_AND_REFUSED, closes, 0, opens) {return false}

	// Another workflow, another read and the list hear of the close alone.
	closes = close_calls
	_, problem = store.definition(store.user, "other", a)
	if !still_held(t, n, problem, CLOSE_REFUSED, closes, 0, opens) {return false}
	closes = close_calls
	_, problem = store.activation(store.user, "missing", a)
	if !still_held(t, n, problem, CLOSE_REFUSED, closes, 0, opens) {return false}
	closes = close_calls
	_, problem = store.workflows(store.user, a)
	if !still_held(t, n, problem, CLOSE_REFUSED, closes, 0, opens) {return false}
	// Without memory for the copy, the static sentence; the record stays.
	closes = close_calls
	_, problem = store.definition(store.user, "missing", {procedure = no_memory})
	if !still_held(t, n, problem, CLOSE_REFUSED, closes, 0, opens) {return false}
	closes = close_calls
	_, problem = store.definition(store.user, "missing", a)
	if !still_held(t, n, problem, GONE_AND_REFUSED, closes, 0, opens) {return false}

	// Closing forgets it, also when a folder then fails.
	refusal, fail_release = .None, release_n
	testing.expect_value(t, release_kept(n), FOLDERS_UNCLOSED)
	testing.expect_value(t, n.held, Held.None)
	testing.expect_value(t, n.refused.read, Held_Read.None)
	// A new owner refused after a good read leaves nothing to repeat.
	refusal, fail_release = .Busy, -1
	_, problem = store.workflows(store.user, a)
	testing.expect_value(t, problem, CLOSE_REFUSED)
	_, problem = store.definition(store.user, "missing", a)
	testing.expect_value(t, problem, CLOSE_REFUSED)
	refusal = .None
	testing.expect_value(t, release_kept(n), "")

	// A terminal owner forgets it too and is not closed again.
	refusal = .Busy
	_, problem = store.definition(store.user, "missing", a)
	testing.expect_value(t, problem, GONE_AND_REFUSED)
	refusal = .Write_Failed
	_, problem = store.definition(store.user, "missing", a)
	testing.expect_value(t, problem, CLOSE_FAILED)
	testing.expect_value(t, n.held, Held.Terminal)
	testing.expect_value(t, n.refused.read, Held_Read.None)
	closes = close_calls
	released := release_n
	_, problem = store.definition(store.user, "missing", a)
	testing.expect_value(t, problem, CLOSE_FAILED)
	testing.expect_value(t, close_calls, closes)
	testing.expect_value(t, release_n, released)
	// The test gives back what the process would keep.
	refusal = .None
	testing.expect_value(t, catalog.close(&n.kept.owner), catalog.Error.None)
	testing.expect(t, posix.close(posix.FD(n.kept.store)) == .OK)
	testing.expect(t, posix.close(posix.FD(n.kept.config)) == .OK)
	n.held = .None
	testing.expect_value(t, release_errors, 0)
	testing.expect_value(t, closed_without_folders, 0)
	return testing.expect_value(t, n.opens, opens + 2)
}

// A rollback that failed: the catalog reports success, has already released the
// result and has quarantined the owner. The inert results here trap a use: an
// entry longer than its storage, and an allocator that counts releases.
@(private = "file")
dangling_entries: [1]catalog.Page_Entry = {{id_len = 1 << 30, sequence = 7}}
@(private = "file")
dangling_source: [4]u8
@(private = "file")
dangling_releases: int

@(private = "file")
dangling_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	dangling_releases += 1
	return nil, nil
}

@(private = "file")
quarantined_page :: proc(o: ^catalog.Owner, q: catalog.Query, a: mem.Allocator) -> (catalog.Reply, catalog.Error) {
	o.quarantined = true
	return {entries = dangling_entries[:], count = 1, allocator = {procedure = dangling_allocator}}, .None
}

@(private = "file")
quarantined_detail :: proc(o: ^catalog.Owner, id: string, a: mem.Allocator) -> (catalog.Detail, catalog.Error) {
	o.quarantined = true
	return {bytes = dangling_source[:], sequence = 7, active = true, allocator = {procedure = dangling_allocator}}, .None
}

@(private = "file")
quarantined_head :: proc(o: ^catalog.Owner, id: string, a: mem.Allocator) -> (catalog.Registry_Detail, catalog.Error) {
	o.quarantined = true
	return {head = {sequence = 7, active = true}}, .None
}

@(private = "file")
quarantined_absent_head :: proc(o: ^catalog.Owner, id: string, a: mem.Allocator) -> (catalog.Registry_Detail, catalog.Error) {
	o.quarantined = true
	return {}, .Missing
}

// A primary error keeps its own words.
@(private = "file")
quarantined_missing_detail :: proc(o: ^catalog.Owner, id: string, a: mem.Allocator) -> (catalog.Detail, catalog.Error) {
	o.quarantined = true
	return {}, .Missing
}

// One read on each path, with a close that works and one that is busy. Each run
// closes the owner once and each folder once.
@(private = "file")
quarantined_reads_refused :: proc(t: ^testing.T, home: string) -> bool {
	defer refusal = .None
	n, opened := watched_open(t, home)
	if !opened {return false}
	defer watched_close(t, n)
	n.reads = {page = quarantined_page, detail = quarantined_detail, head = quarantined_head}
	store := native_store(n)
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return false}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	dangling_releases, release_n, fail_release = 0, 0, -1
	CANNOT :: "The workflow catalog cannot be read."
	STEPS :: "The steps of this workflow cannot be read."

	for busy in ([2]bool{false, true}) {
		for path in 0 ..< 5 {
			refusal = .Busy if busy else .None
			closes, released, opens := close_calls, release_n, n.opens
			want := CANNOT
			problem: string
			switch path {
			case 0:
				found: []Found
				found, problem = store.workflows(store.user, a)
				testing.expect_value(t, len(found), 0)
			case 1:
				def: Definition
				def, problem = store.definition(store.user, "daily", a)
				want = STEPS
				testing.expect(t, len(def.bytes) == 0 && def.sequence == 0 && !def.active)
			case 2, 3:
				n.reads.head = quarantined_head if path == 2 else quarantined_absent_head
				now: Activation
				now, problem = store.activation(store.user, "daily", a)
				testing.expect_value(t, now, Activation{})
			case 4:
				n.reads.detail = quarantined_missing_detail
				def: Definition
				def, problem = store.definition(store.user, "daily", a)
				want = "This workflow is no longer registered."
				testing.expect_value(t, len(def.bytes), 0)
				n.reads.detail = quarantined_detail
			}
			said := strings.concatenate({want, " ", CLOSE_REFUSED}, context.temp_allocator) or_else ""
			testing.expect_value(t, problem, said if busy else want)
			testing.expect_value(t, dangling_releases, 0)
			testing.expect_value(t, close_calls, closes + 1)
			testing.expect_value(t, n.opens, opens + 1)
			if busy {
				testing.expect_value(t, release_n, released)
				if !testing.expect_value(t, n.held, Held.Refused) {return false}
				refusal = .None
				testing.expect_value(t, release_kept(n), "")
			}
			testing.expect_value(t, n.held, Held.None)
			testing.expect_value(t, release_n, released + 2)
			free_all(a)
		}
	}
	return testing.expect_value(t, release_errors, 0)
}

@(test)
catalog_close_is_held :: proc(t: ^testing.T) {
	home, made := catalog_home(t)
	if !made {return}
	refusal, close_calls, closed_without_folders, release_n = .None, 0, 0, 0
	fail_release, release_errors, unclean = -1, 0, false
	// The last refusal here is for good; no later test on this thread may meet it.
	defer refusal = .None
	if !detail_close_refused(t, home) || !activation_close_refused(t, home) || !shutdown_closes_held(t, home) {return}
	if !folder_close_reported(t, home) || !partial_open_reported(t) {return}
	if !diagnosis_keeps_both(t, home) || !refusal_is_remembered(t, home) {return}
	if !quarantined_reads_refused(t, home) || !unclean_close_reported(t, home) {return}

	n, opened := watched_open(t, home)
	if !opened {return}
	defer watched_close(t, n)
	store := native_store(n)
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	refusal = .Busy
	calls := close_calls

	_, problem := store.workflows(store.user, a)
	testing.expect_value(t, problem, CLOSE_REFUSED)
	testing.expect_value(t, n.held, Held.Refused)
	testing.expect_value(t, n.opens, 1)
	testing.expect(t, is_folder(n.kept.store) && is_folder(n.kept.config))
	// The scratch arena is the reader's to reset; the kept catalog is not in it.
	free_all(a)
	_, problem = store.workflows(store.user, a)
	testing.expect_value(t, problem, CLOSE_REFUSED)
	_, problem = store.definition(store.user, "missing", a)
	testing.expect_value(t, problem, CLOSE_REFUSED)
	_, problem = store.activation(store.user, "missing", a)
	testing.expect_value(t, problem, CLOSE_REFUSED)
	testing.expect_value(t, n.opens, 1)
	testing.expect_value(t, close_calls, calls + 4)

	// Once it closes, the next read opens a new one.
	refusal = .None
	found, after := store.workflows(store.user, a)
	testing.expect_value(t, after, "")
	testing.expect_value(t, len(found), 0)
	testing.expect_value(t, n.held, Held.None)
	testing.expect_value(t, n.opens, 2)

	// The refusal is reported beside the read that failed too.
	refusal = .Busy
	_, problem = store.definition(store.user, "missing", a)
	testing.expect_value(t, problem, GONE_AND_REFUSED)
	testing.expect_value(t, n.opens, 3)
	refusal = .None
	testing.expect_value(t, release_kept(n), "")
	testing.expect_value(t, n.held, Held.None)

	// Any other failure keeps it for good: nothing is closed or opened again,
	// not at shutdown either.
	refusal = .Write_Failed
	_, problem = store.workflows(store.user, a)
	testing.expect_value(t, problem, CLOSE_FAILED)
	testing.expect_value(t, n.held, Held.Terminal)
	testing.expect(t, !store.held(store.user))
	calls = close_calls
	released := release_n
	_, problem = store.workflows(store.user, a)
	testing.expect_value(t, problem, CLOSE_FAILED)
	testing.expect_value(t, release_kept(n), CLOSE_FAILED)
	native_close(n)
	testing.expect_value(t, close_calls, calls)
	testing.expect_value(t, release_n, released)
	testing.expect_value(t, n.opens, 4)
	testing.expect_value(t, n.held, Held.Terminal)
	testing.expect_value(t, closed_without_folders, 0)
	// The test gives back what the process would keep.
	testing.expect_value(t, catalog.close(&n.kept.owner), catalog.Error.None)
	testing.expect(t, posix.close(posix.FD(n.kept.store)) == .OK)
	testing.expect(t, posix.close(posix.FD(n.kept.config)) == .OK)
	n.held = .None
}

// What the two catalog files answer to a probe: .NONE asks the file system.
@(private = "file")
probe_answers: [2]posix.Errno

@(private = "file")
answered_probe :: proc(dir: i32, name: cstring) -> posix.Errno {
	answer := probe_answers[0 if name == "catalog.authority" else 1]
	if answer != .NONE {return answer}
	return probe_entry(dir, name)
}

// The native listing, so that its probes run, and then the one row of the fake.
@(private = "file")
probed_row :: proc(user: rawptr, a: mem.Allocator) -> ([]Found, string) {
	native := native_store((^Native)(user))
	_, problem := native.workflows(user, a)
	if problem != "" {return nil, problem}
	return one_row(user, a)
}

// A probe that fails is no absence: the rows and the graph stay, with a problem,
// until a later read works. Two files that are not there are an empty catalog.
@(test)
probe_errors_keep_rows :: proc(t: ^testing.T) {
	home, made := catalog_home(t)
	if !made {return}
	probe_answers = {}
	// Before any watched open: the owners of this test close.
	refusal = .None
	release_n, fail_release, release_errors = 0, -1, 0
	CANNOT :: "The workflow catalog cannot be read."

	// The store: both folders are released once on every answer.
	{
		cases := [?]struct {
			answers: [2]posix.Errno,
			problem: string,
		}{{{.EIO, .EIO}, CANNOT}, {{.EIO, .ENOENT}, CANNOT}, {{.ENOENT, .EIO}, CANNOT},
			{{.EIO, .NONE}, CANNOT}, {{.ENOENT, .ENOENT}, ""}}
		for c in cases {
			n, opened := watched_open(t, home)
			if !opened {return}
			defer watched_close(t, n)
			n.probe, probe_answers = answered_probe, c.answers
			store := native_store(n)
			release_n = 0
			found, problem := store.workflows(store.user, context.temp_allocator)
			testing.expect_value(t, problem, c.problem)
			testing.expect_value(t, len(found), 0)
			testing.expect_value(t, n.opens, 0)
			testing.expect_value(t, release_n, 2)
		}
	}

	// One file reported absent is not an empty catalog: the pair on disk is
	// opened once, its owner closes over both folders and each is released once.
	for answers in ([2][2]posix.Errno{{.ENOENT, .NONE}, {.NONE, .ENOENT}}) {
		n, opened := watched_open(t, home)
		if !opened {return}
		defer watched_close(t, n)
		n.probe, probe_answers = answered_probe, answers
		store := native_store(n)
		refusal = .None
		release_n, fail_release, release_errors = 0, -1, 0
		closes, bare := close_calls, closed_without_folders
		owner_folders = {-1, -1}
		found, problem := store.workflows(store.user, context.temp_allocator)
		testing.expect_value(t, problem, "")
		testing.expect_value(t, len(found), 0)
		testing.expect_value(t, n.opens, 1)
		testing.expect_value(t, n.held, Held.None)
		testing.expect_value(t, close_calls, closes + 1)
		testing.expect_value(t, closed_without_folders, bare)
		testing.expect_value(t, release_n, 2)
		testing.expect_value(t, release_errors, 0)
		testing.expect(t, owner_folders[0] != owner_folders[1])
		testing.expect(t, released_once(0, owner_folders, 1), "the folders were not released once")
	}

	// The reader keeps what it showed and recovers.
	n, opened := watched_open(t, home)
	if !opened {return}
	defer watched_close(t, n)
	n.probe, probe_answers = answered_probe, {}
	store := quiet_store(n)
	store.workflows, store.definition = probed_row, daily_definition
	r, ready := reader_open(store, context.allocator)
	if !testing.expect(t, ready) {return}
	defer reader_close(r)
	data, ok := settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.workflows) == 1) {return}
	testing.expect_value(t, act(r, VERB_SHOW, data.workflows[0].key), u8(Act_Code.Done))
	data, ok = settle(t, r)
	if !ok || !testing.expect(t, data != nil && len(data.graph.steps) == 1) {return}
	probe_answers = {.EIO, .ENOENT}
	list_stamp += 1
	status, shown := read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	if !testing.expect(t, shown != nil) {return}
	testing.expect_value(t, shown.notes[.Workflows].problem, CANNOT)
	testing.expect_value(t, len(shown.workflows), 1)
	testing.expect_value(t, len(shown.graph.steps), 1)
	probe_answers = {}
	list_stamp += 1
	status, shown = read(r)
	testing.expect_value(t, status, appmodel.Read_Status.Published)
	if !testing.expect(t, shown != nil) {return}
	testing.expect_value(t, shown.notes[.Workflows].problem, "")
	testing.expect_value(t, len(shown.workflows), 1)
}

// Every stored kind has a title, and only a literal is shown as text.
@(test)
each_stored_kind_has_a_title :: proc(t: ^testing.T) {
	for kind in fp.Node_Kind {
		shown := step_kind({kind = kind})
		testing.expectf(t, kind_title(shown) != "", "%v has no title", kind)
		testing.expectf(t, (kind_title(shown) == "Text") == (kind == .Literal), "%v is shown as %s", kind, kind_title(shown))
	}

	source: string : `{
		"format": "noko-plan-2", "id": "readpage", "entryStepId": "start",
		"nodes": [
			{"id": "seed", "kind": "literal", "text": "hi"},
			{"id": "page", "kind": "native", "native": {"op": "public.page", "url": "https://example.org/", "timeoutMs": 1000}}
		],
		"steps": [{"id": "start", "nodeId": "seed"}, {"id": "fetch", "nodeId": "page"}],
		"transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "fetch"}}]
	}`
	kept, scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&kept) == nil) {return}
	defer virtual.arena_destroy(&kept)
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	graph: Graph
	if !testing.expect(t, graph_build(&graph, transmute([]u8)source, virtual.arena_allocator(&kept), virtual.arena_allocator(&scratch))) {return}
	virtual.arena_free_all(&scratch)

	testing.expect_value(t, graph.entry, 0)
	testing.expect_value(t, graph.problem, "")
	testing.expect_value(t, graph.world, flowcanvas.Size{w = 528, h = 144})
	if !testing.expect_value(t, len(graph.edges), 1) {return}
	testing.expect_value(t, graph.edges[0], flowcanvas.Edge{from = 0, to = 1, back = false})
	if !testing.expect_value(t, len(graph.steps), 2) {return}
	start, fetch := graph.steps[0], graph.steps[1]
	testing.expect_value(t, start, Step{name = "start", kind = .Text, part = .Plain, place = {layer = 0, row = 0, x = 40, y = 40}})
	testing.expect_value(t, fetch, Step{name = "fetch", kind = .Native, part = .Plain, place = {layer = 1, row = 0, x = 312, y = 40}})
	testing.expect_value(t, kind_title(start.kind), "Text")
	testing.expect_value(t, kind_title(fetch.kind), "Native")
	media := step_kind({kind = .Media})
	testing.expect_value(t, media, Step_Kind.Media)
	testing.expect_value(t, kind_title(media), "Media")
	for dark in ([2]bool{false, true}) {
		theme := appshell.theme_for(dark)
		testing.expect_value(t, kind_color(&theme, start.kind), theme.emerald)
		testing.expect_value(t, kind_color(&theme, fetch.kind), theme.amber)
		testing.expect_value(t, kind_color(&theme, media), theme.amber)
	}
}

// An arrow at an end of either list brings its row back into view without
// moving the selection, so it has to redraw. 100 rows of 44 in a list 776
// high: the offset of the last row is 4400 - 776 = 3624.
@(private = "file")
arrow_at_an_end_redraws :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	keys: [100]u64
	for &key, i in keys {key = u64(i + 1)}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !publish_rows(t, &r, keys[:], len(keys)) {return}
	if !draw(t, &r) {return}
	for tab in Tab {
		if tab == .Packages {press(&r, 1304, 32)}
		if !draw(t, &r) {return}
		s := state_of(&r)
		for last in ([2]bool{false, true}) {
			code: u16 = window.KEY_DOWN if last else window.KEY_UP
			near := i64(3624 * 64) if last else 0
			far := i64(0) if last else i64(3624 * 64)
			for _ in 0 ..< len(keys) {appshell.shell_key(r.sh, {kind = .Down, key_code = code})}
			appshell.shell_scroll(r.sh, {x = LIST_X, y = 400, dy = 100000 if last else -100000, precise = true})
			if !draw(t, &r) {return}
			testing.expect(t, !r.sh.dirty)
			testing.expect_value(t, s.lists[tab].offset, far)
			selected := s.selected[tab]
			index := len(keys) - 1 if last else 0
			key := keys[index]
			kind := KIND_PACKAGE if tab == .Packages else KIND_WORKFLOW
			label := fmt.tprintf("pkg%04d", index) if tab == .Packages else fmt.tprintf("flow%04d", key)
			testing.expect_value(t, selected, key)
			endpoint_frame(t, &r, kind, key, label, index, far, false)
			appshell.shell_key(r.sh, {kind = .Down, key_code = code})
			testing.expect(t, r.sh.dirty)
			testing.expect_value(t, s.selected[tab], selected)
			testing.expect_value(t, s.lists[tab].offset, near)
			if !draw(t, &r) {return}
			endpoint_frame(t, &r, kind, key, label, index, near, true)
			appshell.shell_key(r.sh, {kind = .Down, key_code = code})
			testing.expect(t, !r.sh.dirty)
		}
	}
}

// Check the committed frame against the viewport, fixture row and expected offset.
@(private = "file")
endpoint_frame :: proc(t: ^testing.T, r: ^Rig, kind: u8, key: u64, text: string, index: int, offset: i64, visible: bool) {
	left, top, right, bottom := f64(200), f64(64), f64(520), f64(840)
	y := top + f64(index * 44) - f64(offset) / 64
	targets := 0
	for command in ui.window_commands(&r.sh.scene) {
		id := u64(command.id)
		if command.kind != .Target || u8(id >> 56) != kind || id & appshell.MAX_TARGET_KEY != key {continue}
		targets += 1
		if !visible {continue}
		rect, clip := command.rect, command.clip.b
		actual := [4]f64{
			max(left, f64(rect.left), f64(clip.x0)),
			max(top, f64(rect.top), f64(clip.y0)),
			min(right, f64(rect.left + rect.width), f64(clip.x1)),
			min(bottom, f64(rect.top + rect.height), f64(clip.y1)),
		}
		testing.expect(t, !command.clip.empty, "endpoint target clip is empty")
		testing.expect_value(t, actual, [4]f64{left, y, right, y + 44})
	}
	testing.expectf(t, targets == (1 if visible else 0), "endpoint %s has %d targets, visible: %v", text, targets, visible)
	if !visible {return}
	testing.expect(t, y == top if index == 0 else y + 44 == bottom)
	labels := 0
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if label.text == text && label.baseline.x == left + 24 && label.baseline.y == y + 27 {labels += 1}
	}
	testing.expectf(t, labels == 1, "endpoint %s row label drawn %d times", text, labels)
}

@(private = "file")
Catalog_Generation_Cut :: enum {Select_Refused, Selection_Stale, Reserve_Refused, Reserve_Stale, Launch_Refused, Ordinary, Settings}

@(private = "file")
Catalog_Generation_Probe :: struct {
	t: ^testing.T, // lifetime: the synchronous test and its Source actions
	stamp: appmodel.Desktop_Stamp,
	home: string,
	cut: Catalog_Generation_Cut,
	request: appmodel.Desktop_Generation_Request,
	stop: ^appservice.Signal,
	ticket: u64,
	existing_runs: int,
	previews, selects, commits, reserves, launches, ordinary, abandons: int,
	in_commit: bool,
}

@(private = "file")
catalog_generation_probe :: proc(user: rawptr) -> ^Catalog_Generation_Probe {
	return (^Catalog_Generation_Probe)((^jobs.Jobs)(user).authority.user)
}

@(private = "file")
catalog_generation_seed :: proc(t: ^testing.T, home: string) -> bool {
	n: Native
	if !testing.expect(t, native_open(&n, home, context.allocator)) {return false}
	defer native_close(&n)
	c: Catalog
	found, problem := catalog_open(&n, &c, .Desktop, "daily", context.allocator)
	if !testing.expect(t, found && problem == "", problem) {return false}
	items := [?]catalog.Change_Item{{id = "daily", bytes = transmute([]u8)string(DAILY)}}
	r, applied := catalog.apply(&c.owner, {principal = "local", author = true}, {0 = 1},
		{intent = .Import, items = items[:], reason = "offline generation test"}, context.allocator)
	closed := catalog_close(&n, &c)
	catalog.release_receipt(&r)
	return testing.expect(t, applied == .None && closed == "")
}

@(private = "file")
catalog_generation_post :: proc(t: ^testing.T, hub: ^appmodel.Hub, state: rawptr, key: appmodel.Desktop_Key,
	stop: ^appservice.Signal, offer: jobs.Offer, ticket: ^u64, from_view := false) -> appmodel.Desktop_State {
	posted: bool
	if from_view {
		posted = true
	} else if offer.start != nil {
		// Settings consumes the offer and starts it with the Settings action's ticket.
		ticket^, posted = appmodel.hub_post(hub, 1, settings.LOCAL_START, offer.view.serial, key.stamp)
	} else {
		ticket^, posted = appmodel.hub_post_desktop(hub, 0, key)
	}
	if !testing.expect(t, posted) {return .None}
	action, queued := appmodel.hub_begin_action(hub)
	if !testing.expect(t, queued && (from_view || action.ticket == ticket^)) {return .None}
	ticket^ = action.ticket
	out: appmodel.Desktop_Outcome
	if offer.start != nil {
		if from_view {
			testing.expect(t, action.section == 1 && action.verb == settings.LOCAL_START && action.key == offer.view.serial && action.selection == key.stamp)
		}
		out = offer.start(offer.user, action.ticket, key, stop)
	} else {
		testing.expect_value(t, action.desktop, key)
		out = SCREEN.source.desktop_act(state, action, stop)
	}
	appmodel.hub_finish_action(hub, action, appmodel.CODE_UNSUPPORTED, out)
	if !from_view {
		model := appmodel.Model{hub = hub}
		_, _ = appmodel.model_outcome(&model)
	}
	return out.state
}

@(private = "file")
catalog_generation_target :: proc(r: ^Rig, kind: u8, key: u64) -> (ui.Rect, bool) {
	for command in ui.window_commands(&r.sh.scene) {
		if command.kind == .Target && u64(command.id) == (u64(kind)<<56 | key) {
			return command.rect, true
		}
	}
	return {}, false
}

@(private = "file")
catalog_generation_click :: proc(t: ^testing.T, r: ^Rig, kind: u8, key: u64) -> bool {
	rect, found := catalog_generation_target(r, kind, key)
	if !testing.expectf(t, found, "missing target %d / %d", kind, key) {return false}
	press(r, f64(rect.left + rect.width/2), f64(rect.top + rect.height/2))
	return true
}

@(private = "file")
catalog_generation_read :: proc(t: ^testing.T, r: ^Rig, state: rawptr, stop: ^appservice.Signal) -> bool {
	for _ in 0..<20 {
		snapshot, draft, begun := appmodel.snapshot_begin(r.hub)
		if !testing.expect(t, begun) {return false}
		problem: appmodel.Problem
		status := SCREEN.source.read(state, false, stop, &draft, &problem)
		appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
		turn(r)
		if status != .More {return testing.expect(t, status == .Published || status == .Unchanged)}
	}
	return testing.expect(t, false, "the private catalog read did not settle")
}

// A real Settings view reads Jobs with offline profile and worker inputs.
@(private = "file")
catalog_generation_settings :: proc(t: ^testing.T, r: ^Rig, runtime: ^appmodel.Desktop_Runtime, home: string, offer: jobs.Offer_View) -> bool {
	store := settings.Store{
		observe = proc(user: rawptr, home: string, out: ^screenprofiles.Observed) {out^ = {state = .Absent}},
		legacy = proc(user: rawptr, home: string) -> bool {return false},
		workers = proc(user: rawptr, home: string, session: ^webhost.Workers_Session) -> (ww.Snapshot, webhost.Workers_Fault) {
			return {}, .Not_Running
		},
	}
	reader, opened := settings.reader_open(store, home, context.allocator)
	if !testing.expect(t, opened) {return false}
	defer settings.reader_close(reader)
	settings.reader_attach_local(reader, {runtime = runtime})
	snapshot, draft, begun := appmodel.snapshot_begin(r.hub)
	if !testing.expect(t, begun) {return false}
	problem: appmodel.Problem
	status := settings.reader_read(reader, false, nil, &draft, &problem)
	appmodel.read_complete(r.hub, 1, snapshot, draft, status, problem)
	if !testing.expect_value(t, status, appmodel.Read_Status.Published) {return false}
	turn(r)
	if !testing.expect(t, appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})) {return false}
	return draw(t, r) && catalog_generation_click(t, r, settings.KIND_LOCAL_START, offer.serial)
}

// Keep these cases in the counted Workflows test. Each action goes through
// the production Source against a real private catalog and runhome.
@(private = "file")
catalog_generation_actions :: proc(t: ^testing.T) {
	home, made := catalog_home(t)
	if !made || !catalog_generation_seed(t, home) {return}
	fd, ready := approot.open(home, .App, true)
	if !testing.expect_value(t, ready, approot.Status.Ready) {return}
	pin, pinned := fd_pin(fd)
	closed := posix.close(posix.FD(fd)) == .OK
	if !testing.expect(t, pinned && closed) {return}
	stop: appservice.Signal
	p := Catalog_Generation_Probe{t = t, home = home, stop = &stop,
		stamp = {owner = {0 = 1}, root = pin, profile_n = 7, selection_generation = 1, member_generation = 1}}
	copy(p.stamp.profile[:], "default")
	observe :: proc(user: rawptr) -> appmodel.Desktop_Stamp {return (^Catalog_Generation_Probe)(user).stamp}
	registry := jobs.Jobs{ready = true, authority = {user = &p, observe = observe}}
	runtime := appmodel.Desktop_Runtime{owner = &p, jobs = &registry, observe = observe, managed = true,
		selection = proc(user: rawptr, stamp: appmodel.Desktop_Stamp, ctx: rawptr, commit: appmodel.Desktop_Commit) -> bool {
			p := (^Catalog_Generation_Probe)(user)
			p.commits += 1
			p.in_commit = true
			defer p.in_commit = false
			return stamp == p.stamp && commit(ctx)
		},
		managed_preflight = proc(user: rawptr, stamp: appmodel.Desktop_Stamp, stop: ^appservice.Signal) -> bool {
			p := catalog_generation_probe(user)
			p.previews += 1
			return !p.in_commit && stamp == p.stamp && stop == p.stop
		},
		managed_select = proc(user: rawptr, mode: appmodel.Desktop_Mode, stamp: appmodel.Desktop_Stamp, stop: ^appservice.Signal) -> (appmodel.Desktop_Generation_Request, bool) {
			p := catalog_generation_probe(user)
			p.selects += 1
			testing.expect(p.t, !p.in_commit && p.commits == 0 && mode == .Catalog_Run && stamp == p.stamp && stop == p.stop)
			if p.cut == .Selection_Stale {p.stamp.selection_generation += 1}
			return p.request, p.cut != .Select_Refused
		},
		managed_before_reserve = proc(user: rawptr, request: appmodel.Desktop_Generation_Request, stop: ^appservice.Signal) -> bool {
			p := catalog_generation_probe(user)
			runs, read := runhome.numbers(p.home, context.allocator)
			defer delete(runs)
			p.reserves += 1
			testing.expect(p.t, !p.in_commit && p.commits == 1 && request == p.request && stop == p.stop)
			testing.expect(p.t, read.reason == .None && len(runs) == p.existing_runs)
			if p.cut == .Reserve_Stale {p.stamp.selection_generation += 1}
			return p.cut != .Reserve_Refused
		},
		managed_launch = proc(user: rawptr, admission: appmodel.Desktop_Admission, request: appmodel.Desktop_Generation_Request, stop: ^appservice.Signal) -> appmodel.Desktop_Outcome {
			p := catalog_generation_probe(user)
			p.launches += 1
			testing.expect(p.t, !p.in_commit && p.reserves == 1 && request == p.request && stop == p.stop &&
				admission.ticket == p.ticket && admission.key.stamp == p.stamp && admission.choice.mode == .Catalog_Run &&
				admission.choice.operation != {} && admission.default_root.inode != 0 &&
				is_folder(admission.catalog_store_fd) && is_folder(admission.catalog_config_fd))
			return {state = .Pending if p.cut == .Settings else .Refused}
		},
		managed_abandon = proc(user: rawptr, request: appmodel.Desktop_Generation_Request) {
			p := catalog_generation_probe(user)
			p.abandons += 1
			testing.expect(p.t, !p.in_commit && request == p.request)
		},
	}
	hub, made_hub := appmodel.hub_create({home = home, desktop = &runtime}, {SCREEN.source, settings.SCREEN.source}, context.allocator)
	if !testing.expect(t, made_hub) {return}
	defer appmodel.hub_destroy(hub)
	state, opened := SCREEN.source.open(hub.env, context.allocator)
	if !testing.expect(t, opened) {return}
	defer SCREEN.source.close(state)
	hub.worker_selection = p.stamp
	snapshot, draft, begun := appmodel.snapshot_begin(hub)
	if !testing.expect(t, begun) {return}
	problem: appmodel.Problem
	status := SCREEN.source.read(state, false, &stop, &draft, &problem)
	appmodel.read_complete(hub, 0, snapshot, draft, status, problem)
	s := (^Source_State)(state)
	target := key_of(s.reader, 'w', "daily")
	// A managed runtime refuses authorization if any callback disappears,
	// including one unused by the authorization itself.
	key := appmodel.Desktop_Key{stamp = p.stamp, section_generation = 1, target = target,
		expected_revision = 1, verb = u8(Desktop_Verb.Preview_Run)}
	if !testing.expect_value(t, catalog_generation_post(t, hub, state, key, &stop, {}, &p.ticket), appmodel.Desktop_State.Pending) {return}
	preflight := runtime.managed_preflight
	runtime.managed_preflight = nil
	key.verb = u8(Desktop_Verb.Authorize)
	testing.expect_value(t, catalog_generation_post(t, hub, state, key, &stop, {}, &p.ticket), appmodel.Desktop_State.Refused)
	testing.expect(t, p.selects == 0 && s.desktop.choice == {} && jobs.offer_snapshot(&registry, p.stamp).serial == 0)
	runtime.managed_preflight = preflight

	reservations := 0
	cases := [?]struct {
		cut: Catalog_Generation_Cut,
		want: appmodel.Desktop_State,
		counts: [5]int, // select, selection commit, before_reserve, managed launch, abandon
	}{
		{.Select_Refused, .Refused, {1, 0, 0, 0, 1}},
		{.Selection_Stale, .Stale, {1, 1, 0, 0, 1}},
		{.Reserve_Refused, .Refused, {1, 1, 1, 0, 1}},
		{.Reserve_Stale, .Stale, {1, 1, 1, 0, 1}},
		{.Ordinary, .Refused, {0, 1, 0, 0, 0}},
		{.Launch_Refused, .Refused, {1, 1, 1, 1, 1}},
		{.Settings, .Pending, {1, 1, 1, 1, 1}},
	}
	for c, i in cases {
		p.cut = c.cut
		p.existing_runs = reservations
		p.request = {session = {0 = 42}, serial = u64(i+1)}
		p.previews, p.selects, p.commits, p.reserves, p.launches, p.abandons = 0, 0, 0, 0, 0, 0
		runtime.managed = c.cut != .Ordinary
		runtime.launch = proc(user: rawptr, admission: appmodel.Desktop_Admission, stop: ^appservice.Signal) -> appmodel.Desktop_Outcome {
			p := catalog_generation_probe(user)
			p.ordinary += 1
			testing.expect(p.t, p.cut == .Ordinary && !p.in_commit && admission.ticket == p.ticket && stop == p.stop)
			return {state = .Refused}
		}
		key.stamp, key.section_generation, key.verb = p.stamp, u64(i+2), u8(Desktop_Verb.Preview_Run)
		from_view := c.cut == .Settings
		view_rig: Rig
		defer if view_rig.sh != nil {appshell.shell_destroy(view_rig.sh)}
		if from_view {
			desk := appshell.Desk{
				config = {title = "Noko", width = 1380, height = 840},
				pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
				author_panel = proc(user: rawptr, panel: appshell.Author_Panel, a: mem.Allocator) -> (string, bool) {
					return "", panel.title == "Review local workflow launch" && panel.accept == "Authorize launch once"
				},
			}
			sh, shell_created := appshell.shell_create({SCREEN, settings.SCREEN}, hub, desk, context.allocator)
			if !testing.expect(t, shell_created) {return}
			view_rig = {hub = hub, sh = sh}
			hub.worker_selection = p.stamp
			if !catalog_generation_read(t, &view_rig, state, &stop) || !draw(t, &view_rig) ||
			   !catalog_generation_click(t, &view_rig, KIND_WORKFLOW, target) {return}
			show, queued := appmodel.hub_begin_action(hub)
			if !testing.expect(t, queued && show.verb == VERB_SHOW) {return}
			appmodel.hub_finish_action(hub, show, SCREEN.source.act(state, show, &stop))
			if !catalog_generation_read(t, &view_rig, state, &stop) || !draw(t, &view_rig) ||
			   !catalog_generation_click(t, &view_rig, KIND_DESKTOP, u64(Desktop_Control.Open)) {return}
			// Continue the same source cursor after driving the earlier cases directly.
			state_of(&view_rig).catalog.generation = key.section_generation - 1
			ordinary, before_reserve := runtime.launch, runtime.managed_before_reserve
			wiring := [?]struct {managed, complete, ordinary, want: bool}{
				{true, false, true, false},
				{false, true, true, true},
				{false, true, false, false},
				{true, true, false, true},
			}
			for mode, wiring_index in wiring {
				runtime.managed = mode.managed
				runtime.managed_before_reserve = before_reserve if mode.complete else nil
				runtime.launch = ordinary if mode.ordinary else nil
				sh.dirty = true
				if !draw(t, &view_rig) {return}
				_, has_run := catalog_generation_target(&view_rig, KIND_DESKTOP, u64(Desktop_Control.Preview_Run))
				testing.expectf(t, has_run == mode.want, "Workflows launch readiness case %d", wiring_index)
				_, has_back := catalog_generation_target(&view_rig, KIND_DESKTOP, u64(Desktop_Control.Back))
				testing.expect(t, has_back)
			}
			if !catalog_generation_click(t, &view_rig, KIND_DESKTOP, u64(Desktop_Control.Preview_Run)) {return}
		}
		if !testing.expect_value(t, catalog_generation_post(t, hub, state, key, &stop, {}, &p.ticket, from_view), appmodel.Desktop_State.Pending) {return}
		testing.expect_value(t, p.previews, 1 if runtime.managed else 0)
		key.verb = u8(Desktop_Verb.Authorize)
		offer: jobs.Offer
		if c.cut == .Settings {
			view := jobs.offer_snapshot(&registry, key.stamp)
			if !testing.expect(t, view.serial != 0 && view.key == key && p.launches == 0) {return}
			turn(&view_rig)
			if !catalog_generation_read(t, &view_rig, state, &stop) || !draw(t, &view_rig) {return}
			_, has_authorize := catalog_generation_target(&view_rig, KIND_DESKTOP, u64(Desktop_Control.Authorize))
			if !testing.expect(t, has_authorize && p.launches == 0) {return}
			abandon := runtime.managed_abandon
			runtime.managed_abandon = nil
			if !catalog_generation_click(t, &view_rig, KIND_DESKTOP, u64(Desktop_Control.Authorize)) {return}
			testing.expect_value(t, hub.queued, 0)
			view_rig.sh.dirty = true
			if !draw(t, &view_rig) {return}
			_, has_authorize = catalog_generation_target(&view_rig, KIND_DESKTOP, u64(Desktop_Control.Authorize))
			_, has_discard := catalog_generation_target(&view_rig, KIND_DESKTOP, u64(Desktop_Control.Discard))
			testing.expect(t, !has_authorize && has_discard)
			runtime.managed_abandon = abandon
			if !catalog_generation_settings(t, &view_rig, &runtime, home, view) {return}
			taken: bool
			offer, taken = jobs.offer_take(&registry, view.serial, key)
			if !testing.expect(t, taken) {return}
		}
		out := catalog_generation_post(t, hub, state, key, &stop, offer, &p.ticket, from_view)
		if from_view {turn(&view_rig)}
		testing.expect_value(t, out, c.want)
		testing.expect_value(t, [5]int{p.selects, p.commits, p.reserves, p.launches, p.abandons}, c.counts)
		testing.expect(t, s.desktop.choice == {} && s.desktop.grant == nil && s.desktop.offer == 0)
		if key.stamp == p.stamp {
			testing.expect_value(t, catalog_generation_post(t, hub, state, key, &stop, offer, &p.ticket), appmodel.Desktop_State.Stale)
		} else {
			_, posted := appmodel.hub_post_desktop(hub, 0, key)
			testing.expect(t, !posted)
		}
		if c.cut == .Ordinary || p.launches > 0 {reservations += 1}
		runs, read := runhome.numbers(home, context.allocator)
		testing.expect(t, read.reason == .None && len(runs) == reservations)
		delete(runs)
	}
	testing.expect_value(t, p.ordinary, 1)
}
