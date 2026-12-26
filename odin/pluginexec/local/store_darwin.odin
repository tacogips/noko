#+build darwin
// The version 1 plugin store shared with pluginregistry: registry.json, the
// installed trees, verified release sidecars and catalog serials.
package pluginexec_local

import "base:runtime"
import "core:encoding/json"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import px ".."
import reg "../../pluginregistry"

@(private)
INDEX_NAME :: "registry.json"
@(private)
INDEX_LOCK :: ".registry.lock"
@(private)
TRANSACTION_LOCK :: ".release-transaction.lock"
@(private)
SERIALS_NAME :: "catalog-serials.json"
@(private)
MAX_SERIALS_BYTES :: 1024 * 1024
@(private)
MANIFEST_NAME :: "noko-plugin.toml"
@(private)
RECORDS_PREFIX :: `{"records":[`
@(private)
RECORDS_SUFFIX :: "],\"version\":1}\n"
@(private, rodata)
STORE_CHILDREN := [?]string{"installed", "config", "state", "logs", "verified-releases"}

// root is the canonical base followed by /.noko/plugins.
@(private)
Store :: struct {
	root:      string,
	present:   bool,
	index:     string,
	document:  reg.Document,
}

@(private)
store_root :: proc(base: string) -> (string, bool) {
	resolved, ok := canonical(base)
	if !ok || !is_directory(resolved) {return "", false}
	root, error := strings.concatenate({resolved == "/" ? "" : resolved, "/.noko/plugins"})
	return root, error == nil
}

// Read one store. Absence is not an error. An unsafe or malformed store is, and
// so is a root or index name that could not be prepared or looked up.
@(private)
load_store :: proc(root: string, probe := Lookup_Fault{}) -> (s: Store, ok: bool) {
	names := probe.names.procedure != nil ? probe.names : context.allocator
	s.root = root
	switch presence(root, names, probe.io) {
	case .Absent:
		return s, true
	case .Unknown:
		return
	case .Present:
	}
	resolved := canonical(root) or_return
	s.root = resolved
	s.present = true
	index_path := walk_path(resolved, INDEX_NAME, names) or_return
	data, _, status := read_file(index_path, reg.MAX_DOCUMENT_BYTES)
	if status == .Missing {
		s.document = reg.empty_document(context.allocator)
		return s, true
	}
	if status != .Ok {return}
	s.index = string(data)
	document, decoded := reg.decode(s.index, resolved, context.allocator)
	if decoded != .Ok {return}
	s.document = document
	return s, true
}

@(private)
find_record :: proc(s: ^Store, id: string) -> (^reg.Record, bool) {
	for &record in s.document.records {
		if record.id == id {return &record, true}
	}
	return nil, false
}

