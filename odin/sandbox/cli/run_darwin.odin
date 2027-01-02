package sandbox_cli

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import sandbox ".."
import approot "../../approot"
import helpout "../../helpout"

// Set by the handler of SIGINT, SIGTERM and, unless it was ignored, SIGHUP.
// Lives for the process.
@(private = "file")
stop: sandbox.Cancel

@(private = "file")
on_signal :: proc "c" (_: posix.Signal) {
	sandbox.cancel(&stop)
}

@(private = "file")
EXIT_GUARD :: 125

@(private = "file")
fail :: proc(message: string) -> int {
	fmt.eprintfln("sandbox error: %s", message)
	return EXIT_GUARD
}

@(private = "file")
blocked :: proc(refusal: sandbox.Refusal) -> int {
	text := sandbox.reason_text(refusal.reason)
	if refusal.path == "" {
		fmt.eprintfln("sandbox error: sandbox policy blocked: %s", text)
	} else {
		fmt.eprintfln("sandbox error: sandbox policy blocked: %s: %s", text, refusal.path)
	}
	return EXIT_GUARD
}

// The value of a variable, borrowed from the environment of the process.
@(private = "file")
variable :: proc(name: string) -> (string, bool) {
	text, err := strings.clone_to_cstring(name, context.temp_allocator)
	if err != nil {return "", false}
	value := posix.getenv(text)
	if value == nil {return "", false}
	return string(value), true
}

// The first absolute PATH entry holding an executable regular file of that
// name, in temporary memory.
@(private = "file")
search_path :: proc(name: string) -> (string, bool) {
	if name == "" {return "", false}
	rest, _ := variable("PATH")
	for rest != "" {
		entry := rest
		if cut := strings.index_byte(rest, ':'); cut >= 0 {
			entry, rest = rest[:cut], rest[cut + 1:]
		} else {
			rest = ""
		}
		// A relative entry would run a file from the current directory.
		if len(entry) == 0 || entry[0] != '/' {continue}
		candidate, err := strings.concatenate({entry, "/", name}, context.temp_allocator)
		if err != nil {return "", false}
		text, text_err := strings.clone_to_cstring(candidate, context.temp_allocator)
		if text_err != nil {return "", false}
		st: posix.stat_t
		if posix.stat(text, &st) == .OK && posix.S_ISREG(st.st_mode) && posix.access(text, {.X_OK}) == .OK {
			return candidate, true
		}
	}
	return "", false
}

// A word with a "/" is a path, relative to the working directory.
@(private = "file")
program_of :: proc(word, working: string) -> (string, bool) {
	if len(word) > 0 && word[0] == '/' {return word, true}
	if strings.index_byte(word, '/') < 0 {return search_path(word)}
	joined, err := strings.concatenate({working, "/", word}, context.temp_allocator)
	return joined, err == nil
}

@(private = "file")
handle_signals :: proc() {
	posix.signal(.SIGINT, on_signal)
	posix.signal(.SIGTERM, on_signal)
	// An ignored SIGHUP is nohup: the command must survive the terminal.
	old: posix.sigaction_t
	hup_ignored := posix.sigaction(.SIGHUP, nil, &old) == .OK && rawptr(old.sa_handler) == posix.SIG_IGN
	when sandbox.MUTANT == "hup_taken" {
		hup_ignored = false
	}
	if !hup_ignored {posix.signal(.SIGHUP, on_signal)}
	// An ignored SIGCHLD can discard the status that run waits for. On the tested
	// Darwin host, inherited ignore alone did not lose the status. Set the
	// default explicitly before launching children. The mutant explicitly
	// reinstalls an inherited ignore.
	reap := posix.SIG_DFL
	when sandbox.MUTANT == "chld_ignored" {
		inherited: posix.sigaction_t
		if posix.sigaction(.SIGCHLD, nil, &inherited) == .OK && rawptr(inherited.sa_handler) == posix.SIG_IGN {
			reap = posix.SIG_IGN
		}
	}
	posix.signal(.SIGCHLD, cast(proc "c" (posix.Signal))reap)
	// run writes to our descriptors: a closed reader must be EPIPE.
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
}

