package connector_host

// Pins identify reviewed code inside a trusted build. They do not attest the running
// binary. A pin is SHA-256 over a domain separated canonical manifest with fixed width
// little endian integers and length prefixed bytes. The manifest names the ID, release,
// schema pair, handler revision, policy, limits and the reviewed source fingerprints of
// the adapter and the implementation, with the vendor revision for the PDF route. The
// sources are loaded into this package at compile time, so the fingerprints describe the
// code that is linked. The immutable pin table is pins.lock. A mismatch between a
// recomputed pin and the table refuses every operation.

import "core:crypto/sha2"
import catalog "../catalog"

ADAPTER_1_SRC :: #load("adapter_r1.odin", string)
ADAPTER_2_SRC :: #load("adapter_r2.odin", string)
ANYDOC_ADMIT_SRC :: #load("../../anydoc/admit.odin", string)
ANYDOC_CONVERT_SRC :: #load("../../anydoc/convert.odin", string)
ANYDOC_DETECT_SRC :: #load("../../anydoc/detect.odin", string)
ANYDOC_RTF_SRC :: #load("../../anydoc/rtf.odin", string)
ANYDOC_TYPES_SRC :: #load("../../anydoc/types.odin", string)
PDF_INFO_SRC :: #load("../../pdfcli/info_bytes_darwin.odin", string)
PDF_SELECT_SRC :: #load("../../pdfcli/select.odin", string)
PINS_LOCK :: #load("pins.lock", string)

PIN_DOMAIN :: "noko.connector.pin/1"
MANIFEST_DOMAIN :: "noko.connector.manifest/1"
FINGERPRINT_DOMAIN :: "noko.connector.fingerprint/1"
POLICY_TEXT :: "read-private-directory;one-file;json-only;stop"
VENDOR_NONE :: "none"

Hasher :: sha2.Context_256

hasher_init :: proc(h: ^Hasher) {
	sha2.init_256(h)
}

h_u8 :: proc(h: ^Hasher, n: u8) {
	b := [1]u8{n}
	sha2.update(h, b[:])
}

h_u32 :: proc(h: ^Hasher, n: u32) {
	b: [4]u8
	for i in 0 ..< 4 {b[i] = u8((n >> uint(8 * i)) & 255)}
	sha2.update(h, b[:])
}

h_u64 :: proc(h: ^Hasher, n: u64) {
	b: [8]u8
	for i in 0 ..< 8 {b[i] = u8((n >> uint(8 * i)) & 255)}
	sha2.update(h, b[:])
}

// Length prefixed bytes.
h_bytes :: proc(h: ^Hasher, b: []u8) {
	h_u32(h, u32(len(b)))
	sha2.update(h, b)
}

h_text :: proc(h: ^Hasher, s: string) {
	h_bytes(h, transmute([]u8)s)
}

h_final :: proc(h: ^Hasher) -> Digest {
	d: Digest
	sha2.final(h, d[:])
	return d
}

sha256 :: proc(data: []u8) -> Digest {
	h: Hasher
	hasher_init(&h)
	sha2.update(&h, data)
	return h_final(&h)
}

@(private)
fp_file :: proc(h: ^Hasher, name: string, src: string) {
	h_text(h, name)
	h_u64(h, u64(len(src)))
	sha2.update(h, transmute([]u8)src)
}

fingerprint_adapter :: proc(release: u32) -> Digest {
	h: Hasher
	hasher_init(&h)
	h_text(&h, FINGERPRINT_DOMAIN)
	if release == 1 {
		fp_file(&h, "odin/connectors/host/adapter_r1.odin", ADAPTER_1_SRC)
	} else {
		fp_file(&h, "odin/connectors/host/adapter_r2.odin", ADAPTER_2_SRC)
	}
	return h_final(&h)
}

