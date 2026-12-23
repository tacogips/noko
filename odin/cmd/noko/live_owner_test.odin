#+build darwin
#+test
package main

// One owner of `workflow serve` across the joined manager, web and board
// commands (docs/migration/noko-live-manager-board.md). The fixtures and the
// expected positions are written independently of the classifier. The real
// entries are called only with tails that end at their own usage exit.

import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import flowapi "../../flowapi"

@(private = "file")
LO_ROOT :: "/private/live-owner"
@(private = "file")
LO_ID :: "000102030405060708090a0b0c0d0e0f"
@(private = "file")
LO_DIGEST :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
@(private = "file")
LO_GRANT :: " --authorize-launch --claude /opt/claude --workdir /tmp/work --home /tmp/home"

@(private = "file")
LO_WORDS :: [22]string{
	"--configuration", "--managed", "--session-directory", "--session-activity", "--loop-views", "--manager", "--catalog",
	"--configuration-profiles", "--configuration-admin", "--runtime", "--launch", "--execute-workflow", "--generation",
	"--session-diff", "--control", "--rerun", "--lineage", "--rerun-session", "--session-views", "--session-snapshot",
	"--profiles", "--console",
}

@(private = "file")
LO_UNIFIED :: 0
@(private = "file")
LO_MANAGED_CATALOG :: 2
@(private = "file")
LO_MANAGED_RUNTIME :: 3
@(private = "file")
LO_GENERATION :: 16
@(private = "file")
LO_CONSOLE :: 17

// Complete forms. ROOT stands for the private root of the form.
@(private = "file")
LO_FORMS :: [26]string{
	"--configuration --profiles --profile-dir ROOT --allow configuration --once",
	"--configuration --profile-dir ROOT --profile dev --allow read --once",
	"--managed catalog --keys ROOT --instance " + LO_ID + " --generation 1 --scope catalog.read",
	"--managed runtime 1 --store ROOT --keys ROOT --instance " + LO_ID + " --generation 2 --scope session.status",
	"--session-directory --store ROOT --once",
	"--session-activity 1 --store ROOT --once --allow health",
	"--loop-views " + LO_DIGEST + " 1@1 --store ROOT --once",
	"--manager 1 --store ROOT --once --allow read",
	"--manager 1 --store ROOT --once --allow send --if-revision 1",
	"--catalog --once --read --allow-dependency dep",
	"--catalog --lifecycle --once --read --author --activate",
	"--configuration-profiles --profile-dir ROOT --allow read --once",
	"--configuration-admin default --root ROOT --once --allow updateAssistantConfiguration",
	"--runtime 1 --store ROOT --once",
	"--launch 1 --store ROOT --once /private/flow.json",
	"--execute-workflow 1 --workflow-name demo --workflow-id demo-1 --store ROOT --once /private/flow.json",
	"--generation 1 --runtime 1 --store ROOT",
	"--generation 1 --runtime 1 --store ROOT --console dev",
	"--session-diff 1 2 --store ROOT --once",
	"--control 1 --store ROOT --once --allow cancel --if-revision 1",
	"--rerun --once --allow rerun --if-revision 12 --store ROOT --run-id 8 --from-run 7 --from-step review" + LO_GRANT,
	"--lineage 8 --store ROOT --once",
	"--rerun-session --workflow-id demo --once --allow rerun --if-revision 12 --store ROOT --run-id 8 --from-run 7 --from-step review" + LO_GRANT,
	"--session-views 1 --store ROOT --once --allow family",
	"--session-snapshot 1 --store ROOT --once --allow snapshot",
	"--once --check-agent --file flow.json",
}

@(private = "file")
lo_fields :: proc(text: string, root := LO_ROOT) -> []string {
	replaced, _ := strings.replace_all(text, "ROOT", root, context.temp_allocator)
	return strings.fields(replaced, context.temp_allocator)
}

@(private = "file")
lo_insert :: proc(tail: []string, at: int, word: string) -> []string {
	return slice.concatenate([][]string{tail[:at], {word}, tail[at:]}, context.temp_allocator)
}

