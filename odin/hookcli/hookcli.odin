// Package hookcli is the host for `noko hook`. It reads one bounded input,
// asks odin/agenthook for the decision and appends a redacted receipt line.
// It never starts a process, opens a socket or follows a payload path.
//
// Contract: docs/migration/noko-agent-hook-events.md.
package hookcli

import agenthook "../agenthook"
import cliargs "../cliargs"
import pdfcli "../pdfcli"

MAX_RESULT_BYTES :: 1024

// `file` borrows argv.
Args :: struct {
	vendor: agenthook.Vendor,
	source: agenthook.Source,
	file:   string,
}

Usage :: enum u8 {
	None,
	Missing_Vendor,
	Unknown_Vendor,
	Invalid_Arguments,
}

// `tail` is argv after "hook". The vendor comes first. At most one file or one
// `--dry-run` follows.
parse_args :: proc(tail: []string) -> (Args, Usage) {
	if len(tail) == 0 {
		return {}, .Missing_Vendor
	}
	first := cliargs.classify(tail[0])
	if first.kind != .Positional {
		return {}, .Missing_Vendor
	}
	vendor, known := agenthook.parse_vendor(first.value)
	if !known {
		return {}, .Unknown_Vendor
	}
	args := Args{vendor = vendor, source = .Stdin}
	for arg in tail[1:] {
		token := cliargs.classify(arg)
		if args.source != .Stdin {
			return {}, .Invalid_Arguments
		}
		if token.kind == .Long && token.name == "dry-run" {
			args.source = .Dry_Run
		} else if token.kind == .Positional {
			args.source = .File
			args.file = token.value
		} else {
			return {}, .Invalid_Arguments
		}
	}
	return args, .None
}

usage_message :: proc(usage: Usage) -> string {
	switch usage {
	case .None:
		return ""
	case .Missing_Vendor:
		return "hook error: expected hook vendor claude, codex, cursor or gemini\n"
	case .Unknown_Vendor:
		return "hook error: unknown hook vendor\n"
	case .Invalid_Arguments:
		return "hook error: invalid hook arguments\n"
	}
	return ""
}

error_message :: proc(error: agenthook.Error) -> string {
	switch error {
	case .None:            return ""
	case .Input:           return "hook error: Input\n"
	case .TooLarge:        return "hook error: TooLarge\n"
	case .InvalidJson:     return "hook error: InvalidJson\n"
	case .InvalidPayload:  return "hook error: InvalidPayload\n"
	case .InvalidControls: return "hook error: InvalidControls\n"
	case .MissingContext:  return "hook error: MissingContext\n"
	case .Sink:            return "hook error: Sink\n"
	}
	return ""
}

// The result line for a successful or skipped outcome. Every string written
// here is a constant, so nothing needs escaping.
render_result :: proc(w: ^pdfcli.Writer, args: Args, outcome: agenthook.Outcome) {
	vendor := agenthook.vendor_name(args.vendor)
	pdfcli.w_str(w, `{"command":"`)
	pdfcli.w_str(w, vendor)
	pdfcli.w_str(w, `","records":[`)
	if outcome.status == .Ok {
		pdfcli.w_str(w, `"vendor=`)
		pdfcli.w_str(w, vendor)
		pdfcli.w_str(w, `","event=`)
		pdfcli.w_str(w, agenthook.event_name(outcome.receipt.event))
		pdfcli.w_str(w, `","agentSessionId=`)
		pdfcli.w_str(w, "dry-run" if outcome.preview else agenthook.REDACTED)
		pdfcli.w_str(w, `"`)
	}
	pdfcli.w_str(w, `],"scope":"hook","status":"`)
	pdfcli.w_str(w, "ok" if outcome.status == .Ok else "skipped")
	pdfcli.w_str(w, `","target":"`)
	switch args.source {
	case .Stdin:
		pdfcli.w_str(w, "stdin")
	case .File:
		pdfcli.w_str(w, agenthook.REDACTED)
	case .Dry_Run:
		pdfcli.w_str(w, "dry-run")
	}
	pdfcli.w_str(w, "\"}\n")
}

@(private)
marker_or_null :: proc(w: ^pdfcli.Writer, present: bool) {
	pdfcli.w_str(w, `"[REDACTED]"` if present else "null")
}

// The durable line, with sorted keys. Every identifier is the redaction marker.
render_line :: proc(w: ^pdfcli.Writer, receipt: agenthook.Receipt) {
	event := agenthook.event_name(receipt.event)
	pdfcli.w_str(w, `{"context":{"agent_backend":`)
	marker_or_null(w, receipt.backend)
	pdfcli.w_str(w, `,"manager_session_id":`)
	marker_or_null(w, receipt.manager_session)
	pdfcli.w_str(w, `,"node_execution_id":"[REDACTED]","node_id":"[REDACTED]"`)
	pdfcli.w_str(w, `,"workflow_execution_id":"[REDACTED]","workflow_id":"[REDACTED]"},"event":"`)
	pdfcli.w_str(w, event)
	pdfcli.w_str(w, `","payload":`)
	if receipt.metadata_only {
		pdfcli.w_str(w, "null")
	} else {
		pdfcli.w_str(w, `{"hook_event_name":"`)
		pdfcli.w_str(w, event)
		pdfcli.w_str(w, `","session_id":"[REDACTED]"}`)
	}
	pdfcli.w_str(w, `,"session_id":"[REDACTED]","vendor":"`)
	pdfcli.w_str(w, agenthook.vendor_name(receipt.vendor))
	pdfcli.w_str(w, "\"}\n")
}
