// Signed catalog index decoding and publisher signature verification.
package pluginexec

import "base:runtime"
import "core:crypto/ed25519"
import "core:encoding/json"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import reg "../pluginregistry"

MAX_INDEX_BYTES :: 4 * 1024 * 1024

@(private)
MAX_RELEASE_MANIFEST :: 64 * 1024

@(private)
SIGNING_DOMAIN :: "noko-plugin-release-v1\n"

ANY_TARGET :: "any"

@(private)
MAX_VERSION_BYTES :: 64

// Official plugin IDs. Only the registry `default` may publish them.
@(private, rodata)
RESERVED_IDS := [?]string {
	"anydoc", "gmail", "google-analytics", "google-calendar", "google-document-ocr", "google-documents",
	"google-marketing", "google-service", "instagram", "meta-marketing", "notion", "pdf", "resend", "s3",
	"thread", "tiktok-business", "web", "webhooky", "wrike", "x", "youtube",
}

// The registry that trusts only the built-in publisher keys. The built-in list
// is empty, as in the Rust version, so no release of it is accepted yet.
@(private)
OFFICIAL_REGISTRY :: "default"

@(private)
reserved_id :: proc(id: string) -> bool {
	for name in RESERVED_IDS {
		if name == id {return true}
	}
	return false
}

// Strings are owned by arena. Release with destroy_release.
Release :: struct {
	registry_id:      string,
	plugin_id:        string,
	version:          string,
	target:           string,
	manifest:         string,
	manifest_sha256:  string, // 64 hex
	archive_url:      string,
	archive_sha256:   string, // 64 hex
	catalog_serial:   u64,
	signature_sha256: [64]u8,
	arena:            ^virtual.Arena,
}

Release_Error :: enum u8 {
	None,
	Invalid,
	Registry_Mismatch,
	Not_Found,
	Untrusted,
	Digest_Mismatch,
	Archive_Mismatch,
	Platform,
	Resource, // memory ran out: the release was not judged
}

release_error_text :: proc(e: Release_Error) -> string {
	switch e {
	case .None:
		return ""
	case .Resource:
		return "out of memory while reading release metadata"
	case .Invalid:
		return "invalid release metadata"
	case .Registry_Mismatch:
		return "registry identity mismatch"
	case .Not_Found:
		return "release not found"
	case .Untrusted:
		return "no trusted signature"
	case .Digest_Mismatch:
		return "manifest digest mismatch"
	case .Archive_Mismatch:
		return "archive digest mismatch"
	case .Platform:
		return "platform unsupported"
	}
	return "invalid release metadata"
}

destroy_release :: proc(r: ^Release) {
	if r.arena != nil {
		virtual.arena_destroy(r.arena)
		free(r.arena)
	}
	r^ = {}
}

@(private)
decode_hex :: proc(s: string, out: []u8) -> bool {
	if len(s) != 2 * len(out) {return false}
	for i in 0 ..< len(out) {
		value := 0
		for c in ([2]u8{s[2 * i], s[2 * i + 1]}) {
			switch c {
			case '0' ..= '9':
				value = value * 16 + int(c - '0')
			case 'a' ..= 'f':
				value = value * 16 + int(c - 'a') + 10
			case:
				return false
			}
		}
		out[i] = u8(value)
	}
	return true
}

// The exact bytes a publisher signs.
signing_message :: proc(
	registry_id, plugin_id, version, target, manifest_digest, archive_digest: string,
	serial: u64,
	allocator := context.allocator,
) -> string {
	b, error := strings.builder_make(allocator)
	if error != nil {return ""}
	strings.write_string(&b, SIGNING_DOMAIN)
	for part in ([6]string{registry_id, plugin_id, version, target, manifest_digest, archive_digest}) {
		strings.write_string(&b, part)
		strings.write_byte(&b, '\n')
	}
	digits: [24]u8
	strings.write_string(&b, strconv.write_uint(digits[:], serial, 10))
	strings.write_byte(&b, '\n')
	return strings.to_string(b)
}

// A publisher key is `ed25519:` and 64 lowercase hex characters.
parse_publisher_key :: proc(text: string, out: ^[32]u8) -> bool {
	PREFIX :: "ed25519:"
	return strings.has_prefix(text, PREFIX) && decode_hex(text[len(PREFIX):], out[:])
}

@(private)
text_field :: proc(o: json.Object, key: string) -> (string, bool) {
	v, found := o[key]
	if !found {return "", false}
	s, is_text := v.(json.String)
	if !is_text || s == "" {return "", false}
	for r in s {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {return "", false}
	}
	return s, true
}

@(private)
sha_field :: proc(o: json.Object, key: string) -> (hex: string, ok: bool) {
	text := text_field(o, key) or_return
	PREFIX :: "sha256:"
	if !strings.has_prefix(text, PREFIX) {return}
	hex = text[len(PREFIX):]
	raw: [32]u8
	return hex, decode_hex(hex, raw[:])
}

@(private)
verified_signature :: proc(signatures: json.Array, keys: [][32]u8, message: string, digest: ^[64]u8) -> bool {
	for item in signatures {
		o := item.(json.Object) or_continue
		algorithm := text_field(o, "algorithm") or_continue
		if algorithm != "ed25519" {continue}
		key_id := text_field(o, "keyId") or_continue
		text := text_field(o, "signature") or_continue
		sig: [64]u8
		if !decode_hex(text, sig[:]) {continue}
		for &key in keys {
			id: [64]u8
			if reg.digest_hex(key[:], &id) != key_id {continue}
			public: ed25519.Public_Key
			if !ed25519.public_key_set_bytes(&public, key[:]) {continue}
			if ed25519.verify(&public, transmute([]u8)message, sig[:]) {
				reg.digest_hex(sig[:], digest)
				return true
			}
		}
	}
	return false
}

