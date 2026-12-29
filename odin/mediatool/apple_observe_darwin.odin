#+build darwin
package mediatool

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:strconv"
import "core:time"
import CF "core:sys/darwin/CoreFoundation"
import px "core:sys/posix"

foreign import apple_security "system:Security.framework"

@(default_calling_convention = "c")
foreign apple_security {
	@(private, link_name = "SecStaticCodeCreateWithPath")
	apple_code_open :: proc(url: rawptr, flags: u32, code: ^rawptr) -> i32 ---
	@(private, link_name = "SecStaticCodeCheckValidity")
	apple_code_valid :: proc(code: rawptr, flags: u32, requirement: rawptr) -> i32 ---
	@(private, link_name = "SecCodeCopySigningInformation")
	apple_code_info :: proc(code: rawptr, flags: u32, dictionary: ^rawptr) -> i32 ---
	kSecCodeInfoEntitlementsDict: rawptr
	kSecCodeInfoFlags: rawptr
}

foreign import apple_observe_libc "system:c"

@(default_calling_convention = "c")
foreign apple_observe_libc {
	@(private, link_name = "sysctlbyname")
	apple_sysctl :: proc(name: cstring, output: rawptr, size: ^uint, input: rawptr, input_size: uint) -> i32 ---
}

when #config(NOKO_APPLE_LOCAL_FIXTURES, false) {
	@(default_calling_convention = "c")
	foreign apple_observe_libc {
		@(private, link_name = "getxattr")
		apple_fixture_xattr :: proc(path, name: cstring, output: rawptr, size: uint, pos: u32, options: i32) -> int ---
	}
}

@(private)
apple_supported :: proc() -> bool {
	when ODIN_ARCH != .arm64 {return false}
	version: [32]u8
	size := uint(len(version))
	if apple_sysctl("kern.osproductversion", &version, &size, nil, 0) != 0 || size <= 1 || size > len(version) ||
	   version[size - 1] != 0 {return false}
	text := string(version[:size - 1])
	dot := strings.index_byte(text, '.')
	if dot <= 0 {return false}
	major, parsed := strconv.parse_u64(text[:dot])
	supported: i32
	size = size_of(supported)
	return parsed && major >= 15 &&
	       apple_sysctl("kern.hv_support", &supported, &size, nil, 0) == 0 &&
	       size == size_of(supported) && supported == 1
}

// The binding and its strings borrow selection storage. The run callback
// borrows the binding through one synchronous worker call.
Apple_Local_Binding :: struct {
	identity: [32]u8,
	deadline: time.Tick,
	paths: [Apple_File]string,
	pins: [Apple_File][32]u8,
	stamps: [Apple_File]Apple_File_Stamp,
	profile: Profile,
	root: string,
	admin: bool,
}

@(private)
apple_helper_signed :: proc(path: string) -> bool {
	when #config(NOKO_APPLE_LOCAL_FIXTURES, false) {
		if apple_fixture_prefix(path) {
			name: [1024]u8
			if len(path) >= len(name) {return false}
			copy(name[:], path)
			return apple_fixture_xattr(cstring(&name[0]), "org.noko.fixture.unsigned", nil, 0, 0, 1) < 0 &&
			       px.errno() == px.Errno(93) // Darwin ENOATTR
		}
	}
	url := CF.URLCreateFromFileSystemRepresentation(nil, (^u8)(raw_data(path)), i64(len(path)), false)
	if url == nil {return false}
	defer CF.Release(url)
	code: rawptr
	if apple_code_open(rawptr(url), 0, &code) != 0 || code == nil {return false}
	defer CF.Release(code)
	// Check all architectures, strict validation, and no online revocation.
	if apple_code_valid(code, (1 << 0) | (1 << 4), nil) != 0 {return false}
	info: rawptr
	if apple_code_info(code, 1 << 1, &info) != 0 || info == nil {return false}
	defer CF.Release(info)
	flags := CF.DictionaryGetValue(CF.DictionaryRef(info), kSecCodeInfoFlags)
	value: i64
	// Require hardened runtime and the single virtualization entitlement.
	if flags == nil || !CF.NumberGetValue(CF.NumberRef(flags), .SInt64Type, &value) || value & 0x10000 == 0 {return false}
	entitlements := CF.DictionaryGetValue(CF.DictionaryRef(info), kSecCodeInfoEntitlementsDict)
	if entitlements == nil || CF.DictionaryGetCount(CF.DictionaryRef(entitlements)) != 1 {return false}
	key := CF.StringCreateWithCString(nil, "com.apple.security.virtualization", CF.StringEncoding(0x08000100))
	if key == nil {return false}
	defer CF.Release(key)
	return CF.DictionaryGetValue(CF.DictionaryRef(entitlements), rawptr(key)) == rawptr(CF.kBooleanTrue)
}

