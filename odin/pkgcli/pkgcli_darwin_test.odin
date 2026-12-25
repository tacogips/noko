#+test
#+build darwin
package pkgcli

import "base:runtime"
import "core:mem"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import view "../pkgview"

@(test)
unavailable_verbs_are_claimed_and_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for verb in ([]string{"checkout", "install", "update", "remove", "ci", "sync", "run", "temp-run"}) {
		testing.expect(t, claims(verb), verb)
		o := run({verb, "x"}, "/", "")
		testing.expect_value(t, o.code, 1)
		testing.expect_value(t, o.out, "")
		testing.expect(t, strings.has_prefix(o.err, "package: unsupported package operation: "), o.err)
	}
	testing.expect(t, !claims("frobnicate"))

	// publish is admitted. Its refusals run in a private folder and write nothing.
	testing.expect(t, claims("publish"))
	testing.expect(t, !unavailable("publish"))

	temporary := string(posix.getenv("TMPDIR"))
	if temporary == "" {temporary = DEFAULT_TEMPORARY}
	base, resolved := real_path(temporary)
	if !testing.expect(t, resolved, "cannot resolve the temporary folder") {return}
	pattern := join(base, "pkgcli-publish-test.XXXXXXXX")
	buffer := make([]u8, len(pattern) + 1)
	copy(buffer, pattern)
	if !testing.expect(t, posix.mkdtemp(raw_data(buffer)) != nil, "cannot create the fixture") {return}
	fixture := string(buffer[:len(pattern)])
	defer posix.rmdir(cstr(fixture))
	root, found := open_dir(fixture)
	if !testing.expect(t, found == .Found, "cannot open the fixture") {return}
	defer close_fd(root)
	defer clear_stage(root)

	Refusal :: struct {
		args: []string,
		code: int,
		err:  string,
	}
	refusals := []Refusal {
		{{"publish", "x"}, 1, "package: publication requires --dry-run, --yes or --force\n"},
		{{"publish", "x", "--create-pr", "--yes"}, 1, "package: live pull request creation is deferred\n"},
		{{"publish", "x", "--pr-base", "main"}, 1, "package: --pr-base requires --create-pr\n"},
		{{"publish"}, 1, "package: expected one package argument\n"},
		{{"publish", "x", "--bogus"}, 2, "package: unknown option --bogus\n"},
	}
	for refusal in refusals {
		o := run(refusal.args, fixture, "")
		testing.expect_value(t, o.code, refusal.code)
		testing.expect_value(t, o.out, "")
		testing.expect_value(t, o.err, refusal.err)
	}
	entries, listed := list_dir(root)
	testing.expect(t, listed)
	testing.expect_value(t, len(entries), 0)
}

@(test)
decomposed_spellings_collide_after_nfc :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	composed, a := nfc("caf\u00e9.txt")
	decomposed, b := nfc("cafe\u0301.txt")
	testing.expect(t, a && b)
	testing.expect_value(t, decomposed, composed)
	testing.expect_value(t, composed, "caf\u00e9.txt")
	// Surrogate pairs and tag characters survive the UTF-16 round trip.
	tagged, c := nfc("\U0001F3F4\U000E0067\U000E007F/e\u0301")
	testing.expect(t, c)
	testing.expect_value(t, tagged, "\U0001F3F4\U000E0067\U000E007F/\u00e9")
	// NFC can lengthen a string. U+0958 is a composition exclusion, so the
	// result fills all three bytes reserved for each normalized UTF-16 unit.
	expanded, d := nfc("\u0958\u4e2d")
	testing.expect(t, d)
	testing.expect_value(t, expanded, "\u0915\u093c\u4e2d")
	_, invalid := nfc("\xff")
	testing.expect(t, !invalid)
}

@(test)
strict_json_refuses_duplicates_and_noise :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for bad in ([]string{`{"a":1,"a":2}`, `{"a":01}`, `[1,]`, `{} x`, "\"\xff\"", `"\ud800"`}) {
		_, ok := parse_json(transmute([]u8)bad)
		testing.expect(t, !ok, bad)
	}
	v, ok := parse_json(transmute([]u8)string(`{"b":[2,1],"a":"/é\u0001\n"}`))
	testing.expect(t, ok)
	testing.expect_value(t, encode_json(v), `{"a":"/é\u0001\n","b":[2,1]}`)
}

