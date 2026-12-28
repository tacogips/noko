#+build darwin
package connector_apple

import "core:c"
import "core:mem"
import "core:strings"
import CF "core:sys/darwin/CoreFoundation"
import px "core:sys/posix"

foreign import apple_libc "system:c"
foreign import apple_security "system:Security.framework"

@(private)
HELPER_ID :: "com.tacogips.noko-apple.notifier"
@(private)
HOST_ID :: "com.tacogips.noko"
@(private)
TEST_TRUST :: #config(APPLE_EFFECT_TEST_TRUST, false)
@(private)
BUNDLE_NAME :: "NokoAppleNotifier.app"
@(private)
HELPER_EXE :: "/Contents/MacOS/NokoAppleNotifier"
@(private)
STRICT_SIGNATURE :: u32(1<<0 | 1<<3 | 1<<4 | 1<<7)

@(default_calling_convention = "c")
foreign apple_libc {
	@(private, link_name = "_NSGetExecutablePath")
	apple_exe_path :: proc(buf: ^u8, size: ^u32) -> c.int ---
}
@(default_calling_convention = "c")
foreign apple_security {
	@(private, link_name = "SecStaticCodeCreateWithPath")
	apple_static_code :: proc(path: CF.URLRef, flags: u32, out: ^rawptr) -> i32 ---
	@(private, link_name = "SecStaticCodeCheckValidity")
	apple_static_valid :: proc(code: rawptr, flags: u32, req: rawptr) -> i32 ---
	@(private, link_name = "SecCodeCopyStaticCode")
	apple_copy_static :: proc(code: rawptr, flags: u32, out: ^rawptr) -> i32 ---
	@(private, link_name = "SecCodeCopySelf")
	apple_self :: proc(flags: u32, out: ^rawptr) -> i32 ---
	@(private, link_name = "SecCodeCopyGuestWithAttributes")
	apple_guest :: proc(host: rawptr, attributes: CF.DictionaryRef, flags: u32, out: ^rawptr) -> i32 ---
	@(private, link_name = "SecCodeCheckValidity")
	apple_live_valid :: proc(code: rawptr, flags: u32, req: rawptr) -> i32 ---
	@(private, link_name = "SecCodeCopySigningInformation")
	apple_signing :: proc(code: rawptr, flags: u32, out: ^CF.DictionaryRef) -> i32 ---
	@(private, link_name = "SecRequirementCreateWithString")
	apple_requirement :: proc(text: CF.StringRef, flags: u32, out: ^rawptr) -> i32 ---
}
foreign apple_security {
	@(private, link_name = "kSecGuestAttributePid")
	attribute_pid: rawptr
	@(private, link_name = "kSecCodeInfoUnique")
	info_hash: rawptr
	@(private, link_name = "kSecCodeInfoIdentifier")
	info_identifier: rawptr
	@(private, link_name = "kSecCodeInfoTeamIdentifier")
	info_team: rawptr
	@(private, link_name = "kSecCodeInfoMainExecutable")
	info_executable: rawptr
	@(private, link_name = "kSecCodeInfoPList")
	info_plist: rawptr
}

@(private = "file")
cf_text :: proc(value: rawptr, buf: []u8) -> string {
	if value == nil || CF.GetTypeID(value) != CF.StringGetTypeID() {return ""}
	dest := cstring(raw_data(buf))
	if !CF.StringGetCString(CF.StringRef(value), dest, i64(len(buf)), CF.StringEncoding(CF.StringBuiltInEncodings.UTF8)) {return ""}
	return string(dest)
}

@(private = "file")
hex_write :: proc(dst, src: []u8) {
	hex := "0123456789abcdef"
	for b, i in src {
		dst[2*i], dst[2*i+1] = hex[b >> 4], hex[b & 15]
	}
}

@(private = "file")
signature_matches :: proc(info: CF.DictionaryRef, id, hash: string) -> bool {
	id_buf: [128]u8
	if cf_text(CF.DictionaryGetValue(info, info_identifier), id_buf[:]) != id {return false}
	if hash == "" {return true}
	data := CF.DataRef(CF.DictionaryGetValue(info, info_hash))
	if data == nil || CF.DataGetLength(data) != 20 {return false}
	ptr := CF.DataGetBytePtr(data)
	if ptr == nil {return false}
	actual: [40]u8
	hex_write(actual[:], ([^]u8)(ptr)[:20])
	return string(actual[:]) == hash
}

