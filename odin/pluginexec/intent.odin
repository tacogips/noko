// The durable intent of a catalog install and what a restart may do with it.
// Pure: nothing here reads, writes or locks; the local adapter persists and
// reconciles intents around every catalog acquisition. Contract: docs/migration/noko-legacy-plugin-exec-acquire.md
package pluginexec

import "core:strconv"
import "core:strings"
import reg "../pluginregistry"

MAX_INTENT_BYTES :: 4096

@(private)
INTENT_HEADER :: "noko-serial-intent 1\n"
@(private)
MAX_INTENT_WORD :: 256
@(private)
MAX_INTENT_PATH :: 1024

// The store an install publishes into. The zero value names none.
Intent_Scope :: enum u8 {
	Invalid,
	User,
	Project,
}

// One install that may advance one registry's watermark: the release and the
// exact files it installs. All strings are borrowed.
Serial_Intent :: struct {
	scope:           Intent_Scope,
	registry_id:     string,
	plugin_id:       string,
	version:         string,
	target:          string,
	archive_sha256:  string,
	serial:          u64,
	root_path:       string,
	manifest_sha256: string, // of the installed manifest, as the record names it
	tree_sha256:     string, // of the installed folder
}

@(private)
intent_word :: proc(s: string, limit := MAX_INTENT_WORD) -> bool {
	if len(s) == 0 || len(s) > limit {return false}
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] == 0x7f {return false}
	}
	return true
}

@(private)
intent_digest :: proc(s: string) -> bool {
	raw: [32]u8
	return decode_hex(s, raw[:])
}

valid_intent :: proc(i: Serial_Intent) -> bool {
	return (i.scope == .User || i.scope == .Project) &&
		intent_word(i.registry_id) && reg.valid_id(i.plugin_id) &&
		intent_word(i.version) && intent_word(i.target) &&
		intent_digest(i.archive_sha256) && intent_digest(i.manifest_sha256) && intent_digest(i.tree_sha256) &&
		intent_word(i.root_path, MAX_INTENT_PATH) && i.root_path[0] == '/'
}

@(private)
intent_identified :: proc(r: reg.Release_Identity) -> bool {
	return r.registry != "" && r.plugin != "" && r.version != "" && r.target != "" && r.artifact_sha256 != ""
}

@(private)
intent_released :: proc(i: Serial_Intent, r: reg.Release_Identity) -> bool {
	return r.registry == i.registry_id && r.plugin == i.plugin_id && r.version == i.version &&
		r.target == i.target && r.artifact_sha256 == i.archive_sha256
}

@(private)
intent_put :: proc(out: []u8, n: ^int, parts: ..string) -> bool {
	for part in parts {
		if len(part) > len(out) - n^ {return false}
		n^ += copy(out[n^:], part)
	}
	return true
}

// The bounded, checksummed text of a valid intent, or nothing.
// lifetime: the result is the caller's, in allocator.
encode_intent :: proc(i: Serial_Intent, allocator := context.allocator) -> (text: []u8, ok: bool) {
	if !valid_intent(i) {return}
	buffer: [MAX_INTENT_BYTES]u8
	digits: [24]u8
	n := 0
	intent_put(buffer[:], &n,
		INTENT_HEADER,
		"scope ", i.scope == .User ? "user" : "project",
		"\nregistry ", i.registry_id,
		"\nplugin ", i.plugin_id,
		"\nversion ", i.version,
		"\ntarget ", i.target,
		"\narchive ", i.archive_sha256,
		"\nserial ", strconv.write_uint(digits[:], i.serial, 10),
		"\nroot ", i.root_path,
		"\nmanifest ", i.manifest_sha256,
		"\ntree ", i.tree_sha256,
		"\n") or_return
	sum: [64]u8
	intent_put(buffer[:], &n, "sha256 ", reg.digest_hex(buffer[:n], &sum), "\n") or_return
	out, error := make([]u8, n, allocator)
	if error != nil {return}
	copy(out, buffer[:n])
	return out, true
}

// The value of the next line, which must start with prefix.
@(private)
intent_line :: proc(rest: ^string, prefix: string) -> (value: string, ok: bool) {
	if !strings.has_prefix(rest^, prefix) {return}
	end := strings.index_byte(rest^, '\n')
	if end < len(prefix) {return}
	value = rest^[len(prefix):end]
	rest^ = rest^[end + 1:]
	return value, true
}

