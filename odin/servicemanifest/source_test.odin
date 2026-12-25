#+test
package servicemanifest

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

// In-memory Fs. File bytes are cloned on every read, so a loaded set never aliases them.
@(private = "file")
SX :: struct {
	files:          map[string]string,
	reads:          int,
	manifest_reads: int,
}

@(private = "file")
sx_read :: proc(data: rawptr, rel: string, limit: int, a: mem.Allocator) -> ([]byte, Read_Status) {
	m := (^SX)(data)
	m.reads += 1
	if strings.has_suffix(rel, MANIFEST_NAME) {m.manifest_reads += 1}
	v, ok := m.files[rel]
	if !ok {return nil, .Missing}
	if len(v) > limit {return nil, .Too_Large}
	b, err := make([]byte, len(v), a)
	if err != nil {return nil, .Out_Of_Memory}
	copy(b, v)
	return b, .Ok
}

@(private = "file")
sx_fs :: proc(m: ^SX) -> Fs {
	return Fs{data = m, read = sx_read}
}

@(private = "file")
SHARED_MANIFEST :: `id = "shared"
version = "1.0.0"

[[commands]]
name = "list"
entrypoint = "bin/list"
args = ["--fixed"]
scopes = ["read"]
timeout_seconds = 120

[[commands.flags]]
name = "verbose"
takes_value = false
repeatable = true
`

@(private = "file")
PKG_MANIFEST :: `id = "acme"
version = "1.2.0"

[[actions]]
name = "fetch"
entrypoint = "bin/fetch"
scopes = ["read"]
`

@(private = "file")
LOCAL_MANIFEST :: `id = "local"
version = "0.1.0"

[[actions]]
name = "note"
entrypoint = "bin/note"
scopes = ["discover"]
`

@(private = "file")
INDEX_JSON :: `{"version":1,"package_root":"pkg","local_root":"local","sources":[
{"key":"pkg","kind":"package","dir":"pkg","id":"acme","version":"1.2.0","children":["shared"],
 "operations":[{"kind":"action","name":"fetch","input":"fetch_request","output":"fetch_result"}]},
{"key":"local","kind":"local","dir":"local","id":"local","version":"0.1.0","children":["shared"],
 "operations":[{"kind":"action","name":"note","input":"note_request","output":"note_result"}]},
{"key":"shared","kind":"package","dir":"shared","id":"shared","version":"1.0.0",
 "operations":[{"kind":"command","name":"list","input":"list_request","output":"list_result"}]}]}`

@(private = "file")
PINS_JSON :: `{"version":1,"sources":[
{"key":"pkg","kind":"package","dir":"pkg","id":"acme","version":"1.2.0","digest":"%s"},
{"key":"local","kind":"local","dir":"local"},
{"key":"shared","kind":"package","dir":"shared","id":"shared","version":"1.0.0","digest":"%s"}]}`

@(private = "file")
sx_pins :: proc(a, b: string) -> string {
	first, _ := strings.replace(PINS_JSON, "%s", a, 1, context.temp_allocator)
	second, _ := strings.replace(first, "%s", b, 1, context.temp_allocator)
	return second
}

@(private = "file")
ZERO_HEX :: "0000000000000000000000000000000000000000000000000000000000000000"

@(private = "file")
sx_hex :: proc(d: Digest) -> string {
	digits := "0123456789abcdef"
	b := make([]u8, 64, context.temp_allocator)
	for v, i in d {
		b[2 * i] = digits[v >> 4]
		b[2 * i + 1] = digits[v & 15]
	}
	return string(b)
}

@(private = "file")
sx_put :: proc(m: ^SX, path, text: string) {
	if old, ok := m.files[path]; ok {delete(old)}
	m.files[path] = strings.clone(text)
}

@(private = "file")
sx_init :: proc(m: ^SX) {
	m.files = make(map[string]string)
	sx_put(m, INDEX_NAME, INDEX_JSON)
	sx_put(m, "pkg/noko-plugin.toml", PKG_MANIFEST)
	sx_put(m, "pkg/bin/fetch", "fetch-a")
	sx_put(m, "local/noko-plugin.toml", LOCAL_MANIFEST)
	sx_put(m, "local/bin/note", "note-a")
	sx_put(m, "shared/noko-plugin.toml", SHARED_MANIFEST)
	sx_put(m, "shared/bin/list", "#!/bin/sh\nA")
	sx_pin(m)
}

@(private = "file")
sx_drop :: proc(m: ^SX, path: string) {
	if old, ok := m.files[path]; ok {
		delete(old)
		delete_key(&m.files, path)
	}
}

@(private = "file")
sx_free :: proc(m: ^SX) {
	for _, v in m.files {delete(v)}
	delete(m.files)
}

// Write the host pin map for the digests the current files produce.
@(private = "file")
sx_pin :: proc(m: ^SX) {
	sx_put(m, PINS_NAME, sx_pins(ZERO_HEX, ZERO_HEX))
	l, err := load(sx_fs(m))
	if err != .None {return}
	defer close_loaded(&l)
	pkg, _ := source_digest_of(l.sources, "pkg")
	shared, _ := source_digest_of(l.sources, "shared")
	sx_put(m, PINS_NAME, sx_pins(sx_hex(pkg), sx_hex(shared)))
}

@(private = "file")
READER :: Scopes{.Discover, .Read}