// Create the private layout when absent. Existing unsafe parts refuse.
@(private)
create_store :: proc(root: string) -> bool {
	parent := root[:strings.last_index_byte(root, '/')]
	if !exists(parent) && !private_dir(parent) {return false}
	if !is_directory(parent) || !private_dir(root) {return false}
	for child in STORE_CHILDREN {
		if !private_dir(join(root, child)) {return false}
	}
	for name in ([2]string{INDEX_LOCK, TRANSACTION_LOCK}) {
		fd := posix.open(cstr(join(root, name)), {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		if fd < 0 {return false}
		posix.close(fd)
	}
	return true
}

@(private)
json_string :: proc(out: ^strings.Builder, text: string) {
	strings.write_byte(out, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch {
		case c == '"' || c == '\\':
			strings.write_byte(out, '\\')
			strings.write_byte(out, c)
		case c < 0x20:
			digits := "0123456789abcdef"
			strings.write_string(out, `\u00`)
			strings.write_byte(out, digits[c >> 4])
			strings.write_byte(out, digits[c & 15])
		case:
			strings.write_byte(out, c)
		}
	}
	strings.write_byte(out, '"')
}

@(private)
New_Record :: struct {
	id:              string,
	root_path:       string,
	source_uri:      string,
	manifest_digest: string,
	executables:     []string, // sorted
	digests:         []string,
	installed_at:    string,
}

// Members in the historical writer order.
@(private)
record_json :: proc(r: New_Record) -> string {
	b := strings.builder_make()
	strings.write_string(&b, `{"enabled":true,"binary_digests":{`)
	for path, i in r.executables {
		if i > 0 {strings.write_byte(&b, ',')}
		json_string(&b, path)
		strings.write_byte(&b, ':')
		json_string(&b, r.digests[i])
	}
	strings.write_string(&b, `},"trust_tier":"Read","trust_tier_migrated":false,"id":`)
	json_string(&b, r.id)
	for member in ([6][2]string {
		{`,"installed_at":`, r.installed_at},
		{`,"manifest_digest":`, r.manifest_digest},
		{`,"root_path":`, r.root_path},
		{`,"source_kind":`, "Installed"},
		{`,"source_uri":`, r.source_uri},
		{`,"updated_at":`, r.installed_at},
	}) {
		strings.write_string(&b, member[0])
		json_string(&b, member[1])
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// Add one record, keeping every peer spelled as stored and IDs ascending.
// The caller holds the index lock.
@(private)
publish_record :: proc(s: ^Store, id, spelled: string, fault: ^Faults = nil, session: ^Session = nil) -> Publication {
	b := strings.builder_make()
	strings.write_string(&b, RECORDS_PREFIX)
	added := false
	written := 0
	for i in 0 ..< len(s.document.records) {
		peer := s.document.records[i].id
		if !added && id < peer {
			if written > 0 {strings.write_byte(&b, ',')}
			strings.write_string(&b, spelled)
			added = true
			written += 1
		}
		one := reg.Document{src = s.document.src, records = s.document.records[i:i + 1], allocator = context.allocator}
		encoded, status := reg.encode(&one, context.allocator)
		if status != .Ok {return .Unpublished}
		text := string(encoded[:])
		if written > 0 {strings.write_byte(&b, ',')}
		strings.write_string(&b, text[len(RECORDS_PREFIX):len(text) - len(RECORDS_SUFFIX)])
		written += 1
	}
	if !added {
		if written > 0 {strings.write_byte(&b, ',')}
		strings.write_string(&b, spelled)
	}
	strings.write_string(&b, RECORDS_SUFFIX)
	text := strings.to_string(b)
	_, status := reg.decode(text, s.root, context.allocator)
	if status != .Ok {return .Unpublished}
	return replace_file(s.root, INDEX_NAME, transmute([]u8)text, fault != nil && fault.index_rename, fault != nil && fault.index_sync, session = session)
}

// The recorded digest of each pinned executable of one plugin.
@(private)
pinned_binaries :: proc(index, id: string) -> (out: map[string]string, ok: bool) {
	parsed, err := json.parse(transmute([]u8)index, parse_integers = true)
	if err != .None {return}
	root := parsed.(json.Object) or_return
	records := root["records"].(json.Array) or_return
	for item in records {
		record := item.(json.Object) or_return
		name := record["id"].(json.String) or_return
		if name != id {continue}
		if digests, present := record["binary_digests"].(json.Object); present {
			for path, value in digests {out[path] = value.(json.String) or_return}
		}
		return out, true
	}
	return out, false
}

@(private)
Serials :: distinct map[string]u64

// Every recorded watermark, or nothing. An empty map means the file is absent
// at home_root: a path or buffer that could not be prepared is a refusal.
// lifetime: the path, the file, keys and map live in allocator.
@(private)
read_serials :: proc(home_root: string, allocator := context.allocator) -> (serials: Serials, ok: bool) {
	if home_root == "" {return}
	path, path_error := strings.concatenate({home_root, "/", SERIALS_NAME}, allocator)
	if path_error != nil || len(path) != len(home_root) + 1 + len(SERIALS_NAME) {return}
	data, mode, status := read_file(path, MAX_SERIALS_BYTES, allocator)
	return parse_serials(data, mode, status, allocator)
}

// The watermarks of one read of the file. An absent file records none.
@(private)
parse_serials :: proc(data: []u8, mode: u32, status: Read_Status, allocator := context.allocator) -> (serials: Serials, ok: bool) {
	if status == .Missing {return serials, true}
	if status != .Ok || mode & 0o777 != 0o600 {return}
	parsed, err := json.parse(data, parse_integers = true, allocator = allocator)
	if err != .None {return}
	object := parsed.(json.Object) or_return
	read, made := make(Serials, len(object), allocator)
	if made != nil {return}
	for key, value in object {
		serial := value.(json.Integer) or_return
		if serial < 0 {return}
		read[key] = u64(serial)
	}
	// A key that was not admitted would be a serial that can be rolled back.
	if len(read) != len(object) {return}
	return read, true
}

// The complete watermark file that follows one release: every recorded
// registry in key order, none lowered. Nothing is written. It fails without a
// partial result, also when the file could not be read back.
@(private)
render_serials :: proc(serials: Serials, registry_id: string, serial: u64, allocator: runtime.Allocator) -> (text: []u8, ok: bool) {
	_, recorded := serials[registry_id]
	keys, error := make([]string, len(serials) + (recorded ? 0 : 1), allocator)
	if error != nil {return}
	n := 0
	for key in serials {
		keys[n] = key
		n += 1
	}
	if !recorded {keys[n] = registry_id}
	// Braces, then per key: six bytes for each byte, quotes, colon, comma, number.
	bound := 2
	for key in keys {bound += 6 * len(key) + 4 + 20}
	buffer, buffer_error := make([]u8, bound, allocator)
	if buffer_error != nil {return}
	slice.sort(keys)
	// The builder cannot grow, and the bound leaves it no reason to.
	b := strings.builder_from_bytes(buffer)
	strings.write_byte(&b, '{')
	for key, i in keys {
		if i > 0 {strings.write_byte(&b, ',')}
		json_string(&b, key)
		strings.write_byte(&b, ':')
		value := serials[key]
		if key == registry_id {value = max(value, serial)}
		digits: [24]u8
		strings.write_string(&b, strconv.write_uint(digits[:], value, 10))
	}
	strings.write_byte(&b, '}')
	written := strings.to_string(b)
	if len(written) > MAX_SERIALS_BYTES {return}
	return buffer[:len(written)], true
}

// The evidence that binds a release to the record it is published as and to the
// installed tree. ok only when it reads back under store_path.
@(private)
verified_text :: proc(release: ^px.Release, tree, spelled, store_path: string) -> (text: string, ok: bool) {
	b := strings.builder_make()
	strings.write_string(&b, `{"record":`)
	strings.write_string(&b, spelled)
	strings.write_string(&b, `,"signature_sha256":`)
	json_string(&b, string(release.signature_sha256[:]))
	strings.write_string(&b, `,"installed_dir_digest":`)
	json_string(&b, tree)
	strings.write_string(&b, `,"release_id":{"registry":`)
	json_string(&b, release.registry_id)
	for member in ([4][2]string {
		{`,"plugin":`, release.plugin_id},
		{`,"version":`, release.version},
		{`,"target":`, release.target},
		{`,"artifact_sha256":`, release.archive_sha256},
	}) {
		strings.write_string(&b, member[0])
		json_string(&b, member[1])
	}
	strings.write_string(&b, "}}")
	text = strings.to_string(b)
	_, status := reg.decode_verified(text, store_path, context.allocator)
	return text, status == .Ok
}

// made names the sidecar once it is in place, also when its sync failed.
@(private)
write_verified :: proc(store_path: string, release: ^px.Release, tree, spelled: string, made: ^Object_Id, session: ^Session = nil) -> bool {
	text := verified_text(release, tree, spelled, store_path) or_return
	name := strings.concatenate({release.plugin_id, ".json"})
	refused := session != nil && session.env.fault != nil && session.env.fault.sidecar_rename
	return replace_file(join(store_path, "verified-releases"), name, transmute([]u8)text, refused, made = made, session = session, kind = .Sidecar) == .Durable
}

@(private)
now_text :: proc() -> string {
	nanos := time.time_to_unix_nano(time.now())
	at := reg.Instant{nanos / 1_000_000_000, u32(nanos % 1_000_000_000)}
	buf: [40]u8
	return strings.clone(reg.utc_text(at, &buf))
}

// The canonical file URL spelling of an absolute path.
@(private)
file_url :: proc(path: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "file://")
	digits := "0123456789ABCDEF"
	for i in 0 ..< len(path) {
		c := path[i]
		switch c {
		case 0x00 ..= 0x20, 0x7f ..= 0xff, '"', '#', '<', '>', '?', '`', '{', '}', '\\', '%':
			strings.write_byte(&b, '%')
			strings.write_byte(&b, digits[c >> 4])
			strings.write_byte(&b, digits[c & 15])
		case:
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}
