// Package sandbox confines one command with macOS Seatbelt under a profile
// that denies by default. It imports only core:, never reads HOME or argv and
// never falls back to an unconfined start: callers pass the app root, the
// owner's home and every grant. docs/migration/noko-sandbox.md.
//
// Limits of the confinement:
// - File names, sizes and dates of the whole disk stay visible
//   (file-read-metadata), except below reserved places.
// - A command that calls setsid leaves the process group: it is not stopped,
//   but it stays confined.
// - A hard link made before the run gives a second name to a file.
// - Grants are checked again just before the start. A change between that
//   check and the kernel's use of the path stays possible for a process of the
//   same user.
// - Seatbelt on macOS is a deprecated but present interface.
package sandbox

import "base:intrinsics"
import "core:unicode/utf8"

// Test-only. Empty in every shipped build.
MUTANT :: #config(SANDBOX_MUTANT, "")

// Longest accepted path text, and a buffer that holds any cleaned form.
MAX_PATH :: 1023
PATH_BUF :: 1040

Env_Entry :: struct {
	name, value: string,
}

Host :: struct {
	app_root:   string, // HOME/.noko/nokoapp, existing and private
	owner_home: string,
}

// Borrowed by prepare and by every Refusal made from it.
Request :: struct {
	program:     string, // absolute; links are resolved
	args:        []string, // without the program
	working_dir: string, // readable, not writable
	reads:       []string,
	writes:      []string,
	credentials: []string,
	env:         []Env_Entry, // asked for by a user: names are checked
	host_env:    []Env_Entry, // set by Noko itself: may use NOKO_ names
	network:     bool,
	timeout_ms:  u64, // 0 is refused
}

Reason :: enum u8 {
	None,
	Out_Of_Memory,
	Bad_Path,
	Unavailable,
	Wrong_Type,
	Reserved,
	Reserved_Unresolved,
	Credential_Writable,
	Program_Unavailable,
	Program_Outside,
	Program_Writable,
	Bad_Environment,
	Bad_Argument,
	Bad_Timeout,
	Backend_Missing,
	Backend_Untrusted,
	App_Root_Unsafe,
	State_Failed,
	Changed,
}

// path borrows the Request, or for Changed the Plan, or is "". It is set only
// for a path that passed clean_path, so it holds no control characters.
Refusal :: struct {
	reason: Reason,
	path:   string,
}

reason_text :: proc "contextless" (r: Reason) -> string {
	switch r {
	case .None: return ""
	case .Out_Of_Memory: return "out of memory"
	case .Bad_Path: return "invalid sandbox path"
	case .Unavailable: return "required sandbox path is unavailable"
	case .Wrong_Type: return "sandbox path has an invalid file type"
	case .Reserved: return "sandbox path overlaps a reserved owner path"
	case .Reserved_Unresolved: return "cannot resolve reserved host path"
	case .Credential_Writable: return "credential path is writable"
	case .Program_Unavailable: return "child executable is unavailable"
	case .Program_Outside: return "child executable is outside the approved sandbox roots"
	case .Program_Writable: return "child executable is inside a writable sandbox path"
	case .Bad_Environment: return "invalid sandbox environment"
	case .Bad_Argument: return "invalid confined command"
	case .Bad_Timeout: return "invalid time limit"
	case .Backend_Missing: return "Seatbelt executable is unavailable"
	case .Backend_Untrusted: return "Seatbelt executable is not a trusted system binary"
	case .App_Root_Unsafe: return "sandbox state directory is not owner-controlled"
	case .State_Failed: return "cannot create private sandbox directory"
	case .Changed: return "sandbox path changed"
	}
	return ""
}

Cancel :: struct {
	flag: u32, // atomic
}

// Safe in a signal handler.
cancel :: proc "contextless" (c: ^Cancel) {
	intrinsics.atomic_store(&c.flag, 1)
}

@(private)
cancelled :: proc "contextless" (c: ^Cancel) -> bool {
	return c != nil && intrinsics.atomic_load(&c.flag) != 0
}

