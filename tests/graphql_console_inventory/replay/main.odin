package main

// ITF replay of inventory.qnt through the public decisions of consoleview.
// Trace text is untrusted and is decoded to bounded integers and closed names
// before it reaches production code.
//
// A mutant build adds -define:CI_MUTANT=NAME and swaps one decision. The
// mutants are drop_scope, take_one, page_before_filter, accept_duplicate,
// stale_completion and erase_alias.

import "core:mem"
import "core:os"
import cv "../../../odin/consoleview"
import q "../../../vendor/raven/quint-odin"

MUTANT :: #config(CI_MUTANT, "")

ROW_VARS := [?]string{"op", "inA", "inB", "st"}
ST_VARS := [?]string{
	"accepted", "published", "revision", "publishedKeys", "retired", "captured", "capBase", "capRevision", "capKeys",
	"pageRows", "hasMore", "foundKey", "runOrder", "commits", "grantCode", "imageCode",
	"ownerCode", "memberCode",
}
OPS := [?]string{"init", "grant", "image", "load", "finish", "supersede", "page", "detail", "overview", "retire", "owners", "members"}
KEYS := [?]string{"a", "b", "c", "d"}

MAX_ROWS :: 4

Action :: struct {
	op:   string,
	a, b: int,
}

Rows :: struct {
	n: int,
	v: [MAX_ROWS]int,
}

View :: struct {
	accepted, published, retired, captured, has_more: bool,
	revision, found, commits:                         int,
	keys, page, runs:                                 Rows,
}

Slot :: struct {
	definitions: [MAX_ROWS]cv.Definition,
	metadata:    [MAX_ROWS]cv.Metadata,
	bindings:    [MAX_ROWS]cv.Binding,
}

State :: struct {
	view:        View,
	publication: cv.Publication,
	slots:       [2]Slot,
	current:     int,
	candidate:   cv.Candidate,
	ticket:      cv.Ticket,
	grant_code:  int,
	image_code:  int,
	owner_code:  int,
	member_code: int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi { return 0, fault("integer outside the model alphabet") }
	return x, nil
}

rows_of :: proc(v: q.Value) -> (out: Rows, err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	if len(list) > MAX_ROWS { return {}, fault("list too long") }
	for item, i in list { out.v[i] = ranged(item, 0, 9) or_return }
	out.n = len(list)
	return out, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, ROW_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "op")) or_return
	for known in OPS {
		if known == name { out.op = known }
	}
	if out.op == "" { return {}, fault("unknown name") }
	out.a = ranged(q.field_value(row, "inA"), -1, 9) or_return
	out.b = ranged(q.field_value(row, "inB"), 0, 9) or_return
	return out, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: View, err: q.Decode_Error) {
	q.require_exact_fields(row, ROW_VARS[:]) or_return
	s := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(s, ST_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(s, "accepted")) or_return
	r.published = q.expect_bool(q.field_value(s, "published")) or_return
	r.retired = q.expect_bool(q.field_value(s, "retired")) or_return
	r.captured = q.expect_bool(q.field_value(s, "captured")) or_return
	r.has_more = q.expect_bool(q.field_value(s, "hasMore")) or_return
	r.revision = ranged(q.field_value(s, "revision"), 0, 9) or_return
	r.found = ranged(q.field_value(s, "foundKey"), -1, 9) or_return
	r.commits = ranged(q.field_value(s, "commits"), 0, 1000) or_return
	r.keys = rows_of(q.field_value(s, "publishedKeys")) or_return
	r.page = rows_of(q.field_value(s, "pageRows")) or_return
	r.runs = rows_of(q.field_value(s, "runOrder")) or_return
	return r, nil
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" { return false }
	s^ = {}
	s.view.accepted, s.view.found = true, -1
	return true
}

GRANT_ONE := [2]string{"b", "d"}
GRANT_TWO := [3]string{"a", "b", "c"}

grant_of :: proc(code: int) -> []string {
	when MUTANT == "drop_scope" {
		return KEYS[:]
	} else {
		switch code {
		case 1: return GRANT_ONE[:]
		case 2: return GRANT_TWO[:]
		}
		return nil
	}
}

image_of :: proc(code: int) -> []string {
	@(static) one := [2]string{"a", "b"}
	@(static) two := [4]string{"a", "b", "c", "d"}
	@(static) three := [3]string{"b", "b", "c"}
	@(static) four := [3]string{"a", "c", "d"}
	switch code {
	case 1: return one[:]
	case 2: return two[:]
	case 3: return three[:]
	case 4: return four[:]
	}
	return nil
}

key_index :: proc(key: string) -> int {
	for known, i in KEYS {
		if known == key { return i }
	}
	return -1
}

rows_from :: proc(definitions: []cv.Definition) -> (out: Rows) {
	for d, i in definitions { out.v[i] = key_index(d.id) }
	out.n = len(definitions)
	return
}

