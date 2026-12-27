#+test
#+build darwin
package pkgcli

import "base:runtime"
import "core:mem"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import reg "../pkgregistry"
import view "../pkgview"
import archives "../pkgarchive/testarchive"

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
	installed_scope_cases(t)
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

// A sweep proves something only when it refused at least once and then ran a
// call that is healthy in every observed result.
@(private = "file")
swept :: proc(refused: int, healthy: bool) -> bool {
	return refused > 0 && healthy
}

@(private = "file")
healthy_offer :: proc(status: Offer_Status, offer, wanted: Offer) -> bool {
	return status == .Found && offer == wanted
}

@(private = "file")
healthy_index :: proc(content, evidence, failed, wanted_content, wanted_evidence: string) -> bool {
	return failed == "" && content == wanted_content && evidence == wanted_evidence && wanted_evidence != ""
}

// Refuses each allocation of one index procedure in turn, at most cap - 1 times.
@(private = "file")
index_sweep :: proc(t: ^testing.T, x: ^Indexing, site: string, cap: int, content, evidence: string) -> (refused: int, healthy: bool) {
	for ordinal in 1 ..< cap {
		state := Procedure_Refusal{backing = context.allocator, procedure = site, ordinal = ordinal}
		shortened, proof, failed: string
		{
			context.allocator = mem.Allocator{refuse_in_procedure, &state}
			context.temp_allocator = context.allocator
			shortened, proof, failed = generate_index(x)
		}
		if state.seen < ordinal {
			return refused, healthy_index(shortened, proof, failed, content, evidence)
		}
		refused += 1
		if !testing.expectf(t, failed == "out of memory" && shortened == "" && proof == "", "%s %d: %q", site, ordinal, failed) {break}
	}
	return refused, false
}

