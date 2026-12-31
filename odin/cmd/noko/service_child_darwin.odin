#+build darwin
package main

import flowrun "../../flowrun"
import packaging "../../packaging"
import pdfcli "../../pdfcli"
import local "../../servicemanifest/local"
import sm "../../servicemanifest"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:sys/posix"
import "core:time"

@(private)
service_child_platform :: proc(opts: Service_Child_Options) -> int {
	start := time.tick_now()
	home_buf: [1025]byte
	home := os.get_env(home_buf[:], "HOME")
	if opts.invoke {return service_child_delegate(opts, home, start)}
	return service_child_run(opts, home, -1, start)
}

// The supervisor gets authorization checked again from its own closed parser.
// Descriptor 0 is only for owner liveness and is never forwarded to the helper.
service_child_owner :: proc(args: []string) -> int {
	start := time.tick_now()
	flowrun.native_ignore_sigpipe()
	opts, parsed := service_child_parse(args)
	if !parsed || !opts.invoke {return service_refuse("denied")}
	if _, granted := service_child_ceiling(opts); !granted {return service_refuse("denied")}
	if opts.id != SERVICE_CHILD_ID {return service_refuse("unavailable")}
	st: posix.stat_t
	if posix.fstat(0, &st) != .OK || !posix.S_ISFIFO(st.st_mode) {return service_refuse("denied")}
	home_buf: [1025]byte
	return service_child_run(opts, os.get_env(home_buf[:], "HOME"), 0, start)
}

@(private)
Service_Child_View :: struct {
	row: sm.Row,
	parent_keys: [2]string,
	parent_origins: [2]sm.Digest,
	entry: sm.Selected_Entry,
	entry_digest, selection, revision: sm.Digest,
	available: bool,
}

@(private = "file")
service_child_source_code :: proc(err: sm.Source_Error, detail: sm.Error, invoke: bool) -> string {
	if err == .None {return ""}
	if err == .Budget || detail == .Budget {return "budget"}
	if err == .Out_Of_Memory || detail == .Out_Of_Memory {return "memory"}
	if err == .Unreadable {return "io"}
	if invoke {return "stale_selection"}
	return "compile" if err == .Compile else "source"
}

// Same load and reserved set as service_serve_load. Keep the exact opened root
// through commitment and launch, and preserve the typed loader failures.
@(private = "file")
service_child_load :: proc(root: ^local.Root, invoke: bool, svc: ^sm.Service) -> string {
	loaded, err, detail := sm.open_service(local.fs(root), .Darwin, SERVICE_RESERVED[:])
	if code := service_child_source_code(err, detail, invoke); code != "" {return code}
	svc^ = loaded
	return ""
}

@(private = "file")
service_child_binding :: proc(entry: sm.Selected_Entry, row: sm.Row, approved, digest: sm.Digest) -> bool {
	m := entry.operation
	if entry.source.kind != .Package || entry.source.version != SERVICE_CHILD_VERSION ||
	   row.input != "list_request" || row.output != "list_result" || row.required != {.Read} ||
	   m.kind != .Command || m.name != "list" || m.entrypoint != "bin/list" ||
	   len(m.aliases) != 0 || len(m.workflows) != 0 ||
	   len(m.args) != 1 || m.args[0] != "--fixed" || !m.has_timeout || m.timeout != 120 ||
	   !m.flags_present || len(m.flags) != 1 || m.flags[0] != (sm.Flag{"verbose", false, true}) ||
	   approved != digest {return false}
	target: packaging.Target = .Darwin_Arm64 when ODIN_ARCH == .arm64 else .Darwin_X64
	_, format := packaging.inspect_image(entry.bytes, target)
	return format == .None
}

