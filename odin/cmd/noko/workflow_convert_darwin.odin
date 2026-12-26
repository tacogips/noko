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

// What discovery is about to do, or has done, with one handle or entry.
@(private)
Discovery_Step :: enum {
	Lookup, // an entry is about to be inspected
	Open, // a directory is about to be opened
	Acquired, // a descriptor of discovery's own is now held
	Released, // and now closed
}

// Told every step; nil in the command.
@(private)
Discovery_Observer :: struct {
	// lifetime: ctx is borrowed for the discovery call only, name for the step.
	ctx:  rawptr,
	step: proc(ctx: rawptr, step: Discovery_Step, name: cstring),
}

// The three lists of one call, in step. top is the descriptor of "/".
@(private)
Convert_Host :: struct {
	sources:     [dynamic]wc.Source,
	definitions: [dynamic]string, // the definition file of each source
	folders:     [dynamic]string, // the folder of a bundle, else ""
	// The directory arguments, which --dir must not touch.
	trees:       [dynamic]Identity,
	top:         i32,
	observer:    Discovery_Observer,
	// Only its release is used, for the handles discovery and the reads own.
	// lifetime: io.ctx is borrowed for the call that sets it.
	io:          Convert_Io,
}

// Empty lists with room for every source, all in a. ok is false when that
// could not be had.
@(private)
convert_host_make :: proc(a: mem.Allocator) -> (host: Convert_Host, ok: bool) {
	sources, sources_error := make([dynamic]wc.Source, 0, wc.MAX_SOURCES, a)
	definitions, definitions_error := make([dynamic]string, 0, wc.MAX_SOURCES, a)
	folders, folders_error := make([dynamic]string, 0, wc.MAX_SOURCES, a)
	if sources_error != nil || definitions_error != nil || folders_error != nil {
		return {}, false
	}
	return {sources = sources, definitions = definitions, folders = folders, trees = make([dynamic]Identity, a), top = -1,
		io = convert_host_io()}, true
}

@(private = "file")
observe :: proc(h: ^Convert_Host, step: Discovery_Step, name: cstring) {
	if h.observer.step != nil {
		h.observer.step(h.observer.ctx, step, name)
	}
}

// A diagnostic, or the fixed one when it cannot be built: an empty text would
// read as success.
@(private = "file")
said :: proc(a: mem.Allocator, parts: ..string) -> string {
	text, err := strings.concatenate(parts, a)
	return text if err == nil && text != "" else NO_MEMORY
}

@(private = "file")
cannot :: proc(path: string, a: mem.Allocator) -> string {
	return said(a, "cannot inspect '", path, "'")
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
	// A join that failed leaves no path; it is never registered.
	if !absolute(definition) {
		return NO_MEMORY
	}
	if len(h.sources) >= wc.MAX_SOURCES {
		return TOO_MANY_SOURCES
	}
	// All three have room for every source, so they stay in step.
	append(&h.sources, source)
	append(&h.definitions, definition)
	append(&h.folders, folder)
	return ""
}

@(private = "file")
absolute :: proc "contextless" (path: string) -> bool {
	return len(path) > 0 && path[0] == '/'
}

// The definition names that are refused and not skipped.
@(private = "file")
OTHER_FORMATS := [3]cstring{"workflow.yaml", "workflow.yml", "workflow.toml"}

// Add the folder open at fd when it is a bundle. bundled is false when it holds
// no definition of any format. path is borrowed: a registered bundle keeps a
// copy of its own.
@(private = "file")
add_bundle :: proc(h: ^Convert_Host, fd: i32, path: string, only_base: bool, a: mem.Allocator) -> (bundled: bool, diagnostic: string) {
	observe(h, .Lookup, "workflow.json")
	mode, ok := entry_mode(fd, "workflow.json")
	if !ok {
		return false, cannot(path, a)
	}
	if posix.S_ISLNK(mode) {
		return false, said(a, "convert directory contains symlink: ", path, "/workflow.json")
	}
	if posix.S_ISREG(mode) {
		definition, join_error := strings.concatenate({path, "/workflow.json"}, a)
		if join_error != nil {
			return true, NO_MEMORY
		}
		kept, kept_error := strings.clone(path, a)
		if kept_error != nil {
			return true, NO_MEMORY
		}
		return true, add(h, {name = kept, bundle = true, only_base = only_base}, definition, kept)
	}
	for name in OTHER_FORMATS {
		other, other_ok := entry_mode(fd, name)
		if !other_ok {
			return false, cannot(path, a)
		}
		if posix.S_ISREG(other) {
			kept, kept_error := strings.clone(path, a)
			if kept_error != nil {
				return true, NO_MEMORY
			}
			return true, add(h, {name = kept, bundle = true, unsupported = true, only_base = only_base}, kept, kept)
		}
	}
	return false, ""
}

