#+build darwin
// Typed paths, verb execution and rendering.
package pkgcli

import "core:fmt"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import view "../pkgview"
import reg "../pkgregistry"

@(private)
join :: proc(base, rel: string) -> string {
	if rel == "" {return base}
	if strings.has_suffix(base, "/") {return strings.concatenate({base, rel})}
	return strings.concatenate({base, "/", rel})
}

// Lexical standardization of a configured path against a base directory.
@(private)
lexical :: proc(base, path: string) -> string {
	full := path if strings.has_prefix(path, "/") else join(base, path)
	parts := make([dynamic]string)
	rest := full
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash + 1:]
		switch part {
		case "", ".":
		case "..":
			if len(parts) > 0 {pop(&parts)}
		case: append(&parts, part)
		}
	}
	return strings.concatenate({"/", strings.join(parts[:], "/")})
}

@(private)
real_path :: proc(path: string) -> (string, bool) {
	buf: [posix.PATH_MAX]u8
	if posix.realpath(cstr(path), raw_data(buf[:])) == nil {return "", false}
	return strings.clone(string(cstring(raw_data(buf[:])))), true
}

// Resolve on disk only the prefix through the last "..". The suffix is
// appended unchanged and later opened without following links.
@(private)
typed_path :: proc(cwd, typed: string) -> (string, string) {
	if typed == "" {return "", "empty package path"}
	full := typed if strings.has_prefix(typed, "/") else join(cwd, typed)
	parts := strings.split(full, "/")
	last := -1
	for p, i in parts {
		if p == ".." {last = i}
	}
	base := "/"
	if last >= 0 {
		resolved, ok := real_path(strings.join(parts[:last + 1], "/"))
		if !ok {return "", "cannot resolve '..' in path"}
		base = resolved
	}
	for p in parts[last + 1:] {
		if p == "" || p == "." {continue}
		base = join(base, p)
	}
	return base, ""
}

@(private)
failure :: proc(message: string) -> (int, string, string) {
	text := message
	if len(text) > 512 {text = text[:512]}
	return 1, "", fmt.aprintf("package: %s\n", text)
}

// The refusal of a command whose texts could not be held. It allocates nothing.
@(private)
memory_failure :: proc() -> (int, string, string) {
	return 1, "", "package: out of memory\n"
}

@(private)
run_validate :: proc(c: Command, cwd: string) -> (int, string, string) {
	if len(c.operands) != 1 {return failure("expected one package argument")}
	// A reply built from a shortened object, order or text is refused whole.
	// lifetime: latch is this frame; only strings in the backing allocator leave.
	latch := Latch{backing = context.allocator}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	path, problem := typed_path(cwd, c.operands[0])
	if latch.failed {return memory_failure()}
	if problem != "" {return failure(problem)}
	p: Package
	err: string
	if is_archive_file(path) {
		p, err = validate_archive(path)
	} else {
		p, err = validate_package(path)
	}
	if latch.failed {return memory_failure()}
	if err != "" {return failure(err)}
	out: string
	if c.json {
		v := object({"digest", "name", "version"}, {str(p.digest), str(p.manifest.name), str(p.manifest.version)})
		out = strings.concatenate({encode_json(v), "\n"})
	} else {
		out = fmt.aprintf("%s %s %s\n", p.manifest.name, p.manifest.version, p.digest)
	}
	if latch.failed {return memory_failure()}
	return 0, out, ""
}

@(private)
Evidence :: struct {
	rows:  []view.Row,
	stamp: string,
}

