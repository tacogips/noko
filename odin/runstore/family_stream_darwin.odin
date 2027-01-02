package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:mem"

// Read-only observation of each validated family frame. Revision one reports
// the header digest with a nil record. The observer must not reenter the store.
Family_Observer :: proc(ctx: rawptr, revision: u64, digest: Digest, record: ^rs.Family_Record)

// What a checked family image proves at its head. The link and charge are
// folded from the same bytes as the summary.
Family_Head :: struct {
	summary: Summary,
	link: rs.Link,
	charged: u32,
}

// Two unpublished workspaces for replay through the public family decisions.
@(private)
Family_Replay :: struct {
	parent, child: ^fc.Plan,
	cur, scratch: ^rs.Family_Workspace,
}

// Validate the envelope, the digest chain and the link fold of a pinned
// descriptor in one pass. With a replay context also apply every record through
// the production family decisions. The caller pins and rechecks the descriptor
// and its name. A failed replay leaves both workspaces zeroed.
@(private)
validate_family_stream :: proc(
	fd: i32, size: u64, first_revision: u64, first: ^Digest, second_revision: u64, second: ^Digest,
	replay: ^Family_Replay = nil, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil,
	observe: Family_Observer = nil, observe_ctx: rawptr = nil,
) -> (header: Family_Image_Header, head: Family_Head, reason: Reason) {
	defer if reason != .None && replay != nil {
		if replay.cur != nil {mem.zero_explicit(replay.cur, size_of(rs.Family_Workspace))}
		if replay.scratch != nil {mem.zero_explicit(replay.scratch, size_of(rs.Family_Workspace))}
	}
	if cancel != nil && cancel(cancel_ctx) {return {}, {}, .Cancelled}
	if replay != nil && (replay.cur == nil || replay.scratch == nil || replay.cur == replay.scratch || replay.parent == nil || replay.child == nil) {
		return {}, {}, .Invalid
	}
	if size < 8 {return {}, {}, .Corrupt}
	magic: [8]u8
	if _, r := transfer_all_checked(fd, magic[:], 0, false, native_transfer); r != .None {return {}, {}, r}
	if string(magic[:]) == "NOKORUN1" {return {}, {}, .Unsupported}
	if size < FAMILY_HEADER_BYTES+SEAL_BYTES || size > FAMILY_MAX_IMAGE_BYTES {return {}, {}, .Corrupt}
	hbytes: [FAMILY_HEADER_BYTES]u8
	if _, r := transfer_all_checked(fd, hbytes[:], 0, false, native_transfer); r != .None {return {}, {}, r}
	h, header_reason := decode_family_header(hbytes[:])
	if header_reason != .None {return {}, {}, header_reason}
	seal: [SEAL_BYTES]u8
	if _, r := transfer_all_checked(fd, seal[:], size-SEAL_BYTES, false, native_transfer); r != .None {return {}, {}, r}
	revision, sealed, seal_ok := decode_family_seal(seal[:], size)
	if !seal_ok {return {}, {}, .Corrupt}
	digest: Digest
	copy(digest[:], hbytes[256:288])
	first_value, second_value: Digest
	if first != nil && first_revision == 1 {first_value = digest}
	if second != nil && second_revision == 1 {second_value = digest}
	if observe != nil {observe(observe_ctx, 1, digest, nil)}
	fold := family_fold_start()
	if replay != nil && !rs.family_create(replay.cur, replay.parent, replay.child, h.family) {return {}, {}, .Corrupt}
	frame: [FAMILY_FRAME_BYTES]u8
	for rev in u64(2)..=revision {
		if cancel != nil && cancel(cancel_ctx) {return {}, {}, .Cancelled}
		offset := u64(FAMILY_HEADER_BYTES)+(rev-2)*FAMILY_FRAME_BYTES
		if _, r := transfer_all_checked(fd, frame[:], offset, false, native_transfer); r != .None {return {}, {}, r}
		next, good := verify_family_frame_envelope(frame[:], digest)
		if !good {return {}, {}, .Corrupt}
		record, decoded := read_family_body(frame[14:14+FAMILY_BODY_BYTES])
		if !decoded || !family_fold_record(&fold, h.family, record, rev) {return {}, {}, .Corrupt}
		if replay != nil {
			if !rs.family_apply(replay.cur, replay.parent, replay.child, record, replay.scratch) {return {}, {}, .Corrupt}
			replay.cur, replay.scratch = replay.scratch, replay.cur
			if replay.cur.revision != rev {return {}, {}, .Corrupt}
		}
		digest = next
		if observe != nil {
			shown := record
			observe(observe_ctx, rev, digest, &shown)
		}
		if first != nil && first_revision == rev {first_value = digest}
		if second != nil && second_revision == rev {second_value = digest}
	}
	if cancel != nil && cancel(cancel_ctx) {return {}, {}, .Cancelled}
	if digest != sealed || (revision == rs.MAX_REVISION && !fold.done) {return {}, {}, .Corrupt}
	if replay != nil && (replay.cur.link != fold.link || replay.cur.charged != fold.charged) {return {}, {}, .Corrupt}
	// Prefixes describe a fully validated image only.
	if first != nil && first_revision >= 1 && first_revision <= revision {first^ = first_value}
	if second != nil && second_revision >= 1 && second_revision <= revision {second^ = second_value}
	summary := Summary{identity = h.family.root.identity, revision = revision, digest = digest, terminal = fold.terminal}
	return h, {summary = summary, link = fold.link, charged = fold.charged}, .None
}

// Validate a pinned selected family image across the reopen durability
// barrier. The caller retains the descriptors and checks the owner and run
// directory around this helper. No workspace or launch authority is returned.
@(private)
validate_family_selected :: proc(dir, fd: i32, device: u64, uid: u32, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (header: Family_Image_Header, head: Family_Head, reason: Reason) {
	if !private_named_binding(dir, fd, "journal", .Family_Image, device, uid) {return {}, {}, .Ownership_Lost}
	before, ok := fd_metadata(fd)
	if !ok {return {}, {}, .IO}
	h, s, read_reason := validate_family_stream(fd, before.size, 0, nil, 0, nil, nil, cancel, cancel_ctx)
	if read_reason != .None {return {}, {}, read_reason}
	if sync_reason := sync_selected(fd, dir); sync_reason != .None {return {}, {}, sync_reason}
	if !private_named_binding(dir, fd, "journal", .Family_Image, device, uid) {return {}, {}, .Ownership_Lost}
	after, found := fd_metadata(fd)
	if !found || !same_inode(before, after) || before.size != after.size {return {}, {}, .Ownership_Lost}
	return h, s, .None
}
