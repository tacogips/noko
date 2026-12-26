package runstore

// Frames that the validation and staging loops read in one call. The block is
// a fixed stack buffer of the caller and carries nothing from call to call.
FRAME_BLOCK :: 16

// Frames of one call of a chain recheck or of a copy of a scanned prefix that
// nothing samples between frames (stream_darwin.odin, stage_append_darwin.odin):
// 34 KiB of the 64 KiB of working storage, design.md.
RECHECK_BLOCK :: 2*FRAME_BLOCK

@(private)
Frame_Block :: struct($FRAMES: int) {
	// One digest of headroom, then the frames. No transfer touches the headroom:
	// block_chain puts the digest before the first held frame there.
	bytes:  [size_of(Digest)+FRAMES*FRAME_BYTES]u8,
	first:  u64, // revision of the first frame held; 0 before the first read
	whole:  u64, // complete frames held
	reason: Reason, // why the read stopped after them
}

// The frame of rev, of an image whose last revision is last. Revisions are
// asked for in order. Frames that are complete before a failed transfer are
// returned first, so a defect in one of them is judged before the failure.
@(private)
block_frame :: proc "contextless" (b: ^Frame_Block($FRAMES), fd: i32, rev, last: u64, transfer: Transfer) -> ([]u8, Reason) {
	if b.first == 0 || rev >= b.first+b.whole {
		if b.first != 0 && b.reason != .None {return nil, b.reason}
		count := min(u64(FRAMES), last-rev+1)
		offset := u64(HEADER_BYTES)+(rev-2)*FRAME_BYTES
		done, reason := transfer_all_checked(fd, b.bytes[size_of(Digest):][:count*FRAME_BYTES], offset, false, transfer)
		b.first, b.whole, b.reason = rev, u64(done)/FRAME_BYTES, reason
		if b.whole == 0 {return nil, reason}
	}
	at := size_of(Digest)+(rev-b.first)*FRAME_BYTES
	return b.bytes[at:at+FRAME_BYTES], .None
}

// The bytes that chain the frame of rev to the one before it, in one piece:
// that frame's digest, then this frame's digested bytes (codec.odin,
// CHAINED_BYTES). Inside a block the digest is the one stored in front of the
// frame; before the first held frame `previous` is put into the headroom. rev
// must be the frame block_frame just gave, and `previous` the digest the caller
// computed and verified for the frame before it, or the header's.
@(private)
block_chain :: proc "contextless" (b: ^Frame_Block($FRAMES), rev: u64, previous: Digest) -> []u8 {
	at := int(rev-b.first)*FRAME_BYTES
	if rev == b.first {
		prior := previous
		copy(b.bytes[:size_of(Digest)], prior[:])
	}
	return b.bytes[at:at+CHAINED_BYTES]
}
