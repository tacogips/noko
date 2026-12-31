package main

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"

// The pin caps the combined uncompressed trace products at 128 MiB.
TRACE_BYTES_LIMIT :: 128 * 1024 * 1024
DIRECTORY_MODE :: os.Permissions{.Read_User, .Write_User, .Execute_User}
FILE_MODE :: os.Permissions{.Read_User, .Write_User}

Product :: struct {
	path: string,
	bytes: int,
	sha256: string,
}
Manifest :: struct {
	schema: int,
	module: string,
	model: string,
	named: []Product,
	random: []Product,
}

// One call publishes one directory. The coordinator joins the two scoped
// manifests only after the enclosing group has successfully exited.
record_corpus :: proc(paths: []string, root, scope: string) -> bool {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	inventory, valid := identify_inventory(paths, a)
	if !valid do return false
	base, root_ok := corpus_base(root, a)
	if !root_ok do return false
	parent := scope
	if parent == "" {
		parent = private_directory(base, "run.*", a) or_return
	} else if !valid_scope(parent, base, a) {
		return failure("FLOWPROOF_CORPUS_DIR must be a private nonce directory directly under %q", base)
	}

	retained := false
	defer if scope == "" && !retained do remove_owned(parent)

	final := join_checked({parent, inventory.model.name}, a) or_return
	if !absent(final, a) do return false
	stage := private_directory(parent, ".pending.*", a) or_return
	defer if !retained do remove_owned(stage)

	named := join_checked({stage, "named"}, a) or_return
	random := join_checked({stage, "random"}, a) or_return
	for dir in ([2]string{named, random}) {
		if err := os.make_directory(dir, DIRECTORY_MODE); err != nil {
			return failure("cannot create %q: %v", dir, err)
		}
	}

	named_products: [MAX_DIRECTED]Product
	random_products: [RANDOM_COUNT]Product
	budget := TRACE_BYTES_LIMIT
	for run, i in inventory.model.runs {
		product, copied := record_trace(inventory.named[i], stage, "named", inventory.model, run, &budget, a)
		if !copied do return false
		named_products[i] = product
	}
	for path, i in inventory.random {
		product, copied := record_trace(path, stage, "random", inventory.model, "", &budget, a)
		if !copied do return false
		random_products[i] = product
	}
	if !sync_directory(named) || !sync_directory(random) do return false

	manifest := Manifest{1, inventory.model.name, inventory.model.source,
	                     named_products[:len(inventory.model.runs)], random_products[:]}
	data, encode_err := json.marshal(manifest, allocator = a)
	if encode_err != nil do return failure("cannot encode manifest: %v", encode_err)
	manifest_path := join_checked({stage, "manifest.json"}, a) or_return
	if !write_synced(manifest_path, data) || !sync_directory(stage) do return false

	// An already published module is a nonempty directory. Rename cannot
	// replace it, including when two recorders reach this point together.
	if !absent(final, a) do return false
	if err := os.rename(stage, final); err != nil {
		return failure("cannot publish %q: %v", final, err)
	}
	retained = true
	if !sync_directory(parent) || !sync_directory(base) || !sync_directory(root) do return false
	fmt.printfln("flowproof corpus retained: %s", final)
	return true
}

record_trace :: proc(path, stage, area: string, model: ^Model, run: string, budget: ^int,
                     a: mem.Allocator) -> (product: Product, ok: bool) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)

	data, err := read_trace(path, budget^, scratch)
	if err != nil do return {}, failure("cannot read %q: %v", path, err)
	if !valid_itf(data, model, run, scratch) {
		return {}, failure("malformed or foreign %s trace %q", model.name, path)
	}

	// Manifest strings are owned by the caller's arena. No parsed state or
	// source buffer survives this call.
	name := filepath.base(path)
	relative, relative_err := strings.concatenate({area, "/", name}, a)
	if relative_err != nil do return {}, failure("cannot allocate trace name: %v", relative_err)
	destination := join_checked({stage, area, name}, scratch) or_return
	if !write_synced(destination, data) do return {}, false

	digest: [sha2.DIGEST_SIZE_256]byte
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, data)
	sha2.final(&h, digest[:])
	encoded, digest_err := hex.encode(digest[:], a)
	if digest_err != nil do return {}, failure("cannot encode trace digest: %v", digest_err)
	budget^ -= len(data)
	return {relative, len(data), string(encoded)}, true
}

join_checked :: proc(parts: []string, a: mem.Allocator) -> (string, bool) {
	path, err := filepath.join(parts, a)
	if err != nil do return "", failure("cannot allocate path: %v", err)
	return path, true
}

corpus_base :: proc(root: string, a: mem.Allocator) -> (base: string, ok: bool) {
	if !clean_absolute(root, a) || !is_directory(root, a) {
		return "", failure("invalid RAVEN_OUTPUT_DIR %q", root)
	}
	base = join_checked({root, "flowproof"}, a) or_return
	if err := os.make_directory(base, DIRECTORY_MODE); err != nil && err != .Exist {
		return "", failure("cannot create %q: %v", base, err)
	}
	if !is_directory(base, a) do return "", failure("expected a directory at %q", base)
	return base, true
}

