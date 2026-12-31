#+build darwin
package main

// The historical `noko workflow definition history|show|diff|update|restore|
// import|export` and `workflow versions|version` commands over the private
// catalog. See docs/migration/noko-cli-workflow-definitions-and-versions.md.

import "core:crypto"
import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import catalog "../../catalog"
import dc "../../definitioncli"
import pdfcli "../../pdfcli"
import workflowcli "../../workflowcli"

WORKFLOW_UNSUPPORTED :: "unsupported workflow command\n"

@(private = "file")
DEFAULT_ACTOR :: "cli"
@(private = "file")
DEFAULT_REASON :: "CLI definition operation"
@(private = "file")
VERSION_RESTORE_REASON :: "CLI restore"
@(private = "file")
EXPORT_STAGE_PREFIX :: ".noko-export-"
@(private = "file")
RENAME_SWAP_FLAG :: 0x2
@(private)
RENAME_EXCL_FLAG :: 0x4
// The bundle's name inside the private staging directory.
@(private = "file")
BUNDLE_STAGE :: "bundle"

foreign import definition_cli_system "system:System"

@(private, default_calling_convention = "c")
foreign definition_cli_system {
	@(link_name = "renameatx_np")
	dc_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

// Exactly `workflow definition` or `workflow version` with no admitted action.
// Admitted actions were already taken by lifecycle_selected.
workflow_definition_unsupported :: proc(args: []string) -> (diagnostic: string, claimed: bool) {
	if len(args) == 0 || (args[0] != "definition" && args[0] != "version") {
		return "", false
	}
	if args[0] == "definition" && len(args) > 1 {
		return strings.concatenate({"unknown definition action ", args[1], "\n"}, context.temp_allocator), true
	}
	return WORKFLOW_UNSUPPORTED, true
}

@(private = "file")
Session :: struct {
	owner:  ^catalog.Owner,
	root:   catalog.Verified_Root,
	caller: catalog.Caller,
	a:      mem.Allocator,
}

@(private = "file")
fail :: proc(parts: ..string) -> int {
	line := strings.concatenate(parts, context.temp_allocator)
	_ = pdfcli.write_all(.Err, line)
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

@(private = "file")
storage_fail :: proc(err: catalog.Error, name: string) -> int {
	#partial switch err {
	case .Missing:
		return fail("unknown workflow '", name, "'")
	case .Reserved:
		return fail("ownership conflict: workflow '", name, "' is not user-owned")
	case .Conflict, .Request_Conflict:
		return fail("Conflict")
	case .Invalid_Input:
		return fail("InvalidInput")
	case .Unknown:
		return fail("commit outcome unknown, retry with the same --request-id")
	}
	return catalog_exit(err)
}

@(private = "file")
definition_cli_print :: proc(command: dc.Command, value: dc.Value, a: mem.Allocator) -> int {
	return 0 if pdfcli.write_all(.Out, definition_cli_render(command, value, a)) else 1
}

// The text one reply prints. lifetime: the result lives in `a`.
definition_cli_render :: proc(command: dc.Command, value: dc.Value, a: mem.Allocator) -> string {
	value := value
	if .Dry_Run in command.given && value.kind == .Object {
		dc.set(&value, "dryRun", dc.bool_value(true))
	}
	out := strings.builder_make(a)
	switch command.output {
	case .Json:
		if command.action == .Versions {
			wrapped := dc.object_value(a)
			dc.set(&wrapped, "snapshots", value)
			value = wrapped
		}
		dc.encode(&out, value, false)
		strings.write_byte(&out, '\n')
	case .Text:
		dc.encode(&out, value, true)
		strings.write_byte(&out, '\n')
	case .Table:
		strings.write_string(&out, "FIELD\tVALUE\n")
		#partial switch value.kind {
		case .Object, .Array:
			for item, i in value.items {
				if value.kind == .Object {
					strings.write_string(&out, value.keys[i])
				} else {
					strings.write_int(&out, i)
				}
				strings.write_byte(&out, '\t')
				dc.encode(&out, item, false)
				strings.write_byte(&out, '\n')
			}
		case:
			strings.write_string(&out, "value\t")
			dc.encode(&out, value, false)
			strings.write_byte(&out, '\n')
		}
	}
	return strings.to_string(out)
}

// The whole text of one export reply, or false when any allocation for it was
// lost: a dropped field or a cut text is never printed. lifetime: `a` owns it.
export_text :: proc(command: dc.Command, printed: string, a: mem.Allocator) -> (string, bool) {
	latch: Typed_Latch
	checked := typed_latch(&latch, a)
	reply, whole := export_reply(printed, .Dry_Run in command.given, checked)
	if !whole {
		return "", false
	}
	text := definition_cli_render(command, reply, checked)
	if latch.failed || text == "" {
		return "", false
	}
	return text, true
}

