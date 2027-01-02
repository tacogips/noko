#+test
#+build darwin
// Lifecycle adapter tests over synthetic inert sources below ./.raven.
package pluginregistry_local

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
World :: struct {
	home, work, source, next, store: string,
}

@(private = "file")
z :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
join :: proc(a, b: string) -> string {
	return fmt.tprintf("%s/%s", a, b)
}

@(private = "file")
make_dir :: proc(t: ^testing.T, path: string) {
	testing.expect(t, posix.mkdir(z(path), transmute(posix.mode_t)u16(0o700)) == .OK)
	testing.expect(t, posix.chmod(z(path), transmute(posix.mode_t)u16(0o700)) == .OK)
}

@(private = "file")
write_manifest :: proc(t: ^testing.T, dir, version: string) {
	path := join(dir, "noko-plugin.toml")
	fd := i32(posix.open(z(path), {.CREAT, .TRUNC, .WRONLY}, transmute(posix.mode_t)u16(0o600)))
	testing.expect(t, fd >= 0)
	defer close_fd(fd)
	testing.expect(t, posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK)
	text := fmt.tprintf("id='fixture'\nname='Fixture'\nversion='%s'\n[[actions]]\nname='run'\n", version)
	testing.expect(t, write_all(fd, transmute([]u8)text))
}

@(private = "file")
read_text :: proc(path: string) -> string {
	fd := i32(posix.open(z(path), {}))
	if fd < 0 {return ""}
	defer close_fd(fd)
	buf := make([]u8, 8192, context.temp_allocator)
	n := posix.read(posix.FD(fd), raw_data(buf), uint(len(buf)))
	return string(buf[:max(int(n), 0)])
}

@(private = "file")
exists :: proc(path: string) -> bool {
	s: posix.stat_t
	return posix.lstat(z(path), &s) == .OK
}

@(private = "file")
make_world :: proc(t: ^testing.T) -> World {
	resolved: [posix.PATH_MAX + 1]u8
	parent := posix.realpath(".raven", raw_data(resolved[:]))
	testing.expect(t, parent != nil)
	template := fmt.tprintf("%s/plugin-life-XXXXXX", string(parent))
	buf := make([]u8, len(template) + 1, context.temp_allocator)
	copy(buf, template)
	testing.expect(t, posix.mkdtemp(raw_data(buf)) != nil)
	base := string(buf[:len(template)])
	w := World{home = join(base, "home"), work = join(base, "work"), source = join(base, "source one"), next = join(base, "next")}
	for path in ([?]string{w.home, w.work, w.source, w.next}) {make_dir(t, path)}
	write_manifest(t, w.source, "1.0.0")
	write_manifest(t, w.next, "2.0.0")
	w.store = join(w.home, ".noko/plugins")
	return w
}

@(private = "file")
call :: proc(w: World, args: ..string) -> (code: int, text: string) {
	out := make([dynamic]u8)
	defer delete(out)
	diag := make([dynamic]u8)
	defer delete(diag)
	full := make([dynamic]string)
	defer delete(full)
	append(&full, ..args)
	append(&full, "--scope", "user", "--working-dir", w.work)
	code = run(full[:], w.home, &out, &diag, context.allocator)
	return code, strings.clone(fmt.tprintf("%s%s", string(out[:]), string(diag[:])), context.temp_allocator)
}

@(private = "file")
descriptor_count :: proc() -> (n: int) {
	for fd in 0 ..< 256 {
		if posix.fcntl(posix.FD(fd), .GETFD) != -1 {n += 1}
	}
	return
}

@(private = "file")
index_text :: proc(w: World) -> string {
	return read_text(join(w.store, "registry.json"))
}

@(private = "file")
copy_text :: proc(w: World) -> string {
	return read_text(join(w.store, "installed/fixture/noko-plugin.toml"))
}

@(test)
lifecycle_round_trip_after_reopen :: proc(t: ^testing.T) {
	w := make_world(t)
	descriptors := descriptor_count()
	code, _ := call(w, "uninstall", "fixture")
	testing.expect_value(t, code, 1)
	testing.expect(t, !exists(join(w.home, ".noko")))
	code, _ = call(w, "install", w.source, "--trust", "write")
	testing.expect_value(t, code, 1)
	testing.expect(t, !exists(join(w.home, ".noko")))

	code, _ = call(w, "install", w.source, "--trust", "write", "--yes")
	testing.expect_value(t, code, 0)
	testing.expect_value(t, copy_text(w), read_text(join(w.source, "noko-plugin.toml")))
	testing.expect(t, strings.contains(index_text(w), `"trust_tier":"Write"`))
	code, _ = call(w, "update", "fixture", w.next)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, copy_text(w), read_text(join(w.next, "noko-plugin.toml")))
	testing.expect(t, strings.contains(index_text(w), `"trust_tier":"Read"`))
	code, _ = call(w, "trust", "fixture", "--tier", "emit", "--yes")
	testing.expect_value(t, code, 0)
	listed, text := call(w, "list", "--output", "json")
	testing.expect_value(t, listed, 0)
	testing.expect_value(t, text, `[{"name":"fixture","source":"installed","state":"enabled","version":"2.0.0"}]` + "\n")
	code, _ = call(w, "uninstall", "fixture")
	testing.expect_value(t, code, 0)
	testing.expect(t, !exists(join(w.store, "installed/fixture")))

	code, _ = call(w, "link", w.source)
	testing.expect_value(t, code, 0)
	testing.expect(t, !exists(join(w.store, "installed/fixture")))
	write_manifest(t, w.source, "1.0.1")
	before := index_text(w)
	code, _ = call(w, "trust", "fixture", "--tier", "write", "--yes")
	testing.expect_value(t, code, 1)
	testing.expect_value(t, index_text(w), before)
	code, _ = call(w, "unlink", "fixture")
	testing.expect_value(t, code, 0)
	testing.expect(t, exists(join(w.source, "noko-plugin.toml")))
	testing.expect_value(t, descriptor_count(), descriptors)
}