@(test)
loop_advice_keeps_the_declared_order :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	text := `{"loop":{"required":true,"notifications":{"channels":[{"type":"command"}]}}}`
	v, ok := parse_json(transmute([]u8)text)
	testing.expect(t, ok)
	required, advisory := loop_issues(v)
	testing.expect_value(t, len(required), 7)
	testing.expect_value(t, required[0], "workflow.loop.evidence.required")
	testing.expect_value(t, required[len(required) - 1], "workflow.loop.policies.process")
	testing.expect_value(t, len(advisory), 1)
}

@(test)
arguments_are_refused_before_any_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	bad := [][]string {
		{"list", "-x"},
		{"list", "--limit"},
		{"list", "--all=true"},
		{"list", "--overwrite"},
		{"init", "d", "--workflow-definition-dir", "x"},
		{"list", "--scope", "user", "--scope", "user"},
		{"list", "--output", "table"},
		{"list", "--output="},
	}
	for args in bad {
		_, usage := parse_command(args)
		testing.expect(t, usage != "", args[1])
	}
	c, usage := parse_command({"status", "name", "--tag=a", "--tag", "b"})
	testing.expect_value(t, usage, "")
	testing.expect_value(t, len(c.tags), 2)
	_, overflow := parse_limit("18446744073709551616")
	testing.expect(t, !overflow)
}

@(test)
index_rows_keep_typed_order_and_sort_embedded_values :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	text := `{"name":"p","directory":".","integrity":{"z":1,"a":2},"unknown":true,"kind":"node-addon"}`
	v, parsed := parse_json(transmute([]u8)text)
	testing.expect(t, parsed)
	row, ok := typed_row(v)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		encode_json(row, false, true),
		`{"name":"p","directory":".","kind":"plugin","tags":[],"backends":[],"workflowIds":[],"requiredEnvironment":[],"dependencies":[],"integrity":{"a":2,"z":1},"plugins":[],"addons":[]}`,
	)
	for bad in ([]string{`{"name":"p","directory":"../x"}`, `{"name":"p","directory":".","tags":null}`, `{"name":"p","directory":".","kind":"other"}`}) {
		x, good := parse_json(transmute([]u8)bad)
		testing.expect(t, good)
		_, admitted := typed_row(x)
		testing.expect(t, !admitted, bad)
	}
	testing.expect_value(t, inferred_id("flows/demo/"), "demo")
	testing.expect_value(t, inferred_id("."), "")
	testing.expect_value(t, default_archive("/a.b/source"), "/a.b/source.nokopkg")
	testing.expect_value(t, default_archive("/a/source.d"), "/a/source.nokopkg")
}

@(private = "file")
refuse_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Free, .Free_All: return nil, nil
	}
	return nil, .Out_Of_Memory
}

@(test)
the_boundary_owns_its_result :: proc(t: ^testing.T) {
	o := run({"list", "--bogus"}, "/", "", context.allocator)
	testing.expect_value(t, o.code, 2)
	testing.expect_value(t, o.out, "")
	testing.expect_value(t, o.err, "package: unknown option --bogus\n")
	outcome_destroy(&o)
	failing := runtime.Allocator{refuse_allocation, nil}
	starved := run({"list", "--bogus"}, "/", "", failing)
	testing.expect_value(t, starved.code, 1)
	testing.expect_value(t, starved.out, "")
	snapshot_cases(t)
	offer_cases(t)
	registry_write_cases(t)
	registry_text_cases(t)
}

// A definition replaced after it was framed, under the same id.
@(private = "file")
REPLACEMENT :: `{"id":"example","nodes":[{"id":"later"}]}` + "\n"

@(private = "file")
replace_definition :: proc(root: i32) {
	posix.unlinkat(posix.FD(root), "workflow.json", {})
	create_file(root, "workflow.json", REPLACEMENT)
}

@(private = "file")
Nth_Refusal :: struct {
	backing:          mem.Allocator,
	calls, refuse_at: int,
}

@(private = "file")
refuse_nth :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Nth_Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.calls += 1
		if s.calls == s.refuse_at {return nil, .Out_Of_Memory}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

// A package folder of `package init` below a fresh private folder.
@(private = "file")
initialized_package :: proc(t: ^testing.T) -> (folder, path: string, ok: bool) {
	temporary := string(posix.getenv("TMPDIR"))
	if temporary == "" {temporary = DEFAULT_TEMPORARY}
	base, resolved := real_path(temporary)
	if !testing.expect(t, resolved, "cannot resolve the temporary folder") {return}
	pattern := join(base, "pkgcli-snapshot-test.XXXXXXXX")
	buffer := make([]u8, len(pattern) + 1)
	copy(buffer, pattern)
	if !testing.expect(t, posix.mkdtemp(raw_data(buffer)) != nil, "cannot create the fixture") {return}
	folder = string(buffer[:len(pattern)])
	path = join(folder, "pkg")
	o := run({"init", path}, folder, "")
	return folder, path, testing.expect_value(t, o.code, 0)
}

