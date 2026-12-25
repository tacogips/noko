#+build darwin
// The bounded ZIP reader of plugin archives: stored or deflated files of one
// disk, no ZIP64, no extra field, no data descriptor, nothing outside the
// entries and the directory. Every offset is compared by subtraction from what
// is left, so no sum of unchecked sizes is formed.
package pluginexec_local

import "core:hash"
import "core:strings"
import px ".."
import "../../pkgarchive"

@(private = "file")
END_BYTES :: 22
@(private = "file")
CENTRAL_BYTES :: 46
@(private = "file")
LOCAL_BYTES :: 30
// Files and directories of one archive.
@(private)
MAX_ZIP_ENTRIES :: 4096

// "PK" selects ZIP, anything else is read as ustar. The paths are owned by
// context.allocator; file data may view `data`, which must outlive the files.
@(private)
read_archive :: proc(data: []u8) -> (files: []Tree_File, ok: bool) {
	if len(data) >= 2 && data[0] == 'P' && data[1] == 'K' {return read_zip(data)}
	return read_tar(data)
}

@(private = "file")
u16_at :: proc(b: []u8, at: int) -> int {
	return int(b[at]) | int(b[at + 1]) << 8
}

@(private = "file")
u32_at :: proc(b: []u8, at: int) -> int {
	return u16_at(b, at) | u16_at(b, at + 2) << 16
}

@(private = "file")
Memory_Zip :: struct {
	data: []u8,
}

@(private = "file")
Output :: struct {
	data: []u8,
	used: int,
}

@(private = "file")
read_memory :: proc(data: rawptr, offset: u64, into: []u8) -> bool {
	zip := (^Memory_Zip)(data)
	if offset > u64(len(zip.data)) || u64(len(into)) > u64(len(zip.data)) - offset {return false}
	copy(into, zip.data[offset:])
	return true
}

@(private = "file")
write_output :: proc(data: rawptr, chunk: []u8) -> bool {
	out := (^Output)(data)
	if len(chunk) > len(out.data) - out.used {return false}
	out.used += copy(out.data[out.used:], chunk)
	return true
}

@(private = "file")
inflate_entry :: proc(data: []u8, entry: pkgarchive.Entry) -> (content: []u8, ok: bool) {
	buffer, err := make([]u8, int(entry.size))
	if err != nil {return}
	// lifetime: zip and out are locals used only during extract.
	zip := Memory_Zip{data}
	out := Output{data = buffer}
	source := pkgarchive.Source{&zip, read_memory, u64(len(data))}
	if !pkgarchive.extract(source, entry, {&out, write_output}) || out.used != len(buffer) {return}
	return buffer, true
}

@(private)
read_zip :: proc(data: []u8) -> (files: []Tree_File, ok: bool) {
	if len(data) < END_BYTES {return}
	end := len(data) - END_BYTES
	tail := data[end:]
	if u32_at(tail, 0) != 0x06054b50 || u16_at(tail, 4) != 0 || u16_at(tail, 6) != 0 || u16_at(tail, 20) != 0 {return}
	count := u16_at(tail, 10)
	if u16_at(tail, 8) != count || count > MAX_ZIP_ENTRIES {return}
	size, start := u32_at(tail, 12), u32_at(tail, 16)
	if start > end || size != end - start {return}

	list := make([dynamic]Tree_File)
	seen := make(map[string]bool)
	at, position, total := start, 0, 0
	for _ in 0 ..< count {
		if end - at < CENTRAL_BYTES {return}
		head := data[at:at + CENTRAL_BYTES]
		if u32_at(head, 0) != 0x02014b50 {return}
		flags, method := u16_at(head, 8), u16_at(head, 10)
		if flags != 0 && flags != 0x0800 || method != 0 && method != 8 {return}
		crc, packed, plain := u32_at(head, 16), u32_at(head, 20), u32_at(head, 24)
		name_length := u16_at(head, 28)
		if u16_at(head, 30) != 0 || u16_at(head, 32) != 0 || u16_at(head, 34) != 0 {return}
		unix := u32_at(head, 38) >> 16
		directory := unix & 0o170000 == 0o040000
		if !directory && unix & 0o170000 != 0o100000 {return}
		if u32_at(head, 42) != position {return}
		at += CENTRAL_BYTES
		if name_length == 0 || name_length > end - at {return}
		name := string(data[at:at + name_length])
		at += name_length

		// Local records are contiguous and agree with the central record.
		if start - position < LOCAL_BYTES {return}
		local := data[position:position + LOCAL_BYTES]
		if u32_at(local, 0) != 0x04034b50 || u16_at(local, 6) != flags || u16_at(local, 8) != method {return}
		if u32_at(local, 14) != crc || u32_at(local, 18) != packed || u32_at(local, 22) != plain {return}
		if u16_at(local, 26) != name_length || u16_at(local, 28) != 0 {return}
		offset := position
		position += LOCAL_BYTES
		if name_length > start - position || string(data[position:position + name_length]) != name {return}
		position += name_length
		if packed > start - position {return}
		payload := data[position:position + packed]
		position += packed

		if directory {
			if name[name_length - 1] != '/' || method != 0 || plain != 0 || packed != 0 {return}
			if !px.valid_relative_path(name[:name_length - 1]) {return}
			continue
		}
		if !px.valid_relative_path(name) || name in seen {return}
		// Refused before the expanded bytes are allocated.
		if len(list) >= MAX_TREE_FILES || plain > MAX_TREE_BYTES - total {return}
		total += plain
		seen[name] = true
		content := payload
		if method == 0 {
			if packed != plain || int(hash.crc32(payload)) != crc {return}
		} else {
			entry := pkgarchive.Entry {
				name       = name,
				size       = u64(plain),
				compressed = u64(packed),
				crc        = u32(crc),
				offset     = u64(offset),
			}
			content = inflate_entry(data, entry) or_return
		}
		path, path_error := strings.clone(name)
		if path_error != nil {return}
		if _, append_error := append(&list, Tree_File{path, unix & 0o100 != 0, content}); append_error != nil {return}
	}
	if at != end || position != start || len(list) == 0 {return}
	strip_top_folder(list[:])
	// safety: the slice lives in the operation arena of `operate` and is never deleted.
	return list[:], true
}

// A release packed as one folder. A tree that already holds a manifest at its
// root is left as it is.
@(private = "file")
strip_top_folder :: proc(files: []Tree_File) {
	for file in files {
		switch file.path {
		case "noko-package.json", "riela-package.json", MANIFEST_NAME:
			return
		}
	}
	slash := strings.index_byte(files[0].path, '/')
	if slash < 0 {return}
	prefix := files[0].path[:slash + 1]
	for file in files {
		if !strings.has_prefix(file.path, prefix) {return}
	}
	for &file in files {
		file.path = file.path[len(prefix):]
	}
}