@(private = "file")
service_child_view :: proc(
	svc: ^sm.Service, opts: Service_Child_Options, ceiling: sm.Scopes,
	root_info: ^posix.stat_t, approved: sm.Digest, has_policy: bool,
) -> (Service_Child_View, string) {
	index, found := sm.find_row(&svc.catalog, opts.id)
	if !found {return {}, "stale_selection" if opts.invoke else "unavailable"}
	sel, err := sm.select(&svc.catalog, opts.id, ceiling)
	if err != .None {
		return {}, "memory" if err == .Out_Of_Memory else service_error_name(err)
	}
	defer sm.release(&sel)
	if sm.recheck(sel, &svc.catalog, ceiling) != .External {return {}, "unavailable"}
	entry, valid := sm.selected_entry(svc, index)
	if !valid {return {}, "unavailable"}
	view := Service_Child_View{
		row = svc.catalog.rows[index], entry = entry, revision = svc.catalog.revision,
		parent_keys = {svc.loaded.package_root, svc.loaded.local_root},
		entry_digest = service_child_hash(entry.bytes),
	}
	links: [2]bool
	for &source in svc.loaded.sources {
		for key, i in view.parent_keys {
			if source.key != key {continue}
			digest, ok := sm.source_digest_of(svc.loaded.sources, key)
			if !ok {return {}, "compile"}
			view.parent_origins[i] = digest
			kind: sm.Source_Kind = .Package if i == 0 else .Local
			links[i] = source.kind == kind && source.key != entry.source.key &&
				slice.contains(source.children, entry.source.key)
		}
	}
	device, inode := u64(u32(root_info.st_dev)), u64(root_info.st_ino)
	pkg_key, local_key := view.parent_keys[0], view.parent_keys[1]
	view.selection = service_child_selection(sel, opts.profile, device, inode,
		pkg_key, local_key, approved, view.entry_digest)
	if opts.invoke && view.selection != opts.selection {
		if has_policy && approved != view.entry_digest {
			previously_approved := service_child_selection(sel, opts.profile, device, inode,
				pkg_key, local_key, view.entry_digest, view.entry_digest)
			if opts.selection == previously_approved {return {}, "denied"}
		}
		return {}, "stale_selection"
	}
	view.available = has_policy && links[0] && links[1] &&
		service_child_binding(entry, view.row, approved, view.entry_digest) &&
		service_child_profile_supported() && posix.access("/usr/bin/sandbox-exec", {.X_OK}) == .OK
	if opts.invoke && !view.available {return {}, "unavailable"}
	return view, ""
}

// Final admission and posix_spawn are serialized with owner-policy changes.
// All cleanup occurs before the invocation can publish a receipt.
@(private = "file")
service_child_invoke :: proc(
	opts: Service_Child_Options, root: ^local.Root, policy: Service_Child_Policy,
	view: ^Service_Child_View, owner: posix.FD, start: time.Tick, out: []byte, hooks: Service_Child_Hooks,
) -> (int, string) {
	staged: Service_Child_Copy
	code := service_child_copy_make(policy, view.entry.bytes, &staged)
	if code != "" {
		if !service_child_copy_close(&staged, hooks.remove) {return 0, "cleanup"}
		return 0, code
	}
	if hooks.after_copy != nil {hooks.after_copy(hooks.data, staged.dir.fd)}
	count, run_code := service_child_launch(opts, root, policy, view, owner, start, out, &staged, hooks)
	if !service_child_copy_close(&staged, hooks.remove) {
		if run_code != "" {_ = service_refuse(run_code)}
		return 0, "cleanup"
	}
	return count, run_code
}

