// Authorization and literal resource binding for anonymous registry reads.
package pkgregistry

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import index "../pkgindex"
import view "../pkgview"

INDEX_LIMIT :: 16 * 1024 * 1024
RELEASE_LIMIT :: 5 * u64(1024) * 1024 * 1024

// Empty in shipped builds. Each seeded defect has an independent native witness.
ACQUISITION_MUTANT :: #config(PKG_REGISTRY_MUTANT, "")

Purpose :: enum u8 {Denied, Index, Release}

// Strings borrow the selected config, offer and request arena for one operation.
Acquisition :: struct {
	purpose: Purpose,
	row: Row,
	url, name, version, digest: string,
	generation: u64,
	limit: u64,
}

// The sink borrows each chunk until it returns. False aborts the transfer.
// Both callbacks and their context are borrowed for the synchronous operation.
Sink :: struct {
	write: proc(ctx: rawptr, chunk: []u8) -> bool,
	ctx: rawptr,
}

Index_Cut :: enum u8 {Before_Rename, After_Rename, Before_Sync}

Service :: struct {
	fetch: proc(ctx: rawptr, request: Acquisition, sink: Sink) -> string,
	cancelled: proc(ctx: rawptr) -> bool,
	ctx: rawptr,
	// Test barrier: production supplies no hook. False refuses publication.
	index_checkpoint: proc(ctx: rawptr, point: Index_Cut) -> bool,
}

workflow_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 256 || !utf8.valid_string(id) {return false}
	for r in id {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) || r == 0x2028 || r == 0x2029 {return false}
	}
	return true
}

current_generation :: proc(ticket, active: u64, unchanged, cancelled: bool) -> bool {
	return ticket != 0 && ticket == active && unchanged && !cancelled
}

raw_pin_matches :: proc(expected, observed: string) -> bool {
	when ACQUISITION_MUTANT == "raw_pin" {return true}
	return expected == observed
}

stopped :: proc(service: Service) -> bool {
	return service.cancelled != nil && service.cancelled(service.ctx)
}

configured :: proc(rows: []Row, id: string) -> (Row, bool) {
	if !view.valid_registry_id(id) {return {}, false}
	for row in rows {
		if row.id == id {return row, true}
	}
	return {}, false
}

repository :: proc(row: Row) -> (owner, repo: string, ok: bool) {
	o, r, found := github_parts(row.url)
	if !found || !github_part(o) || !github_part(r) || !view.valid_registry_id(row.id) ||
	   !valid_branch(row.branch) || strings.index_byte(row.local, 0) >= 0 {return}
	return o, r, true
}

index_request :: proc(row: Row, generation, limit: u64, allocator := context.allocator) -> Acquisition {
	owner, repo, ok := repository(row)
	if !ok || generation == 0 || limit == 0 || limit > INDEX_LIMIT {return {}}
	prefix := "https://raw.githubusercontent.com/"
	suffix := "/registry-index.json"
	buf, err := make([]byte, len(prefix) + len(owner) + len(repo) + len(suffix) + 2 + len(row.branch) * 3, allocator)
	if err != nil {return {}}
	n := copy(buf, prefix)
	n += copy(buf[n:], owner)
	buf[n] = '/'
	n += 1
	n += copy(buf[n:], repo)
	buf[n] = '/'
	n += 1
	hex := "0123456789ABCDEF"
	for i in 0 ..< len(row.branch) {
		c := row.branch[i]
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', '~', '/':
			buf[n] = c
			n += 1
		case:
			buf[n], buf[n+1], buf[n+2] = '%', hex[c >> 4], hex[c & 15]
			n += 3
		}
	}
	n += copy(buf[n:], suffix)
	url, alloc_error := strings.clone(string(buf[:n]), allocator)
	delete(buf, allocator)
	if alloc_error != nil {return {}}
	return {purpose = .Index, row = row, url = url, generation = generation, limit = limit}
}

// Returns a canonical sha256: pin, or empty on invalid input or exhaustion.
archive_digest :: proc(pin: string, allocator := context.allocator) -> string {
	digits := strings.trim_prefix(pin, "sha256:")
	if len(digits) != 64 {return ""}
	text: [71]byte
	copy(text[:], "sha256:")
	for i in 0 ..< len(digits) {
		c := digits[i]
		switch c {
		case '0' ..= '9', 'a' ..= 'f':
		case 'A' ..= 'F': c += 'a' - 'A'
		case: return ""
		}
		text[7+i] = c
	}
	normalized, err := strings.clone(string(text[:]), allocator)
	return normalized if err == nil else ""
}

@(private)
Release_Scratch :: struct {
	arena: mem.Arena,
	failed: bool,
}

@(private)
release_scratch :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                        old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	scratch := (^Release_Scratch)(data)
	bytes, err := mem.arena_allocator_proc(&scratch.arena, mode, size, alignment, old, old_size, loc)
	if err != nil && (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) {
		scratch.failed = true
	}
	return bytes, err
}

@(private)
canonical_release :: proc(owner, repo, name, version, url: string) -> bool {
	storage: [16 * 1024]byte
	scratch: Release_Scratch
	mem.arena_init(&scratch.arena, storage[:])
	allocator := mem.Allocator{release_scratch, &scratch}
	context.temp_allocator = allocator
	asset := index.asset_name(name, version, allocator)
	expected := index.release_url(owner, repo, version, asset, allocator)
	return !scratch.failed && asset != "" && expected == url
}

release_request :: proc(row: Row, name, version, url, digest: string, generation: u64, allocator := context.allocator) -> Acquisition {
	owner, repo, ok := repository(row)
	if !ok || generation == 0 || !view.valid_package_name(name) || !index.safe_version(version) {return {}}
	if !canonical_release(owner, repo, name, version, url) {return {}}
	pin := archive_digest(digest, allocator)
	if pin == "" {return {}}
	return {purpose = .Release, row = row, url = url, name = name, version = version,
	        digest = pin, generation = generation, limit = RELEASE_LIMIT}
}

// Replay binds the repository written into the pin. It needs no index and
// cannot follow a newly configured repository for the same registry ID.
locked_release :: proc(id, name, version, url, digest: string, generation: u64, allocator := context.allocator) -> Acquisition {
	split := strings.index(url, "/releases/download/")
	if split < 0 {return {}}
	return release_request({id = id, url = url[:split], branch = DEFAULT_BRANCH}, name, version, url, digest, generation, allocator)
}
