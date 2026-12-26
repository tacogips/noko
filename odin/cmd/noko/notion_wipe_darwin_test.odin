#+build darwin
#+test
package main

import "core:strings"
import "core:sys/posix"
import "core:testing"
import notion "../../connectors/notion"

// The token storage is wiped when a command returns, also from an early
// refusal, so nothing of it lasts into the report.
@(test)
notion_wipes_its_token_storage_before_it_reports :: proc(t: ^testing.T) {
	terminal_faults(t)
	for args in ([][]string{{"--bogus"}, {"sendFileUpload"}, {"--help"}}) {
		buffer: [32]u8
		copy(buffer[:], "secret_canary_token_0123456789")
		out: notion.Sink
		defer strings.builder_destroy(&out.b)
		code, changed := notion_execute(args, buffer[:], &out)
		testing.expect_value(t, buffer, [32]u8{})
		testing.expect(t, !changed && strings.builder_len(out.b) > 0)
		testing.expect_value(t, code, args[0] == "--help" ? 0 : 2)
	}
}

@(private = "file")
Terminal_Double :: struct {
	signals_refused, get_refused, prompt_refused: bool,
	// What the calls of set answer, in order; past the end .NONE.
	failures:               []posix.Errno,
	sets, reads, prompts:   int,
	newlines:               int,
	echo:                   bool,
}

@(private = "file")
terminal_ops :: proc(d: ^Terminal_Double) -> Notion_Terminal {
	return {
		ctx = d, // lifetime: the case's, for one run
		signals = proc(ctx: rawptr) -> bool {return !(^Terminal_Double)(ctx).signals_refused},
		terminal = proc(ctx: rawptr) -> bool {return true},
		get = proc(ctx: rawptr, attributes: ^posix.termios) -> bool {
			attributes.c_lflag = {.ECHO}
			return !(^Terminal_Double)(ctx).get_refused
		},
		set = proc(ctx: rawptr, attributes: ^posix.termios) -> posix.Errno {
			d := (^Terminal_Double)(ctx)
			d.sets += 1
			if d.sets <= len(d.failures) && d.failures[d.sets - 1] != .NONE {return d.failures[d.sets - 1]}
			d.echo = .ECHO in attributes.c_lflag
			return .NONE
		},
		prompt = proc(ctx: rawptr, text: string) -> bool {
			d := (^Terminal_Double)(ctx)
			if text == "\n" {
				d.newlines += 1
				return true
			}
			d.prompts += 1
			return !d.prompt_refused
		},
		read = proc(ctx: rawptr, buffer: []u8, one_line: bool) -> (int, bool) {
			(^Terminal_Double)(ctx).reads += 1
			// Too short to be a token, so that the run ends before any store.
			return copy(buffer, "ntn_short_canary_x\n"), true
		},
	}
}

// Every setup and restoration of the terminal is refused in turn. The buffer is
// wiped on each path and no case reaches HOME.
@(private = "file")
terminal_faults :: proc(t: ^testing.T) {
	Row :: struct {
		name:                                          string,
		signals_refused, get_refused, prompt_refused: bool,
		failures:                                      []posix.Errno,
		code:                                          int,
		says:                                          string,
		sets, prompts, reads, newlines:                int,
		echo:                                          bool,
	}
	// sixteen interrupted restorations, after a quiet change that worked
	stuck: [17]posix.Errno
	for i in 1 ..< len(stuck) {stuck[i] = .EINTR}
	for row in ([]Row {
		{name = "clean", code = 2, says = "INVALID_TOKEN", sets = 2, prompts = 1, reads = 1, newlines = 1, echo = true},
		{name = "signals", signals_refused = true, code = 1, says = "Signals cannot be handled.", echo = true},
		{name = "get", get_refused = true, code = 1, says = "cannot be used to type", echo = true},
		{name = "quiet refused", failures = {.EIO}, code = 1, says = "cannot be used to type", sets = 2, echo = true},
		{name = "prompt", prompt_refused = true, code = 1, says = "cannot be used to type", sets = 2, prompts = 1, echo = true},
		{name = "interrupted", failures = {.NONE, .EINTR, .EINTR}, code = 2, says = "INVALID_TOKEN", sets = 4, prompts = 1, reads = 1, newlines = 1, echo = true},
		{name = "restore refused", failures = {.NONE, .EIO}, code = 1, says = "could not be restored", sets = 2, prompts = 1, reads = 1},
		{name = "restore stuck", failures = stuck[:], code = 1, says = "could not be restored", sets = 17, prompts = 1, reads = 1},
	}) {
		d := Terminal_Double {
			signals_refused = row.signals_refused,
			get_refused     = row.get_refused,
			prompt_refused  = row.prompt_refused,
			failures        = row.failures,
			echo            = true,
		}
		buffer: [64]u8
		out: notion.Sink
		defer strings.builder_destroy(&out.b)
		code, changed := notion_execute({"auth", "login"}, buffer[:], &out, terminal_ops(&d))
		text := strings.to_string(out.b)
		testing.expectf(t, code == row.code && !changed, "%s: exit %d", row.name, code)
		testing.expectf(t, strings.contains(text, row.says), "%s: %s", row.name, text)
		testing.expectf(t, !strings.contains(text, "canary"), "%s: the token is in the answer", row.name)
		testing.expectf(t, d.sets == row.sets && d.prompts == row.prompts && d.reads == row.reads && d.newlines == row.newlines,
			"%s: set %d, prompt %d, read %d, newline %d", row.name, d.sets, d.prompts, d.reads, d.newlines)
		testing.expectf(t, d.echo == row.echo, "%s: echo %v", row.name, d.echo)
		testing.expect_value(t, buffer, [64]u8{})
	}
}