Streams :: struct {
	input, output, errors: i32, // input < 0 means /dev/null
}

Outcome :: enum u8 {
	Not_Run,
	Exited,
	Timed_Out,
	Cancelled,
	Launch_Failed,
	Not_Stopped,
}

Result :: struct {
	outcome:     Outcome,
	refusal:     Refusal, // Changed, found just before the start
	code:        int, // Exited: 0..255, or 128 + signal
	signal:      int, // 0 unless a signal ended it
	output_lost: bool,
}

// The text rule for every path: valid UTF-8 of at most MAX_PATH bytes, absolute,
// no control byte and no ".." component. Empty and "." components are dropped,
// "/" is refused and /var, /tmp and /etc are written as their /private targets.
// clean is written into buf and borrowed from it.
clean_path :: proc(path: string, buf: []u8) -> (clean: string, ok: bool) {
	if len(path) == 0 || len(path) > MAX_PATH || path[0] != '/' || !utf8.valid_string(path) {return "", false}
	for i in 0 ..< len(path) {
		if path[i] < 32 || path[i] == 127 {return "", false}
	}
	n := 0
	start := 1
	for i := 1; i <= len(path); i += 1 {
		if i < len(path) && path[i] != '/' {continue}
		part := path[start:i]
		start = i + 1
		if part == "" || part == "." {continue}
		if part == ".." {return "", false}
		prefix := ""
		if n == 0 && (part == "var" || part == "tmp" || part == "etc") {prefix = "/private"}
		if n + len(prefix) + 1 + len(part) > len(buf) {return "", false}
		n += copy(buf[n:], prefix)
		buf[n] = '/'
		n += 1
		n += copy(buf[n:], part)
	}
	if n == 0 {return "", false}
	return string(buf[:n]), true
}

// path is root or lies below it, compared by component. Both must be clean.
inside :: proc "contextless" (path, root: string) -> bool {
	if len(path) < len(root) || path[:len(root)] != root {return false}
	return len(path) == len(root) || path[len(root)] == '/'
}

@(private)
name_shape :: proc "contextless" (name: string) -> bool {
	if name == "" {return false}
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'A' ..= 'Z', 'a' ..= 'z', '_':
		case '0' ..= '9':
			if i == 0 {return false}
		case:
			return false
		}
	}
	return true
}

@(private)
starts :: proc "contextless" (name, prefix: string) -> bool {
	return len(name) >= len(prefix) && name[:len(prefix)] == prefix
}

// A variable that a user may copy into the command.
user_env_name :: proc "contextless" (name: string) -> bool {
	when MUTANT == "env_unfiltered" {
		return true
	}
	if !name_shape(name) {return false}
	switch name {
	case "HOME", "TMPDIR", "TMP", "TEMP", "NOKO_SOCKET_PATH", "NOKO_API_URL", "NOKO_BIN_PATH",
	     "NOKO_STATE_DIR", "NOKO_WORKFLOW_WORKING_DIR", "NOKO_ARTIFACT_DIR", "RIELA_ADDON_STATE_DIR",
	     "VEMNA_ADDON_STATE_DIR":
		return false
	}
	return !starts(name, "LD_") && !starts(name, "DYLD_") && !starts(name, "NOKO_PLUGIN_") &&
		!starts(name, "NOKO_SANDBOX_") && !starts(name, "NOKO_CONTAINER_") &&
		!starts(name, "NOKO_DEFAULT_CONTAINER_") && !starts(name, "RIELA_SANDBOX_") &&
		!starts(name, "RIELA_CONTAINER_")
}

// A variable that Noko itself sets. The private folders stay its own.
host_env_name :: proc "contextless" (name: string) -> bool {
	if !name_shape(name) {return false}
	switch name {
	case "HOME", "TMPDIR", "TMP", "TEMP":
		return false
	}
	return !starts(name, "LD_") && !starts(name, "DYLD_")
}
