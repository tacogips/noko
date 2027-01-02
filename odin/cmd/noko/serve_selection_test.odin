#+test
#+build darwin
package main

// Exclusive `workflow serve` selection
// (docs/migration/noko-serve-selection.md). The fixtures below are written
// independently of the classifier: one complete tail for each of the twenty
// modes, then the extra forms of the same modes. Everything here is pure.

import "core:slice"
import "core:strings"
import "core:testing"
import flowapi "../../flowapi"

@(private = "file")
SEL_HEADS :: [20]string{
	"--configuration", "--managed", "--session-directory", "--session-activity", "--loop-views", "--manager", "--catalog",
	"--configuration-profiles", "--configuration-admin", "--runtime", "--launch", "--execute-workflow", "--generation",
	"--session-diff", "--control", "--rerun", "--lineage", "--rerun-session", "--session-views", "--session-snapshot",
}

@(private = "file")
SEL_LEADS :: [20]Serve_Token{
	.Configuration, .Managed, .Session_Directory, .Session_Activity, .Loop_Views, .Manager, .Catalog,
	.Configuration_Profiles, .Configuration_Admin, .Runtime, .Launch, .Execute_Workflow, .Generation,
	.Session_Diff, .Control, .Rerun, .Lineage, .Rerun_Session, .Session_Views, .Session_Snapshot,
}

@(private = "file")
SEL_MODIFIERS :: [2]string{"--profiles", "--console"}

@(private = "file")
SEL_ROOT :: "/private/serve-selection"
@(private = "file")
SEL_ID :: "000102030405060708090a0b0c0d0e0f"
@(private = "file")
SEL_DIGEST :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
@(private = "file")
SEL_GRANT :: "--authorize-launch --claude /opt/claude --workdir /tmp/work --home /tmp/home"

// The first twenty entries follow SEL_HEADS.
@(private = "file")
SEL_FORMS :: [26]string{
	"--configuration --profiles --profile-dir " + SEL_ROOT + " --allow configuration --once",
	"--managed catalog --keys " + SEL_ROOT + " --instance " + SEL_ID + " --generation 1 --scope catalog.read",
	"--session-directory --store " + SEL_ROOT + " --once",
	"--session-activity 1 --store " + SEL_ROOT + " --once --allow health",
	"--loop-views " + SEL_DIGEST + " 1@1 --store " + SEL_ROOT + " --once",
	"--manager 1 --store " + SEL_ROOT + " --once --allow read",
	"--catalog --once --read --allow-dependency dep",
	"--configuration-profiles --profile-dir " + SEL_ROOT + " --allow read --once",
	"--configuration-admin default --root " + SEL_ROOT + " --once --allow updateAssistantConfiguration",
	"--runtime 1 --store " + SEL_ROOT + " --once",
	"--launch 1 --store " + SEL_ROOT + " --once /private/flow.json",
	"--execute-workflow 1 --workflow-name demo --workflow-id demo-1 --store " + SEL_ROOT + " --once /private/flow.json",
	"--generation 1 --runtime 1 --store " + SEL_ROOT,
	"--session-diff 1 2 --store " + SEL_ROOT + " --once",
	"--control 1 --store " + SEL_ROOT + " --once --allow cancel --if-revision 1",
	"--rerun --once --allow rerun --if-revision 12 --store " + SEL_ROOT + " --run-id 8 --from-run 7 --from-step review " + SEL_GRANT,
	"--lineage 8 --store " + SEL_ROOT + " --once",
	"--rerun-session --workflow-id demo --once --allow rerun --if-revision 12 --store " + SEL_ROOT +
	" --run-id 8 --from-run 7 --from-step review " + SEL_GRANT,
	"--session-views 1 --store " + SEL_ROOT + " --once --allow family",
	"--session-snapshot 1 --store " + SEL_ROOT + " --once --allow snapshot",
	// Extra forms of the modes above.
	"--configuration --profile-dir " + SEL_ROOT + " --profile dev --allow read --once",
	"--managed runtime 1 --store " + SEL_ROOT + " --keys " + SEL_ROOT + " --instance " + SEL_ID +
	" --generation 2 --scope session.status",
	"--generation 1 --runtime 1 --store " + SEL_ROOT + " --console dev",
	"--runtime 1 --store " + SEL_ROOT + " --once --events",
	"--runtime 1 --store " + SEL_ROOT + " --once --models",
	"--catalog --read --source --author --delete",
}