when FAULTS {
	@(private = "file")
	drift_from, drift_to: cstring

	@(private = "file")
	drift :: proc() {
		_ = posix.rename(drift_from, drift_to)
	}

	// Every failure or interruption reopens as the complete old or new state.
	@(test)
	interrupted_updates_recover_whole_states :: proc(t: ^testing.T) {
		descriptors := descriptor_count()
		for fault in ([?]Fault {
				.Short_Write,
				.File_Sync,
				.Move,
				.Rename,
				.Dir_Sync,
				.Reopen,
				.Stop_Journaled,
				.Stop_Old_Moved,
				.Stop_New_Placed,
				.Stop_Committed,
			}) {
			w := make_world(t)
			code, _ := call(w, "install", w.source)
			testing.expect_value(t, code, 0)
			old_index, old_copy := index_text(w), copy_text(w)
			fault_next = fault
			code, _ = call(w, "update", "fixture", w.next)
			fault_next = .None
			testing.expect_value(t, code, 1)
			// A confirmed baseline trust writes nothing but recovers first.
			code, _ = call(w, "trust", "fixture", "--tier", "read", "--yes")
			testing.expect_value(t, code, 0)
			committed := fault == .Dir_Sync || fault == .Reopen || fault == .Stop_Committed
			if committed {
				testing.expect(t, index_text(w) != old_index)
				testing.expect_value(t, copy_text(w), read_text(join(w.next, "noko-plugin.toml")))
			} else {
				testing.expect_value(t, index_text(w), old_index)
				testing.expect_value(t, copy_text(w), old_copy)
			}
			testing.expect(t, !exists(join(w.store, ".installed-transaction.json")))
			code, _ = call(w, "uninstall", "fixture")
			testing.expect_value(t, code, 0)
		}
		testing.expect_value(t, descriptor_count(), descriptors)
	}

	@(test)
	unrecognized_journals_block_every_mutation :: proc(t: ^testing.T) {
		w := make_world(t)
		code, _ := call(w, "install", w.source)
		testing.expect_value(t, code, 0)
		old := index_text(w)
		fault_next = .Stop_New_Placed
		code, _ = call(w, "update", "fixture", w.next)
		testing.expect_value(t, code, 1)
		// A changed tree no longer matches its pin.
		write_manifest(t, join(w.store, "installed/fixture"), "9.0.0")
		for _ in 0 ..< 2 {
			blocked, text := call(w, "trust", "fixture", "--tier", "read", "--yes")
			testing.expect_value(t, blocked, 1)
			testing.expect(t, strings.contains(text, "recovery is required"))
		}
		testing.expect_value(t, index_text(w), old)
		testing.expect(t, exists(join(w.store, ".installed-transaction.json")))
	}

	@(test)
	swapped_source_cancels_the_approval :: proc(t: ^testing.T) {
		w := make_world(t)
		code, _ := call(w, "install", w.source)
		testing.expect_value(t, code, 0)
		old_index, old_copy := index_text(w), copy_text(w)
		// Equal bytes in a new file are still a changed input.
		other := join(w.home, "noko-plugin.toml")
		write_manifest(t, w.home, "2.0.0")
		drift_from, drift_to = z(other), z(join(w.next, "noko-plugin.toml"))
		commit_hook = drift
		refused, text := call(w, "update", "fixture", w.next, "--trust", "emit", "--yes")
		commit_hook = nil
		testing.expect_value(t, refused, 1)
		testing.expect(t, strings.contains(text, "changed during the operation"))
		testing.expect_value(t, index_text(w), old_index)
		testing.expect_value(t, copy_text(w), old_copy)
		testing.expect(t, !exists(join(w.store, ".installed-transaction.json")))
	}

	// Every step of a copy change that can fail or be interrupted.
	@(private = "file")
	COPY_FAULTS := [?]Fault {
		.Short_Write,
		.File_Sync,
		.Move,
		.Rename,
		.Dir_Sync,
		.Reopen,
		.Stop_Journaled,
		.Stop_Old_Moved,
		.Stop_New_Placed,
		.Stop_Committed,
	}

	@(private = "file")
	survives_commit :: proc(fault: Fault) -> bool {
		return fault == .Dir_Sync || fault == .Reopen || fault == .Stop_Committed
	}

	@(test)
	interrupted_removals_recover_whole_states :: proc(t: ^testing.T) {
		descriptors := descriptor_count()
		for fault in COPY_FAULTS {
			w := make_world(t)
			code, _ := call(w, "install", w.source)
			testing.expect_value(t, code, 0)
			old_index, old_copy := index_text(w), copy_text(w)
			fault_next = fault
			code, _ = call(w, "uninstall", "fixture")
			fault_next = .None
			testing.expect_value(t, code, 1)
			// The next writer recovers before it decides.
			code, _ = call(w, "trust", "fixture", "--tier", "read", "--yes")
			testing.expect_value(t, code, survives_commit(fault) ? 1 : 0)
			if survives_commit(fault) {
				testing.expect_value(t, index_text(w), `{"records":[],"version":1}` + "\n")
				testing.expect(t, !exists(join(w.store, "installed/fixture")))
			} else {
				testing.expect_value(t, index_text(w), old_index)
				testing.expect_value(t, copy_text(w), old_copy)
			}
			testing.expect(t, !exists(join(w.store, ".installed-transaction.json")))
		}
		testing.expect_value(t, descriptor_count(), descriptors)
	}

	@(test)
	interrupted_installs_recover_whole_states :: proc(t: ^testing.T) {
		descriptors := descriptor_count()
		for fault in COPY_FAULTS {
			w := make_world(t)
			code, _ := call(w, "install", w.source)
			testing.expect_value(t, code, 0)
			code, _ = call(w, "uninstall", "fixture")
			testing.expect_value(t, code, 0)
			empty := index_text(w)
			fault_next = fault
			code, _ = call(w, "install", w.source)
			fault_next = .None
			testing.expect_value(t, code, 1)
			// Removal succeeds only when the interrupted install had committed.
			code, _ = call(w, "uninstall", "fixture")
			testing.expect_value(t, code, survives_commit(fault) ? 0 : 1)
			testing.expect_value(t, index_text(w), empty)
			testing.expect(t, !exists(join(w.store, "installed/fixture")))
			testing.expect(t, !exists(join(w.store, ".installed-transaction.json")))
			code, _ = call(w, "install", w.source)
			testing.expect_value(t, code, 0)
		}
		testing.expect_value(t, descriptor_count(), descriptors)
	}

	@(test)
	interrupted_initialization_leaves_absence_or_a_whole_store :: proc(t: ^testing.T) {
		descriptors := descriptor_count()
		for fault in ([?]Fault{.Rename, .Dir_Sync}) {
			w := make_world(t)
			fault_next = fault
			code, _ := call(w, "install", w.source)
			fault_next = .None
			testing.expect_value(t, code, 1)
			published := fault == .Dir_Sync
			testing.expect_value(t, exists(join(w.home, ".noko")), published)
			code, _ = call(w, "install", w.source)
			testing.expect_value(t, code, published ? 1 : 0)
			testing.expect_value(t, copy_text(w), read_text(join(w.source, "noko-plugin.toml")))
		}
		testing.expect_value(t, descriptor_count(), descriptors)
	}

	@(test)
	foreign_owner_changes_nothing :: proc(t: ^testing.T) {
		w := make_world(t)
		code, _ := call(w, "install", w.source)
		testing.expect_value(t, code, 0)
		old_index, old_copy := index_text(w), copy_text(w)
		commands := [?][]string {
			{"trust", "fixture", "--tier", "emit", "--yes"},
			{"update", "fixture", w.next},
			{"uninstall", "fixture"},
			{"link", w.next},
		}
		for command in commands {
			fault_next = .Foreign_Owner
			refused, _ := call(w, ..command)
			fault_next = .None
			testing.expect_value(t, refused, 1)
			testing.expect_value(t, index_text(w), old_index)
			testing.expect_value(t, copy_text(w), old_copy)
		}
		code, _ = call(w, "uninstall", "fixture")
		testing.expect_value(t, code, 0)
	}

	@(test)
	swapped_link_cancels_the_elevation :: proc(t: ^testing.T) {
		w := make_world(t)
		code, _ := call(w, "link", w.source)
		testing.expect_value(t, code, 0)
		old_index := index_text(w)
		// Equal bytes in a new file.
		write_manifest(t, w.home, "1.0.0")
		drift_from, drift_to = z(join(w.home, "noko-plugin.toml")), z(join(w.source, "noko-plugin.toml"))
		commit_hook = drift
		refused, text := call(w, "trust", "fixture", "--tier", "emit", "--yes")
		commit_hook = nil
		testing.expect_value(t, refused, 1)
		testing.expect(t, strings.contains(text, "changed during the operation"))
		testing.expect_value(t, index_text(w), old_index)
	}
}
