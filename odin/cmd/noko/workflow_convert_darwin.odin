#+build darwin
package main

// `noko workflow convert`: finds Rust workflow folders, lets workflowconvert
// judge them and publishes each result with one exclusive rename. It opens
// neither the catalog nor ~/.noko and starts no agent. See
// docs/migration/noko-workflow-convert.md.

import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import catalog "../../catalog"
import fr "../../flowrun"
import pdfcli "../../pdfcli"
import workflowcli "../../workflowcli"
import wc "../../workflowconvert"

@(private = "file")
NO_MEMORY :: "not enough memory"
@(private = "file")
TOO_MANY_SOURCES :: "workflow convert accepts at most 256 sources"

// The three lists of one call, in step. top is the descriptor of "/".
@(private = "file")
Convert_Host :: struct {
	sources:     [dynamic]wc.Source,
	definitions: [dynamic]string, // the definition file of each source
	folders:     [dynamic]string, // the folder of a bundle, else ""
	// The directory arguments, which --dir must not touch.
	trees:       [dynamic]Identity,
	top:         i32,
}

@(private = "file")
cannot :: proc(path: string, a: mem.Allocator) -> string {
	return strings.concatenate({"cannot inspect '", path, "'"}, a)
}

@(private = "file")
add :: proc(h: ^Convert_Host, source: wc.Source, definition, folder: string) -> (diagnostic: string) {
	if source.only_base {
		// A --base that is also a PATH is dropped.
		for existing, i in h.definitions {
			if existing == definition && !h.sources[i].only_base {
				return ""
			}
		}
	}
	if len(h.sources) >= wc.MAX_SOURCES {
		return TOO_MANY_SOURCES
	}
	_, first := append(&h.sources, source)
	_, second := append(&h.definitions, definition)
	_, third := append(&h.folders, folder)
	if first != nil || second != nil || third != nil {
		return NO_MEMORY
	}
	return ""
}

// The definition names that are refused and not skipped.
@(private = "file")
OTHER_FORMATS := [3]cstring{"workflow.yaml", "workflow.yml", "workflow.toml"}

// Add the folder open at fd when it is a bundle. bundled is false when it holds
// no definition of any format.
@(private = "file")
add_bundle :: proc(h: ^Convert_Host, fd: i32, path: string, only_base: bool, a: mem.Allocator) -> (bundled: bool, diagnostic: string) {
	mode, ok := entry_mode(fd, "workflow.json")
	if !ok {
		return false, cannot(path, a)
	}
	if posix.S_ISLNK(mode) {
		return false, strings.concatenate({"convert directory contains symlink: ", path, "/workflow.json"}, a)
	}
	if posix.S_ISREG(mode) {
		definition := strings.concatenate({path, "/workflow.json"}, a)
		return true, add(h, {name = path, bundle = true, only_base = only_base}, definition, path)
	}
	for name in OTHER_FORMATS {
		other, other_ok := entry_mode(fd, name)
		if !other_ok {
			return false, cannot(path, a)
		}
		if posix.S_ISREG(other) {
			return true, add(h, {name = path, bundle = true, unsupported = true, only_base = only_base}, path, path)
		}
	}
	return false, ""
}

