#+build darwin
package deliverylocal

import "core:fmt"
import "core:sys/posix"
import "core:time"
import dd ".."
import "../../storage"

@(private)
PROBE_TIMEOUT :: 15 * time.Second

@(private)
probe_bundle :: proc(workspace: ^Workspace, parent: posix.FD, id: dd.ID, version: string) -> (dd.Error, dd.Error) {
	tree: Bundle_Files
	err := bundle_dirs(&tree, parent, dd.BUNDLE_NAME, false)
	if err != .None do return err, close_bundle_dirs(&tree, parent, dd.BUNDLE_NAME, true)
	buffer: [64]u8
	probe_leaf := pin_name(".probe-", id, &buffer)
	wfd := workspace.directory.fd
	probe_id: dd.Root_ID
	scratch, created := create_dir(wfd, probe_leaf, &probe_id)
	if created != .None do return created, close_bundle_dirs(&tree, parent, dd.BUNDLE_NAME, true)
	home_id, cwd_id: dd.Root_ID
	home, home_error := create_dir(scratch.fd, "home", &home_id)
	cwd, cwd_error := Node{}, dd.Error.None
	err = home_error
	if err == .None {
		cwd, cwd_error = create_dir(scratch.fd, "cwd", &cwd_id)
		err = cwd_error
	}
	cleanup: dd.Error
	if err == .None do err, cleanup = product_probes(workspace, tree.dirs[.MacOS].fd, home.fd, cwd.fd, version)
	if home_error == .None do cleanup = first_error(cleanup, close_fd(home.fd))
	if cwd_id != {} && cwd_error == .None do cleanup = first_error(cleanup, close_fd(cwd.fd))
	if err != .Recovery_Required && cleanup == .None {
		cleanup = remove_known(scratch.fd, "cwd", DIR_MODE, cwd_id)
		if cleanup == .None do cleanup = remove_known(scratch.fd, "home", DIR_MODE, home_id)
	}
	cleanup = first_error(cleanup, finish_node(wfd, probe_leaf, scratch, false, .None))
	if err != .Recovery_Required && cleanup == .None do cleanup = remove_known(wfd, probe_leaf, DIR_MODE, probe_id)
	return err, first_error(cleanup, close_bundle_dirs(&tree, parent, dd.BUNDLE_NAME, true))
}

@(private)
probe_env :: proc(home: posix.FD, prefix: string, buffer: ^[PATH_CAP+64]u8) -> string {
	path: [PATH_CAP]u8
	n := fd_path(home, &path)
	if n == 0 do return ""
	copy(buffer[:], prefix)
	copy(buffer[len(prefix):], path[:n])
	return string(buffer[:len(prefix)+n])
}

@(private)
product_probes :: proc(workspace: ^Workspace, bin, home, cwd: posix.FD, version: string) -> (dd.Error, dd.Error) {
	prefixes := [?]string{"HOME=", "TMPDIR=", "TMP=", "TEMP=", "XDG_CONFIG_HOME=", "XDG_DATA_HOME=", "XDG_STATE_HOME=", "XDG_CACHE_HOME="}
	env_slots: [len(prefixes)][PATH_CAP+64]u8
	env: [len(prefixes)+2]string
	for prefix, i in prefixes {
		env[i] = probe_env(home, prefix, &env_slots[i])
		if env[i] == "" do return .Identity, .None
	}
	env[len(prefixes)] = "PATH="
	env[len(prefixes)+1] = "LC_ALL=C"
	path_slots: [2][PATH_CAP]u8
	cli := join_path(bin, "noko", &path_slots[0])
	app := join_path(bin, "noko-app", &path_slots[1])
	if cli == "" || app == "" do return .Bounds, .None
	streams, allocation := new(Child_Streams)
	if allocation != nil do return .Allocation, .None
	defer free(streams)
	want: [256]u8
	version_line := fmt.bprintf(want[:], "noko %s (odin)\n", version)
	probes := [?]struct{exe, arg, stdout, stderr: string, code: i32}{
		{cli, "--version", version_line, "", 0},
		{app, "--help", "usage: noko-app [--help]\n", "", 0},
		{app, "--invalid-delivery-probe", "", "usage: noko-app [--help]\n", 2},
	}
	for p in probes {
		args := [?]string{p.exe, p.arg}
		err, cleanup := run_child(workspace, p.exe, args[:], env[:], cwd, nil, PROBE_TIMEOUT, streams)
		if err != .None || cleanup != .None do return err, cleanup
		if streams.code != p.code || string(streams.out[:streams.nout]) != p.stdout ||
			string(streams.err[:streams.nerr]) != p.stderr {return .Image, .None}
	}
	return storage_probe(workspace, cli, env[:], cwd, streams)
}

@(private)
storage_probe :: proc(workspace: ^Workspace, cli: string, env: []string, cwd: posix.FD, capture: ^Child_Streams) -> (dd.Error, dd.Error) {
	s: posix.stat_t
	if posix.fstat(cwd, &s) != .OK do return .IO, .None
	base := identity(s)
	now := time.to_unix_nanoseconds(time.now())
	if now <= 0 || now > max(i64) - i64(2 * PROBE_TIMEOUT) do return .IO, .None
	grant := storage.encode_grant({
		grant = {bucket = "delivery-fixture", prefix = "probe/", verbs = {.List}, max_bytes = 512, owner = 1, generation = 1, live = true},
		dir_dev = base.device, dir_ino = base.inode, deadline_ns = u64(now + i64(2 * PROBE_TIMEOUT)),
	})
	if grant == nil do return .Allocation, .None
	defer delete(grant)
	pipe := Pipe{-1, -1}
	err := make_pipe(&pipe, false)
	if err == .None do err = write_all(pipe[1], grant)
	dir := posix.FD(-1)
	if err == .None {
		dir = posix.FD(posix.fcntl(cwd, .DUPFD_CLOEXEC, i32(10)))
		if dir < 0 do err = .IO
	}
	cleanup: dd.Error
	if err == .None {
		maps := [?]FD_Map{{dir, 3}, {pipe[0], 4}}
		args := [?]string{cli, "storage", "list", "--dir-fd", "3", "--grant-fd", "4", "--attempt", "1",
			"--owner", "1", "--generation", "1", "--bucket", "delivery-fixture", "--prefix", "probe/", "--limit", "1"}
		err, cleanup = run_child(workspace, cli, args[:], env, cwd, maps[:], PROBE_TIMEOUT, capture)
		if err == .None && (capture.code != 0 || capture.nout != 0 || capture.nerr != 0) do err = .Image
	}
	cleanup = first_error(cleanup, close_pipe(&pipe))
	cleanup = first_error(cleanup, close_fd(dir))
	return err, cleanup
}
