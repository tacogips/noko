package desktopimage

import dd "../desktopdelivery"
import "base:intrinsics"

// Wire order: format, request binding, image ticket layout, app inventory,
// app and image submissions, five signatures, app and image ticket checks,
// execute and open assessments, asset, final measurement, sidecar digest.
// Text uses u32 byte lengths. Integers are big-endian. IDs and digests are raw
// 16 and 32 bytes. Enums and booleans use one byte, modes u16, counts u32,
// and build number and measured lengths u64. No optional trailing sections.
@(private)
Manifest_Writer :: struct {
	bytes: []u8,
	size: int,
	bad: bool,
}

@(private)
manifest_write_bytes :: proc(w: ^Manifest_Writer, bytes: []u8) {
	if w.bad do return
	if len(bytes) > IMAGE_MANIFEST_MAX_BYTES - w.size ||
	   (w.bytes != nil && len(bytes) > len(w.bytes) - w.size) {
		w.bad = true
		return
	}
	if w.bytes != nil do copy(w.bytes[w.size:], bytes)
	w.size += len(bytes)
}

@(private)
manifest_write_uint :: proc(w: ^Manifest_Writer, value: $T) where intrinsics.type_is_unsigned(T) {
	bytes: [size_of(T)]u8
	for &b, i in bytes do b = u8((value >> uint(8 * (len(bytes) - 1 - i))) & 0xff)
	manifest_write_bytes(w, bytes[:])
}

@(private)
manifest_write_text :: proc(w: ^Manifest_Writer, text: string) {
	if len(text) > IMAGE_MANIFEST_MAX_BYTES {
		w.bad = true
		return
	}
	manifest_write_uint(w, u32(len(text)))
	manifest_write_bytes(w, transmute([]u8)text)
}

@(private)
manifest_write_fixed :: proc(w: ^Manifest_Writer, value: $T) {
	bytes := value
	manifest_write_bytes(w, bytes[:])
}

@(private)
Manifest_Reader :: struct { rest: []u8, bad: bool }

@(private)
manifest_read_bytes :: proc(r: ^Manifest_Reader, size: int) -> []u8 {
	if r.bad || size < 0 || size > len(r.rest) {
		r.bad = true
		return nil
	}
	bytes := r.rest[:size]
	r.rest = r.rest[size:]
	return bytes
}

@(private)
manifest_read_uint :: proc(r: ^Manifest_Reader, $T: typeid) -> T where intrinsics.type_is_unsigned(T) {
	value: T
	for b in manifest_read_bytes(r, size_of(T)) do value = (value << 8) | T(b)
	return value
}

@(private)
manifest_read_text :: proc(r: ^Manifest_Reader, max_length: u32) -> string {
	size := manifest_read_uint(r, u32)
	if size > max_length {
		r.bad = true
		return ""
	}
	return string(manifest_read_bytes(r, int(size)))
}

@(private)
manifest_read_fixed :: proc(r: ^Manifest_Reader, $T: typeid) -> (value: T) {
	copy(value[:], manifest_read_bytes(r, len(value)))
	return
}

@(private)
write_manifest_inventory :: proc(w: ^Manifest_Writer, layout: Inventory_Layout, inventory: ^Final_Inventory) {
	manifest_write_uint(w, u8(layout.ticket))
	manifest_write_uint(w, inventory.count)
	for m in inventory.members[:int(inventory.count)] {
		manifest_write_text(w, m.path)
		manifest_write_uint(w, u8(m.kind))
		manifest_write_uint(w, u8(m.role))
		manifest_write_uint(w, m.mode)
		manifest_write_uint(w, m.length)
		manifest_write_fixed(w, m.digest)
	}
	if layout.ticket == .Attribute {
		a := inventory.attribute
		manifest_write_text(w, a.path)
		manifest_write_text(w, a.name)
		manifest_write_uint(w, a.length)
		manifest_write_fixed(w, a.digest)
	}
}

@(private)
read_manifest_inventory :: proc(r: ^Manifest_Reader) -> (Inventory_Layout, Final_Inventory) {
	layout := Inventory_Layout{ticket = App_Ticket_Layout(manifest_read_uint(r, u8))}
	out := Final_Inventory{count = manifest_read_uint(r, u32)}
	expected: u32
	switch layout.ticket {
	case .Separate_File: expected = MAX_FINAL_MEMBERS
	case .Attribute: expected = MAX_FINAL_MEMBERS - 1
	case .Invalid:
	}
	if expected == 0 || out.count != expected {
		r.bad = true
		return {}, {}
	}
	for &m in out.members[:int(out.count)] {
		m.path = manifest_read_text(r, MAX_INVENTORY_PATH)
		m.kind = Inventory_Kind(manifest_read_uint(r, u8))
		m.role = dd.Role(manifest_read_uint(r, u8))
		m.mode = manifest_read_uint(r, u16)
		m.length = manifest_read_uint(r, u64)
		m.digest = manifest_read_fixed(r, dd.Digest)
	}
	if layout.ticket == .Attribute {
		out.attribute.path = manifest_read_text(r, MAX_INVENTORY_PATH)
		out.attribute.name = manifest_read_text(r, MAX_TICKET_ATTRIBUTE_NAME)
		out.attribute.length = manifest_read_uint(r, u64)
		out.attribute.digest = manifest_read_fixed(r, dd.Digest)
		layout.attribute_path, layout.attribute_name = out.attribute.path, out.attribute.name
	}
	return layout, out
}

