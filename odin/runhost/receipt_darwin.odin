#+build darwin
package runhost

import st "../runstore"
import rs "../runstate"
import fr "../flowrun"
import "core:mem"
import "core:sys/posix"

foreign import receipt_libc "system:c"

@(default_calling_convention = "c")
foreign receipt_libc {
	@(private, link_name = "renameatx_np")
	receipt_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

// Darwin RENAME_EXCL fails with EEXIST instead of replacing the destination.
@(private)
RECEIPT_RENAME_EXCL :: 4
@(private)
RECEIPT_MODE_TYPE :: 0o170000
@(private)
RECEIPT_MODE_DIR :: 0o040000

// Receipt_Hold keeps the observed destination. The descriptor stays open
// through the decision and the final revalidation. An fd of -1 means the
// entry was verified absent. A nonzero checkpoint is an ancestry claim that
// classification took from the caller and that the final head inspection
// still has to confirm.
@(private)
Receipt_Hold :: struct {
	fd: i32,
	inode, size: u64,
	bytes: [RECEIPT_BYTES]u8,
	checkpoint: st.Stamp,
}

// Publish the confirmed receipt of the validated head. Ordinary writes and
// repair share this one guarded decision. Exact current bytes are left
// untouched. Anything untrusted fails closed and is preserved.
//
// `predecessor` is for a caller that has just had a definite live append on the
// stamp it passes. A receipt naming exactly that stamp is then proven by the one
// final head inspection instead of by two. Every other caller passes nothing
// and keeps the separate ancestry query.
@(private)
publish_receipt :: proc(s: ^Session, predecessor: st.Stamp = {}) -> st.Reason {
	if s == nil || !s.owner_live {return .Invalid}
	run_id, terminal, viewed := receipt_view(s)
	if !viewed {return .Invalid}
	data := Receipt_Data{binding = s.binding_bytes, revision = s.stamp.revision,
		chain = s.stamp.digest, run_id = run_id, terminal = terminal}
	want, ok := encode_receipt(data)
	if !ok {return .Invalid}
	if !receipt_root_ok(s) || !receipt_recheck_binding(s) {return .Policy}
	hold := Receipt_Hold{fd = -1}
	defer if hold.fd >= 0 {close_fd(hold.fd)}
	missing, reason := observe_receipt(s, &hold)
	if reason != .None {return reason}
	switch classify_receipt(s, want[:], hold.bytes, missing, predecessor, &hold.checkpoint) {
	case .Unchanged: return .None
	case .Install, .Replace: return publish_receipt_bytes(s, want[:], &hold)
	case .Reject: return .Policy
	}
	return .Policy
}

// An instance append uses the descriptor-bound runstore owner. Acknowledge
// that same root even if its enclosing directory moved during publication.
// The host directory, plan, selected head and destination still must match.
@(private)
receipt_root_ok :: proc(s: ^Session) -> bool {
	if s.instance_parent != {} {return st.owner_bound(&s.owner, s.token) == .None}
	return getpath_equals(s.root_fd, s.req.root)
}

// The receipt projects the validated head of an ordinary or a review run.
@(private)
receipt_view :: proc(s: ^Session) -> (run_id: u64, terminal: rs.Terminal, ok: bool) {
	if s.review != nil {
		return s.review.header.base.identity.run_id, s.review.terminal, true
	}
	if s.head == nil {return 0, {}, false}
	return s.head.header.identity.run_id, s.head.terminal, true
}

// An ordinary run rechecks its admitted plan material. A review run and a
// window run have no admitted pin or question plan, so the frozen source must
// still hash to the committed definition. The host directory and binding bytes
// are checked alike.
@(private)
receipt_recheck_binding :: proc(s: ^Session) -> bool {
	if watch_binding_mode(s.binding_bytes[:]) != .Off {return watch_recheck_binding(s)}
	if s.review == nil && !binding_is_window(s.binding_bytes[:]) {return recheck_binding(s)}
	if s.host_fd < 0 || s.root_fd < 0 {return false}
	idname := id_hex(s.identity.run_id)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	copy(hname_arr[2:], idname[:])
	if !host_dir_ok(s.root_fd, s.host_fd, string(hname_arr[:]), s.device) {return false}
	buf: [BINDING_BYTES]u8
	n, reason := read_private_file(s.host_fd, "binding", buf[:], BINDING_BYTES, s.device)
	if reason != .None || n != BINDING_BYTES || buf != s.binding_bytes {return false}
	source, err := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if err != nil {return false}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, s.a)
	}
	sn, sreason := read_private_file(s.host_fd, "source", source, 0, s.device)
	return sreason == .None && sha256(source[:sn]) == s.identity.definition
}

