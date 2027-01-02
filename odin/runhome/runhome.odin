package runhome

// Numbers and folders of the default run store: HOME/.noko/nokoapp/runs/<N>,
// one complete runstore root per run (docs/migration/noko-run-defaults.md).
// This file is pure. It never reads the environment or the filesystem.

import sd "../sessiondirectory"

// Test-only. Empty in every shipped build.
MUTANT :: #config(RUNHOME_MUTANT, "")

// The longest decimal u64.
MAX_NAME :: 20

// The value of a canonical run folder name: digits only, no sign, no leading
// zero, 1 to max(u64).
number_of :: proc "contextless" (name: string) -> (n: u64, ok: bool) {
	if len(name) == 0 || len(name) > MAX_NAME || name[0] == '0' {return 0, false}
	for i in 0 ..< len(name) {
		c := name[i]
		if c < '0' || c > '9' {return 0, false}
		digit := u64(c - '0')
		if n > (max(u64) - digit) / 10 {return 0, false}
		n = n * 10 + digit
	}
	return n, true
}

// The canonical name of n, written into buf and borrowed from it.
number_text :: proc "contextless" (n: u64, buf: ^[MAX_NAME]u8) -> string {
	value := n
	at := MAX_NAME
	for {
		at -= 1
		buf[at] = u8('0' + value % 10)
		value /= 10
		if value == 0 {break}
	}
	return string(buf[at:])
}

// count is read only by a test mutant.
Fold :: struct {
	highest: u64,
	count:   u64,
}

// Takes one directory entry name. Names that are not run numbers are ignored.
fold :: proc "contextless" (f: ^Fold, name: string) {
	n, ok := number_of(name)
	if !ok {return}
	f.highest = max(f.highest, n)
	f.count += 1
}

// One more than the greatest number. False when the numbers are exhausted.
next :: proc "contextless" (f: Fold) -> (n: u64, ok: bool) {
	when MUTANT == "reuse_gap" {
		return f.count + 1, true
	}
	if f.highest == max(u64) {return 0, false}
	return f.highest + 1, true
}

State :: enum u8 {
	Not_Recorded,
	Running,
	Waiting,
	Nonterminal,
	Completed,
	Cancelled,
	Failed,
	Unreadable,
}

// What a lister saw about one run folder. The zero value is Unreadable, so a
// forgotten field never claims that a run was not recorded.
Evidence :: struct {
	private, journal, busy, readable, terminal, pending: bool,
	ending: sd.Status, // used only when terminal
}

// The first matching row wins.
classify :: proc "contextless" (e: Evidence) -> State {
	private := e.private
	when MUTANT == "trust_entry" {
		private = true
	}
	if !private {return .Unreadable}
	if !e.journal {return .Not_Recorded}
	if e.busy {return .Running}
	if !e.readable {return .Unreadable}
	if e.terminal {
		switch e.ending {
		case .Completed: return .Completed
		case .Cancelled: return .Cancelled
		case .Failed: return .Failed
		case .Nonterminal: return .Unreadable
		}
		return .Unreadable
	}
	if e.pending {return .Waiting}
	return .Nonterminal
}

state_name :: proc "contextless" (s: State) -> string {
	switch s {
	case .Not_Recorded: return "not_recorded"
	case .Running: return "running"
	case .Waiting: return "waiting"
	case .Nonterminal: return "nonterminal"
	case .Completed: return "completed"
	case .Cancelled: return "cancelled"
	case .Failed: return "failed"
	case .Unreadable: return "unreadable"
	}
	return "unreadable"
}

state_title :: proc "contextless" (s: State) -> string {
	switch s {
	case .Not_Recorded: return "Not recorded"
	case .Running: return "Running"
	case .Waiting: return "Waiting"
	case .Nonterminal: return "Nonterminal"
	case .Completed: return "Completed"
	case .Cancelled: return "Cancelled"
	case .Failed: return "Failed"
	case .Unreadable: return "Unreadable"
	}
	return "Unreadable"
}