@(private = "file")
sel_tail :: proc(text: string) -> []string {
	return strings.fields(text, context.temp_allocator)
}

@(private = "file")
sel_join :: proc(parts: ..[]string) -> []string {
	return slice.concatenate(parts, context.temp_allocator)
}

// What the one selected entry would do with the tail, by its exact parser.
@(private = "file")
sel_accepts :: proc(lead: Serve_Token, tail: []string) -> (accepted: bool) {
	switch lead {
	case .None:
		route, _, _, _ := flowapi.route_ex(tail)
		accepted = route != .Usage
	case .Profiles, .Console:
	case .Configuration:
		if config_unified_selected(tail) {
			_, _, accepted = config_unified_parse(tail)
		} else {
			_, _, accepted = config_serve_parse(tail)
		}
	case .Managed: _, accepted = managed_serve_parse(tail)
	case .Session_Directory: _, accepted = directory_serve_parse(tail)
	case .Session_Activity: _, _, accepted = activity_serve_parse(tail)
	case .Loop_Views: _, _, accepted = loop_serve_parse(tail)
	case .Manager: _, _, accepted = manager_serve_parse(tail)
	case .Catalog: _, _, accepted = catalog_serve_parse(tail)
	case .Configuration_Profiles: _, _, accepted = config_profiles_parse(tail)
	case .Configuration_Admin: _, _, accepted = config_admin_parse(tail)
	case .Runtime: _, _, accepted = runtime_serve_parse(tail)
	case .Launch: _, _, accepted = launch_serve_parse(tail)
	case .Execute_Workflow: _, _, accepted = execute_serve_parse(tail)
	case .Generation:
		if len(tail) == 8 && tail[6] == "--console" {
			_, _, accepted = console_serve_parse(tail)
		} else {
			_, _, accepted = generation_serve_parse(tail)
		}
	case .Session_Diff: _, _, accepted = diff_serve_parse(tail)
	case .Control: _, _, accepted = control_serve_parse(tail)
	case .Rerun, .Lineage: _, _, accepted = rerun_serve_parse(tail)
	case .Rerun_Session: _, _, accepted = session_rerun_parse(tail)
	case .Session_Views: _, _, accepted = views_serve_parse(tail)
	case .Session_Snapshot: _, _, accepted = snapshot_serve_parse(tail)
	}
	return
}

// The exit status of the real entry behind `lead`. Call it only with a help
// tail: every entry answers those before any signal, store, key or bind.
@(private = "file")
sel_help_exit :: proc(lead: Serve_Token, tail: []string) -> int {
	switch lead {
	case .None, .Profiles, .Console:
	case .Configuration:
		if config_unified_selected(tail) { return config_unified_serve_main(tail) }
		return config_serve_main(tail)
	case .Managed: return managed_serve_main(tail)
	case .Session_Directory: return session_directory_serve_main(tail)
	case .Session_Activity: return activity_serve_main(tail)
	case .Loop_Views: return loop_serve_main(tail)
	case .Manager: return manager_serve_main(tail)
	case .Catalog: return catalog_serve_main(tail)
	case .Configuration_Profiles: return config_profiles_serve_main(tail)
	case .Configuration_Admin: return config_admin_serve_main(tail)
	case .Runtime: return runtime_serve_main(tail)
	case .Launch: return launch_serve_main(tail)
	case .Execute_Workflow: return execute_serve_main(tail)
	case .Generation: return generation_serve_main(tail)
	case .Session_Diff: return diff_serve_main(tail)
	case .Control: return control_serve_main(tail)
	case .Rerun, .Lineage: return rerun_serve_main(tail)
	case .Rerun_Session: return session_rerun_main(tail)
	case .Session_Views: return views_serve_main(tail)
	case .Session_Snapshot: return snapshot_serve_main(tail)
	}
	return -1
}