@(private)
apple_decode_hex :: proc(source: string) -> [32]u8 {
	if !valid_image_id(source) {return {}}
	result: [32]u8
	for &byte, i in result {
		for c in transmute([]u8)source[7 + 2 * i:][:2] {
			byte = byte << 4 | (c - '0' if c <= '9' else c - 'a' + 10)
		}
	}
	return result
}

@(private)
apple_stat_bound :: proc(b: ^Apple_Local_Binding, kind: Apple_File, budget: Apple_Budget) -> bool {
	fd, seen, ok := apple_open_trusted(b.paths[kind], kind, kind == .CLI && b.admin, budget)
	if !ok {return false}
	return px.close(fd) == .OK && seen == b.stamps[kind]
}

@(private)
apple_measure_bound :: proc(b: ^Apple_Local_Binding, kind: Apple_File, budget: Apple_Budget, dst: px.FD = -1) -> bool {
	fd, seen, ok := apple_open_trusted(b.paths[kind], kind, kind == .CLI && b.admin, budget)
	if !ok {return false}
	measured := seen == b.stamps[kind] && apple_measure_file(fd, seen.stat, b.pins[kind], budget, dst)
	closed := px.close(fd) == .OK
	return measured && closed && apple_stat_bound(b, kind, budget)
}

@(private)
apple_binding_id :: proc(b: ^Apple_Local_Binding, name: string, policy: Apple_Policy) -> [32]u8 {
	h: sha2.Context_256
	sha2.init_256(&h)
	apple_hash_string(&h, "noko-media-apple-local-NMA1")
	apple_hash_string(&h, name)
	apple_hash_string(&h, b.profile.target.image)
	apple_hash_string(&h, APPLE_LOCAL_VERSION)
	apple_hash_string(&h, policy.path)
	apple_hash_number(&h, u64(policy.trust_admin_group))
	apple_hash_number(&h, u64(len(policy.versions)))
	for v in policy.versions {apple_hash_string(&h, v)}
	r := b.profile.resources
	for n in ([4]u32{r.memory_mib, r.cpus, r.pids, r.timeout_seconds}) {apple_hash_number(&h, u64(n))}
	for kind in Apple_File {
		apple_hash_string(&h, b.paths[kind])
		sha2.update(&h, b.pins[kind][:])
		apple_hash_stat(&h, b.stamps[kind].stat)
		sha2.update(&h, b.stamps[kind].ancestry[:])
	}
	result: [32]u8
	sha2.final(&h, result[:])
	return result
}

@(private)
apple_version_probe :: proc(b: ^Apple_Local_Binding, prefix: string, budget: Apple_Budget,
                             a: mem.Allocator) -> (Probe_Output, bool) {
	deadline := time.tick_add(time.tick_now(), 10 * time.Second)
	budget := budget
	if time.tick_diff(deadline, budget.deadline) > 0 {budget.deadline = deadline}
	if !apple_measure_bound(b, .CLI, budget) {return {}, false}
	path, path_err := strings.clone_to_cstring(b.paths[.CLI], a)
	env, env_err := strings.concatenate({"CONTAINER_INSTALL_ROOT=", prefix}, a)
	if path_err != nil || env_err != nil {return {}, false}
	variable, var_err := strings.clone_to_cstring(env, a)
	if var_err != nil {return {}, false}
	out, out_err := make([]u8, 4096, a)
	err, err_err := make([]u8, 4096, a)
	if out_err != nil || err_err != nil {return {}, false}
	argv := [3]cstring{path, "--version", nil}
	envp := [2]cstring{variable, nil}
	child: Apple_Child
	started := apple_start(path, argv[:], envp[:], budget, &child)
	buffers := [3]Apple_Pipe_Buffer{{bytes = out}, {bytes = err}, {}}
	result := Outcome.Failed
	if started {result = apple_pump(&child, &buffers, budget)}
	closed := apple_close_child(&child)
	reaped := apple_kill_and_reap(&child)
	if result != .Ok || !closed || !reaped || !apple_stat_bound(b, .CLI, budget) {return {}, false}
	return {stdout = string(out[:buffers[0].used]), stderr = string(err[:buffers[1].used])}, true
}