// The head facts for a receipt whose only older claim is the direct predecessor
// of a definite live window append. Everything else is receipt_inspect.
@(private)
receipt_inspect_appended :: proc(s: ^Session, predecessor: st.Stamp) -> (summary: st.Summary, status: st.Status) {
	s.receipt_inspects += 1
	s.receipt_successor_inspects += 1
	return st.inspect_successor(&s.owner, s.token, predecessor, s.stamp, s.head)
}

// Inspect the selected journal and confirm an earlier chain value when given.
@(private)
receipt_inspect :: proc(s: ^Session, revision: u64, chain: st.Digest) -> (summary: st.Summary, status: st.Status) {
	s.receipt_inspects += 1
	if watch_binding_mode(s.binding_bytes[:]) != .Off {return watch_receipt_inspect(s, revision, chain)}
	if s.review != nil {
		found, checked := st.review_inspect_at(&s.owner, s.token, s.identity.run_id, revision, chain)
		return {identity = found.identity, revision = found.revision, digest = found.digest, terminal = found.terminal}, checked
	}
	return st.inspect(&s.owner, s.token, s.identity, revision, chain)
}

// Repair uses the same guarded decision as ordinary writes.
@(private)
ensure_receipt :: proc(s: ^Session) -> st.Reason {
	return publish_receipt(s)
}

// Read the destination with no link following. A directory is an I/O
// obstruction as before. Other failures keep the session_open_file reason.
@(private)
observe_receipt :: proc(s: ^Session, hold: ^Receipt_Hold) -> (missing: bool, reason: st.Reason) {
	nbuf, valid := name_buffer("receipt")
	if !valid {return false, .Invalid}
	_, _, _, _, _, mode, mok, found := named_meta(s.host_fd, cname_of(&nbuf))
	if found && mok && mode & RECEIPT_MODE_TYPE == RECEIPT_MODE_DIR {return false, .IO}
	fd, r := session_open_file(s.host_fd, "receipt", s.device, hold.bytes[:])
	if r == .Missing {return true, .None}
	if r != .None {return false, r}
	_, inode, _, size, _, _, ok := fd_meta(fd)
	if !ok || inode == 0 {
		close_fd(fd)
		return false, .Policy
	}
	hold.fd, hold.inode, hold.size = fd, inode, size
	return false, .None
}

// Immediately before installation confirm the owner, the selected head, the
// root and host directories and the held destination, or continued absence.
@(private)
revalidate_receipt :: proc(s: ^Session, hold: ^Receipt_Hold) -> bool {
	if !s.owner_live {return false}
	_, terminal, viewed := receipt_view(s)
	if !viewed {return false}
	// A zero checkpoint revision asks for the head alone. A set one is the claim
	// classify_receipt made for a live append, which only a window makes.
	summary: st.Summary
	status: st.Status
	if hold.checkpoint.revision != 0 && s.review == nil && binding_is_window(s.binding_bytes[:]) {
		summary, status = receipt_inspect_appended(s, hold.checkpoint)
	} else {
		summary, status = receipt_inspect(s, hold.checkpoint.revision, hold.checkpoint.digest)
	}
	if status.reason != .None || summary.identity != s.identity || summary.revision != s.stamp.revision ||
		summary.digest != s.stamp.digest || summary.terminal != terminal {return false}
	dev, ino, _, _, uid, mode, root_ok := fd_meta(s.root_fd)
	if !root_ok || ino == 0 || !dir_meta_ok(mode, uid, dev, s.device) || !receipt_root_ok(s) ||
		!fd_acl_private(s.root_fd) || !receipt_recheck_binding(s) {return false}
	nbuf, valid := name_buffer("receipt")
	if !valid {return false}
	if hold.fd < 0 {
		_, _, _, _, _, _, _, found := named_meta(s.host_fd, cname_of(&nbuf))
		return !found
	}
	_, inode, _, size, _, _, fd_ok := fd_meta(hold.fd)
	if !fd_ok || inode != hold.inode || size != hold.size || !file_binding_size_ok(s.host_fd, "receipt", hold.fd, s.device, hold.size) {return false}
	if posix.lseek(posix.FD(hold.fd), 0, .SET) < 0 {return false}
	now: [RECEIPT_BYTES]u8
	count, read_ok := read_exact_fd(hold.fd, now[:])
	return read_ok && count == RECEIPT_BYTES && now == hold.bytes
}