@(private = "file")
apple_anchor :: proc() -> rawptr {
	text := CF.StringCreateWithCString(nil, "anchor apple generic", CF.StringEncoding(CF.StringBuiltInEncodings.UTF8))
	if text == nil {return nil}
	defer CF.Release(text)
	req: rawptr
	if apple_requirement(text, 0, &req) != 0 {return nil}
	return req
}

// Walk the resolved installation path. Refuse group/other writable ancestors,
// symlinks and hard-linked executables. The verified live hash is still
// required, since the owning user can replace the installation.
@(private = "file")
safe_installation :: proc(path: string, allocator: mem.Allocator) -> bool {
	fd := px.open("/", {.DIRECTORY, .CLOEXEC})
	if fd < 0 {return false}
	defer px.close(fd)
	rest := path[1:]
	for {
		slash := strings.index_byte(rest, '/')
		name, err := strings.clone_to_cstring(rest[:slash] if slash >= 0 else rest, allocator)
		if err != nil {return false}
		flags := px.O_Flags{.NOFOLLOW, .CLOEXEC, .NONBLOCK}
		if slash >= 0 {flags += {.DIRECTORY}}
		next := px.openat(fd, name, flags)
		if next < 0 {return false}
		closed := px.close(fd) == .OK
		fd = next
		if !closed {return false}
		if slash < 0 {break}
		if !owned_dir(fd, false) {return false}
		rest = rest[slash + 1:]
	}
	st: px.stat_t
	return px.fstat(fd, &st) == .OK && px.S_ISREG(st.st_mode) && st.st_nlink == 1 &&
	       st.st_mode & {.IWGRP, .IWOTH, .ISUID, .ISGID} == {} &&
	       (st.st_uid == 0 || st.st_uid == px.geteuid())
}