@(private)
hash_inventory :: proc(layout: Inventory_Layout, inventory: ^Final_Inventory) -> (dd.Digest, dd.Error) {
	domain :: "noko.desktop.image.inventory.v1"
	member_bytes :: 4 + MAX_INVENTORY_PATH + 1 + 1 + 2 + 8 + size_of(dd.Digest)
	attribute_bytes :: 4 + MAX_INVENTORY_PATH + 4 + MAX_TICKET_ATTRIBUTE_NAME + 8 + size_of(dd.Digest)
	buffer: [4 + len(domain) + 1 + 4 + MAX_FINAL_MEMBERS * member_bytes + attribute_bytes]u8
	w := Manifest_Writer{bytes = buffer[:]}
	manifest_write_text(&w, domain)
	write_manifest_inventory(&w, layout, inventory)
	if w.bad do return {}, .Bounds
	return dd.digest_bytes(buffer[:w.size]), .None
}

@(private)
write_manifest_measurement :: proc(w: ^Manifest_Writer, m: Image_Measurement) {
	manifest_write_uint(w, m.length)
	manifest_write_fixed(w, m.digest)
}

@(private)
read_manifest_measurement :: proc(r: ^Manifest_Reader) -> Image_Measurement {
	m: Image_Measurement
	m.length = manifest_read_uint(r, u64)
	m.digest = manifest_read_fixed(r, dd.Digest)
	return m
}

@(private)
write_manifest_submission :: proc(w: ^Manifest_Writer, s: Image_Submission) {
	manifest_write_fixed(w, s.request)
	manifest_write_fixed(w, s.attempt)
	manifest_write_fixed(w, s.id)
	manifest_write_uint(w, u8(s.kind))
	write_manifest_measurement(w, s.input)
	manifest_write_uint(w, u8(s.verdict))
}

@(private)
read_manifest_submission :: proc(r: ^Manifest_Reader) -> Image_Submission {
	s: Image_Submission
	s.request = manifest_read_fixed(r, dd.Digest)
	s.attempt = manifest_read_fixed(r, dd.ID)
	s.id = manifest_read_fixed(r, dd.ID)
	s.kind = Submission_Kind(manifest_read_uint(r, u8))
	s.input = read_manifest_measurement(r)
	s.verdict = Submission_Verdict(manifest_read_uint(r, u8))
	return s
}

@(private)
write_manifest_signature :: proc(w: ^Manifest_Writer, s: Signature_Observation) {
	manifest_write_uint(w, u8(s.target))
	manifest_write_text(w, s.signer)
	manifest_write_text(w, s.team)
	manifest_write_text(w, s.identifier)
	manifest_write_fixed(w, s.leaf)
	manifest_write_fixed(w, s.entitlements)
	manifest_write_fixed(w, s.subject)
	manifest_write_uint(w, u8(s.trust))
	manifest_write_uint(w, u8(s.effective))
	manifest_write_uint(w, u8(s.timestamp))
	manifest_write_uint(w, u8(s.hardened))
}

@(private)
read_manifest_signature :: proc(r: ^Manifest_Reader) -> Signature_Observation {
	s: Signature_Observation
	s.target = Code_Target(manifest_read_uint(r, u8))
	s.signer = manifest_read_text(r, IMAGE_SIGNER_MAX_BYTES)
	s.team = manifest_read_text(r, 10)
	s.identifier = manifest_read_text(r, IMAGE_IDENTIFIER_MAX_BYTES)
	s.leaf = manifest_read_fixed(r, dd.Digest)
	s.entitlements = manifest_read_fixed(r, dd.Digest)
	s.subject = manifest_read_fixed(r, dd.Digest)
	s.trust = Signing_Trust(manifest_read_uint(r, u8))
	s.effective = Effective_Entitlements(manifest_read_uint(r, u8))
	s.timestamp = Check_Verdict(manifest_read_uint(r, u8))
	hardened := manifest_read_uint(r, u8)
	if hardened > 1 do r.bad = true
	s.hardened = hardened == 1
	return s
}

@(private)
write_manifest_ticket :: proc(w: ^Manifest_Writer, t: Ticket_Observation) {
	manifest_write_fixed(w, t.submission)
	manifest_write_fixed(w, t.subject)
	manifest_write_uint(w, u8(t.validation))
}