@(private = "file")
remove_package :: proc(folder: string) {
	root, found := open_dir(folder)
	if found == .Found {
		clear_stage(root)
		close_fd(root)
	}
	posix.rmdir(cstr(folder))
}

// The bytes a caller is handed are the bytes the digest was computed over, and
// an unframed selection or a short snapshot is refused whole.
@(private = "file")
snapshot_cases :: proc(t: ^testing.T) {
	arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	folder, path, made := initialized_package(t)
	if !made {return}
	defer remove_package(folder)

	whole, refused := snapshot(path, folder)
	testing.expect_value(t, refused, "")
	testing.expect_value(t, len(whole.workflows), 1)
	if len(whole.workflows) != 1 {return}
	testing.expect_value(t, string(whole.workflows[0].bytes), STAGED_WORKFLOW)
	testing.expect(t, whole.workflows[0].id == "example" && whole.workflows[0].path == "")
	testing.expect(t, whole.version == "0.1.0" && len(whole.dependencies) == 0)

	// Every refused copy refuses the whole result.
	for k in 1 ..< 64 {
		state := Nth_Refusal{backing = context.allocator, refuse_at = k}
		s, problem := snapshot(path, folder, mem.Allocator{refuse_nth, &state})
		if state.calls < k {
			testing.expect_value(t, problem, "")
			testing.expect_value(t, s.digest, whole.digest)
			break
		}
		testing.expect(t, problem != "", "a partial snapshot")
		testing.expect(t, s.name == "" && s.digest == "" && s.workflows == nil && s.dependencies == nil)
	}

	root, found := open_dir(path)
	if !testing.expect(t, found == .Found) {return}
	defer close_fd(root)
	p, problem := inspect(root, nil, replace_definition)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, p.digest, whole.digest)
	testing.expect_value(t, len(p.definitions), 1)
	if len(p.definitions) == 1 {testing.expect_value(t, string(p.definitions[0].bytes), STAGED_WORKFLOW)}
	// The replacement is on disk, and the next validation sees it as a mismatch.
	_, later := snapshot(path, folder)
	testing.expect_value(t, later, "package digest mismatch")

	// A selection the framing skips has no covered bytes.
	hidden := join(path, ".git")
	testing.expect(t, posix.mkdir(cstr(hidden), transmute(posix.mode_t)u16(0o700)) == .OK)
	inside, opened := open_dir(hidden)
	if !testing.expect(t, opened == .Found) {return}
	_, wrote := create_file(inside, "workflow.json", STAGED_WORKFLOW)
	testing.expect(t, wrote)
	close_fd(inside)
	integrity := object({"algorithm", "digest", "format"}, {str("sha256"), str(whole.digest), str("noko-pkg-sha256-v1")})
	manifest := object({"integrity", "name", "version", "workflowDirectory"}, {integrity, str(whole.name), str("0.1.0"), str(".git")})
	posix.unlinkat(posix.FD(root), "noko-package.json", {})
	_, wrote = create_file(root, "noko-package.json", encode_json(manifest, true))
	testing.expect(t, wrote)
	_, unframed := snapshot(path, folder)
	testing.expect_value(t, unframed, "missing workflow definition: .git/workflow.json")
	refused_scratch_cases(t)
}

// Digests computed outside this package from the documented framing of the
// manifest below and the two definitions.
@(private = "file")
ROOT_DEFINITION :: `{"id":"root","nodes":[]}` + "\n"
@(private = "file")
NESTED_DEFINITION :: `{"id":"nested","nodes":[]}` + "\n"
@(private = "file")
LISTED_DIGEST :: "sha256:d249e4ea23128ebda6ad51e6e48e008fbfd9f44a7ec6bbd0c6819214071a1de8"
@(private = "file")
UNLISTED_DIGEST :: "sha256:040108ba6e11568d7c46498c8d1ca233bfddf4bd51d70a992485bcebe2fce6c8"
@(private = "file")
LISTED_MANIFEST :: `{"name":"fixture","version":"1.0.0","dependencies":["dep"],"workflowDirectory":"flows","workflows":["nested"],` +
	`"integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":"` + LISTED_DIGEST + `"}}`