@(test)
real_graph_loads_and_shared_child_keeps_both_edges :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	svc, err, detail := open_service(sx_fs(&m), .Darwin)
	defer close_service(&svc)
	testing.expect_value(t, err, Source_Error.None)
	testing.expect_value(t, detail, Error.None)
	want := [?]string{"acme/action/fetch", "local/action/note", "noko.document.convert", "noko.document.detect", "shared/command/list"}
	testing.expect_value(t, len(svc.catalog.rows), len(want))
	for w, i in want {
		if i < len(svc.catalog.rows) {testing.expect_value(t, svc.catalog.rows[i].id, w)}
	}
	srcs := svc.loaded.sources
	if !testing.expect_value(t, len(srcs), 3) {return}
	if len(svc.loaded.meta) < 3 || len(svc.loaded.meta[2]) < 1 || len(srcs[2].ops) < 1 {
		testing.fail_now(t, "loaded set is missing the shared source operations")
	}
	testing.expect_value(t, srcs[0].children[0], "shared")
	testing.expect_value(t, srcs[1].children[0], "shared")
	list := svc.loaded.meta[2][0]
	testing.expect_value(t, list.kind, Op_Kind.Command)
	testing.expect_value(t, list.args[0], "--fixed")
	testing.expect_value(t, list.scopes, Scopes{.Read})
	testing.expect_value(t, list.has_timeout, true)
	testing.expect_value(t, list.timeout, u32(120))
	testing.expect_value(t, list.flags_present, true)
	testing.expect_value(t, len(list.flags), 1)
	testing.expect_value(t, list.flags[0], Flag{"verbose", false, true})
	spec := srcs[2].ops[0].args[0]
	testing.expect_value(t, spec.kind, Arg_Kind.Flag)
	testing.expect_value(t, spec.repeatable, true)
	i, _ := find_row(&svc.catalog, "shared/command/list")
	row := svc.catalog.rows[i]
	testing.expect_value(t, row.input, "list_request")
	testing.expect_value(t, row.output, "list_result")
	testing.expect_value(t, row.availability, Availability.External_Handler_Missing)
}

@(test)
loaded_set_does_not_alias_file_buffers :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	svc, err, _ := open_service(sx_fs(&m), .Darwin)
	defer close_service(&svc)
	testing.expect_value(t, err, Source_Error.None)
	if err != .None || len(svc.catalog.rows) < 5 || len(svc.loaded.sources) < 3 {
		testing.fail_now(t, "service did not load the full fixture")
	}
	before := svc.catalog.revision
	for _, v in m.files {mem.zero(raw_data(v), len(v))}
	testing.expect_value(t, svc.catalog.rows[4].id, "shared/command/list")
	testing.expect_value(t, svc.loaded.sources[2].id, "shared")
	testing.expect_value(t, svc.loaded.meta[2][0].name, "list")
	testing.expect_value(t, svc.catalog.revision, before)
}

@(test)
content_binds_entrypoint_bytes :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	first, e1 := load(sx_fs(&m))
	defer close_loaded(&first)
	sx_put(&m, "shared/bin/list", "#!/bin/sh\nB")
	second, e2 := load(sx_fs(&m))
	defer close_loaded(&second)
	testing.expect_value(t, e1, Source_Error.None)
	testing.expect_value(t, e2, Source_Error.None)
	d1, _ := source_digest_of(first.sources, "pkg")
	d2, _ := source_digest_of(second.sources, "pkg")
	testing.expect(t, d1 != d2) // pkg reaches shared through its edge
	l1, _ := source_digest_of(first.sources, "local")
	l2, _ := source_digest_of(second.sources, "local")
	testing.expect(t, l1 != l2)
}

@(test)
edited_shared_child_is_stale_even_with_same_size :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	svc, err, _ := open_service(sx_fs(&m), .Darwin)
	defer close_service(&svc)
	testing.expect_value(t, err, Source_Error.None)
	ext, _ := select(&svc.catalog, "shared/command/list", READER)
	defer release(&ext)
	det, _ := select(&svc.catalog, "noko.document.detect", READER)
	defer release(&det)
	testing.expect_value(t, preflight(sx_fs(&m), .Darwin, nil, det, READER), Preflight.Eligible)
	testing.expect_value(t, preflight(sx_fs(&m), .Darwin, nil, ext, READER), Preflight.External)

	// Same size, different bytes. The host pin no longer matches.
	sx_put(&m, "shared/bin/list", "#!/bin/sh\nZ")
	testing.expect_value(t, preflight(sx_fs(&m), .Darwin, nil, det, READER), Preflight.Stale)
	testing.expect_value(t, preflight(sx_fs(&m), .Darwin, nil, ext, READER), Preflight.Stale)
	_, lerr, detail := open_service(sx_fs(&m), .Darwin)
	testing.expect_value(t, lerr, Source_Error.Compile)
	testing.expect_value(t, detail, Error.Pin_Mismatch)

	// A host that re-pins the new bytes still sees a different revision.
	sx_pin(&m)
	testing.expect_value(t, preflight(sx_fs(&m), .Darwin, nil, det, READER), Preflight.Stale)
}

@(test)
local_only_edit_changes_revision_without_a_pin :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	svc, _, _ := open_service(sx_fs(&m), .Darwin)
	defer close_service(&svc)
	det, _ := select(&svc.catalog, "noko.document.detect", READER)
	defer release(&det)
	sx_put(&m, "local/bin/note", "note-b")
	testing.expect_value(t, preflight(sx_fs(&m), .Darwin, nil, det, READER), Preflight.Stale)
}

