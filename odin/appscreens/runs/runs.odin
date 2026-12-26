#+build darwin
// The Runs screen of the Noko app: the runs of the default run store, newest
// first, and a confirmed cancel. docs/migration/noko-app-shell.md, section 6.5.
package runs_screen

import appshell "../../appshell"
import runhome "../../runhome"

MAX_RUNS :: 256
MAX_BATCH :: 32
MUTANT :: #config(RUNS_SCREEN_MUTANT, "")

// The registered name of the source, for the screens that read its data.
ID :: "runs"

// Plain values, compared with ==.
Row :: struct {
	number:     u64,
	state:      runhome.State,
	version:    i64,
	steps:      u32,
	workflow:   [128]u8,
	workflow_n: int,
	cause:      [24]u8,
	cause_n:    int,
	question:   [240]u8, // cut on a character boundary
	question_n: int,
}

Data :: struct {
	rows:    []Row, // newest first, at most MAX_RUNS
	total:   int, // all runs in the folder
	active:  int, // Running, Waiting, Nonterminal
	loading: bool, // older rows are still being read
}

live :: proc "contextless" (s: runhome.State) -> bool {
	return s == .Running || s == .Waiting || s == .Nonterminal
}

@(private)
ended :: proc "contextless" (s: runhome.State) -> bool {
	return s == .Completed || s == .Cancelled || s == .Failed
}

VERB_CANCEL :: u8(1)

Cancel_Code :: enum u8 {
	Requested,
	Settled,
	Unavailable,
	Failed,
}

SCREEN :: appshell.Screen {
	title = "Runs",
	source = {
		id         = ID,
		open       = source_open,
		read       = source_read,
		act        = source_act,
		close      = source_close,
		visible_ms = 1000,
		hidden_ms  = 5000,
	},
	create = screen_create,
	destroy = screen_destroy,
	build = screen_build,
	event = screen_event,
	menu = screen_menu,
}
