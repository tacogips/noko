#+test
#+build darwin
package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:testing"
import host "../../runhost"
import tui "../../tui"
import tc "../../tuicontrol"

@(test)
desk_questions_leave_the_owner_to_a_local_answer :: proc(t: ^testing.T) {
	first, first_ok := tc.subject_make("1", max(u64))
	revised, revised_ok := tc.subject_make("1", max(u64) - 1)
	if !testing.expect(t, first_ok && revised_ok) {return}

	answers: tui.Desk_Answers
	testing.expect(t, !tui.desk_answer_pending(answers, "1"))
	testing.expect(t, !tui.desk_answer_pending(answers, "2"))
	for answer in ([2]tc.Subject{first, revised}) {
		answers[0] = answer
		testing.expect(t, tui.desk_answer_pending(answers, "1"))
		testing.expect(t, !tui.desk_answer_pending(answers, "2"))
		testing.expect(t, !tui.desk_answer_pending(answers, "10"))
	}
	answers[0] = {}
	testing.expect(t, !tui.desk_answer_pending(answers, "1"))
	testing.expect(t, !tui.desk_answer_pending(answers, "2"))

	when #config(NOKO_TUI_OWNER_TEST, false) {
		desk_owner_fixture_assertions(t)
	}
}

// The gate provides two parked runs and one unsafe entry under a private HOME.
@(private="file")
desk_owner_fixture_assertions :: proc(t: ^testing.T) {
	home := os.get_env("NOKO_TUI_OWNER_FIXTURE", context.temp_allocator)
	if !testing.expect(t, home != "" && home == os.get_env("HOME", context.temp_allocator),
	                   "desk owner fixture must match private HOME") {return}
	report, report_err := new(host.Report)
	if !testing.expect(t, report_err == nil) {return}
	defer free(report)
	cli := Desk_Cli{home = home, report = report}
	defer delete(cli.ended)

	first, _ := tc.subject_make("1", max(u64))
	for pending in ([3]bool{false, true, false}) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		a := virtual.arena_allocator(&arena)
		rows, err := make([dynamic]tui.Desk_Row, a)
		if !testing.expect(t, err == nil) {return}
		answers: tui.Desk_Answers
		if pending {answers[0] = first}
		note, ok := desk_questions(&cli, &rows, answers, a)
		testing.expect(t, ok && note == "" && len(cli.ended) == 0)
		if !testing.expect_value(t, len(rows), 1 if pending else 2) {return}
		testing.expect(t, rows[0].id == "2" && rows[0].eligible)
		if pending {
			// Run 1 was enumerated last and must leave no verified view.
			testing.expect_value(t, report.kind, host.Report_Kind.None)
		} else {
			testing.expect(t, rows[1].id == "1" && rows[1].eligible && rows[1].stamp != first.stamp)
			testing.expect_value(t, report.kind, host.Report_Kind.View_Report)
		}
	}

	report.code_len = 17
	row, present := desk_run(&cli, 1, true)
	testing.expect(t, present && row.state == .Unreadable && report.kind == .None && report.code_len == 17)
	report.kind = .View_Report
	row, present = desk_run(&cli, 3, true)
	testing.expect(t, present && row.state == .Unreadable && report.kind == .None)
	report.kind = .View_Report
	_, present = desk_run(&cli, 4, true)
	testing.expect(t, !present && report.kind == .None)
	fmt.eprintln("desk owner fixture assertions completed")
}
