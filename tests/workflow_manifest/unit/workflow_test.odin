// Independent public consumer of the workflow manifest validate boundary.
package workflow_manifest_unit

import "base:runtime"
import "core:strings"
import "core:testing"
import cli "../../../odin/pkgcli"

HEX64 :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
INTEGRITY :: `"integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":"sha256:` + HEX64 + `"}`
HEAD :: `{"name":"@owner/example","version":"1.2.3",` + INTEGRITY
CURRENT :: HEAD + `}`
NATIVE_PIN :: HEAD + `,"dependencies":[{"packageId":"dep","plugins":[{"name":"native","version":"1","executionKind":"native-bundle"}]}]}`
DECLARATIVE_PIN :: HEAD + `,"dependencies":[{"packageId":"dep","plugins":[{"name":"native","version":"1","executionKind":"declarative"}]}]}`
LEGACY_NATIVE :: `{"name":"legacy","version":"1.0.0","kind":"node-addon","checksum":"900150983cd24fb0d6963f7d28e17f72","checksumAlgorithm":"md5","addons":[{"name":"example","version":"1","sourcePath":"bin/example.bundle","execution":{"kind":"native-bundle","abiVersion":1,"bundleIdentifier":"example.bundle","codeSignatureRequirement":"identifier example.bundle"}}]}`
FULL :: HEAD + `,"title":"Example","description":"A package","license":"MIT","homepage":"https://example.invalid/pkg","repository":"https://example.invalid/source","registry":"upstream","minimumRielaVersion":"0.1.0","tags":[],"authors":["Author"],"examples":["sample"],"backends":["local"],"workflow":{"description":"Default"},"workflows":["selected/workflow.json",{"description":"Details","tags":[]}],"workflowDirectory":"flows","skillDirectory":"skill","addons":[{"name":"support","version":"1.0.0","sourcePath":"helpers","execution":{"kind":"declarative","entrypoint":"handlers/main","abiVersion":2},"capabilities":[{"name":"read","required":true,"scope":"project","reason":"fixture","defaultPolicy":"deny"}],"contentDigest":"c"}],"skills":[{"vendor":"codex","name":"test","sourcePath":"skill/SKILL.md"}],"dependencies":["base",{"packageId":"another","registry":"main","branch":"test","kind":"node-addon","addons":[{"name":"plugin","version":"1.0.0","capabilityGrant":{"read":{"allowed":true,"scope":"project"}},"optional":false}]}],"loop":{"promotionReady":true,"usageContract":true,"requiredMockScenarios":["mock"],"expectedResults":["complete"],"requiredGates":["smoke"],"requiredPolicies":["policy"],"minimumEvidenceSchemaVersion":1},"environmentVariables":["MODE",{"name":"PUBLIC_MODE","description":"mode"}]}`

D20 :: "D20: legacy native-bundle execution is unsupported; migrate to noko-plugin.toml\n"
MALFORMED :: "INVALID_MANIFEST: unsupported or malformed field\n"

// want is empty for success and otherwise the complete stderr.
expect :: proc(
	t: ^testing.T,
	manifest, want: string,
	source := cli.Workflow_Source.Noko,
	executable := false,
	loc := #caller_location,
) {
	result := cli.workflow_validate_bytes(transmute([]u8)manifest, source, executable, false)
	defer cli.outcome_destroy(&result.streams)
	testing.expect_value(t, result.streams.err, want, loc = loc)
	testing.expect_value(t, result.streams.code, 0 if want == "" else 1, loc = loc)
	testing.expect_value(t, result.streams.out, "manifest is valid\n" if want == "" else "", loc = loc)
}

// A replacement that does not apply would make a negative case vacuous.
edit :: proc(t: ^testing.T, base, from, to: string, loc := #caller_location) -> string {
	testing.expect(t, strings.contains(base, from), from, loc = loc)
	out, _ := strings.replace(base, from, to, 1, context.temp_allocator)
	return out
}

join :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