// One complete read of every selected scope and its discovery inputs.
@(private)
collect :: proc(c: Command, cwd, home: string, refreshed: ^Refresh = nil) -> (e: Evidence, err: string) {
	scopes := []string{"project", "user"} if c.all else []string{c.scope}
	filtered := len(c.tags) > 0 || len(c.backends) > 0 || c.has_registry
	name := c.operands[0] if len(c.operands) == 1 else ""
	rows := make([dynamic]view.Row)
	stamp := strings.builder_make()
	for scope in scopes {
		if scope == "user" && home == "" {return e, "home directory is unavailable"}
		config_root := cwd if scope == "project" else home
		lock_root := cwd if scope == "project" else join(home, ".noko")
		captured, capture_problem := capture_scope(lock_root, join(config_root, ".noko/packages"))
		if capture_problem != "" {return e, capture_problem}
		strings.write_string(&stamp, captured.evidence)
		members: []string
		if filtered && captured.present {
			records := make([dynamic]view.Record)
			if problem := discover(config_root, home, c.registry, &records, &stamp, refreshed); problem != "" {return e, problem}
			for r in records {
				for list in ([][]string{r.tags, r.backends}) {
					for value in list {
						if view.unsupported_case(value) {return e, "unsupported filter value in registry index"}
					}
				}
			}
			members = view.kept_names(records[:], {name, c.tags, c.backends})
		}
		view.select_rows(&rows, captured.rows, name, filtered, members)
	}
	return Evidence{rows[:], strings.to_string(stamp)}, ""
}

@(private)
query_parameters :: proc(c: Command) -> (limit: u64, problem: string) {
	if c.verb == .Search {
		if len(c.operands) > 1 {return 0, "expected at most one query"}
	} else if len(c.operands) > (1 if c.verb == .Status else 0) {
		return 0, "unexpected package argument"
	}
	if view.refresh_refused(c.refresh) {return 0, "unsupported package option: --refresh"}
	if c.scope != "project" && c.scope != "user" {return 0, "scope must be project or user"}
	limit = max(u64)
	if c.has_limit {
		ok: bool
		limit, ok = parse_limit(c.limit)
		if !ok {return 0, "invalid limit"}
	}
	for list in ([][]string{c.operands if c.verb == .Search else nil, c.tags, c.backends}) {
		for value in list {
			if view.unsupported_case(value) {return 0, "unsupported filter value"}
		}
	}
	return
}

@(private)
run_read :: proc(c: Command, cwd, home: string, refreshed: ^Refresh = nil) -> (int, string, string) {
	limit, validation := query_parameters(c)
	if validation != "" {return failure(validation)}
	// Rows, evidence and the printed text are lost silently when an allocation
	// fails, so neither sample is compared or printed once one did.
	// lifetime: latch is this frame; only strings in the backing allocator leave.
	latch := Latch{backing = context.allocator}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	first, err := collect(c, cwd, home, refreshed)
	if latch.failed {return memory_failure()}
	if err != "" {return failure(err)}
	interrupt_point("read")
	again, problem := collect(c, cwd, home, refreshed)
	if latch.failed {return memory_failure()}
	if problem != "" {return failure(problem)}
	reason: view.Reason = .None if first.stamp == again.stamp else .Evidence_Changed
	previous: []view.Row
	accepted, refused := view.commit(previous, first.rows, reason, false)
	if refused != .None {return failure("package evidence changed while reading")}
	rows := view.truncate_rows(accepted, limit)

	b := strings.builder_make()
	if c.json {
		if c.verb == .List && len(rows) == 0 {
			strings.write_string(&b, `{"command":"list","dryRun":false,"message":"no packages found","packages":[],"scope":"package"}`)
		} else {
			strings.write_string(&b, `{"packages":[`)
			for r, i in rows {
				if i > 0 {strings.write_byte(&b, ',')}
				strings.write_string(&b, r.payload)
			}
			strings.write_string(&b, "]}")
		}
		strings.write_byte(&b, '\n')
	} else {
		if c.verb == .List && len(rows) == 0 {strings.write_string(&b, "no packages found\n")}
		for r in rows {fmt.sbprintf(&b, "%s\t%s\n", r.name, r.version)}
	}
	if latch.failed {return memory_failure()}
	return 0, strings.to_string(b), ""
}