@(private = "file")
service_child_launch :: proc(
	opts: Service_Child_Options, root: ^local.Root, policy: Service_Child_Policy,
	view: ^Service_Child_View, owner: posix.FD, start: time.Tick, out: []byte,
	staged: ^Service_Child_Copy, hooks: Service_Child_Hooks,
) -> (int, string) {
	dir_buf, path_buf: [1025]byte
	dir_name := string(private_dir_name(&staged.dir))
	// Reserve space for '/' and the terminating NUL.
	if len(policy.path) + len(dir_name) + 1 >= len(dir_buf) {return 0, "stage"}
	n := copy(dir_buf[:], policy.path)
	dir_buf[n] = '/'
	n += 1 + copy(dir_buf[n+1:], dir_name)
	dir := string(dir_buf[:n])
	path, fits := service_child_join(path_buf[:], dir, "/" + SC_COPY)
	if !fits {return 0, "stage"}

	if !service_child_profile_supported() || posix.access("/usr/bin/sandbox-exec", {.X_OK}) != .OK {
		return 0, "unavailable"
	}
	profile_buf: [SC_PROFILE_MAX]byte
	profile, ok := service_child_profile(profile_buf[:], path)
	if !ok {return 0, "launch"}
	if hooks.bad_profile {profile = "(version 1) (deny"} // test the real wrapper's setup refusal
	capture: Service_Child_Capture
	if !service_child_capture_open(&capture) {
		return 0, "io" if service_child_capture_close(&capture) else "cleanup"
	}
	pid, code, unlocked := service_child_admit_spawn(opts, root, policy, view, owner, start,
		dir, path, cstring(&path_buf[0]), profile, staged, &capture, hooks)
	count := 0
	if pid > 0 {
		count, code = service_child_supervise(pid, owner, start, &capture, out, hooks, unlocked)
	} else if !unlocked {
		code = "cleanup"
	}
	if !service_child_capture_close(&capture) {
		if code != "" {_ = service_refuse(code)}
		return 0, "cleanup"
	}
	return count, code
}

@(private = "file")
service_child_admit_spawn :: proc(
	opts: Service_Child_Options, root: ^local.Root, policy: Service_Child_Policy,
	view: ^Service_Child_View, owner: posix.FD, start: time.Tick, dir, path: string,
	native_path, profile: cstring, staged: ^Service_Child_Copy, capture: ^Service_Child_Capture,
	hooks: Service_Child_Hooks,
) -> (posix.pid_t, string, bool) {
	if code := service_child_policy_lock(policy, owner, start); code != "" {return 0, code, true}
	if _, granted := service_child_ceiling(opts); !granted {
		return 0, "denied", service_child_policy_unlock(policy)
	}
	approved, policy_code := service_child_policy_digest(policy)
	if policy_code == "io" {return 0, policy_code, service_child_policy_unlock(policy)}
	if policy_code != "" || approved != view.entry_digest {
		return 0, "denied", service_child_policy_unlock(policy)
	}
	if !service_child_at_path(posix.FD(root.fd), opts.root) ||
	   !service_child_copy_check(staged, dir, path, approved) {
		return 0, "stale_selection", service_child_policy_unlock(policy)
	}
	pid, code := service_child_spawn_wrapper(profile, native_path, posix.FD(staged.dir.fd), owner, start, capture, hooks)
	return pid, code, service_child_policy_unlock(policy)
}

// A withdrawal that completed during a failed graph read still takes
// precedence over reporting the graph failure.
@(private = "file")
service_child_view_failure :: proc(
	opts: Service_Child_Options, policy: Service_Child_Policy, approved: sm.Digest,
	owner: posix.FD, start: time.Tick, failure: string,
) -> int {
	if opts.invoke {
		if code := service_child_policy_lock(policy, owner, start); code != "" {return service_refuse(code)}
		current, code := service_child_policy_digest(policy)
		if !service_child_policy_unlock(policy) {return service_refuse("cleanup")}
		if code == "io" {return service_refuse(code)}
		if code != "" || current != approved {return service_refuse("denied")}
	}
	return service_refuse(failure)
}

