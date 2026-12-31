package mediatool

import "core:strings"
import "core:unicode/utf8"
import registry "../containerregistry"

Resources :: struct {
	memory_mib, cpus, pids, timeout_seconds: u32,
}

Profile :: struct {
	target: registry.Target,
	resources: Resources,
}

File_Identity :: struct {
	device, inode, size: u64,
	uid, gid, mode: u32,
	mtime_seconds, mtime_nanos, change_seconds, change_nanos: i64,
	digest: [32]u8,
}

Ancestor :: struct {
	path: string,
	uid, gid, mode: u32,
}

Apple_Policy :: struct {
	path: string,
	versions: []string,
	trust_admin_group: bool,
}

// Observations are raw OS/probe evidence. The policy interprets them here,
// including the named runner, exact launch settings and measured guest limits.
Observation :: struct {
	canonical_path: string,
	ancestors: []Ancestor,
	before, after: File_Identity,
	version_stdout: string,
	version_exit: int,
	version_truncated: bool,
	inspected_image: string,
	capability_image: string,
	capability_mount, capability_runtime: string,
	observed_limits: Resources,
	network, rootfs, input_access: string,
	capabilities: [Capability]Probe_Output,
}

Admission :: struct {
	profile: Profile,
	identity: File_Identity,
	install_root, version: string,
}

valid_image_id :: proc "contextless" (id: string) -> bool {
	if len(id) != 71 || id[:7] != "sha256:" {return false}
	for b in transmute([]u8)id[7:] {
		if !('0' <= b && b <= '9' || 'a' <= b && b <= 'f') {return false}
	}
	return true
}

valid_resources :: proc "contextless" (r: Resources) -> bool {
	return 64 <= r.memory_mib && r.memory_mib <= 8192 &&
	       1 <= r.cpus && r.cpus <= 8 &&
	       16 <= r.pids && r.pids <= 256 &&
	       1 <= r.timeout_seconds && r.timeout_seconds <= 3600
}

// Returns a borrowed, uniquely named Apple media profile. Generic registry
// resolution deliberately continues to refuse Apple Container.
select_profile :: proc(snapshot: ^registry.Snapshot, name: string, r: Resources) -> (Profile, bool) {
	if snapshot == nil || !registry.valid_stored_name(name) || !valid_resources(r) {return {}, false}
	match: registry.Target
	found := false
	for row in snapshot.profiles {
		if row.name != name {continue}
		if found {return {}, false}
		found, match = true, row.target
	}
	if !found || match.runtime != .Apple_Container || match.cgroup != .Absent ||
	   !valid_image_id(match.image) || !valid_runner_path(match.runner_path) {return {}, false}
	return {match, r}, true
}

@(private)
valid_runner_path :: proc(path: string) -> bool {
	if len(path) < len("/a/libexec/container") || len(path) > 4095 ||
	   path[0] != '/' || !strings.has_suffix(path, "/libexec/container") {return false}
	start := 1
	for b, i in transmute([]u8)path[1:] {
		if b <= 0x20 || b >= 0x7f || b == ',' || b == ':' {return false}
		if b != '/' {continue}
		part := path[start:i + 1]
		if part == "" || part == "." || part == ".." {return false}
		start = i + 2
	}
	return true
}

@(private)
trusted_mode :: proc(uid, gid, mode, kind: u32, trust_admin: bool) -> bool {
	admin_group :: 80
	return uid == 0 && mode & 0o170000 == kind && mode & 0o7022 == 0 ||
	       trust_admin && uid == 0 && gid == admin_group && mode & 0o170000 == kind && mode & 0o7002 == 0
}

@(private)
Apple_Version :: struct {
	version, build, commit: string,
}

