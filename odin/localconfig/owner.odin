package localconfig

// The one configuration image of an adopted ROOT and its pure transitions.
// One signed revision covers membership, selection, global HTTP and every
// member's settings. Descriptor I/O and publication live in owner_darwin.odin.

import ca "../configadmin"

SHARED_FORMAT :: "format=noko-configuration-2\n"
SHARED_MAX_REVISION :: CATALOG_MAX_REVISION
SHARED_MAX_EXTENSION :: 256
@(private)
SHARED_MEMBER_BYTES :: MAX_SETTINGS_BYTES + 96
SHARED_MAX_BYTES :: 512 + CATALOG_MAX_PROFILES * SHARED_MEMBER_BYTES

// Targeted negative controls for the replay gate. Production builds leave this
// empty. Accepted values are fence_order, drop_profile and double_step.
@(private)
OWNER_MUTANT :: #config(LOCALCONFIG_OWNER_MUTANT, "")

Shared_Member :: struct {
	name:       Profile_Name,
	generation: u64,
	settings:   Settings, // revision is 1 here and global HTTP is stripped
}

// About one megabyte. Allocate it.
Shared :: struct {
	revision:    i64,
	active:      Profile_Name,
	port:        u16, // 0 means unset
	enabled:     ca.Tri,
	extension:   [SHARED_MAX_EXTENSION]u8, // opaque and preserved
	extension_n: int,
	count:       int,
	members:     [CATALOG_MAX_PROFILES]Shared_Member,
}

Owner_Outcome :: enum u8 {
	Admit,
	Denied,
	Conflict,
	Exhausted,
	Invalid,
	Unavailable,
	Io,
	Uncertain,
}

// The ordered comparisons proved in proofs/Owner.lean. Exhaustion precedes the
// fence. The request values are compared raw.
owner_fence :: proc(stored: i64, active: string, expected_revision: i64, expected_profile: string, has_profile: bool) -> Owner_Outcome {
	if OWNER_MUTANT == "fence_order" && expected_revision != stored {return .Conflict}
	if stored >= SHARED_MAX_REVISION {return .Exhausted}
	if expected_revision != stored {return .Conflict}
	if OWNER_MUTANT != "drop_profile" && has_profile && expected_profile != active {return .Conflict}
	return .Admit
}

@(private)
owner_step :: proc(s: ^Shared) {
	s.revision += 2 if OWNER_MUTANT == "double_step" else 1
}

shared_find :: proc(s: ^Shared, name: string) -> (index: int, found: bool) {
	for i in 0 ..< s.count {
		have := name_string(&s.members[i].name)
		if have == name {return i, true}
		if have > name {return i, false}
	}
	return s.count, false
}

shared_catalog :: proc(s: ^Shared, out: ^Catalog) {
	out^ = {}
	out.revision, out.active, out.count = s.revision, s.active, s.count
	for i in 0 ..< s.count {
		out.members[i] = {name = s.members[i].name, generation = s.members[i].generation}
	}
}

// The settings that every reader of one member sees: the shared revision and
// the global HTTP values merged into the member's record.
shared_project :: proc(s: ^Shared, index: int) -> (out: Settings, ok: bool) {
	out = s.members[index].settings
	out.revision = u64(s.revision)
	if s.port == 0 && s.enabled == .Unset {return out, true}
	source := out.admin
	record: ca.Record
	if !ca.decode(admin_string(&source), &record) {return {}, false}
	record.port, record.enabled = s.port, s.enabled
	buf: [ca.MAX_RECORD_BYTES]u8
	n, fits := ca.encode(&record, buf[:])
	if !fits || !set_admin(&out.admin, string(buf[:n])) {return {}, false}
	return out, true
}

// Take one member's settings back. HTTP values move to the global fields.
@(private)
shared_absorb :: proc(s: ^Shared, index: int, settings: ^Settings) -> bool {
	member := &s.members[index]
	member.settings = settings^
	member.settings.revision = 1
	if settings.admin.n == 0 {return true}
	source := settings.admin
	record: ca.Record
	if !ca.decode(admin_string(&source), &record) {return false}
	if record.port != 0 {s.port = record.port}
	if record.enabled != .Unset {s.enabled = record.enabled}
	record.port, record.enabled = 0, .Unset
	buf: [ca.MAX_RECORD_BYTES]u8
	n, fits := ca.encode(&record, buf[:])
	return fits && set_admin(&member.settings.admin, string(buf[:n]))
}

// Replace one member's settings and advance once.
shared_store :: proc(s: ^Shared, index: int, settings: ^Settings) -> Owner_Outcome {
	if index < 0 || index >= s.count {return .Invalid}
	if !leaves_distinct(settings) {return .Invalid}
	if !shared_absorb(s, index, settings) {return .Unavailable}
	owner_step(s)
	return .Admit
}

// A fresh member copies the active color and assistant choice. Workflow paths,
// instances and data leaves start from defaults and no file is copied.
shared_create :: proc(s: ^Shared, name: string, generation: u64) -> Owner_Outcome {
	index, found := shared_find(s, name)
	member_name, named := profile_name(name)
	if !named || found || s.count >= CATALOG_MAX_PROFILES || generation == 0 {return .Invalid}
	active_index, has_active := shared_find(s, name_string(&s.active))
	if !has_active {return .Io}
	source := s.members[active_index].settings.admin
	settings := initial_settings()
	settings.color = s.members[active_index].settings.color
	if source.n > 0 {
		record: ca.Record
		if !ca.decode(admin_string(&source), &record) {return .Io}
		fresh := ca.Record{assistance = record.assistance, vendor = record.vendor, model = record.model}
		buf: [ca.MAX_RECORD_BYTES]u8
		n, fits := ca.encode(&fresh, buf[:])
		if !fits || !set_admin(&settings.admin, string(buf[:n])) {return .Unavailable}
	}
	for i := s.count; i > index; i -= 1 {
		s.members[i] = s.members[i - 1]
	}
	s.members[index] = {name = member_name, generation = generation, settings = settings}
	s.count += 1
	owner_step(s)
	return .Admit
}