// Receipt_Decision is the guarded publication decision for repair.
Receipt_Decision :: enum u8 {Install, Unchanged, Replace, Reject}

// Receipt_Obs is every fact the decision depends on. Shape means a canonical
// decode with equal binding and run, zero terminal and a revision r with
// 1 <= r < head revision. Ancestry means the committed journal confirms that
// prefix and returns the full current head summary.
Receipt_Obs :: struct {
	missing, exact, shape, ancestry: bool,
}

// The decision table. Absent installs, exact current bytes stay untouched,
// a proven strict prefix is replaced and everything else fails closed.
receipt_decide :: proc "contextless" (o: Receipt_Obs) -> Receipt_Decision {
	if o.missing {return .Install}
	if o.exact {return .Unchanged}
	if o.shape && o.ancestry {return .Replace}
	return .Reject
}

// True when the observed receipt names exactly the stamp a live append has just
// replaced. Size and inode play no part. The revision must be the direct
// predecessor of the head and the chain value must be the one that stamp held.
receipt_is_predecessor :: proc "contextless" (old_revision: u64, old_chain: st.Digest, predecessor, head: st.Stamp) -> bool {
	return predecessor.revision >= 1 && predecessor.identity == head.identity && predecessor.revision < head.revision &&
		head.revision - predecessor.revision == 1 && old_revision == predecessor.revision && old_chain == predecessor.digest
}

// Classify the observed destination against the projection of the validated
// head. Ancestry is only consulted for a canonical strict prefix. For the exact
// predecessor of a live append it is claimed here and `checkpoint` is set, so
// that revalidate_receipt confirms it in the same pinned head inspection.
@(private)
classify_receipt :: proc(s: ^Session, want: []u8, observed: [RECEIPT_BYTES]u8, missing: bool, predecessor: st.Stamp = {}, checkpoint: ^st.Stamp = nil) -> Receipt_Decision {
	obs := Receipt_Obs{missing = missing}
	run_id, terminal, viewed := receipt_view(s)
	if !viewed {return .Reject}
	if !missing {
		obs.exact = len(want) == RECEIPT_BYTES
		for b, i in want {if observed[i] != b {obs.exact = false}}
		o := observed
		old, ok := decode_receipt(o[:])
		obs.shape = ok && old.binding == s.binding_bytes && old.run_id == run_id &&
			old.terminal == (rs.Terminal{}) && old.revision >= 1 && old.revision < s.stamp.revision
		if obs.shape && !obs.exact && checkpoint != nil && receipt_is_predecessor(old.revision, old.chain, predecessor, s.stamp) {
			checkpoint^ = predecessor
			obs.ancestry = true
		} else if obs.shape && !obs.exact {
			summary, status := receipt_inspect(s, old.revision, old.chain)
			obs.ancestry = status.reason == .None && summary.identity == s.identity &&
				summary.revision == s.stamp.revision && summary.digest == s.stamp.digest &&
				summary.terminal == terminal
		}
	}
	return receipt_decide(obs)
}