// Publishes one export and returns the reply to print, whose destination keeps
// the caller's spelling. The destination and the reply exist before anything is
// staged, so no failure after a publication is left to report them.
// lifetime: reply lives in `a`.
export_definition :: proc(
	root: catalog.Verified_Root,
	cwd, target, source: string,
	overwrite: bool,
	command: dc.Command,
	a: mem.Allocator,
	files := File_Write{},
) -> (reply: string, diagnostic: string) {
	spelled, destination, valid := definition_cli_paths(cwd, target, a)
	if !valid {
		return "", "invalid export destination"
	}
	text, prepared := export_text(command, spelled, a)
	if !prepared {
		return "", "cannot build the export reply; nothing was written"
	}
	if failed := publish_export(root, destination, source, overwrite, .Dry_Run in command.given, a, files); failed != "" {
		return "", failed
	}
	return text, ""
}

// The export branch of the command: one stdout write after a successful
// publication or preview, or the diagnostic on stderr and nothing on stdout.
export_command :: proc(
	root: catalog.Verified_Root,
	cwd, target, source: string,
	overwrite: bool,
	command: dc.Command,
	a: mem.Allocator,
	files := File_Write{},
	output := Command_Output{},
) -> int {
	reply, diagnostic := export_definition(root, cwd, target, source, overwrite, command, a, files)
	if diagnostic != "" {
		_ = command_write(output, .Err, diagnostic)
		_ = command_write(output, .Err, "\n")
		return 1
	}
	return 0 if command_write(output, .Out, reply) else 1
}

// The object of one export reply. Its storage, with room for the preview marker,
// is reserved before anything is inserted: dc.set inserts the key and the value
// separately, and a refused growth of one would leave them unpaired.
// lifetime: the reply lives in `a`.
@(private = "file")
export_reply :: proc(printed: string, preview: bool, a: mem.Allocator) -> (dc.Value, bool) {
	files := dc.array_value(a)
	out := dc.object_value(a)
	fields := 3 if preview else 2
	if reserve(&files.items, 1) != nil || reserve(&out.keys, fields) != nil || reserve(&out.items, fields) != nil {
		return {}, false
	}
	if n, err := append(&files.items, dc.string_value(dc.SOURCE_FILE)); n != 1 || err != nil {
		return {}, false
	}
	dc.set(&out, "destination", dc.string_value(printed))
	dc.set(&out, "files", files)
	if len(out.keys) != 2 || len(out.items) != 2 {
		return {}, false
	}
	return out, true
}

@(private = "file")
decimal_value :: proc(n: i64, a: mem.Allocator) -> dc.Value {
	buf: [32]u8
	text := strconv.write_int(buf[:], n, 10)
	return dc.string_value(strings.clone(text, a))
}

@(private = "file")
number_value :: proc(n: i64, a: mem.Allocator) -> dc.Value {
	v := decimal_value(n, a)
	v.kind = .Number
	return v
}

// Signed or unsigned decimal with the historical parse diagnostics.
@(private = "file")
integer :: proc(text: string, signed: bool) -> (i64, string) {
	if len(text) == 0 {
		return 0, "cannot parse integer from empty string"
	}
	digits := text
	negative := false
	if text[0] == '+' || (signed && text[0] == '-') {
		negative = text[0] == '-'
		digits = text[1:]
	}
	if len(digits) == 0 {
		return 0, "invalid digit found in string"
	}
	n: i64
	for i in 0 ..< len(digits) {
		c := digits[i]
		if c < '0' || c > '9' {
			return 0, "invalid digit found in string"
		}
		d := i64(c - '0')
		if n > (max(i64) - d) / 10 {
			return 0, "number too large to fit in target type"
		}
		n = n * 10 + d
	}
	return -n if negative else n, ""
}

// Absolute form against the working directory. Empty and dot parts collapse
// and a parent reference is refused.
definition_cli_path :: proc(cwd, path: string, a: mem.Allocator) -> (string, bool) {
	_, clean, ok := definition_cli_paths(cwd, path, a)
	return clean, ok
}

