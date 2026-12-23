#+build darwin
// Explicit creation of one inert package in an absent or empty destination.
package pkgcli

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import view "../pkgview"

// Interruption probes exist only in builds that define PKGCLI_FAULTS.
FAULTS :: #config(PKGCLI_FAULTS, false)

@(private)
RENAME_EXCL :: 4
@(private)
STAGED_WORKFLOW :: `{"id":"example","nodes":[]}` + "\n"
@(private)
MANIFEST_TEMP :: ".noko-init-manifest.tmp"

// "stop" ends the process and "sentinel" writes a competing file.
@(private)
interrupt_point :: proc(at: string, dir: i32 = -1) {
	when FAULTS {
		fault := string(posix.getenv("NOKO_PKG_FAULT"))
		if fault == strings.concatenate({"stop-", at}) {posix._exit(70)}
		if fault == strings.concatenate({"sentinel-", at}) && dir >= 0 {
			create_file(dir, "sentinel", "competing writer\n")
		}
		if fault == "mutate-read" && at == "read" {
			fd, found := open_dir(string(posix.getenv("NOKO_PKG_FAULT_DIR")))
			if found == .Found {
				c_renameatx(fd, "noko-lock.next", fd, "noko-lock.json", 0)
				close_fd(fd)
			}
		}
	}
}

@(private)
manifest_text :: proc(name, digest: string) -> string {
	integrity := object({"algorithm", "digest", "format"}, {str("sha256"), str(digest), str("noko-pkg-sha256-v1")})
	v := object({"integrity", "name", "version", "workflowDirectory"}, {integrity, str(name), str("0.1.0"), str(".")})
	return strings.concatenate({encode_json(v, true), "\n"})
}

@(private)
Owned :: struct {
	name: string,
	ino:  u64,
}

// Remove only entries whose identity is the one this process created.
@(private)
rollback :: proc(dir: i32, owned_entries: []Owned) {
	for entry in owned_entries {
		m, found := stat_at(dir, entry.name)
		if found == .Found && m.ino == entry.ino {posix.unlinkat(posix.FD(dir), cstr(entry.name), {})}
	}
}

// Write the pair into an owned directory. The manifest is renamed into place
// last as the commit marker.
@(private)
fill :: proc(dir: i32, name: string) -> string {
	owned_entries := make([dynamic]Owned)
	committed := false
	defer if !committed {rollback(dir, owned_entries[:])}
	workflow, wrote := create_file(dir, "workflow.json", STAGED_WORKFLOW)
	if !wrote {return "cannot create workflow definition"}
	append(&owned_entries, Owned{"workflow.json", workflow.ino})
	placeholder := manifest_text(name, fmt.aprintf("sha256:%064d", 0))
	staged, err := inspect(dir, transmute([]u8)placeholder)
	if err != "" {return err}
	final := manifest_text(name, staged.digest)
	marker, marked := create_file(dir, MANIFEST_TEMP, final)
	if !marked {return "cannot create manifest"}
	append(&owned_entries, Owned{MANIFEST_TEMP, marker.ino})
	interrupt_point("publish", dir)

	// Recheck contents and identities before commit.
	names, listed := list_dir(dir)
	want := []string{MANIFEST_TEMP, "workflow.json"}
	if !listed || !slice.equal(names, want) {return "destination changed during init"}
	after, found := stat_at(dir, "workflow.json")
	if found != .Found || after != workflow {return "destination changed during init"}
	if c_renameatx(dir, MANIFEST_TEMP, dir, "noko-package.json", RENAME_EXCL) != 0 {return "cannot publish manifest"}
	owned_entries[1].name = "noko-package.json"
	p, problem := inspect(dir)
	if problem != "" {return problem}
	if p.digest != p.manifest.digest || p.digest != staged.digest {return "package digest mismatch"}
	committed = true
	return ""
}

@(private)
init_message :: proc(r: view.Init_Refusal) -> string {
	switch r {
	case .None: return ""
	case .Working_Directory: return "refusing to initialize the working directory or its ancestor"
	case .Not_Directory: return "destination is not a directory"
	case .Manifest_Exists: return "manifest exists; use --overwrite"
	case .Replace: return "refusing to replace existing content"
	case .Occupied: return "destination is not empty"
	}
	return "init refused"
}

@(private)
run_init :: proc(c: Command, cwd: string) -> (int, string, string) {
	if len(c.operands) != 1 {return failure("expected one package argument")}
	directory, problem := typed_path(cwd, c.operands[0])
	if problem != "" {return failure(problem)}
	slash := strings.last_index_byte(directory, '/')
	leaf := directory[slash + 1:]
	name := c.package_name if c.has_name else leaf
	if name == "" {return failure("missing package name")}
	if !view.valid_package_name(name) {return failure("invalid package name")}
	ancestor := directory == "/" || directory == cwd || strings.has_prefix(cwd, strings.concatenate({directory, "/"}))
	if ancestor {return failure(init_message(view.init_decision(true, true, true, false, c.overwrite, 0)))}
	parent_path := directory[:max(slash, 1)]
	parent, parent_found := open_dir(parent_path)
	if parent_found != .Found {return failure("destination parent is missing or unsafe")}
	defer close_fd(parent)

	target, target_found := stat_at(parent, leaf)
	if target_found == .Failed {return failure("cannot inspect destination")}
	if target_found == .Found {
		if !is_dir(target) {return failure(init_message(view.init_decision(false, true, false, false, c.overwrite, 0)))}
		dir := open_dir_at(parent, leaf)
		if dir < 0 {return failure("cannot open destination")}
		defer close_fd(dir)
		names, listed := list_dir(dir)
		if !listed {return failure("cannot inspect destination")}
		refusal := view.init_decision(false, true, true, slice.contains(names, "noko-package.json"), c.overwrite, len(names))
		if refusal != .None {return failure(init_message(refusal))}
		if e := fill(dir, name); e != "" {return failure(e)}
		if posix.fsync(posix.FD(dir)) != .OK {return failure("created, but durability is uncertain")}
	} else {
		stage := fmt.aprintf(".noko-init-%d", posix.getpid())
		if posix.mkdirat(posix.FD(parent), cstr(stage), transmute(posix.mode_t)u16(0o755)) != .OK {
			return failure("cannot create staging directory")
		}
		dir := open_dir_at(parent, stage)
		if dir < 0 {return failure("cannot open staging directory")}
		defer close_fd(dir)
		published := false
		defer if !published {
			// Only an empty directory can be removed here.
			posix.unlinkat(posix.FD(parent), cstr(stage), {.REMOVEDIR})
		}
		if e := fill(dir, name); e != "" {return failure(e)}
		abandon := [2]string{"workflow.json", "noko-package.json"}
		identities: [2]Owned
		for entry, i in abandon {
			m, _ := stat_at(dir, entry)
			identities[i] = {entry, m.ino}
		}
		if posix.fsync(posix.FD(dir)) != .OK {
			rollback(dir, identities[:])
			return failure("cannot flush staging directory")
		}
		interrupt_point("rename", parent)
		if c_renameatx(parent, cstr(stage), parent, cstr(leaf), RENAME_EXCL) != 0 {
			rollback(dir, identities[:])
			return failure("destination appeared during init")
		}
		published = true
		if posix.fsync(posix.FD(parent)) != .OK {return failure("created, but durability is uncertain")}
	}
	if !c.json {return 0, fmt.aprintf("%s\n", directory), ""}
	v := object({"directory", "name"}, {str(directory), str(name)})
	return 0, strings.concatenate({encode_json(v), "\n"}), ""
}