@(test)
edge_contract_and_origin_edits_are_stale :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	svc, _, _ := open_service(sx_fs(&m), .Darwin)
	defer close_service(&svc)
	det, _ := select(&svc.catalog, "noko.document.detect", READER)
	defer release(&det)

	// Drop the local edge. The local parent no longer reaches shared.
	original := m.files[INDEX_NAME]
	edge, _ := strings.replace(original, `"id":"local","version":"0.1.0","children":["shared"]`, `"id":"local","version":"0.1.0","children":[]`, 1)
	defer delete(edge)
	sx_put(&m, INDEX_NAME, edge)
	testing.expect_value(t, preflight(sx_fs(&m), .Darwin, nil, det, READER), Preflight.Stale)

	// A local contract change.
	sx_put(&m, INDEX_NAME, INDEX_JSON)
	swapped, _ := strings.replace(INDEX_JSON, "note_result", "other_result", 1)
	defer delete(swapped)
	sx_put(&m, INDEX_NAME, swapped)
	testing.expect_value(t, preflight(sx_fs(&m), .Darwin, nil, det, READER), Preflight.Stale)

	// Missing material is stale, never an error that skips the check.
	sx_put(&m, INDEX_NAME, INDEX_JSON)
	sx_drop(&m, "local/bin/note")
	testing.expect_value(t, preflight(sx_fs(&m), .Darwin, nil, det, READER), Preflight.Stale)
}

@(test)
missing_grant_is_denied_before_stale :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	svc, _, _ := open_service(sx_fs(&m), .Darwin)
	defer close_service(&svc)
	det, _ := select(&svc.catalog, "noko.document.detect", READER)
	defer release(&det)
	testing.expect_value(t, preflight(sx_fs(&m), .Darwin, nil, det, Scopes{.Discover}), Preflight.Denied)
	_, serr := select(&svc.catalog, "noko.document.detect", Scopes{.Discover})
	testing.expect_value(t, serr, Error.Denied)
	unavailable, _, _ := open_service(sx_fs(&m), .Linux)
	defer close_service(&unavailable)
	lin, _ := select(&unavailable.catalog, "noko.document.detect", READER)
	defer release(&lin)
	testing.expect_value(t, preflight(sx_fs(&m), .Linux, nil, lin, READER), Preflight.Unavailable)
}

@(test)
unknown_origin_is_refused_before_any_source_read :: proc(t: ^testing.T) {
	cases := [?]struct {
		name:   string,
		find:   string,
		repl:   string,
		in_pin: bool,
	} {
		{"source without pin", `{"key":"local","kind":"local","dir":"local"},`, "", true},
		{"foreign dir", `"key":"pkg","kind":"package","dir":"pkg","id":"acme"`, `"key":"pkg","kind":"package","dir":"other","id":"acme"`, true},
		{"substituted kind", `{"key":"local","kind":"local","dir":"local"}`, `{"key":"local","kind":"package","dir":"local","id":"local","version":"0.1.0","digest":"` + ZERO_HEX + `"}`, true},
		{"surplus pin", `{"key":"local","kind":"local","dir":"local"}`, `{"key":"local","kind":"local","dir":"local"},{"key":"ghost","kind":"local","dir":"ghost"}`, true},
	}
	for c in cases {
		m: SX
		sx_init(&m)
		defer sx_free(&m)
		text, _ := strings.replace(m.files[PINS_NAME], c.find, c.repl, 1)
		defer delete(text)
		sx_put(&m, PINS_NAME, text)
		m.manifest_reads = 0
		_, err := load(sx_fs(&m))
		testing.expect_value(t, err, Source_Error.Foreign_Origin)
		testing.expect_value(t, m.manifest_reads, 0)
	}
}

@(test)
pin_digest_mismatch_and_conflicting_version_fail_compile :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	good := strings.clone(m.files[PINS_NAME])
	defer delete(good)
	sx_put(&m, PINS_NAME, sx_pins(ZERO_HEX, ZERO_HEX))
	_, err, detail := open_service(sx_fs(&m), .Darwin)
	testing.expect_value(t, err, Source_Error.Compile)
	testing.expect_value(t, detail, Error.Pin_Mismatch)

	sx_put(&m, PINS_NAME, good)
	conflict, _ := strings.replace(good, `"id":"shared","version":"1.0.0"`, `"id":"shared","version":"1.0.1"`, 1)
	defer delete(conflict)
	sx_put(&m, PINS_NAME, conflict)
	_, err, detail = open_service(sx_fs(&m), .Darwin)
	testing.expect_value(t, err, Source_Error.Compile)
	testing.expect_value(t, detail, Error.Pin_Mismatch)
}

