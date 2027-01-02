#+build darwin
package imagenative

import "core:strings"
import "core:sys/posix"
import di ".."
import dd "../../desktopdelivery"

#assert(size_of(posix.dev_t) == 4 && size_of(posix.ino_t) == 8)
#assert(size_of(posix.mode_t) == 2 && size_of(posix.nlink_t) == 2)
#assert(size_of(posix.uid_t) == 4 && size_of(posix.gid_t) == 4)
#assert(size_of(posix.off_t) == 8 && size_of(int) == 8)
#assert(size_of(type_of((posix.timespec{}).tv_sec)) == 8)
#assert(size_of(type_of((posix.timespec{}).tv_nsec)) == 8)
#assert(size_of(dd.ID) == 16 && size_of(dd.Digest) == 32)
#assert(di.MAX_INVENTORY_PATH == 255 && di.MAX_TICKET_ATTRIBUTE_NAME == 127)

@(private)
Approval_Pin_Row :: enum {
	Active, Inactive, Candidate_Image,
}

@(private)
approval_pin_width :: proc($T: typeid) -> int {
	when T == Held_File_Stamp do return 98
	else when T == Held_Metadata_Stamp do return 33
	else when T == Held_Metadata_Binding do return 352
	else when T == Held_Metadata_Pin do return 421
	else when T == Held_File_Pin do return 978
	else when T == Held_Set_Directory do return 519
	else when T == Held_Set_File do return 1399
	else do #assert(false, "unsupported Profile 2 pin value")
}

// Equal-width signed/unsigned casts preserve the two's-complement wire bits.
@(private = "file")
approval_pin_int :: proc(c: ^Approval_Cursor, value: i64) -> i64 {
	return i64(approval_uint(c, u64(value)))
}

@(private = "file")
approval_pin_timespec :: proc(c: ^Approval_Cursor, value: posix.timespec) -> posix.timespec {
	sec := approval_pin_int(c, i64(value.tv_sec))
	nsec := approval_pin_int(c, i64(value.tv_nsec))
	if nsec < 0 || nsec > 999_999_999 {
		c.bad = true
		return {}
	}
	return {type_of(value.tv_sec)(sec), type_of(value.tv_nsec)(nsec)}
}

@(private = "file")
approval_pin_stat :: proc(c: ^Approval_Cursor, value: Held_File_Stamp) -> Held_File_Stamp {
	s: Held_File_Stamp
	s.id = approval_id_fields(c, value.id)
	mode := approval_uint(c, transmute(u16)value.mode)
	s.mode = transmute(posix.mode_t)mode
	s.uid = posix.uid_t(approval_uint(c, u32(value.uid)))
	s.gid = posix.gid_t(approval_uint(c, u32(value.gid)))
	s.length = posix.off_t(approval_pin_int(c, i64(value.length)))
	links := approval_uint(c, u64(value.links))
	s.modified = approval_pin_timespec(c, value.modified)
	s.changed = approval_pin_timespec(c, value.changed)
	s.created = approval_pin_timespec(c, value.created)
	s.flags = approval_uint(c, value.flags)
	s.generation = approval_uint(c, value.generation)
	if !root_pin_valid(s.id) || mode & 0o7000 != 0 ||
	   !(posix.S_ISREG(s.mode) || posix.S_ISDIR(s.mode)) ||
	   links == 0 || links > u64(max(u16)) || (posix.S_ISREG(s.mode) && links != 1) ||
	   s.length < 0 || s.flags != 0 {
		c.bad = true
		return {}
	}
	s.links = posix.nlink_t(links)
	return s
}

@(private = "file")
approval_pin_stamp :: proc(c: ^Approval_Cursor, value: Held_Metadata_Stamp) -> Held_Metadata_Stamp {
	s := approval_stamp_fields(c, {value.tag, value.digest})
	return {s.tag, s.digest}
}