fingerprint_impl :: proc(route: catalog.Route) -> Digest {
	h: Hasher
	hasher_init(&h)
	h_text(&h, FINGERPRINT_DOMAIN)
	if route == .Pdf_Info {
		fp_file(&h, "odin/pdfcli/info_bytes_darwin.odin", PDF_INFO_SRC)
		fp_file(&h, "odin/pdfcli/select.odin", PDF_SELECT_SRC)
	} else {
		fp_file(&h, "odin/anydoc/admit.odin", ANYDOC_ADMIT_SRC)
		fp_file(&h, "odin/anydoc/convert.odin", ANYDOC_CONVERT_SRC)
		fp_file(&h, "odin/anydoc/detect.odin", ANYDOC_DETECT_SRC)
		fp_file(&h, "odin/anydoc/rtf.odin", ANYDOC_RTF_SRC)
		fp_file(&h, "odin/anydoc/types.odin", ANYDOC_TYPES_SRC)
	}
	return h_final(&h)
}

// The source fingerprints of one listing, so the rows that link the same sources hash
// them once. It lives for one call; nothing is kept between calls.
@(private)
Pin_Cache :: struct {
	adapter, impl:           [2]Digest, // by release 1 or 2, and by document or PDF route
	have_adapter, have_impl: [2]bool,
	adapter_hashes:          int,
	impl_hashes:             int,
}

@(private = "file")
cached_adapter :: proc(cache: ^Pin_Cache, release: u32) -> Digest {
	if cache == nil {return fingerprint_adapter(release)}
	i := 0 if release == 1 else 1
	if !cache.have_adapter[i] {
		cache.adapter[i] = fingerprint_adapter(release)
		cache.have_adapter[i] = true
		cache.adapter_hashes += 1
	}
	return cache.adapter[i]
}

@(private = "file")
cached_impl :: proc(cache: ^Pin_Cache, route: catalog.Route) -> Digest {
	if cache == nil {return fingerprint_impl(route)}
	i := 1 if route == .Pdf_Info else 0
	if !cache.have_impl[i] {
		cache.impl[i] = fingerprint_impl(route)
		cache.have_impl[i] = true
		cache.impl_hashes += 1
	}
	return cache.impl[i]
}

// Canonical manifest digest of one registration with the vendor revision it links.
manifest_pin :: proc(r: catalog.Registration, vendor: string) -> Digest {
	return manifest_of(r, vendor, nil)
}

@(private = "file")
manifest_of :: proc(r: catalog.Registration, vendor: string, cache: ^Pin_Cache) -> Digest {
	h: Hasher
	hasher_init(&h)
	h_text(&h, PIN_DOMAIN)
	h_text(&h, MANIFEST_DOMAIN)
	h_text(&h, r.id)
	h_u32(&h, r.release)
	h_u32(&h, r.schema) // input schema
	h_u32(&h, r.schema) // result schema
	h_u32(&h, r.handler_rev)
	h_u8(&h, u8(r.handler))
	h_u8(&h, u8(r.request))
	h_u8(&h, u8(r.result))
	h_u8(&h, transmute(u8)r.effect)
	h_u8(&h, transmute(u8)r.scopes)
	h_u8(&h, transmute(u8)r.platforms)
	h_u8(&h, u8(r.delivery))
	h_text(&h, POLICY_TEXT)
	h_u64(&h, r.input_ceiling)
	h_u64(&h, r.output_ceiling)
	h_u64(&h, catalog.ENCODED_OUTPUT_BYTES)
	fa := cached_adapter(cache, r.release)
	fi := cached_impl(cache, r.route)
	h_bytes(&h, fa[:])
	h_bytes(&h, fi[:])
	h_text(&h, vendor)
	return h_final(&h)
}

// The lock also carries `old ID RELEASE HEX64` lines for store decoding.
locked_vendor :: proc() -> string {
	rest := PINS_LOCK
	for len(rest) > 0 {
		line := next_line(&rest)
		f, n := split_fields(line)
		if n == 3 && f[0] == "vendor" && f[1] == "odin-pdf" {return f[2]}
	}
	return ""
}

locked_pin :: proc(id: string, release: u32) -> (d: Digest, ok: bool) {
	return locked_pin_in(PINS_LOCK, id, release)
}

@(private = "file")
locked_pin_in :: proc(lock, id: string, release: u32) -> (d: Digest, ok: bool) {
	rest := lock
	for len(rest) > 0 {
		line := next_line(&rest)
		f, n := split_fields(line)
		if n != 4 || f[0] != "pin" || f[1] != id {continue}
		rel, rok := parse_u32(f[2])
		if !rok || rel != release {continue}
		return hex_decode(f[3])
	}
	return {}, false
}

