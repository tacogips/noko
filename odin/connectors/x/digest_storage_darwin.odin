package x

import "core:crypto"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:unicode"
import journal "../intentstore"
import soc "../soceffects"
import sqlitefile "../../sqlitefile"

@(private)
DIGEST_STATE_BYTES :: 1024 * 1024
@(private)
DIGEST_DATABASE_BYTES :: 16 * 1024 * 1024
@(private)
DIGEST_RESERVED :: ".noko-x-digest-"

@(private)
Digest_Storage :: struct {
	root: File_Root,
	target: State_Target,
	relative, grant, display: string,
}

@(private)
Digest_Identity :: struct #packed {device, inode: u64le}
@(private)
Digest_Image :: struct #packed {
	id: Digest_Identity, // a missing leaf has a zero identity and zero digest
	digest: soc.Digest,
}

@(private)
digest_identity :: proc(st: posix.stat_t) -> Digest_Identity {
	return {u64le(st.st_dev), u64le(st.st_ino)}
}

@(private)
digest_fd_identity :: proc(fd: posix.FD) -> (Digest_Identity, bool) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {return {}, false}
	return digest_identity(st), true
}

@(private)
digest_path_valid :: proc(path: string) -> bool {
	if len(path) == 0 || len(path) > 4096 || strings.contains(path, "\\") ||
	   strings.starts_with(path, "/") || strings.ends_with(path, "/") {
		return false
	}
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if len(part) == 0 || len(part) > 255 || part == "." || part == ".." || strings.starts_with(part, DIGEST_RESERVED) {
			return false
		}
		for c in part {if unicode.is_control(c) {return false}}
	}
	return true
}

@(private)
digest_under :: proc(root, value: string) -> (string, bool) {
	if !strings.starts_with(value, "/") {return value, digest_path_valid(value)}
	if len(value) <= len(root)+1 || !strings.starts_with(value, root) || value[len(root)] != '/' {return "", false}
	rel := value[len(root)+1:]
	return rel, digest_path_valid(rel)
}

@(private)
digest_setting_text :: proc(input: Digest_Input, private_settings: Digest_Settings, key: string) -> string {
	if value := digest_text(digest_field(input.config, "workflowInput"), key); value != "" {return value}
	if value := digest_text(input.config, key); value != "" {return value}
	switch key {
	case "stateBackend": return private_settings.backend
	case "stateFile": return private_settings.file
	case "stateStoreId": return private_settings.store
	case "stateScope": return private_settings.scope
	case "stateKey": return private_settings.key
	case "kvRoot": return private_settings.kv_root
	}
	return ""
}

@(private)
digest_label :: proc(s: string, limit: int) -> bool {
	if len(s) == 0 || len(s) > limit || strings.trim_space(s) != s {return false}
	for c in s {if unicode.is_control(c) {return false}}
	return true
}

@(private)
digest_alnum :: proc(c: u8) -> bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
}

@(private)
digest_storage :: proc(root: File_Root, target: State_Target, display: string,
                       a: mem.Allocator) -> (result: Digest_Storage, ok: bool) {
	if !strings.starts_with(root.path, "/") || !digest_path_valid(root.path[1:]) {return}
	result = {root = root, target = target, display = display}
	switch t in target {
	case State_File:
		if !digest_path_valid(t.path) {return {}, false}
		result.relative = t.path
		if result.display == "" {result.display = t.path}
	case KV_State:
		if len(t.store) == 0 || len(t.store) > 128 || !digest_alnum(t.store[0]) ||
		   !digest_label(t.scope, 512) || !digest_label(t.key, 1024) ||
		   t.root != "" && !digest_path_valid(t.root) {return {}, false}
		for c in transmute([]u8)t.store {
			if !digest_alnum(c) && c != '.' && c != '-' && c != '_' {return {}, false}
		}
		relative, err := strings.concatenate({t.root, "/" if t.root != "" else "", t.store, ".sqlite"}, a)
		if err != nil || !digest_path_valid(relative) {return {}, false}
		result.relative = relative
	case nil: return {}, false
	}
	grant, err := strings.concatenate({root.path, "/", result.relative}, a)
	if err != nil || len(grant) > 4096 {return {}, false}
	result.grant = grant
	return result, true
}