@(test)
malformed_documents_are_refused_with_specific_errors :: proc(t: ^testing.T) {
	Case :: struct {
		file: string,
		text: string,
		want: Source_Error,
	}
	cases := [?]Case {
		{INDEX_NAME, `{"version":1,"version":1}`, .Duplicate},
		{INDEX_NAME, `{"version":1,"package_root":"pkg","local_root":"local","sources":[{"key":"a","key":"b"}]}`, .Duplicate},
		{INDEX_NAME, `{"version":2,"package_root":"pkg","local_root":"local","sources":[]}`, .Bad_Value},
		{INDEX_NAME, `{"version":1,"package_root":"pkg","local_root":"local","sources":[],"extra":1}`, .Bad_Value},
		{INDEX_NAME, `{"version":1,"package_root":"pkg","local_root":"local","sources":[],}`, .Malformed},
		{INDEX_NAME, `{"version":1.5,"package_root":"pkg","local_root":"local","sources":[]}`, .Malformed},
		{INDEX_NAME, `{"version":-1,"package_root":"pkg","local_root":"local","sources":[]}`, .Malformed},
		{INDEX_NAME, `{"version":true}`, .Malformed},
		{INDEX_NAME, `{"version":1,"package_root":"pA","local_root":"local","sources":[]}`, .Bad_Value},
		{INDEX_NAME, `{"version":1,"package_root":"pkg","local_root":"local","sources":[]} x`, .Malformed},
		{INDEX_NAME, `[[[[[[[[[[1]]]]]]]]]]`, .Budget},
		{INDEX_NAME, ``, .Malformed},
		{PINS_NAME, `{"version":1,"sources":[{"key":"a","kind":"local","dir":"a"},{"key":"a","kind":"local","dir":"b"}]}`, .Duplicate},
		{PINS_NAME, `{"version":1,"sources":[{"key":"a","kind":"alien","dir":"a"}]}`, .Unknown_Item},
		{PINS_NAME, `{"version":1,"sources":[{"key":"a","kind":"local","dir":"../a"}]}`, .Unsafe_Path},
		{PINS_NAME, `{"version":1,"sources":[{"key":"a","kind":"package","dir":"a","id":"a","version":"1.0.0"}]}`, .Bad_Value},
		{PINS_NAME, `{"version":1,"sources":[{"key":"a","kind":"package","dir":"a","id":"a","version":"1.0.0","digest":"AB"}]}`, .Bad_Value},
		{PINS_NAME, `{"version":1,"sources":[{"key":"a","kind":"local","dir":"a","digest":"` + ZERO_HEX + `"}]}`, .Unknown_Item},
	}
	for c in cases {
		m: SX
		sx_init(&m)
		defer sx_free(&m)
		sx_put(&m, c.file, c.text)
		_, err := load(sx_fs(&m))
		testing.expectf(t, err == c.want, "%s %q got %v want %v", c.file, c.text, err, c.want)
	}
}

@(test)
index_bounds_are_exact :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)

	// The index file at exactly 64 KiB parses as far as its content allows. One byte over
	// is refused by size before any parse.
	head := `{"version":1,"package_root":"pkg","local_root":"local","sources":[]}`
	pad := make([]u8, MAX_DOC_BYTES - len(head), context.temp_allocator)
	for i in 0 ..< len(pad) {pad[i] = ' '}
	exact := strings.concatenate({head, string(pad)}, context.temp_allocator)
	over := strings.concatenate({exact, " "}, context.temp_allocator)
	sx_put(&m, INDEX_NAME, exact)
	_, err := load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Foreign_Origin) // size passed, pins list extra sources
	sx_put(&m, INDEX_NAME, over)
	_, err = load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Budget)

	// 33 sources, 65 edges and 65 children.
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"version":1,"package_root":"s0","local_root":"s1","sources":[`)
	for i in 0 ..< MAX_SOURCES + 1 {
		if i > 0 {strings.write_string(&b, ",")}
		strings.write_string(&b, `{"key":"s`)
		strings.write_int(&b, i)
		strings.write_string(&b, `","kind":"local","dir":"d`)
		strings.write_int(&b, i)
		strings.write_string(&b, `","id":"x","version":"1.0.0"}`)
	}
	strings.write_string(&b, `]}`)
	sx_put(&m, INDEX_NAME, strings.to_string(b))
	_, err = load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Budget)

	kids := make([]string, MAX_LIST + 1, context.temp_allocator)
	for i in 0 ..< len(kids) {kids[i] = `"k"`}
	list := strings.join(kids, ",", context.temp_allocator)
	one := strings.concatenate({`{"version":1,"package_root":"a","local_root":"a","sources":[{"key":"a","kind":"local","dir":"a","id":"x","version":"1.0.0","children":[`, list, `]}]}`}, context.temp_allocator)
	sx_put(&m, INDEX_NAME, one)
	_, err = load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Budget)

	edges := strings.builder_make(context.temp_allocator)
	strings.write_string(&edges, `{"version":1,"package_root":"a0","local_root":"a1","sources":[`)
	for i in 0 ..< 3 {
		if i > 0 {strings.write_string(&edges, ",")}
		parts := make([]string, 22, context.temp_allocator)
		for j in 0 ..< len(parts) {parts[j] = `"k"`}
		strings.write_string(&edges, `{"key":"a`)
		strings.write_int(&edges, i)
		strings.write_string(&edges, `","kind":"local","dir":"a`)
		strings.write_int(&edges, i)
		strings.write_string(&edges, `","id":"x","version":"1.0.0","children":[`)
		strings.write_string(&edges, strings.join(parts, ",", context.temp_allocator))
		strings.write_string(&edges, `]}`)
	}
	strings.write_string(&edges, `]}`)
	sx_put(&m, INDEX_NAME, strings.to_string(edges))
	_, err = load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Budget) // 66 edges
}

@(test)
total_source_bytes_are_exact_at_four_mib :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	base, err := load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.None)
	used := 0
	for s in base.sources {used += len(s.content)}
	close_loaded(&base)
	room := MAX_TOTAL_BYTES - used
	small := len(m.files["shared/bin/list"])

	exact := strings.repeat("x", small + room, context.temp_allocator)
	sx_put(&m, "shared/bin/list", exact)
	l, e1 := load(sx_fs(&m))
	testing.expect_value(t, e1, Source_Error.None)
	close_loaded(&l)

	over := strings.repeat("x", small + room + 1, context.temp_allocator)
	sx_put(&m, "shared/bin/list", over)
	_, e2 := load(sx_fs(&m))
	testing.expect_value(t, e2, Source_Error.Budget)
}