@(private)
apple_version_tuple :: proc(stdout: string) -> (Apple_Version, bool) {
	prefix :: "container CLI version "
	marker :: " (build: "
	if len(stdout) > 4096 || !strings.has_prefix(stdout, prefix) {return {}, false}
	text := strings.trim_suffix(stdout[len(prefix):], "\n")
	start := strings.index(text, marker)
	if start <= 0 || len(text) <= start + len(marker) + 1 || text[len(text) - 1] != ')' {return {}, false}
	version := text[:start]
	part_start, parts := 0, 0
	for byte, i in transmute([]u8)version {
		if byte == '.' {
			if i == part_start {return {}, false}
			part_start = i + 1
			parts += 1
			continue
		}
		if byte < '0' || byte > '9' || i > part_start && version[part_start] == '0' {return {}, false}
	}
	if parts != 2 || part_start == len(version) {return {}, false}
	suffix := text[start + len(marker):len(text) - 1]
	separator :: ", commit: "
	if at := strings.index(suffix, separator); at >= 0 {
		build, commit := suffix[:at], suffix[at + len(separator):]
		if build != "debug" && build != "release" {return {}, false}
		if commit != "unspecified" {
			if len(commit) != 7 {return {}, false}
			for byte in transmute([]u8)commit {
				if !(byte >= '0' && byte <= '9' || byte >= 'a' && byte <= 'f') {return {}, false}
			}
		}
		return {version, build, commit}, true
	}
	for byte in transmute([]u8)suffix {
		if byte < 0x21 || byte >= 0x7f || byte == ')' || byte == ',' {return {}, false}
	}
	return {version, suffix, ""}, true
}

@(private)
version_line :: proc(stdout: string) -> (string, bool) {
	tuple, valid := apple_version_tuple(stdout)
	return tuple.version, valid
}

APPLE_LOCAL_VERSION :: "1.8.0"

@(private)
apple_local_release :: proc(stdout: string) -> bool {
	tuple, valid := apple_version_tuple(stdout)
	return valid && tuple == (Apple_Version{APPLE_LOCAL_VERSION, "release", "762220b"})
}

@(private)
check_apple_trust :: proc(profile: Profile, policy: Apple_Policy, observed: ^Observation) -> bool {
	target := profile.target
	if target.runtime != .Apple_Container || target.cgroup != .Absent ||
	   !valid_runner_path(target.runner_path) || !valid_image_id(target.image) || !valid_resources(profile.resources) ||
	   policy.path != target.runner_path || observed.canonical_path != target.runner_path ||
	   observed.before != observed.after || observed.before.device == 0 || observed.before.inode == 0 ||
	   observed.before.size == 0 || observed.before.digest == {} ||
	   !trusted_mode(observed.before.uid, observed.before.gid, observed.before.mode, 0o100000, policy.trust_admin_group) ||
	   observed.before.mode & 0o100 == 0 {return false}
	i := 0
	for b, at in transmute([]u8)target.runner_path {
		if b != '/' {continue}
		if i >= len(observed.ancestors) {return false}
		dir := observed.ancestors[i]
		if dir.path != target.runner_path[:max(1, at)] ||
		   !trusted_mode(dir.uid, dir.gid, dir.mode, 0o040000, policy.trust_admin_group) {return false}
		i += 1
	}
	return i == len(observed.ancestors)
}

@(private)
apple_version_allowed :: proc(policy: Apple_Policy, version: string) -> bool {
	if len(policy.versions) == 0 || len(policy.versions) > 32 {return false}
	matches := 0
	for entry in policy.versions {
		if entry == version {matches += 1}
	}
	return matches == 1
}

@(private)
check_apple_version :: proc(policy: Apple_Policy, observed: ^Observation) -> (string, bool) {
	if observed.version_exit != 0 || observed.version_truncated {return "", false}
	version, valid := version_line(observed.version_stdout)
	return version, valid && apple_version_allowed(policy, version)
}

@(private)
check_apple_guest :: proc(profile: Profile, observed: ^Observation) -> bool {
	return observed.inspected_image == profile.target.image && observed.capability_image == profile.target.image &&
	       observed.capability_runtime == "apple-container" && observed.capability_mount == GUEST_MOUNT &&
	       observed.observed_limits == profile.resources && observed.network == "none" &&
	       observed.rootfs == "read-only" && observed.input_access == "read-only" &&
	       valid_capabilities(&observed.capabilities)
}

