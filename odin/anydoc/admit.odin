package anydoc

import "core:unicode/utf8"

// Batch admission. Pure: runs before any stat or open. `granted` is true only when the
// host lent a directory with read permission.
admit :: proc(r: ^Request, granted: bool) -> Reject {
	if r == nil || !granted {return .No_Grant}
	if r.operation != .Detect && r.operation != .Convert {return .Bad_Operation}
	if r.policy != .Stop && r.policy != .Continue {return .Bad_Policy}
	if transmute(u8)r.overrides != 0 {return .Override}
	if !limits_ok(r.limits) {return .Bad_Limits}
	n := u64(len(r.names))
	if n == 0 || n > r.limits.documents {return .Bad_Count}
	for name in r.names {
		if !name_ok(name) {return .Bad_Name}
	}
	for i in 1 ..< len(r.names) {
		for j in 0 ..< i {
			if r.names[i] == r.names[j] {return .Duplicate_Name}
		}
	}
	return .None
}

// Positive and no larger than the inclusive ceilings.
limits_ok :: proc(l: Limits) -> bool {
	c := CEILING_LIMITS
	if l.documents < 1 || l.documents > c.documents {return false}
	if l.input_bytes < 1 || l.input_bytes > c.input_bytes {return false}
	if l.markdown_bytes < 1 || l.markdown_bytes > c.markdown_bytes {return false}
	if l.batch_input_bytes < 1 || l.batch_input_bytes > c.batch_input_bytes {return false}
	if l.batch_output_bytes < 1 || l.batch_output_bytes > c.batch_output_bytes {return false}
	if l.work < 1 || l.work > c.work {return false}
	if l.reads < 1 || l.reads > c.reads {return false}
	return true
}

// Strict UTF-8 leaf names of 1 to 255 bytes with no separators, colon, controls or dot entries.
name_ok :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > MAX_NAME_BYTES {return false}
	if name == "." || name == ".." {return false}
	for i := 0; i < len(name); {
		c := name[i]
		if c < 0x20 || c == 0x7f || c == '/' || c == ':' {return false}
		if c < 0x80 {
			i += 1
			continue
		}
		r, w := utf8.decode_rune_in_string(name[i:])
		if r == utf8.RUNE_ERROR && w <= 1 {return false}
		if r >= 0x80 && r <= 0x9f {return false}
		i += w
	}
	return true
}

// Facts about the granted directory, as reported by the host.
Dir_Facts :: struct {
	mode:  u32, // full st_mode
	uid:   u32,
	euid:  u32,
}

dir_ok :: proc(f: Dir_Facts) -> bool {
	if f.mode & 0o170000 != 0o040000 {return false}
	if f.uid != f.euid {return false}
	return f.mode & 0o077 == 0 && f.mode & 0o700 == 0o700
}

// Facts about one candidate file, from a no-follow stat or from its open descriptor.
File_Facts :: struct {
	mode:       u32, // full st_mode
	uid, euid:  u32,
	links:      u64,
	device:     u64,
	dir_device: u64,
	size:       i64,
}

Verdict :: enum u8 {
	Ok,
	Not_Regular,
	Wrong_Owner,
	Not_Private,
	Linked,
	Other_Device,
	Bad_Size,
	Too_Large,
	Batch_Input,
}

// Every authority condition: regular file, same owner as the effective uid, owner-only
// permissions with owner read, one link, same device as the directory, admissible size
// within the per-item and remaining batch input allowance.
admit_read :: proc(f: File_Facts, l: Limits, b: Budget) -> Verdict {
	if f.mode & 0o170000 != 0o100000 {return .Not_Regular}
	if f.uid != f.euid {return .Wrong_Owner}
	if (MUTANT != "group_ok" && f.mode & 0o077 != 0) || f.mode & 0o400 == 0 {return .Not_Private}
	if f.links != 1 {return .Linked}
	if f.device != f.dir_device {return .Other_Device}
	if f.size < 0 {return .Bad_Size}
	size := u64(f.size)
	if size > l.input_bytes {return .Too_Large}
	if b.input > l.batch_input_bytes || size > l.batch_input_bytes - b.input {return .Batch_Input}
	return .Ok
}

verdict_failure :: proc(v: Verdict) -> Failure {
	switch v {
	case .Ok:
		return .None
	case .Too_Large, .Batch_Input:
		return .Limit
	case .Bad_Size:
		return .Io
	case .Not_Regular, .Wrong_Owner, .Not_Private, .Linked, .Other_Device:
		return .Denied
	}
	return .Invalid
}

// Aggregate usage. Each field never exceeds its cap in Limits.
Budget :: struct {
	input:  u64,
	output: u64,
	work:   u64,
	reads:  u64,
	pages:  u64,
}

// Check cap minus used before adding. A refused charge changes nothing.
charge :: proc(used: ^u64, cap: u64, n: u64) -> bool {
	if used^ > cap || n > cap - used^ {return false}
	used^ += n
	return true
}

charge_input :: proc(b: ^Budget, l: Limits, n: u64) -> bool {return charge(&b.input, l.batch_input_bytes, n)}
charge_work :: proc(b: ^Budget, l: Limits, n: u64) -> bool {return charge(&b.work, l.work, n)}
charge_read :: proc(b: ^Budget, l: Limits) -> bool {return charge(&b.reads, l.reads, 1)}
charge_pages :: proc(b: ^Budget, n: u64) -> bool {return charge(&b.pages, PDF_BATCH_PAGES, n)}

// Smaller of the item cap and the remaining batch output allowance.
output_allowance :: proc(l: Limits, b: Budget) -> u64 {
	remaining := u64(0)
	if b.output < l.batch_output_bytes {remaining = l.batch_output_bytes - b.output}
	return min(remaining, l.markdown_bytes)
}

// Output arena size for a batch: no more than the batch output cap or every item's cap.
arena_bytes :: proc(l: Limits, count: int) -> u64 {
	return min(l.batch_output_bytes, u64(count) * l.markdown_bytes)
}