@(private)
service_child_run :: proc(
	opts: Service_Child_Options, home: string, owner: posix.FD, start: time.Tick,
	hooks := Service_Child_Hooks{},
) -> int {
	ceiling, granted := service_child_ceiling(opts)
	if !granted {return service_refuse("denied")}
	policy_buf: [1025]byte
	policy, open_code := service_child_policy_open(home, opts.root, &policy_buf)
	if open_code != "" {return service_refuse(open_code)}
	defer service_child_close(&policy.fd)
	approved: sm.Digest
	has_policy := false
	if policy.fd >= 0 {
		if code := service_child_policy_lock(policy, owner, start); code != "" {return service_refuse(code)}
		code: string
		approved, code = service_child_policy_digest(policy)
		if !service_child_policy_unlock(policy) {return service_refuse("cleanup")}
		if code != "" && code != "absent" {return service_refuse(code)}
		has_policy = code == ""
	}
	if opts.invoke && !has_policy {return service_refuse("denied")}

	root, rerr := local.open_root(opts.root)
	if rerr != .None {
		code := "io" if rerr == .Unreadable else ("stale_selection" if opts.invoke else "root")
		return service_child_view_failure(opts, policy, approved, owner, start, code)
	}
	root_fd := posix.FD(root.fd)
	defer service_child_close(&root_fd)
	st: posix.stat_t
	if !service_child_at_path(root_fd, opts.root) {
		return service_child_view_failure(opts, policy, approved, owner, start, "stale_selection" if opts.invoke else "root")
	}
	if posix.fstat(root_fd, &st) != .OK {
		return service_child_view_failure(opts, policy, approved, owner, start, "io")
	}
	svc: sm.Service
	if code := service_child_load(&root, opts.invoke, &svc); code != "" {
		return service_child_view_failure(opts, policy, approved, owner, start, code)
	}
	defer sm.close_service(&svc)
	view, code := service_child_view(&svc, opts, ceiling, &st, approved, has_policy)
	if code != "" {return service_child_view_failure(opts, policy, approved, owner, start, code)}

	result: string
	canonical: [SC_RESULT_MAX]byte
	if opts.invoke {
		capture: [SC_OUTPUT_CAP]byte
		count, run_code := service_child_invoke(opts, &root, policy, &view, owner, start, capture[:], hooks)
		if run_code != "" {return service_refuse(run_code)}
		ok: bool
		result, ok = service_child_result(capture[:count], &canonical)
		if !ok || service_child_stop(owner, start) != "" {return service_refuse("unknown")}
	}
	root_closed := service_child_close(&root_fd)
	policy_closed := service_child_close(&policy.fd)
	if !root_closed || !policy_closed {return service_refuse("cleanup")}
	return service_child_publish(&view, result)
}

@(private)
SC_RECEIPT_MAX :: SC_RESULT_MAX + 4096

@(private = "file")
service_child_publish :: proc(view: ^Service_Child_View, result: string) -> int {
	hex: [7][64]byte
	line: [SC_RECEIPT_MAX]byte
	scopes := "\"read\"" if view.row.required == {.Read} else
		("\"discover\"" if view.row.required == {.Discover} else "\"discover\",\"read\"")
	head := fmt.bprintf(line[:],
		"{{\"id\":\"%s\",\"version\":\"%s\",\"input\":\"%s\",\"output\":\"%s\"," +
		"\"package_parent\":{{\"key\":\"%s\",\"origin\":\"%s\"}},\"local_parent\":{{\"key\":\"%s\",\"origin\":\"%s\"}}," +
		"\"child_origin\":\"%s\",\"entry_sha256\":\"%s\",\"revision\":\"%s\",\"required_scopes\":[%s]," +
		"\"available\":%v,\"selection\":\"%s\"",
		view.row.id, view.entry.source.version, view.row.input, view.row.output,
		view.parent_keys[0], service_child_hex(view.parent_origins[0], &hex[0]),
		view.parent_keys[1], service_child_hex(view.parent_origins[1], &hex[1]),
		service_child_hex(view.row.origin_digest, &hex[2]), service_child_hex(view.entry_digest, &hex[3]),
		service_child_hex(view.revision, &hex[4]), scopes, view.available, service_child_hex(view.selection, &hex[5]))
	// The loader bounds every interpolated field and the parser bounds the result.
	end := len(head)
	if result != "" {
		extra := fmt.bprintf(line[end:], ",\"handler\":\"%s\",\"result\":%s,\"result_sha256\":\"%s\"",
			SERVICE_CHILD_HANDLER, result, service_child_hex(service_child_hash(transmute([]byte)result), &hex[6]))
		end += len(extra)
	}
	end += copy(line[end:], "}\n")
	if !pdfcli.write_all(.Out, string(line[:end])) {
		return service_refuse("unknown" if result != "" else "io")
	}
	return 0
}