// An unconfigured repository URL builds its registry row and ID while the offer
// and the search are read. Either refused yields no offer and no output.
@(private = "file")
refused_url_row_cases :: proc(t: ^testing.T, cwd, home: string) {
	URL :: "https://github.com/nobody/else"
	folder := home
	for part in ([]string{".noko", "registries", "github-nobody-else"}) {
		folder = join(folder, part)
		if !testing.expect(t, posix.mkdir(cstr(folder), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	}
	if !write_index(t, folder, "1.0.0", "") {return}
	query := Offer_Query{name = "fixture", registry = URL}
	wanted := Offer{"github-nobody-else", folder, "packages/fixture", "workflow", "fixture", "1.0.0"}
	command, usage := parse_command({"search", "fixture", "--registry", URL, "--output", "json"})
	if !testing.expect_value(t, usage, "") {return}
	code, healthy, diagnostic := run_search(command, cwd, home)
	testing.expect_value(t, diagnostic, "")
	testing.expect_value(t, code, 0)
	// The printed row is the selected package alone. It names no registry or root:
	// the offer and the generated registry row below do.
	testing.expect_value(
		t,
		healthy,
		`{"packages":[{"addons":[],"backends":[],"dependencies":[],"directory":"packages/fixture","kind":"workflow","name":"fixture","plugins":[],"requiredEnvironment":[],"tags":[],"version":"1.0.0","workflowIds":[]}]}` + "\n",
	)
	generated, unfound := reg.select_rows(nil, URL, context.allocator)
	if testing.expect(t, unfound == "" && len(generated) == 1, unfound) {
		row := generated[0]
		testing.expect_value(t, row.id, "github-nobody-else")
		testing.expect_value(t, row.url, URL)
		testing.expect_value(t, row.branch, "main")
	}
	offer, status := read_offer(query, cwd, home, context.allocator, context.allocator)
	testing.expectf(t, healthy_offer(status, offer, wanted), "%v %v", status, offer)

	for ordinal in 1 ..= 2 {
		state := Procedure_Refusal{backing = context.allocator, procedure = "select_rows", ordinal = ordinal}
		offer, status = read_offer(query, cwd, home, mem.Allocator{refuse_in_procedure, &state}, context.allocator)
		testing.expect(t, state.seen >= ordinal)
		testing.expectf(t, status == .Memory && offer == {}, "row %d: %v", ordinal, status)
		state.seen = 0
		out: string
		{
			context.allocator = mem.Allocator{refuse_in_procedure, &state}
			code, out, _ = run_search(command, cwd, home)
		}
		testing.expect(t, state.seen >= ordinal)
		testing.expectf(t, code != 0 && out == "", "row %d: %d %q", ordinal, code, out)
	}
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
		// The printed rows are built by a search only.
		if index != len(sites) - 1 {
			refused, healed := 0, false
			for ordinal in 1 ..< 10_000 {
				state := Procedure_Refusal{backing = context.allocator, procedure = site, ordinal = ordinal}
				offer, status := read_offer(query, cwd, home, mem.Allocator{refuse_in_procedure, &state}, context.allocator)
				if state.seen < ordinal {
					healed = healthy_offer(status, offer, wanted)
					break
				}
				refused += 1
				if !testing.expectf(t, status == .Memory && offer == {}, "%s %d: %v", site, ordinal, status) {break}
			}
			testing.expectf(t, swept(refused, healed), "%s: %d offers refused, healthy %v", site, refused, healed)
		}

		refused, healed := 0, false
		for ordinal in 1 ..< 10_000 {
			state := Procedure_Refusal{backing = context.allocator, procedure = site, ordinal = ordinal}
			code: int
			out: string
			{
				context.allocator = mem.Allocator{refuse_in_procedure, &state}
				code, out, _ = run_search(command, cwd, home)
			}
			if state.seen < ordinal {
				healed = code == 0 && out == healthy
				break
			}
			refused += 1
			if !testing.expectf(t, code != 0 && out == "", "%s %d: %d %q", site, ordinal, code, out) {break}
		}
		testing.expectf(t, swept(refused, healed), "%s: %d searches refused, healthy %v", site, refused, healed)
	}

	// The predicates refuse a cap that stops after a refusal, a wrong healthy
	// status and absent evidence.
	testing.expect(t, swept(1, true) && !swept(1, false) && !swept(0, true))
	testing.expect(t, healthy_offer(.Found, wanted, wanted) && !healthy_offer(.Memory, wanted, wanted) && !healthy_offer(.Found, {}, wanted))
	testing.expect(t, healthy_index("c", "e", "", "c", "e") && !healthy_index("c", "", "", "c", "e") && !healthy_index("c", "", "", "c", ""))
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
	refused_url_row_cases(t, cwd, home)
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

	indexless_cases(t)
	paired_listing_cases(t)
}

// A project whose one registry r names the root "a", and the second root that
// every project has beside it. lifetime: all texts live in the context allocator.
@(private = "file")
Two_Roots :: struct {
	folder, cwd, home, first, second: string,
}

@(private = "file")
two_roots :: proc(t: ^testing.T) -> (w: Two_Roots, ok: bool) {
	temporary := string(posix.getenv("TMPDIR"))
	if temporary == "" {temporary = DEFAULT_TEMPORARY}
	base, resolved := real_path(temporary)
	if !testing.expect(t, resolved) {return}
	pattern := join(base, "pkgcli-listing-test.XXXXXXXX")
	buffer := make([]u8, len(pattern) + 1)
	copy(buffer, pattern)
	if !testing.expect(t, posix.mkdtemp(raw_data(buffer)) != nil) {return}
	w.folder = string(buffer[:len(pattern)])
	w.cwd, w.home = join(w.folder, "project"), join(w.folder, "home")
	w.first, w.second = join(w.cwd, "a"), join(w.folder, "project-packages")
	config := join(w.cwd, ".noko")
	packages := join(config, "workflow-packages")
	for directory in ([]string{w.cwd, w.home, config, packages, w.first}) {
		if !testing.expect(t, posix.mkdir(cstr(directory), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	}
	dir, opened := open_dir(packages)
	if !testing.expect(t, opened == .Found) {return}
	_, wrote := create_file(dir, "registries.json", `{"registries":[{"id":"r","url":"https://github.com/o/r","localPath":"a"}]}`)
	close_fd(dir)
	return w, testing.expect(t, wrote)
}

// root/packages/fixture as `init` writes it, version 0.1.0, in a root without an index.
@(private = "file")
browsed_root :: proc(t: ^testing.T, w: Two_Roots, root: string) -> bool {
	packages := join(root, "packages")
	for directory in ([]string{root, packages}) {
		if posix.mkdir(cstr(directory), transmute(posix.mode_t)u16(0o700)) == .OK {continue}
		dir, at := open_dir(directory)
		if !testing.expect(t, at == .Found) {return false}
		close_fd(dir)
	}
	o := run({"init", join(packages, "fixture")}, w.folder, "")
	return testing.expect_value(t, o.code, 0)
}

@(private = "file")
indexed_root :: proc(t: ^testing.T, root, title: string) -> bool {
	posix.mkdir(cstr(root), transmute(posix.mode_t)u16(0o700))
	dir, found := open_dir(root)
	if !testing.expect(t, found == .Found) {return false}
	defer close_fd(dir)
	posix.unlinkat(posix.FD(dir), "registry-index.json", {})
	text := strings.concatenate({
		`{"packages":[{"name":"fixture","directory":"packages/fixture","version":"0.1.0","title":"`, title,
		`","description":"about `, title, `","tags":["t"],"workflowIds":["`, title, `-flow"]}]}`,
	})
	_, wrote := create_file(dir, "registry-index.json", text)
	return testing.expect(t, wrote)
}

// The one row of the listing, or nothing.
@(private = "file")
listed_is :: proc(t: ^testing.T, w: Two_Roots, choice: Offer_Choice, root, title: string, loc := #caller_location) {
	rows, status := find_listing({}, w.cwd, w.home, context.allocator)
	defer listing_destroy(rows, context.allocator)
	if !testing.expect_value(t, status, Offer_Status.Found, loc = loc) || !testing.expect_value(t, len(rows), 1, loc = loc) {return}
	row := rows[0]
	testing.expect_value(t, row.choice, choice, loc = loc)
	registry := "r" if choice == .Installable else ""
	testing.expect_value(t, row.offer, Offer{registry, root, "packages/fixture", "workflow", "fixture", "0.1.0"}, loc = loc)
	testing.expect_value(t, row.title, title, loc = loc)
}

// A root without an index is browsed and never offered: discover skips it.
@(private = "file")
indexless_cases :: proc(t: ^testing.T) {
	// Alone.
	alone, made := two_roots(t)
	if !made {return}
	defer remove_package(alone.folder)
	if !browsed_root(t, alone, alone.first) {return}
	listed_is(t, alone, .Browse_Only, "", "")
	shown := run({"search", "--output", "json"}, alone.cwd, alone.home, context.allocator)
	testing.expectf(t, shown.code == 0 && strings.contains(shown.out, `"name":"fixture"`), "%q %q", shown.out, shown.err)
	_, status := find_offer({name = "fixture"}, alone.cwd, alone.home, context.allocator)
	testing.expect_value(t, status, Offer_Status.Missing)
	listed_offers(t, {}, alone.cwd, alone.home, {})

	// A later root with an index under the same registry, name and directory, and
	// the reverse order. Either way the row and its offer are the indexed ones.
	for indexed_first in ([2]bool{false, true}) {
		w, ok := two_roots(t)
		if !ok {return}
		defer remove_package(w.folder)
		indexed, browsed := w.second, w.first
		if indexed_first {indexed, browsed = w.first, w.second}
		if !browsed_root(t, w, browsed) || !indexed_root(t, indexed, "Indexed") {return}
		listed_is(t, w, .Installable, indexed, "Indexed")
		listed_offers(t, {}, w.cwd, w.home, {Offer{"r", indexed, "packages/fixture", "workflow", "fixture", "0.1.0"}})
		offer, found := find_offer({name = "fixture"}, w.cwd, w.home, context.allocator)
		testing.expect_value(t, found, Offer_Status.Found)
		testing.expect_value(t, offer.root, indexed)
		row := run({"search", "--output", "json"}, w.cwd, w.home, context.allocator)
		testing.expect(t, row.code == 0 && strings.contains(row.out, `"title":"Indexed"`), row.out)
	}

	// The control: two indexed roots that show alike name neither.
	w, ok := two_roots(t)
	if !ok {return}
	defer remove_package(w.folder)
	if !indexed_root(t, w.first, "One") {return}
	listed_is(t, w, .Installable, w.first, "One")
	if !indexed_root(t, w.second, "Two") {return}
	listed_is(t, w, .Ambiguous, "", "One")
	// The cut leaves the duplicate of a row out of sight, not out of account.
	cut, status_cut := find_listing({}, w.cwd, w.home, context.allocator, 1)
	defer listing_destroy(cut, context.allocator)
	testing.expect_value(t, status_cut, Offer_Status.Found)
	testing.expect(t, len(cut) == 1 && cut[0].choice == .Ambiguous && cut[0].offer.root == "")
}

// Exchanges two roots at allocation number at of search_roots, or only counts
// those allocations when at is 0.
@(private = "file")
Swapping :: struct {
	backing:            mem.Allocator,
	first, aside, other: cstring, // lifetime: borrowed from the test frame
	seen, at:           int,
}

@(private = "file")
swap_between_samples :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Swapping)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 && loc.procedure == "search_roots" {
			s.seen += 1
			if s.seen == s.at {
				posix.rename(s.first, s.aside)
				posix.rename(s.other, s.first)
				posix.rename(s.aside, s.other)
			}
		}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

// The displayed texts and the identity come from one sample, or nothing does.
@(private = "file")
paired_listing_cases :: proc(t: ^testing.T) {
	w, made := two_roots(t)
	if !made {return}
	defer remove_package(w.folder)
	other := join(w.folder, "other")
	if !indexed_root(t, w.first, "Alpha") || !indexed_root(t, other, "Omega") {return}

	rows, status := find_listing({name = "fixture"}, w.cwd, w.home, context.allocator)
	if testing.expect(t, status == .Found && len(rows) == 1) {
		testing.expect_value(t, rows[0].title, "Alpha")
		testing.expect_value(t, rows[0].description, "about Alpha")
		testing.expect(t, len(rows[0].tags) == 1 && rows[0].tags[0] == "t")
		testing.expect(t, len(rows[0].workflow_ids) == 1 && rows[0].workflow_ids[0] == "Alpha-flow")
		testing.expect_value(t, rows[0].offer.root, w.first)
	}
	listing_destroy(rows, context.allocator)
	rows, status = find_listing({name = "absent"}, w.cwd, w.home, context.allocator)
	testing.expect(t, status == .Missing && rows == nil)

	// The roots change places after the first sample: equal name, version, kind
	// and directory, another title and workflow.
	counting := Swapping{backing = context.allocator}
	steady, steady_status := read_listing({}, w.cwd, w.home, max(u64), mem.Allocator{swap_between_samples, &counting}, context.allocator)
	listing_destroy(steady, context.allocator)
	testing.expect_value(t, steady_status, Offer_Status.Found)
	if !testing.expect(t, counting.seen > 0 && counting.seen % 2 == 0, "the samples were not alike") {return}
	swapping := Swapping{backing = context.allocator, first = cstr(w.first), aside = cstr(join(w.folder, "aside")), other = cstr(other), at = counting.seen / 2 + 1}
	mixed, mixed_status := read_listing({}, w.cwd, w.home, max(u64), mem.Allocator{swap_between_samples, &swapping}, context.allocator)
	testing.expect_value(t, mixed_status, Offer_Status.Unreadable)
	testing.expect(t, mixed == nil)
	rows, status = find_listing({}, w.cwd, w.home, context.allocator)
	if testing.expect(t, status == .Found && len(rows) == 1) {
		testing.expect(t, rows[0].title == "Omega" && rows[0].workflow_ids[0] == "Omega-flow" && rows[0].offer.root == w.first)
	}
	listing_destroy(rows, context.allocator)

	// Every refused scratch allocation and every refused copy lists nothing.
	refused := 0
	for site in ([]string{"search_roots", "shaped", "add_hit", "text_list", "field", "watch_row", "read_listing", "shown_key"}) {
		for ordinal in 1 ..< 10_000 {
			state := Procedure_Refusal{backing = context.allocator, procedure = site, ordinal = ordinal}
			got, result := read_listing({}, w.cwd, w.home, max(u64), mem.Allocator{refuse_in_procedure, &state}, context.allocator)
			if state.seen < ordinal {
				testing.expectf(t, result == .Found && len(got) == 1, "%s: healthy %v", site, result)
				listing_destroy(got, context.allocator)
				break
			}
			refused += 1
			if !testing.expectf(t, result == .Memory && got == nil, "%s %d: %v", site, ordinal, result) {break}
		}
	}
	testing.expect(t, refused > 0)
	for k in 1 ..< 1000 {
		state := Nth_Refusal{backing = context.allocator, refuse_at = k}
		got, result := find_listing({}, w.cwd, w.home, mem.Allocator{refuse_nth, &state})
		if state.calls < k {
			testing.expect(t, result == .Found && k > 8)
			listing_destroy(got, mem.Allocator{refuse_nth, &state})
			break
		}
		if !testing.expectf(t, result == .Memory && got == nil, "copy %d: %v", k, result) {break}
	}
	listing_selection_cases(t)
}

// registries.json of one config root, naming one registry with the root "a".
@(private = "file")
configure :: proc(t: ^testing.T, config_root, id: string) -> bool {
	noko := join(config_root, ".noko")
	folder := join(noko, "workflow-packages")
	for directory in ([]string{config_root, noko, folder, join(config_root, "a")}) {
		posix.mkdir(cstr(directory), transmute(posix.mode_t)u16(0o700))
	}
	dir, found := open_dir(folder)
	if !testing.expect(t, found == .Found) {return false}
	defer close_fd(dir)
	posix.unlinkat(posix.FD(dir), "registries.json", {})
	_, wrote := create_file(dir, "registries.json", strings.concatenate({`{"registries":[{"id":"`, id, `","url":"https://github.com/o/r","localPath":"a"}]}`}))
	return testing.expect(t, wrote)
}

@(private = "file")
index_of :: proc(t: ^testing.T, root: string, rows: ..string) -> bool {
	posix.mkdir(cstr(root), transmute(posix.mode_t)u16(0o700))
	dir, found := open_dir(root)
	if !testing.expect(t, found == .Found) {return false}
	defer close_fd(dir)
	posix.unlinkat(posix.FD(dir), "registry-index.json", {})
	text := strings.concatenate({`{"packages":[`, strings.join(rows, ","), `]}`})
	_, wrote := create_file(dir, "registry-index.json", text)
	return testing.expect(t, wrote)
}

@(private = "file")
index_row :: proc(name, directory, version, title: string) -> string {
	return strings.concatenate({
		`{"name":"`, name, `","directory":"`, directory, `","version":"`, version,
		`","title":"`, title, `","workflowIds":["`, title, `-flow"]}`,
	})
}

// The listing has these titles in this order.
@(private = "file")
listed_titles :: proc(t: ^testing.T, query: Offer_Query, cwd, home: string, limit: u64, titles: []string, loc := #caller_location) {
	rows, status := find_listing(query, cwd, home, context.allocator, limit)
	defer listing_destroy(rows, context.allocator)
	if !testing.expect_value(t, status, Offer_Status.Found, loc = loc) || !testing.expect_value(t, len(rows), len(titles), loc = loc) {return}
	for row, i in rows {
		testing.expect_value(t, row.title, titles[i], loc = loc)
		testing.expect_value(t, row.choice, Offer_Choice.Installable, loc = loc)
		testing.expect_value(t, row.offer.registry, "z" if titles[i] == "Project" else "a", loc = loc)
	}
}

// The listing cuts where `package search` cuts: by name and directory, before
// the identity order of `--all`.
@(private = "file")
listing_selection_cases :: proc(t: ^testing.T) {
	w, made := two_roots(t)
	if !made {return}
	defer remove_package(w.folder)
	if !configure(t, w.cwd, "z") || !configure(t, w.home, "a") {return}
	mine := join(w.home, "a")
	project := index_row("fixture", "a", "0.1.0", "Project")
	user := index_row("fixture", "z", "0.2.0", "User")
	if !index_of(t, w.first, project) || !index_of(t, mine, user) {return}

	for user_scope in ([2]bool{false, true}) {
		scope: string = "user" if user_scope else "project"
		query := Offer_Query{all = true, user_scope = user_scope}
		one := run({"search", "--scope", scope, "--all", "--limit", "1", "--output", "json"}, w.cwd, w.home, context.allocator)
		testing.expectf(t, one.code == 0 && strings.contains(one.out, `"title":"Project"`) && !strings.contains(one.out, `"title":"User"`), "%q %q", one.out, one.err)
		listed_titles(t, query, w.cwd, w.home, 1, {"Project"})
		both := run({"search", "--scope", scope, "--all", "--output", "json"}, w.cwd, w.home, context.allocator)
		first, second := strings.index(both.out, `"title":"User"`), strings.index(both.out, `"title":"Project"`)
		testing.expectf(t, both.code == 0 && first >= 0 && second > first, "%q %q", both.out, both.err)
		listed_titles(t, query, w.cwd, w.home, max(u64), {"User", "Project"})
	}

	// Exact filters select before the cut, past rows that sort earlier.
	if !index_of(t, w.first, index_row("aaa", "0", "0.1.0", "Other"), project) {return}
	listed_titles(t, {all = true, name = "fixture"}, w.cwd, w.home, 1, {"Project"})
	listed_titles(t, {all = true, version = "0.2.0"}, w.cwd, w.home, 1, {"User"})

	// A second root of the same registry shows alike: it is never listed and
	// still leaves the row without a source.
	if !index_of(t, w.second, index_row("fixture", "a", "0.1.0", "Twin")) {return}
	rows, status := find_listing({all = true, name = "fixture"}, w.cwd, w.home, context.allocator, 1)
	defer listing_destroy(rows, context.allocator)
	if !testing.expect_value(t, status, Offer_Status.Found) || !testing.expect_value(t, len(rows), 1) {return}
	testing.expect_value(t, rows[0].title, "Project")
	testing.expect_value(t, rows[0].choice, Offer_Choice.Ambiguous)
	testing.expect(t, rows[0].offer.registry == "" && rows[0].offer.root == "")
}

// Writes the index of root again at allocation number at of search_roots, or
// only counts those allocations when at is 0.
@(private = "file")
Changing_Root :: struct {
	backing:  mem.Allocator,
	root:     string, // lifetime: borrowed from the test frame
	t:        ^testing.T,
	seen, at: int,
}

@(private = "file")
change_between_samples :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := (^Changing_Root)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 && loc.procedure == "search_roots" {
			c.seen += 1
			if c.seen == c.at {
				context.allocator, context.temp_allocator = c.backing, c.backing
				write_index(c.t, c.root, "9.0.0", "")
			}
		}
	}
	return c.backing.procedure(c.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
listed_offers :: proc(t: ^testing.T, query: Offer_Query, cwd, home: string, wanted: []Offer, loc := #caller_location) {
	offers, status := find_offers(query, cwd, home, context.allocator)
	defer offers_destroy(offers, context.allocator)
	testing.expect_value(t, status, Offer_Status.Found if len(wanted) > 0 else .Missing, loc = loc)
	if !testing.expect_value(t, len(offers), len(wanted), loc = loc) {return}
	for offer, i in offers {testing.expect_value(t, offer, wanted[i], loc = loc)}
}

@(test)
find_offers_lists_every_identity :: proc(t: ^testing.T) {
	arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	temporary := string(posix.getenv("TMPDIR"))
	if temporary == "" {temporary = DEFAULT_TEMPORARY}
	base, resolved := real_path(temporary)
	if !testing.expect(t, resolved) {return}
	pattern := join(base, "pkgcli-offers-test.XXXXXXXX")
	buffer := make([]u8, len(pattern) + 1)
	copy(buffer, pattern)
	if !testing.expect(t, posix.mkdtemp(raw_data(buffer)) != nil) {return}
	folder := string(buffer[:len(pattern)])
	defer remove_package(folder)
	cwd, home, empty := join(folder, "project"), join(folder, "home"), join(folder, "empty")
	first_root, second_root := join(cwd, "a"), join(folder, "project-packages")
	config := join(cwd, ".noko")
	packages := join(config, "workflow-packages")
	for directory in ([]string{cwd, home, empty, config, packages, first_root, second_root}) {
		if !testing.expect(t, posix.mkdir(cstr(directory), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	}
	dir, opened := open_dir(packages)
	if !testing.expect(t, opened == .Found) {return}
	_, wrote := create_file(dir, "registries.json", `{"registries":[{"id":"r","url":"https://github.com/o/r","localPath":"a"}]}`)
	close_fd(dir)
	if !testing.expect(t, wrote) || !write_index(t, first_root, "1.0.0", "") || !write_index(t, second_root, "2.0.0", "") {return}

	// The same ID and folder in both roots, and an empty name admits every name.
	first_aaa := Offer{"r", first_root, "packages/aaa", "workflow", "aaa", "1.0.0"}
	second_aaa := Offer{"r", second_root, "packages/aaa", "workflow", "aaa", "1.0.0"}
	first_fixture := Offer{"r", first_root, "packages/fixture", "workflow", "fixture", "1.0.0"}
	second_fixture := Offer{"r", second_root, "packages/fixture", "workflow", "fixture", "2.0.0"}
	listed_offers(t, {}, cwd, home, {first_aaa, first_fixture, second_aaa, second_fixture})
	listed_offers(t, {name = "fixture"}, cwd, home, {first_fixture, second_fixture})
	listed_offers(t, {name = "fixture", version = "2.0.0"}, cwd, home, {second_fixture})
	listed_offers(t, {version = "2.0.0"}, cwd, home, {second_fixture})
	listed_offers(t, {name = "absent"}, cwd, home, {})

	// Every refused scratch allocation of the named procedures, and every refused
	// copy, is .Memory without offers.
	refused := 0
	for site in ([]string{"search_roots", "shaped", "add_hit", "text_list", "field", "watch_row", "read_offers"}) {
		for ordinal in 1 ..< 10_000 {
			state := Procedure_Refusal{backing = context.allocator, procedure = site, ordinal = ordinal}
			offers, status := read_offers({}, cwd, home, mem.Allocator{refuse_in_procedure, &state}, context.allocator)
			if state.seen < ordinal {
				testing.expectf(t, status == .Found && len(offers) == 4, "%s: healthy %v %d", site, status, len(offers))
				break
			}
			refused += 1
			if !testing.expectf(t, status == .Memory && offers == nil, "%s %d: %v", site, ordinal, status) {break}
		}
	}
	testing.expect(t, refused > 0)
	for k in 1 ..< 1000 {
		state := Nth_Refusal{backing = context.allocator, refuse_at = k}
		offers, status := find_offers({}, cwd, home, mem.Allocator{refuse_nth, &state})
		if state.calls < k {
			testing.expect_value(t, status, Offer_Status.Found)
			break
		}
		if !testing.expectf(t, status == .Memory && offers == nil, "copy %d: %v", k, status) {break}
	}

	// Both samples allocate alike, so the first allocation of the second one comes
	// after half of them, before it reads the second root.
	counting := Changing_Root{backing = context.allocator}
	_, steady := read_offers({}, cwd, home, mem.Allocator{change_between_samples, &counting}, context.allocator)
	testing.expect_value(t, steady, Offer_Status.Found)
	if !testing.expect(t, counting.seen > 0 && counting.seen % 2 == 0, "the samples were not alike") {return}
	changing := Changing_Root{backing = context.allocator, root = second_root, t = t, at = counting.seen / 2 + 1}
	changed, changed_status := read_offers({}, cwd, home, mem.Allocator{change_between_samples, &changing}, context.allocator)
	testing.expect_value(t, changed_status, Offer_Status.Unreadable)
	testing.expect(t, changed == nil)

	// A home without any registry or package folder.
	user := Offer_Query{user_scope = true}
	listed_offers(t, user, empty, empty, {})
	_, status := find_offer({name = "fixture", user_scope = true}, empty, empty, context.allocator)
	testing.expect_value(t, status, Offer_Status.Unreadable)
	broken := join(empty, ".noko")
	broken_packages := join(broken, "workflow-packages")
	for directory in ([]string{broken, broken_packages}) {
		if !testing.expect(t, posix.mkdir(cstr(directory), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	}
	bad, found := open_dir(broken_packages)
	if !testing.expect(t, found == .Found) {return}
	_, written := create_file(bad, "registries.json", "{")
	close_fd(bad)
	if !testing.expect(t, written) {return}
	offers, unreadable := find_offers(user, empty, empty, context.allocator)
	testing.expect_value(t, unreadable, Offer_Status.Unreadable)
	testing.expect(t, offers == nil)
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
	listed, listed_healthy := 0, false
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
			listed_healthy = code == 0 && out == healthy
			break
		}
		listed += 1
		if !testing.expectf(t, code != 0 && out == "", "list %d: %d %q", ordinal, code, out) {break}
	}
	testing.expectf(t, swept(listed, listed_healthy), "list: %d refused, healthy %v", listed, listed_healthy)

	indexing := Indexing{root = folder, id = "local"}
	content, evidence, problem := generate_index(&indexing)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect(t, strings.contains(content, `"directory": "packages/pkg"`), content)
	for site in ([]string{"field", "package_row", "gather_packages", "find_candidates"}) {
		refused, healed := index_sweep(t, &indexing, site, 10_000, content, evidence)
		testing.expectf(t, swept(refused, healed), "%s: %d refused, healthy %v", site, refused, healed)
	}
	// A cap that ends the sweep on a refusal is not a completed sweep.
	capped, capped_healthy := index_sweep(t, &indexing, "field", 2, content, evidence)
	testing.expect(t, capped == 1 && !swept(capped, capped_healthy))

	// The evidence is assembled once at the exact limit and not at all over it.
	bound := u64(len(content))
	for row in ([]struct {
		limit:          u64,
		refuse, copies: int,
		failed:         string,
	}{{bound, 0, 1, ""}, {bound - 1, 0, 0, "registry index exceeds its output limit"}, {bound, 1, 1, "out of memory"}}) {
		state := Procedure_Refusal{backing = context.allocator, procedure = "index_evidence", ordinal = row.refuse}
		shortened, proof, failed: string
		{
			context.allocator = mem.Allocator{refuse_in_procedure, &state}
			context.temp_allocator = context.allocator
			shortened, proof, failed = generate_index(&indexing, row.limit)
		}
		testing.expect_value(t, state.seen, row.copies)
		testing.expect_value(t, failed, row.failed)
		if row.failed == "" {
			testing.expect(t, healthy_index(shortened, proof, failed, content, evidence))
		} else {
			testing.expect(t, shortened == "" && proof == "")
		}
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

// The files whose bytes and identity a read must leave alone.
@(private = "file")
Installed_Scope :: struct {
	folder, store: string,
	digest:        string,
}

// The steps of the installed fixture that a test refuses. A nil procedure means
// the real one.
@(private = "file")
Scope_Host :: struct {
	data:  rawptr,
	open:  proc(data: rawptr, path: string) -> (i32, Stat_Result),
	close: proc(data: rawptr, fd: i32),
}

@(private = "file")
scope_open :: proc(host: Scope_Host, path: string) -> (i32, Stat_Result) {
	if host.open != nil {return host.open(host.data, path)}
	return open_dir(path)
}

@(private = "file")
scope_close :: proc(host: Scope_Host, fd: i32) {
	if host.close != nil {
		host.close(host.data, fd)
	} else {
		close_fd(fd)
	}
}

// base/name, whole or not at all.
@(private = "file")
fixture_join :: proc(base, name: string, a: mem.Allocator) -> (string, bool) {
	if base == "" || name == "" {return "", false}
	out, err := strings.concatenate({base, "/", name}, a)
	return out, err == nil && len(out) == len(base) + len(name) + 1
}

@(private = "file")
fixture_cstr :: proc(text: string, a: mem.Allocator) -> (cstring, bool) {
	out, err := strings.clone_to_cstring(text, a)
	return out, err == nil && out != nil && len(out) == len(text)
}

// One installed workflow package with its lockfile, guard and admission receipt,
// written as `package list` expects them. The lock entry uses the legacy `addons`
// member, so reading it converts it. a holds what the fixture itself builds; a
// refusal of it, or of an open, ends the setup with every acquired handle closed.
// s.folder is set once the private directory exists, for the caller to remove.
@(private = "file")
installed_scope :: proc(a: mem.Allocator, host := Scope_Host{}) -> (s: Installed_Scope, ok: bool) {
	temporary := string(posix.getenv("TMPDIR"))
	if temporary == "" {temporary = DEFAULT_TEMPORARY}
	base, resolved := real_path(temporary)
	if !resolved {return}
	pattern := fixture_join(base, "pkgcli-installed-test.XXXXXXXX", a) or_return
	buffer, buffer_error := make([]u8, len(pattern) + 1, a)
	if buffer_error != nil || len(buffer) != len(pattern) + 1 {return}
	copy(buffer, pattern)
	if posix.mkdtemp(raw_data(buffer)) == nil {return}
	s.folder = string(buffer[:len(pattern)])
	config := fixture_join(s.folder, ".noko", a) or_return
	s.store = fixture_join(config, "packages", a) or_return
	admissions := fixture_join(s.store, ".pkg-admissions", a) or_return
	installation := fixture_join(s.store, view.installed_key("app"), a) or_return
	private := transmute(posix.mode_t)u16(0o700)
	for directory in ([]string{config, s.store}) {
		if posix.mkdir(fixture_cstr(directory, a) or_return, private) != .OK {return}
	}
	made := run({"init", installation}, s.folder, "", context.allocator)
	if made.code != 0 {return}
	p, problem := validate_package(installation)
	if problem != "" {return}
	s.digest = p.digest
	if posix.mkdir(fixture_cstr(admissions, a) or_return, private) != .OK {return}

	entry_text, entry_error := strings.concatenate({
		`{"name":"app","version":"0.1.0","kind":"workflow","registry":"r","branch":"main",`,
		`"integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":"`, s.digest, `"},`,
		`"source":{"kind":"Installed","reference":"x"},"addons":[]}`,
	}, a)
	if entry_error != nil {return}
	lock_text, lock_error := strings.concatenate({`{"lockfileVersion":1,"generatedBy":"test","packages":{"app":`, entry_text, `}}`}, a)
	if lock_error != nil {return}
	entry_value, parsed := parse_json(transmute([]u8)entry_text)
	locked, shaped := lock_entry("app", entry_value)
	if !parsed || !shaped {return}

	ref := object({"id", "relativePath"}, {str("example"), str("")})
	refs, refs_error := make([]Value, 1, a)
	if refs_error != nil || len(refs) != 1 {return}
	refs[0] = ref
	record := object(
		{"storeRoot", "lockRoot", "installation", "name", "version", "kind", "packageDigest", "lockEntryDigest", "workflows", "plugin"},
		{str(s.store), str(s.folder), str(installation), str("app"), str("0.1.0"), str("workflow"), str(s.digest), digest_array(locked.fingerprint), Value{kind = .Array, items = refs}, Value{kind = .Null}},
	)
	body := encode_json(record)
	receipt := object(
		{"digest", "record", "schemaVersion"},
		{digest_array(view.sha256_raw(transmute([]u8)body)), record, Value{kind = .Int, s = "1"}},
	)

	root, found := scope_open(host, s.folder)
	if found != .Found {return}
	defer scope_close(host, root)
	store, store_found := scope_open(host, s.store)
	if store_found != .Found {return}
	defer scope_close(host, store)
	admitted, admitted_found := scope_open(host, admissions)
	if admitted_found != .Found {return}
	defer scope_close(host, admitted)
	_, wrote_lock := create_file(root, "noko-lock.json", lock_text)
	_, wrote_guard := create_file(store, ".packages.lock", "")
	_, wrote_receipt := create_file(admitted, "app.json", encode_json(receipt))
	// The receipt is trusted only while private.
	chmod := posix.fchmodat(posix.FD(admitted), "app.json", {.IRUSR, .IWUSR}, {}) == .OK
	return s, wrote_lock && wrote_guard && wrote_receipt && chmod
}

// The descriptors the fixture opened and how often each was closed.
@(private = "file")
Scope_Opens :: struct {
	fail_at, opens, strays: int,
	fds:                    [3]i32,
	closes:                 [3]int,
}

@(private = "file")
scope_opens_host :: proc(log: ^Scope_Opens) -> Scope_Host {
	return {
		data = log,
		open = proc(data: rawptr, path: string) -> (i32, Stat_Result) {
			log := (^Scope_Opens)(data)
			log.opens += 1
			if log.opens == log.fail_at {return -1, .Failed}
			fd, found := open_dir(path)
			if found == .Found && log.opens <= len(log.fds) {log.fds[log.opens - 1] = fd}
			return fd, found
		},
		close = proc(data: rawptr, fd: i32) {
			log := (^Scope_Opens)(data)
			known := false
			for held, i in log.fds {
				if i < log.opens && held == fd && !known {
					log.closes[i] += 1
					known = true
				}
			}
			if !known {log.strays += 1}
			close_fd(fd)
		},
	}
}

// Each allocation of the fixture and each of its three opens is refused alone.
@(private = "file")
partial_scope_cases :: proc(t: ^testing.T) {
	refused, healed := 0, false
	for ordinal in 1 ..< 1000 {
		state := Nth_Refusal{backing = context.allocator, refuse_at = ordinal}
		log: Scope_Opens
		s, ok := installed_scope(mem.Allocator{refuse_nth, &state}, scope_opens_host(&log))
		if s.folder != "" {remove_package(s.folder)}
		if state.calls < ordinal {
			healed = ok && log.opens == 3 && log.closes == {1, 1, 1} && log.strays == 0
			break
		}
		refused += 1
		if !testing.expectf(t, !ok && log.opens == 0, "allocation %d: %v %d opens", ordinal, ok, log.opens) {break}
	}
	testing.expectf(t, swept(refused, healed), "%d refused, healthy %v", refused, healed)

	for fail_at in 1 ..= 3 {
		log := Scope_Opens{fail_at = fail_at}
		s, ok := installed_scope(context.allocator, scope_opens_host(&log))
		if s.folder != "" {remove_package(s.folder)}
		testing.expectf(t, !ok && log.opens == fail_at && log.strays == 0, "open %d: %d opens", fail_at, log.opens)
		for count, i in log.closes {
			testing.expectf(t, count == (1 if i < fail_at - 1 else 0), "open %d: handle %d closed %d times", fail_at, i, count)
		}
	}
}

@(private = "file")
installed_identities :: proc(t: ^testing.T, s: Installed_Scope) -> [2]Disk_Identity {
	return {disk_identity(t, s.folder, "noko-lock.json"), disk_identity(t, join(s.store, ".pkg-admissions"), "app.json")}
}

// The lock entry, its conversions and the scope arrays are whole or the read is
// refused, and the same holds for the printed replies of validate, list and
// status. The healthy bytes are written out here.
@(private = "file")
installed_scope_cases :: proc(t: ^testing.T) {
	arena: vmem.Arena
	if !testing.expect(t, vmem.arena_init_growing(&arena) == nil) {return}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	partial_scope_cases(t)
	s, made := installed_scope(context.allocator)
	defer if s.folder != "" {remove_package(s.folder)}
	if !testing.expect(t, made, "the installed fixture was not built") {return}
	before := installed_identities(t, s)

	healthy, problem := capture_scope(s.folder, s.store)
	if !testing.expect_value(t, problem, "") {return}
	if !testing.expect(t, len(healthy.rows) == 1 && len(healthy.states) == 1 && healthy.evidence != "") {return}
	testing.expect_value(t, healthy.states[0], view.State.Ready)
	entry := strings.concatenate({
		`{"branch":"main","dependencies":[],"integrity":{"algorithm":"sha256","digest":"`, s.digest,
		`","format":"noko-pkg-sha256-v1"},"kind":"workflow","name":"app","plugins":[],"registry":"r",`,
		`"source":{"kind":"Installed","reference":"x"},"version":"0.1.0"}`,
	})
	testing.expect_value(t, healthy.rows[0].payload, entry)

	for site in ([]string{"pick", "replace", "drop_member", "scope_arrays"}) {
		refused, healed := 0, false
		for ordinal in 1 ..< 10_000 {
			state := Procedure_Refusal{backing = context.allocator, procedure = site, ordinal = ordinal}
			capture: Scope_Capture
			failed: string
			{
				context.allocator = mem.Allocator{refuse_in_procedure, &state}
				context.temp_allocator = context.allocator
				capture, failed = capture_scope(s.folder, s.store)
			}
			if state.seen < ordinal {
				healed = failed == "" && capture.evidence == healthy.evidence && len(capture.states) == 1 && capture.states[0] == .Ready
				break
			}
			refused += 1
			if !testing.expectf(t, failed != "" && capture.evidence == "" && capture.rows == nil && capture.states == nil, "%s %d: %q", site, ordinal, failed) {break}
		}
		testing.expectf(t, swept(refused, healed), "%s: %d refused, healthy %v", site, refused, healed)
	}

	validate, validate_usage := parse_command({"validate", join(s.store, "app"), "--output", "json"})
	list, list_usage := parse_command({"list", "--output", "json"})
	status, status_usage := parse_command({"status", "--output", "json"})
	if !testing.expect(t, validate_usage == "" && list_usage == "" && status_usage == "") {return}
	validated := strings.concatenate({`{"digest":"`, s.digest, `","name":"app","version":"0.1.0"}`, "\n"})
	rendered := strings.concatenate({`{"packages":[`, entry, "]}\n"})

	for ordinal_site in ([]string{"object", "write_value", "run_validate"}) {
		refused, healed := 0, false
		for ordinal in 1 ..< 10_000 {
			state := Procedure_Refusal{backing = context.allocator, procedure = ordinal_site, ordinal = ordinal}
			code: int
			out: string
			{
				context.allocator = mem.Allocator{refuse_in_procedure, &state}
				context.temp_allocator = context.allocator
				code, out, _ = run_validate(validate, s.folder)
			}
			if state.seen < ordinal {
				healed = code == 0 && out == validated
				break
			}
			refused += 1
			if !testing.expectf(t, code != 0 && out == "", "validate %s %d: %d %q", ordinal_site, ordinal, code, out) {break}
		}
		testing.expectf(t, swept(refused, healed), "validate %s: %d refused, healthy %v", ordinal_site, refused, healed)
	}

	empty := join(s.folder, "empty")
	if !testing.expect(t, posix.mkdir(cstr(empty), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	Read :: struct {
		command:       Command,
		cwd, expected: string,
	}
	for read in ([]Read{
		{list, s.folder, rendered},
		{status, s.folder, rendered},
		{list, empty, `{"command":"list","dryRun":false,"message":"no packages found","packages":[],"scope":"package"}` + "\n"},
	}) {
		// The builder of the reply grows in run_read itself.
		refused, healed := 0, false
		for ordinal in 1 ..< 10_000 {
			state := Procedure_Refusal{backing = context.allocator, procedure = "run_read", ordinal = ordinal}
			code: int
			out: string
			{
				context.allocator = mem.Allocator{refuse_in_procedure, &state}
				context.temp_allocator = context.allocator
				code, out, _ = run_read(read.command, read.cwd, "")
			}
			if state.seen < ordinal {
				healed = code == 0 && out == read.expected
				break
			}
			refused += 1
			if !testing.expectf(t, code != 0 && out == "", "read %d: %d %q", ordinal, code, out) {break}
		}
		testing.expectf(t, swept(refused, healed), "read: %d refused, healthy %v", refused, healed)
	}
	testing.expect_value(t, installed_identities(t, s), before)
}

// Writes one archive below folder and validates it.
@(private = "file")
validate_built :: proc(t: ^testing.T, folder, name: string, base, extra: []archives.Item) -> (p: Package, err: string, ok: bool) {
	bytes, built := archives.build(base, extra)
	if !testing.expect(t, built) {return}
	dir, found := open_dir(folder)
	if !testing.expect(t, found == .Found) {return}
	defer close_fd(dir)
	_, wrote := create_file(dir, name, string(bytes))
	if !testing.expect(t, wrote) {return}
	defer posix.unlinkat(posix.FD(dir), cstr(name), {})
	// The validator creates its own scratch directory in the private TMPDIR.
	tmp := string(posix.getenv("TMPDIR"))
	if tmp == "" {tmp = DEFAULT_TEMPORARY}
	canonical, resolved := real_path(tmp)
	if !testing.expect(t, resolved) {return}
	scratch, opened := open_dir(canonical)
	if !testing.expect(t, opened == .Found) {return}
	defer close_fd(scratch)
	before, listed := list_dir(scratch)
	if !testing.expect(t, listed) {return}
	p, err = validate_archive(join(folder, name))
	after, listed_after := list_dir(scratch)
	if !testing.expect(t, listed_after && len(before) == len(after), "validation scratch listing changed") {return}
	for leaf, i in before {
		if !testing.expect(t, leaf == after[i], "validation scratch contains an unexpected entry") {return}
	}
	return p, err, true
}

@(test)
validate_refuses_paths_that_would_merge_on_disk :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	temporary := string(posix.getenv("TMPDIR"))
	if temporary == "" {temporary = DEFAULT_TEMPORARY}
	base_path, resolved := real_path(temporary)
	if !testing.expect(t, resolved) {return}
	pattern := join(base_path, "pkgcli-preflight.XXXXXXXX")
	buffer := make([]u8, len(pattern) + 1)
	copy(buffer, pattern)
	if !testing.expect(t, posix.mkdtemp(raw_data(buffer)) != nil) {return}
	folder := string(buffer[:len(pattern)])
	defer remove_package(folder)

	// A wrapper whose folders many entries share.
	base := []archives.Item {
		{name = "pkg", directory = true},
		{name = "pkg/flows", directory = true},
		{name = "pkg/noko-package.json", text = UNLISTED_MANIFEST},
		{name = "pkg/flows/workflow.json", text = ROOT_DEFINITION},
		{name = "pkg/flows/nested/workflow.json", text = NESTED_DEFINITION},
	}
	p, problem, ran := validate_built(t, folder, "valid.nokopkg", base, nil)
	if !ran {return}
	testing.expect_value(t, problem, "")
	testing.expect_value(t, p.manifest.name, "fixture")
	for conflict in archives.CONFLICTS {
		extra := conflict.items
		_, refused, done := validate_built(t, folder, "bad.nokopkg", base, extra[:])
		if !done {return}
		testing.expectf(t, refused == conflict.want, "%s: %s", conflict.name, refused)
	}
}
