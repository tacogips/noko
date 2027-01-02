#+test
package workdeliverables

import wb "../workboard"
import "core:fmt"
import "core:strings"
import "core:testing"

REPO_OK :: `{"kind":"repository","repository":{"root":"/r","remote":"origin","branch":"main","baseRevision":"abc","dirtyPaths":[],"state":{"kind":"published"},"headCommit":"def"}}`
DOC_OK :: `{"kind":"document","document":{"store":"docs","ids":[],"producedByStepIds":["s1"]}}`
LOCAL_OK :: `{"kind":"localOnly","localOnly":{"kind":"scratch","path":"/tmp/x"}}`
SHA :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(private)
expect_meta :: proc(t: ^testing.T, text: string, want: Reason, loc := #caller_location) {
	m, why := meta_decode(transmute([]u8)text, context.allocator)
	testing.expect_value(t, why, want, loc)
	if why == .None {meta_release(&m, context.allocator)}
}

@(private)
bundle :: proc(files: int, each_bytes: u64, written := "2024-02-29T10:20:30.5+05:30", sha := SHA) -> string {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, `{"kind":"artifactBundle","artifactBundle":{"files":[`)
	for i in 0 ..< files {
		if i > 0 {strings.write_byte(&b, ',')}
		strings.write_byte(&b, '{')
		fmt.sbprintf(&b, `"path":"f%d","sha256":"%s","bytes":%d`, i, sha, each_bytes)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `],"location":{`)
	fmt.sbprintf(&b, `"kind":"gitRef","locator":"refs/x","digest":"d","writtenAt":"%s"`, written)
	strings.write_string(&b, "}}}")
	return strings.clone(strings.to_string(b), context.temp_allocator)
}

@(test)
accepts_each_kind_and_keeps_empty_arrays :: proc(t: ^testing.T) {
	expect_meta(t, REPO_OK, .None)
	expect_meta(t, DOC_OK, .None)
	expect_meta(t, LOCAL_OK, .None)
	expect_meta(t, `{"kind":"localOnly","localOnly":{"kind":"k","path":"p","bytes":18446744073709551615}}`, .None)
	expect_meta(t, bundle(0, 0), .None)
	expect_meta(t, bundle(1, 10, "2024-12-31T23:59:59Z"), .None)
	expect_meta(t, `{"kind":"repository","repository":{"root":"/r","remote":"o","branch":"b","baseRevision":"r","dirtyPaths":["a"],"state":{"kind":"unpublished","lastKnown":"x"},"headCommit":null}}`, .None)
}

