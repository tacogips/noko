#+build darwin
package main

import "core:c"
import "core:strings"
import "core:sys/posix"
import sm "../../servicemanifest"

foreign import service_child_profile_libc "system:System"

@(default_calling_convention = "c")
foreign service_child_profile_libc {
	@(private = "file", link_name = "sysctlbyname")
	sc_profile_sysctl :: proc(name: cstring, out: rawptr, size: ^c.size_t, new_value: rawptr, new_size: c.size_t) -> c.int ---
}

@(private = "file")
SC_REVIEWED_HOSTS :: [?]struct {build: string, arch: type_of(ODIN_ARCH)}{
	{"26A425", .arm64},
	// Add a pair only after independent native offline evidence and ABI review.
}

@(private)
service_child_profile_supported :: proc() -> bool {
	when ODIN_ARCH != .arm64 && ODIN_ARCH != .amd64 {
		return false
	} else {
		// Darwin reports ENOENT on systems without the translation sysctl.
		translated: c.int
		size := c.size_t(size_of(translated))
		if sc_profile_sysctl("sysctl.proc_translated", &translated, &size, nil, 0) == 0 {
			if size != size_of(translated) || translated != 0 {return false}
		} else if posix.errno() != .ENOENT {
			return false
		}
		build: [64]byte
		size = len(build)
		if sc_profile_sysctl("kern.osversion", &build, &size, nil, 0) != 0 ||
		   size < 2 || size > len(build) || build[size-1] != 0 {return false}
		for host in SC_REVIEWED_HOSTS {
			if host.arch == ODIN_ARCH && host.build == string(build[:size-1]) {return true}
		}
		return false
	}
}

// The closed, literal runtime set for a thin helper linked against libSystem.
// Darwin may satisfy these from its already mapped dyld shared cache.
@(private = "file")
SC_RUNTIME :: [?]string{
	"/usr/lib/dyld",
	"/usr/lib/libSystem.B.dylib",
	"/System/Library/dyld/dyld_shared_cache_arm64e",
	"/System/Library/dyld/dyld_shared_cache_x86_64",
}

@(private = "file")
SC_PROFILE_HEAD :: "(version 1)\n(deny default)\n(deny process-fork)\n(deny network*)\n(deny file-write*)\n"
// dyld opens root as a base for openat. The syscall denial applies to the
// entire helper image, including enumeration through an already opened fd.
@(private = "file")
SC_DYLD_ROOT_RULES :: "(allow file-read-data file-test-existence (literal \"/\"))\n" +
	"(deny syscall-unix (syscall-number SYS_getdirentries SYS_getdirentries64 SYS_getdirentriesattr SYS_getattrlistbulk SYS_searchfs))\n"
@(private)
SC_PROFILE_MAX :: 32 * 1024

@(private = "file")
Service_Child_Profile :: struct {
	buf: []byte,
	at: int,
}

@(private = "file")
service_child_profile_put :: proc(p: ^Service_Child_Profile, text: string) -> bool {
	if len(text) >= len(p.buf) - p.at {return false}
	p.at += copy(p.buf[p.at:], text)
	return true
}

@(private = "file")
service_child_profile_rule :: proc(p: ^Service_Child_Profile, operation, path: string) -> bool {
	if !service_child_profile_put(p, operation) || !service_child_profile_put(p, " (literal \"") {return false}
	for ch in transmute([]byte)path {
		if ch < 32 || ch == 127 {return false}
		if ch == '\\' || ch == '"' {
			if !service_child_profile_put(p, "\\") {return false}
		}
		if len(p.buf) - p.at <= 1 {return false}
		p.buf[p.at] = ch
		p.at += 1
	}
	return service_child_profile_put(p, "\"))\n")
}

// The launch path must never hand the dyld rules to an unqualified host.
@(private)
service_child_profile :: proc(out: []byte, copy_path: string) -> (cstring, bool) {
	if !service_child_profile_supported() {return nil, false}
	return service_child_profile_render(out, copy_path)
}

