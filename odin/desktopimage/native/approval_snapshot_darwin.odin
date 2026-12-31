#+build darwin

package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:strings"
import "core:unicode/utf8"

@(private)
Approval_Snapshot :: struct {
	origin: Engine_Boundary,
	evidence: Held_Set_Evidence,
}

@(private)
Approval_Revision :: struct {
	effect: di.Effect,
	invocation: dd.ID,
	pin: Held_File_Pin,
}

@(private)
APPROVAL_MATERIAL_BYTES :: 748
@(private)
APPROVAL_SNAPSHOT_BASE_BYTES :: 7736
@(private)
APPROVAL_SNAPSHOT_MAX_BYTES :: APPROVAL_SNAPSHOT_BASE_BYTES + 255
@(private)
APPROVAL_REVISION_BYTES :: 995

#assert(dd.MAX_VERSION_BYTES == 128)
#assert(int(Engine_Files_At.Candidate) == 1 && int(Engine_Files_At.Copy) == 2 &&
        int(Engine_Files_At.Copy_With_Cask) == 3 && int(Engine_Files_At.Sealed) == 4 &&
        int(Engine_Files_At.Durable) == 5)

@(private = "file")
approval_snapshot_length :: proc(c: ^Approval_Cursor, n, low, high: int) -> int {
	encoded: u32
	if !c.reading {
		if n < low || n > high {
			c.bad = true
			return 0
		}
		encoded = u32(n)
	}
	length := int(approval_uint(c, encoded))
	if length < low || length > high {
		c.bad = true
		return 0
	}
	return length
}

@(private = "file")
approval_snapshot_fixed_text :: proc(bytes: []u8, n: int) -> bool {
	if strings.index_byte(string(bytes[:n]), 0) >= 0 do return false
	for b in bytes[n:] {
		if b != 0 do return false
	}
	return true
}

@(private = "file")
approval_snapshot_destination :: proc(leaf: string) -> bool {
	if !engine_leaf(leaf) || !utf8.valid_string(leaf) do return false
	for prefix in ([3]string{"candidate-", "copy-", "work-"}) {
		if len(leaf) >= len(prefix) && strings.equal_fold(leaf[:len(prefix)], prefix) do return false
	}
	return true
}

@(private)
approval_snapshot_material_fields :: proc(c: ^Approval_Cursor, v: Held_Set_Material) -> Held_Set_Material {
	start := c.at
	m := v
	m.at = approval_enum(c, m.at)
	m.run = approval_fixed(c, m.run)
	m.attempt = approval_fixed(c, m.attempt)
	m.request = approval_fixed(c, m.request)
	m.uid = type_of(m.uid)(approval_uint(c, u32(m.uid)))
	m.version_len = approval_snapshot_length(c, m.version_len, 1, len(m.version))
	m.version = approval_fixed(c, m.version)
	m.destination_len = approval_snapshot_length(c, m.destination_len, 0, len(m.destination))
	m.destination = approval_fixed(c, m.destination)
	m.parent = approval_id_fields(c, m.parent)
	m.expected = approval_set_fields(c, m.expected)

	if c.bad do return {}
	if c.at - start != APPROVAL_MATERIAL_BYTES ||
	   m.at < .Candidate || m.at > .Durable || m.run == {} || m.attempt == {} || m.request == {} ||
	   !approval_snapshot_fixed_text(m.version[:], m.version_len) ||
	   !approval_snapshot_fixed_text(m.destination[:], m.destination_len) ||
	   m.expected.parent != m.parent || !engine_set_valid(m.expected, m.at >= .Copy_With_Cask) ||
	   m.expected.image.size > HELD_SET_IMAGE_LIMIT {
		c.bad = true
		return {}
	}
	if _, err := dd.short_version(string(m.version[:m.version_len])); err != .None do c.bad = true
	if m.at == .Durable {
		if !approval_snapshot_destination(string(m.destination[:m.destination_len])) do c.bad = true
	} else if m.destination_len != 0 {
		c.bad = true
	}
	return m
}

@(private = "file")
approval_snapshot_binding :: proc(m: ^Held_Set_Material, root, parent: dd.Root_ID,
                                  slot: string, kind: Held_Metadata_Kind) -> Held_Metadata_Binding {
	b := Held_Metadata_Binding{m.run, m.attempt, m.request, root, parent, {}, kind}
	copy(b.slot[:], slot)
	return b
}