// Only startup, reopen and worker entry call this with identity_only=false.
// The renewal path returns a fingerprint for comparison, never an Admission.
// The allocator is a selection arena and owns every returned string.
apple_local_observe :: proc(profile: Profile, policy: Apple_Policy, settings_name, root: string,
                            pins: [4][32]u8, budget_end: time.Tick, alive: proc(rawptr) -> bool,
                            live_ctx: rawptr, identity_only: bool, a: mem.Allocator) -> (Admission, Apple_Local_Binding, Outcome) {
	if !apple_supported() {return {}, {}, .Refused}
	target := profile.target
	if target.runtime != .Apple_Container || target.cgroup != .Absent || !valid_runner_path(target.runner_path) ||
	   policy.path != target.runner_path || !valid_image_id(target.image) || !valid_resources(profile.resources) ||
	   !apple_version_allowed(policy, APPLE_LOCAL_VERSION) {return {}, {}, .Refused}
	budget := Apple_Budget{time.tick_add(time.tick_now(), time.Duration(profile.resources.timeout_seconds) * time.Second), alive, live_ctx}
	if alive != nil && time.tick_diff(budget_end, budget.deadline) > 0 {budget.deadline = budget_end}
	path, path_err := strings.clone(target.runner_path, a)
	image, image_err := strings.clone(target.image, a)
	if path_err != nil || image_err != nil {return {}, {}, .Failed}
	profile := profile
	profile.target.runner_path, profile.target.image = path, image
	prefix := path[:len(path) - len("/libexec/container")]
	b := Apple_Local_Binding{profile = profile, root = root, admin = policy.trust_admin_group, deadline = budget.deadline}
	b.paths[.CLI] = path
	observed := Observation{canonical_path = path}
	count := strings.count(path, "/")
	ancestors, allocated := make([]Ancestor, count, a)
	if allocated != nil {return {}, {}, .Failed}
	observed.ancestors = ancestors
	for pin, i in pins {b.pins[Apple_File(i)] = pin}
	b.pins[.Root] = apple_decode_hex(image)
	for kind in Apple_File {
		if kind != .CLI {
			parts: []string
			switch kind {
			case .CLI:
			case .Helper: parts = {prefix, "/libexec/noko-media-apple"}
			case .Kernel: parts = {prefix, "/share/noko-media/kernel"}
			case .Init: parts = {prefix, "/share/noko-media/init.ext4"}
			case .Root: parts = {prefix, "/share/noko-media/root-", image[7:], ".ext4"}
			}
			payload, err := strings.concatenate(parts, a)
			if err != nil {return {}, {}, .Failed}
			b.paths[kind] = payload
		}
		if b.pins[kind] == {} {return {}, {}, .Refused}
		dirs := ancestors if kind == .CLI else nil
		fd, stamp, ok := apple_open_trusted(b.paths[kind], kind, kind == .CLI && b.admin, budget, dirs)
		if !ok {return {}, {}, .Refused}
		b.stamps[kind] = stamp
		measured := identity_only || apple_measure_file(fd, stamp.stat, b.pins[kind], budget)
		closed := px.close(fd) == .OK
		if !measured || !closed || !apple_stat_bound(&b, kind, budget) {return {}, {}, .Refused}
	}
	observed.before = b.stamps[.CLI].stat.identity
	if apple_fixture_prefix(path) && observed.before.uid == u32(px.geteuid()) {observed.before.uid = 0}
	observed.before.digest = b.pins[.CLI]
	observed.after = observed.before
	if !check_apple_trust(profile, policy, &observed) {return {}, {}, .Refused}
	b.identity = apple_binding_id(&b, settings_name, policy)
	if identity_only {return {}, b, .Ok}
	if !apple_helper_signed(b.paths[.Helper]) || !apple_stat_bound(&b, .Helper, budget) {
		return {}, {}, .Refused
	}
	version, available := apple_version_probe(&b, prefix, budget, a)
	if !available || !apple_local_release(version.stdout) {return {}, {}, .Refused}
	observed.version_stdout = version.stdout
	if _, allowed := check_apple_version(policy, &observed); !allowed {return {}, {}, .Refused}
	sentinel := transmute([]u8)string(APPLE_SENTINEL)
	capture := apple_guest(&b, .Measure, {}, sentinel, budget, a)
	if capture.outcome != .Ok {return {}, {}, capture.outcome}
	if !apple_guest_measurement(capture.stdout, profile.resources) {return {}, {}, .Refused}
	for kind in Capability {
		op := Apple_Operation(u8(Apple_Operation.Ffmpeg_Version) + u8(kind))
		probe := apple_guest(&b, op, {}, sentinel, budget, a)
		if probe.outcome != .Ok {return {}, {}, probe.outcome}
		observed.capabilities[kind] = {stdout = string(probe.stdout), stderr = string(probe.stderr)}
	}
	observed.inspected_image, observed.capability_image = image, image
	observed.capability_runtime, observed.capability_mount = "apple-container", GUEST_MOUNT
	observed.observed_limits = profile.resources // Proven by the fixed guest measurement above.
	observed.network, observed.rootfs, observed.input_access = "none", "read-only", "read-only"
	admission, admitted := admit(profile, policy, observed)
	if !admitted || !apple_live(budget) {return {}, {}, .Refused}
	return admission, b, .Ok
}
