#+build darwin
// The version 1 plugin store shared with pluginregistry: registry.json, the
// installed trees, verified release sidecars and catalog serials.
package pluginexec_local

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
	return strings.concatenate({resolved == "/" ? "" : resolved, "/.noko/plugins"}), true
}

// Read one store. Absence is not an error. An unsafe or malformed store is.
@(private)
load_store :: proc(root: string) -> (s: Store, ok: bool) {
	s.root = root
	if !exists(root) {return s, true}
	resolved := canonical(root) or_return
	s.root = resolved
	s.present = true
	data, _, status := read_file(join(resolved, INDEX_NAME), reg.MAX_DOCUMENT_BYTES)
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
publish_record :: proc(s: ^Store, id, spelled: string, fault: ^Faults = nil) -> Publication {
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
	return replace_file(s.root, INDEX_NAME, transmute([]u8)text, fault)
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

@(private)
read_serials :: proc(home_root: string) -> (serials: Serials, ok: bool) {
	data, mode, status := read_file(join(home_root, SERIALS_NAME), 1024 * 1024)
	if status == .Missing {return serials, true}
	if status != .Ok || mode & 0o777 != 0o600 {return}
	parsed, err := json.parse(data, parse_integers = true)
	if err != .None {return}
	object := parsed.(json.Object) or_return
	for key, value in object {
		serial := value.(json.Integer) or_return
		if serial < 0 {return}
		serials[key] = u64(serial)
	}
	return serials, true
}

@(private)
write_serials :: proc(home_root: string, serials: Serials) -> bool {
	keys := make([dynamic]string)
	for key in serials {append(&keys, key)}
	slice.sort(keys[:])
	b := strings.builder_make()
	strings.write_byte(&b, '{')
	for key, i in keys {
		if i > 0 {strings.write_byte(&b, ',')}
		json_string(&b, key)
		strings.write_byte(&b, ':')
		digits: [24]u8
		strings.write_string(&b, strconv.write_uint(digits[:], serials[key], 10))
	}
	strings.write_byte(&b, '}')
	return replace_file(home_root, SERIALS_NAME, transmute([]u8)strings.to_string(b)) == .Durable
}

// made names the sidecar once it is in place, also when its sync failed.
@(private)
write_verified :: proc(store_path: string, release: ^px.Release, tree, spelled: string, made: ^Object_Id) -> bool {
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
	text := strings.to_string(b)
	_, status := reg.decode_verified(text, store_path, context.allocator)
	if status != .Ok {return false}
	name := strings.concatenate({release.plugin_id, ".json"})
	return replace_file(join(store_path, "verified-releases"), name, transmute([]u8)text, made = made) == .Durable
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