valid_scope :: proc(scope, base: string, a: mem.Allocator) -> bool {
	if !clean_absolute(scope, a) || filepath.dir(scope) != base do return false
	name := filepath.base(scope)
	if name == "" || name[0] == '.' do return false
	info, err := os.lstat(scope, a)
	return err == nil && info.type == .Directory && (info.mode & os.Permissions_All) == DIRECTORY_MODE
}

clean_absolute :: proc(path: string, a: mem.Allocator) -> bool {
	if !filepath.is_abs(path) || strings.index_byte(path, 0) >= 0 do return false
	clean, err := filepath.clean(path, a)
	return err == nil && clean == path
}

is_directory :: proc(path: string, a: mem.Allocator) -> bool {
	info, err := os.lstat(path, a)
	return err == nil && info.type == .Directory
}

private_directory :: proc(parent, pattern: string, a: mem.Allocator) -> (string, bool) {
	dir, err := os.make_directory_temp(parent, pattern, a)
	if err != nil do return "", failure("cannot create scratch directory in %q: %v", parent, err)
	if mode_err := os.chmod(dir, DIRECTORY_MODE); mode_err != nil {
		remove_owned(dir)
		return "", failure("cannot set mode on %q: %v", dir, mode_err)
	}
	return dir, true
}

absent :: proc(path: string, a: mem.Allocator) -> bool {
	_, err := os.lstat(path, a)
	if err == .Not_Exist do return true
	if err == nil do return failure("module output already exists at %q", path)
	return failure("cannot inspect %q: %v", path, err)
}

remove_owned :: proc(path: string) {
	if err := os.remove_all(path); err != nil && err != .Not_Exist {
		failure("cannot remove scratch directory %q: %v", path, err)
	}
}

// Return an arena-owned snapshot only after checking the opened file and its
// path again. The same snapshot is validated, written and hashed.
read_trace :: proc(path: string, budget: int, a: mem.Allocator) -> (data: []byte, err: os.Error) {
	before, stat_err := os.lstat(path, a)
	if stat_err != nil do return nil, stat_err
	if before.type != .Regular || before.size <= 0 || before.size > i64(budget) {
		return nil, .Invalid_File
	}
	data = make([]byte, int(before.size), a) or_return
	f, open_err := os.open(path, {.Read, .Non_Blocking})
	if open_err != nil do return nil, open_err
	read_err := read_snapshot(f, before, data, a)
	close_err := os.close(f)
	if read_err != nil do return nil, read_err
	if close_err != nil do return nil, close_err
	after, after_err := os.lstat(path, a)
	if after_err != nil do return nil, after_err
	if !same_snapshot(before, after) do return nil, .Invalid_File
	return data, nil
}

read_snapshot :: proc(f: ^os.File, before: os.File_Info, data: []byte, a: mem.Allocator) -> os.Error {
	opened, opened_err := os.fstat(f, a)
	if opened_err != nil do return opened_err
	if !same_snapshot(before, opened) do return .Invalid_File
	n, read_err := os.read_full(f, data)
	if read_err != nil do return read_err
	if n != len(data) do return .Unexpected_EOF
	extra: [1]byte
	m, end := os.read(f, extra[:])
	if m != 0 || end != .EOF do return .Invalid_File
	after, after_err := os.fstat(f, a)
	if after_err != nil do return after_err
	if !same_snapshot(opened, after) do return .Invalid_File
	return nil
}

same_snapshot :: proc(a, b: os.File_Info) -> bool {
	return b.type == .Regular && a.device == b.device && a.inode != 0 && a.inode == b.inode && a.size == b.size &&
	       a.modification_time == b.modification_time
}

write_synced :: proc(path: string, data: []byte) -> bool {
	f, open_err := os.open(path, {.Write, .Create, .Excl}, FILE_MODE)
	if open_err != nil do return failure("cannot create %q: %v", path, open_err)
	err := write_all(f, data)
	if err == nil do err = os.sync(f)
	close_err := os.close(f)
	if err != nil || close_err != nil {
		return failure("cannot write/sync/close %q: %v, close: %v", path, err, close_err)
	}
	return true
}

write_all :: proc(f: ^os.File, data: []byte) -> os.Error {
	offset := 0
	for offset < len(data) {
		count, err := os.write(f, data[offset:])
		if err != nil do return err
		if count <= 0 do return .Short_Write
		offset += count
	}
	return nil
}

sync_directory :: proc(path: string) -> bool {
	f, open_err := os.open(path)
	if open_err != nil do return failure("cannot open directory %q: %v", path, open_err)
	err := os.sync(f)
	close_err := os.close(f)
	if err != nil || close_err != nil {
		return failure("cannot sync/close directory %q: %v, close: %v", path, err, close_err)
	}
	return true
}