// The sources of one argument, in byte order. Nothing is written.
@(private = "file")
discover_argument :: proc(h: ^Convert_Host, path: string, only_base: bool, a: mem.Allocator) -> (diagnostic: string) {
	parent, leaf, opened := open_leaf_parent(path, a)
	if !opened {
		return cannot(path, a)
	}
	defer _ = posix.close(posix.FD(parent))
	st: posix.stat_t
	if posix.fstatat(posix.FD(parent), leaf, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return cannot(path, a)
	}
	if posix.S_ISLNK(st.st_mode) {
		return strings.concatenate({"convert path must not be a symlink: ", path}, a)
	}
	if posix.S_ISREG(st.st_mode) {
		unsupported := workflowcli.import_name(string(leaf)) == .Unsupported
		return add(h, {name = path, unsupported = unsupported, only_base = only_base}, path, "")
	}
	if !posix.S_ISDIR(st.st_mode) {
		return strings.concatenate({"convert path is neither a file nor a directory: ", path}, a)
	}
	fd := i32(posix.openat(posix.FD(parent), leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if fd < 0 {
		return cannot(path, a)
	}
	defer _ = posix.close(posix.FD(fd))
	held: posix.stat_t
	if posix.fstat(posix.FD(fd), &held) != .OK {
		return cannot(path, a)
	}
	if _, err := append(&h.trees, Identity{u64(held.st_dev), u64(held.st_ino)}); err != nil {
		return NO_MEMORY
	}
	bundled, refused := add_bundle(h, fd, path, only_base, a)
	if bundled || refused != "" {
		return refused
	}
	names, listed := entry_names(fd, a)
	if !listed {
		return cannot(path, a)
	}
	found := 0
	for name in names {
		full := strings.concatenate({path, "/", name}, a)
		c_name := strings.clone_to_cstring(name, a)
		mode, ok := entry_mode(fd, c_name)
		if !ok {
			return cannot(full, a)
		}
		switch {
		case posix.S_ISLNK(mode):
			return strings.concatenate({"convert directory contains symlink: ", full}, a)
		case posix.S_ISREG(mode):
			kind := workflowcli.import_name(name)
			if kind == .Ignored {
				continue
			}
			if diagnostic = add(h, {name = full, unsupported = kind == .Unsupported, only_base = only_base}, full, ""); diagnostic != "" {
				return
			}
		case posix.S_ISDIR(mode):
			// The child is closed before the next one is opened.
			child := i32(posix.openat(posix.FD(fd), c_name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
			if child < 0 {
				return cannot(full, a)
			}
			inner, inner_refused := add_bundle(h, child, full, only_base, a)
			_ = posix.close(posix.FD(child))
			if inner_refused != "" {
				return inner_refused
			}
			if !inner {
				continue
			}
		case:
			continue
		}
		found += 1
	}
	if found == 0 {
		return strings.concatenate({"no workflow files or bundles found in '", path, "'"}, a)
	}
	return ""
}

// data is the Convert_Host in the frame of convert_prepared.
@(private = "file")
read_source :: proc(data: rawptr, source: int, path: string, limit: int, a: mem.Allocator) -> ([]u8, wc.Read_Status) {
	h := (^Convert_Host)(data)
	full := h.definitions[source]
	if path != "" {
		joined, err := strings.concatenate({h.folders[source], "/", path}, a)
		if err != nil {
			return nil, .Out_Of_Memory
		}
		full = joined
	}
	// read_input_file takes 1 MiB for each read, so it must not use the arena.
	heap := runtime.heap_allocator()
	bytes, read_error := catalog.read_input_file(h.top, full[1:], nil, heap)
	if read_error == .Out_Of_Memory {
		return nil, .Out_Of_Memory
	}
	if read_error != .None {
		return nil, .Unreadable
	}
	defer {
		mem.zero_slice(bytes)
		delete(bytes, heap)
	}
	// Checked before the copy, so an over-budget file never reaches the arena.
	if len(bytes) > limit {
		return nil, .Too_Large
	}
	owned, err := make([]u8, len(bytes), a)
	if err != nil {
		return nil, .Out_Of_Memory
	}
	copy(owned, bytes)
	return owned, .Ok
}

// Records any request the backing allocator could not serve. Path helpers that
// drop an allocation error are run over it, so a partial path is never used.
@(private = "file")
Convert_Watch :: struct {
	backing: mem.Allocator,
	failed:  bool,
}

@(private = "file")
convert_watch_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	w := (^Convert_Watch)(data)
	bytes, err := w.backing.procedure(w.backing.data, mode, size, alignment, old, old_size, loc)
	// Mode_Not_Implemented makes the caller fall back to another mode.
	if err != .None && err != .Mode_Not_Implemented {
		w.failed = true
	}
	return bytes, err
}

// One PATH or --base with its absolute form; valid is false when it has none.
@(private)
Convert_Argument :: struct {
	given, path:  string,
	base, valid:  bool,
}

@(private)
Convert_Prepared :: struct {
	output:    string, // "" = report only
	dir_valid: bool,
	arguments: []Convert_Argument, // every PATH, then every --base
}

// Every path of the call in absolute form, before anything is looked at. ok is
// false when an allocation failed; then nothing may be used. All of it belongs
// to a, which must free as one arena.
@(private)
convert_prepare :: proc(command: wc.Command, working: string, a: mem.Allocator) -> (prepared: Convert_Prepared, ok: bool) {
	watch := Convert_Watch{backing = a}
	// lifetime: watch outlives every allocation through watched, and nothing
	// returned keeps the allocator: the results are plain strings and a slice.
	watched := mem.Allocator{convert_watch_proc, &watch}
	cwd, cwd_error := strings.clone(working, watched)
	if cwd_error != nil {
		return {}, false
	}
	output := ""
	dir_valid := true
	if command.dir != "" {
		output, dir_valid = definition_cli_path(cwd, command.dir, watched)
		if watch.failed {
			return {}, false
		}
	}
	arguments, list_error := make([]Convert_Argument, len(command.paths) + len(command.bases), watched)
	if list_error != nil {
		return {}, false
	}
	at := 0
	for group, base in ([2][]string{command.paths, command.bases}) {
		for given in group {
			path, valid := definition_cli_path(cwd, given, watched)
			if watch.failed {
				return {}, false
			}
			arguments[at] = {given = given, path = path, base = base == 1, valid = valid}
			at += 1
		}
	}
	return {output = output, dir_valid = dir_valid, arguments = arguments}, true
}

// What follows a successful preparation. convert_run_with calls it once, before
// it returns; prepared is borrowed from the arena of the call.
@(private)
Convert_Next :: struct {
	// lifetime: ctx is borrowed by convert_run_with for the call only.
	ctx: rawptr,
	run: proc(ctx: rawptr, prepared: Convert_Prepared) -> (status: int, diagnostic: string),
}

// Prepares every path, then hands over to next. A failed preparation or an
// invalid --dir never reaches it.
@(private)
convert_run_with :: proc(command: wc.Command, working: string, a: mem.Allocator, next: Convert_Next) -> (status: int, diagnostic: string) {
	prepared, ok := convert_prepare(command, working, a)
	if !ok {
		return 1, NO_MEMORY
	}
	if !prepared.dir_valid {
		return 2, "workflow convert: invalid --dir"
	}
	return next.run(next.ctx, prepared)
}

@(private = "file")
Convert_Work :: struct {
	io:   Convert_Io,
	json: bool,
	a:    mem.Allocator,
}

// Discovery, the destination check, conversion and publication. ctx is the
// Convert_Work in the frame of convert_run.
@(private = "file")
convert_prepared :: proc(ctx: rawptr, prepared: Convert_Prepared) -> (status: int, diagnostic: string) {
	work := (^Convert_Work)(ctx)
	a := work.a
	output := prepared.output

	h := Convert_Host{
		sources     = make([dynamic]wc.Source, a),
		definitions = make([dynamic]string, a),
		folders     = make([dynamic]string, a),
		trees       = make([dynamic]Identity, a),
		top         = -1,
	}
	for argument in prepared.arguments {
		if !argument.valid {
			return 1, cannot(argument.given, a)
		}
		if refused := discover_argument(&h, argument.path, argument.base, a); refused != "" {
			return 1, refused
		}
	}
	// Discovery only reads, so this is still before any effect. The verified
	// parent, or directory, stays open until the files are written.
	dest := Destination{parent = -1, dir = -1}
	defer destination_close(work.io, &dest)
	if output != "" {
		opened: Destination_Status
		dest, opened = destination_open(work.io, output, h.trees[:], a)
		switch opened {
		case .Inside:
			return 2, CONVERT_OUTSIDE
		case .Failed:
			return 1, strings.concatenate({"cannot create directory '", output, "'"}, a)
		case .Untrusted, .Ok:
			// Custody is checked when the files are about to be written.
		}
	}

	h.top = i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
	if h.top < 0 {
		return 1, "cannot open the file system root"
	}
	defer _ = posix.close(posix.FD(h.top))
	// lifetime: h lives in this frame and outlives convert, which borrows it.
	results, converted := wc.convert(h.sources[:], {data = &h, read = read_source}, a, context.allocator)
	if !converted {
		return 1, NO_MEMORY
	}

	return convert_finish(work.io, h.sources[:], results, &dest, output, h.trees[:], work.json, a)
}

// The whole command after parsing. diagnostic is "" or what the caller says on
// stderr. It borrows a or is a literal.
@(private)
convert_run :: proc(io: Convert_Io, command: wc.Command, working: string, a: mem.Allocator) -> (status: int, diagnostic: string) {
	// lifetime: work lives in this frame and the continuation is synchronous.
	work := Convert_Work{io = io, json = command.json, a = a}
	return convert_run_with(command, working, a, {ctx = &work, run = convert_prepared})
}

workflow_convert_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return workflow_cli_say(NO_MEMORY)
	}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	command, usage_error := wc.parse_args(args, a)
	if usage_error != "" {
		_ = workflow_cli_say(usage_error)
		return 2
	}
	if command.help {
		return 0 if pdfcli.write_all(.Out, wc.USAGE) else 1
	}
	buffer: [CATALOG_PATH_MAX]u8
	if posix.getcwd(raw_data(buffer[:]), len(buffer)) == nil {
		return workflow_cli_say("cannot read the working directory")
	}
	status, diagnostic := convert_run(convert_host_io(), command, string(cstring(raw_data(buffer[:]))), a)
	if diagnostic != "" {
		_ = workflow_cli_say(diagnostic)
	}
	return status
}