@(private = "file")
UNLISTED_MANIFEST :: `{"name":"fixture","version":"1.0.0","dependencies":["dep"],"workflowDirectory":"flows",` +
	`"integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":"` + UNLISTED_DIGEST + `"}}`

// Refuses once the growth of exactly size bytes asked for by procedure, after
// skip such requests; paired also demands the size of the request before it.
@(private = "file")
Site_Refusal :: struct {
	backing:                      mem.Allocator,
	procedure:                    string,
	size, paired, skip, previous: int,
	hits:                         int,
}

@(private = "file")
refuse_site :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Site_Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 && loc.procedure == s.procedure {
			previous := s.previous
			s.previous = size
			if s.hits == 0 && size == s.size && (s.paired == 0 || previous == s.paired) {
				if s.skip > 0 {
					s.skip -= 1
				} else {
					s.hits += 1
					return nil, .Out_Of_Memory
				}
			}
		}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
listed_package :: proc(t: ^testing.T, folder, name, manifest: string) -> (path: string, ok: bool) {
	path = join(folder, name)
	flows := join(path, "flows")
	nested := join(flows, "nested")
	for directory in ([]string{path, flows, nested}) {
		if !testing.expect(t, posix.mkdir(cstr(directory), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	}
	files := [3][3]string {
		{path, "noko-package.json", manifest},
		{flows, "workflow.json", ROOT_DEFINITION},
		{nested, "workflow.json", NESTED_DEFINITION},
	}
	for file in files {
		dir, found := open_dir(file[0])
		if !testing.expect(t, found == .Found) {return}
		_, wrote := create_file(dir, file[1], file[2])
		close_fd(dir)
		if !testing.expect(t, wrote) {return}
	}
	return path, true
}

// A refusal inside the working memory refuses the whole snapshot, although the
// caller's allocator is healthy and every later request succeeds. Without it a
// lost selection falls back to the root definition of the same digest.
@(private = "file")
refused_scratch_cases :: proc(t: ^testing.T) {
	temporary := string(posix.getenv("TMPDIR"))
	if temporary == "" {temporary = DEFAULT_TEMPORARY}
	base, resolved := real_path(temporary)
	if !testing.expect(t, resolved) {return}
	pattern := join(base, "pkgcli-scratch-test.XXXXXXXX")
	buffer := make([]u8, len(pattern) + 1)
	copy(buffer, pattern)
	if !testing.expect(t, posix.mkdtemp(raw_data(buffer)) != nil) {return}
	folder := string(buffer[:len(pattern)])
	defer remove_package(folder)
	listed, listed_ok := listed_package(t, folder, "listed", LISTED_MANIFEST)
	unlisted, unlisted_ok := listed_package(t, folder, "unlisted", UNLISTED_MANIFEST)
	if !listed_ok || !unlisted_ok {return}

	scratch: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&scratch) == nil) {return}
	defer vmem.arena_destroy(&scratch)

	// The clean controls.
	clean, problem := snapshot_within(listed, folder, vmem.arena_allocator(&scratch), context.allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, clean.digest, LISTED_DIGEST)
	testing.expect(t, len(clean.dependencies) == 1 && clean.dependencies[0] == "dep")
	if testing.expect_value(t, len(clean.workflows), 1) {
		testing.expect_value(t, clean.workflows[0].id, "nested")
		testing.expect_value(t, clean.workflows[0].path, "flows/nested")
		testing.expect_value(t, string(clean.workflows[0].bytes), NESTED_DEFINITION)
	}
	fallback, fallback_problem := snapshot_within(unlisted, folder, vmem.arena_allocator(&scratch), context.allocator)
	testing.expect_value(t, fallback_problem, "")
	testing.expect(t, len(fallback.workflows) == 1 && fallback.workflows[0].id == "root" && fallback.workflows[0].path == "flows")

	Case :: struct {
		name, path, procedure: string,
		size, paired, skip:    int,
	}
	TEXT :: 8 * size_of(string)
	cases := []Case {
		{"first selection", listed, "add", TEXT, 0, 0},
		{"second inspection", listed, "add", TEXT, 0, 1},
		{"base join", listed, "add", len("flows/nested"), 0, 0},
		{"dependency", listed, "dependency_list", 8 * size_of(view.Dependency), 0, 0},
		{"fallback", unlisted, "selection_paths", TEXT, 0, 0},
		{"paired object items", listed, "parse_value", 8 * size_of(Value), TEXT, 0},
	}
	for c in cases {
		vmem.arena_free_all(&scratch)
		state := Site_Refusal{backing = vmem.arena_allocator(&scratch), procedure = c.procedure, size = c.size, paired = c.paired, skip = c.skip}
		s, refused := snapshot_within(c.path, folder, mem.Allocator{refuse_site, &state}, context.allocator)
		testing.expectf(t, state.hits == 1, "%s: the site was not reached", c.name)
		testing.expectf(t, refused == SNAPSHOT_MEMORY, "%s: %q", c.name, refused)
		testing.expectf(t, s.name == "" && s.digest == "" && s.workflows == nil && s.dependencies == nil, "%s: partial snapshot", c.name)
	}
}