// Both absolute forms of path: `spelled` keeps the caller's spelling below the
// working directory, `clean` is definition_cli_path. lifetime: each borrows
// from path or lives in `a`.
@(private)
definition_cli_paths :: proc(cwd, path: string, a: mem.Allocator) -> (spelled, clean: string, ok: bool) {
	if len(path) == 0 {
		return
	}
	full := path
	if path[0] != '/' {
		// Without a working directory a relative path would start at the root.
		if len(cwd) == 0 || cwd[0] != '/' {
			return
		}
		joined, err := strings.concatenate({cwd, "/", path}, a)
		if err != nil || len(joined) != len(cwd) + 1 + len(path) {
			return
		}
		full = joined
	}
	// A builder without its first buffer would grow from another allocator.
	b, build_error := strings.builder_make(a)
	if build_error != nil {
		return
	}
	rest := full
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." {
			continue
		}
		if part == ".." || len(part) > 255 || strings.index_byte(part, 0) >= 0 {
			return
		}
		// A write that got no memory would name a different, shorter path.
		if strings.write_byte(&b, '/') != 1 || strings.write_string(&b, part) != len(part) {
			return
		}
	}
	out := strings.to_string(b)
	return full, out, len(out) > 1 && len(out) <= CATALOG_PATH_MAX
}

@(private = "file")
working_directory :: proc(a: mem.Allocator) -> (string, bool) {
	buf: [CATALOG_PATH_MAX]u8
	if posix.getcwd(raw_data(buf[:]), len(buf)) == nil {
		return "", false
	}
	cwd, err := strings.clone_from_cstring(cstring(raw_data(buf[:])), a)
	return cwd, err == nil && len(cwd) > 0
}

// A bounded regular local file without any link on its way.
@(private = "file")
read_file :: proc(path: string, a: mem.Allocator) -> (data: string, ok: bool) {
	cwd := working_directory(a) or_return
	full := definition_cli_path(cwd, path, a) or_return
	top := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
	if top < 0 {
		return "", false
	}
	defer _ = posix.close(posix.FD(top))
	bytes, err := catalog.read_input_file(top, full[1:], nil, a)
	return string(bytes), err == .None
}

@(private)
is_catalog_directory :: proc(root: catalog.Verified_Root, st: posix.stat_t) -> bool {
	device, inode := u64(st.st_dev), u64(st.st_ino)
	return (device == root.device && inode == root.inode) || (device == root.config_device && inode == root.config_inode)
}

// A whole NUL terminated copy of one name, or nothing.
@(private = "file")
copied_name :: proc(text: string, a: mem.Allocator) -> (cstring, bool) {
	out, err := strings.clone_to_cstring(text, a)
	if err != nil || out == nil || len(out) != len(text) {
		return nil, false
	}
	return out, true
}

