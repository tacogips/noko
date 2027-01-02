#+build darwin
package main

// `noko events list` and `noko events replies`: read-only views of committed
// historical data below an explicit --local-root. This host parses, validates
// the root and renders. It never creates a file, opens a socket or reads the
// environment.
//
// Exit 0 for success, 2 for usage before any storage access and 1 for a
// storage, validation or resource failure. Failures leave stdout empty.

import history "../../eventhistory"
import policy "../../eventhistory/policy"
import "../../flowrun"
import lc "../../localconfig"
import pdfcli "../../pdfcli"

@(private = "file")
HISTORY_HELP :: "Usage: noko events {list|replies} [options]\n  --local-root --scope --output --event-file --file --mock-scenario --dry-run --status --limit --read-only --runtime-environment-channel\n  --local-root BASE reads BASE/events/receipts.jsonl or BASE/sessions/runtime-message-log.sqlite.\n"

@(private = "file")
EXACT_RECEIPT_HELP :: "  noko events list --local-root BASE --receipt-id ID [--read-only] [--output json]\n"

@(private = "file")
History_Option :: enum u8 {
	Scope,
	Output,
	Event_File,
	File,
	Mock_Scenario,
	Status,
	Limit,
	Channel,
	Local_Root,
	Receipt_Id,
}

@(private = "file")
HISTORY_OPTION_NAMES := [History_Option]string {
	.Scope         = "scope",
	.Output        = "output",
	.Event_File    = "event-file",
	.File          = "file",
	.Mock_Scenario = "mock-scenario",
	.Status        = "status",
	.Limit         = "limit",
	.Channel       = "runtime-environment-channel",
	.Local_Root    = "local-root",
	.Receipt_Id    = "receipt-id",
}

@(private = "file")
History_Command :: struct {
	value:  [History_Option]string,
	seen:   bit_set[History_Option],
	help:   bool,
	limit:  int,
	status: policy.Status,
}

@(private = "file")
history_fail :: proc(code: int, message: string, detail := "") -> int {
	// Option names echoed from argv are cut to a fixed bound.
	_ = pdfcli.write_all(.Err, message)
	_ = pdfcli.write_all(.Err, detail[:min(len(detail), 128)])
	_ = pdfcli.write_all(.Err, "\n")
	return code
}

@(private = "file")
history_parse :: proc(verb: string, args: []string, cmd: ^History_Command) -> (code: int, ok: bool) {
	positionals, read_only := 0, 0
	dry_run := false
	cmd.limit = policy.DEFAULT_LIMIT
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if len(arg) < 2 || arg[0] != '-' {
			positionals += 1
			continue
		}
		if len(arg) < 3 || arg[1] != '-' {
			return history_fail(2, "invalid option"), false
		}
		name := arg[2:]
		value := ""
		attached := false
		for k in 0 ..< len(name) {
			if name[k] == '=' {
				name, value, attached = name[:k], name[k + 1:], true
				break
			}
		}
		if attached {
			if len(value) == 0 && !(verb == "list" && name == "receipt-id") {
				return history_fail(2, "invalid option"), false
			}
		} else {
			switch name {
			case "help":
				cmd.help = true
				continue
			case "read-only":
				read_only += 1
				continue
			case "dry-run":
				dry_run = true
				continue
			}
			if i + 1 >= len(args) {
				return history_fail(2, "option requires a value"), false
			}
			i += 1
			value = args[i]
			if len(value) > 0 && value[0] == '-' && (len(value) >= 2 || (verb == "list" && name == "receipt-id")) {
				return history_fail(2, "option value looks like an option"), false
			}
		}
		option: History_Option
		known := false
		for candidate in History_Option {
			if HISTORY_OPTION_NAMES[candidate] == name && (candidate != .Receipt_Id || verb == "list") {
				option, known = candidate, true
				break
			}
		}
		if !known {
			return history_fail(2, "unknown option --", name), false
		}
		#partial switch option {
		case .Receipt_Id:
			if !history.receipt_id_valid(value) {
				return history_fail(2, history.error_message(.Bad_Id)), false
			}
		case .Limit:
			limit, valid := policy.parse_limit(value)
			if !valid {
				return history_fail(2, "--limit must be between 1 and 1000"), false
			}
			cmd.limit = limit
		case .Output:
			if value != "json" && value != "jsonl" && value != "text" && value != "table" {
				return history_fail(2, "invalid output format"), false
			}
		case .Scope:
			if value != "project" && value != "user" && value != "all" && value != "auto" {
				return history_fail(2, "invalid scope"), false
			}
		case .Status:
			status, valid := policy.status_of(value)
			if !valid {
				return history_fail(2, "invalid event status"), false
			}
			cmd.status = status
		}
		if option in cmd.seen {
			return history_fail(2, "duplicate option --", name), false
		}
		cmd.seen += {option}
		cmd.value[option] = value
	}
	if cmd.help {
		return 0, true
	}
	exact_options: bit_set[History_Option] = {.Receipt_Id, .Local_Root, .Output}
	if positionals != 0 || (.Receipt_Id in cmd.seen &&
		(cmd.seen - exact_options != {} || dry_run || read_only > 1)) {
		return history_fail(2, "invalid event command arguments"), false
	}
	if .Local_Root not_in cmd.seen {
		return history_fail(2, "--local-root is required"), false
	}
	if !lc.valid_root(cmd.value[.Local_Root]) {
		return history_fail(2, "invalid --local-root"), false
	}
	return 0, true
}