// Buffer length is checked on every write, including escapes and the NUL.
@(private)
service_child_profile_render :: proc(out: []byte, copy_path: string) -> (cstring, bool) {
	if !service_root_clean_ok(copy_path) {return nil, false}
	p := Service_Child_Profile{out[:min(len(out), SC_PROFILE_MAX)], 0}
	if !service_child_profile_put(&p, SC_PROFILE_HEAD) ||
	   !service_child_profile_put(&p, SC_DYLD_ROOT_RULES) ||
	   !service_child_profile_rule(&p, "(allow process-exec", copy_path) ||
	   !service_child_profile_rule(&p, "(allow file-read* file-map-executable", copy_path) ||
	   !service_child_profile_rule(&p, "(allow file-read-metadata", "/") {return nil, false}
	for path in SC_RUNTIME {
		if !service_child_profile_rule(&p, "(allow file-read* file-map-executable", path) {return nil, false}
	}
	for path in ([]string{copy_path, SC_RUNTIME[0], SC_RUNTIME[1], SC_RUNTIME[2], SC_RUNTIME[3]}) {
		for slash in 1 ..< len(path) {
			if path[slash] == '/' && !service_child_profile_rule(&p, "(allow file-read-metadata", path[:slash]) {
				return nil, false
			}
		}
	}
	out[p.at] = 0
	return cstring(raw_data(out)), true
}

// JSON for the list handler has exactly one key and one array of sorted names.
// Canonicalize while checking so the receipt hashes the object it publishes.
@(private)
SC_RESULT_MAX :: len("{\"items\":[]}") + sm.MAX_LIST * (sm.MAX_NAME + 3)

@(private = "file")
service_child_json_space :: proc(rest: ^string) {
	for len(rest^) > 0 {
		ch := rest^[0]
		if ch != ' ' && ch != '\n' && ch != '\r' && ch != '\t' {return}
		rest^ = rest^[1:]
	}
}

@(private = "file")
service_child_json_take :: proc(rest: ^string, value: string) -> bool {
	service_child_json_space(rest)
	if !strings.has_prefix(rest^, value) {return false}
	rest^ = rest^[len(value):]
	return true
}

@(private = "file")
service_child_json_hex :: proc(ch: byte) -> (byte, bool) {
	if ch >= 'A' && ch <= 'F' {return ch - 'A' + 10, true}
	return service_child_nibble(ch)
}

// A JSON string whose decoded bytes satisfy this protocol's ASCII alphabet.
// A valid ASCII unicode escape is equivalent to the corresponding raw byte.
@(private = "file")
service_child_json_name :: proc(rest: ^string, out: []byte) -> (int, bool) {
	if !service_child_json_take(rest, "\"") {return 0, false}
	n := 0
	for len(rest^) > 0 {
		ch := rest^[0]
		rest^ = rest^[1:]
		if ch == '"' {return n, n > 0}
		if ch == '\\' {
			if len(rest^) < 5 || rest^[:3] != "u00" {return 0, false}
			hi, a := service_child_json_hex(rest^[3])
			lo, b := service_child_json_hex(rest^[4])
			if !a || !b {return 0, false}
			ch = hi << 4 | lo
			rest^ = rest^[5:]
		}
		alnum := ('a' <= ch && ch <= 'z') || ('A' <= ch && ch <= 'Z') || ('0' <= ch && ch <= '9')
		if n == len(out) || !(alnum || (n > 0 && (ch == '-' || ch == '_' || ch == '.'))) {return 0, false}
		out[n] = ch
		n += 1
	}
	return 0, false
}

@(private)
service_child_result :: proc(raw: []byte, out: ^[SC_RESULT_MAX]byte) -> (string, bool) {
	rest := string(raw)
	key: [sm.MAX_NAME]byte
	if !service_child_json_take(&rest, "{") {return "", false}
	n, valid_key := service_child_json_name(&rest, key[:])
	if !valid_key || string(key[:n]) != "items" ||
	   !service_child_json_take(&rest, ":") || !service_child_json_take(&rest, "[") {return "", false}
	at := copy(out[:], "{\"items\":[")
	previous: string
	if !service_child_json_take(&rest, "]") {
		for i in 0 ..< sm.MAX_LIST {
			name: [sm.MAX_NAME]byte
			length, valid := service_child_json_name(&rest, name[:])
			if !valid || string(name[:length]) <= previous {return "", false}
			if i > 0 {
				out[at] = ','
				at += 1
			}
			out[at] = '"'
			at += 1
			begin := at
			at += copy(out[at:], name[:length])
			previous = string(out[begin:at])
			out[at] = '"'
			at += 1
			if service_child_json_take(&rest, "]") {break}
			if i == sm.MAX_LIST - 1 || !service_child_json_take(&rest, ",") {return "", false}
		}
	}
	if !service_child_json_take(&rest, "}") {return "", false}
	service_child_json_space(&rest)
	if rest != "" {return "", false}
	at += copy(out[at:], "]}")
	return string(out[:at]), true
}
