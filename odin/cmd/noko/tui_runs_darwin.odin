#+build darwin
package main

// `noko tui` without operands: the run list over the default run store. This
// file binds HOME and the one run reader of `noko session list` to
// tui.Runs_Source (docs/migration/noko-tui-list.md).

import runhome "../../runhome"
import host "../../runhost"
import tui "../../tui"
import "core:mem"

@(private = "file")
TUI_PREFIX :: "noko: tui: "

@(private = "file")
Tui_Source :: struct {
	// lifetime: borrowed from the process environment, which is not changed.
	home: string,
}

@(private = "file")
tui_scan :: proc(user: rawptr, a: mem.Allocator) -> (list: []u64, ok: bool) {
	found, failure := runhome.numbers((^Tui_Source)(user).home, a)
	if failure.reason != .None {
		delete(found, a)
		return nil, false
	}
	return found, true
}

@(private = "file")
tui_read :: proc(user: rawptr, n: u64, info: ^tui.Run_Info, report: ^host.Report) -> bool {
	// session_row leaves the report untouched when a run has no journal.
	report.kind = .None
	row, present := session_row((^Tui_Source)(user).home, n, report)
	info.state = row.state
	info.workflow = row.workflow
	info.workflow_len = row.workflow_len
	info.version = row.version
	return present
}

tui_runs_main :: proc() -> int {
	source := Tui_Source{home = process_home()}
	if source.home == "" {
		default_no_home_say(TUI_PREFIX)
		return 2
	}
	// An unsafe runs folder is explained before the terminal changes.
	list, failure := runhome.numbers(source.home, context.allocator)
	delete(list)
	if failure.reason != .None {return default_runs_failure(TUI_PREFIX, failure)}
	// lifetime: source outlives the whole session below.
	return tui.runs_main({user = &source, scan = tui_scan, read = tui_read})
}
