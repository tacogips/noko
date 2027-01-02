#+test
package providers

import "core:testing"

@(private = "file")
all_ops :: Grant{.List, .Show, .Add, .Update, .Refresh, .Remove}

@(private = "file")
command :: proc(op: Op, expected: u64, id: string, driver: Driver = .None, models: []string = nil) -> (c: Command) {
	c = Command{op = op, grant = all_ops, expected = expected, driver = driver}
	c.id, _ = text_make(id)
	for m in models {
		c.has_custom = true
		assert(models_add(&c.custom, m))
	}
	return
}

@(private = "file")
apply :: proc(t: ^testing.T, s: ^Snapshot, c: Command, want: Reason = .None, loc := #caller_location) {
	cmd := c
	next := new(Snapshot)
	defer free(next)
	before := new_clone(s^)
	defer free(before)
	got := decide(s, &cmd, next)
	testing.expect_value(t, got, want, loc = loc)
	if got != .None {
		testing.expect(t, next^ == before^, "rejection preserves state", loc = loc)
		return
	}
	testing.expect_value(t, next.revision, before.revision + (is_write(c.op) ? 1 : 0), loc = loc)
	testing.expect(t, snapshot_valid(next), "accepted state is valid", loc = loc)
	s^ = next^
}

@(private = "file")
model_ids :: proc(s: ^Snapshot, id: string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	v, ok := find_view(s, id)
	if !ok {return out}
	models: [MAX_VIEW_MODELS]Model_View
	for i in 0 ..< instance_models(v, &models) {append(&out, models[i].id)}
	return out
}

@(private = "file")
expect_ids :: proc(t: ^testing.T, got: [dynamic]string, want: []string, loc := #caller_location) {
	testing.expect_value(t, len(got), len(want), loc = loc)
	if len(got) != len(want) {return}
	for w, i in want {testing.expect_value(t, got[i], w, loc = loc)}
}

@(private = "file")
configured :: proc() -> ^Snapshot {
	s := new(Snapshot)
	s.defaults[.Claude_Code], _ = text_make("fake-claude-default")
	s.defaults[.Codex], _ = text_make("fake-codex-default")
	s.defaults[.Antigravity], _ = text_make("fake-agy-default")
	return s
}

@(test)
builtin_values_follow_the_supplied_defaults :: proc(t: ^testing.T) {
	s := configured()
	defer free(s)
	model, effort := driver_default(s, .Claude_Code)
	testing.expect_value(t, model, "fake-claude-default")
	testing.expect_value(t, effort, "medium")
	model, effort = driver_default(s, .Codex)
	testing.expect_value(t, model, "fake-codex-default")
	testing.expect_value(t, effort, "medium")
	model, effort = driver_default(s, .Antigravity)
	testing.expect_value(t, model, "fake-agy-default")
	testing.expect_value(t, effort, "")
	// Explicit-model and metadata-only drivers take no default, supplied or not.
	for d in ([]Driver{.Cursor_Acp, .Kiro_Acp, .Muse_Acp, .OpenCode_Acp, .Pi_Rpc, .OpenAI, .Anthropic, .Gemini, .OpenRouter, .TypeSafe}) {
		s.defaults[d], _ = text_make("fake-ignored")
		model, effort = driver_default(s, d)
		testing.expect(t, model == "" && effort == "")
	}
	bare := new(Snapshot)
	defer free(bare)
	for d in Driver {
		model, effort = driver_default(bare, d)
		testing.expect(t, model == "" && effort == "")
	}
	for id in ([]string{"claude-code", "codex", "cursor-acp", "kiro-acp", "muse-acp", "opencode-acp", "pi-rpc", "antigravity", "openai", "anthropic", "gemini", "openrouter", "typesafe"}) {
		testing.expect(t, reserved_id(id), id)
	}
	_, ok := driver_parse("cursor")
	testing.expect(t, !ok, "cursor is never inferred as cursor-acp")
	_, ok = driver_parse("cursor-api")
	testing.expect(t, !ok)
}

@(test)
ordered_union_keeps_first_positions_and_both_tags :: proc(t: ^testing.T) {
	out: [8]Model_View
	n := project([]string{"d", "e"}, "medium", []string{"z", "d", "a", "z"}, out[:])
	testing.expect_value(t, n, 4)
	want := []string{"d", "e", "z", "a"}
	for w, i in want {testing.expect_value(t, out[i].id, w)}
	testing.expect_value(t, out[0].sources, Sources{.Default, .Custom})
	testing.expect_value(t, out[0].effort, "medium")
	testing.expect_value(t, out[2].sources, Sources{.Custom})
	testing.expect_value(t, out[2].effort, "")
}