@(test)
contracts_must_match_manifest_operations_exactly :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	missing, _ := strings.replace(INDEX_JSON, `"operations":[{"kind":"command","name":"list","input":"list_request","output":"list_result"}]`, `"operations":[]`, 1)
	defer delete(missing)
	sx_put(&m, INDEX_NAME, missing)
	_, err := load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Contract)

	surplus, _ := strings.replace(INDEX_JSON, `{"kind":"command","name":"list","input":"list_request","output":"list_result"}`, `{"kind":"command","name":"list","input":"list_request","output":"list_result"},{"kind":"command","name":"extra","input":"a","output":"b"}`, 1)
	defer delete(surplus)
	sx_put(&m, INDEX_NAME, surplus)
	_, err = load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Contract)

	dup, _ := strings.replace(INDEX_JSON, `{"kind":"command","name":"list","input":"list_request","output":"list_result"}`, `{"kind":"command","name":"list","input":"a","output":"b"},{"kind":"command","name":"list","input":"a","output":"b"}`, 1)
	defer delete(dup)
	sx_put(&m, INDEX_NAME, dup)
	_, err = load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Duplicate)

	// Kind matters. An action contract does not satisfy a command.
	wrong, _ := strings.replace(INDEX_JSON, `{"kind":"command","name":"list"`, `{"kind":"action","name":"list"`, 1)
	defer delete(wrong)
	sx_put(&m, INDEX_NAME, wrong)
	_, err = load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Contract)

	// Manifest identity must equal the index.
	sx_put(&m, INDEX_NAME, INDEX_JSON)
	sx_put(&m, "shared/noko-plugin.toml", strings.concatenate({"#", SHARED_MANIFEST}, context.temp_allocator))
	_, err = load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Bad_Value) // commented identity is absent
	other, _ := strings.replace(SHARED_MANIFEST, `version = "1.0.0"`, `version = "1.0.1"`, 1)
	defer delete(other)
	sx_put(&m, "shared/noko-plugin.toml", other)
	_, err = load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Mismatch)
}

@(test)
missing_entrypoint_and_unsafe_directories_fail :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	sx_drop(&m, "shared/bin/list")
	_, err := load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Missing_File)
	sx_put(&m, "shared/bin/list", "x")

	dirs := [?]string{"../shared", "/shared", "a/./b", "a//b", "a/", ""}
	for d in dirs {
		idx, _ := strings.replace(INDEX_JSON, `"dir":"shared"`, fmt.tprintf(`"dir":"%s"`, d), 1)
		defer delete(idx)
		sx_put(&m, INDEX_NAME, idx)
		_, derr := load(sx_fs(&m))
		testing.expectf(t, derr == .Unsafe_Path, "dir %q got %v", d, derr)
	}
	// Two keys on one directory, also across letter case.
	alias, _ := strings.replace(INDEX_JSON, `"dir":"shared"`, `"dir":"PKG"`, 1)
	defer delete(alias)
	sx_put(&m, INDEX_NAME, alias)
	pins, _ := strings.replace(m.files[PINS_NAME], `"dir":"shared"`, `"dir":"PKG"`, 1)
	defer delete(pins)
	sx_put(&m, PINS_NAME, pins)
	_, err = load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Duplicate)
}

@(private = "file")
Toml_Case :: struct {
	name: string,
	body: string,
	want: Source_Error,
}

@(private = "file")
CMD :: "[[commands]]\nname = \"c\"\nentrypoint = \"bin/c\"\nscopes = [\"read\"]\n"