shared_switch :: proc(s: ^Shared, name: string) -> Owner_Outcome {
	index, found := shared_find(s, name)
	if !found {return .Invalid}
	s.active = s.members[index].name
	owner_step(s)
	return .Admit
}

// Unlink an inactive member. Its files and generation are never reused.
shared_remove :: proc(s: ^Shared, name: string) -> Owner_Outcome {
	index, found := shared_find(s, name)
	if !found || name == name_string(&s.active) {return .Invalid}
	for i in index ..< s.count - 1 {
		s.members[i] = s.members[i + 1]
	}
	s.count -= 1
	s.members[s.count] = {}
	owner_step(s)
	return .Admit
}

@(private)
Image_Writer :: struct {
	dst:  []u8,
	n:    int,
	full: bool,
}

@(private)
image_raw :: proc(w: ^Image_Writer, text: string) {
	if w.full || len(text) > len(w.dst) - w.n {
		w.full = true
		return
	}
	w.n += copy(w.dst[w.n:], text)
}

@(private)
image_field :: proc(w: ^Image_Writer, text: string) {
	digits: [20]u8
	image_raw(w, format_u64(&digits, u64(len(text))))
	image_raw(w, ":")
	image_raw(w, text)
}

@(private)
image_number :: proc(w: ^Image_Writer, v: u64) {
	digits: [20]u8
	image_field(w, format_u64(&digits, v))
}

// Canonical length-delimited rendering. False when it does not fit.
render_shared :: proc(s: ^Shared, dst: []u8) -> (int, bool) {
	w := Image_Writer{dst = dst}
	image_raw(&w, SHARED_FORMAT)
	image_number(&w, u64(s.revision))
	image_field(&w, name_string(&s.active))
	if s.port == 0 {image_field(&w, "")} else {image_number(&w, u64(s.port))}
	image_field(&w, "" if s.enabled == .Unset else ("1" if s.enabled == .True else "0"))
	image_field(&w, string(s.extension[:s.extension_n]))
	image_number(&w, u64(s.count))
	for i in 0 ..< s.count {
		member := &s.members[i]
		image_field(&w, name_string(&member.name))
		hex: [CATALOG_GENERATION_DIGITS]u8
		image_field(&w, format_generation(&hex, member.generation))
		settings: [MAX_SETTINGS_BYTES]u8
		n := render_settings(&member.settings, &settings)
		image_field(&w, string(settings[:n]))
	}
	return w.n, !w.full
}

@(private)
image_take :: proc(text: string, pos: ^int) -> (value: string, ok: bool) {
	length, digits := 0, 0
	for pos^ < len(text) && text[pos^] >= '0' && text[pos^] <= '9' {
		length = length * 10 + int(text[pos^] - '0')
		digits += 1
		pos^ += 1
		if length > MAX_SETTINGS_BYTES {return "", false}
	}
	if digits == 0 || pos^ >= len(text) || text[pos^] != ':' {return "", false}
	pos^ += 1
	if length > len(text) - pos^ {return "", false}
	value = text[pos^:pos^ + length]
	pos^ += length
	return value, true
}

@(private)
image_take_number :: proc(text: string, pos: ^int, limit: u64) -> (v: u64, ok: bool) {
	field := image_take(text, pos) or_return
	v = parse_revision(field) or_return
	return v, v <= limit
}

// Strict admission. scratch holds the canonical re-rendering and must be at
// least as long as data.
parse_shared :: proc(data: []u8, out: ^Shared, scratch: []u8) -> bool {
	out^ = {}
	text := string(data)
	if len(data) > SHARED_MAX_BYTES || len(scratch) < len(data) {return false}
	if len(text) <= len(SHARED_FORMAT) || text[:len(SHARED_FORMAT)] != SHARED_FORMAT {return false}
	pos := len(SHARED_FORMAT)
	out.revision = i64(image_take_number(text, &pos, u64(SHARED_MAX_REVISION)) or_return)
	active := image_take(text, &pos) or_return
	out.active = profile_name(active) or_return
	port := image_take(text, &pos) or_return
	if port != "" {
		v := parse_revision(port) or_return
		if v > 65535 {return false}
		out.port = u16(v)
	}
	enabled := image_take(text, &pos) or_return
	switch enabled {
	case "": out.enabled = .Unset
	case "0": out.enabled = .False
	case "1": out.enabled = .True
	case: return false
	}
	extension := image_take(text, &pos) or_return
	if len(extension) > SHARED_MAX_EXTENSION {return false}
	out.extension_n = copy(out.extension[:], extension)
	count := image_take_number(text, &pos, u64(CATALOG_MAX_PROFILES)) or_return
	for i in 0 ..< int(count) {
		member := &out.members[i]
		name := image_take(text, &pos) or_return
		member.name = profile_name(name) or_return
		generation := image_take(text, &pos) or_return
		member.generation = parse_generation(generation) or_return
		settings := image_take(text, &pos) or_return
		parsed, reason := parse_settings(transmute([]u8)settings)
		if reason != .None {return false}
		member.settings = parsed
		out.count += 1
	}
	catalog: Catalog
	shared_catalog(out, &catalog)
	if pos != len(text) || !valid_catalog(&catalog) {return false}
	n, fits := render_shared(out, scratch)
	return fits && string(scratch[:n]) == text
}