// A superseded pin can be read from disk. Admission uses verified_pin.
@(private)
superseded_pin :: proc(id: string, release: u32, pin: Digest) -> bool {
	rest := PINS_LOCK
	for len(rest) > 0 {
		line := next_line(&rest)
		f, n := split_fields(line)
		if n != 4 || f[0] != "old" || f[1] != id {continue}
		rel, rok := parse_u32(f[2])
		if !rok || rel != release {continue}
		old, ok := hex_decode(f[3])
		if ok && old == pin {return true}
	}
	return false
}

// Pin recomputed from the linked sources for the exact ID and release.
computed_pin :: proc(id: string, release: u32) -> (d: Digest, ok: bool) {
	r, rok := catalog.registration_lookup(id, release)
	if !rok {return {}, false}
	vendor := linked_vendor(r)
	if len(vendor) == 0 {return {}, false}
	return manifest_pin(r, vendor), true
}

// Empty when the route needs a revision that the lock does not name.
@(private = "file")
linked_vendor :: proc(r: catalog.Registration) -> string {
	if r.route == .Pdf_Info {return locked_vendor()}
	return VENDOR_NONE
}

// What one row of a listing says: the recomputed pin, zero when it cannot be computed,
// and whether `lock` names the same. `lock` is PINS_LOCK except in tests.
@(private)
listed_pin :: proc(r: catalog.Registration, lock: string, cache: ^Pin_Cache) -> (pin: Digest, verified: bool) {
	vendor := linked_vendor(r)
	if len(vendor) == 0 {return {}, false}
	pin = manifest_of(r, vendor, cache)
	expected, ok := locked_pin_in(lock, r.id, r.release)
	return pin, ok && expected == pin
}

// The pin of one linked revision, accepted only when it equals the immutable table.
verified_pin :: proc(id: string, release: u32) -> (d: Digest, why: Reason) {
	c, cok := computed_pin(id, release)
	if !cok {return {}, .Unsupported}
	l, lok := locked_pin(id, release)
	if !lok || l != c {return {}, .Unverified}
	return c, .None
}

@(private)
next_line :: proc(rest: ^string) -> string {
	s := rest^
	for i in 0 ..< len(s) {
		if s[i] == '\n' {
			rest^ = s[i + 1:]
			return s[:i]
		}
	}
	rest^ = ""
	return s
}

@(private)
split_fields :: proc(line: string) -> (f: [4]string, n: int) {
	start := -1
	for i in 0 ..= len(line) {
		sep := i == len(line) || line[i] == ' '
		if !sep && start < 0 {start = i}
		if sep && start >= 0 {
			if n == len(f) {return f, 5}
			f[n] = line[start:i]
			n += 1
			start = -1
		}
	}
	if len(line) > 0 && line[0] == '#' {return {}, 0}
	return f, n
}

@(private)
parse_u32 :: proc(s: string) -> (v: u32, ok: bool) {
	if len(s) == 0 || len(s) > 9 {return 0, false}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return 0, false}
		v = v * 10 + u32(c - '0')
	}
	return v, true
}

hex_digit :: proc(n: u8) -> u8 {
	if n < 10 {return '0' + n}
	return 'a' + (n - 10)
}

hex_encode :: proc(d: Digest, out: []u8) -> string {
	for i in 0 ..< DIGEST_BYTES {
		out[2 * i] = hex_digit(d[i] >> 4)
		out[2 * i + 1] = hex_digit(d[i] & 15)
	}
	return string(out[:2 * DIGEST_BYTES])
}

hex_decode :: proc(s: string) -> (d: Digest, ok: bool) {
	if len(s) != 2 * DIGEST_BYTES {return {}, false}
	for i in 0 ..< DIGEST_BYTES {
		hi, a := hex_val(s[2 * i])
		lo, b := hex_val(s[2 * i + 1])
		if !a || !b {return {}, false}
		d[i] = hi << 4 | lo
	}
	return d, true
}

@(private)
hex_val :: proc(c: u8) -> (u8, bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	}
	return 0, false
}