@(test)
rust_fixtures_by_source_and_switch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for source in cli.Workflow_Source {
		for executable in ([]bool{false, true}) {
			expect(t, CURRENT, "", source, executable)
			expect(t, FULL, "", source, executable)
			expect(t, DECLARATIVE_PIN, "", source, executable)
			refused := source == .Noko || executable
			expect(t, NATIVE_PIN, D20 if refused else "", source, executable)
		}
	}
	expect(t, LEGACY_NATIVE, "", .Riela)
	expect(t, LEGACY_NATIVE, D20, .Riela, true)
	// Control. Only the execution kind causes the direct plugin refusal.
	expect(t, edit(t, LEGACY_NATIVE, "native-bundle", "declarative"), "", .Riela, true)
	expect(t, LEGACY_NATIVE, "INVALID_MANIFEST: missing integrity\n")
	expect(t, `{"name":"legacy"}`, "", .Riela, true)
	expect(t, `{"name":"legacy","version":null}`, "", .Riela)
	expect(t, `{"name":"legacy"}`, "INVALID_MANIFEST: missing package version\n")
	bare := `{"name":"legacy","integrity":{"digest":"` + HEX64 + `"}}`
	expect(t, bare, "", .Riela)
	expect(t, join(`{"name":"legacy","integrity":{"digestAlgorithm":"sha256","digest":"sha256:`, HEX64, `"}}`), "", .Riela)
	expect(t, edit(t, CURRENT, "sha256:aaaaaa", "sha256:ABCDEF"), "")
	got := cli.workflow_validate_bytes(transmute([]u8)string(CURRENT), .Noko, false, true)
	defer cli.outcome_destroy(&got.streams)
	testing.expect_value(t, got.streams.out, "{\"valid\":true}\n")
	testing.expect_value(t, got.stage, cli.Workflow_Stage.Done)
}

@(test)
reference_refusals_keep_order :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	expect(t, `{`, "INVALID_MANIFEST: malformed JSON\n")
	expect(t, CURRENT + ` x`, "INVALID_MANIFEST: malformed JSON\n")
	expect(t, `{"name":"first","name":"second"}`, "INVALID_MANIFEST: malformed JSON\n", .Riela)
	expect(t, edit(t, CURRENT, `"version"`, `"unexpected":true,"version"`), "INVALID_MANIFEST: unsupported key \"unexpected\" at /\n")
	grant := join(HEAD, `,"dependencies":[{"packageId":"dep","plugins":[{"name":"p","version":"1","capabilityGrant":{"read":{"allowed":true,"extra":false}}}]}]}`)
	expect(t, grant, "INVALID_MANIFEST: unsupported key \"extra\" at /dependencies/0/plugins/0/capabilityGrant/read\n")
	// Unknown keys win over a missing algorithm, which wins over types.
	expect(t, `{"name":7,"extra":1,"integrity":{}}`, "INVALID_MANIFEST: unsupported key \"extra\" at /\n")
	expect(t, `{"name":7,"integrity":{}}`, "INVALID_MANIFEST: missing integrity algorithm\n")
	expect(t, `{"name":"a","integrity":null}`, "INVALID_MANIFEST: missing integrity algorithm\n")
	expect(t, `{"name":"a","integrity":null}`, "", .Riela)
	expect(t, `{}`, MALFORMED)
	expect(t, `{"name":"valid","version":"1.0.0"}`, "INVALID_MANIFEST: missing integrity\n")
	expect(t, join(`{"name":"valid",`, INTEGRITY, `}`), "INVALID_MANIFEST: missing package version\n")
	expect(t, edit(t, CURRENT, "@owner/example", "../outside"), "INVALID_MANIFEST: invalid package name\n")
	for source in cli.Workflow_Source {
		expect(t, edit(t, CURRENT, `"1.2.3"`, `"  "`), "INVALID_MANIFEST: empty package version\n", source)
	}
	invalid := "INVALID_MANIFEST: invalid integrity\n"
	expect(t, edit(t, CURRENT, `"format":"noko-pkg-sha256-v1",`, ""), invalid)
	expect(t, edit(t, CURRENT, "noko-pkg-sha256-v1", "new-format"), invalid)
	expect(t, edit(t, CURRENT, HEX64, "abc"), invalid)
	expect(t, edit(t, CURRENT, "sha256:", "SHA256:"), invalid)
	expect(t, edit(t, CURRENT, `"algorithm":"sha256"`, `"algorithm":"md5"`), invalid)
	checksum := "INVALID_MANIFEST: invalid legacy checksum\n"
	expect(t, `{"name":"a","checksum":"900150983cd24fb0d6963f7d28e17f72"}`, checksum, .Riela)
	expect(t, `{"name":"a","checksumAlgorithm":"md5"}`, checksum, .Riela)
	expect(t, `{"name":"a","checksumAlgorithm":"md5","checksum":"90"}`, checksum, .Riela)
	expect(t, edit(t, CURRENT, `"version"`, `"checksumAlgorithm":"md5","checksum":"900150983cd24fb0d6963f7d28e17f72","version"`), checksum)
	unsafe_path := "INVALID_MANIFEST: unsafe package-relative path\n"
	expect(t, join(HEAD, `,"workflowDirectory":"../escape"}`), unsafe_path)
	expect(t, edit(t, FULL, "selected/workflow.json", "a\\\\b"), unsafe_path)
	expect(t, edit(t, FULL, "handlers/main", "c:main"), unsafe_path)
	expect(t, edit(t, FULL, "skill/SKILL.md", "."), unsafe_path)
	expect(t, edit(t, FULL, `"name":"test"`, `"name":" "`), "INVALID_MANIFEST: empty skill name\n")
	expect(t, edit(t, FULL, `"name":"support"`, `"name":"Not Canonical"`), "INVALID_MANIFEST: invalid plugin metadata\n")
	expect(t, edit(t, LEGACY_NATIVE, `"name":"example"`, `"name":"Not Canonical"`), "", .Riela)
	expect(t, edit(t, FULL, `"name":"plugin","version":"1.0.0"`, `"name":"plugin","version":""`), "INVALID_MANIFEST: invalid dependency plugin pin\n")
	id := "INVALID_MANIFEST: invalid dependency package ID\n"
	expect(t, edit(t, FULL, `"base"`, `"@owner/example"`), id)
	expect(t, edit(t, NATIVE_PIN, `"dep"`, `"Bad"`), id)
	expect(t, edit(t, NATIVE_PIN, `"version":"1",`, `"version":" ",`), "INVALID_MANIFEST: invalid dependency plugin pin\n")
	// The legacy policy admits repeated dependencies and plugin kind.
	expect(t, join(HEAD, `,"kind":"plugin","dependencies":["base","base"]}`), "")
}