@(test)
rejects_malformed_closed_unions :: proc(t: ^testing.T) {
	bad := [?]string {
		``,
		`[]`,
		`{"kind":"repository"}`,
		`{"kind":"unknown","unknown":{}}`,
		`{"kind":"repository","document":{"store":"s","ids":[],"producedByStepIds":[]}}`,
		`{"kind":"document","document":{"store":"s","ids":[],"producedByStepIds":[]},"extra":1}`,
		`{"kind":"document","document":{"store":"s","ids":[],"producedByStepIds":[],"extra":1}}`,
		`{"kind":"document","kind":"document","document":{"store":"s","ids":[],"producedByStepIds":[]}}`,
		`{"kind":"document","document":{"store":"  ","ids":[],"producedByStepIds":[]}}`,
		`{"kind":"document","document":{"store":"s","ids":[" "],"producedByStepIds":[]}}`,
		`{"kind":"document","document":{"store":"s","ids":[1],"producedByStepIds":[]}}`,
		`{"kind":"document","document":{"store":"s","ids":[],"producedByStepIds":[],"instance":""}}`,
		`{"kind":"document","document":{"store":"s","ids":[],"producedByStepIds":[],"instance":""}}x`,
		`{"kind":"document","document":{"store":null,"ids":[],"producedByStepIds":[]}}`,
		`{"kind":"document","document":{"store":"s","ids":[],"producedByStepIds":[],"instance":true}}`,
		`{"kind":"repository","repository":{"root":"/r","remote":"o","branch":"b","baseRevision":"r","dirtyPaths":[],"state":{"kind":"checkpointFailed"}}}`,
		`{"kind":"repository","repository":{"root":"/r","remote":"o","branch":"b","baseRevision":"r","dirtyPaths":[],"state":{"kind":"published","reason":"x"}}}`,
		`{"kind":"repository","repository":{"root":"/r","remote":"o","branch":"b","baseRevision":"r","dirtyPaths":[],"state":{"kind":"sink"}}}`,
		`{"kind":"repository","repository":{"root":"/r","remote":"o","branch":"b","baseRevision":"r","dirtyPaths":[],"state":{"kind":"published"},"headCommit":""}}`,
		`{"kind":"localOnly","localOnly":{"kind":"k","path":"p","bytes":-1}}`,
		`{"kind":"localOnly","localOnly":{"kind":"k","path":"p","bytes":1.5}}`,
		`{"kind":"localOnly","localOnly":{"kind":"k","path":"p","bytes":18446744073709551616}}`,
		`{"kind":"localOnly","localOnly":{"kind":"k","path":"p","bytes":01}}`,
		`{"kind":"localOnly","localOnly":{"kind":"k","path":"\ud800"}}`,
	}
	for text in bad {
		m, why := meta_decode(transmute([]u8)text, context.allocator)
		testing.expect(t, why != .None, text)
		if why == .None {meta_release(&m, context.allocator)}
	}
}

@(test)
bundle_limits_dates_and_hashes :: proc(t: ^testing.T) {
	expect_meta(t, bundle(16, 32768), .None)
	expect_meta(t, bundle(17, 1), .Limit)
	expect_meta(t, bundle(1, MAX_BUNDLE_BYTES), .None)
	expect_meta(t, bundle(1, MAX_BUNDLE_BYTES + 1), .Limit)
	expect_meta(t, bundle(2, MAX_BUNDLE_BYTES / 2 + 1), .Limit)
	expect_meta(t, bundle(1, 1, sha = "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef"), .Invalid)
	expect_meta(t, bundle(1, 1, sha = "abc"), .Invalid)
	expect_meta(t, bundle(1, 1, "2023-02-29T00:00:00Z"), .Invalid)
	expect_meta(t, bundle(1, 1, "2024-13-01T00:00:00Z"), .Invalid)
	expect_meta(t, bundle(1, 1, "2024-01-01T24:00:00Z"), .Invalid)
	expect_meta(t, bundle(1, 1, "2024-01-01T00:00:00"), .Invalid)
	expect_meta(t, bundle(1, 1, "2024-01-01T00:00:00+0530"), .Invalid)
	expect_meta(t, bundle(1, 1, "2024-01-01 00:00:00Z"), .Invalid)
	expect_meta(t, bundle(1, 1, "2100-02-29T00:00:00Z"), .Invalid)
	expect_meta(t, bundle(1, 1, "2000-02-29T00:00:00Z"), .None)
	text := strings.concatenate({`{"kind":"artifactBundle","artifactBundle":{"files":[],"location":{"kind":"ftp","locator":"l","digest":"d","writtenAt":"2024-01-01T00:00:00Z"}}}`}, context.temp_allocator)
	expect_meta(t, text, .Invalid)
}

@(test)
nesting_and_entry_bounds :: proc(t: ^testing.T) {
	deep := strings.concatenate({`{"kind":"document","document":{"store":"s","ids":`, strings.repeat("[", 20, context.temp_allocator), strings.repeat("]", 20, context.temp_allocator), `,"producedByStepIds":[]}}`}, context.temp_allocator)
	expect_meta(t, deep, .Limit)
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, `{"kind":"document","document":{"store":"s","ids":[`)
	for i in 0 ..< MAX_ENTRIES + 1 {
		if i > 0 {strings.write_byte(&b, ',')}
		strings.write_string(&b, `"x"`)
	}
	strings.write_string(&b, `],"producedByStepIds":[]}}`)
	expect_meta(t, strings.to_string(b), .Limit)
}