// Reject symlinks anywhere in the bundle, including links whose targets the
// platform signature checker might otherwise permit inside the bundle.
@(private = "file")
sealed_tree :: proc(dir: px.FD, depth: int, entries: ^int) -> bool {
	if depth > 12 || !owned_dir(dir, false) {return false}
	fd := px.openat(dir, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false}
	stream := px.fdopendir(fd)
	if stream == nil {
		_ = px.close(fd)
		return false
	}
	valid := true
	for {
		entry := px.readdir(stream)
		if entry == nil {break}
		name := cstring(raw_data(entry.d_name[:]))
		if name == "." || name == ".." {continue}
		entries^ += 1
		info: px.stat_t
		if entries^ > 1024 ||
		   px.fstatat(dir, name, &info, {.SYMLINK_NOFOLLOW}) != .OK ||
		   info.st_mode & {.IWGRP, .IWOTH, .ISUID, .ISGID} != {} ||
		   (info.st_uid != 0 && info.st_uid != px.geteuid()) {
			valid = false
			break
		}
		if px.S_ISDIR(info.st_mode) {
			child := px.openat(dir, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			valid = child >= 0 && sealed_tree(child, depth + 1, entries)
			if child >= 0 && px.close(child) != .OK {valid = false}
		} else {
			valid = px.S_ISREG(info.st_mode) && info.st_nlink == 1
		}
		if !valid {break}
	}
	closed := px.closedir(stream) == .OK
	return valid && closed
}

@(private)
verified_helper :: proc(hash: string, allocator: mem.Allocator) -> (path: cstring, ok: bool) {
	input, resolved: [1024]u8
	size := u32(len(input))
	if apple_exe_path(raw_data(input[:]), &size) != 0 ||
	   px.realpath(cstring(raw_data(input[:])), raw_data(resolved[:])) == nil {return nil, false}
	host := string(cstring(raw_data(resolved[:])))
	last := strings.last_index_byte(host, '/')
	if last < 0 {return nil, false}
	bundle, err := strings.concatenate({host[:last+1], BUNDLE_NAME}, allocator)
	if err != nil {return nil, false}
	executable, exe_err := strings.concatenate({bundle, HELPER_EXE}, allocator)
	if exe_err != nil || !safe_installation(executable, allocator) {return nil, false}
	bundle_name, name_error := strings.clone_to_cstring(bundle, allocator)
	if name_error != nil {return nil, false}
	root := px.open(bundle_name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if root < 0 {return nil, false}
	count := 0
	valid_tree := sealed_tree(root, 0, &count)
	closed := px.close(root) == .OK
	if !valid_tree || !closed {return nil, false}
	url := CF.URLCreateFromFileSystemRepresentation(nil, raw_data(bundle), i64(len(bundle)), true)
	if url == nil {return nil, false}
	defer CF.Release(url)
	code: rawptr
	if apple_static_code(url, 0, &code) != 0 || code == nil {return nil, false}
	defer CF.Release(code)
	requirement: rawptr
	when !TEST_TRUST {
		requirement = apple_anchor()
		if requirement == nil {return nil, false}
	}
	defer if requirement != nil {CF.Release(requirement)}
	if apple_static_valid(code, STRICT_SIGNATURE, requirement) != 0 {return nil, false}
	info: CF.DictionaryRef
	if apple_signing(code, 2, &info) != 0 || info == nil {return nil, false}
	defer CF.Release(info)
	if !signature_matches(info, HELPER_ID, hash) {return nil, false}
	signed_path := CF.URLRef(CF.DictionaryGetValue(info, info_executable))
	file: [1024]u8
	if signed_path == nil || !CF.URLGetFileSystemRepresentation(signed_path, false, raw_data(file[:]), len(file)) ||
	   string(cstring(raw_data(file[:]))) != executable {return nil, false}
	plist := CF.DictionaryRef(CF.DictionaryGetValue(info, info_plist))
	version_key := CF.StringCreateWithCString(nil, "CFBundleVersion", CF.StringEncoding(CF.StringBuiltInEncodings.UTF8))
	if plist == nil || version_key == nil {return nil, false}
	defer CF.Release(version_key)
	version: [16]u8
	if cf_text(CF.DictionaryGetValue(plist, rawptr(version_key)), version[:]) != "1" {return nil, false}
	self: rawptr
	if apple_self(0, &self) != 0 || self == nil {return nil, false}
	defer CF.Release(self)
	if apple_live_valid(self, 0, requirement) != 0 {return nil, false}
	own: CF.DictionaryRef
	if apple_signing(self, 2, &own) != 0 || own == nil {return nil, false}
	defer CF.Release(own)
	if !signature_matches(own, HOST_ID, "") {return nil, false}
	when !TEST_TRUST {
		helper_team_buf, host_team_buf: [128]u8
		helper_team := cf_text(CF.DictionaryGetValue(info, info_team), helper_team_buf[:])
		host_team := cf_text(CF.DictionaryGetValue(own, info_team), host_team_buf[:])
		if helper_team == "" || helper_team != host_team {return nil, false}
	}
	exe, c_err := strings.clone_to_cstring(executable, allocator)
	return exe, c_err == nil
}

@(private)
live_helper :: proc(pid: px.pid_t, expected: cstring, hash: string) -> bool {
	value := i32(pid)
	number := CF.NumberCreate(nil, .SInt32Type, &value)
	if number == nil {return false}
	defer CF.Release(number)
	keys, values := [1]rawptr{attribute_pid}, [1]rawptr{rawptr(number)}
	attrs := CF.DictionaryCreate(nil, raw_data(keys[:]), raw_data(values[:]), 1,
		&CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks)
	if attrs == nil {return false}
	defer CF.Release(attrs)
	code: rawptr
	if apple_guest(nil, attrs, 0, &code) != 0 || code == nil {return false}
	defer CF.Release(code)
	if apple_live_valid(code, 0, nil) != 0 {return false}
	info: CF.DictionaryRef
	if apple_signing(code, 2, &info) != 0 || info == nil {return false}
	defer CF.Release(info)
	if !signature_matches(info, HELPER_ID, hash) {return false}
	path := CF.URLRef(CF.DictionaryGetValue(info, info_executable))
	file: [1024]u8
	if path == nil || !CF.URLGetFileSystemRepresentation(path, false, raw_data(file[:]), len(file)) ||
	   string(cstring(raw_data(file[:]))) != string(expected) {return false}
	image: rawptr
	if apple_copy_static(code, 0, &image) != 0 || image == nil {return false}
	defer CF.Release(image)
	return apple_static_valid(image, STRICT_SIGNATURE, nil) == 0
}