@(test)
typed_fields_reject_single_mutations :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cases := [][2]string {
		{`"name":"@owner/example",`, ""},
		{`"name":"@owner/example"`, `"name":null`},
		{`"digest":"sha256:`, `"other":null,"digest":"sha256:`},
		{`"license":"MIT"`, `"license":"MIT","kind":null`},
		{`"tags":[],"authors"`, `"tags":null,"authors"`},
		{`"tags":[],"authors"`, `"tags":"x","authors"`},
		{`"tags":[],"authors"`, `"tags":["x",7],"authors"`},
		{`{"description":"Default"}`, `{"description":"Default","tags":null}`},
		{`{"description":"Default"}`, `{"description":"Default","tags":"x"}`},
		{`"description":"Details","tags":[]`, `"description":"Details","tags":null`},
		{`"description":"Details","tags":[]`, `"description":"Details","tags":[1]`},
		{`{"description":"Default"}`, `{}`},
		{`"authors":["Author"]`, `"authors":[1]`},
		{`"title":"Example"`, `"title":1`},
		{`"minimumRielaVersion":"0.1.0"`, `"minimumRielaVersion":"1","minNokoVersion":"1"`},
		{`"sourcePath":"helpers",`, ""},
		{`"kind":"declarative",`, ""},
		{`"kind":"declarative"`, `"kind":"other"`},
		{`"abiVersion":2`, `"abiVersion":-1`},
		{`"abiVersion":2`, `"abiVersion":18446744073709551616`},
		{`"name":"read",`, ""},
		{`"required":true`, `"required":"yes"`},
		{`"vendor":"codex"`, `"vendor":"other"`},
		{`"packageId":"another",`, ""},
		{`"allowed":true,`, ""},
		{`"optional":false`, `"optional":0`},
		{`"usageContract":true`, `"usageContract":1`},
		{`"minimumEvidenceSchemaVersion":1`, `"minimumEvidenceSchemaVersion":1.5`},
		{`{"name":"PUBLIC_MODE",`, `{`},
		{`"description":"mode"`, `"required":null`},
		{`"description":"mode"`, `"secret":null`},
	}
	// The unknown key case is separate from the typed cases.
	for c, i in cases {
		if i == 2 {
			expect(t, edit(t, FULL, c[0], c[1]), "INVALID_MANIFEST: unsupported key \"other\" at /integrity\n")
			continue
		}
		expect(t, edit(t, FULL, c[0], c[1]), MALFORMED)
	}
	expect(t, edit(t, CURRENT, `"algorithm":"sha256"`, `"algorithm":null`), MALFORMED)
	signed := edit(t, CURRENT, `"algorithm":"sha256"`, `"signatures":[{"keyId":"k","signature":"s"}],"algorithm":"sha256"`)
	expect(t, signed, "")
	expect(t, edit(t, signed, `"keyId":"k",`, ""), MALFORMED)
	expect(t, edit(t, signed, `,"signature":"s"`, ""), MALFORMED)
	expect(t, edit(t, signed, `"keyId":"k"`, `"keyId":"k","algorithm":null`), MALFORMED)
	expect(t, edit(t, FULL, `"abiVersion":2`, `"abiVersion":18446744073709551615`), "")
	// The dependency kind is optional, unlike the defaulted manifest kind.
	expect(t, edit(t, FULL, `"kind":"node-addon"`, `"kind":null`), "")
}

Memory_Files :: struct {
	reads: int,
	path:  [256]u8,
	size:  int,
	body:  string,
}

