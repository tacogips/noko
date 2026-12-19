package aicli

// Help, version and diagnostic lines (design section 7), rendered into a
// caller buffer. Only static text, enum names and numbers are ever formatted:
// no argv byte, prompt, path, model, HOME value or provider text.

import "core:fmt"
import "../adapter"
import "../cliargs"
import agent "../../vendor/miko/agent"

HELP_TEXT :: `noko ai run: one noninteractive, tool-free, local Claude Code turn.

usage:
  noko ai run --authorize-launch --claude PATH --workdir DIR --home DIR
              [--model NAME] [--deadline-ms N] [--usage] (--prompt-stdin | -- PROMPT)
  noko --help | -h | ai --help | ai run --help
  noko --version

options:
  --authorize-launch  required consent to start the local process (flag)
  --claude PATH       absolute path of the Claude Code executable
  --workdir DIR       absolute working directory of the child
  --home DIR          absolute HOME of the child (its Claude login lives here)
  --model NAME        model name, optional
  --deadline-ms N     total budget in milliseconds, 1 to 86399000, default 300000
  --usage             print one usage line to stderr after a verified completion (flag)
  --prompt-stdin      read the prompt from standard input (at most 1048576 bytes)
  -- PROMPT           exactly one prompt argument, taken literally
  --help, -h          show this text; --version prints the version

authority: no tools, no permission prompts, no retries. The child gets only
HOME and PATH=/usr/bin:/bin. The answer is printed only after a verified
completion, followed by one newline.

exit codes:
  0 success, help or version     1 failure or unverified result
  2 usage error or rejected run  3 blocked by policy
  124 deadline expired           130 cancelled by SIGINT, SIGTERM or SIGHUP
`

// Sole `--codex-help` tail (codexturn design.md). Distinct from HELP_TEXT so
// cmd/noko appends no discovery suffix for it.
CODEX_HELP_TEXT :: "usage: noko ai run --codex PATH --authorize-launch --restricted-profile --workdir DIR --home DIR --codex-home DIR --model NAME [--deadline-ms N] [--usage] [--approved-json] (--prompt-stdin | -- PROMPT)\n--restricted-profile asserts a tool-disabled executable and isolated directories.\n"

// "noko <VERSION> (odin)" and LF.
render_version :: proc(buf: []u8) -> string {
	return fmt.bprintf(buf, "noko %s (odin)\n", VERSION)
}

// Static name of the option a diagnostic refers to, "" when there is none.
@(private)
diag_option_name :: proc "contextless" (diag: cliargs.Diagnostic, run: bool) -> string {
	switch diag.option {
	case cliargs.OPT_REMOTE:
		return "remote"
	case cliargs.OPT_ALL_REMOTES:
		return "all-remotes"
	case cliargs.OPT_HELP:
		return "help"
	case cliargs.OPT_NONE:
		return ""
	}
	k := int(diag.option)
	if run {
		if k >= 0 && k < len(RUN_OPTIONS) {
			return RUN_OPTIONS[k].long
		}
	} else if k >= 0 && k < len(TOP_OPTIONS) {
		return TOP_OPTIONS[k].long
	}
	return ""
}

// Usage shape for the argv stops: two lines.
render_usage :: proc(buf: []u8, stop: Stop, diag: cliargs.Diagnostic, offset: i32) -> string {
	if stop != .Syntax {
		return fmt.bprintf(buf, "noko: usage: %s\nnoko: try 'noko ai run --help'\n", stop_message(stop))
	}
	name := diag_option_name(diag, offset == 2)
	number := int(diag.arg_index) + int(offset) + 1
	if len(name) > 0 {
		return fmt.bprintf(
			buf,
			"noko: usage: %s: --%s (argument %d)\nnoko: try 'noko ai run --help'\n",
			cliargs.message(diag.code),
			name,
			number,
		)
	}
	return fmt.bprintf(
		buf,
		"noko: usage: %s (argument %d)\nnoko: try 'noko ai run --help'\n",
		cliargs.message(diag.code),
		number,
	)
}

// One line for every other nonzero stop.
render_error :: proc(buf: []u8, stop: Stop, reason: adapter.Reason) -> string {
	if reason != .None {
		return fmt.bprintf(buf, "noko: error: %s\n", adapter.reason_message(reason))
	}
	return fmt.bprintf(buf, "noko: error: %s\n", stop_message(stop))
}

// Second line after a dispatch: enum names and numbers only.
Detail :: struct {
	kind:            agent.Error_Kind,
	code:            i64,
	unknown_outcome: bool,
	retry_safe:      bool,
}

render_detail :: proc(buf: []u8, reason: adapter.Reason, d: Detail) -> string {
	return fmt.bprintf(
		buf,
		"noko: detail: reason=%v kind=%v code=%d unknown_outcome=%v retry_safe=%v\n",
		reason,
		d.kind,
		d.code,
		d.unknown_outcome,
		d.retry_safe,
	)
}