// Closes a handle discovery acquired. false when the close failed.
@(private = "file")
release :: proc(h: ^Convert_Host, fd: i32) -> bool {
	released := h.io.release(h.io.ctx, fd)
	observe(h, .Released, "")
	return released
}

@(private = "file")
cannot_close :: proc(path: string, a: mem.Allocator) -> string {
	return said(a, "cannot close '", path, "'")
}

// The sources of one argument, in byte order. Nothing is written. watch is the
// allocator of the whole walk: nothing a failed request left empty is used. A
// close that fails refuses the argument, unless it was refused already.
@(private = "file")
discover_argument :: proc(h: ^Convert_Host, path: string, only_base: bool, watch: ^Convert_Watch) -> (diagnostic: string) {
	a := mem.Allocator{convert_watch_proc, watch}
	parent, leaf, opened := open_leaf_parent(path, a)
	if !opened {
		// A failed request: no diagnostic is built that the watch would discard.
		if watch.failed {
			return NO_MEMORY
		}
		return cannot(path, a)
	}
	observe(h, .Acquired, "")
	diagnostic = discover_leaf(h, parent, leaf, path, only_base, watch)
	if !release(h, parent) && diagnostic == "" {
		diagnostic = cannot_close(path, a)
	}
	return
}

@(private = "file")
discover_leaf :: proc(
	h: ^Convert_Host, parent: i32, leaf: cstring, path: string, only_base: bool, watch: ^Convert_Watch,
) -> (diagnostic: string) {
	a := mem.Allocator{convert_watch_proc, watch}
	// The parent can be open with a leaf that could not be copied.
	if watch.failed {
		return NO_MEMORY
	}
	observe(h, .Lookup, leaf)
	st: posix.stat_t
	if posix.fstatat(posix.FD(parent), leaf, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return cannot(path, a)
	}
	if posix.S_ISLNK(st.st_mode) {
		return said(a, "convert path must not be a symlink: ", path)
	}
	if posix.S_ISREG(st.st_mode) {
		unsupported := workflowcli.import_name(string(leaf)) == .Unsupported
		return add(h, {name = path, unsupported = unsupported, only_base = only_base}, path, "")
	}
	if !posix.S_ISDIR(st.st_mode) {
		return said(a, "convert path is neither a file nor a directory: ", path)
	}
	observe(h, .Open, leaf)
	fd := i32(posix.openat(posix.FD(parent), leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if fd < 0 {
		return cannot(path, a)
	}
	observe(h, .Acquired, "")
	diagnostic = discover_directory(h, fd, path, only_base, watch)
	if !release(h, fd) && diagnostic == "" {
		diagnostic = cannot_close(path, a)
	}
	return
}

// The sources below the directory open at fd, which the caller closes.
@(private = "file")
discover_directory :: proc(
	h: ^Convert_Host, fd: i32, path: string, only_base: bool, watch: ^Convert_Watch,
) -> (diagnostic: string) {
	a := mem.Allocator{convert_watch_proc, watch}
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
	// A name that could not be copied is listed empty.
	if watch.failed {
		return NO_MEMORY
	}
	if !listed {
		return cannot(path, a)
	}
	// One buffer holds "path/name" and its NUL for one entry at a time, so an
	// entry that registers nothing costs no memory of its own.
	longest := 0
	for name in names {
		longest = max(longest, len(name))
	}
	entry, entry_error := make([]u8, len(path) + 1 + longest + 1, a)
	if entry_error != nil {
		return NO_MEMORY
	}
	copy(entry, path)
	entry[len(path)] = '/'
	found := 0
	for name in names {
		end := len(path) + 1 + copy(entry[len(path) + 1:], name)
		entry[end] = 0
		// lifetime: both are views of entry until the next name is written.
		full := string(entry[:end])
		c_name := cstring(raw_data(entry[len(path) + 1:]))
		observe(h, .Lookup, c_name)
		mode, ok := entry_mode(fd, c_name)
		if !ok {
			return cannot(full, a)
		}
		switch {
		case posix.S_ISLNK(mode):
			return said(a, "convert directory contains symlink: ", full)
		case posix.S_ISREG(mode):
			kind := workflowcli.import_name(name)
			if kind == .Ignored {
				continue
			}
			kept, kept_error := strings.clone(full, a)
			if kept_error != nil {
				return NO_MEMORY
			}
			if diagnostic = add(h, {name = kept, unsupported = kind == .Unsupported, only_base = only_base}, kept, ""); diagnostic != "" {
				return
			}
		case posix.S_ISDIR(mode):
			// The child is closed before the next one is opened.
			observe(h, .Open, c_name)
			child := i32(posix.openat(posix.FD(fd), c_name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
			if child < 0 {
				return cannot(full, a)
			}
			observe(h, .Acquired, "")
			inner, inner_refused := add_bundle(h, child, full, only_base, a)
			released := release(h, child)
			if inner_refused != "" {
				return inner_refused
			}
			if !released {
				return cannot_close(full, a)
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
		return said(a, "no workflow files or bundles found in '", path, "'")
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
	if !absolute(full) {
		return nil, .Unreadable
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

// Adds the sources of every argument to h, which convert_host_make made. status
// is 0, or 1 with the diagnostic; nothing is written either way.
@(private)
convert_discover :: proc(h: ^Convert_Host, arguments: []Convert_Argument, a: mem.Allocator) -> (status: int, diagnostic: string) {
	// The joins and the shared path helpers drop allocation errors, so discovery
	// runs over a watch and one failed request ends the call.
	// lifetime: watch lives in this frame and only the walk, which is over before
	// it ends, allocates through it. What that returns are plain strings.
	watch := Convert_Watch{backing = a}
	for argument in arguments {
		if !argument.valid {
			return 1, cannot(argument.given, a)
		}
		refused := discover_argument(h, argument.path, argument.base, &watch)
		if watch.failed {
			return 1, NO_MEMORY
		}
		if refused != "" {
			return 1, refused
		}
	}
	return 0, ""
}

// Discovery, the destination check, conversion and publication. ctx is the
// Convert_Work in the frame of convert_run.
@(private = "file")
convert_prepared :: proc(ctx: rawptr, prepared: Convert_Prepared) -> (status: int, diagnostic: string) {
	work := (^Convert_Work)(ctx)
	a := work.a
	output := prepared.output

	h, made := convert_host_make(a)
	if !made {
		return 1, NO_MEMORY
	}
	h.io = work.io
	if status, diagnostic = convert_discover(&h, prepared.arguments, a); status != 0 {
		return
	}
	// Discovery only reads, so this is still before any effect. The verified
	// parent, or directory, stays open until the files are written.
	dest := Destination{parent = -1, dir = -1}
	// convert_finish closes it on completion; this covers every earlier return.
	defer destination_close(work.io, &dest)
	if output != "" {
		opened: Destination_Status
		dest, opened = destination_open(work.io, output, h.trees[:], a)
		switch opened {
		case .Inside:
			return 2, CONVERT_OUTSIDE
		case .Failed:
			return 1, said(a, "cannot create directory '", output, "'")
		case .Untrusted, .Unconfirmed, .Ok:
			// Custody is checked when the files are about to be written.
		}
	}

	h.top = i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
	if h.top < 0 {
		return 1, "cannot open the file system root"
	}
	// lifetime: h lives in this frame and outlives convert, which borrows it.
	results, converted := wc.convert(h.sources[:], {data = &h, read = read_source}, a, context.allocator)
	// Every source has been read: the root is closed before the first effect.
	released := h.io.release(h.io.ctx, h.top)
	h.top = -1
	if !converted {
		return 1, NO_MEMORY
	}
	if !released {
		return 1, "cannot close the file system root"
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