// Return the length of a fixed spelling. The first NUL begins the zero tail;
// at full capacity there is no terminator.
@(private = "file")
approval_pin_text_length :: proc(c: ^Approval_Cursor, bytes: []u8) -> int {
	n := strings.index_byte(string(bytes), 0)
	if n < 0 do return len(bytes)
	for b in bytes[n:] {
		if b != 0 do c.bad = true
	}
	return n
}

@(private = "file")
approval_pin_binding :: proc(c: ^Approval_Cursor, value: Held_Metadata_Binding) -> Held_Metadata_Binding {
	b := Held_Metadata_Binding{
		approval_fixed(c, value.run), approval_fixed(c, value.attempt),
		approval_fixed(c, value.request),
		approval_id_fields(c, value.root), approval_id_fields(c, value.parent),
		approval_fixed(c, value.slot), approval_enum(c, value.kind),
	}
	n := approval_pin_text_length(c, b.slot[:])
	if b.run == {} || b.attempt == {} || b.request == {} ||
	   !root_pin_valid(b.root) || !root_pin_valid(b.parent) || b.root.device != b.parent.device ||
	   (b.kind != .File && b.kind != .Directory) {
		c.bad = true
	}
	if n == 0 {
		if b.kind != .Directory do c.bad = true
		return b
	}
	// The slot is relative to the issuance root. Its exact route and the
	// expected parent come from the independent owner of the enclosing value.
	remaining := string(b.slot[:n])
	for {
		slash := strings.index_byte(remaining, '/')
		part := remaining if slash < 0 else remaining[:slash]
		if !engine_leaf(part) {
			c.bad = true
			break
		}
		if slash < 0 do break
		remaining = remaining[slash+1:]
	}
	return b
}

@(private = "file")
approval_pin_creation :: proc(c: ^Approval_Cursor, value: Held_Metadata_Pin) -> Held_Metadata_Pin {
	p := Held_Metadata_Pin{
		binding = approval_pin_binding(c, value.binding),
		identity = {
			approval_id_fields(c, value.identity.id),
			approval_uint(c, value.identity.generation),
			approval_pin_timespec(c, value.identity.birth),
		},
		stamp = approval_pin_stamp(c, value.stamp),
	}
	id := p.identity.id
	if !root_pin_valid(id) || id.device != p.binding.root.device ||
	   p.binding.slot[0] == 0 || id == p.binding.root || id == p.binding.parent {
		c.bad = true
	}
	return p
}

@(private = "file")
approval_pin_measurement :: proc(c: ^Approval_Cursor, value: Held_File_Content, optional := false) -> Held_File_Content {
	m := approval_measurement_fields(c, {value.length, value.digest}, optional)
	return {m.length, m.digest}
}

@(private = "file")
approval_pin_file_pin :: proc(c: ^Approval_Cursor, value: Held_File_Pin) -> Held_File_Pin {
	p := Held_File_Pin{
		parent = approval_id_fields(c, value.parent),
		id = approval_id_fields(c, value.id),
		content = approval_pin_measurement(c, value.content),
		ticket = approval_pin_measurement(c, value.ticket, true),
		leaf = approval_fixed(c, value.leaf),
		ticket_name = approval_fixed(c, value.ticket_name),
		stamp = approval_pin_stat(c, value.stamp),
		provenance = approval_pin_stamp(c, value.provenance),
		binding = approval_pin_binding(c, value.binding),
		ticket_mode = approval_enum(c, value.ticket_mode),
	}
	leaf_len := approval_pin_text_length(c, p.leaf[:])
	slot_len := approval_pin_text_length(c, p.binding.slot[:])
	leaf, slot := string(p.leaf[:leaf_len]), string(p.binding.slot[:slot_len])
	if p.id != p.stamp.id || p.id == p.parent || p.id == p.binding.root ||
	   p.id.device != p.parent.device || p.parent != p.binding.parent ||
	   p.binding.kind != .File || !engine_leaf(leaf) ||
	   leaf != slot[strings.last_index_byte(slot, '/')+1:] ||
	   p.stamp.mode != posix.S_IFREG | transmute(posix.mode_t)u16(0o600) ||
	   p.stamp.length <= 0 || p.content.length != u64(p.stamp.length) ||
	   p.content.length > HELD_SET_IMAGE_LIMIT ||
	   p.ticket_mode != .No_Ticket || p.ticket != {} || p.ticket_name != {} {
		c.bad = true
	}
	return p
}

