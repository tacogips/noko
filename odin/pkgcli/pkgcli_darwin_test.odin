#+test
#+build darwin
package pkgcli

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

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
}