@(private)
digest_resolve_storage :: proc(root: File_Root, input: Digest_Input, settings: Digest_Settings,
                               a: mem.Allocator) -> (result: Digest_Storage, ok: bool) {
	backend := digest_setting_text(input, settings, "stateBackend")
	switch backend {
	case "", "file":
		file := digest_setting_text(input, settings, "stateFile")
		if file == "" {file = "x-digest/state.json"}
		rel := digest_under(root.path, file) or_return
		return digest_storage(root, State_File{rel}, file, a)
	case "kv":
		kv := KV_State{
			root = digest_setting_text(input, settings, "kvRoot"),
			store = digest_setting_text(input, settings, "stateStoreId"),
			scope = digest_setting_text(input, settings, "stateScope"),
			key = digest_setting_text(input, settings, "stateKey"),
		}
		if kv.root == "" {kv.root = "kv"}
		if kv.root == root.path {kv.root = ""} else {kv.root = digest_under(root.path, kv.root) or_return}
		if kv.store == "" {kv.store = "x-digest"}
		if kv.scope == "" {kv.scope = digest_text(input.config, "workflowId")}
		if kv.key == "" {kv.key = "digest-state"}
		return digest_storage(root, kv, "", a)
	}
	return {}, false
}

@(private)
digest_storage_fields :: proc(b: ^Buffer, storage: Digest_Storage) {
	switch t in storage.target {
	case State_File:
		digest_string(b, "stateBackend", "file")
		put(b, ",")
		digest_string(b, "stateFile", storage.display)
	case KV_State:
		put(b, `"stateBackend":"kv","stateFile":"",`)
		digest_string(b, "stateStoreId", t.store)
		put(b, ",")
		digest_string(b, "stateScope", t.scope)
		put(b, ",")
		digest_string(b, "stateKey", t.key)
		put(b, ",")
		digest_string(b, "stateStorePath", storage.grant)
	case nil: b.failed = true
	}
}

@(private)
Digest_Parent :: struct {fd: posix.FD, leaf: [256]u8, id: Digest_Identity}

@(private)
Digest_Disk_Result :: enum {Unsafe, Missing, Found}

