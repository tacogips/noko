#+build darwin
package containercli

import libc "core:c"
import "core:strings"
import "core:sys/posix"
import reg "../containerregistry"
import store "../containerregistry/store"

EXIT_OK :: 0
EXIT_FAILURE :: 1
EXIT_USAGE :: 2
EXIT_UNRESOLVED :: 125

@(private)
emit :: proc(fd: posix.FD, text: string) -> bool {
	data := transmute([]u8)text
	done := 0
	for done < len(data) {
		left := len(data) - done
		n := posix.write(fd, raw_data(data[done:]), libc.size_t(left))
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}

@(private)
fail :: proc(message: string, status: int) -> int {
	_ = emit(2, message)
	_ = emit(2, "\n")
	return status
}

// $HOME/.noko under an explicit absolute HOME. The result is temporary.
@(private)
app_root :: proc() -> (root: string, ok: bool) {
	home := environment("HOME")
	if !reg.valid_path(home) {return "", false}
	root = strings.concatenate({home, "/.noko"}, context.temp_allocator)
	return root, reg.valid_path(root)
}

@(private)
change_of :: proc(cmd: Command) -> (change: reg.Change, refusal: reg.Status) {
	target := reg.Target{runtime = cmd.runtime, image = cmd.image, runner_path = cmd.runner_path}
	#partial switch cmd.op {
	case .Register:
		if !reg.valid_new_name(cmd.name) {return nil, .Invalid_Name}
		if status := reg.target_status(target, reg.MAX_NEW_IMAGE_BYTES); status != .Ok {return nil, status}
		return reg.Register{cmd.name, target, .Replace in cmd.flags}, .Ok
	case .Remove:
		return reg.Remove{cmd.name, .Force in cmd.flags}, .Ok
	case .Default:
		if .Clear in cmd.flags {return reg.Clear_Default{}, .Ok}
		if cmd.has_name {return reg.Select_Profile{cmd.name}, .Ok}
		if status := reg.target_status(target, reg.MAX_NEW_IMAGE_BYTES); status != .Ok {return nil, status}
		return reg.Select_Target{target}, .Ok
	}
	return nil, .Unavailable
}

@(private)
mutate :: proc(cmd: Command, root: string) -> int {
	change, refusal := change_of(cmd)
	if refusal != .Ok {return fail(reg.status_text(refusal), EXIT_FAILURE)}
	status, err := store.commit(root, change)
	if err != .None {return fail(store.error_text(err), EXIT_FAILURE)}
	if status != .Ok {return fail(reg.status_text(status), EXIT_FAILURE)}
	return EXIT_OK
}

@(private)
resolve_show :: proc(cmd: Command, root: string, snapshot: ^reg.Snapshot, out: ^strings.Builder) -> (message: string, status: int) {
	overrides: reg.Overrides
	config: []u8
	defer delete(config)
	if !cmd.has_name {
		data, missing, err := store.read_root_file(root, "config.toml", CONFIG_BYTES)
		if err != .None {return "could not read the private host configuration", EXIT_USAGE}
		config = data
		if !missing {
			parsed, ok := parse_overrides(string(data))
			if !ok {return "invalid [sandbox.default_container] configuration", EXIT_USAGE}
			overrides = parsed
		}
	}
	selected, decision := reg.resolve(snapshot, cmd.name, cmd.has_name, overrides)
	if decision != .Ok {return reg.resolution_text(decision), EXIT_UNRESOLVED}
	resolved, refusal := check_availability(selected)
	if refusal != "" {return refusal, EXIT_UNRESOLVED}
	render_target(out, resolved, cmd.json)
	return "", EXIT_OK
}

@(private)
inspect :: proc(cmd: Command, root: string) -> int {
	resolving := .Resolve in cmd.flags
	snapshot: reg.Snapshot
	reg.snapshot_init(&snapshot)
	defer reg.snapshot_destroy(&snapshot)
	if err := store.load(root, &snapshot); err != .None {
		return fail(store.error_text(err), EXIT_UNRESOLVED if resolving else EXIT_FAILURE)
	}
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	switch {
	case cmd.op == .List:
		render_list(&out, &snapshot, cmd.json)
	case resolving:
		message, status := resolve_show(cmd, root, &snapshot, &out)
		if status != EXIT_OK {return fail(message, status)}
	case cmd.has_name:
		index, found := reg.find(&snapshot, cmd.name)
		if !found {return fail("container profile unavailable", EXIT_FAILURE)}
		render_profile(&out, &snapshot, index, cmd.json)
	case:
		if !render_default(&out, &snapshot, cmd.json) {return fail("no default container is configured", EXIT_FAILURE)}
	}
	if !emit(1, strings.to_string(out)) {return fail("writing the result failed", EXIT_FAILURE)}
	return EXIT_OK
}

// args are the words after `sandbox container`. The caller ignores SIGPIPE.
process_main :: proc(args: []string) -> int {
	cmd, message := parse(args)
	if message != "" {return fail(message, EXIT_USAGE)}
	reading := cmd.op == .List || cmd.op == .Show
	root, ok := app_root()
	if !ok {
		return fail(store.error_text(.Bad_Root), EXIT_UNRESOLVED if .Resolve in cmd.flags else EXIT_FAILURE)
	}
	return inspect(cmd, root) if reading else mutate(cmd, root)
}