@(test)
declarations_dedupe_update_and_stay_per_instance :: proc(t: ^testing.T) {
	s := configured()
	defer free(s)
	codex_model, _ := driver_default(s, .Codex)
	apply(t, s, command(.Add, 0, "fixture", .Codex, {"model-one", "model-one"}))
	apply(t, s, command(.Add, 1, "remaining", .Codex, {"z", "a", "z", codex_model}))
	apply(t, s, command(.Update, 2, "fixture", models = {"model-one", "model-two", "model-two"}))
	expect_ids(t, model_ids(s, "fixture"), {codex_model, "model-one", "model-two"})
	expect_ids(t, model_ids(s, "remaining"), {codex_model, "z", "a"})
	expect_ids(t, model_ids(s, "codex"), {codex_model})
	apply(t, s, command(.Remove, 3, "fixture"))
	expect_ids(t, model_ids(s, "remaining"), {codex_model, "z", "a"})
	testing.expect_value(t, s.reg_count, 1)
	apply(t, s, command(.Add, 4, "fixture", .Codex))
	expect_ids(t, model_ids(s, "fixture"), {codex_model})
}

@(test)
registrations_are_ordered_by_bytewise_id :: proc(t: ^testing.T) {
	s := new(Snapshot)
	defer free(s)
	for id, i in ([]string{"b", "a/x", "a", "c"}) {
		apply(t, s, command(.Add, u64(i), id, .OpenAI))
	}
	for want, i in ([]string{"a", "a/x", "b", "c"}) {
		testing.expect_value(t, view_at(s, BUILTIN_COUNT + i).id, want)
	}
}

@(test)
guards_reject_without_change :: proc(t: ^testing.T) {
	s := new(Snapshot)
	defer free(s)
	apply(t, s, command(.Add, 0, "one", .Codex))
	apply(t, s, command(.Add, 0, "two", .Codex), .Stale)
	apply(t, s, command(.Add, 1, "one", .Codex), .Exists)
	apply(t, s, command(.Add, 1, "codex", .Codex), .Reserved)
	apply(t, s, command(.Add, 1, "Bad", .Codex), .Bad_Value)
	apply(t, s, command(.Add, 1, "two", .None), .Bad_Value)
	apply(t, s, command(.Remove, 1, "codex"), .Reserved)
	apply(t, s, command(.Remove, 1, "absent"), .Missing)
	apply(t, s, command(.Update, 1, "absent"), .Missing)
	apply(t, s, command(.Show, 0, "absent"), .Missing)
	denied := command(.Remove, 1, "one")
	denied.grant = {.List}
	apply(t, s, denied, .Forbidden)
	env := command(.Add, 1, "three", .Codex)
	env.has_env = true
	env.env, _ = text_make("SYNTHETIC_KEY")
	apply(t, s, env, .Bad_Value)
	env.driver = .OpenAI
	apply(t, s, env)
	apply(t, s, command(.Update, 2, "three", .Codex), .Bad_Value)
	s.revision = MAX_REVISION
	apply(t, s, command(.Remove, MAX_REVISION, "one"), .Exhausted)
}

@(test)
refresh_takes_exactly_the_selection_and_unknown_is_not_configured :: proc(t: ^testing.T) {
	s := new(Snapshot)
	defer free(s)
	apply(t, s, command(.Add, 0, "one", .Codex))
	report := Observation{driver = .Codex, state = .Unknown, at = 7}
	report.id, _ = text_make("one")
	reports := [1]Observation{report}
	c := command(.Refresh, 1, "one")
	c.reports = reports[:]
	apply(t, s, c)
	v, _ := find_view(s, "one")
	testing.expect_value(t, v.obs.state, Availability.Unknown)
	sibling, _ := find_view(s, "codex")
	testing.expect(t, sibling.obs == nil, "no report before refresh")
	wrong := command(.Refresh, 2, "codex")
	wrong.reports = reports[:]
	apply(t, s, wrong, .Mismatch)
	// A configuration change invalidates the old observation; a no-op keeps it.
	apply(t, s, command(.Update, 2, "one"))
	v, _ = find_view(s, "one")
	testing.expect(t, v.obs != nil)
	apply(t, s, command(.Update, 3, "one", models = {"m"}))
	v, _ = find_view(s, "one")
	testing.expect(t, v.obs == nil)
	// A typed update keeps the driver and every omitted value.
	typed := command(.Update, 4, "one")
	typed.keep_driver = true
	typed.has_label = true
	typed.label, _ = text_make("Label")
	apply(t, s, typed)
	testing.expect_value(t, text_of(&s.regs[0].label), "Label")
	testing.expect_value(t, s.regs[0].custom.count, 1)
	changed := command(.Update, 5, "one", .OpenAI)
	changed.keep_driver = true
	apply(t, s, changed, .Mismatch)
	blank := command(.Update, 5, "one")
	blank.has_label = true
	blank.label, _ = text_make("  ")
	apply(t, s, blank, .Bad_Value)
	// The direct command may still change the driver and keeps the label.
	apply(t, s, command(.Update, 5, "one", .OpenAI))
	testing.expect_value(t, s.regs[0].driver, Driver.OpenAI)
	testing.expect_value(t, text_of(&s.regs[0].label), "Label")
}