@(private)
read_release :: proc(data: []u8, plugin, registry_id: string, keys: [][32]u8, out: ^Release, allocator: runtime.Allocator) -> Release_Error {
	parsed, err := json.parse(data, parse_integers = true, allocator = allocator)
	if err != .None {return .Invalid}
	root, is_object := parsed.(json.Object)
	if !is_object {return .Invalid}
	registry, has_registry := root["registry"].(json.Object)
	if !has_registry {return .Invalid}
	id, has_id := text_field(registry, "id")
	if !has_id {return .Invalid}
	if id != registry_id {return .Registry_Mismatch}
	packages, has_packages := root["packages"].(json.Array)
	if !has_packages {return .Invalid}
	item: json.Object
	matches := 0
	for candidate in packages {
		o := candidate.(json.Object) or_continue
		name := text_field(o, "name") or_continue
		if name != plugin {continue}
		item = o
		matches += 1
	}
	if matches == 0 {return .Not_Found}
	if matches > 1 {return .Invalid}
	release, has_release := item["pluginRelease"].(json.Object)
	if !has_release {return .Not_Found}
	ok: [6]bool
	out.registry_id, ok[0] = text_field(release, "registryId")
	out.plugin_id, ok[1] = text_field(release, "pluginId")
	out.version, ok[2] = text_field(release, "version")
	out.target, ok[3] = text_field(release, "target")
	out.manifest_sha256, ok[4] = sha_field(release, "manifestSHA256")
	out.archive_sha256, ok[5] = sha_field(release, "archiveSHA256")
	for present in ok {
		if !present {return .Invalid}
	}
	serial, has_serial := release["catalogSerial"].(json.Integer)
	manifest, has_manifest := release["manifest"].(json.String)
	signatures, has_signatures := release["signatures"].(json.Array)
	if !has_serial || serial < 0 || !has_manifest || !has_signatures {return .Invalid}
	if len(manifest) > MAX_RELEASE_MANIFEST || out.plugin_id != plugin || !reg.valid_id(plugin) {return .Invalid}
	if out.registry_id != registry_id {return .Registry_Mismatch}
	if registry_id != OFFICIAL_REGISTRY && reserved_id(plugin) {return .Registry_Mismatch}
	if len(out.version) > MAX_VERSION_BYTES {return .Invalid}
	when ODIN_ARCH == .arm64 {
		host :: "macos-aarch64"
	} else {
		host :: "macos-x86_64"
	}
	if out.target != ANY_TARGET && out.target != host {return .Platform}
	out.manifest = manifest
	out.catalog_serial = u64(serial)
	digest: [64]u8
	if reg.digest_hex(transmute([]u8)manifest, &digest) != out.manifest_sha256 {return .Digest_Mismatch}
	url, has_url := text_field(item, "archiveURL")
	pinned, has_pin := sha_field(item, "archiveSHA256")
	if !has_url || !has_pin {return .Invalid}
	if pinned != out.archive_sha256 {return .Archive_Mismatch}
	out.archive_url = url
	manifest_pin := strings.concatenate({"sha256:", out.manifest_sha256}, allocator)
	archive_pin := strings.concatenate({"sha256:", out.archive_sha256}, allocator)
	message := signing_message(out.registry_id, out.plugin_id, out.version, out.target, manifest_pin, archive_pin, out.catalog_serial, allocator)
	// Enrolled keys never speak for the official registry.
	trusted := registry_id == OFFICIAL_REGISTRY ? nil : keys
	if !verified_signature(signatures, trusted, message, &out.signature_sha256) {return .Untrusted}
	return .None
}

Names_Status :: enum u8 {
	Invalid,
	Listed,
	Lost, // a name could not be kept: the list says nothing about the others
}

// Package names offered by an index, for command discovery. Nothing is trusted
// until verify_release admits the named entry. names is empty unless Listed.
// lifetime: the names and the list live in allocator, or the list in
// list_allocator when a test sets it.
release_names :: proc(data: []u8, allocator := context.allocator, list_allocator := runtime.Allocator{}) -> (names: []string, status: Names_Status) {
	if len(data) > MAX_INDEX_BYTES {return}
	parsed, err := json.parse(data, parse_integers = true, allocator = allocator)
	if err != .None {return}
	root, is_object := parsed.(json.Object)
	if !is_object {return}
	packages, has_packages := root["packages"].(json.Array)
	if !has_packages {return}
	list := make([dynamic]string, list_allocator.procedure != nil ? list_allocator : allocator)
	for candidate in packages {
		o := candidate.(json.Object) or_continue
		name := text_field(o, "name") or_continue
		if !reg.valid_id(name) {continue}
		if _, append_error := append(&list, name); append_error != nil {return nil, .Lost}
	}
	// safety: the slice lives in the caller's arena and is never deleted.
	return list[:], .Listed
}

// Verify the one release named plugin in the index. Serial monotonicity is a
// separate decide_acquire fact. Lost memory is .Resource whatever else was found.
verify_release :: proc(data: []u8, plugin, registry_id: string, keys: [][32]u8, memory: ^Reader_Memory = nil) -> (out: Release, status: Release_Error) {
	if len(data) > MAX_INDEX_BYTES {return {}, .Invalid}
	own: Reader_Memory
	m := memory != nil ? memory : &own
	arena := reader_arena(m)
	if arena == nil {return {}, .Resource}
	out.arena = arena
	status = read_release(data, plugin, registry_id, keys, &out, watched(m, virtual.arena_allocator(arena)))
	if m.lost {status = .Resource}
	if status != .None {destroy_release(&out)}
	return
}