// One help form, checked in three separate steps: the dispatcher admits it to
// `want`, the exact parser takes it or not, and the real entry exits as stated.
@(private = "file")
sel_expect_help :: proc(t: ^testing.T, tail: []string, want: Serve_Token, parses: bool, status: int, loc := #caller_location) {
	flags := strings.join(tail, " ", context.temp_allocator)
	lead, admitted := serve_select(tail)
	testing.expectf(t, admitted && lead == want, "dispatcher `%s`: got (%v, %v), want (%v, true)", flags, lead, admitted, want, loc = loc)
	parsed := sel_accepts(want, tail)
	testing.expectf(t, parsed == parses, "parser `%s`: got %v, want %v", flags, parsed, parses, loc = loc)
	exit := sel_help_exit(want, tail)
	testing.expectf(t, exit == status, "entry `%s`: exit %d, want %d", flags, exit, status, loc = loc)
}

// Refused before effects: by the classifier, or by the one selected parser.
@(private = "file")
sel_refused_before_effects :: proc(tail: []string) -> bool {
	lead, admitted := serve_select(tail)
	return !admitted || !sel_accepts(lead, tail)
}

@(private = "file")
sel_denied :: proc(t: ^testing.T, tail: []string, loc := #caller_location) {
	lead, admitted := serve_select(tail)
	testing.expect(t, !admitted && lead == .None, strings.join(tail, " ", context.temp_allocator), loc = loc)
}

@(private = "file")
sel_rerun_head :: proc(head: string) -> bool {
	return head == "--rerun" || head == "--lineage"
}

@(test)
serve_selection_vocabulary_has_twenty_heads :: proc(t: ^testing.T) {
	heads, leads := SEL_HEADS, SEL_LEADS
	seen: bit_set[Serve_Token]
	for head, i in heads {
		testing.expect_value(t, serve_token(head), leads[i])
		seen += {leads[i]}
	}
	testing.expect_value(t, card(seen), 20)
	testing.expect_value(t, serve_token("--profiles"), Serve_Token.Profiles)
	testing.expect_value(t, serve_token("--console"), Serve_Token.Console)
	// Every member of the enum is one of these, so a new one needs a fixture.
	testing.expect_value(t, len(Serve_Token), 1 + 2 + 20)
	for alias in ([]string{"--catalog=1", "--Catalog", "--cat", "--catalogs", "catalog", "./--catalog", "-catalog", "", " --catalog"}) {
		testing.expect_value(t, serve_token(alias), Serve_Token.None)
	}
}

@(test)
serve_selection_admits_every_exact_form :: proc(t: ^testing.T) {
	forms, leads, heads := SEL_FORMS, SEL_LEADS, SEL_HEADS
	extra := [6]Serve_Token{.Configuration, .Managed,.Generation, .Runtime, .Runtime, .Catalog}
	count := 0
	for text, i in forms {
		tail := sel_tail(text)
		before := slice.clone(tail, context.temp_allocator)
		want := leads[i] if i < 20 else extra[i - 20]
		lead, admitted := serve_select(tail)
		testing.expect(t, admitted && lead == want, text)
		testing.expect(t, sel_accepts(lead, tail), text)
		testing.expect(t, slice.equal(tail, before), text)
		testing.expect_value(t, rerun_mode_mixed(tail), false)
		count += 1
	}
	for head, i in heads {
		// The managed entry answers help ahead of its parser, which refuses it.
		// The directory host has no help form: its own usage exit answers.
		directory := head == "--session-directory"
		sel_expect_help(t, {head, "--help"}, leads[i], !directory && head != "--managed", 2 if directory else 0)
		count += 1
	}
	sel_expect_help(t, {"--configuration", "--profiles", "--help"}, .Configuration, true, 0)
	sel_expect_help(t, {"--session-snapshot", "-h"}, .Session_Snapshot, true, 0)
	sel_expect_help(t, {"--managed", "catalog", "--help"}, .Managed, false, 0)
	sel_expect_help(t, {"--managed", "runtime", "--help"}, .Managed, false, 0)
	count += 4
	testing.expect_value(t, count, 26 + 20 + 4)
}