// The exact parser of the one selected owner.
@(private = "file")
lo_parses :: proc(lead: Serve_Token, tail: []string) -> (ok: bool) {
	switch lead {
	case .None:
		route, _, _, _ := flowapi.route_ex(tail)
		ok = route != .Usage
	case .Profiles, .Console:
	case .Configuration:
		if config_unified_selected(tail) {
			_, _, ok = config_unified_parse(tail)
		} else {
			_, _, ok = config_serve_parse(tail)
		}
	case .Managed: _, ok = managed_serve_parse(tail)
	case .Session_Directory: _, ok = directory_serve_parse(tail)
	case .Session_Activity: _, _, ok = activity_serve_parse(tail)
	case .Loop_Views: _, _, ok = loop_serve_parse(tail)
	case .Manager: _, _, ok = manager_serve_parse(tail)
	case .Catalog:
		if len(tail) >= 2 && tail[1] == "--lifecycle" {
			_, ok = lifecycle_serve_parse(tail)
		} else {
			_, _, ok = catalog_serve_parse(tail)
		}
	case .Configuration_Profiles: _, _, ok = config_profiles_parse(tail)
	case .Configuration_Admin: _, _, ok = config_admin_parse(tail)
	case .Runtime: _, _, ok = runtime_serve_parse(tail)
	case .Launch: _, _, ok = launch_serve_parse(tail)
	case .Execute_Workflow: _, _, ok = execute_serve_parse(tail)
	case .Generation:
		if len(tail) == 8 && tail[6] == "--console" {
			_, _, ok = console_serve_parse(tail)
		} else {
			_, _, ok = generation_serve_parse(tail)
		}
	case .Session_Diff: _, _, ok = diff_serve_parse(tail)
	case .Control: _, _, ok = control_serve_parse(tail)
	case .Rerun, .Lineage: _, _, ok = rerun_serve_parse(tail)
	case .Rerun_Session: _, _, ok = session_rerun_parse(tail)
	case .Session_Views: _, _, ok = views_serve_parse(tail)
	case .Session_Snapshot: _, _, ok = snapshot_serve_parse(tail)
	}
	return
}

// Whether the tail would pass both the one decision and its owner's grammar.
@(private = "file")
lo_reaches_effects :: proc(tail: []string) -> bool {
	lead, admitted := serve_select(tail)
	return admitted && lo_parses(lead, tail)
}

@(test)
live_owner_complete_forms_reach_one_owner :: proc(t: ^testing.T) {
	forms := LO_FORMS
	for text in forms {
		testing.expect(t, lo_reaches_effects(lo_fields(text)), text)
	}
}

@(test)
live_owner_refuses_every_insertion :: proc(t: ^testing.T) {
	forms, words := LO_FORMS, LO_WORDS
	count := 0
	for text in forms {
		tail := lo_fields(text)
		for at in 0 ..= len(tail) {
			for word in words {
				mutated := lo_insert(tail, at, word)
				testing.expect(t, !lo_reaches_effects(mutated), strings.join(mutated, " ", context.temp_allocator))
				count += 1
			}
		}
	}
	testing.expect_value(t, count, 5236)
}

@(test)
live_owner_refuses_every_word_pair_and_repeat :: proc(t: ^testing.T) {
	words := LO_WORDS
	count := 0
	for first in words {
		for second in words {
			pair := []string{first, second}
			testing.expect(t, !lo_reaches_effects(pair), strings.join(pair, " ", context.temp_allocator))
			count += 1
		}
	}
	testing.expect_value(t, count, 484)
}