@(private)
read_manifest_ticket :: proc(r: ^Manifest_Reader) -> Ticket_Observation {
	t: Ticket_Observation
	t.submission = manifest_read_fixed(r, dd.ID)
	t.subject = manifest_read_fixed(r, dd.Digest)
	t.validation = Check_Verdict(manifest_read_uint(r, u8))
	return t
}

@(private)
write_manifest_assessment :: proc(w: ^Manifest_Writer, a: Assessment_Observation) {
	manifest_write_uint(w, u8(a.kind))
	manifest_write_fixed(w, a.subject)
	manifest_write_uint(w, u8(a.verdict))
}

@(private)
read_manifest_assessment :: proc(r: ^Manifest_Reader) -> Assessment_Observation {
	a: Assessment_Observation
	a.kind = Assessment_Kind(manifest_read_uint(r, u8))
	a.subject = manifest_read_fixed(r, dd.Digest)
	a.verdict = Check_Verdict(manifest_read_uint(r, u8))
	return a
}

@(private)
write_image_manifest :: proc(w: ^Manifest_Writer, m: ^Image_Manifest) {
	r, o := &m.request, &m.observations
	manifest_write_text(w, IMAGE_MANIFEST_FORMAT)
	manifest_write_uint(w, u8(r.namespace))
	manifest_write_fixed(w, r.request)
	manifest_write_fixed(w, r.attempt)
	manifest_write_fixed(w, r.build.generation)
	manifest_write_fixed(w, r.build.digest)
	manifest_write_fixed(w, r.bundle.generation)
	manifest_write_fixed(w, r.bundle.digest)
	manifest_write_fixed(w, r.stage_tree)
	manifest_write_fixed(w, r.policy)
	manifest_write_text(w, r.revision)
	manifest_write_text(w, r.version)
	manifest_write_text(w, r.target)
	manifest_write_uint(w, r.build_number)
	manifest_write_uint(w, u8(m.image_layout))
	write_manifest_inventory(w, m.app_layout, &o.inventory)
	write_manifest_submission(w, m.submissions.app)
	write_manifest_submission(w, m.submissions.image)
	for target in Code_Target do write_manifest_signature(w, o.signatures[target])
	write_manifest_ticket(w, o.app_ticket)
	write_manifest_ticket(w, o.image_ticket)
	write_manifest_assessment(w, o.app_assessment)
	write_manifest_assessment(w, o.image_assessment)
	manifest_write_text(w, o.asset)
	write_manifest_measurement(w, o.image)
	manifest_write_fixed(w, o.sidecar)
}

@(private)
read_image_manifest :: proc(bytes: []u8) -> (Image_Manifest, bool) {
	r := Manifest_Reader{rest = bytes}
	if manifest_read_text(&r, len(IMAGE_MANIFEST_FORMAT)) != IMAGE_MANIFEST_FORMAT do return {}, false
	m: Image_Manifest
	b, o := &m.request, &m.observations
	b.namespace = Manifest_Namespace(manifest_read_uint(&r, u8))
	b.request = manifest_read_fixed(&r, dd.Digest)
	b.attempt = manifest_read_fixed(&r, dd.ID)
	b.build.generation = manifest_read_fixed(&r, dd.ID)
	b.build.digest = manifest_read_fixed(&r, dd.Digest)
	b.bundle.generation = manifest_read_fixed(&r, dd.ID)
	b.bundle.digest = manifest_read_fixed(&r, dd.Digest)
	b.stage_tree = manifest_read_fixed(&r, dd.Digest)
	b.policy = manifest_read_fixed(&r, dd.Digest)
	b.revision = manifest_read_text(&r, 40)
	b.version = manifest_read_text(&r, dd.MAX_VERSION_BYTES)
	b.target = manifest_read_text(&r, len(dd.TARGET))
	b.build_number = manifest_read_uint(&r, u64)
	m.image_layout = Image_Ticket_Layout(manifest_read_uint(&r, u8))
	m.app_layout, o.inventory = read_manifest_inventory(&r)
	m.submissions.app = read_manifest_submission(&r)
	m.submissions.image = read_manifest_submission(&r)
	for target in Code_Target do o.signatures[target] = read_manifest_signature(&r)
	o.app_ticket = read_manifest_ticket(&r)
	o.image_ticket = read_manifest_ticket(&r)
	o.app_assessment = read_manifest_assessment(&r)
	o.image_assessment = read_manifest_assessment(&r)
	o.asset = manifest_read_text(&r, IMAGE_ASSET_MAX_BYTES)
	o.image = read_manifest_measurement(&r)
	o.sidecar = manifest_read_fixed(&r, dd.Digest)
	if r.bad || len(r.rest) != 0 do return {}, false
	return m, true
}