@(private)
execute :: proc(args: []string, cwd, home: string, service := reg.Service{}) -> (int, string, string) {
	for arg in args {
		if arg == "--authorize-registry" || strings.has_prefix(arg, "--authorize-registry=") {
			for candidate in args {
				if candidate == "--help" || candidate == "-h" {return 0, USAGE, ""}
			}
			break
		}
	}
	latch := Latch{backing = context.allocator}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	c, usage := parse_command(args)
	context.allocator = latch.backing
	context.temp_allocator = latch.backing
	if latch.failed {return memory_failure()}
	if usage != "" {return 2, "", fmt.aprintf("package: %s\n", usage)}
	if c.help {return 0, USAGE, ""}
	if c.verb == .Unsupported {return failure(fmt.aprintf("unsupported package operation: %s", args[0]))}
	root, ok := real_path(cwd)
	if !ok {return failure("cannot resolve the working directory")}
	user := ""
	if strings.has_prefix(home, "/") {
		if resolved, found := real_path(home); found {user = resolved}
	}
	when reg.ACQUISITION_MUTANT == "grant" {
		c.authorize_registry ||= c.refresh && c.has_registry
	}
	if c.authorize_registry {
		if !c.refresh || !c.has_registry || !view.valid_registry_id(c.registry) {
			return failure("registry refresh requires --refresh and a configured --registry ID")
		}
		local := c
		local.refresh = false
		if _, invalid := query_parameters(local); invalid != "" {return failure(invalid)}
		roots := [2]string{user if c.scope == "user" else root, root if c.scope == "user" else user}
		transaction: Refresh
		defer refresh_close(&transaction)
		selected := roots[:2 if c.all else 1]
		if problem := refresh_begin(&transaction, selected, home, c.registry, service); problem != "" {
			return failure(problem)
		}
		code: int
		out, err: string
		if c.verb == .Search {
			code, out, err = run_search(local, root, user, &transaction)
		} else {
			code, out, err = run_read(local, root, user, &transaction)
		}
		if code != 0 {return code, out, err}
		if !refresh_current(&transaction) {return failure("registry evidence changed while reading")}
		return code, out, err
	}
	switch c.verb {
	case .Init: return run_init(c, root)
	case .Validate: return run_validate(c, root)
	case .List, .Status: return run_read(c, root, user)
	case .Pack: return run_pack(c, root)
	case .Search: return run_search(c, root, user)
	case .Registry_Add: return run_registry_add(c, root)
	case .Registry_List: return run_registry_list(c, root)
	case .Registry_Index: return run_registry_index(c, root)
	case .Registry_Remove: return run_registry_remove(c, root)
	case .Publish: return run_publish(c, root)
	case .Unsupported: // refused above
	}
	return failure("unknown package command")
}

// args starts with the verb. cwd and home are borrowed for this call only.
run :: proc(args: []string, cwd, home: string, allocator := context.allocator) -> Outcome {
	return run_with_registry(args, cwd, home, {}, allocator)
}

run_with_registry :: proc(args: []string, cwd, home: string, service: reg.Service, allocator := context.allocator) -> Outcome {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {return Outcome{code = 1}}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	code, out, err := execute(args, cwd, home, service)
	return owned(code, out, err, allocator)
}

@(private)
write_all :: proc(fd: i32, text: string) -> bool {
	done := 0
	for done < len(text) {
		rest := len(text) - done
		n := posix.write(posix.FD(fd), raw_data(text[done:]), uint(rest))
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}

process_main :: proc(args: []string, service := reg.Service{}) -> int {
	buf: [posix.PATH_MAX]u8
	if posix.getcwd(raw_data(buf[:]), len(buf)) == nil {
		write_all(2, "package: cannot resolve the working directory\n")
		return 1
	}
	home := string(posix.getenv("HOME"))
	o := run_with_registry(args, string(cstring(raw_data(buf[:]))), home, service)
	defer outcome_destroy(&o)
	if !write_all(1, o.out) {
		write_all(2, "package: writing the result failed\n")
		return 1
	}
	write_all(2, o.err)
	return o.code
}
