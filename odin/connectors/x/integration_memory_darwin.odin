package x

import "core:mem"
import "core:sys/posix"
import auth "../auth"
import journal "../intentstore"
import soc "../soceffects"
import "spec"

@(private)
Memory_Invocation :: struct {
	env: ^Environment,
	policy: Local_Policy,
	files: [READER_MEMORY_PARTS]Reader_Local_File,
	coordinates: [READER_MEMORY_PARTS]Digest_Identity,
	file_ids: [READER_MEMORY_PARTS]soc.Digest,
	refs: []spec.File_Ref,
	rights: [READER_MEMORY_PARTS]Local_Capability,
	count: int,
}

@(private)
memory_current :: proc(turn: ^Memory_Invocation) -> bool {
	if turn == nil {return true}
	if !local_policy_current(turn.env, &turn.policy) {return false}
	for file, i in turn.files[:turn.count] {
		root := open_file_root(file.root.path)
		if root < 0 {return false}
		identity, valid := digest_fd_identity(root)
		closed := posix.close(root) == .OK
		if !closed || !valid || identity != turn.coordinates[i] {return false}
		identity_file, pinned := soc.file_identity(file.root.root, file.leaf)
		if !pinned || identity_file != turn.file_ids[i] {return false}
	}
	return true
}

@(private)
memory_file_current :: proc(user: rawptr, capability: Local_Capability, owner: soc.Digest,
                              root: File_Root, leaf: string, bytes: u64) -> bool {
	t := cast(^Memory_Invocation)user
	if owner != t.policy.owner || !memory_current(t) {return false}
	for file, i in t.files[:t.count] {
		if file.root == root && file.leaf == leaf && t.rights[i] == capability {
			return bytes <= capability.limits.response_bytes
		}
	}
	return false
}

@(private)
memory_close :: proc(turn: ^Memory_Invocation) -> bool {
	if turn == nil {return true}
	closed := true
	for &file in turn.files[:turn.count] {
		if posix.close(file.root.root) != .OK {closed = false}
		file.root.root = -1
	}
	turn.count = 0
	return closed
}

@(private)
memory_prepare :: proc(turn: ^Memory_Invocation, env: ^Environment, alias: string, paths: []string,
                        a: mem.Allocator) -> bool {
	if !local_dispatch_live(env) || !auth.valid_name(alias) ||
	   len(paths) == 0 || len(paths) > READER_MEMORY_PARTS {return false}
	policy, admitted := local_policy_read(env.effects.dir, alias, a)
	right := spec.secondary_right(.Memory_Read)
	if !admitted || !local_policy_allows(&policy, right) || len(paths) != len(policy.memory) ||
	   policy.limits.response_bytes > READER_MEMORY_BYTES || policy.limits.file_bytes == 0 {return false}
	t := turn
	t.env, t.policy = env, policy
	if len(t.refs) != 0 && len(t.refs) != len(paths) {return false}
	for path, i in paths {
		if path != policy.memory[i] || len(t.refs) != 0 &&
		   (t.refs[i].path != path || !spec.file_ref_valid(t.refs[i], READER_MEMORY_PART_BYTES)) {return false}
		root, leaf, safe := file_parent(path)
		if !safe || !reader_leaf_valid(leaf) {return false}
		dir := open_file_root(root)
		if dir < 0 {return false}
		id, identified := digest_fd_identity(dir)
		if !identified || !journal.private_directory(dir) {
			_ = posix.close(dir)
			return false
		}
		t.files[i], t.coordinates[i] = {{root, dir}, leaf, policy.owner}, id
		t.rights[i] = {right = right, account = alias, target = State_File{leaf}, root = root,
			generation = policy.generation, max_files = u8(len(paths)), limits = policy.limits}
		t.rights[i].limits.response_bytes = min(policy.limits.response_bytes, policy.limits.file_bytes,
			READER_MEMORY_PART_BYTES)
		t.count += 1
		file_id, pinned := soc.file_identity(dir, leaf)
		if !pinned {return false}
		t.file_ids[i] = file_id
	}
	return true
}

// Reads the caller's exact ordered private memory parts. The owner app root
// and live callback are borrowed. The result's public identity fields borrow
// the supplied arena, and no credential store is opened by this entrance.
read_private_memory :: proc(env: ^Environment, account: string, paths: []string,
                             a: mem.Allocator) -> (Reader_Memory, soc.Category) {
	turn: Memory_Invocation
	if !memory_prepare(&turn, env, account, paths, a) {
		_ = memory_close(&turn)
		return {}, .Denied
	}
	result, status := memory_read(&turn, a)
	if !memory_close(&turn) {return {}, .Unsent}
	return result, status
}

@(private)
memory_read :: proc(t: ^Memory_Invocation, a: mem.Allocator) -> (Reader_Memory, soc.Category) {
	read, status := reader_memory(t.files[:t.count], t.rights[:t.count], {t, memory_file_current}, a, t.refs)
	if status != .Complete || u64(read.bytes) > t.policy.limits.response_bytes {return {}, status if status != .Complete else .Denied}
	for row in read.rows {
		if _, valid := reader_cache_author(row); !valid {return {}, .Invalid}
		if name, found := soc.json_member(row, "name"); found && (name.kind != .String || len(name.text) > 512) {
			return {}, .Invalid
		}
		for key in row.keys {
			if key != "id" && key != "username" && key != "name" {return {}, .Invalid}
		}
	}
	return read, .Complete
}

@(private)
memory_for_reader :: proc(op: ^Operation) -> soc.Category {
	if len(op.command.related) == 0 {return .Complete}
	m, error := new(Memory_Invocation, op.allocator)
	if error != nil {return .Unsent}
	op.memory = m
	m.refs = op.command.memory_refs
	if !memory_prepare(m, op.env, op.command.account, op.command.read_grants, op.allocator) {return .Denied}
	read, status := memory_read(m, op.allocator)
	if status != .Complete {return status}
	op.memory_users.allocator = op.allocator
	for row in read.rows {
		id := collect_str(row, "id")
		if _, present := op.memory_users[id]; present {continue}
		if _, fail := map_insert(&op.memory_users, id, row); fail != nil {return .Unsent}
	}
	return .Complete
}
