package connector_thread

import "core:crypto/hash"
import "core:mem"
import "core:sys/posix"
import accounts "../socialauth"
import effects "../soceffects"
import secret "../secret"
import spec "spec"

verify_challenge :: proc(host: ^Host, call: spec.Invocation, presented: secret.Secret,
                         out: []u8, allocator: mem.Allocator) -> (int, bool) {
	w: Work
	defer destroy(&w)
	if call.id != .Webhook_Verify || !prepare(&w, host, call, allocator) {return 0, false}
	lease, status := accounts.lease(host.accounts, &w.bindings[0])
	defer accounts.lease_destroy(&lease)
	if status != .Ok || !work_live(&w) || !work_authorize(&w, {point = .Publish, access = w.access}) {return 0, false}
	return webhook(call, nil, accounts.lease_secret(&lease), presented, false, out, allocator)
}

verify_file :: proc(host: ^Host, call: spec.Invocation, root: posix.FD, root_path: string,
                    out: []u8, allocator: mem.Allocator) -> (int, bool) {
	if host == nil || host.accounts == nil || host.effects == nil || call.id != .Webhook_Parse ||
		!spec.valid(call.id, call.operands) || call.file_grant != call.operands.values[.Input] {return 0, false}
	w := Work{host = host, call = call}
	defer destroy(&w)
	n := need(call.id, call.account, "")
	n.file_root, n.limits.file_bytes = root_path, spec.WEBHOOK_BYTES
	if !bind_one(&w, n, allocator) {return 0, false}
	identity := accounts.binding_identity(&w.bindings[0])
	w.access = {.Thread, u16(call.id), seal("noko.thread.subject.v1", {identity.issuer, identity.subject}),
		seal("noko.thread.webhook.v1", {call.account, root_path, call.file_grant}),
		generation(w.bindings[:w.count])}
	w.ctx = host.effects^
	w.ctx.user, w.ctx.live, w.ctx.authorize = &w, work_live, work_authorize
	ref, seen := effects.file_preview(&w.ctx, w.access, root, call.file_grant, spec.WEBHOOK_BYTES, allocator)
	if seen != .Complete {return 0, false}
	body, err := make([]u8, int(ref.length), allocator)
	if err != nil {return 0, false}
	defer delete(body, allocator)
	fd := open_signed_input(root, ref.path)
	if fd < 0 {return 0, false}
	read := read_exact(fd, body)
	closed := posix.close(fd) == .OK
	digest: effects.Digest
	hash.hash_bytes_to_buffer(.SHA256, body, digest[:])
	if !read || !closed || digest != ref.digest {return 0, false}
	current, current_status := effects.file_preview(&w.ctx, w.access, root, call.file_grant, spec.WEBHOOK_BYTES, allocator)
	if current_status != .Complete || current != ref {return 0, false}
	lease, status := accounts.lease(host.accounts, &w.bindings[0])
	defer accounts.lease_destroy(&lease)
	if status != .Ok || !work_live(&w) || !work_authorize(&w, {point = .Publish, access = w.access}) {return 0, false}
	return webhook(call, body, accounts.lease_secret(&lease), nil, false, out, allocator)
}

@(private)
read_exact :: proc(fd: posix.FD, out: []u8) -> bool {
	at := 0
	for at < len(out) {
		rest := out[at:]
		n := posix.pread(fd, raw_data(rest), uint(len(rest)), posix.off_t(at))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 || n > len(out) - at {return false}
		at += int(n)
	}
	return true
}

// Open each component relative to the preceding descriptor. The first
// descriptor belongs to the host and is borrowed for the entire traversal.
@(private)
open_signed_input :: proc(root: posix.FD, path: string) -> posix.FD {
	if root < 0 || !spec.file_path(path) {return -1}
	parent := root
	rest := path
	for {
		part, tail, more := spec.split_once(rest, "/")
		name: [1024]u8
		copy(name[:], part)
		flags := posix.O_Flags{.NOFOLLOW, .CLOEXEC, .NONBLOCK}
		if more {flags += {.DIRECTORY}}
		next := posix.openat(parent, cstring(&name[0]), flags)
		if parent != root && posix.close(parent) != .OK {
			if next >= 0 {_ = posix.close(next)}
			return -1
		}
		if !more || next < 0 {return next}
		parent, rest = next, tail
	}
}