load :: proc(s: ^State, revision: int) -> bool {
	if s.view.retired || s.view.captured { return false }
	image := image_of(s.image_code)
	visible: [MAX_ROWS]int
	n, ok := cv.select_visible(image, grant_of(s.grant_code), visible[:])
	when MUTANT == "accept_duplicate" {
		if !ok {
			n, ok = 1, true
			visible[0] = 0
		}
	}
	if !ok { return false }
	when MUTANT == "take_one" { n = min(n, 1) }
	slot := &s.slots[1 - s.current]
	slot^ = {}
	for i in 0 ..< n { slot.definitions[i] = {id = image[visible[i]], workflow_id = "w"} }
	// Membership is decoded apart from the stored rows, as the host reply is.
	members, picked, m := image, visible, n
	if s.member_code != 0 {
		members = image_of(s.member_code)
		m, ok = cv.select_visible(members, grant_of(s.grant_code), picked[:])
		if !ok { return false }
	}
	for i in 0 ..< m {
		id := members[picked[i]]
		owner := uintptr(1) if s.owner_code == 1 else uintptr(i + 1)
		when MUTANT == "erase_alias" { owner = uintptr(i + 1) }
		slot.metadata[i] = {id = id}
		slot.bindings[i] = {key = id, bound_to = id, owner = owner}
	}
	s.candidate = {profile = "p", revision = i64(revision), definitions = slot.definitions[:n], metadata = slot.metadata[:m], controllers = slot.bindings[:m]}
	if !cv.candidate_valid(s.candidate, "p") { return false }
	if !cv.revision_admits(s.publication.published, s.publication.value.revision, i64(revision), true) { return false }
	s.ticket = {generation = 1, ordinal = 1, revision = s.publication.value.revision}
	s.view.captured = true
	return true
}

finish :: proc(s: ^State) -> bool {
	if !s.view.captured { return false }
	s.view.captured = false
	current := cv.Ticket{generation = 1, ordinal = 1, revision = s.publication.value.revision}
	released := cv.release_ok(s.ticket, current, true, s.view.retired)
	when MUTANT == "stale_completion" { released = true }
	if !released || cv.publish(&s.publication, s.candidate, "p") != .Ok { return false }
	s.current = 1 - s.current
	s.view.commits += 1
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	v := &s.view
	switch a.op {
	case "grant":
		v.accepted = !s.publication.published && !v.captured
		if v.accepted { s.grant_code = a.a }
	case "image":
		s.image_code, v.accepted = a.a, true
	case "owners":
		s.owner_code, v.accepted = a.a, true
	case "members":
		s.member_code, v.accepted = a.a, true
	case "load":
		v.accepted = load(s, a.a)
	case "finish":
		v.accepted = finish(s)
	case "supersede":
		v.accepted = !v.retired && i64(a.a) > s.publication.value.revision
		if v.accepted {
			// The same content under a higher revision.
			next := s.publication.value
			next.profile = "p"
			next.revision = i64(a.a)
			v.accepted = cv.publish(&s.publication, next, "p") == .Ok
		}
	case "page":
		v.accepted = !v.retired && s.publication.published && cv.page_limit_ok(i64(a.b))
		if !v.accepted { break }
		keys: [MAX_ROWS]string
		for d, i in s.publication.value.definitions { keys[i] = d.id }
		ordered := keys[:len(s.publication.value.definitions)]
		// The mutant slices the unfiltered image and filters afterwards.
		when MUTANT == "page_before_filter" { ordered = image_of(s.image_code) }
		after := "" if a.a < 0 else KEYS[a.a]
		from, to, more := cv.page_bounds(ordered, after, a.a >= 0, a.b)
		v.page = {}
		for key in ordered[from:to] {
			if _, found := cv.find(&s.publication, key); found {
				v.page.v[v.page.n] = key_index(key)
				v.page.n += 1
			}
		}
		v.has_more = more
	case "detail":
		v.accepted = !v.retired && s.publication.published
		if v.accepted {
			_, found := cv.find(&s.publication, KEYS[a.a])
			v.found = a.a if found else -1
		}
	case "overview":
		store: [3]u64
		count := 0
		if a.a == 1 { store, count = {2, 9, 1}, 3 }
		if a.a == 2 { store, count = {4, 4, 0}, 2 }
		sessions := store[:count]
		order: [MAX_ROWS]int
		ordered := cv.order_sessions(sessions, order[:len(sessions)])
		v.accepted = !v.retired && s.publication.published && ordered
		if v.accepted {
			v.runs = {}
			for index in order[:len(sessions)] {
				v.runs.v[v.runs.n] = int(sessions[index])
				v.runs.n += 1
			}
		}
	case "retire":
		v.retired, v.accepted = true, true
	case:
		return false
	}
	v.published = s.publication.published
	v.revision = int(s.publication.value.revision)
	v.keys = rows_from(s.publication.value.definitions)
	return true
}

compare :: proc(s: ^State, e: View, diffs: ^[dynamic]q.Field_Diff) -> bool {
	v := s.view
	ok := q.check_field(diffs, "accepted", e.accepted, v.accepted)
	ok = q.check_field(diffs, "published", e.published, v.published) && ok
	ok = q.check_field(diffs, "revision", e.revision, v.revision) && ok
	ok = q.check_field(diffs, "publishedKeys", e.keys, v.keys) && ok
	ok = q.check_field(diffs, "retired", e.retired, v.retired) && ok
	ok = q.check_field(diffs, "captured", e.captured, v.captured) && ok
	ok = q.check_field(diffs, "pageRows", e.page, v.page) && ok
	ok = q.check_field(diffs, "hasMore", e.has_more, v.has_more) && ok
	ok = q.check_field(diffs, "foundKey", e.found, v.found) && ok
	ok = q.check_field(diffs, "runOrder", e.runs, v.runs) && ok
	ok = q.check_field(diffs, "commits", e.commits, v.commits) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, View, Action){
		name            = "consoleinventory",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
