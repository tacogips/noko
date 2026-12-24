// The grammar, batch rule and output of import and export through the public
// API. Expected values are written by hand.
package operator_gaps_unit

import "core:mem/virtual"
import "core:testing"
import wc "../../../odin/workflowcli"

@(private = "file")
parse :: proc(args: ..string) -> (wc.Request, wc.Refusal, string) {
	copied := make([]string, len(args), context.temp_allocator)
	copy(copied, args)
	return wc.parse(copied, context.temp_allocator)
}

@(test)
transfer_grammar_reads_every_option :: proc(t: ^testing.T) {
	testing.expect(t, wc.claims({"import", "a"}) && wc.claims({"export", "a"}))
	r, refusal, _ := parse("import", "a", "--overwrite", "b", "-", "--output", "json", "c", "d")
	testing.expect_value(t, refusal, wc.Refusal.None)
	testing.expect_value(t, r.verb, wc.Verb.Import)
	testing.expect(t, r.overwrite && r.output == .Json)
	testing.expect_value(t, len(r.paths), 5)
	if len(r.paths) == 5 {
		testing.expect(t, r.paths[0] == "a" && r.paths[1] == "b" && r.paths[2] == "-" && r.paths[3] == "c" && r.paths[4] == "d")
	}
	r, refusal, _ = parse("import", "a")
	testing.expect(t, refusal == .None && !r.overwrite && r.output == .Text)

	r, refusal, _ = parse("export", "daily", "--file", "out/daily.json", "--compact", "--scope", "project", "--output", "json")
	testing.expect_value(t, refusal, wc.Refusal.None)
	testing.expect_value(t, r.verb, wc.Verb.Export)
	testing.expect(t, r.id == "daily" && r.has_file && !r.has_dir && r.file == "out/daily.json")
	testing.expect(t, r.compact && r.scope == .Project && r.output == .Json)
	r, refusal, _ = parse("export", "--dir", "bundle", "daily", "--scope", "user")
	testing.expect(t, refusal == .None && r.has_dir && !r.has_file && r.dir == "bundle" && r.scope == .User && r.id == "daily")
	r, refusal, _ = parse("export", "daily", "--scope", "auto")
	testing.expect(t, refusal == .None && !r.has_dir && !r.has_file && !r.compact && r.scope == .Auto)
}

@(test)
transfer_grammar_refuses_other_shapes :: proc(t: ^testing.T) {
	Case :: struct {
		args:       []string,
		diagnostic: string,
	}
	cases := []Case {
		{{"export"}, "missing workflow id"},
		{{"export", "--compact"}, "missing workflow id"},
		{{"export", "a", "b"}, "invalid workflow export arguments"},
		{{"export", "a", "--file", "f", "--dir", "d"}, "--file and --dir cannot be combined"},
		{{"export", "a", "--file"}, "--file requires a value"},
		{{"export", "a", "--dir", "--compact"}, "--dir requires a value"},
		{{"export", "a", "--overwrite"}, "unsupported option --overwrite"},
		{{"export", "a", "--output", "table"}, "invalid output format"},
		{{"export", "a", "--output", "jsonl"}, "invalid output format"},
		{{"export", "a", "--scope", "global"}, "invalid --scope (expected auto|user|project)"},
		{{"export", "a", "-x"}, "invalid workflow export arguments"},
		{{"export", "a", "--"}, "invalid workflow export arguments"},
		{{"export", "a", "--file=f"}, "invalid workflow export arguments"},
		{{"import"}, "workflow import requires at least one path"},
		{{"import", "--overwrite"}, "workflow import requires at least one path"},
		{{"import", "a", "--compact"}, "unsupported option --compact"},
		{{"import", "a", "--scope", "user"}, "unsupported option --scope"},
		{{"import", "a", "--file", "f"}, "unsupported option --file"},
		{{"import", "a", "--output", "table"}, "invalid output format"},
		{{"import", "a", "-x"}, "invalid workflow import arguments"},
		{{"import", "a", "--overwrite=true"}, "invalid workflow import arguments"},
		{{"list", "--overwrite"}, "unsupported option --overwrite"},
		{{"show", "a", "--file", "f"}, "unsupported option --file"},
	}
	for c in cases {
		_, refusal, diagnostic := parse(..c.args)
		testing.expectf(t, refusal == .Usage && diagnostic == c.diagnostic, "%v gave %v %q", c.args, refusal, diagnostic)
	}
	for flag in ([]string{"--workflow-definition-dir", "--session-store", "--mutable", "--exclude-mutable"}) {
		for verb in ([]string{"import", "export"}) {
			for suffix in ([]string{"", "=x"}) {
				token := flag if suffix == "" else concat(flag, suffix)
				_, refusal, diagnostic := parse(verb, "a", token)
				want := concat(flag, " has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands")
				testing.expectf(t, refusal == .Removed_Flag && diagnostic == want, "%s %s gave %q", verb, token, diagnostic)
			}
		}
	}
}

@(private = "file")
concat :: proc(a, b: string) -> string {
	out := make([]u8, len(a) + len(b), context.temp_allocator)
	copy(out, a)
	copy(out[len(a):], b)
	return string(out)
}