memory_read :: proc(data: rawptr, path: string) -> (bytes: []u8, problem: string) {
	files := (^Memory_Files)(data)
	files.reads += 1
	files.size = copy(files.path[:], path)
	return transmute([]u8)files.body, ""
}

@(test)
argv_is_decided_before_any_read :: proc(t: ^testing.T) {
	Case :: struct {
		args: []string,
		err:  string,
	}
	removed := " has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands\n"
	cases := []Case {
		{{}, "missing manifest path\n"},
		{{"--executable"}, "missing manifest path\n"},
		{{"a", "b"}, "invalid manifest arguments\n"},
		{{"-h"}, "invalid manifest arguments\n"},
		{{"--"}, "invalid manifest arguments\n"},
		{{"--output=json", "a"}, "invalid manifest arguments\n"},
		{{"--executable=1", "a"}, "invalid manifest arguments\n"},
		{{"a", "--output", "yaml"}, "invalid output format\n"},
		{{"a", "--output", ""}, "invalid output format\n"},
		{{"a", "--output"}, "missing value for --output\n"},
		{{"a", "--working-dir", "--executable"}, "value for --working-dir must not start with '-'\n"},
		{{"--bogus", "a", "b"}, "unsupported option --bogus\n"},
		{{"a", "b", "--bogus"}, "invalid manifest arguments\n"},
	}
	for c in cases {
		files := Memory_Files{body = CURRENT}
		got := cli.workflow_execute(c.args, "/work", {&files, memory_read})
		testing.expect_value(t, got.streams.err, c.err)
		testing.expect_value(t, got.streams.out, "")
		testing.expect_value(t, got.streams.code, 2)
		testing.expect_value(t, got.stage, cli.Workflow_Stage.Parse)
		testing.expect_value(t, files.reads, 0)
		cli.outcome_destroy(&got.streams)
	}
	for flag in ([]string{"--workflow-definition-dir", "--session-store", "--mutable", "--exclude-mutable"}) {
		files: Memory_Files
		got := cli.workflow_execute({flag, "--bogus"}, "/work", {&files, memory_read})
		testing.expect(t, strings.has_prefix(got.streams.err, flag))
		testing.expect(t, strings.has_suffix(got.streams.err, removed))
		testing.expect_value(t, files.reads, 0)
		cli.outcome_destroy(&got.streams)
	}
}

@(test)
paths_and_source_use_the_exact_basename :: proc(t: ^testing.T) {
	Case :: struct {
		args: []string,
		path: string,
		code: int,
	}
	cases := []Case {
		{{"riela-package.json"}, "/work/riela-package.json", 0},
		{{"Riela-package.json"}, "/work/Riela-package.json", 1},
		{{"x-riela-package.json"}, "/work/x-riela-package.json", 1},
		{{"riela-package.json.bak"}, "/work/riela-package.json.bak", 1},
		{{"noko-package.json"}, "/work/noko-package.json", 1},
		{{"riela-package.json", "--working-dir", "sub"}, "/work/sub/riela-package.json", 0},
		{{"--working-dir", "/abs/", "riela-package.json"}, "/abs/riela-package.json", 0},
		{{"--working-dir", "no", "--working-dir", "sub", "/abs/riela-package.json"}, "/abs/riela-package.json", 0},
		{{"--working-dir", "riela-package.json", "."}, "/work/riela-package.json/.", 0},
	}
	for c in cases {
		files := Memory_Files{body = `{"name":"legacy"}`}
		got := cli.workflow_execute(c.args, "/work", {&files, memory_read})
		testing.expect_value(t, string(files.path[:files.size]), c.path)
		testing.expect_value(t, got.streams.code, c.code)
		testing.expect_value(t, files.reads, 1)
		cli.outcome_destroy(&got.streams)
	}
	testing.expect(t, !cli.workflow_execution_refused(true, .Riela, false))
	testing.expect(t, cli.workflow_execution_refused(true, .Riela, true))
	testing.expect(t, cli.workflow_execution_refused(true, .Noko, false))
	testing.expect(t, !cli.workflow_execution_refused(false, .Noko, true))
}

refuse_alloc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	return nil, .Out_Of_Memory
}

@(test)
allocation_failure_never_publishes_success :: proc(t: ^testing.T) {
	failing := runtime.Allocator{refuse_alloc, nil}
	got := cli.workflow_validate_bytes(transmute([]u8)string(CURRENT), .Noko, false, false, failing)
	testing.expect_value(t, got.streams.code, 1)
	testing.expect_value(t, got.streams.out, "")
	// Good, bad and good calls share no state.
	for _ in 0 ..< 3 {
		expect(t, CURRENT, "")
		expect(t, `{}`, MALFORMED)
		expect(t, CURRENT, "")
	}
}
