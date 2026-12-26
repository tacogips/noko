package localconfig

// The profile catalog of one private ROOT: the active profile name, a revision
// that only membership and selection writes advance and 1 to 256 members. This
// file is pure. It holds the decision and the strict index codec. Descriptor
// I/O and publication live in catalog_darwin.odin. Per-profile settings keep
// their own u64 revision.

CATALOG_MAX_PROFILES :: 256
CATALOG_MAX_REVISION :: i64(2147483647)
CATALOG_MAX_BYTES :: 32768
CATALOG_FORMAT :: "format=noko-profiles-1\n"
CATALOG_NAME :: ".profiles"
// Lowercase hex digits of one store generation.
CATALOG_GENERATION_DIGITS :: 16
// The only member that may name the original ROOT/default store.
CATALOG_DEFAULT_PROFILE :: "default"

// Mutants exist only for the replay negative controls. The empty default
// compiles every mutant branch out.
CATALOG_MUTANT :: #config(LOCALCONFIG_CATALOG_MUTANT, "")

Profile_Name :: struct {
	buf: [MAX_NAME]u8,
	n:   u8,
}

// generation 0 is the original ROOT/default store.
Catalog_Member :: struct {
	name:       Profile_Name,
	generation: u64,
}

// members[:count] are strictly ascending by name in byte order.
Catalog :: struct {
	revision: i64,
	active:   Profile_Name,
	count:    int,
	members:  [CATALOG_MAX_PROFILES]Catalog_Member,
}

Catalog_Op :: enum u8 {
	Create,
	Switch,
	Remove,
}

Catalog_Reason :: enum u8 {
	None,
	Invalid_Operation, // bad name or range, duplicate, full, missing or active
	Exhausted, // the revision cannot be incremented
	Conflict, // expected revision or expected profile is stale
	Busy, // an exclusive lock was not obtained
	IO, // unsafe, corrupt or failed storage before publication
	Uncertain, // renamed, but the ROOT sync failed
}

Catalog_Input :: struct {
	op:                Catalog_Op,
	expected_revision: i64,
	expected_profile:  string,
	name:              string,
}

profile_name :: proc(s: string) -> (p: Profile_Name, ok: bool) {
	if !valid_name(s) {return {}, false}
	copy(p.buf[:], s)
	p.n = u8(len(s))
	return p, true
}

name_string :: proc(p: ^Profile_Name) -> string {
	return string(p.buf[:p.n])
}

// Index of name, or the insertion point with found false.
catalog_find :: proc(c: ^Catalog, name: string) -> (index: int, found: bool) {
	for i in 0 ..< c.count {
		have := name_string(&c.members[i].name)
		if have == name {return i, true}
		if have > name {return i, false}
	}
	return c.count, false
}

// The state before any publication: revision 0 with the single active default.
catalog_initial :: proc(c: ^Catalog) {
	c^ = {}
	c.active, _ = profile_name(CATALOG_DEFAULT_PROFILE)
	c.count = 1
	c.members[0] = {name = c.active}
}

valid_catalog :: proc(c: ^Catalog) -> bool {
	if c.revision < 0 || c.revision > CATALOG_MAX_REVISION {return false}
	if c.count < 1 || c.count > CATALOG_MAX_PROFILES {return false}
	if int(c.active.n) > MAX_NAME {return false}
	active_found := false
	for i in 0 ..< c.count {
		m := &c.members[i]
		if int(m.name.n) > MAX_NAME {return false}
		name := name_string(&m.name)
		if !valid_name(name) {return false}
		if i > 0 && name_string(&c.members[i - 1].name) >= name {return false}
		if m.generation == 0 && name != CATALOG_DEFAULT_PROFILE {return false}
		if m.generation != 0 {
			for k in 0 ..< i {
				if c.members[k].generation == m.generation {return false}
			}
		}
		if name == name_string(&c.active) {active_found = true}
	}
	return active_found
}

// What a client saw when it offered a write: the catalog revision, the active profile
// and its store generation, and the revision of that store's settings.
Observed_Selection :: struct {
	catalog_revision:  i64,
	active:            string, // borrowed
	generation:        u64,
	settings_revision: u64,
}

// cur must be a valid catalog. True while the selection the client saw is current.
// The settings revision is decided by the settings writer.
selection_current :: proc(cur: ^Catalog, seen: Observed_Selection) -> bool {
	index, found := catalog_find(cur, name_string(&cur.active))
	if !found {return false}
	stale_generation := seen.generation != cur.members[index].generation
	when CATALOG_MUTANT == "drop_generation_fence" {
		stale_generation = false
	}
	return seen.catalog_revision == cur.revision && seen.active == name_string(&cur.active) && !stale_generation
}