@(test)
input_bounds_are_enforced :: proc(t: ^testing.T) {
	m: Models
	for bad in ([]string{"", "  ", "default", "a\nb", "a\x7fb"}) {
		testing.expect(t, !models_add(&m, bad), bad)
	}
	for bad in ([]string{
		"\t", "\n", "\v", "\f", "\r", " ", "\u0085", "\u00a0", "\u1680",
		"\u2000", "\u2001", "\u2002", "\u2003", "\u2004", "\u2005", "\u2006",
		"\u2007", "\u2008", "\u2009", "\u200a", "\u2028", "\u2029", "\u202f",
		"\u205f", "\u3000", " \u1680\u3000", "a\xff", "a\u0085",
	}) {
		testing.expect(t, !valid_custom_model_input(bad), bad)
		testing.expect(t, !models_add(&m, bad) && m == Models{}, "invalid input leaves declarations untouched")
	}
	legacy_blank :: "\u3000"
	testing.expect(t, valid_model(legacy_blank) && valid_label(legacy_blank), "stored model and label validation stay separate")
	legacy := Models{count = 1}
	legacy.items[0], _ = text_make(legacy_blank)
	before := legacy
	testing.expect(t, !models_add(&legacy, legacy_blank) && legacy == before, "explicit legacy duplicate is refused")
	for id in ([]string{"\u200b", "\ufeff", "\u3000試験 モデル\u00a0"}) {
		testing.expect(t, models_add(&legacy, id), "valid declaration")
		testing.expect_value(t, text_of(&legacy.items[legacy.count - 1]), id)
	}
	for i in 0 ..< MAX_CUSTOM {
		b := [2]u8{'m', u8('A' + i)}
		testing.expect(t, models_add(&m, string(b[:])))
	}
	testing.expect(t, models_add(&m, "mA"), "a duplicate never exceeds the bound")
	testing.expect(t, !models_add(&m, "extra"))
	for bad in ([]string{"", "-a", "A", "a b", "a.b"}) {
		testing.expect(t, !valid_id(bad), bad)
	}
	for bad in ([]string{"", "1A", "a", "A-B", "sk-literal"}) {
		testing.expect(t, !valid_env(bad), bad)
	}
	_, ok := parse_revision("9223372036854775807")
	testing.expect(t, ok)
	for bad in ([]string{"", "01", "-1", "+1", "9223372036854775808"}) {
		_, ok = parse_revision(bad)
		testing.expect(t, !ok, bad)
	}
	long: [MAX_MODEL + 1]u8
	for &b in long {b = 'm'}
	long[MAX_MODEL - 1] = 'x'
	text, fits := text_make(string(long[:256]))
	testing.expect(t, fits && text_of(&text) == string(long[:256]), "256 bytes round trip")
	_, fits = text_make(string(long[:257]))
	testing.expect(t, !fits, "257 bytes refused")
	testing.expect(t, valid_model(string(long[:256])) && !valid_model(string(long[:257])))
	testing.expect(t, valid_label(string(long[:128])) && !valid_label(string(long[:129])))
	testing.expect(t, valid_custom_model_input(string(long[:256])) && !valid_custom_model_input(string(long[:257])))

	cur := configured()
	defer free(cur)
	apply(t, cur, command(.Add, 0, "fixture", .OpenAI, {"old"}))
	next := new(Snapshot)
	defer free(next)
	request := Replacement{
		grant = {namespace = "local", id = "fixture", rights = {.Add, .Remove}},
		expected = 1,
		id = "fixture",
		driver = .OpenAI,
		custom = []string{"valid", legacy_blank},
	}
	testing.expect_value(t, decide_replacement(cur, "local", &request, next), Reason.Bad_Value)
	testing.expect(t, next^ == cur^, "a blank after a valid declaration leaves replacement state untouched")
	request.expected = 0
	testing.expect_value(t, decide_replacement(cur, "local", &request, next), Reason.Stale)
	testing.expect(t, next^ == cur^, "the direct replacement revision guard still precedes input validation")
}