@(test)
canonical_form_is_sorted_null_free_and_idempotent :: proc(t: ^testing.T) {
	text := `{"repository":{"state":{"kind":"unpublished","lastKnown":null},"headCommit":null,"dirtyPaths":["aA"],"baseRevision":"r","branch":"b","remote":"o","root":"/r"},"kind":"repository"}`
	m, why := meta_decode(transmute([]u8)text, context.allocator)
	testing.expect_value(t, why, Reason.None)
	defer meta_release(&m, context.allocator)
	want := `{"kind":"repository","repository":{"baseRevision":"r","branch":"b","dirtyPaths":["aA"],"remote":"o","root":"/r","state":{"kind":"unpublished"}}}`
	testing.expect_value(t, string(m.canonical), want)
	again, why2 := meta_decode(m.canonical, context.allocator)
	testing.expect_value(t, why2, Reason.None)
	defer meta_release(&again, context.allocator)
	testing.expect_value(t, string(again.canonical), want)
	testing.expect_value(t, m.kind, Kind.Repository)
}

@(test)
checkpoint_failures_are_ored_after_every_element_is_checked :: proc(t: ^testing.T) {
	failed := `{"kind":"repository","repository":{"root":"/r","remote":"o","branch":"b","baseRevision":"r","dirtyPaths":[],"state":{"kind":"checkpointFailed","reason":"disk"}}}`
	items := [][]u8{transmute([]u8)string(REPO_OK), transmute([]u8)failed, transmute([]u8)string(DOC_OK)}
	any_failed, why := validate_all(items, context.allocator)
	testing.expect_value(t, why, Reason.None)
	testing.expect(t, any_failed)
	items2 := [][]u8{transmute([]u8)string(REPO_OK), transmute([]u8)string(DOC_OK)}
	any_failed, why = validate_all(items2, context.allocator)
	testing.expect(t, why == .None && !any_failed)
	// A flagged element followed by a malformed one still fails the whole set.
	items3 := [][]u8{transmute([]u8)failed, transmute([]u8)string(`{"kind":"document"}`)}
	_, why = validate_all(items3, context.allocator)
	testing.expect_value(t, why, Reason.Invalid)
}

@(private)
refs_text :: proc(refs: []Ref) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in refs {
		inst, has := r.instance.?
		fmt.sbprintf(&b, "%s|%s|%s|%s|%v;", r.store, has ? "i" : "-", has ? inst : "", r.id, r.local_only)
	}
	return strings.to_string(b)
}

@(test)
projection_is_sorted_deduplicated_and_inert :: proc(t: ^testing.T) {
	output := `{"id":"b","ids":["z","","a"," ","a"],"inst":"","other":"o","key":"k1","num":3}`
	decls := []Declaration {
		{store = "kaiba/skip", instance_field = "inst", id_fields = {"id"}},
		{store = "s2", instance_field = "inst", id_fields = {"ids", "id", "missing"}},
		{store = "s1", id_fields = {"id", "num"}},
		{store = "s3", instance_field = "absent", id_fields = {"id"}},
		{store = "s4", instance_field = "num", id_fields = {"id"}},
		{store = "s1", id_fields = {"id"}},
	}
	refs, why := collect("noko/memory-x", transmute([]u8)string(output), decls, context.allocator)
	testing.expect_value(t, why, Reason.None)
	defer refs_release(refs, context.allocator)
	// The two top-level memory keys hold the values b and k1. A whitespace ID
	// is kept untrimmed and sorts first by byte order.
	want := "noko/memory-x|-||b|true;noko/memory-x|-||k1|true;s1|-||b|false;s2|i|| |false;s2|i||a|false;s2|i||b|false;s2|i||z|false;"
	testing.expect_value(t, refs_text(refs), want)
}

