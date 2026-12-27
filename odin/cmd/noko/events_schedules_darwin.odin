#+build darwin
package main

// `noko events schedules list|inspect ID|cancel ID` over the configured cron
// sources of one explicitly selected events.json. The root comes only from
// NOKO_EVENTS_OFFLINE_ROOT. No service starts, no plugin loads, no hook runs
// and no event occurrence, receipt or job is read or written.
//
// Exit 0 for success, 2 for usage and 1 for failure. Failures write one line
// to stderr and nothing to stdout.

import "core:strings"
import "core:sys/posix"
import "core:time"
import "../../eventschedulefile"
import "../../eventschedules"
import "../../occurrence"
import pdfcli "../../pdfcli"

@(private = "file")
ROOT_VARIABLE :: cstring("NOKO_EVENTS_OFFLINE_ROOT")

@(private = "file")
SCH_HELP :: "Usage: noko events schedules {list|inspect ID|cancel ID} [--output json|jsonl|text|table]\n" +
	"  Also accepted without effect: --scope --event-file --file --mock-scenario --status --limit --runtime-environment-channel\n" +
	"  --dry-run and --read-only have no effect on list or inspect and are unsupported for cancel.\n" +
	"  Set NOKO_EVENTS_OFFLINE_ROOT to the absolute private directory holding events.json.\n"

@(private = "file")
Sch_Option :: enum u8 {
	Scope,
	Output,
	Event_File,
	File,
	Mock_Scenario,
	Status,
	Limit,
	Runtime_Environment_Channel,
}

@(private = "file")
SCH_OPTIONS := [Sch_Option]string {
	.Scope                       = "scope",
	.Output                      = "output",
	.Event_File                  = "event-file",
	.File                        = "file",
	.Mock_Scenario               = "mock-scenario",
	.Status                      = "status",
	.Limit                       = "limit",
	.Runtime_Environment_Channel = "runtime-environment-channel",
}

@(private = "file")
Sch_Op :: enum u8 {
	List,
	Inspect,
	Cancel,
}

@(private = "file")
Sch_Command :: struct {
	op:         Sch_Op,
	id:         string,
	output:     string,
	help:       bool,
	positional: [2]string,
	count:      int,
}

@(private = "file")
sch_error :: proc(code: int, message: string, subject := "") -> int {
	_ = pdfcli.write_all(.Err, message)
	_ = pdfcli.write_all(.Err, subject)
	_ = pdfcli.write_all(.Err, "\n")
	return code
}

@(private = "file")
sch_value_ok :: proc(option: Sch_Option, value: string) -> (message: string, ok: bool) {
	#partial switch option {
	case .Limit:
		digits := strings.trim_prefix(value, "+")
		if len(digits) == 0 {
			return "--limit must be between 1 and 1000", false
		}
		n := 0
		for c in transmute([]u8)digits {
			if c < '0' || c > '9' || n > 1000 {
				return "--limit must be between 1 and 1000", false
			}
			n = n * 10 + int(c - '0')
		}
		return "--limit must be between 1 and 1000", n >= 1 && n <= 1000
	case .Output:
		return "invalid output format", value == "json" || value == "jsonl" || value == "text" || value == "table"
	case .Scope:
		return "invalid scope", value == "project" || value == "user" || value == "all" || value == "auto"
	case .Status:
		return "invalid event status", value == "dispatched" || value == "skipped" || value == "failed"
	}
	return "", true
}

// The shared scanner contract. All syntax is settled before any file access.
@(private = "file")
sch_parse :: proc(args: []string, cmd: ^Sch_Command) -> int {
	seen: bit_set[Sch_Option]
	preview := false
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if len(arg) < 2 || arg[0] != '-' {
			if cmd.count < len(cmd.positional) {
				cmd.positional[cmd.count] = arg
			}
			cmd.count += 1
			continue
		}
		if arg == "--" || arg[1] != '-' {
			return sch_error(2, "invalid option")
		}
		name := arg[2:]
		value := ""
		if eq := strings.index_byte(name, '='); eq >= 0 {
			value = name[eq + 1:]
			name = name[:eq]
			if value == "" {
				return sch_error(2, "invalid option")
			}
		} else {
			switch name {
			case "help":
				cmd.help = true
				continue
			case "read-only", "dry-run":
				preview = true
				continue
			}
			if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "--") {
				return sch_error(2, "missing value for --", name)
			}
			i += 1
			value = args[i]
		}
		option: Sch_Option
		known := false
		for each in Sch_Option {
			if SCH_OPTIONS[each] == name {
				option, known = each, true
			}
		}
		if !known {
			return sch_error(2, "unknown option --", name)
		}
		if message, ok := sch_value_ok(option, value); !ok {
			return sch_error(2, message)
		}
		if option in seen {
			return sch_error(2, "duplicate option --", name)
		}
		seen += {option}
		if option == .Output {
			cmd.output = value
		}
	}
	if cmd.help {
		return 0
	}
	// An absent operation leaves the empty string, which is unknown.
	switch cmd.positional[0] {
	case "list":
		cmd.op = .List
	case "inspect":
		cmd.op = .Inspect
	case "cancel":
		cmd.op = .Cancel
	case:
		return sch_error(2, "unknown events operation")
	}
	if cmd.count != (1 if cmd.op == .List else 2) {
		return sch_error(2, "invalid event command arguments")
	}
	if cmd.op == .Cancel && preview {
		return sch_error(2, "events schedules cancel does not support --dry-run or --read-only")
	}
	cmd.id = cmd.positional[1]
	return 0
}