@(private)
digest_parent :: proc(root: posix.FD, relative: string, create: bool) -> (Digest_Parent, Digest_Disk_Result) {
	if !journal.private_directory(root) {return {}, .Unsafe}
	// Open an independent description, even for a root-level leaf.
	dir := posix.openat(root, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return {}, .Unsafe}
	published := false
	defer if !published {posix.close(dir)}
	rest := relative
	for slash := strings.index_byte(rest, '/'); slash >= 0; slash = strings.index_byte(rest, '/') {
		name: [256]u8
		copy(name[:], rest[:slash])
		leaf := cstring(&name[0])
		next := posix.openat(dir, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if next < 0 && posix.errno() == .ENOENT {
			if !create {return {}, .Missing}
			if posix.mkdirat(dir, leaf, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {
				return {}, .Unsafe
			}
			if posix.fsync(dir) != .OK {return {}, .Unsafe}
			next = posix.openat(dir, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		}
		if next < 0 {return {}, .Unsafe}
		closed := posix.close(dir) == .OK
		dir = next
		if !closed || !journal.private_directory(dir) {return {}, .Unsafe}
		rest = rest[slash+1:]
	}
	id, identified := digest_fd_identity(dir)
	if !identified {return {}, .Unsafe}
	parent := Digest_Parent{fd = dir, id = id}
	copy(parent.leaf[:], rest)
	published = true
	return parent, .Found
}

@(private)
digest_sidecars_absent :: proc(parent: ^Digest_Parent) -> bool {
	leaf := string(cstring(&parent.leaf[0]))
	for suffix in ([?]string{"-wal", "-shm", "-journal"}) {
		name: [256]u8
		if len(leaf) + len(suffix) >= len(name) {return false}
		copy(name[:], leaf)
		copy(name[len(leaf):], suffix)
		st: posix.stat_t
		if posix.fstatat(parent.fd, cstring(&name[0]), &st, {.SYMLINK_NOFOLLOW}) == .OK ||
		   posix.errno() != .ENOENT {return false}
	}
	return true
}

@(private)
digest_same_stat :: proc(a, b: posix.stat_t) -> bool {
	return digest_identity(a) == digest_identity(b) && a.st_size == b.st_size &&
	       a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim && a.st_mode == b.st_mode &&
	       a.st_nlink == b.st_nlink && a.st_uid == b.st_uid
}

@(private)
digest_read_image :: proc(parent: ^Digest_Parent, kv: bool, limit: int, a: mem.Allocator,
                          sync: bool = false) -> (Digest_Image, []u8, Digest_Disk_Result) {
	name := cstring(&parent.leaf[0])
	at_path: posix.stat_t
	admitted: sqlitefile.Leaf
	if kv {
		if !digest_sidecars_absent(parent) {return {}, nil, .Unsafe}
		admission: sqlitefile.Admission
		admitted, admission = sqlitefile.admit(parent.fd, name, false)
		if admission == .Absent {return {}, nil, .Missing}
		if admission != .Admitted {return {}, nil, .Unsafe}
	}
	if posix.fstatat(parent.fd, name, &at_path, {.SYMLINK_NOFOLLOW}) != .OK {
		if posix.errno() == .ENOENT && !kv {return {}, nil, .Missing}
		return {}, nil, .Unsafe
	}
	if !sqlitefile.private_file(at_path) || at_path.st_size <= 0 || i64(at_path.st_size) > i64(limit) ||
	   kv && (admitted.device != u64(at_path.st_dev) || admitted.inode != u64(at_path.st_ino)) {
		return {}, nil, .Unsafe
	}
	fd := posix.openat(parent.fd, name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {return {}, nil, .Unsafe}
	closed := false
	defer if !closed {posix.close(fd)}
	opened, final: posix.stat_t
	if !journal.private_input_stat(fd, &opened) || !digest_same_stat(opened, at_path) {return {}, nil, .Unsafe}
	bytes, err := make([]u8, int(opened.st_size), a)
	if err != nil || !journal.read_open(fd, bytes) ||
	   !journal.private_input_stat(fd, &final) || !digest_same_stat(opened, final) ||
	   posix.fstatat(parent.fd, name, &at_path, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !digest_same_stat(final, at_path) || kv && !digest_sidecars_absent(parent) ||
	   sync && !journal.sync_payload(fd) {return {}, nil, .Unsafe}
	close_status := posix.close(fd)
	closed = true
	if close_status != .OK {return {}, nil, .Unsafe}
	return {digest_identity(final), digest_sha(string(bytes))}, bytes, .Found
}

@(private)
digest_nonce_name :: proc(prefix: string, nonce: []u8) -> [128]u8 {
	name: [128]u8
	start := copy(name[:], prefix)
	hex := "0123456789abcdef"
	for value, i in nonce {
		name[start + 2*i] = hex[value >> 4]
		name[start + 2*i + 1] = hex[value & 15]
	}
	return name
}

@(private)
Digest_Stage :: struct {name: [128]u8, id: Digest_Identity}

@(private)
digest_stage :: proc(parent: ^Digest_Parent, bytes: string) -> (Digest_Stage, bool) {
	nonce: soc.Intent_ID
	crypto.rand_bytes(nonce[:])
	stage := Digest_Stage{name = digest_nonce_name(DIGEST_RESERVED + "stage-", nonce[:])}
	name := cstring(&stage.name[0])
	fd := posix.openat(parent.fd, name, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return {}, false}
	st: posix.stat_t
	identified := posix.fstat(fd, &st) == .OK
	stage.id = digest_identity(st)
	valid := identified && posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK &&
	         journal.write_all(fd, transmute([]u8)bytes) &&
	         journal.private_input_stat(fd, &st) && journal.sync_payload(fd)
	closed := posix.close(fd) == .OK
	if !valid || !closed {
		digest_unstage(parent.fd, &stage)
		return {}, false
	}
	return stage, true
}

@(private)
digest_unstage :: proc(dir: posix.FD, stage: ^Digest_Stage) -> bool {
	name := cstring(&stage.name[0])
	st: posix.stat_t
	if posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {return posix.errno() == .ENOENT}
	if digest_identity(st) != stage.id {return false}
	return posix.unlinkat(dir, name, {}) == .OK
}

// Resolve the target and exact lexical backing grant for host policy
// matching. The result borrows input/settings and caller-arena strings. It
// conveys no authority and never opens a descriptor.
digest_state_target :: proc(root: string, input: Digest_Input, settings: Digest_Settings,
                            a: mem.Allocator) -> (State_Target, string, bool) {
	if input.action != .Read_State && input.action != .Persist_State {return nil, "", false}
	target, ok := digest_resolve_storage({root, -1}, input, settings, a)
	if !ok {return nil, "", false}
	return target.target, target.grant, true
}