@(private = "file")
approval_snapshot_set_matches :: proc(e: ^Held_Set_Evidence) -> bool {
	m := &e.material
	s := &m.expected
	if e.parent_stat.id != m.parent || e.root.stat.id != s.root ||
	   held_set_profile(e.parent_stat, m.uid, .Parent) != .None ||
	   held_set_profile(e.root.stat, m.uid, .Root) != .None {
		return false
	}

	root_slot: [len("candidate-") + 32]u8
	n := copy(root_slot[:], "candidate-" if m.at == .Candidate else "copy-")
	hex := "0123456789abcdef"
	for b, i in m.attempt {
		root_slot[n + 2*i], root_slot[n + 2*i + 1] = hex[b >> 4], hex[b & 15]
	}
	if e.root.creation.binding != approval_snapshot_binding(m, s.parent, s.parent, string(root_slot[:n+32]), .Directory) {
		return false
	}

	with_cask := m.at >= .Copy_With_Cask
	if with_cask &&
	   (e.casks.stat.id != s.casks_dir || held_set_profile(e.casks.stat, m.uid, .Casks) != .None ||
	    e.casks.creation.binding != approval_snapshot_binding(m, s.root, s.root, "Casks", .Directory)) {
		return false
	}

	asset_buffer: [di.IMAGE_ASSET_MAX_BYTES + len(ENGINE_CHECKSUM_SUFFIX)]u8
	n = copy(asset_buffer[:], "noko-app-")
	n += copy(asset_buffer[n:], m.version[:m.version_len])
	n += copy(asset_buffer[n:], "-darwin-arm64.dmg")
	copy(asset_buffer[n:], ENGINE_CHECKSUM_SUFFIX)
	slots := [4]string{string(asset_buffer[:n]), string(asset_buffer[:n+len(ENGINE_CHECKSUM_SUFFIX)]),
	                    ENGINE_MANIFEST_NAME, ENGINE_CASK_PATH}
	pins := [4]^Held_Set_File{&e.image, &e.checksum, &e.manifest, &e.cask}
	files := [4]Engine_File{s.image, s.checksum, s.manifest, s.cask}
	roles := HELD_SET_FILES
	for i in 0 ..< (4 if with_cask else 3) {
		p := &pins[i].local_pin
		f := files[i]
		parent := s.casks_dir if i == 3 else s.root
		if p.id != f.id || p.content != (Held_File_Content{f.size, f.digest}) ||
		   held_set_profile(p.stamp, m.uid, roles[i]) != .None ||
		   p.binding != approval_snapshot_binding(m, s.root, parent, slots[i], .File) {
			return false
		}
	}
	return true
}

// The enclosing consumer checks the origin and full values against its
// independently retained registration, parent chain and immutable observations.
@(private)
approval_snapshot_fields :: proc(c: ^Approval_Cursor, value: Approval_Snapshot) -> Approval_Snapshot {
	start := c.at
	v := value
	g := approval_grant_fields(c, v.origin.grant)
	effect := approval_enum(c, v.origin.step)
	v.origin = {g, effect}

	e := &v.evidence
	e.material = approval_snapshot_material_fields(c, e.material)
	if c.bad do return {}
	m := &e.material
	#partial switch m.at {
	case .Candidate:
		if g.operation != .Produce || effect != .Candidate_Close do c.bad = true
	case .Sealed:
		if g.operation != .Handoff || effect != .Seal_Set do c.bad = true
	case .Durable:
		if g.operation != .Handoff || effect != .Durable_Reopen ||
		   string(m.destination[:m.destination_len]) != g.destination.leaf {
			c.bad = true
		}
	case:
		c.bad = true
	}
	if c.bad do return {}
	if m.run != g.run || m.attempt != g.attempt || m.request != g.request || m.parent != g.parent ||
	   (g.operation == .Handoff &&
	    (g.manifest != m.expected.manifest.digest || !approval_snapshot_destination(g.destination.leaf))) {
		c.bad = true
		return {}
	}

	image_row := Approval_Pin_Row.Candidate_Image if m.at == .Candidate else Approval_Pin_Row.Active
	cask_row := Approval_Pin_Row.Inactive if m.at == .Candidate else Approval_Pin_Row.Active
	e.parent_stat = approval_pin_fields(c, e.parent_stat)
	e.root = approval_pin_fields(c, e.root)
	e.image = approval_pin_fields(c, e.image, image_row)
	e.checksum = approval_pin_fields(c, e.checksum)
	e.manifest = approval_pin_fields(c, e.manifest)
	e.casks = approval_pin_fields(c, e.casks, cask_row)
	e.cask = approval_pin_fields(c, e.cask, cask_row)
	if c.bad || c.at - start != APPROVAL_SNAPSHOT_BASE_BYTES + len(g.destination.leaf) ||
	   !approval_snapshot_set_matches(e) {
		c.bad = true
		return {}
	}
	return v
}