@(test)
serve_selection_refuses_all_ordered_pairs :: proc(t: ^testing.T) {
	forms, heads := SEL_FORMS, SEL_HEADS
	adjacent, complete := 0, 0
	for first, i in heads {
		for second, k in heads {
			mixed := sel_rerun_head(first) || sel_rerun_head(second)
			pair := []string{first, second}
			sel_denied(t, pair)
			testing.expect_value(t, rerun_mode_mixed(pair), mixed)
			adjacent += 1
			joined := sel_join(sel_tail(forms[i]), sel_tail(forms[k]))
			sel_denied(t, joined)
			testing.expect_value(t, rerun_mode_mixed(joined), mixed)
			complete += 1
		}
	}
	testing.expect_value(t, adjacent, 400)
	testing.expect_value(t, complete, 400)
}

@(test)
serve_selection_modifiers_never_lead_or_move :: proc(t: ^testing.T) {
	heads, modifiers := SEL_HEADS, SEL_MODIFIERS
	count := 0
	for modifier in modifiers {
		for head in heads {
			sel_denied(t, {modifier, head})
			count += 1
			tail := []string{head, modifier}
			// The one adjacent nested form is left to the unified parser.
			if head == "--configuration" && modifier == "--profiles" {
				testing.expect(t, sel_refused_before_effects(tail))
			} else {
				sel_denied(t, tail)
			}
			count += 1
		}
	}
	sel_denied(t, {"--profiles", "--console"})
	sel_denied(t, {"--console", "--profiles"})
	count += 2
	testing.expect_value(t, count, 82)
}

@(test)
serve_selection_refuses_displaced_unknown_and_file_prefixed :: proc(t: ^testing.T) {
	denied := []string{
		// Displaced or repeated nested spellings.
		"--configuration --profile-dir /r --profiles",
		"--configuration x --profiles",
		"--configuration --profiles --profiles",
		"--catalog --profiles",
		"--generation 1 --profiles",
		"--generation --runtime",
		"--generation 1 x --runtime",
		"--generation 1 --runtime --runtime",
		"--runtime 1 --generation",
		"--generation 1 --runtime 1 --store --console",
		"--runtime 1 --store /r --once --once --console",
		"--managed catalog --keys /r --instance i x --generation",
		"--managed runtime 1 --store /r --generation",
		"--managed other --keys /r --instance i --generation",
		"--catalog --once --catalog",
		// File forms never carry a selector.
		"flow.json --catalog",
		"--once --catalog",
		"--file --runtime",
		"--check-agent --file --launch",
		"--once --check-agent --file --session-snapshot",
		// Unknown reserved spellings.
		"--bogus",
		"--bogus --catalog",
		"--once --bogus",
		"--file --bogus",
		"--catalog --read --allow-dependency --bogus",
		"--execute-workflow 1 --workflow-name --bogus --workflow-id id --store /r --once /private/flow.json",
		"--execute-workflow 1 --workflow-name name --workflow-id --bogus --store /r --once /private/flow.json",
		"--rerun-session --workflow-id --bogus",
		// Neither a mode nor a file form.
		"--once",
		"a b",
		"--once --help",
	}
	for text in denied {
		sel_denied(t, sel_tail(text))
	}
	sel_denied(t, {})
	// Truncated nested forms and unknown options in ordinary slots reach only
	// the leading parser, which refuses them.
	parser_refused := []string{
		"--configuration --profiles",
		"--managed catalog --keys /r --instance i --generation",
		"--generation 1 --runtime",
		"--generation 1 --runtime 1 --store /r --console",
		"--catalog --bogus",
		"--runtime 1 --store /r --once --bogus",
		"--rerun --once --allow rerun --if-revision 1 --store /r --run-id 8 --from-run 7 --from-step --bogus " + SEL_GRANT,
	}
	for text in parser_refused {
		testing.expect(t, sel_refused_before_effects(sel_tail(text)), text)
	}
	testing.expect_value(t, len(denied), 31)
	testing.expect_value(t, len(parser_refused), 7)
}

