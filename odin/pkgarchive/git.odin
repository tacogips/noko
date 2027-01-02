// Reader of the ZIP files `git archive` writes, which is what a repository
// snapshot download is. The archive comment names the commit, every entry lies
// below one wrapper folder, and only the entries of the chosen folder are kept.
// The rules of an archive Noko wrote itself (read.odin) do not apply here.
package pkgarchive

import "core:mem"
import "core:strings"

// PKGARCHIVE_MUTANT compiles one broken rule so a test case must reject it.
MUTANT :: #config(PKGARCHIVE_MUTANT, "")
MUTANT_LINK_AS_FILE :: "link_as_file"

// The zero value is a refusal.
Git_Status :: enum u8 {
	Invalid,
	Ok,
	Unsafe,
	Too_Large,
	Memory,
}

Git_Entry :: struct {
	name:                          string, // relative to the package, owned
	directory, executable, stored: bool,
	size, compressed, offset:      u64, // offset of the local record
	crc:                           u32,
	wire:                          int, // bytes of the name in the archive
}

Git_Archive :: struct {
	revision: string, // owned
	entries:  [dynamic]Git_Entry, // only those below the package folder, archive order
}

// Bounds the central directory, which is read once into scratch memory.
GIT_DIRECTORY_LIMIT :: 64 * 1024 * 1024

// Flag bits git may set: the two compression levels, the data descriptor and UTF-8.
@(private)
GIT_FLAGS :: u64(1 << 1 | 1 << 2 | 1 << 3 | 1 << 11)
@(private)
TYPE_MASK :: u32(0o170000)
@(private)
TYPE_LINK :: u32(0o120000)

@(private)
Git_Kind :: enum u8 {
	File,
	Directory,
	Link,
	Other,
}

git_archive_destroy :: proc(a: ^Git_Archive) {
	for e in a.entries {delete(e.name, a.entries.allocator)}
	allocator := a.entries.allocator
	delete(a.entries)
	if a.revision != "" {delete(a.revision, allocator)}
	a^ = {}
}

// path "" selects the repository root. On any status but Ok the result is empty.
// An absent folder is Ok with no entries.
read_git_archive :: proc(source: Source, path: string, max_entries: int, allocator, scratch: mem.Allocator) -> (Git_Archive, Git_Status) {
	directory: Directory
	comment: u64
	found := false
	for length in ([2]u64{40, 64}) {
		directory, found = read_end(source, length)
		if found {
			comment = length
			break
		}
	}
	if !found {return {}, .Invalid}
	revision: [64]u8
	if !read_exact(source, source.size - comment, revision[:comment]) {return {}, .Invalid}
	for byte_value in revision[:comment] {
		switch byte_value {
		case '0' ..= '9', 'a' ..= 'f':
		case: return {}, .Invalid
		}
	}

	if directory.size == 0 {return {}, .Invalid}
	if directory.size > GIT_DIRECTORY_LIMIT {return {}, .Too_Large}
	buffer, failed := make([]u8, int(directory.size), scratch)
	if failed != nil {return {}, .Memory}
	defer delete(buffer, scratch)
	if !read_exact(source, directory.start, buffer) {return {}, .Invalid}

	// lifetime: result owns its names and array until it is published below.
	result: Git_Archive
	entries, reserve_failed := make([dynamic]Git_Entry, allocator)
	if reserve_failed != nil {return {}, .Memory}
	result.entries = entries
	status := git_records(&result.entries, buffer, directory, path, max_entries, allocator)
	if status == .Ok {
		text, clone_failed := strings.clone(string(revision[:comment]), allocator)
		if clone_failed != nil {
			status = .Memory
		} else {
			result.revision = text
		}
	}
	if status != .Ok {
		git_archive_destroy(&result)
		return {}, status
	}
	return result, .Ok
}