@(test)
projection_orders_locality_and_instance :: proc(t: ^testing.T) {
	output := `{"id":"x","key":"x"}`
	refs, why := collect("noko/kv-a", transmute([]u8)string(output), []Declaration{{store = "noko/kv-a", id_fields = {"id"}}, {store = "noko/kv-a", id_fields = {"key"}}}, context.allocator)
	testing.expect_value(t, why, Reason.None)
	defer refs_release(refs, context.allocator)
	// Both locality variants stay, false first.
	testing.expect_value(t, refs_text(refs), "noko/kv-a|-||x|false;noko/kv-a|-||x|true;")
	plain, why2 := collect("noko/other", transmute([]u8)string(output), []Declaration{{store = "s", id_fields = {"id"}}}, context.allocator)
	testing.expect_value(t, why2, Reason.None)
	defer refs_release(plain, context.allocator)
	testing.expect_value(t, refs_text(plain), "s|-||x|false;")
	none, why3 := collect("p", transmute([]u8)string(`[1]`), []Declaration{{store = "s", id_fields = {"id"}}}, context.allocator)
	testing.expect(t, why3 == .None && len(none) == 0)
	_, why4 := collect("p", transmute([]u8)string(`{`), nil, context.allocator)
	testing.expect_value(t, why4, Reason.Invalid)
}

@(test)
projection_order_does_not_depend_on_declaration_order :: proc(t: ^testing.T) {
	output := `{"a":"1","b":"2","c":"3"}`
	forward := []Declaration{{store = "s", id_fields = {"a"}}, {store = "s", id_fields = {"b"}}, {store = "s", id_fields = {"c"}}}
	reverse := []Declaration{{store = "s", id_fields = {"c"}}, {store = "s", id_fields = {"b"}}, {store = "s", id_fields = {"a"}}}
	one, w1 := collect("p", transmute([]u8)string(output), forward, context.allocator)
	two, w2 := collect("p", transmute([]u8)string(output), reverse, context.allocator)
	defer refs_release(one, context.allocator)
	defer refs_release(two, context.allocator)
	testing.expect(t, w1 == .None && w2 == .None)
	testing.expect_value(t, refs_text(one), refs_text(two))
	testing.expect_value(t, refs_text(one), "s|-||1|false;s|-||2|false;s|-||3|false;")
}

@(test)
record_ids_bind_every_parent_field :: proc(t: ^testing.T) {
	base := Fence {
		task       = 3,
		revision   = 5,
		generation = 1,
		attempt    = 1,
		delivery   = Digest{0 = 1},
		accept     = Digest{0 = 2},
	}
	topic, _ := topic_for_test()
	base.topic = topic
	meta := transmute([]u8)string(LOCAL_OK)
	d := sha256_of(meta)
	id := record_id(base, .Local_Only, meta, d, 7)
	testing.expect_value(t, record_id(base, .Local_Only, meta, d, 7), id)
	mutants: [8]Fence
	for i in 0 ..< len(mutants) {mutants[i] = base}
	mutants[0].task = 4
	mutants[1].revision = 6
	mutants[2].generation = 2
	mutants[3].attempt = 2
	mutants[4].delivery = Digest{0 = 9}
	mutants[5].accept = Digest{0 = 9}
	mutants[6].topic, _ = topic_for_test("topic:other")
	for m in mutants[:7] {
		testing.expect(t, record_id(m, .Local_Only, meta, d, 7) != id)
	}
	testing.expect(t, record_id(base, .Document, meta, d, 7) != id)
	testing.expect(t, record_id(base, .Local_Only, meta, d, 8) != id)
	testing.expect(t, record_id(base, .Local_Only, meta, Digest{0 = 5}, 7) != id)
}

@(private)
topic_for_test :: proc(text := "topic:demo") -> (wb.Topic_ID, bool) {
	return wb.topic_make(text)
}
