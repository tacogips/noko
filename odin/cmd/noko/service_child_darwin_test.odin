#+test
#+build darwin
package main

import sm "../../servicemanifest"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
service_child_closed_grammar_and_result :: proc(t: ^testing.T) {
	args := [?]string{"inspect", "--root", "/synthetic/root", "--profile", "inspect", "--id", SERVICE_CHILD_ID}
	opts, ok := service_child_parse(args[:])
	testing.expect(t, ok)
	_, granted := service_child_ceiling(opts)
	testing.expect(t, !granted)
	for word in ([?]string{"--authorize-read", "--scope", "--selection", "--verbose"}) {
		bad := [?]string{args[0], args[1], args[2], args[3], args[4], args[5], args[6], word}
		_, parsed := service_child_parse(bad[:])
		testing.expectf(t, !parsed, "inspect accepted %s", word)
	}
	out: [SC_RESULT_MAX]byte
	text, valid := service_child_result(transmute([]byte)string(` { "items" : ["a","\u0062","c.d"] } `), &out)
	testing.expect(t, valid)
	testing.expect_value(t, text, `{"items":["a","b","c.d"]}`)
	for raw in ([?]string{
		`{"items":["a","a"]}`, `{"items":["b","a"]}`, `{"items":["a",]}`, `{"items":[""]}`,
		`{"items":["x/y"]}`, `{"items":["a\u0000"]}`, `{"items":["日本"]}`, `{"items":["b" "c"]}`,
		`{"items":[],"items":[]}`, `{"items":[]}{}`, `{"items":null}`, `[]`,
		`{"items":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]}`,
	}) {
		_, parsed := service_child_result(transmute([]byte)raw, &out)
		testing.expectf(t, !parsed, "accepted malformed result %s", raw)
	}
}

@(test)
service_child_profile_uses_literal_rules :: proc(t: ^testing.T) {
	buf: [SC_PROFILE_MAX]byte
	cpath := `/private/work/quoted"\directory/list`
	p, ok := service_child_profile(buf[:], cpath)
	if !testing.expect(t, ok) {return}
	text := string(p)
	testing.expect(t, strings.has_prefix(text, "(version 1)\n(deny default)\n"))
	testing.expect(t, strings.contains(text, `(allow process-exec (literal "/private/work/quoted\"\\directory/list"))`))
	testing.expect_value(t, strings.count(text, "(allow process-exec"), 1)
	for word in ([?]string{"(deny process-fork)", "(deny network*)", "(deny file-write*)"}) {
		testing.expect(t, strings.contains(text, word))
	}
	for word in ([?]string{"subpath", "regex", "mach-lookup", "allow network", "allow process-fork", "allow file-write"}) {
		testing.expect(t, !strings.contains(text, word))
	}
	_, ok = service_child_profile(buf[:16], cpath)
	testing.expect(t, !ok)
	_, ok = service_child_profile(buf[:], "/private/non\x00literal")
	testing.expect(t, !ok)
}

@(private = "file")
Service_Child_Test_Cut :: enum {
	Baseline, Spawn_Failure, Bad_Profile, Source_Swap, Revoke,
	Stop_Before, Stop_Running, Cleanup, Copy_Swap, Probe_Capture, Unbound, Stale, Denied,
}

@(private = "file")
Service_Child_Test :: struct {
	cut: Service_Child_Test_Cut,
	source, alternate: cstring,
	policy: Service_Child_Policy,
	owner: ^posix.FD,
	pid: posix.pid_t,
	wrappers, helpers: int,
	changes_ok: bool,
}

@(private = "file")
service_child_test_descriptors :: proc() -> (count: int) {
	for i in 0 ..< 256 {
		if posix.fcntl(posix.FD(i), .GETFD) != -1 {count += 1}
	}
	return
}

@(private = "file")
service_child_test_replace :: proc(state: ^Service_Child_Test, dir: i32, name: cstring) {
	dir_fd := posix.FD(dir)
	state.changes_ok = posix.renameat(dir_fd, name, dir_fd, "retained") == .OK &&
		write_new_file(dir, name, transmute([]byte)string("replacement"))
}

@(private = "file")
service_child_test_cut :: proc(data: rawptr, dir: i32) {
	state := cast(^Service_Child_Test)data
	#partial switch state.cut {
	case .Source_Swap, .Revoke:
		state.changes_ok = posix.rename(state.alternate, state.source) == 0
		if state.cut == .Revoke {
			code := service_child_policy_lock(state.policy, -1, time.tick_now())
			if code != "" {
				state.changes_ok = false
				return
			}
			removed := posix.unlinkat(state.policy.fd, "list.sha256", {}) == .OK
			unlocked := service_child_policy_unlock(state.policy)
			state.changes_ok = state.changes_ok && removed && unlocked
		}
	case .Stop_Before:
		state.changes_ok = service_child_close(state.owner)
	case .Copy_Swap:
		service_child_test_replace(state, dir, SC_COPY)
	}
}

@(private = "file")
service_child_test_cleanup :: proc(data: rawptr, dir: i32, name: cstring) {
	state := cast(^Service_Child_Test)data
	if state.cut == .Cleanup {service_child_test_replace(state, dir, name)}
}