// Decimal without sign or leading zero that fits in u64.
@(private)
intent_serial :: proc(s: string) -> (value: u64, ok: bool) {
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {return}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return}
		digit := u64(s[i] - '0')
		if value > (max(u64) - digit) / 10 {return 0, false}
		value = value * 10 + digit
	}
	return value, true
}

// Exactly what encode_intent writes, or nothing: a cut, changed or extended
// text is refused. Nothing is allocated.
// lifetime: the strings of the result borrow data.
decode_intent :: proc(data: []u8) -> (out: Serial_Intent, ok: bool) {
	if len(data) > MAX_INTENT_BYTES || !strings.has_prefix(string(data), INTENT_HEADER) {return}
	rest := string(data)[len(INTENT_HEADER):]
	i: Serial_Intent
	switch intent_line(&rest, "scope ") or_return {
	case "user": i.scope = .User
	case "project": i.scope = .Project
	case: return
	}
	i.registry_id = intent_line(&rest, "registry ") or_return
	i.plugin_id = intent_line(&rest, "plugin ") or_return
	i.version = intent_line(&rest, "version ") or_return
	i.target = intent_line(&rest, "target ") or_return
	i.archive_sha256 = intent_line(&rest, "archive ") or_return
	i.serial = intent_serial(intent_line(&rest, "serial ") or_return) or_return
	i.root_path = intent_line(&rest, "root ") or_return
	i.manifest_sha256 = intent_line(&rest, "manifest ") or_return
	i.tree_sha256 = intent_line(&rest, "tree ") or_return
	body := len(data) - len(rest)
	sum: [64]u8
	want := reg.digest_hex(data[:body], &sum)
	got := intent_line(&rest, "sha256 ") or_return
	if got != want || rest != "" || !valid_intent(i) {return}
	return i, true
}

// What the store of one scope shows about the intended plugin, read under both
// locks. A staged file is not evidence and has no place here.
Installed_State :: enum u8 {
	Unknown, // the lookup failed
	Absent, // no record names the plugin
	Unconfirmed, // a record names it and its durability is not established
	Confirmed,
}

Recovery_Facts :: struct {
	scope:           Intent_Scope, // the store that was read
	state:           Installed_State,
	root_path:       string,
	manifest_sha256: string,
	tree_sha256:     string,
	// The release this publication was made from, as evidence bound to it shows:
	// never a copy of the intent, a file digest or a stage. The caller supplies
	// it for either scope; a project store is not assumed to have a sidecar.
	// lifetime: the strings are borrowed from the caller for the call.
	release:         reg.Release_Identity,
	release_known:   bool,
	serial_known:    bool, // the watermark file was read whole
	recorded_serial: u64, // for the intent's registry only
}

Recovery :: enum u8 {
	Blocked, // evidence is missing: keep the intent and admit nothing
	Mismatch, // another scope, release or installed files: keep the intent
	Abandoned, // nothing was published: the intent may go, no serial changes
	Settled, // the watermark already covers the serial: only the intent goes
	Advance, // record serial for the registry, then the intent may go
}

// serial is meaningful for Advance only, and is above the recorded one. No other
// registry's watermark is concerned.
decide_recovery :: proc(i: Serial_Intent, f: Recovery_Facts) -> (decision: Recovery, serial: u64) {
	if !valid_intent(i) || !f.serial_known {return .Blocked, 0}
	if f.scope != i.scope {return .Mismatch, 0}
	if MUTANT != "advance_from_stage" {
		#partial switch f.state {
		case .Absent: return .Abandoned, 0
		case .Unknown, .Unconfirmed: return .Blocked, 0
		}
		if MUTANT != "ignore_release" {
			if !f.release_known || !intent_identified(f.release) {return .Blocked, 0}
			if !intent_released(i, f.release) {return .Mismatch, 0}
		}
		if f.root_path != i.root_path || f.manifest_sha256 != i.manifest_sha256 || f.tree_sha256 != i.tree_sha256 {
			return .Mismatch, 0
		}
	}
	if f.recorded_serial >= i.serial && MUTANT != "repeat_advance" {return .Settled, 0}
	return .Advance, max(f.recorded_serial, i.serial)
}