@(private)
approval_revision_fields :: proc(c: ^Approval_Cursor, value: Approval_Revision) -> Approval_Revision {
	start := c.at
	v := value
	v.effect = approval_enum(c, v.effect)
	v.invocation = approval_fixed(c, v.invocation)
	v.pin = approval_pin_fields(c, v.pin)
	if c.bad do return {}

	p := &v.pin
	n := strings.index_byte(string(p.leaf[:]), 0)
	leaf := string(p.leaf[:]) if n < 0 else string(p.leaf[:n])
	prefix, suffix :: "noko-app-", "-darwin-arm64.dmg"
	if c.at - start != APPROVAL_REVISION_BYTES || v.invocation == {} ||
	   (v.effect != .Create_Dmg && v.effect != .Sign_Dmg && v.effect != .Dmg_Staple) ||
	   p.provenance != HELD_METADATA_ABSENT || p.binding.root != p.parent || p.binding.slot != p.leaf ||
	   len(leaf) <= len(prefix) + len(suffix) ||
	   !strings.has_prefix(leaf, prefix) || !strings.has_suffix(leaf, suffix) {
		c.bad = true
		return {}
	}
	if _, err := dd.short_version(leaf[len(prefix):len(leaf)-len(suffix)]); err != .None do c.bad = true
	return v
}

@(private = "file")
approval_snapshot_value_fields :: proc(c: ^Approval_Cursor, value: $T) -> T {
	when T == Held_Set_Material do return approval_snapshot_material_fields(c, value)
	else when T == Approval_Snapshot do return approval_snapshot_fields(c, value)
	else when T == Approval_Revision do return approval_revision_fields(c, value)
	else do #assert(false, "unsupported Profile 2 evidence value")
}

@(private = "file")
approval_snapshot_size_range :: proc($T: typeid) -> (int, int) {
	when T == Held_Set_Material do return APPROVAL_MATERIAL_BYTES, APPROVAL_MATERIAL_BYTES
	else when T == Approval_Snapshot do return APPROVAL_SNAPSHOT_BASE_BYTES, APPROVAL_SNAPSHOT_MAX_BYTES
	else when T == Approval_Revision do return APPROVAL_REVISION_BYTES, APPROVAL_REVISION_BYTES
	else do #assert(false, "unsupported Profile 2 evidence value")
}

// Decode exactly one value. Material and Revision are owned values. A
// Snapshot's grant destination leaf borrows bytes for as long as it is used.
@(private)
approval_snapshot_decode :: proc($T: typeid, bytes: []u8) -> (T, dd.Error) {
	low, high := approval_snapshot_size_range(T)
	if len(bytes) > high do return {}, .Bounds
	if len(bytes) < low do return {}, .Record
	c := Approval_Cursor{input = bytes, reading = true, limit = len(bytes)}
	value := approval_snapshot_value_fields(&c, T{})
	if c.bad || c.at != len(bytes) do return {}, .Record
	c = {input = bytes, comparing = true, limit = len(bytes)}
	approval_snapshot_value_fields(&c, value)
	if c.bad || c.at != len(bytes) do return {}, .Record
	return value, .None
}

// Measure with nil. Otherwise use storage disjoint from any borrowed leaf.
// Validate the entire value before writing any bytes.
@(private)
approval_snapshot_encode :: proc(buffer: []u8, value: $T) -> (int, dd.Error) {
	low, high := approval_snapshot_size_range(T)
	count := Approval_Cursor{limit = high}
	approval_snapshot_value_fields(&count, value)
	if count.bad || count.at < low do return 0, .Record
	if buffer == nil do return count.at, .None
	if len(buffer) < count.at do return 0, .Bounds
	c := Approval_Cursor{output = buffer, limit = count.at}
	approval_snapshot_value_fields(&c, value)
	if c.bad || c.at != count.at do return 0, .Record
	return c.at, .None
}

@(private)
approval_revision_decode :: proc(bytes: []u8) -> (Approval_Revision, dd.Error) {
	return approval_snapshot_decode(Approval_Revision, bytes)
}

@(private)
approval_revision_encode :: proc(buffer: []u8, value: Approval_Revision) -> (int, dd.Error) {
	return approval_snapshot_encode(buffer, value)
}
