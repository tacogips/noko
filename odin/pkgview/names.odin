package pkgview

import "core:strings"

MAX_PATH_BYTES :: 4096

@(private)
lower_alnum :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
}

@(private)
name_segment :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 80 || !lower_alnum(s[0]) {return false}
	for i in 1 ..< len(s) {
		c := s[i]
		if !lower_alnum(c) && c != '.' && c != '_' && c != '-' {return false}
	}
	return true
}

valid_package_name :: proc(name: string) -> bool {
	if len(name) > 0 && name[0] == '@' {
		slash := strings.index_byte(name, '/')
		if slash < 0 {return false}
		return name_segment(name[1:slash]) && name_segment(name[slash + 1:])
	}
	return name_segment(name)
}

// A safe package-relative path. "." is allowed only for root selections.
safe_relative :: proc(path: string, allow_root: bool) -> bool {
	if allow_root && path == "." {return true}
	if len(path) == 0 || len(path) > MAX_PATH_BYTES || path[0] == '/' {return false}
	for i in 0 ..< len(path) {
		c := path[i]
		if c < 0x20 || c == 0x7f || c == '\\' || c == ':' {return false}
	}
	rest := path
	for {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		if part == "" || part == "." || part == ".." {return false}
		if slash < 0 {return true}
		rest = rest[slash + 1:]
	}
}

// Components of any tree entry, ignored or not.
safe_inventory_path :: proc(path: string) -> bool {
	if len(path) == 0 || len(path) > MAX_PATH_BYTES {return false}
	for i in 0 ..< len(path) {
		if path[i] == 0 || path[i] == '\\' {return false}
	}
	rest := path
	for {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		if part == "" || part == "." || part == ".." {return false}
		if slash < 0 {return true}
		rest = rest[slash + 1:]
	}
}

ignored_name :: proc(name: string) -> bool {
	switch name {
	case ".DS_Store", "__MACOSX", ".git", ".hg", ".svn": return true
	}
	return false
}

valid_workflow_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 128 {return false}
	for i in 0 ..< len(id) {
		c := id[i]
		alnum := lower_alnum(c) || (c >= 'A' && c <= 'Z')
		if !alnum && (i == 0 || (c != '.' && c != '_' && c != '-')) {return false}
	}
	return true
}

valid_sha256 :: proc(value: string) -> bool {
	if len(value) != 71 || !strings.has_prefix(value, "sha256:") {return false}
	for i in 7 ..< len(value) {
		c := value[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {return false}
	}
	return true
}

valid_registry_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 80 {return false}
	for i in 0 ..< len(id) {
		c := id[i]
		alnum := lower_alnum(c) || (c >= 'A' && c <= 'Z')
		if !alnum && (i == 0 || (c != '.' && c != '_' && c != '-')) {return false}
	}
	return true
}

// Filesystem key of an installed package: upper-case percent encoding.
installed_key :: proc(name: string, allocator := context.allocator) -> string {
	HEX := "0123456789ABCDEF"
	b := strings.builder_make(allocator)
	for i in 0 ..< len(name) {
		c := name[i]
		if lower_alnum(c) || (c >= 'A' && c <= 'Z') || c == '.' || c == '_' || c == '-' {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '%')
			strings.write_byte(&b, HEX[c >> 4])
			strings.write_byte(&b, HEX[c & 15])
		}
	}
	return strings.to_string(b)
}