@(test)
live_owner_help_reaches_one_owner :: proc(t: ^testing.T) {
	words := LO_WORDS
	heads, count, nested := 0, 0, 0
	for head in words {
		if head == "--profiles" || head == "--console" { continue }
		help := []string{head, "--help"}
		lead, admitted := serve_select(help)
		testing.expect(t, admitted && lead == serve_token(head), head)
		heads += 1
		for at in 0 ..= len(help) {
			for word in words {
				mutated := lo_insert(help, at, word)
				_, accepted := serve_select(mutated)
				// Unified configuration help is the one form with a second word.
				unified := head == "--configuration" && word == "--profiles" && at == 1
				testing.expect(t, accepted == unified, strings.join(mutated, " ", context.temp_allocator))
				if unified { nested += 1 }
				count += 1
			}
		}
	}
	testing.expect_value(t, heads, 20)
	testing.expect_value(t, count, 1320)
	testing.expect_value(t, nested, 1)
}

@(test)
live_owner_nested_words_stand_at_one_position :: proc(t: ^testing.T) {
	Nested :: struct {
		form: int,
		word: string,
		at:   int,
	}
	cases := []Nested{
		{LO_UNIFIED, "--profiles", 1},
		{LO_MANAGED_CATALOG, "--generation", 6},
		{LO_MANAGED_RUNTIME, "--generation", 9},
		{LO_GENERATION, "--runtime", 2},
		{LO_CONSOLE, "--console", 6},
	}
	forms := LO_FORMS
	count := 0
	for c in cases {
		tail := lo_fields(forms[c.form])
		if !testing.expect(t, c.at < len(tail) && tail[c.at] == c.word, forms[c.form]) { continue }
		rest := slice.concatenate([][]string{tail[:c.at], tail[c.at + 1:]}, context.temp_allocator)
		for at in 1 ..= len(rest) {
			moved := lo_insert(rest, at, c.word)
			_, admitted := serve_select(moved)
			testing.expect(t, admitted == (at == c.at), strings.join(moved, " ", context.temp_allocator))
			count += 1
		}
	}
	testing.expect_value(t, count, 39)
}

@(test)
live_owner_missing_operands_stop_before_effects :: proc(t: ^testing.T) {
	// Forms whose grammar has no shorter complete spelling.
	fixed := []int{2, 3, 4, 5, 6, 7, 11, 12, 13, 16, 18, 21, 23, 24}
	forms := LO_FORMS
	count := 0
	for form in fixed {
		tail := lo_fields(forms[form])
		for length in 1 ..< len(tail) {
			testing.expect(t, !lo_reaches_effects(tail[:length]), strings.join(tail[:length], " ", context.temp_allocator))
			count += 1
		}
	}
	testing.expect_value(t, count, 82)
}

@(test)
live_owner_paths_and_values_that_contain_a_word_stay_data :: proc(t: ^testing.T) {
	roots := []string{"/private/--manager", "/private/x--rerun", "/private/--catalog.d", "/private/--generation=1"}
	forms := LO_FORMS
	for root in roots {
		testing.expect_value(t, serve_token(root), Serve_Token.None)
		for text in forms {
			tail := lo_fields(text, root)
			testing.expect(t, lo_reaches_effects(tail), strings.join(tail, " ", context.temp_allocator))
			testing.expect_value(t, rerun_mode_mixed(tail), false)
		}
	}
	for text in ([]string{
		"--catalog --read --allow-dependency x--manager",
		"--catalog --read --allow-dependency --manager=1",
		"--catalog --once --consolidate --replacement-bundle h=--manager.json --read --author",
	}) {
		lead, admitted := serve_select(lo_fields(text))
		// A `--` spelling after a value option is refused rather than read as data.
		testing.expect(t, admitted == !strings.contains(text, " --manager=1"), text)
		testing.expect(t, lead == (Serve_Token.Catalog if admitted else Serve_Token.None), text)
	}
}

@(test)
live_owner_keeps_rerun_apart_from_rerun_session :: proc(t: ^testing.T) {
	testing.expect(t, rerun_mode_mixed({"--rerun-session", "--rerun"}))
	testing.expect(t, rerun_mode_mixed({"--rerun-session", "--lineage"}))
	testing.expect(t, rerun_mode_mixed({"--rerun", "--rerun-session"}))
	testing.expect(t, rerun_mode_mixed({"--manager", "--rerun"}))
	testing.expect(t, !rerun_mode_mixed({"--rerun-session", "--launch"}))
	testing.expect(t, serve_refusal_usage({"--rerun-session", "--launch"}) == SESSION_RERUN_USAGE)
	testing.expect(t, serve_refusal_usage({"--rerun-session", "--rerun"}) == RERUN_SERVE_USAGE)
}