// Used for fresh admission and compared again immediately before a launch.
admit :: proc(profile: Profile, policy: Apple_Policy, observed: Observation) -> (Admission, bool) {
	observed := observed
	if !check_apple_trust(profile, policy, &observed) {return {}, false}
	version, valid := check_apple_version(policy, &observed)
	if !valid || !check_apple_guest(profile, &observed) {return {}, false}
	path := profile.target.runner_path
	root := path[:len(path) - len("/libexec/container")]
	return {profile, observed.before, root, version}, true
}

Capability :: enum u8 {Ffmpeg_Version, Ffprobe_Version, Filters, Encoders, Demuxers, Protocols}
Probe_Output :: struct {stdout, stderr: string, exit: int, truncated: bool}

@(private)
valid_capabilities :: proc(rows: ^[Capability]Probe_Output) -> bool {
	for kind in Capability {
		row := rows[kind]
		if row.exit != 0 || row.truncated || len(row.stdout) == 0 || len(row.stdout) > 256 * 1024 ||
		   len(row.stderr) > HEAD_CAP || !utf8.valid_string(row.stdout) || !utf8.valid_string(row.stderr) {return false}
		switch kind {
		case .Ffmpeg_Version:
			if !strings.has_prefix(row.stdout, "ffmpeg version ") {return false}
		case .Ffprobe_Version:
			if !strings.has_prefix(row.stdout, "ffprobe version ") {return false}
		case .Filters:
			if !listing_has(row.stdout, {"silencedetect", "scale", "fps", "format", "aresample"}, 3) {return false}
		case .Encoders:
			if !listing_has(row.stdout, {"libmp3lame", "mjpeg", "rawvideo"}, 6) {return false}
		case .Demuxers:
			if !listing_has(row.stdout, {"wav", "mp3", "flac", "ogg", "mov", "matroska", "aac"}, 2) {return false}
		case .Protocols:
			phase := 0
			file, input_pipe, output_pipe := false, false, false
			rest := row.stdout
			for len(rest) != 0 {
				line := receive_line(&rest)
				switch strings.trim_space(line) {
				case "Input:":
					if phase != 0 {return false}
					phase = 1
				case "Output:":
					if phase != 1 {return false}
					phase = 2
				case "file": file |= phase == 1
				case "pipe": input_pipe |= phase == 1; output_pipe |= phase == 2
				}
			}
			if !file || !input_pipe || !output_pipe {return false}
		}
	}
	return true
}

@(private)
receive_line :: proc(rest: ^string) -> string {
	if at := strings.index_byte(rest^, '\n'); at >= 0 {
		line := rest^[:at]
		rest^ = rest^[at + 1:]
		return line
	}
	line := rest^
	rest^ = ""
	return line
}

@(private)
first_word :: proc(rest: ^string) -> string {
	trimmed := strings.trim_space(rest^)
	n := 0
	for n < len(trimmed) && trimmed[n] != ' ' && trimmed[n] != '\t' {n += 1}
	rest^ = trimmed[n:]
	return trimmed[:n]
}

@(private)
listing_has :: proc(text: string, required: []string, width: int) -> bool {
	found: [7]bool
	rest := text
	for len(rest) != 0 {
		line := receive_line(&rest)
		flags := first_word(&line)
		names := first_word(&line)
		valid := len(flags) == width
		if width == 2 {valid = len(flags) <= 2 && strings.contains(flags, "D")}
		for b in transmute([]u8)flags {valid &= ('A' <= b && b <= 'Z') || b == '.'}
		if !valid {continue}
		for len(names) != 0 {
			end := strings.index_byte(names, ',')
			part := names[:end] if end >= 0 else names
			for name, i in required {found[i] |= name == part}
			names = names[end + 1:] if end >= 0 else ""
		}
	}
	for yes in found[:len(required)] {
		if !yes {return false}
	}
	return true
}
