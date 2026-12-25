#+build darwin
// The loopback HTTP client and the bounded ustar archive reader.
package pluginexec_local

import "core:strings"
import "core:time"
import px ".."
import http "../../../vendor/odin-http-client/odin/http"

@(private)
MAX_ARCHIVE_BYTES :: 16 * 1024 * 1024
@(private)
TAR_BLOCK :: 512

// Plain HTTP to a loopback address. No redirect, retry or other host.
@(private)
fetch_loopback :: proc(url: string, limit: int) -> (body: []u8, ok: bool) {
	target, err := http.parse_uri(url, true)
	if err != .None || target.tls || !target.loopback {return}
	request := http.new_request(.GET, url)
	request.allow_plain = true
	request.limits.max_response = u64(limit)
	request.limits.max_error = u64(64 * 1024)
	request.limits.connect = 5 * time.Second
	request.limits.request = 30 * time.Second
	response, failure := http.perform(request, context.allocator)
	if failure.err != .None || response.head.status != 200 {return}
	return response.body, true
}

@(private)
octal :: proc(field: []u8) -> (value: int, ok: bool) {
	digits := 0
	for c in field {
		if c == 0 || c == ' ' {
			if digits > 0 {break}
			continue
		}
		if c < '0' || c > '7' || value > MAX_ARCHIVE_BYTES {return 0, false}
		value = value * 8 + int(c - '0')
		digits += 1
	}
	return value, digits > 0
}

@(private)
tar_text :: proc(field: []u8) -> string {
	n := 0
	for n < len(field) && field[n] != 0 {n += 1}
	return string(field[:n])
}

// Regular files and directories only. Anything else refuses the archive.
@(private)
read_tar :: proc(data: []u8) -> (files: []Tree_File, ok: bool) {
	list := make([dynamic]Tree_File)
	offset, total := 0, 0
	for offset + TAR_BLOCK <= len(data) {
		head := data[offset:offset + TAR_BLOCK]
		if head[0] == 0 {break}
		if string(head[257:262]) != "ustar" {return}
		recorded := octal(head[148:156]) or_return
		sum := 0
		for c, i in head {sum += i >= 148 && i < 156 ? int(' ') : int(c)}
		if sum != recorded {return}
		size := octal(head[124:136]) or_return
		mode := octal(head[100:108]) or_return
		name := tar_text(head[0:100])
		if prefix := tar_text(head[345:500]); prefix != "" {name = strings.concatenate({prefix, "/", name})}
		offset += TAR_BLOCK
		if size > len(data) - offset {return}
		switch head[156] {
		case '5':
			if size != 0 || !px.valid_relative_path(strings.trim_suffix(name, "/")) {return}
		case 0, '0':
			if !px.valid_relative_path(name) || len(list) >= MAX_TREE_FILES {return}
			total += size
			if total > MAX_TREE_BYTES {return}
			for file in list {
				if file.path == name {return}
			}
			append(&list, Tree_File{strings.clone(name), mode & 0o100 != 0, data[offset:offset + size]})
		case:
			return
		}
		offset += (size + TAR_BLOCK - 1) / TAR_BLOCK * TAR_BLOCK
	}
	return list[:], len(list) > 0
}