// Composable fixed fields for future Profile 2 records. The enclosing grammar
// chooses the row before any bytes are read. Local equality of repeated fields
// does not replace comparison to independently retained material or pins.
@(private)
approval_pin_fields :: proc(c: ^Approval_Cursor, value: $T, row := Approval_Pin_Row.Active) -> T {
	width := approval_pin_width(T)
	switch row {
	case .Inactive:
		// All encoded fields of the inactive row are zero. Compare the entire
		// typed input too, so encoding cannot silently drop a populated field.
		if value != {} do c.bad = true
		zero: [1399]u8
		approval_literal(c, string(zero[:width]))
		return {}
	case .Candidate_Image:
		when T != Held_Set_File {
			c.bad = true
			return {}
		}
	case .Active:
	case:
		c.bad = true
		return {}
	}

	when T == Held_File_Stamp {
		return approval_pin_stat(c, value)
	} else when T == Held_Metadata_Stamp {
		return approval_pin_stamp(c, value)
	} else when T == Held_Metadata_Binding {
		return approval_pin_binding(c, value)
	} else when T == Held_Metadata_Pin {
		return approval_pin_creation(c, value)
	} else when T == Held_File_Pin {
		return approval_pin_file_pin(c, value)
	} else when T == Held_Set_Directory {
		s := approval_pin_stat(c, value.stat)
		p := approval_pin_creation(c, value.creation)
		if s.mode != posix.S_IFDIR | transmute(posix.mode_t)u16(0o700) ||
		   p.binding.kind != .Directory || p.identity != held_set_identity(s) {
			c.bad = true
		}
		return {s, p}
	} else when T == Held_Set_File {
		f := approval_pin_file_pin(c, value.local_pin)
		if row == .Candidate_Image {
			approval_pin_fields(c, value.creation, .Inactive)
			if f.provenance != HELD_METADATA_ABSENT do c.bad = true
			return {f, {}}
		}
		p := approval_pin_creation(c, value.creation)
		if p.binding != f.binding || p.identity != held_set_identity(f.stamp) || p.stamp != f.provenance {
			c.bad = true
		}
		return {f, p}
	}
}

// Exact standalone value codecs. Decode yields an independent value with no
// borrowed storage. Encode measures with nil and validates before writing.
@(private)
approval_pin_decode :: proc($T: typeid, bytes: []u8, row := Approval_Pin_Row.Active) -> (T, dd.Error) {
	width := approval_pin_width(T)
	if len(bytes) > width do return {}, .Bounds
	if len(bytes) < width do return {}, .Record
	c := Approval_Cursor{input = bytes, reading = true, limit = width}
	value := approval_pin_fields(&c, T{}, row)
	if c.bad || c.at != width do return {}, .Record
	c = {input = bytes, comparing = true, limit = width}
	approval_pin_fields(&c, value, row)
	if c.bad || c.at != width do return {}, .Record
	return value, .None
}

@(private)
approval_pin_encode :: proc(buffer: []u8, value: $T, row := Approval_Pin_Row.Active) -> (int, dd.Error) {
	width := approval_pin_width(T)
	count := Approval_Cursor{limit = width}
	approval_pin_fields(&count, value, row)
	if count.bad || count.at != width do return 0, .Record
	if buffer == nil do return width, .None
	if len(buffer) < width do return 0, .Bounds
	c := Approval_Cursor{output = buffer, limit = width}
	approval_pin_fields(&c, value, row)
	if c.bad || c.at != width do return 0, .Record
	return width, .None
}
