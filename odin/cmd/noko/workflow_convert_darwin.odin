#+build darwin
package main

// `noko workflow convert`: finds Rust workflow folders, lets workflowconvert
// judge them and publishes each result with one exclusive rename. It opens
// neither the catalog nor ~/.noko and starts no agent. See
// docs/migration/noko-workflow-convert.md.

import "base:runtime"
import "core:crypto"
import "core:fmt"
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
STAGE_PREFIX :: ".noko-convert-"
@(private = "file")
RENAME_EXCL :: 0x4
@(private = "file")
NO_MEMORY :: "not enough memory"
@(private = "file")
TOO_MANY_SOURCES :: "workflow convert accepts at most 256 sources"

@(private = "file")
Identity :: struct {
	device, inode: u64,
}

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

// Whether an existing part of the absolute path is one of the source folders.
// Identities are compared, so another spelling of a folder is still found.
@(private = "file")
inside_source :: proc(path: string, trees: []Identity, a: mem.Allocator) -> bool {
	for end := 1; end <= len(path); end += 1 {
		// "/" itself, then each prefix that ends before a separator.
		if end > 1 && end < len(path) && path[end] != '/' {
			continue
		}
		st: posix.stat_t
		if posix.stat(strings.clone_to_cstring(path[:end], a), &st) != .OK {
			return false
		}
		for tree in trees {
			if tree.device == u64(st.st_dev) && tree.inode == u64(st.st_ino) {
				return true
			}
		}
	}
	return false
}

// data is the Convert_Host in the frame of workflow_convert_main.
@(private = "file")
read_source :: proc(data: rawptr, source: int, path: string, a: mem.Allocator) -> ([]u8, wc.Read_Status) {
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
	owned, err := make([]u8, len(bytes), a)
	if err != nil {
		return nil, .Out_Of_Memory
	}
	copy(owned, bytes)
	return owned, .Ok
}

// The destination directory, created private when only its leaf is missing.
// The caller closes it.
@(private = "file")
open_output :: proc(path: string, a: mem.Allocator) -> (fd: i32, ok: bool) {
	parent, leaf, opened := open_leaf_parent(path, a)
	if !opened {
		return -1, false
	}
	defer _ = posix.close(posix.FD(parent))
	fd = i32(posix.openat(posix.FD(parent), leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if fd < 0 && posix.errno() == .ENOENT {
		// Another process may create it first. The open below still refuses a link.
		if posix.mkdirat(posix.FD(parent), leaf, {.IRUSR, .IWUSR, .IXUSR}) == .OK || posix.errno() == .EEXIST {
			fd = i32(posix.openat(posix.FD(parent), leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		}
	}
	return fd, fd >= 0
}

// One exclusive rename of a synced staged file. None on success.
@(private = "file")
publish :: proc(dir: i32, leaf: cstring, bytes: []u8, a: mem.Allocator) -> wc.Code {
	nonce: [8]u8
	crypto.rand_bytes(nonce[:])
	stage := fmt.caprintf("%s%02x%02x%02x%02x%02x%02x%02x%02x", STAGE_PREFIX, nonce[0], nonce[1], nonce[2], nonce[3], nonce[4], nonce[5], nonce[6], nonce[7], allocator = a)
	if stage == nil {
		return .Write_Failed
	}
	if !write_new_file(dir, stage, bytes) {
		_ = posix.unlinkat(posix.FD(dir), stage, {})
		return .Write_Failed
	}
	if dc_renameatx(dir, stage, dir, leaf, RENAME_EXCL) == 0 {
		return .None
	}
	exists := posix.errno() == .EEXIST
	_ = posix.unlinkat(posix.FD(dir), stage, {})
	return .Output_Exists if exists else .Write_Failed
}

// Write every converted result. synced is false when the directory could not be
// synced, and memory is false when a refusal could not be recorded.
@(private = "file")
write_results :: proc(dir: i32, path: string, results: []wc.Result, a: mem.Allocator) -> (synced, memory: bool) {
	published := false
	for &result in results {
		if len(result.refusals) > 0 {
			continue
		}
		name, name_error := strings.concatenate({result.id, ".json"}, a)
		file, file_error := strings.concatenate({path, "/", name}, a)
		leaf, leaf_error := strings.clone_to_cstring(name, a)
		if name_error != nil || file_error != nil || leaf_error != nil {
			return true, false
		}
		code := publish(dir, leaf, result.bytes, a)
		if code != .None {
			if !wc.refuse_result(&result, code, name) {
				return true, false
			}
			continue
		}
		result.file = file
		published = true
	}
	return !published || posix.fsync(posix.FD(dir)) == .OK, true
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
	cwd, have_cwd := current_directory(a)
	if !have_cwd {
		return workflow_cli_say("cannot read the working directory")
	}
	output := ""
	if command.dir != "" {
		full, valid := definition_cli_path(cwd, command.dir, a)
		if !valid {
			_ = workflow_cli_say("workflow convert: invalid --dir")
			return 2
		}
		output = full
	}

	h := Convert_Host{
		sources     = make([dynamic]wc.Source, a),
		definitions = make([dynamic]string, a),
		folders     = make([dynamic]string, a),
		trees       = make([dynamic]Identity, a),
		top         = -1,
	}
	for arguments, group in ([2][]string{command.paths, command.bases}) {
		for argument in arguments {
			path, valid := definition_cli_path(cwd, argument, a)
			if !valid {
				return workflow_cli_say(cannot(argument, a))
			}
			if diagnostic := discover_argument(&h, path, group == 1, a); diagnostic != "" {
				return workflow_cli_say(diagnostic)
			}
		}
	}
	// Discovery only reads, so this is still before any effect.
	if output != "" && inside_source(output, h.trees[:], a) {
		_ = workflow_cli_say("workflow convert: --dir must be outside every source folder")
		return 2
	}

	h.top = i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
	if h.top < 0 {
		return workflow_cli_say("cannot open the file system root")
	}
	defer _ = posix.close(posix.FD(h.top))
	// lifetime: h lives in this frame and outlives convert, which borrows it.
	results, converted := wc.convert(h.sources[:], {data = &h, read = read_source}, a, context.allocator)
	if !converted {
		return workflow_cli_say(NO_MEMORY)
	}

	synced := true
	if output != "" {
		dir, opened := open_output(output, a)
		if !opened {
			return workflow_cli_say(strings.concatenate({"cannot create directory '", output, "'"}, a))
		}
		defer _ = posix.close(posix.FD(dir))
		written_synced, memory := write_results(dir, output, results, a)
		if !memory {
			return workflow_cli_say(NO_MEMORY)
		}
		synced = written_synced
	}

	report: string
	formatted: bool
	if command.json {
		report, formatted = wc.format_json(h.sources[:], results, a)
	} else {
		report, formatted = wc.format_text(h.sources[:], results, output != "", a)
	}
	if !formatted {
		return workflow_cli_say(NO_MEMORY)
	}
	status := 0
	for result in results {
		if len(result.refusals) > 0 {
			status = 1
		}
	}
	if !pdfcli.write_all(.Out, report) {
		status = 1
	}
	if !synced {
		status = workflow_cli_say(strings.concatenate({"cannot confirm the files in ", output}, a))
	}
	return status
}