@(test)
live_owner_sole_and_incomplete_owners_exit_at_their_own_usage :: proc(t: ^testing.T) {
	for word in ([]string{"--managed", "--manager", "--session-directory", "--runtime", "--launch"}) {
		lead, admitted := serve_select({word})
		testing.expect(t, admitted && lead == serve_token(word), word)
		testing.expect(t, !lo_parses(lead, {word}), word)
	}
	testing.expect_value(t, managed_serve_main({"--managed"}), 2)
	testing.expect_value(t, manager_serve_main({"--manager"}), 2)
	testing.expect_value(t, session_directory_serve_main({"--session-directory"}), 2)
	testing.expect_value(t, runtime_serve_main({"--runtime"}), 2)
	testing.expect_value(t, launch_serve_main({"--launch"}), 2)

	incomplete := []string{"--generation", "1", "--runtime", "1"}
	_, admitted := serve_select(incomplete)
	testing.expect(t, !admitted)
	testing.expect(t, serve_refusal_usage(incomplete) == GEN_USAGE)

	testing.expect(t, serve_refusal_usage({"--manager", "--managed"}) == MANAGER_SERVE_USAGE)
	testing.expect(t, serve_refusal_usage({"--managed", "--manager"}) == MANAGED_USAGE)
}

@(test)
live_owner_refused_writes_leave_an_absent_root_absent :: proc(t: ^testing.T) {
	root :: "/private/noko-live-owner-absent-root"
	if !testing.expect(t, !os.exists(root), "fixture root must be absent") { return }
	testing.expect_value(t, manager_serve_main({"--manager", "1", "--store", root, "--once", "--allow", "send"}), 2)
	testing.expect_value(t, session_directory_serve_main({"--session-directory", "--store", root}), 2)
	testing.expect_value(t, runtime_serve_main({"--runtime", "1", "--store", root}), 2)
	testing.expect_value(t, managed_serve_main({"--managed", "runtime", "1", "--store", root}), 2)
	testing.expect_value(t, work_serve_main({"--store", root, "--topic", "topic:demo", "--once", "--manager"}), 2)
	testing.expect_value(t, task_serve_main(root, "topic:demo", {"--profile", "packet", "--task", "t-a", "--once", "--manager"}), 2)
	testing.expect(t, !os.exists(root))
}

@(test)
live_owner_work_task_and_lifecycle_words_stay_local :: proc(t: ^testing.T) {
	testing.expect(t, lifecycle_selected({"activate"}))
	testing.expect(t, lifecycle_selected({"deactivate"}))
	testing.expect(t, !lifecycle_selected({"serve", "--catalog", "--lifecycle"}))
	testing.expect(t, !lifecycle_selected({"manager", "activate"}))
	testing.expect(t, task_attempts_selected({"serve", "--attempts"}))
	testing.expect(t, task_attempts_selected({"takeover"}))

	// The task packet forms own their generation operand.
	request := []string{"--profile", "request", "--task", "t-a", "--generation", "3", "--allow", "handover", "--once"}
	_, request_ok := task_serve_parse(request)
	testing.expect(t, request_ok)
	_, admitted := serve_select(request)
	testing.expect(t, !admitted)

	work := []string{"--store", LO_ROOT, "--topic", "topic:demo", "--once"}
	_, _, work_ok := work_serve_parse(work)
	testing.expect(t, work_ok)
	words := LO_WORDS
	count := 0
	for at in 0 ..= len(work) {
		for word in words {
			_, _, accepted := work_serve_parse(lo_insert(work, at, word))
			testing.expect(t, !accepted, word)
			count += 1
		}
	}
	testing.expect_value(t, count, 132)
}