@(test)
import_outcome_covers_every_fact :: proc(t: ^testing.T) {
	for bits in 0 ..< 64 {
		repeated, present := bits & 1 != 0, bits & 2 != 0
		live, user_owned := bits & 4 != 0, bits & 8 != 0
		claimed, overwrite := bits & 16 != 0, bits & 32 != 0
		want: wc.Import_Outcome
		if repeated {
			want = .Repeated
		} else {
			if present {
				if user_owned {
					if claimed {
						want = .Ownership
					} else if live {
						want = .Overwrite if overwrite else .Exists
					} else {
						want = .Deleted
					}
				} else {
					want = .Ownership
				}
			} else {
				want = .Create
			}
		}
		got := wc.import_outcome({repeated, present, live, user_owned, claimed}, overwrite)
		testing.expectf(t, got == want, "facts %d gave %v want %v", bits, got, want)
		testing.expect_value(t, wc.import_publishes(got), want == .Create || want == .Overwrite)
	}
	zero: wc.Import_Outcome
	testing.expect(t, !wc.import_publishes(zero))
}

@(test)
import_plan_reports_the_first_refusal :: proc(t: ^testing.T) {
	absent := wc.Import_Facts{}
	owned := wc.Import_Facts{present = true, live = true, user_owned = true}
	claimed := owned
	claimed.claimed = true
	repeated := wc.Import_Facts{repeated = true}
	check :: proc(t: ^testing.T, facts: []wc.Import_Facts, overwrite: bool, outcome: wc.Import_Outcome, at: int, admitted: bool, loc := #caller_location) {
		o, i, ok := wc.import_plan(facts, overwrite)
		testing.expectf(t, o == outcome && i == at && ok == admitted, "gave %v %d %v", o, i, ok, loc = loc)
	}
	check(t, {absent, owned, claimed}, false, .Exists, 1, false)
	check(t, {absent, claimed, owned}, false, .Ownership, 1, false)
	// A repeat at the end wins over an earlier existing ID.
	check(t, {owned, absent, repeated}, false, .Repeated, 2, false)
	check(t, {absent, absent}, false, .Create, 1, true)
	check(t, {owned, absent}, true, .Create, 1, true)
	check(t, {absent, owned}, true, .Overwrite, 1, true)
	_, at, admitted := wc.import_plan(nil, true)
	testing.expect(t, !admitted && at == -1)
}

@(test)
transfer_output_is_exact :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	source := `{"id":"daily", "b":[1.50,{}],"a":"x"}`

	text, ok := wc.format_exported("daily", source, .Text, false, a, a)
	testing.expect(t, ok)
	testing.expect_value(t, text, "{\n  \"a\": \"x\",\n  \"b\": [\n    1.50,\n    {}\n  ],\n  \"id\": \"daily\"\n}\n")
	text, ok = wc.format_exported("daily", source, .Text, true, a, a)
	testing.expect_value(t, text, "{\"a\":\"x\",\"b\":[1.50,{}],\"id\":\"daily\"}\n")
	text, ok = wc.format_exported("d\"y", source, .Json, false, a, a)
	testing.expect_value(t, text, "{\"definition\":{\"a\":\"x\",\"b\":[1.50,{}],\"id\":\"daily\"},\"id\":\"d\\\"y\"}\n")
	rendered, rendered_ok := wc.render_definition(source, true, a, a)
	testing.expect(t, rendered_ok && rendered == "{\"a\":\"x\",\"b\":[1.50,{}],\"id\":\"daily\"}")
	_, bad := wc.render_definition("{", false, a, a)
	testing.expect(t, !bad)
	_, bad = wc.format_exported("x", "no", .Json, false, a, a)
	testing.expect(t, !bad)

	testing.expect_value(t, wc.format_exported_path("daily", "/o/d.json", false, .Text, a), "/o/d.json\n")
	testing.expect_value(t, wc.format_exported_path("daily", "/o/d.json", false, .Json, a), "{\"file\":\"/o/d.json\",\"id\":\"daily\"}\n")
	testing.expect_value(t, wc.format_exported_path("daily", "/b\n\"", true, .Json, a), "{\"dir\":\"/b\\n\\\"\",\"files\":[\"workflow.json\"],\"id\":\"daily\"}\n")
	testing.expect_value(t, wc.format_exported_path("daily", "/b", true, .Text, a), "/b\n")

	items := []wc.Imported{{id = "daily", digest = "ab", revision = 1}, {id = "w", digest = "cd", revision = 7}}
	testing.expect_value(t, wc.format_imported(items, .Text, a), "daily\nw\n")
	testing.expect_value(t, wc.format_imported(items, .Json, a),
		"{\"count\":2,\"imported\":[{\"digest\":\"ab\",\"id\":\"daily\",\"revision\":1},{\"digest\":\"cd\",\"id\":\"w\",\"revision\":7}]}\n")

	Name :: struct {
		name: string,
		want: wc.Import_Name,
	}
	for c in ([]Name{{"a.json", .Json}, {"a.JSON", .Json}, {"a.yml", .Unsupported}, {"a.Yaml", .Unsupported}, {"a.toml", .Unsupported}, {".json", .Ignored}, {"a", .Ignored}, {"a.txt", .Ignored}}) {
		testing.expectf(t, wc.import_name(c.name) == c.want, "%s", c.name)
	}
}