@(test)
serve_selection_refuses_a_selector_in_every_data_slot :: proc(t: ^testing.T) {
	forms, heads := SEL_FORMS, SEL_HEADS
	count := 0
	for text in forms {
		tail := sel_tail(text)
		rerun_form := sel_rerun_head(tail[0])
		for at in 1 ..< len(tail) {
			if strings.has_prefix(tail[at], "--") {continue}
			for head in heads {
				mutated := slice.clone(tail, context.temp_allocator)
				mutated[at] = head
				sel_denied(t, mutated)
				testing.expect(t, rerun_mode_mixed(mutated) == (rerun_form || sel_rerun_head(head)), text)
				count += 1
			}
		}
	}
	testing.expect_value(t, count, 1760)
}

@(test)
serve_selection_keeps_file_forms_and_ordinary_data :: proc(t: ^testing.T) {
	admitted := []string{
		"--help",
		"flow.json",
		"--once flow.json",
		"--file flow.json",
		"--once --file flow.json",
		"--check-agent --file flow.json",
		"--once --check-agent --file flow.json",
		"runtime",
		"catalog",
		"./--manager",
		"--file /private/--catalog.json",
	}
	for text in admitted {
		tail := sel_tail(text)
		lead, ok := serve_select(tail)
		testing.expect(t, ok && lead == .None, text)
		testing.expect(t, sel_accepts(lead, tail), text)
	}
	// Flag text that is not the whole word stays data.
	for text in ([]string{"--catalog --read --allow-dependency runtime", "--catalog --read --allow-dependency x--manager"}) {
		tail := sel_tail(text)
		lead, ok := serve_select(tail)
		testing.expect(t, ok && lead == .Catalog, text)
		testing.expect(t, sel_accepts(lead, tail), text)
	}
	testing.expect_value(t, len(admitted), 11)
}

@(test)
serve_selection_refusal_usage_keeps_its_priority :: proc(t: ^testing.T) {
	Case :: struct {
		tail, usage: string,
	}
	cases := []Case{
		{"--catalog --rerun", RERUN_SERVE_USAGE},
		{"--managed --configuration", CONFIG_UNIFIED_USAGE},
		{"--configuration --configuration-admin", CONFIG_UNIFIED_USAGE},
		{"--managed --catalog", MANAGED_USAGE},
		{"--session-directory --catalog", DIRECTORY_SERVE_USAGE},
		{"--session-activity --catalog", ACTIVITY_SERVE_USAGE},
		{"--loop-views --catalog", LOOP_SERVE_USAGE},
		{"--manager --catalog", MANAGER_SERVE_USAGE},
		{"--runtime --configuration-admin --configuration-profiles --catalog", CATALOG_SERVE_USAGE},
		{"--runtime --configuration-admin --configuration-profiles", CONFIG_PROFILES_USAGE},
		{"--runtime --configuration-admin", CONFIG_ADMIN_USAGE},
		{"--runtime --manager", RUNTIME_SERVE_USAGE},
		{"--session-views --session-snapshot", VIEWS_SERVE_USAGE},
		{"--generation 1 --runtime 1 --store --launch --console dev", CONSOLE_USAGE},
		{"--generation --launch", GEN_USAGE},
		{"--profiles", flowapi.USAGE_LINE},
		{"flow.json --launch", flowapi.USAGE_LINE},
		{"", flowapi.USAGE_LINE},
	}
	for c in cases {
		testing.expect(t, serve_refusal_usage(sel_tail(c.tail)) == c.usage, c.tail)
	}
	testing.expect_value(t, len(cases), 18)
}