// Walks every central record. Selected entries are appended to entries.
@(private)
git_records :: proc(entries: ^[dynamic]Git_Entry, buffer: []u8, directory: Directory, path: string, max_entries: int, allocator: mem.Allocator) -> Git_Status {
	wrapper := ""
	at := 0
	for index: u64 = 0; index < directory.count; index += 1 {
		if len(buffer) - at < CENTRAL_SIZE {return .Invalid}
		h := buffer[at:at + CENTRAL_SIZE]
		if get(h, 0, 4) != CENTRAL_SIGNATURE || get(h, 34, 2) != 0 {return .Invalid}
		name_length := int(get(h, 28, 2))
		rest_length := name_length + int(get(h, 30, 2)) + int(get(h, 32, 2))
		if rest_length > len(buffer) - at - CENTRAL_SIZE {return .Invalid}
		method := get(h, 10, 2)
		if get(h, 8, 2) & ~GIT_FLAGS != 0 || method != 0 && method != Z_DEFLATED {return .Invalid}
		name := string(buffer[at + CENTRAL_SIZE:at + CENTRAL_SIZE + name_length])
		at += CENTRAL_SIZE + rest_length
		if name == "" || strings.index_byte(name, 0) >= 0 {return .Invalid}

		slashed := name[len(name) - 1] == '/'
		mode := u32(get(h, 38, 4)) >> 16 if h[5] == 3 else 0
		kind: Git_Kind
		switch mode & TYPE_MASK {
		case TYPE_REGULAR: kind = .File
		case TYPE_DIRECTORY: kind = .Directory
		case TYPE_LINK: kind = .Link
		case 0: kind = .Directory if slashed else .File
		case: kind = .Other
		}
		if (kind == .Directory) != slashed {return .Invalid}

		if wrapper == "" {
			slash := strings.index_byte(name, '/')
			if slash < 0 {return .Invalid}
			wrapper = name[:slash + 1]
		}
		if !strings.has_prefix(name, wrapper) {return .Invalid}
		inner := strings.trim_suffix(name[len(wrapper):], "/")
		if inner == "" {continue}

		if path != "" {
			if inner == path || len(path) > len(inner) && strings.has_prefix(path, inner) && path[len(inner)] == '/' {
				// The folder itself and its parents must be real folders.
				if kind != .Directory {return .Unsafe}
				continue
			}
			if !(len(inner) > len(path) && strings.has_prefix(inner, path) && inner[len(path)] == '/') {continue}
			inner = inner[len(path) + 1:]
		}

		when MUTANT == MUTANT_LINK_AS_FILE {
			if kind == .Link {kind = .File}
		}
		if kind == .Link || kind == .Other {return .Unsafe}
		e := Git_Entry {
			directory  = kind == .Directory,
			executable = mode & 0o100 != 0,
			stored     = method == 0,
			crc        = u32(get(h, 16, 4)),
			compressed = get(h, 20, 4),
			size       = get(h, 24, 4),
			offset     = get(h, 42, 4),
			wire       = name_length,
		}
		if e.size == CLASSIC32 || e.compressed == CLASSIC32 || e.offset == CLASSIC32 {return .Too_Large}
		if e.directory && (e.size != 0 || e.compressed != 0) {return .Invalid}
		if e.stored && e.size != e.compressed {return .Invalid}
		// Offset and compressed are 32-bit fields and the name a 16-bit one, so
		// the sum is below 2^34.
		if e.offset + LOCAL_SIZE + u64(name_length) + e.compressed > directory.start {return .Invalid}
		if len(entries) >= max_entries {return .Too_Large}
		owned, clone_failed := strings.clone(inner, allocator)
		if clone_failed != nil {return .Memory}
		e.name = owned
		if _, append_failed := append(entries, e); append_failed != nil {
			delete(owned, allocator)
			return .Memory
		}
	}
	return .Ok if at == len(buffer) else .Invalid
}

// Expands one file entry, requiring the exact length and CRC. Bytes already
// consumed are untrusted until this returns true.
extract_git :: proc(source: Source, e: Git_Entry, to: Consumer) -> bool {
	if e.directory {return false}
	header: [LOCAL_SIZE]u8
	if !read_exact(source, e.offset, header[:]) {return false}
	h := header[:]
	if get(h, 0, 4) != LOCAL_SIGNATURE || get(h, 8, 2) != (0 if e.stored else Z_DEFLATED) {return false}
	if get(h, 26, 2) != u64(e.wire) {return false}
	start := e.offset + LOCAL_SIZE + u64(e.wire) + get(h, 28, 2)
	if start > source.size || e.compressed > source.size - start {return false}
	if !e.stored {return expand(source, start, e.compressed, e.size, e.crc, to)}
	if e.compressed != e.size {return false}
	chunk: [CHUNK]u8
	seen: u32
	for done: u64 = 0; done < e.size; {
		count := int(min(e.size - done, CHUNK))
		if !read_exact(source, start + done, chunk[:count]) {return false}
		seen = crc_update(seen, chunk[:count])
		if !to.consume(to.data, chunk[:count]) {return false}
		done += u64(count)
	}
	return seen == e.crc
}