// Publish pre-encoded receipt bytes while the session owns the store lock.
// Only publish_receipt calls this after a guarded decision. Staging names are
// exclusive and never replace another writer's debris.
@(private)
publish_receipt_bytes :: proc(s: ^Session, data: []u8, hold: ^Receipt_Hold) -> st.Reason {
	if s == nil || hold == nil || !s.owner_live || len(data) == 0 || len(data) > 1024 {
		return .Invalid
	}
	if !receipt_root_ok(s) || !receipt_recheck_binding(s) {
		return .Policy
	}
	for attempt in 0 ..< 256 {
		name: [18]u8
		copy(name[:2], "t-")
		digits := "0123456789abcdef"
		v := (u64(posix.getpid()) << 32) | u64(attempt)
		for i in 0 ..< 16 {
			name[17-i] = digits[int(v & 15)]
			v >>= 4
		}
		n := string(name[:])
        nbuf, ok := name_buffer(n)
        if !ok {return .Invalid}
        fd := i32(sys_openat(posix.FD(s.host_fd), cname_of(&nbuf), {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
        if fd < 0 {
            if rh_errno()^ == EEXIST {continue}
            return .IO
        }
        defer posix.close(posix.FD(fd))
        defer {
            _, inode, _, _, _, _, valid_fd := fd_meta(fd)
            _, named_inode, _, _, _, _, valid_name, found := named_meta(s.host_fd, cname_of(&nbuf))
            if valid_fd && valid_name && found && inode == named_inode {
                posix.unlinkat(posix.FD(s.host_fd), cname_of(&nbuf), {})
            }
        }
        if !file_binding_ok(s.host_fd, n, fd, s.device) {return .Policy}
        if !write_all_fd(fd, data) {return .IO}
        if sync_file_and_dir(fd, s.host_fd) != .None {return .IO}
        _, inode, _, size, _, _, valid_fd := fd_meta(fd)
        _, named_inode, _, named_size, _, _, valid_name, found := named_meta(s.host_fd, cname_of(&nbuf))
        if !valid_fd || !valid_name || !found || inode != named_inode || size != u64(len(data)) || named_size != size || !file_binding_ok(s.host_fd, n, fd, s.device) {return .Policy}
        if posix.lseek(posix.FD(fd), 0, .SET) < 0 {return .IO}
        readback: [1024]u8
        count, read_ok := read_exact_fd(fd, readback[:len(data)])
        if !read_ok || count != len(data) {return .IO}
        for b, i in data {if readback[i] != b {return .Policy}}
        dev, ino, _, _, uid, mode, root_ok := fd_meta(s.root_fd)
        if !root_ok || ino == 0 || !dir_meta_ok(mode, uid, dev, s.device) || !receipt_root_ok(s) || !fd_acl_private(s.root_fd) || !receipt_recheck_binding(s) {return .Policy}
        if !file_binding_size_ok(s.host_fd, n, fd, s.device, u64(len(data))) {return .Policy}
        if !revalidate_receipt(s, hold) {return .Policy}
        if hold.fd < 0 {
            if receipt_renameatx(s.host_fd, cname_of(&nbuf), s.host_fd, "receipt", RECEIPT_RENAME_EXCL) != 0 {
                return .Policy if rh_errno()^ == EEXIST else .IO
            }
        } else if posix.renameat(posix.FD(s.host_fd), cname_of(&nbuf), posix.FD(s.host_fd), "receipt") != .OK {return .IO}
		if posix.fsync(posix.FD(s.host_fd)) != .OK {return .IO}
		return .None
	}
	return .Stale
}

@(private)
receipt_get_le :: proc "contextless" (src: []u8) -> (v: u64) {
 for b, i in src {v |= u64(b) << uint(8*i)}
 return
}

receipt_write_identity :: proc "contextless" (dst: []u8, v: rs.Identity) {
	put_le(dst[:8], v.run_id)
	for b, i in v.definition {dst[8+i] = b}
	for b, i in v.policy {dst[40+i] = b}
}

@(private)
receipt_read_identity :: proc "contextless" (src: []u8) -> (v: rs.Identity) {
	v.run_id = receipt_get_le(src[:8])
	copy(v.definition[:], src[8:40])
	copy(v.policy[:], src[40:72])
	return
}

@(private)
receipt_write_ticket :: proc "contextless" (dst: []u8, v: fr.Ticket) {
	put_le(dst[:8], v.run_id)
	put_le(dst[8:12], u64(v.serial))
	put_le(dst[12:16], u64(v.step))
	put_le(dst[16:20], u64(v.wave))
	put_le(dst[20:24], u64(v.item))
}

@(private)
receipt_read_ticket :: proc "contextless" (src: []u8) -> fr.Ticket {
	return {run_id = receipt_get_le(src[:8]), serial = u32(receipt_get_le(src[8:12])),
		step = u32(receipt_get_le(src[12:16])), wave = u32(receipt_get_le(src[16:20])),
		item = u32(receipt_get_le(src[20:24]))}
}

@(private)
receipt_write_key :: proc "contextless" (dst: []u8, v: rs.Key) {
	receipt_write_identity(dst[:72], v.identity)
	receipt_write_ticket(dst[72:96], v.ticket)
	put_le(dst[96:104], v.attempt)
}

@(private)
receipt_read_key :: proc "contextless" (src: []u8) -> rs.Key {
	return {identity = receipt_read_identity(src[:72]), ticket = receipt_read_ticket(src[72:96]),
		attempt = receipt_get_le(src[96:104])}
}

@(private)
receipt_write_ref :: proc "contextless" (dst: []u8, v: rs.Ref) {
	put_le(dst[:4], u64(v.size))
	for b, i in v.hash {dst[4+i] = b}
}

@(private)
receipt_read_ref :: proc "contextless" (src: []u8) -> (v: rs.Ref) {
	v.size = u32(receipt_get_le(src[:4]))
	copy(v.hash[:], src[4:36])
	return
}


receipt_write_terminal :: proc "contextless" (dst: []u8, v: rs.Terminal) {
	receipt_write_identity(dst[:72], v.identity)
	put_le(dst[72:80], v.revision)
	dst[80] = u8(v.cause)
	receipt_write_key(dst[81:185], v.decisive)
	put_le(dst[185:189], u64(v.used))
	put_le(dst[189:197], v.highest_attempt)
	receipt_write_ref(dst[197:233], v.sink)
	receipt_write_key(dst[233:337], v.uncertain[0])
	receipt_write_key(dst[337:441], v.uncertain[1])
	put_le(dst[441:445], u64(v.uncertain_count))
}

@(private)
receipt_read_terminal :: proc "contextless" (src: []u8) -> (v: rs.Terminal, ok: bool) {
	if len(src) != 445 || src[80] > u8(rs.Cause.Out_Of_Memory) || receipt_get_le(src[441:445]) > 2 {return {}, false}
	v.identity = receipt_read_identity(src[:72])
	v.revision = receipt_get_le(src[72:80])
	v.cause = rs.Cause(src[80])
	v.decisive = receipt_read_key(src[81:185])
	v.used = u32(receipt_get_le(src[185:189]))
	v.highest_attempt = receipt_get_le(src[189:197])
	v.sink = receipt_read_ref(src[197:233])
	v.uncertain[0] = receipt_read_key(src[233:337])
	v.uncertain[1] = receipt_read_key(src[337:441])
	v.uncertain_count = u32(receipt_get_le(src[441:445]))
	return v, true
}


// The fixed-size v1 envelope includes a digest for corruption detection. The
// terminal is all zero for a nonterminal head; otherwise it identifies this
// binding and revision. Decoded values remain subject to journal comparison.
Receipt_Data :: struct {
 binding: [BINDING_BYTES]u8,
 revision: u64,
 chain: [32]u8,
 run_id: u64,
 terminal: rs.Terminal,
}
RECEIPT_BYTES :: 8 + BINDING_BYTES + 8 + 32 + 8 + 445 + 32

encode_receipt :: proc(v: Receipt_Data) -> (out: [RECEIPT_BYTES]u8, ok: bool) {
 binding := v.binding
 chain := v.chain
 // Plain, plan, derived, monitored and window magics first.
 h, _, _, _, valid := decode_binding_any(binding[:])
 if !valid && watch_binding_mode(binding[:]) != .Off {h, _, _, valid = watch_binding_header(binding[:])}
 if !valid {
  // Catalog magics decode only here.
  h, _, _, valid = decode_binding_catalog(binding[:])
 }
 if !valid {
  // A review run binds its receipt to the review marker. The decoders accept
  // disjoint magics, so no route can read another's binding.
  h, _, _, valid = decode_binding_review(binding[:])
  valid = valid && !h.monitored
 }
 if !valid || v.run_id == 0 || v.run_id != h.identity.run_id || v.revision > rs.MAX_REVISION {return {}, false}
 t := v.terminal
 if t.cause == .None {
  if t != (rs.Terminal{}) {return {}, false}
 } else {
  if u8(t.cause) > u8(rs.Cause.Out_Of_Memory) || t.identity != h.identity || t.revision != v.revision || t.uncertain_count > u32(len(t.uncertain)) {return {}, false}
  for i in int(t.uncertain_count)..<len(t.uncertain) {if t.uncertain[i] != (rs.Key{}) {return {}, false}}
 }
 copy(out[:8], "NKORCP01")
 copy(out[8:240], binding[:])
 put_le(out[240:248], v.revision)
 copy(out[248:280], chain[:])
 put_le(out[280:288], v.run_id)
 receipt_write_terminal(out[288:733], t)
 digest := sha256(out[:733]); copy(out[733:], digest[:])
 return out, true
}

decode_receipt :: proc(data: []u8) -> (v: Receipt_Data, ok: bool) {
 if len(data) != RECEIPT_BYTES || string(data[:8]) != "NKORCP01" {return {}, false}
 digest := sha256(data[:733])
 for b, i in digest {if data[733+i] != b {return {}, false}}
 copy(v.binding[:], data[8:240])
 v.revision = receipt_get_le(data[240:248])
 copy(v.chain[:], data[248:280])
 v.run_id = receipt_get_le(data[280:288])
 valid: bool
 v.terminal, valid = receipt_read_terminal(data[288:733])
 if !valid {return {}, false}
 canonical: [RECEIPT_BYTES]u8
 canonical, valid = encode_receipt(v)
 if !valid {return {}, false}
 for b, i in canonical {if b != data[i] {return {}, false}}
 return v, true
}