@(private = "file")
history_append :: proc(out: ^[dynamic]u8, text: string) -> bool {
	before := len(out^)
	if _, e := append(out, text); e != nil {
		return false
	}
	return len(out^) == before + len(text)
}

@(private = "file")
history_render :: proc(out: ^[dynamic]u8, rows: []string, format, envelope: string) -> bool {
	if format == "jsonl" {
		for row in rows {
			if !history_append(out, row) || !history_append(out, "\n") {
				return false
			}
		}
		return true
	}
	wrapped := format == "json"
	if wrapped && (!history_append(out, `{"`) || !history_append(out, envelope) || !history_append(out, `":`)) {
		return false
	}
	if !history_append(out, "[") {
		return false
	}
	for row, i in rows {
		if (i > 0 && !history_append(out, ",")) || !history_append(out, row) {
			return false
		}
	}
	return history_append(out, wrapped ? "]}\n" : "]\n")
}

// `verb` is exactly "list" or "replies" and `args` is argv after it.
events_history_main :: proc(verb: string, args: []string) -> int {
	flowrun.native_ignore_sigpipe()
	cmd: History_Command
	if code, ok := history_parse(verb, args, &cmd); !ok {
		return code
	}
	if cmd.help {
		help := verb == "list" ? HISTORY_HELP + EXACT_RECEIPT_HELP : HISTORY_HELP
		return pdfcli.write_all(.Out, help) ? 0 : history_fail(1, "writing the result failed")
	}
	root := cmd.value[.Local_Root]
	snapshot: history.Snapshot
	err: history.Error
	envelope: string
	if verb == "list" {
		envelope = "events"
		if .Receipt_Id in cmd.seen {
			snapshot, err = history.lookup(root, cmd.value[.Receipt_Id])
		} else {
			snapshot, err = history.list(root, cmd.status, cmd.limit)
		}
	} else {
		envelope = "replies"
		snapshot, err = history.replies(root, cmd.limit)
	}
	defer history.destroy(&snapshot)
	if err != .None {
		return history_fail(1, history.error_message(err))
	}
	out: [dynamic]u8
	defer delete(out)
	if !history_render(&out, snapshot.rows, cmd.value[.Output], envelope) {
		return history_fail(1, history.error_message(.Resource))
	}
	if len(out) > 0 && !pdfcli.write_all(.Out, string(out[:])) {
		return history_fail(1, "writing the result failed")
	}
	return 0
}
