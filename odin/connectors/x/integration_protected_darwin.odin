package x

import "core:mem"
import "core:sys/posix"
import journal "../intentstore"
import sa "../socialauth"
import soc "../soceffects"
import "spec"

@(private)
Protected_Input :: struct {
	binding: sa.Binding,
	root, fd: posix.FD,
	leaf: [256]u8,
	raw, storage: []u8,
	arena: mem.Arena,
	a: mem.Allocator,
	digest: soc.Digest,
	identity: Digest_Identity,
	observed: posix.stat_t,
}

@(private)
protected_input_close :: proc(p: ^Protected_Input) {
	if p.storage != nil {
		mem.zero_explicit(raw_data(p.storage), len(p.storage))
		delete(p.storage, p.a)
	}
	if p.raw != nil {
		mem.zero_explicit(raw_data(p.raw), len(p.raw))
		delete(p.raw, p.a)
	}
	if p.binding.valid {
		if p.fd >= 0 { _ = posix.close(p.fd) }
		if p.root >= 0 { _ = posix.close(p.root) }
		sa.binding_destroy(&p.binding)
	}
	p^ = {}
}

@(private)
protected_input_current :: proc(op: ^Operation) -> bool {
	p := &op.protected
	if !p.binding.valid {return p.raw == nil}
	if sa.revalidate(op.env.account, &p.binding) != .Ok {return false}
	held, named: posix.stat_t
	return journal.private_input_stat(p.fd, &held) &&
	       posix.fstatat(p.root, cstring(&p.leaf[0]), &named, {.SYMLINK_NOFOLLOW}) == .OK &&
	       digest_same_stat(held, p.observed) && digest_same_stat(held, named)
}

// Open only after binding the exact input path and its parent on the writer
// profile. The resolved request target must separately bind before a plan.
@(private)
protected_input_open :: proc(op: ^Operation, seconds: u32) -> bool {
	cmd := &op.command
	ref := cmd.protected_input
	parent, leaf, valid := file_parent(ref.path)
	if !valid || len(leaf) > 255 || !live(op) {return false}
	p := &op.protected
	p.root, p.fd, p.a = -1, -1, context.allocator
	right := right_of(.send_encrypted_chat_message)
	need := sa.Need{profile = .X_Writer, origin = cmd.origin, credential = cmd.credential,
		account = cmd.account, right = right, grant = right, target = ref.path, file_root = parent,
		limits = {file_bytes = spec.MAX_DOCUMENT, requests = 1, seconds = seconds}}
	binding, status := sa.bind(op.env.account, need, op.allocator)
	if status != .Ok {return false}
	p.binding = binding
	p.root = open_file_root(parent)
	if p.root < 0 || !journal.private_directory(p.root) {return false}
	copy(p.leaf[:], leaf)
	p.fd = posix.openat(p.root, cstring(&p.leaf[0]), {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	st: posix.stat_t
	if p.fd < 0 || !journal.private_input_stat(p.fd, &st) || st.st_size <= 0 || st.st_size > spec.MAX_DOCUMENT {return false}
	p.identity, p.observed = digest_identity(st), st
	raw, err := make([]u8, int(st.st_size), p.a)
	if err != nil {return false}
	p.raw = raw
	if !protected_input_current(op) || !journal.read_open(p.fd, raw) || !protected_input_current(op) {return false}
	p.digest = digest_sha(string(raw))
	if ref.length != 0 && (ref.length != u64(len(raw)) || ref.sha256 != p.digest) {return false}
	if (ref.length == 0) != (ref.sha256 == {}) {return false}
	storage, failure := make([]u8, 16*spec.MAX_DOCUMENT, p.a)
	if failure != nil {return false}
	p.storage = storage
	mem.arena_init(&p.arena, storage)
	decoded, ok := decode_write_arguments(cmd.operands, string(raw), {protected_document = true}, mem.arena_allocator(&p.arena))
	if !ok {return false}
	cmd.operands = decoded
	return protected_input_current(op)
}
