package runstore

import rs "../runstate"

// Write and reread a revision-one candidate through the pinned descriptor.
// The caller must create an empty, exclusive private file and verify its size,
// binding and durability before publishing. This helper grants no authority.
@(private)
stage_initial :: proc(fd: i32, header: rs.Header, transfer: Transfer, contract := Contract.V1, mode: Image_Mode = .Normal, watch := false) -> (summary: Summary, reason: Reason) {
 if fd < 0 || transfer == nil || watch != (header.watch != .Off) ||
    (!watch && !format_valid(contract, mode, header.monitored, header.commands)) {return {}, .Invalid}
 bytes: [HEADER_BYTES]u8
 ok: bool
 if watch {
  if contract != .V1 || mode != (.Window if header.watch == .Window else Image_Mode.Normal) {return {}, .Invalid}
  bytes, ok = encode_watch_header(header)
 } else if mode == .Window {
  bytes, ok = encode_header_version(header, IMAGE_VERSION_WINDOW)
 } else {
  bytes, ok = encode_header(header, contract)
 }
 if !ok {return {}, .Invalid}
 digest: Digest
 copy(digest[:], bytes[112:144])
 seal, valid := encode_seal(1, digest, contract)
 if !valid {return {}, .Invalid}
 if _, written := transfer_all(fd, bytes[:], 0, true, transfer); !written {return {}, .IO}
 if _, written := transfer_all(fd, seal[:], HEADER_BYTES, true, transfer); !written {return {}, .IO}
 read_header: [HEADER_BYTES]u8
 read_seal: [SEAL_BYTES]u8
 if _, read := transfer_all_checked(fd, read_header[:], 0, false, transfer); read != .None {return {}, read}
 if _, read := transfer_all_checked(fd, read_seal[:], HEADER_BYTES, false, transfer); read != .None {return {}, read}
 if read_header != bytes || read_seal != seal {return {}, .Corrupt}
 return {identity = header.identity, revision = 1, digest = digest, mode = mode, contract = contract}, .None
}