// One registry `r` whose ID names two local roots: the configured path and the
// sibling folder of the configuration root.
@(private = "file")
write_index :: proc(t: ^testing.T, root, version, kind: string) -> bool {
	dir, found := open_dir(root)
	if !testing.expect(t, found == .Found) {return false}
	defer close_fd(dir)
	posix.unlinkat(posix.FD(dir), "registry-index.json", {})
	text := strings.concatenate({
		`{"packages":[{"name":"aaa","directory":"packages/aaa","version":"1.0.0"},`,
		`{"name":"fixture","directory":"packages/fixture","version":"`, version, `"`, kind, `}]}`,
	})
	_, wrote := create_file(dir, "registry-index.json", text)
	return testing.expect(t, wrote)
}

// Refuses the ordinal-th allocation made by one procedure.
@(private = "file")
Procedure_Refusal :: struct {
	backing:       mem.Allocator,
	procedure:     string,
	ordinal, seen: int,
}

@(private = "file")
refuse_in_procedure :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Procedure_Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 && loc.procedure == s.procedure {
			s.seen += 1
			if s.seen == s.ordinal {return nil, .Out_Of_Memory}
		}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

// A list, row or paired member that cannot be held refuses the offer and the
// search in either sample: no crash, no offer and no partial output.
@(private = "file")
refused_sample_cases :: proc(t: ^testing.T, cwd, home, root: string, wanted: Offer) {
	// A plugin list to shape and a workflow directory to infer an ID from.
	if !write_index(t, root, "1.0.0", `,"workflow":{"directory":"flows/demo"},"plugins":[{"name":"p1"}]`) {return}
	query := Offer_Query{name = "fixture"}
	command, usage := parse_command({"search", "fixture", "--output", "json"})
	if !testing.expect_value(t, usage, "") {return}
	healthy_code, healthy, _ := run_search(command, cwd, home)
	testing.expect_value(t, healthy_code, 0)
	testing.expect(t, strings.contains(healthy, `"workflowIds":["demo"]`), healthy)

	// The last site holds the printed rows, which an offer lookup does not build.
	sites := []string{"search_roots", "shaped", "add_hit", "text_list", "field", "search_once"}
	for site, index in sites {
		refused := 0
		for ordinal in 1 ..< 10_000 {
			if site == "search_once" {break}
			state := Procedure_Refusal{backing = context.allocator, procedure = site, ordinal = ordinal}
			offer, status := read_offer(query, cwd, home, mem.Allocator{refuse_in_procedure, &state}, context.allocator)
			if state.seen < ordinal {
				testing.expect_value(t, status, Offer_Status.Found)
				testing.expect_value(t, offer, wanted)
				break
			}
			refused += 1
			if !testing.expectf(t, status == .Memory && offer == {}, "%s %d: %v", site, ordinal, status) {break}
		}
		testing.expectf(t, refused > 0 || index == len(sites) - 1, "%s never refused an offer", site)

		refused = 0
		for ordinal in 1 ..< 10_000 {
			state := Procedure_Refusal{backing = context.allocator, procedure = site, ordinal = ordinal}
			code: int
			out: string
			{
				context.allocator = mem.Allocator{refuse_in_procedure, &state}
				code, out, _ = run_search(command, cwd, home)
			}
			if state.seen < ordinal {
				testing.expect_value(t, code, 0)
				testing.expect_value(t, out, healthy)
				break
			}
			refused += 1
			if !testing.expectf(t, code != 0 && out == "", "%s %d: %d %q", site, ordinal, code, out) {break}
		}
		testing.expectf(t, refused > 0, "%s never refused a search", site)
	}
}