@(private = "file")
sch_string :: proc(out: ^strings.Builder, text: string) {
	hex := "0123456789abcdef"
	strings.write_byte(out, '"')
	for c in transmute([]u8)text {
		switch c {
		case '"':
			strings.write_string(out, `\"`)
		case '\\':
			strings.write_string(out, `\\`)
		case '\b':
			strings.write_string(out, `\b`)
		case '\f':
			strings.write_string(out, `\f`)
		case '\n':
			strings.write_string(out, `\n`)
		case '\r':
			strings.write_string(out, `\r`)
		case '\t':
			strings.write_string(out, `\t`)
		case:
			if c < 0x20 {
				strings.write_string(out, `\u00`)
				strings.write_byte(out, hex[c >> 4])
				strings.write_byte(out, hex[c & 15])
			} else {
				strings.write_byte(out, c)
			}
		}
	}
	strings.write_byte(out, '"')
}

// Keys in sorted order, matching the recursively sorted Rust output.
@(private = "file")
sch_row :: proc(out: ^strings.Builder, row: eventschedules.Row) {
	strings.write_string(out, `{"id":`)
	sch_string(out, row.id)
	strings.write_string(out, `,"kind":"cron","next_fire_time":`)
	if row.has_next {
		buf: [32]u8
		sch_string(out, occurrence.format_second(row.next, buf[:]))
	} else {
		strings.write_string(out, "null")
	}
	strings.write_string(out, `,"overlap_policy":`)
	sch_string(out, eventschedules.OVERLAP_NAMES[row.overlap])
	strings.write_string(out, `,"paused":`)
	strings.write_string(out, "true" if row.paused else "false")
	strings.write_string(out, `,"schedule":`)
	sch_string(out, row.schedule)
	strings.write_byte(out, '}')
}

@(private = "file")
sch_render :: proc(out: ^strings.Builder, cmd: ^Sch_Command, rows: []eventschedules.Row) {
	if cmd.op != .List {
		for row in rows {
			sch_row(out, row)
			strings.write_byte(out, '\n')
		}
		return
	}
	if cmd.output == "jsonl" {
		for row in rows {
			sch_row(out, row)
			strings.write_byte(out, '\n')
		}
		return
	}
	wrapped := cmd.output == "json"
	strings.write_string(out, `{"schedules":[` if wrapped else "[")
	for row, i in rows {
		if i > 0 {
			strings.write_byte(out, ',')
		}
		sch_row(out, row)
	}
	strings.write_string(out, "]}\n" if wrapped else "]\n")
}

schedules_main :: proc(args: []string) -> int {
	cmd: Sch_Command
	if code := sch_parse(args, &cmd); code != 0 {
		return code
	}
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	if cmd.help {
		return 0 if pdfcli.write_all(.Out, SCH_HELP) else 1
	}
	root := posix.getenv(ROOT_VARIABLE)
	if root == nil || len(string(root)) == 0 {
		return sch_error(1, "cannot read event configuration: NOKO_EVENTS_OFFLINE_ROOT is not set")
	}
	now := occurrence.floor_div(time.to_unix_nanoseconds(time.now()), 1_000_000_000)
	result: eventschedulefile.Result
	status: eventschedulefile.Status
	if cmd.op == .Cancel {
		result, status = eventschedulefile.cancel(string(root), cmd.id, now)
	} else {
		result, status = eventschedulefile.read(string(root), cmd.id, cmd.op == .Inspect, now)
	}
	defer eventschedulefile.result_destroy(&result)
	if status != .Ok {
		return sch_error(1, result.message)
	}
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	sch_render(&out, &cmd, result.rows)
	if !pdfcli.write_all(.Out, strings.to_string(out)) {
		return sch_error(1, "schedule cancel committed but writing the result failed" if cmd.op == .Cancel else "writing the result failed")
	}
	return 0
}