@(test)
toml_subset_rejects_each_invalid_shape :: proc(t: ^testing.T) {
	cases := [?]Toml_Case {
		{"mixed empty flag tables", CMD + "[[commands.flags]]\n[[commands.flags]]\nname = \"v\"\ntakes_value = false\n", .Bad_Value},
		{"empty after valued", CMD + "[[commands.flags]]\nname = \"v\"\ntakes_value = false\n[[commands.flags]]\n", .Bad_Value},
		{"two empty", CMD + "[[commands.flags]]\n[[commands.flags]]\n", .Bad_Value},
		{"duplicate flag", CMD + "[[commands.flags]]\nname = \"v\"\ntakes_value = false\n[[commands.flags]]\nname = \"v\"\ntakes_value = true\n", .Duplicate},
		{"missing takes_value", CMD + "[[commands.flags]]\nname = \"v\"\n", .Bad_Value},
		{"missing flag name", CMD + "[[commands.flags]]\ntakes_value = true\n", .Bad_Value},
		{"repeatable type", CMD + "[[commands.flags]]\nname = \"v\"\ntakes_value = false\nrepeatable = \"yes\"\n", .Bad_Value},
		{"takes_value type", CMD + "[[commands.flags]]\nname = \"v\"\ntakes_value = 1\n", .Bad_Value},
		{"unknown nested key", CMD + "[[commands.flags]]\nname = \"v\"\ntakes_value = false\ncolor = true\n", .Unknown_Item},
		{"unknown op key", CMD + "mode = \"x\"\n", .Unknown_Item},
		{"duplicate key", CMD + "name = \"d\"\n", .Duplicate},
		{"unknown section", "[plugin]\nx = 1\n", .Unsupported_Section},
		{"unknown array section", "[[hooks]]\n", .Unsupported_Section},
		{"flags under action", "[[actions]]\nname = \"a\"\nentrypoint = \"bin/a\"\nscopes = [\"read\"]\n[[commands.flags]]\n", .Unsupported_Section},
		{"actions flags", "[[actions]]\nname = \"a\"\nentrypoint = \"bin/a\"\nscopes = [\"read\"]\n[[actions.flags]]\n", .Unsupported_Section},
		{"unknown scope", "[[commands]]\nname = \"c\"\nentrypoint = \"bin/c\"\nscopes = [\"write\"]\n", .Unknown_Item},
		{"repeated scope", "[[commands]]\nname = \"c\"\nentrypoint = \"bin/c\"\nscopes = [\"read\", \"read\"]\n", .Duplicate},
		{"empty scopes", "[[commands]]\nname = \"c\"\nentrypoint = \"bin/c\"\nscopes = []\n", .Bad_Value},
		{"missing scopes", "[[commands]]\nname = \"c\"\nentrypoint = \"bin/c\"\n", .Bad_Value},
		{"escape executable", "[[commands]]\nname = \"c\"\nentrypoint = \"../c\"\nscopes = [\"read\"]\n", .Unsafe_Path},
		{"absolute executable", "[[commands]]\nname = \"c\"\nentrypoint = \"/bin/ls\"\nscopes = [\"read\"]\n", .Unsafe_Path},
		{"dot executable", "[[commands]]\nname = \"c\"\nentrypoint = \"./c\"\nscopes = [\"read\"]\n", .Unsafe_Path},
		{"empty component", "[[commands]]\nname = \"c\"\nentrypoint = \"a//c\"\nscopes = [\"read\"]\n", .Unsafe_Path},
		{"timeout zero", CMD + "timeout_seconds = 0\n", .Bad_Value},
		{"timeout huge", CMD + "timeout_seconds = 86401\n", .Bad_Value},
		{"timeout text", CMD + "timeout_seconds = \"5\"\n", .Bad_Value},
		{"alias equals name", CMD + "aliases = [\"c\"]\n", .Bad_Value},
		{"duplicate alias", CMD + "aliases = [\"x\", \"x\"]\n", .Duplicate},
		{"bad name", "[[commands]]\nname = \"C d\"\nentrypoint = \"bin/c\"\nscopes = [\"read\"]\n", .Bad_Value},
		{"same name twice", CMD + CMD, .Duplicate},
		{"alias hits other name", CMD + "[[commands]]\nname = \"d\"\naliases = [\"c\"]\nentrypoint = \"bin/d\"\nscopes = [\"read\"]\n", .Duplicate},
		{"escape in string", CMD + "args = [\"a\\n\"]\n", .Malformed},
		{"multi line array", CMD + "args = [\n\"a\"]\n", .Malformed},
		{"trailing comma", CMD + "args = [\"a\",]\n", .Malformed},
		{"trailing text", CMD + "args = [\"a\"] x\n", .Malformed},
		{"dotted key", CMD + "a.b = 1\n", .Unknown_Item},
		{"inline table", CMD + "args = {}\n", .Malformed},
		{"float", CMD + "timeout_seconds = 1.5\n", .Malformed},
		{"control byte", CMD + "args = [\"a\x01\"]\n", .Malformed},
		{"nul byte", CMD + "# \x00\n", .Malformed},
	}
	for c in cases {
		st := Store {
			alloc = context.allocator,
		}
		text := strings.concatenate({"id = \"a\"\nversion = \"1.0.0\"\n", c.body}, context.temp_allocator)
		_, _, ops, err := parse_manifest(&st, transmute([]byte)text, 16)
		delete(ops)
		store_close(&st)
		testing.expectf(t, err == c.want, "%s got %v want %v", c.name, err, c.want)
	}
}

@(test)
toml_identity_and_semver_are_validated :: proc(t: ^testing.T) {
	versions := [?]struct {
		v:  string,
		ok: bool,
	}{{"1.2.3", true}, {"1.2.3-rc.1+build.5", true}, {"0.0.0", true}, {"1.2", false}, {"01.2.3", false}, {"1.2.3-", false}, {"1.2.3+", false}, {"1.2.x", false}, {"1.2.3.4", false}, {"1.2.3-01", false}, {"", false}, {"v1.2.3", false}}
	for c in versions {
		got := sx_parse_err(fmt.tprintf("id = \"a\"\nversion = \"%s\"\n", c.v))
		testing.expectf(t, (got == .None) == c.ok, "version %q got %v", c.v, got)
	}
	testing.expect_value(t, sx_parse_err("version = \"1.0.0\"\n"), Source_Error.Bad_Value)
	testing.expect_value(t, sx_parse_err("id = \"A/b\"\nversion = \"1.0.0\"\n"), Source_Error.Bad_Value)
}

@(private = "file")
sx_parse_err :: proc(text: string) -> Source_Error {
	st := Store {
		alloc = context.allocator,
	}
	_, _, ops, err := parse_manifest(&st, transmute([]byte)text, 4)
	delete(ops)
	store_close(&st)
	return err
}

@(test)
toml_flag_presence_is_preserved :: proc(t: ^testing.T) {
	head := "id = \"a\"\nversion = \"1.0.0\"\n"
	bodies := [?]string {
		CMD,
		CMD + "[[commands.flags]]\n",
		CMD + "[[commands.flags]]\nname = \"v\"\ntakes_value = true\n",
		CMD + "[[commands.flags]]\nname = \"v\"\ntakes_value = false\nrepeatable = true\n",
	}
	present := [?]bool{false, true, true, true}
	counts := [?]int{0, 0, 1, 1}
	for b, i in bodies {
		st := Store {
			alloc = context.allocator,
		}
		text := strings.concatenate({head, b}, context.temp_allocator)
		_, _, ops, err := parse_manifest(&st, transmute([]byte)text, 4)
		testing.expect_value(t, err, Source_Error.None)
		if len(ops) == 1 {
			testing.expect_value(t, ops[0].flags_present, present[i])
			testing.expect_value(t, len(ops[0].flags), counts[i])
			if counts[i] == 1 {
				// Omitted repeatable means false.
				testing.expect_value(t, ops[0].flags[0].repeatable, i == 3)
				testing.expect_value(t, ops[0].flags[0].takes_value, i == 2)
			}
		}
		delete(ops)
		store_close(&st)
	}
}