// The offer lookup reports the same identity every time, never picks between two
// roots, also past the display limit, owns its texts and leaves search alone.
@(private = "file")
offer_cases :: proc(t: ^testing.T) {
	arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	temporary := string(posix.getenv("TMPDIR"))
	if temporary == "" {temporary = DEFAULT_TEMPORARY}
	base, resolved := real_path(temporary)
	if !testing.expect(t, resolved) {return}
	pattern := join(base, "pkgcli-offer-test.XXXXXXXX")
	buffer := make([]u8, len(pattern) + 1)
	copy(buffer, pattern)
	if !testing.expect(t, posix.mkdtemp(raw_data(buffer)) != nil) {return}
	folder := string(buffer[:len(pattern)])
	defer remove_package(folder)
	cwd, home := join(folder, "project"), join(folder, "home")
	first_root, second_root := join(cwd, "a"), join(folder, "project-packages")
	config := join(cwd, ".noko")
	packages := join(config, "workflow-packages")
	for directory in ([]string{cwd, home, config, packages, first_root}) {
		if !testing.expect(t, posix.mkdir(cstr(directory), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	}
	dir, opened := open_dir(packages)
	if !testing.expect(t, opened == .Found) {return}
	_, wrote := create_file(dir, "registries.json", `{"registries":[{"id":"r","url":"https://github.com/o/r","localPath":"a"}]}`)
	close_fd(dir)
	if !testing.expect(t, wrote) || !write_index(t, first_root, "1.0.0", "") {return}

	query := Offer_Query{name = "fixture"}
	wanted := Offer{"r", first_root, "packages/fixture", "workflow", "fixture", "1.0.0"}
	for _ in 0 ..< 2 {
		offer, status := find_offer(query, cwd, home, context.allocator)
		testing.expect_value(t, status, Offer_Status.Found)
		testing.expect_value(t, offer, wanted)
		offer_destroy(&offer, context.allocator)
	}
	_, status := find_offer({name = "fixture", version = "2.0.0"}, cwd, home, context.allocator)
	testing.expect_value(t, status, Offer_Status.Missing)
	_, status = find_offer({name = "absent"}, cwd, home, context.allocator)
	testing.expect_value(t, status, Offer_Status.Missing)

	refused_sample_cases(t, cwd, home, first_root, wanted)
	if !write_index(t, first_root, "1.0.0", "") {return}

	// Every refused copy refuses the whole offer.
	for k in 1 ..= 7 {
		state := Nth_Refusal{backing = context.allocator, refuse_at = k}
		offer, result := find_offer(query, cwd, home, mem.Allocator{refuse_nth, &state})
		if k <= 6 {
			testing.expect_value(t, result, Offer_Status.Memory)
			testing.expect_value(t, offer, Offer{})
		} else {
			testing.expect_value(t, result, Offer_Status.Found)
			testing.expect_value(t, offer, wanted)
		}
	}

	// A second root with the same ID, directory, name and version.
	if !testing.expect(t, posix.mkdir(cstr(second_root), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	if !write_index(t, second_root, "1.0.0", "") {return}
	shown := run({"search", "--limit", "1", "--output", "json"}, cwd, home, context.allocator)
	testing.expect_value(t, shown.code, 0)
	testing.expect_value(t, strings.count(shown.out, `"name"`), 1)
	testing.expect(t, strings.contains(shown.out, "aaa") && !strings.contains(shown.out, "fixture"), shown.out)
	all := run({"search", "fixture", "--output", "json"}, cwd, home, context.allocator)
	testing.expect_value(t, strings.count(all.out, `"name"`), 1)
	_, status = find_offer(query, cwd, home, context.allocator)
	testing.expect_value(t, status, Offer_Status.Ambiguous)
	after := run({"search", "fixture", "--output", "json"}, cwd, home, context.allocator)
	testing.expect_value(t, after.out, all.out)

	// A supplied version tells them apart, and the kind is normalized.
	if !write_index(t, second_root, "2.0.0", `,"kind":"node-addon"`) {return}
	_, status = find_offer(query, cwd, home, context.allocator)
	testing.expect_value(t, status, Offer_Status.Ambiguous)
	offer, found := find_offer({name = "fixture", version = "2.0.0"}, cwd, home, context.allocator)
	testing.expect_value(t, found, Offer_Status.Found)
	testing.expect_value(t, offer, Offer{"r", second_root, "packages/fixture", "plugin", "fixture", "2.0.0"})
}

@(private = "file")
Disk_Identity :: struct {
	bytes:    string,
	dev, ino: u64,
}

@(private = "file")
disk_identity :: proc(t: ^testing.T, folder, name: string) -> (id: Disk_Identity) {
	dir, found := open_dir(folder)
	if !testing.expect(t, found == .Found) {return}
	defer close_fd(dir)
	data, _, result := read_at(dir, name, CONFIG_LIMIT)
	if !testing.expect(t, result == .Found) {return}
	m, at := stat_at(dir, name)
	if !testing.expect(t, at == .Found) {return}
	return {string(data), u64(m.dev), u64(m.ino)}
}

// Runs one registry command with the writer's own allocator refused at the
// ordinal-th allocation made by field.
@(private = "file")
refused_write :: proc(c: Command, cwd: string, ordinal: int) -> (code: int, out: string, seen: int) {
	state := Procedure_Refusal{backing = context.allocator, procedure = "field", ordinal = ordinal}
	context.allocator = mem.Allocator{refuse_in_procedure, &state}
	context.temp_allocator = context.allocator
	if c.verb == .Registry_Add {
		code, out, _ = run_registry_add(c, cwd)
	} else {
		code, out, _ = run_registry_remove(c, cwd)
	}
	return code, out, state.seen
}

// The last member list of the locked proposal cannot be held: the proposal
// would be an empty object, and nothing may reach the destination.
@(private = "file")
registry_write_cases :: proc(t: ^testing.T) {
	arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	folder, _, made := initialized_package(t)
	if !made {return}
	defer remove_package(folder)
	config := join(folder, ".noko")
	packages := join(config, "workflow-packages")
	for directory in ([]string{config, packages}) {
		if !testing.expect(t, posix.mkdir(cstr(directory), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	}
	dir, opened := open_dir(packages)
	if !testing.expect(t, opened == .Found) {return}
	_, wrote := create_file(dir, "registries.json", `{"registries":[{"id":"one","url":"https://github.com/o/one","defaultBranch":"main"}]}`)
	close_fd(dir)
	if !testing.expect(t, wrote) {return}

	add, add_usage := parse_command({"registry", "add", "two", "https://github.com/o/two"})
	checked_add, checked_usage := parse_command({"registry", "add", "two", "https://github.com/o/two", "--check"})
	remove, remove_usage := parse_command({"registry", "remove", "two"})
	checked_remove, checked_remove_usage := parse_command({"registry", "remove", "two", "--check"})
	if !testing.expect(t, add_usage == "" && checked_usage == "" && remove_usage == "" && checked_remove_usage == "") {return}

	// A checked run proposes once: two rows and the outer object, each with a
	// key list and an item list.
	code, _, seen := refused_write(checked_add, folder, 0)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, seen, 6)

	// The first proposal is whole; the last list of the second one is refused.
	before := disk_identity(t, packages, "registries.json")
	out: string
	code, out, seen = refused_write(add, folder, 12)
	testing.expect_value(t, seen, 12)
	testing.expect(t, code != 0 && out == "")
	testing.expect_value(t, disk_identity(t, packages, "registries.json"), before)

	code, _, _ = refused_write(add, folder, 0)
	testing.expect_value(t, code, 0)
	added := disk_identity(t, packages, "registries.json")
	v, parsed := parse_json(transmute([]u8)added.bytes)
	list, has := get(v, "registries")
	if !testing.expect(t, parsed && has && len(list.items) == 2) {return}
	now := text_of(list.items[1], "registeredAt")
	testing.expect_value(t, len(now), len("2006-01-02T15:04:05Z"))
	expected := strings.concatenate({
		"{\n  \"registries\": [\n    {\n      \"id\": \"one\",\n      \"url\": \"https://github.com/o/one\",\n      \"defaultBranch\": \"main\"\n    },\n",
		"    {\n      \"id\": \"two\",\n      \"url\": \"https://github.com/o/two\",\n      \"defaultBranch\": \"main\",\n",
		"      \"registeredAt\": \"", now, "\",\n      \"updatedAt\": \"", now, "\"\n    }\n  ]\n}",
	})
	testing.expect_value(t, added.bytes, expected)

	// Removal keeps one row: its two lists and the outer two, per proposal.
	code, _, seen = refused_write(checked_remove, folder, 0)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, seen, 4)
	code, out, seen = refused_write(remove, folder, 8)
	testing.expect_value(t, seen, 8)
	testing.expect(t, code != 0 && out == "")
	testing.expect_value(t, disk_identity(t, packages, "registries.json"), added)

	code, _, _ = refused_write(remove, folder, 0)
	testing.expect_value(t, code, 0)
	testing.expect_value(
		t,
		disk_identity(t, packages, "registries.json").bytes,
		"{\n  \"registries\": [\n    {\n      \"id\": \"one\",\n      \"url\": \"https://github.com/o/one\",\n      \"defaultBranch\": \"main\"\n    }\n  ]\n}",
	)
}

// The list output, the generated index and the record texts are whole or
// refused at every allocation that builds their rows and members.
@(private = "file")
registry_text_cases :: proc(t: ^testing.T) {
	arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	folder, _, made := initialized_package(t)
	if !made {return}
	defer remove_package(folder)
	config := join(folder, ".noko")
	packages := join(config, "workflow-packages")
	indexed := join(folder, "packages")
	for directory in ([]string{config, packages, indexed}) {
		if !testing.expect(t, posix.mkdir(cstr(directory), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	}
	dir, opened := open_dir(packages)
	if !testing.expect(t, opened == .Found) {return}
	_, wrote := create_file(dir, "registries.json", `{"registries":[{"id":"one","url":"https://github.com/o/one"},{"id":"two","url":"https://github.com/o/two"}]}`)
	close_fd(dir)
	if !testing.expect(t, wrote) {return}
	initialized := run({"init", join(indexed, "pkg")}, folder, "", context.allocator)
	if !testing.expect_value(t, initialized.code, 0) {return}

	list, usage := parse_command({"registry", "list", "--output", "json"})
	if !testing.expect_value(t, usage, "") {return}
	healthy_code, healthy, _ := run_registry_list(list, folder)
	testing.expect_value(t, healthy_code, 0)
	testing.expect_value(
		t,
		healthy,
		"{\"registries\":[{\"defaultBranch\":\"main\",\"id\":\"one\",\"url\":\"https://github.com/o/one\"},{\"defaultBranch\":\"main\",\"id\":\"two\",\"url\":\"https://github.com/o/two\"}]}\n",
	)
	for ordinal in 1 ..< 10_000 {
		state := Nth_Refusal{backing = context.allocator, refuse_at = ordinal}
		code: int
		out: string
		{
			context.allocator = mem.Allocator{refuse_nth, &state}
			context.temp_allocator = context.allocator
			code, out, _ = run_registry_list(list, folder)
		}
		if state.calls < ordinal {
			testing.expect_value(t, out, healthy)
			break
		}
		if !testing.expectf(t, code != 0 && out == "", "list %d: %d %q", ordinal, code, out) {break}
	}

	indexing := Indexing{root = folder, id = "local"}
	content, _, problem := generate_index(&indexing)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect(t, strings.contains(content, `"directory": "packages/pkg"`), content)
	for site in ([]string{"field", "package_row", "gather_packages", "find_candidates"}) {
		refused := 0
		for ordinal in 1 ..< 10_000 {
			state := Procedure_Refusal{backing = context.allocator, procedure = site, ordinal = ordinal}
			shortened, evidence, failed: string
			{
				context.allocator = mem.Allocator{refuse_in_procedure, &state}
				context.temp_allocator = context.allocator
				shortened, evidence, failed = generate_index(&indexing)
			}
			if state.seen < ordinal {
				testing.expect_value(t, shortened, content)
				break
			}
			refused += 1
			if !testing.expectf(t, failed == "out of memory" && shortened == "" && evidence == "", "%s %d: %q", site, ordinal, failed) {break}
		}
		testing.expectf(t, refused > 0, "%s never refused an index", site)
	}

	// The record has one key list and one item list.
	DIGEST :: "sha256:0000000000000000000000000000000000000000000000000000000000000000"
	_, compact, staged, prepared := prepare_record("demo", "local", DIGEST)
	testing.expect(t, prepared)
	testing.expect_value(t, compact, "{\"packageName\":\"demo\",\"registryId\":\"local\",\"sourcePath\":\"packages/demo\",\"checksum\":\"" + DIGEST + "\"}\n")
	testing.expect_value(t, staged, "{\n  \"packageName\": \"demo\",\n  \"registryId\": \"local\",\n  \"sourcePath\": \"packages/demo\",\n  \"checksum\": \"" + DIGEST + "\"\n}\n")
	for ordinal in 1 ..= 2 {
		state := Procedure_Refusal{backing = context.allocator, procedure = "field", ordinal = ordinal}
		short_compact, short_staged: string
		whole: bool
		{
			context.allocator = mem.Allocator{refuse_in_procedure, &state}
			context.temp_allocator = context.allocator
			_, short_compact, short_staged, whole = prepare_record("demo", "local", DIGEST)
		}
		testing.expect_value(t, state.seen >= ordinal, true)
		testing.expect(t, !whole && short_compact == "" && short_staged == "")
	}
}