// Open one existing directory below the root without following links. A
// catalog directory anywhere on the way is refused.
@(private = "file")
open_parent :: proc(root: catalog.Verified_Root, path: string, a: mem.Allocator) -> (fd: i32, ok: bool) {
	fd = i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
	if fd < 0 {
		return -1, false
	}
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == "" {
			continue
		}
		c_part, copied := copied_name(part, a)
		if !copied {
			_ = posix.close(posix.FD(fd))
			return -1, false
		}
		next := i32(posix.openat(posix.FD(fd), c_part, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		_ = posix.close(posix.FD(fd))
		fd = next
		st: posix.stat_t
		if fd < 0 || posix.fstat(posix.FD(fd), &st) != .OK || is_catalog_directory(root, st) {
			if fd >= 0 {
				_ = posix.close(posix.FD(fd))
			}
			return -1, false
		}
	}
	return fd, true
}

// The only entry an export replaces is the one regular file it writes.
@(private = "file")
replaceable :: proc(dir: i32) -> bool {
	copy_fd := posix.openat(posix.FD(dir), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
	if copy_fd < 0 {
		return false
	}
	handle := posix.fdopendir(copy_fd)
	if handle == nil {
		_ = posix.close(copy_fd)
		return false
	}
	defer posix.closedir(handle)
	for {
		entry := posix.readdir(handle)
		if entry == nil {
			return true
		}
		name := cstring(rawptr(&entry.d_name[0]))
		if name == "." || name == ".." {
			continue
		}
		st: posix.stat_t
		if string(name) != dc.SOURCE_FILE || posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) != .OK || !posix.S_ISREG(st.st_mode) {
			return false
		}
	}
}

// Removes the previous bundle that an exchange moved into the private directory:
// only the directory that was checked, and in it only the document that was
// checked. Anything else stays.
@(private = "file")
dispose_previous :: proc(holder: i32, previous, document: New_File, name: cstring, files: File_Write) {
	old := i32(posix.openat(posix.FD(holder), BUNDLE_STAGE, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if old < 0 {
		return
	}
	defer _ = posix.close(posix.FD(old))
	st: posix.stat_t
	if posix.fstat(posix.FD(old), &st) != .OK || u64(st.st_dev) != previous.device || u64(st.st_ino) != previous.inode {
		return
	}
	_ = remove_new_file(old, name, document, files)
	// Removing a directory fails while it holds anything.
	if still_at(holder, BUNDLE_STAGE, previous) {
		_ = posix.unlinkat(posix.FD(holder), BUNDLE_STAGE, {.REMOVEDIR})
	}
}

// Stage a complete bundle in a private sibling directory and publish it in one
// rename. With overwrite the two directories are exchanged, so the destination
// never disappears. The diagnostic is empty on success.
@(private)
publish_export :: proc(
	root: catalog.Verified_Root,
	destination, source: string,
	overwrite, dry_run: bool,
	a: mem.Allocator,
	files := File_Write{},
) -> string {
	slash := strings.last_index_byte(destination, '/')
	// A lost or malformed destination has no parent and name to slice.
	if slash < 0 || destination[0] != '/' || slash == len(destination) - 1 {
		return "invalid export destination"
	}
	leaf, copied := copied_name(destination[slash + 1:], a)
	if !copied {
		return "export filesystem error: out of memory"
	}
	name: cstring = dc.SOURCE_FILE
	parent, opened := open_parent(root, destination[:slash], a)
	if !opened {
		return "invalid export destination"
	}
	defer _ = posix.close(posix.FD(parent))
	st: posix.stat_t
	exists := posix.fstatat(posix.FD(parent), leaf, &st, {.SYMLINK_NOFOLLOW}) == .OK
	// The bundle that may be exchanged away, as it was checked.
	previous, document: New_File
	if exists {
		if !overwrite {
			return "export filesystem error: destination already exists"
		}
		existing := i32(posix.openat(posix.FD(parent), leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		if existing < 0 {
			return "unsafe export overwrite target"
		}
		defer _ = posix.close(posix.FD(existing))
		current: posix.stat_t
		if posix.fstat(posix.FD(existing), &current) != .OK || is_catalog_directory(root, current) || !replaceable(existing) {
			return "unsafe export overwrite target"
		}
		previous = {owned = true, device = u64(current.st_dev), inode = u64(current.st_ino)}
		held: posix.stat_t
		if posix.fstatat(posix.FD(existing), name, &held, {.SYMLINK_NOFOLLOW}) == .OK {
			document = {owned = true, device = u64(held.st_dev), inode = u64(held.st_ino)}
		}
	}
	if dry_run {
		return ""
	}
	holder, holding := private_dir_open(parent, EXPORT_STAGE_PREFIX, files)
	if !holding {
		return "export filesystem error: cannot create staging directory"
	}
	published := false
	if posix.mkdirat(posix.FD(holder.fd), BUNDLE_STAGE, {.IRUSR, .IWUSR, .IXUSR}) == .OK {
		staged := i32(posix.openat(posix.FD(holder.fd), BUNDLE_STAGE, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		made: posix.stat_t
		if staged >= 0 && posix.fstat(posix.FD(staged), &made) == .OK {
			bundle := New_File{owned = true, device = u64(made.st_dev), inode = u64(made.st_ino)}
			file, complete := create_new_file(staged, name, transmute([]u8)source, files)
			if complete && posix.fsync(posix.FD(staged)) == .OK {
				if files.publish != nil {
					files.publish(files.data, holder.fd, BUNDLE_STAGE)
				}
				if still_at(holder.fd, BUNDLE_STAGE, bundle) && still_at(staged, name, file) {
					flag: u32 = RENAME_SWAP_FLAG if exists else RENAME_EXCL_FLAG
					published = dc_renameatx(holder.fd, BUNDLE_STAGE, parent, leaf, flag) == 0
				}
			}
			if !published {
				_ = remove_new_file(staged, name, file, files)
				if still_at(holder.fd, BUNDLE_STAGE, bundle) {
					_ = posix.unlinkat(posix.FD(holder.fd), BUNDLE_STAGE, {.REMOVEDIR})
				}
			}
		}
		if staged >= 0 {
			_ = posix.close(posix.FD(staged))
		}
	}
	if published && exists {
		dispose_previous(holder.fd, previous, document, name, files)
	}
	if !private_dir_close(&holder, files) {
		what := "previous bundle" if published else "export staging"
		report_left(what, destination[:slash], &holder)
	}
	if !published {
		return "export filesystem error: publication failed"
	}
	if posix.fsync(posix.FD(parent)) != .OK {
		return "the complete export was published, but its parent sync failed"
	}
	return ""
}

@(private = "file")
content :: proc(s: ^Session, id: string, sequence: i64) -> (string, catalog.Digest, catalog.Error) {
	bytes, digest, err := catalog.definition_content(s.owner, s.caller, id, sequence, s.a)
	return string(bytes), digest, err
}

// A listed or owned version named by its canonical decimal ID.
@(private = "file")
selected :: proc(history: ^catalog.Definition_CLI_History, id, text: string, scope: dc.Scope) -> (i64, bool) {
	sequence, valid := dc.parse_version(text)
	if !valid {
		return 0, false
	}
	if _, found := dc.find(history.rows[:], id, sequence, scope); !found {
		return 0, false
	}
	return sequence, true
}

// Both CLI and terminal comparison construct the same canonical document.
// The value borrows source, so a scoped caller releases source after use.
@(private)
Version_Document :: struct {
	value: dc.Value,
	source: []u8,
	decoded: bool,
}

@(private)
read_version_document :: proc(owner: ^catalog.Owner, caller: catalog.Caller, id: string, sequence: i64,
	a: mem.Allocator, authored := false, read: Listed_Content = catalog.definition_content) -> (Version_Document, catalog.Error) {
	source, _, err := read(owner, caller, id, sequence, a)
	if err != .None {return {}, err}
	result := Version_Document{source = source}
	if authored {
		result.value, result.decoded = dc.authored_view(string(source), a)
	} else {
		result.value, result.decoded = dc.document(string(source), a)
	}
	return result, .None
}

@(private = "file")
load_document :: proc(s: ^Session, id: string, sequence: i64, authored := false) -> (value: dc.Value, code: int) {
	document, err := read_version_document(s.owner, s.caller, id, sequence, s.a, authored)
	if err != .None {return {}, storage_fail(err, id)}
	if !document.decoded {return {}, fail("unsupported definition source")}
	// The CLI retains the source in its request arena until printing ends.
	return document.value, 0
}

@(private = "file")
version_value :: proc(version: i64, a: mem.Allocator) -> dc.Value {
	out := dc.object_value(a)
	dc.set(&out, "version", decimal_value(version, a))
	return out
}

@(private = "file")
run_versions :: proc(s: ^Session, command: dc.Command, history: ^catalog.Definition_CLI_History) -> int {
	id := command.operands[0]
	if command.action == .Versions {
		before: i64
		if .Before_Snapshot in command.given {
			cursor := command.values[.Before_Snapshot]
			if cursor == "" || strings.index_byte(cursor, '/') >= 0 || strings.index_byte(cursor, '\\') >= 0 || strings.contains(cursor, "..") {
				return fail("invalid snapshot cursor '", cursor, "'")
			}
			found: bool
			before, found = selected(history, id, cursor, .Listed)
			if !found {
				_ = fail("SNAPSHOT_NOT_FOUND: unknown snapshot cursor '", cursor, "'")
				return 2
			}
		}
		sequences := make([]i64, command.limit, s.a)
		count, _ := dc.page(history.rows[:], id, before, sequences)
		rows := dc.array_value(s.a)
		for sequence in sequences[:count] {
			row := dc.object_value(s.a)
			dc.set(&row, "id", decimal_value(sequence, s.a))
			dc.set(&row, "snapshotId", decimal_value(sequence, s.a))
			dc.set(&row, "current", dc.bool_value(sequence == history.cursor))
			append(&rows.items, row)
		}
		return definition_cli_print(command,rows, s.a)
	}
	if command.action == .Version_Restore && .Yes not_in command.given {
		return fail("restore requires --yes")
	}
	first, found := selected(history, id, command.operands[1], .Listed)
	if command.action != .Version_Restore && !found {
		return fail("unknown version '", command.operands[1], "'")
	}
	#partial switch command.action {
	case .Version_Show:
		document, code := load_document(s, id, first)
		if code != 0 {
			return code
		}
		out := dc.object_value(s.a)
		dc.set(&out, "id", decimal_value(first, s.a))
		dc.set(&out, "snapshotId", decimal_value(first, s.a))
		dc.set(&out, "document", document)
		return definition_cli_print(command,out, s.a)
	case .Version_Diff:
		second, second_found := selected(history, id, command.operands[2], .Listed)
		if !second_found {
			return fail("unknown version '", command.operands[2], "'")
		}
		left, left_code := load_document(s, id, first)
		if left_code != 0 {
			return left_code
		}
		right, right_code := load_document(s, id, second)
		if right_code != 0 {
			return right_code
		}
		out := dc.object_value(s.a)
		dc.set(&out, "from", decimal_value(first, s.a))
		dc.set(&out, "to", decimal_value(second, s.a))
		dc.set(&out, "equal", dc.bool_value(dc.equal(left, right)))
		return definition_cli_print(command,out, s.a)
	}
	// Nested restore. Ownership is checked before the version lookup.
	current, _, current_error := content(s, id, history.cursor)
	if current_error != .None {
		return storage_fail(current_error, id)
	}
	request := catalog.Publish_Request{
		id = id, operation = "version-restore", input = command.operands[1],
		version = history.cursor, revision = history.revision,
		bytes = transmute([]u8)current,
		reason = VERSION_RESTORE_REASON, actor = DEFAULT_ACTOR,
	}
	_, ownership_error := catalog.preview_publication(s.owner, s.caller, request, s.a)
	if ownership_error != .None {
		return storage_fail(ownership_error, id)
	}
	if !found {
		return fail("unknown version '", command.operands[1], "'")
	}
	source, _, source_error := content(s, id, first)
	if source_error != .None {
		return storage_fail(source_error, id)
	}
	request.bytes = transmute([]u8)source
	crypto.rand_bytes(request.request[:])
	result, err := catalog.publish_definition_cli(s.owner, s.caller, request, s.a)
	if err != .None {
		return storage_fail(err, id)
	}
	digest: [64]u8
	out := dc.object_value(s.a)
	dc.set(&out, "id", dc.string_value(id))
	dc.set(&out, "workflow_id", dc.string_value(id))
	dc.set(&out, "revision", number_value(result.revision, s.a))
	dc.set(&out, "digest", dc.string_value(hex_digest(digest[:], result.digest)))
	dc.set(&out, "version", decimal_value(result.version, s.a))
	return definition_cli_print(command,out, s.a)
}

@(private = "file")
run_definition :: proc(s: ^Session, command: dc.Command, history: ^catalog.Definition_CLI_History, request_key: catalog.Request_ID) -> int {
	id := command.operands[0]
	writes := command.action == .Update || command.action == .Restore || command.action == .Import
	dry_run := .Dry_Run in command.given

	// The newest content is the catalog source of this local store.
	current, _, current_error := content(s, id, history.cursor)
	if current_error != .None {
		return storage_fail(current_error, id)
	}
	request := catalog.Publish_Request{
		id = id,
		version = history.cursor, revision = history.revision,
		request = request_key,
		bytes = transmute([]u8)current,
		actor = DEFAULT_ACTOR, reason = DEFAULT_REASON,
	}
	if .Actor in command.given {
		request.actor = command.values[.Actor]
	}
	if .Reason in command.given {
		request.reason = command.values[.Reason]
	}
	request.actor_kind = command.values[.Actor_Kind]
	request.evidence = command.values[.Evidence]
	if writes {
		if _, err := catalog.preview_publication(s.owner, s.caller, request, s.a); err == .Reserved {
			return storage_fail(err, id)
		}
		if strings.trim_space(request.actor) == "" {
			return fail("InvalidInput")
		}
	}
	if .Expected_Revision in command.given {
		revision, diagnostic := integer(command.values[.Expected_Revision], true)
		if diagnostic != "" {
			return fail(diagnostic)
		}
		if dry_run && revision != history.revision {
			return fail("definition revision conflict")
		}
		request.revision, request.named_revision = revision, true
	}
	if .History_Retention in command.given {
		keep, diagnostic := integer(command.values[.History_Retention], false)
		if diagnostic != "" {
			return fail(diagnostic)
		}
		request.keep, request.has_keep = int(keep), true
	}
	if .Expected_Version in command.given {
		// Text that is no version ID can never match the current one.
		version, valid := dc.parse_version(command.values[.Expected_Version])
		request.version, request.named_version = version if valid else -1, true
	}
	stale := request.version != history.cursor

	#partial switch command.action {
	case .History:
		limit := i64(max(i64))
		if .Limit in command.given {
			value, diagnostic := integer(command.values[.Limit], false)
			if diagnostic != "" {
				return fail(diagnostic)
			}
			limit = value
		}
		sequences := make([]i64, len(history.rows), s.a)
		count, _ := dc.page(history.rows[:], id, 0, sequences)
		versions := dc.array_value(s.a)
		for sequence, i in sequences[:count] {
			if i64(i) >= limit {
				break
			}
			append(&versions.items, decimal_value(sequence, s.a))
		}
		out := dc.object_value(s.a)
		dc.set(&out, "current", decimal_value(history.cursor, s.a))
		dc.set(&out, "versions", versions)
		return definition_cli_print(command,out, s.a)
	case .Show:
		sequence := history.cursor
		if .Version in command.given {
			found: bool
			sequence, found = selected(history, id, command.values[.Version], .Owned)
			if !found {
				return fail("NotFound")
			}
		}
		value, code := load_document(s, id, sequence, .Authored in command.given)
		if code != 0 {
			return code
		}
		if .Field in command.given {
			field, found := dc.pointer(value, command.values[.Field], s.a)
			if !found {
				return fail("field not found: ", command.values[.Field])
			}
			value = field
		}
		return definition_cli_print(command,value, s.a)
	case .Diff:
		to_source := false
		if .To_Source in command.given {
			switch command.values[.To_Source] {
			case "true":
				to_source = true
			case "false":
			case:
				return fail("--to-source must be true or false")
			}
		}
		sides := [2]i64{history.cursor, history.cursor}
		options := [2]dc.Option{.From, .To}
		for option, i in options {
			if option in command.given && !(option == .To && to_source) {
				sequence, found := selected(history, id, command.values[option], .Owned)
				if !found {
					return fail("NotFound")
				}
				sides[i] = sequence
			}
		}
		before, before_code := load_document(s, id, sides[0])
		if before_code != 0 {
			return before_code
		}
		after, after_code := load_document(s, id, sides[1])
		if after_code != 0 {
			return after_code
		}
		return definition_cli_print(command,dc.diff(before, after, s.a), s.a)
	case .Export:
		target := ""
		if .To in command.given {
			target = command.values[.To]
		} else if .File in command.given {
			target = command.values[.File]
		} else {
			return fail("export destination is required")
		}
		sequence := history.cursor
		if .Version in command.given {
			found: bool
			sequence, found = selected(history, id, command.values[.Version], .Listed)
			if !found {
				return fail("definition revision unavailable: NotFound")
			}
		}
		source, _, err := content(s, id, sequence)
		if err != .None {
			return storage_fail(err, id)
		}
		cwd, have_cwd := working_directory(s.a)
		if !have_cwd {
			return fail("invalid export destination")
		}
		return export_command(s.root, cwd, target, source, .Overwrite in command.given, command, s.a)
	}

	// Publications. An explicit request is replayed before anything is rebuilt.
	force := .Force in command.given
	imported := ""
	#partial switch command.action {
	case .Update:
		request.operation = "update"
		if .File in command.given || .From_File in command.given {
			path := command.values[.File] if .File in command.given else command.values[.From_File]
			text, ok := read_file(path, s.a)
			if !ok {
				return fail("cannot read input file")
			}
			request.input = text
		} else if .Patch in command.given {
			request.input = command.values[.Patch]
		} else {
			return fail("patch or file is required")
		}
	case .Restore:
		request.operation = "restore"
		if .Version not_in command.given {
			return fail("version is required")
		}
		request.input = command.values[.Version]
	case .Import:
		request.operation = "import-force" if force else "import-check"
		if .From_File in command.given {
			data, ok := read_file(command.values[.From_File], s.a)
			if !ok {
				return fail("cannot read input file")
			}
			source, valid := dc.archive_source(data, s.a)
			if !valid {
				return fail("invalid or unsupported version 1 definition")
			}
			imported = source
			request.input = source
		}
	}
	outcome :: proc(command: dc.Command, label: string, version: i64, a: mem.Allocator) -> int {
		out := version_value(version, a)
		if command.action == .Import {
			dc.set(&out, "outcome", dc.string_value(label))
		}
		return definition_cli_print(command,out, a)
	}
	publishes := command.action != .Import || force
	if publishes && !dry_run && .Request_Id in command.given {
		replay, found, err := catalog.replay_definition_publication(s.owner, s.caller, request, s.a)
		if err != .None {
			return storage_fail(err, id)
		}
		if found {
			return outcome(command, "ForceUpdated", replay.version, s.a)
		}
	}

	#partial switch command.action {
	case .Update:
		operations, diagnostic := dc.parse_patch(request.input, s.a)
		if diagnostic != "" {
			return fail(diagnostic)
		}
		if stale {
			return fail("Conflict")
		}
		view, ok := dc.authored_view(current, s.a)
		if !ok || !dc.apply_patch(&view, operations, s.a) {
			return fail("InvalidInput")
		}
		source, kept := dc.source_from_view(view, current, s.a)
		if !kept {
			return fail("InvalidInput")
		}
		request.bytes = transmute([]u8)source
	case .Restore:
		if stale {
			return fail("Conflict")
		}
		sequence, found := selected(history, id, request.input, .Owned)
		if !found {
			return fail("NotFound")
		}
		source, _, err := content(s, id, sequence)
		if err != .None {
			return storage_fail(err, id)
		}
		request.bytes = transmute([]u8)source
	case .Import:
		if .From_File in command.given {
			request.bytes = transmute([]u8)imported
		}
		if force && stale {
			return fail("Conflict")
		}
		if !force {
			// Admission and ownership only. A check never changes the definition.
			check := request
			check.version, check.revision = history.cursor, history.revision
			if _, err := catalog.preview_publication(s.owner, s.caller, check, s.a); err != .None {
				return storage_fail(err, id)
			}
			label := "Unchanged" if string(check.bytes) == current else "Differs"
			return outcome(command, label, history.cursor, s.a)
		}
	}
	result: catalog.Publish_Result
	err: catalog.Error
	if dry_run {
		result, err = catalog.preview_publication(s.owner, s.caller, request, s.a)
	} else {
		result, err = catalog.publish_definition_cli(s.owner, s.caller, request, s.a)
	}
	if err != .None {
		return storage_fail(err, id)
	}
	return outcome(command, "ForceUpdated", result.version, s.a)
}

// args start at the word after `workflow` and passed lifecycle_selected.
definition_cli_main :: proc(args: []string) -> int {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return fail("Out_Of_Memory")
	}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	command: dc.Command
	diagnostic: string
	switch args[0] {
	case "definition":
		command, diagnostic = dc.parse_definition(args[1], args[2:], a)
	case "versions", "restore":
		command, diagnostic = dc.parse_versions(args[0], args[1:], a)
		if args[0] == "restore" {
			if message, removed := workflowcli.removed_flag_diagnostic(args[1:], a); removed {
				diagnostic = message
			}
		}
	case "version":
		command, diagnostic = dc.parse_versions(args[1], args[2:], a)
	case:
		diagnostic = "unsupported workflow command"
	}
	// A malformed request key is refused before any storage is opened.
	key: catalog.Request_ID
	if diagnostic == "" && .Request_Id in command.given {
		valid: bool
		key, valid = catalog.cli_key(command.values[.Request_Id])
		if !valid {
			diagnostic = "invalid request id"
		}
	}
	if diagnostic != "" {
		_ = fail(diagnostic)
		return 2
	}
	if .Request_Id not_in command.given {
		crypto.rand_bytes(key[:])
	}

	root, valid_root := catalog_read_root()
	if !valid_root {
		return fail("catalog root unavailable")
	}
	defer catalog_close_root(root)
	owner, open_error := catalog.open(root, .Existing, context.allocator)
	if open_error != .None {
		return catalog_exit(open_error)
	}
	defer _ = catalog.close(&owner)
	session := Session{owner = &owner, root = root, caller = {principal = "local", read = true, source = true, author = true}, a = a}

	id := command.operands[0]
	history, history_error := catalog.definition_cli_history(session.owner, session.caller, id, a)
	if history_error != .None {
		return storage_fail(history_error, id)
	}
	defer catalog.release_definition_cli_history(&history)
	#partial switch command.action {
	case .Versions, .Version_Show, .Version_Diff, .Version_Restore:
		return run_versions(&session, command, &history)
	}
	return run_definition(&session, command, &history, key)
}

// The history operations for inspection borrow one already-open read owner.
@(private)
Listed_History :: proc(o: ^catalog.Owner, caller: catalog.Caller, id: string, a: mem.Allocator) -> (catalog.Definition_CLI_History, catalog.Error)

@(private)
Listed_Content :: proc(o: ^catalog.Owner, caller: catalog.Caller, id: string, sequence: i64, a: mem.Allocator) -> ([]u8, catalog.Digest, catalog.Error)

@(private)
INSPECTION_HISTORY_CALLER :: catalog.Caller{principal = "local", read = true, source = true}

@(private)
inspection_history :: proc(owner: ^catalog.Owner, id: string, a: mem.Allocator, read: Listed_History = catalog.definition_cli_history) -> (catalog.Definition_CLI_History, catalog.Error) {
	return read(owner, INSPECTION_HISTORY_CALLER, id, a)
}

@(private)
inspection_versions :: proc(history: ^catalog.Definition_CLI_History, id: string, before: i64, out: []i64) -> (int, bool) {
	if before != 0 {
		buf: [32]u8
		if _, ok := selected(history, id, strconv.write_int(buf[:], before, 10), .Listed); !ok {return 0, false}
	}
	return dc.page(history.rows[:], id, before, out)
}

@(private)
inspection_compare :: proc(owner: ^catalog.Owner, history: ^catalog.Definition_CLI_History, id: string,
	first, second: i64, a: mem.Allocator, read: Listed_Content = catalog.definition_content) -> (bool, catalog.Error) {
	left_id: [32]u8
	right_id: [32]u8
	if _, ok := selected(history, id, strconv.write_int(left_id[:], first, 10), .Listed); !ok {return false, .Missing}
	if _, ok := selected(history, id, strconv.write_int(right_id[:], second, 10), .Listed); !ok {return false, .Missing}
	left, le := read_version_document(owner, INSPECTION_HISTORY_CALLER, id, first, a, read = read)
	if le != .None {return false, le}
	defer release_inspection_source(left.source, a)
	if !left.decoded {return false, .Damaged_Snapshot}
	right, re := read_version_document(owner, INSPECTION_HISTORY_CALLER, id, second, a, read = read)
	if re != .None {return false, re}
	defer release_inspection_source(right.source, a)
	if !right.decoded {return false, .Damaged_Snapshot}
	return dc.equal(left.value, right.value), .None
}

@(private)
release_inspection_source :: proc(source: []u8, a: mem.Allocator) {
	if len(source) > 0 {mem.zero_explicit(raw_data(source), len(source))}
	delete(source, a)
}