@(test)
manifest_bytes_are_bounded_at_64_kib :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	pad := MAX_DOC_BYTES - len(SHARED_MANIFEST) - 2
	exact := strings.concatenate({SHARED_MANIFEST, "#", strings.repeat("x", pad, context.temp_allocator), "\n"}, context.temp_allocator)
	testing.expect_value(t, len(exact), MAX_DOC_BYTES)
	sx_put(&m, "shared/noko-plugin.toml", exact)
	l, err := load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.None)
	close_loaded(&l)
	sx_put(&m, "shared/noko-plugin.toml", strings.concatenate({exact, "#"}, context.temp_allocator))
	_, err = load(sx_fs(&m))
	testing.expect_value(t, err, Source_Error.Budget)
}

@(test)
alias_and_reserved_collisions_fail_compile_across_parents :: proc(t: ^testing.T) {
	// The same command alias on a package and the shared child.
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	pkg := PKG_MANIFEST + "\n[[commands]]\nname = \"go\"\naliases = [\"ls\"]\nentrypoint = \"bin/go\"\nscopes = [\"read\"]\n"
	shared, _ := strings.replace(SHARED_MANIFEST, `scopes = ["read"]`, `aliases = ["ls"]
scopes = ["read"]`, 1)
	defer delete(shared)
	idx, _ := strings.replace(INDEX_JSON, `"input":"fetch_request","output":"fetch_result"}`, `"input":"fetch_request","output":"fetch_result"},{"kind":"command","name":"go","input":"a","output":"b"}`, 1)
	defer delete(idx)
	sx_put(&m, INDEX_NAME, idx)
	sx_put(&m, "pkg/noko-plugin.toml", pkg)
	sx_put(&m, "pkg/bin/go", "go")
	sx_put(&m, "shared/noko-plugin.toml", shared)
	sx_pin(&m)
	_, err, detail := open_service(sx_fs(&m), .Darwin)
	testing.expect_value(t, err, Source_Error.Compile)
	testing.expect_value(t, detail, Error.Duplicate_Alias)

	// Reserved spellings. Detect is a shipped verb. web-collect comes from the host.
	for spelling in ([?]string{"detect", "web-collect"}) {
		r: SX
		sx_init(&r)
		defer sx_free(&r)
		body, _ := strings.replace(SHARED_MANIFEST, `name = "list"`, fmt.tprintf(`name = "%s"`, spelling), 1)
		defer delete(body)
		index, _ := strings.replace(INDEX_JSON, `"name":"list"`, fmt.tprintf(`"name":"%s"`, spelling), 1)
		defer delete(index)
		sx_put(&r, INDEX_NAME, index)
		sx_put(&r, "shared/noko-plugin.toml", body)
		sx_pin(&r)
		reserved := [1]string{"web-collect"}
		_, rerr, rdetail := open_service(sx_fs(&r), .Darwin, reserved[:])
		testing.expect_value(t, rerr, Source_Error.Compile)
		testing.expect_value(t, rdetail, Error.Reserved_Alias)
	}
}

@(test)
workflow_ids_share_one_namespace :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	sx_put(&m, "pkg/noko-plugin.toml", sx_with_workflow(PKG_MANIFEST, "same"))
	sx_put(&m, "local/noko-plugin.toml", sx_with_workflow(LOCAL_MANIFEST, "same"))
	testing.expect_value(t, sx_load_err(&m), Source_Error.Duplicate)

	sx_put(&m, "local/noko-plugin.toml", sx_with_workflow(LOCAL_MANIFEST, "other"))
	testing.expect_value(t, sx_load_err(&m), Source_Error.None)

	// Reserved by the shipped verbs and by the kaiba prefix.
	sx_put(&m, "local/noko-plugin.toml", sx_with_workflow(LOCAL_MANIFEST, "detect"))
	testing.expect_value(t, sx_load_err(&m), Source_Error.Duplicate)
	sx_put(&m, "local/noko-plugin.toml", sx_with_workflow(LOCAL_MANIFEST, "kaiba-x"))
	testing.expect_value(t, sx_load_err(&m), Source_Error.Duplicate)

	// Reserved by the host.
	sx_put(&m, "local/noko-plugin.toml", sx_with_workflow(LOCAL_MANIFEST, "web-collect"))
	host := [1]string{"web-collect"}
	l, err := load(sx_fs(&m), host[:])
	close_loaded(&l)
	testing.expect_value(t, err, Source_Error.Duplicate)
}

@(private = "file")
sx_with_workflow :: proc(manifest, id: string) -> string {
	return strings.concatenate({manifest, "workflows = [\"", id, "\"]\n"}, context.temp_allocator)
}

// Load and release in one step. Only the outcome matters.
@(private = "file")
sx_load_err :: proc(m: ^SX) -> Source_Error {
	l, err := load(sx_fs(m))
	close_loaded(&l)
	return err
}