@(private = "file")
service_child_test_spawn :: proc(data: rawptr, pid: posix.pid_t) {
	state := cast(^Service_Child_Test)data
	state.wrappers += 1
	state.pid = pid
}

@(private = "file")
service_child_test_entry :: proc(data: rawptr) {
	state := cast(^Service_Child_Test)data
	state.helpers += 1
	if state.cut == .Stop_Running {state.changes_ok = service_child_close(state.owner)}
}

@(private = "file")
service_child_test_case :: proc(
	t: ^testing.T, base, label: string, cut: Service_Child_Test_Cut, status, wrappers, helpers: int,
) {
	before := service_child_test_descriptors()
	descriptors := [2]posix.FD{-1, -1}
	defer {
		testing.expect(t, service_child_pair_close(&descriptors))
		testing.expect_value(t, service_child_test_descriptors(), before)
	}
	if !testing.expect(t, service_child_pipe(&descriptors)) {return}
	case_buf, home_buf, root_buf, selection_buf, source_buf, variant_buf, policy_buf: [1025]byte
	if !testing.expect(t, len(base) + len(label) + 1 < len(case_buf)) {return}
	n := copy(case_buf[:], base)
	case_buf[n] = '/'
	n += 1 + copy(case_buf[n+1:], label)
	case_path := string(case_buf[:n])
	home, home_ok := service_child_join(home_buf[:], case_path, "/home")
	root, root_ok := service_child_join(root_buf[:], case_path, "/root")
	_, sel_ok := service_child_join(selection_buf[:], case_path, "/selection")
	_, src_ok := service_child_join(source_buf[:], root, "/shared/bin/list")
	_, var_ok := service_child_join(variant_buf[:], case_path, "/alternate")
	if !testing.expect(t, home_ok && root_ok && sel_ok && src_ok && var_ok) {return}
	selection_file := posix.open(cstring(&selection_buf[0]), {.NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, selection_file >= 0) {return}
	line: [64]byte
	read := service_child_read(selection_file, line[:]) && service_child_eof(selection_file)
	closed := posix.close(selection_file) == .OK
	selection, decoded := service_child_digest(string(line[:]))
	if !testing.expect(t, read && closed && decoded) {return}
	policy, policy_code := service_child_policy_open(home, root, &policy_buf)
	defer service_child_close(&policy.fd)
	if !testing.expect(t, policy.fd >= 0 && policy_code == "") {return}

	// lifetime: these stack values outlive the synchronous host and its hooks.
	state := Service_Child_Test{
		cut = cut, source = cstring(&source_buf[0]), alternate = cstring(&variant_buf[0]),
		policy = policy, owner = &descriptors[1], changes_ok = true,
	}
	hooks := Service_Child_Hooks{
		data = &state,
		after_copy = service_child_test_cut,
		spawned = service_child_test_spawn,
		first_output = service_child_test_entry,
		fail_spawn = cut == .Spawn_Failure,
		bad_profile = cut == .Bad_Profile,
		remove = File_Write{data = &state, remove = service_child_test_cleanup},
	}
	opts := Service_Child_Options{root = root, profile = sm.PROFILE_READER, id = SERVICE_CHILD_ID,
		invoke = true, authorized = true, selection = selection}
	got := service_child_run(opts, home, descriptors[0], time.tick_now(), hooks)
	testing.expectf(t, got == status, "%s exit %v, wanted %v", label, got, status)
	testing.expect(t, state.changes_ok)
	testing.expect_value(t, state.wrappers, wrappers)
	testing.expect_value(t, state.helpers, helpers)
	if state.pid > 0 {
		testing.expect(t, posix.kill(state.pid, .NONE) != .OK && posix.errno() == .ESRCH)
	}
}

// The offline driver provides digest-pinned real native inputs and selects
// this test. No production argv or environment can enable a test cut.
@(test)
service_child_native_faults :: proc(t: ^testing.T) {
	buf: [1025]byte
	base := os.get_env(buf[:], "NOKO_SERVICE_CHILD_HOST_FIXTURES")
	if base == "" {return} // integration coverage belongs to service_child.py
	if !testing.expect(t, service_root_clean_ok(base)) {return}
	service_child_test_case(t, base, "baseline", .Baseline, 0, 1, 1)
	service_child_test_case(t, base, "spawn-failure", .Spawn_Failure, 1, 0, 0)
	service_child_test_case(t, base, "bad-profile", .Bad_Profile, 1, 1, 0)
	service_child_test_case(t, base, "source-swap", .Source_Swap, 0, 1, 1)
	service_child_test_case(t, base, "revoke", .Revoke, 1, 0, 0)
	service_child_test_case(t, base, "stop-before", .Stop_Before, 1, 0, 0)
	service_child_test_case(t, base, "stop-running", .Stop_Running, 1, 1, 1)
	service_child_test_case(t, base, "cleanup", .Cleanup, 1, 1, 1)
	service_child_test_case(t, base, "copy-swap", .Copy_Swap, 1, 0, 0)
	service_child_test_case(t, base, "probe-capture", .Probe_Capture, 0, 1, 1)
	service_child_test_case(t, base, "unbound", .Unbound, 1, 0, 0)
	service_child_test_case(t, base, "stale", .Stale, 1, 0, 0)
	service_child_test_case(t, base, "denied", .Denied, 1, 0, 0)
}