// The one decision. cur must be a valid catalog. generation names the new
// store of a create and is ignored otherwise. next is written only on None.
// Input ranges are decided first, then exhaustion, then both fences together,
// then the operation rule.
decide_catalog :: proc(cur: ^Catalog, input: Catalog_Input, generation: u64, next: ^Catalog) -> Catalog_Reason {
	if !valid_name(input.name) || !valid_name(input.expected_profile) {return .Invalid_Operation}
	if input.expected_revision < 0 || input.expected_revision > CATALOG_MAX_REVISION {return .Invalid_Operation}
	if cur.revision >= CATALOG_MAX_REVISION {return .Exhausted}
	stale_revision := input.expected_revision != cur.revision
	stale_profile := input.expected_profile != name_string(&cur.active)
	when CATALOG_MUTANT == "drop_revision_fence" {
		stale_revision = false
	}
	when CATALOG_MUTANT == "drop_profile_fence" {
		stale_profile = false
	}
	if stale_revision || stale_profile {return .Conflict}

	index, found := catalog_find(cur, input.name)
	result := cur^
	switch input.op {
	case .Create:
		full := cur.count >= CATALOG_MAX_PROFILES
		when CATALOG_MUTANT == "exceed_capacity" {
			// The array is bounded, so the mutant reports success instead.
			if full && !found {
				next^ = cur^
				next.revision = cur.revision + 1
				return .None
			}
		}
		if found || full || generation == 0 {return .Invalid_Operation}
		name, ok := profile_name(input.name)
		if !ok {return .Invalid_Operation}
		for i := result.count; i > index; i -= 1 {
			result.members[i] = result.members[i - 1]
		}
		result.members[index] = {name = name, generation = generation}
		result.count += 1
	case .Switch:
		if !found {return .Invalid_Operation}
		result.active = cur.members[index].name
	case .Remove:
		active := input.name == name_string(&cur.active)
		when CATALOG_MUTANT == "accept_active_removal" {
			active = false
		}
		if !found || active {return .Invalid_Operation}
		for i in index ..< result.count - 1 {
			result.members[i] = result.members[i + 1]
		}
		result.count -= 1
		result.members[result.count] = {}
	}
	result.revision = cur.revision + 1
	when CATALOG_MUTANT == "skip_same_name_increment" {
		if input.op == .Switch && input.name == name_string(&cur.active) {result.revision = cur.revision}
	}
	next^ = result
	return .None
}

// Canonical image: format, revision, active, then one line per member.
render_catalog :: proc(c: ^Catalog, dst: ^[CATALOG_MAX_BYTES]u8) -> int {
	n := copy(dst[:], CATALOG_FORMAT)
	digits: [20]u8
	n += copy(dst[n:], "revision=")
	n += copy(dst[n:], format_u64(&digits, u64(c.revision)))
	n += copy(dst[n:], "\nactive=")
	n += copy(dst[n:], name_string(&c.active))
	n += copy(dst[n:], "\n")
	for i in 0 ..< c.count {
		m := &c.members[i]
		n += copy(dst[n:], "profile=")
		n += copy(dst[n:], name_string(&m.name))
		n += copy(dst[n:], " ")
		hex: [CATALOG_GENERATION_DIGITS]u8
		n += copy(dst[n:], format_generation(&hex, m.generation))
		n += copy(dst[n:], "\n")
	}
	return n
}

format_generation :: proc(dst: ^[CATALOG_GENERATION_DIGITS]u8, value: u64) -> string {
	digits := "0123456789abcdef"
	v := value
	for i := CATALOG_GENERATION_DIGITS - 1; i >= 0; i -= 1 {
		dst[i] = digits[v & 0xf]
		v >>= 4
	}
	return string(dst[:])
}

@(private)
parse_generation :: proc(s: string) -> (value: u64, ok: bool) {
	if len(s) != CATALOG_GENERATION_DIGITS {return 0, false}
	for i in 0 ..< len(s) {
		c := s[i]
		d: u64
		switch c {
		case '0' ..= '9': d = u64(c - '0')
		case 'a' ..= 'f': d = u64(c - 'a') + 10
		case: return 0, false
		}
		value = value << 4 | d
	}
	return value, true
}

// Take the next LF-terminated line that starts with prefix.
@(private)
catalog_line :: proc(text: string, pos: ^int, prefix: string) -> (value: string, ok: bool) {
	end := pos^
	for end < len(text) && text[end] != '\n' {end += 1}
	if end == len(text) {return "", false}
	line := text[pos^:end]
	if len(line) <= len(prefix) || line[:len(prefix)] != prefix {return "", false}
	pos^ = end + 1
	return line[len(prefix):], true
}

// Strict admission of a complete published index. Anything that is not the
// canonical rendering of a valid catalog is refused. A published index has
// revision 1 or more.
parse_catalog :: proc(data: []u8, out: ^Catalog) -> bool {
	out^ = {}
	if len(data) <= len(CATALOG_FORMAT) || len(data) > CATALOG_MAX_BYTES {return false}
	text := string(data)
	if text[:len(CATALOG_FORMAT)] != CATALOG_FORMAT {return false}
	pos := len(CATALOG_FORMAT)
	revision_text, revision_ok := catalog_line(text, &pos, "revision=")
	if !revision_ok {return false}
	revision, parsed := parse_revision(revision_text)
	if !parsed || revision > u64(CATALOG_MAX_REVISION) {return false}
	out.revision = i64(revision)
	active_text, active_ok := catalog_line(text, &pos, "active=")
	if !active_ok {return false}
	active, named := profile_name(active_text)
	if !named {return false}
	out.active = active
	for pos < len(text) {
		entry, entry_ok := catalog_line(text, &pos, "profile=")
		if !entry_ok || out.count == CATALOG_MAX_PROFILES {return false}
		space := len(entry) - CATALOG_GENERATION_DIGITS - 1
		if space < 1 || entry[space] != ' ' {return false}
		name, ok := profile_name(entry[:space])
		generation, generation_ok := parse_generation(entry[space + 1:])
		if !ok || !generation_ok {return false}
		out.members[out.count] = {name = name, generation = generation}
		out.count += 1
	}
	return valid_catalog(out)
}
