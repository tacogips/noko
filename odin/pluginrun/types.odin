// Package pluginrun runs one confined program with bounded output under a guard
// process (docs/migration/noko-plugin-steps.md sections 7.3 and 8). It knows
// nothing of plugins, plans or stores. This file is pure.
package pluginrun

import "../sandbox"

GUARD_VERB  :: "__plugin-guard"
HELLO       :: "noko-plugin-guard-1"
MAX_OUTPUT  :: 1024 * 1024
MAX_INPUT   :: 8 * 1024 * 1024
MAX_PROGRAM :: 32 * 1024 * 1024

Env_Entry :: struct {
	name, value: string,
}

// Borrowed for the call.
Request :: struct {
	home:        string, // owner's HOME, for the app root and the sandbox
	program:     string, // installed file
	digest:      [32]u8, // its expected SHA-256
	args:        []string,
	working_dir: string, // readable
	writes:      []string,
	env:         []Env_Entry, // host variables
	input:       []u8,
	timeout_ms:  u64,
}

End_Kind :: enum u8 {Refused, Exited, Signalled, Timed_Out, Output_Limit, Cancelled, Not_Stopped}

End :: struct {
	kind: End_Kind,
	code: i32, // Exited: the status. Signalled: the signal.
}

// Zero is Lost, so a forgotten assignment is never a success.
Status :: enum u8 {Lost, Not_Started, Refused, Cancelled, Ended}

// What the owner saw.
Seen :: struct {
	launched, sent, started, ended, eof, reaped, stop_asked: bool,
	end: End,
}

// First match wins (section 8).
verdict :: proc "contextless" (s: Seen) -> Status {
	// A guard cannot act on a partial request.
	if !s.launched || !s.sent {
		return .Cancelled if s.stop_asked else .Not_Started
	}
	if !s.reaped {return .Lost}
	if s.ended {
		#partial switch s.end.kind {
		case .Refused:
			return .Refused
		case .Not_Stopped:
			return .Lost
		case .Cancelled:
			return .Cancelled if s.stop_asked else .Lost
		case:
			return .Ended if s.started else .Lost
		}
	}
	// The guard writes its start message before the program starts.
	if s.eof && !s.started {
		return .Cancelled if s.stop_asked else .Not_Started
	}
	return .Lost
}

// What the guard reports for one sandbox result. over is true when the program
// wrote more than MAX_OUTPUT. First match wins: a program that may still live
// is never an ordinary failure.
guard_end :: proc "contextless" (r: sandbox.Result, over: bool) -> End {
	if r.outcome == .Not_Stopped {return {kind = .Not_Stopped}}
	switch r.outcome {
	case .Not_Run, .Launch_Failed:
		return {kind = .Refused}
	case .Timed_Out:
		return {kind = .Timed_Out}
	case .Cancelled:
		return {kind = .Output_Limit if over else .Cancelled}
	case .Exited:
		if over || r.output_lost {return {kind = .Output_Limit}}
		if r.signal != 0 {return {kind = .Signalled, code = i32(r.signal)}}
		return {kind = .Exited, code = i32(r.code)}
	case .Not_Stopped:
		return {kind = .Not_Stopped}
	}
	return {kind = .Not_Stopped}
}