@(private = "file")
execute :: proc(o: ^Options) -> int {
	home, _ := variable("HOME")
	if home == "" {
		fmt.eprintln("HOME is not set")
		return 2
	}
	handle_signals()

	requested, requested_err := strings.clone_to_cstring(
		o.working_dir == "" ? "." : o.working_dir, context.temp_allocator)
	if requested_err != nil {return blocked({reason = .Out_Of_Memory})}
	resolved: [4096]u8
	real := posix.realpath(requested, raw_data(resolved[:]))
	if real == nil {
		// Printed only if it passes the text rule.
		buf: [sandbox.PATH_BUF]u8
		_, printable := sandbox.clean_path(o.working_dir, buf[:])
		return blocked({.Unavailable, printable ? o.working_dir : ""})
	}
	working := string(real) // lifetime: resolved
	program, found := program_of(o.command[0], working)
	if !found {return blocked({reason = .Program_Unavailable})}

	folder, status, why := approot.open_explained(home, .App, true)
	if status != .Ready {
		fmt.eprintfln("sandbox error: %s %s", why.part, approot.cause_text(why.cause))
		return EXIT_GUARD
	}
	posix.close(posix.FD(folder))
	app_buf: [approot.MAX_PATH]u8
	app_root, located := approot.locate(home, .App, app_buf[:])
	if !located {return blocked({reason = .App_Root_Unsafe})}

	env, env_err := make([dynamic]sandbox.Env_Entry, context.temp_allocator)
	if env_err != nil {return blocked({reason = .Out_Of_Memory})}
	for name in o.env {
		// An unset variable is skipped.
		value, set := variable(name)
		if !set {continue}
		if _, err := append(&env, sandbox.Env_Entry{name, value}); err != nil {
			return blocked({reason = .Out_Of_Memory})
		}
	}
	request := sandbox.Request {
		program = program,
		args = o.command[1:],
		working_dir = working,
		reads = o.reads[:],
		writes = o.writes[:],
		credentials = o.credentials[:],
		env = env[:],
		network = o.network,
		timeout_ms = o.timeout_ms,
	}
	plan: sandbox.Plan
	refusal := sandbox.prepare(&plan, &request, {app_root = app_root, owner_home = home})
	if refusal.reason != .None {return blocked(refusal)}
	return finish(&plan, o.timeout_ms)
}

// Runs the plan, prints what happened and releases it.
@(private = "file")
finish :: proc(plan: ^sandbox.Plan, timeout_ms: u64) -> int {
	// destroy frees the plan, so the folder is copied out first.
	folder_buf: [sandbox.PATH_BUF + 64]u8
	folder := string(folder_buf[:copy(folder_buf[:], sandbox.state_path(plan))])

	result := sandbox.run(plan, {input = -1, output = 1, errors = 2}, &stop)
	if result.output_lost {fmt.eprintln("sandbox warning: some output was lost")}
	code := EXIT_GUARD
	switch result.outcome {
	case .Not_Run:
		// The refused path borrows the plan: print before destroy.
		if result.refusal.reason != .None {
			code = blocked(result.refusal)
		} else {
			code = fail("could not launch the Seatbelt backend")
		}
	case .Exited:
		code = result.code
	case .Timed_Out:
		fmt.eprintfln("sandbox error: the command passed its %d ms limit", timeout_ms)
	case .Cancelled:
		fmt.eprintln("sandbox error: cancelled")
		code = 1
	case .Launch_Failed:
		code = fail("could not launch the Seatbelt backend")
	case .Not_Stopped:
		fmt.eprintfln("sandbox error: the command could not be stopped completely; %s was kept", folder)
	}
	removed := sandbox.destroy(plan)
	if !removed && result.outcome != .Not_Stopped {
		fmt.eprintfln("sandbox warning: %s could not be removed", folder)
	}
	return code
}

// args are the words after `sandbox run`.
process_main :: proc(args: []string) -> int {
	o: Options
	defer destroy(&o)
	problem := parse(args, &o)
	if problem.text != "" {
		fmt.eprintfln("%s%s", problem.text, problem.detail)
		fmt.eprintln(USAGE_LINE)
		return 2
	}
	if o.help {
		return helpout.write_help(USAGE + "\n")
	}
	if message := refusal_before_start(&o); message != "" {return fail(message)}
	return execute(&o)
}