@(test)
missing_edge_and_cycle_fail_compile_not_load :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	edge, _ := strings.replace(INDEX_JSON, `"children":["shared"],
 "operations":[{"kind":"action","name":"fetch"`, `"children":["shared","ghost"],
 "operations":[{"kind":"action","name":"fetch"`, 1)
	defer delete(edge)
	sx_put(&m, INDEX_NAME, edge)
	_, err, detail := open_service(sx_fs(&m), .Darwin)
	testing.expect_value(t, err, Source_Error.Compile)
	testing.expect_value(t, detail, Error.Missing_Edge)

	cyc, _ := strings.replace(INDEX_JSON, `"id":"shared","version":"1.0.0",
`, `"id":"shared","version":"1.0.0","children":["pkg"],
`, 1)
	defer delete(cyc)
	sx_put(&m, INDEX_NAME, cyc)
	_, err, detail = open_service(sx_fs(&m), .Darwin)
	testing.expect_value(t, err, Source_Error.Compile)
	testing.expect_value(t, detail, Error.Cycle)
}

@(test)
requests_only_narrow_the_host_ceiling :: proc(t: ^testing.T) {
	ceiling, _ := profile_ceiling(PROFILE_INSPECT)
	names := [?]string{"discover"}
	req, err := request_from_names(names[:], "", false)
	testing.expect_value(t, err, Source_Error.None)
	testing.expect_value(t, req.requested, Scopes{.Discover})

	read := [?]string{"read"}
	req, err = request_from_names(read[:], "", false)
	testing.expect_value(t, err, Source_Error.None) // known name, refused by discover

	m: SX
	sx_init(&m)
	defer sx_free(&m)
	svc, _, _ := open_service(sx_fs(&m), .Darwin)
	defer close_service(&svc)
	_, derr := discover(&svc.catalog, ceiling, req)
	testing.expect_value(t, derr, Error.Not_Granted)

	bad := [?]string{"write"}
	_, err = request_from_names(bad[:], "", false)
	testing.expect_value(t, err, Source_Error.Unknown_Item)
	twice := [?]string{"read", "read"}
	_, err = request_from_names(twice[:], "", false)
	testing.expect_value(t, err, Source_Error.Duplicate)
	// An unknown name is refused even after a valid one, and nothing partial returns.
	mixed := [?]string{"discover", "write"}
	req, err = request_from_names(mixed[:], "", false)
	testing.expect_value(t, err, Source_Error.Unknown_Item)
	testing.expect_value(t, req.requested, Scopes{})
	testing.expect(t, !req.has_requested)
	// Decoding never widens: a name above the ceiling stays above it and discover
	// refuses it, whatever the decoder returned.
	_, derr3 := discover(&svc.catalog, ceiling, Request{requested = {.Discover, .Read}, has_requested = true})
	testing.expect_value(t, derr3, Error.Not_Granted)

	// Narrowing a reader leaves only rows whose whole required set is covered.
	reader, _ := profile_ceiling(PROFILE_READER)
	disc := [?]string{"discover"}
	req, _ = request_from_names(disc[:], "", false)
	rows, derr2 := discover(&svc.catalog, reader, req)
	defer delete(rows)
	testing.expect_value(t, derr2, Error.None)
	testing.expect_value(t, len(rows), 1)
	if len(rows) == 1 {testing.expect_value(t, svc.catalog.rows[rows[0]].id, "local/action/note")}
	_, perr := profile_ceiling("admin")
	testing.expect_value(t, perr, false)
}

@(private = "file")
Fail :: struct {
	backing: mem.Allocator,
	count:   int,
	limit:   int,
	hit:     bool,
}

@(private = "file")
fail_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, align: int,
	old: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Fail)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if f.count == f.limit {
			f.hit = true
			return nil, .Out_Of_Memory
		}
		f.count += 1
	}
	return f.backing.procedure(f.backing.data, mode, size, align, old, old_size, loc)
}

@(test)
allocation_failure_at_every_step_leaves_no_owner :: proc(t: ^testing.T) {
	m: SX
	sx_init(&m)
	defer sx_free(&m)
	done := false
	for limit in 0 ..< 4000 {
		f := Fail {
			backing = context.allocator,
			limit   = limit,
		}
		a := mem.Allocator {
			procedure = fail_proc,
			data      = &f,
		}
		l, err := load(sx_fs(&m), nil, a)
		if err == .None {
			testing.expect(t, !f.hit)
			close_loaded(&l)
			done = true
			break
		}
		testing.expectf(t, err == .Out_Of_Memory, "limit %d got %v", limit, err)
		testing.expect_value(t, len(l.sources), 0)
		testing.expect_value(t, len(l.store.blocks), 0)
	}
	testing.expect(t, done)

	// The same sweep through load plus compile: every failure, including the ones
	// inside compile, reports Out_Of_Memory, leaves an empty owner and leaks nothing.
	done = false
	for limit in 0 ..< 4000 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		f := Fail {
			backing = mem.tracking_allocator(&track),
			limit   = limit,
		}
		a := mem.Allocator {
			procedure = fail_proc,
			data      = &f,
		}
		svc, err, detail := open_service(sx_fs(&m), .Darwin, nil, a)
		if err == .None {
			testing.expect(t, !f.hit)
			close_service(&svc)
			testing.expect_value(t, len(track.allocation_map), 0)
			mem.tracking_allocator_destroy(&track)
			done = true
			break
		}
		testing.expectf(t, err == .Out_Of_Memory, "service limit %d got %v", limit, err)
		testing.expectf(t, detail == .None || detail == .Out_Of_Memory, "service limit %d detail %v", limit, detail)
		testing.expect_value(t, len(svc.catalog.rows), 0)
		testing.expect_value(t, len(svc.loaded.sources), 0)
		testing.expectf(t, len(track.allocation_map) == 0, "leak at service limit %d", limit)
		mem.tracking_allocator_destroy(&track)
	}
	testing.expect(t, done)
}
