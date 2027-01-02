package pkgarchive

import "core:mem"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import view "../pkgview"

// What every host that extracts a package archive admits, decided from the
// entry list alone, before anything is made on disk.

// Bounds of one archive: one file, all files together and the separators of one name.
Limits :: struct {
	file, total: u64,
	depth:       int,
}

// The zero value is not an admission.
Preflight :: enum u8 {
	Out_Of_Memory,
	Unsafe_Path, // unsafe, not UTF-8, or one entry name twice
	Duplicate_Path, // two spellings, or a file and a folder, that are one path on disk
	Too_Deep,
	Too_Large,
	Admitted,
}

// How a host composes a name the way its file system compares it.
Compose_Status :: enum u8 {
	Out_Of_Memory,
	Invalid,
	Composed,
}

// composed borrows path or one byte allocation from allocator. The result is
// consumed before the allocator is reused for the next claim.
Compose :: proc(path: string, allocator: mem.Allocator) -> (composed: string, status: Compose_Status)

preflight_text :: proc(result: Preflight) -> string {
	switch result {
	case .Out_Of_Memory: return "out of memory"
	case .Unsafe_Path: return "unsafe package archive path"
	case .Duplicate_Path: return "duplicate normalized package path"
	case .Too_Deep: return "package tree is too deep"
	case .Too_Large: return "package is too large"
	case .Admitted: return ""
	}
	return "invalid package archive"
}

// One spelling of a path and what it names. path borrows an entry name.
@(private)
Claim :: struct {
	path:      string,
	directory: bool,
}

// Separate buffers keep composition alive while the folded key is written.
@(private)
Workspace :: struct {
	backing: mem.Allocator,
	composed, folded: []byte,
	allocated: bool,
}

@(private)
workspace_buffer :: proc(buffer: ^[]byte, size: int, allocator: mem.Allocator) -> ([]byte, mem.Allocator_Error) {
	if size < 0 {return nil, .Out_Of_Memory}
	if len(buffer^) < size {
		capacity := max(size, 64)
		if len(buffer^) <= max(int) / 2 {capacity = max(capacity, 2 * len(buffer^))}
		next, err := make([]byte, capacity, allocator)
		if err != nil {return nil, err}
		if len(next) != capacity {return nil, .Out_Of_Memory}
		delete(buffer^, allocator)
		buffer^ = next
	}
	return buffer^[:size], nil
}

@(private)
compose_workspace :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	w := (^Workspace)(data)
	if mode != .Alloc && mode != .Alloc_Non_Zeroed {return nil, .Mode_Not_Implemented}
	if w.allocated || alignment > align_of(byte) {return nil, .Out_Of_Memory}
	w.allocated = true
	out, err := workspace_buffer(&w.composed, size, w.backing)
	if err == nil && mode == .Alloc {mem.zero(raw_data(out), len(out))}
	return out, err
}

// The composed name in lower case, borrowed until the next claim.
@(private)
fold :: proc(path: string, compose: Compose, work: ^Workspace) -> (string, Preflight) {
	work.allocated = false
	composed, status := compose(path, {compose_workspace, work})
	switch status {
	case .Out_Of_Memory: return "", .Out_Of_Memory
	case .Invalid: return "", .Unsafe_Path
	case .Composed:
	}
	// A lower case rune takes at most four bytes for each byte of the source one.
	if len(composed) > max(int) / utf8.UTF_MAX {return "", .Out_Of_Memory}
	out, err := workspace_buffer(&work.folded, len(composed) * utf8.UTF_MAX, work.backing)
	if err != nil {return "", .Out_Of_Memory}
	used := 0
	for r in composed {
		bytes, size := utf8.encode_rune(unicode.to_lower(r))
		used += copy(out[used:], bytes[:size])
	}
	return string(out[:used]), .Admitted
}

@(private)
claim :: proc(claims: ^map[string]Claim, path: string, directory: bool, compose: Compose, work: ^Workspace) -> Preflight {
	folded, folding := fold(path, compose, work)
	if folding != .Admitted {return folding}
	if prior, present := claims[folded]; present {
		return .Admitted if prior.path == path && prior.directory == directory else .Duplicate_Path
	}
	key, err := strings.clone(folded, work.backing)
	if err != nil {return .Out_Of_Memory}
	if _, failed := map_insert(claims, key, Claim{path, directory}); failed != nil {
		delete(key, work.backing)
		return .Out_Of_Memory
	}
	return .Admitted
}

// Entry names and every folder prefix of them must each have one spelling and
// one kind, no name may be listed twice, and depth and sizes are bounded. What
// is allocated is left in allocator, which a caller empties or keeps as scratch.
preflight :: proc(entries: []Entry, limits: Limits, compose: Compose, allocator := context.allocator) -> Preflight {
	claims := make(map[string]Claim, allocator)
	listed := make(map[string]bool, allocator)
	work := Workspace{backing = allocator}
	defer {
		delete(work.composed, allocator)
		delete(work.folded, allocator)
	}
	total: u64
	for e in entries {
		if !view.safe_inventory_path(e.name) || e.name in listed {return .Unsafe_Path}
		if _, failed := map_insert(&listed, e.name, true); failed != nil {return .Out_Of_Memory}
		// Before the prefixes, so that their number is bounded.
		if strings.count(e.name, "/") >= limits.depth {return .Too_Deep}
		if e.size > limits.file || limits.total - total < e.size {return .Too_Large}
		total += e.size
		for i in 0 ..< len(e.name) {
			if e.name[i] != '/' {continue}
			if result := claim(&claims, e.name[:i], true, compose, &work); result != .Admitted {return result}
		}
		if result := claim(&claims, e.name, e.directory, compose, &work); result != .Admitted {return result}
	}
	return .Admitted
}
