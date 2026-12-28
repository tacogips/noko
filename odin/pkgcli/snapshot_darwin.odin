#+build darwin
// Validated packages as owned data, for a host that goes on to use the
// definitions and must not read them again: one directory, or the installations
// of one scope.
package pkgcli

import vmem "core:mem/virtual"
import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strings"
import view "../pkgview"

Snapshot_Workflow :: struct {
	id, path: string, // path is the package-relative folder, "" for the root
	bytes:    []u8, // the definition as the digest covers it
}

Snapshot :: struct {
	name, version, digest: string,
	dependencies:          []string, // sorted package names
	requirements:          []view.Dependency, // typed selectors of the same manifest
	workflows:             []Snapshot_Workflow, // sorted by id
}

Verified_Package :: struct {
	name, version: string,
	workflows:     []Snapshot_Workflow, // sorted by id
}

// What `package list` admits for one scope, with the evidence it rests on.
Verified_Scope :: struct {
	lock_name:  string, // "" without a lockfile
	lock_bytes: []u8,
	packages:   []Verified_Package, // one per lock entry, sorted by name
}

@(private)
SNAPSHOT_MEMORY :: "out of memory"

// Remembers any refused allocation or growth of one call. Appends, map inserts
// and builders drop data silently, so nothing collected is published once
// failed is set, even when later calls succeed.
@(private)
Latch :: struct {
	backing: mem.Allocator,
	failed:  bool,
}

// lifetime: l and its backing outlive every container that keeps this value.
@(private)
latch_allocator :: proc(l: ^Latch) -> mem.Allocator {
	return {latch_allocate, l}
}

@(private = "file")
latch_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	l := (^Latch)(data)
	out, err := l.backing.procedure(l.backing.data, mode, size, alignment, old, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		// The runtime asks for .Alloc again after .Mode_Not_Implemented.
		if size > 0 && err != nil && err != .Mode_Not_Implemented {l.failed = true}
	}
	return out, err
}

@(private)
copy_text :: proc(value: string, allocator: runtime.Allocator) -> (string, bool) {
	out, err := strings.clone(value, allocator)
	return out, err == nil && len(out) == len(value)
}

@(private)
copy_bytes :: proc(value: []u8, allocator: runtime.Allocator) -> ([]u8, bool) {
	out, err := make([]u8, len(value), allocator)
	if err != nil || len(out) != len(value) {return nil, false}
	copy(out, value)
	return out, true
}

@(private)
copy_workflows :: proc(definitions: []Definition, allocator: runtime.Allocator) -> (out: []Snapshot_Workflow, ok: bool) {
	workflows, err := make([]Snapshot_Workflow, len(definitions), allocator)
	if err != nil {return nil, false}
	for d, i in definitions {
		workflows[i] = {
			id    = copy_text(d.id, allocator) or_return,
			path  = copy_text(d.path, allocator) or_return,
			bytes = copy_bytes(d.bytes, allocator) or_return,
		}
	}
	return workflows, true
}

@(private)
snapshot_copy :: proc(p: Package, allocator: runtime.Allocator) -> (s: Snapshot, ok: bool) {
	s.name = copy_text(p.manifest.name, allocator) or_return
	s.version = copy_text(p.manifest.version, allocator) or_return
	s.digest = copy_text(p.digest, allocator) or_return
	names, names_err := make([]string, len(p.manifest.dependencies), allocator)
	if names_err != nil {return}
	requirements, requirements_err := make([]view.Dependency, len(names), allocator)
	if requirements_err != nil {return}
	for dependency, i in p.manifest.dependencies {
		names[i] = copy_text(dependency.name, allocator) or_return
		requirements[i] = {
			name = names[i],
			kind = copy_text(dependency.kind, allocator) or_return,
			registry = copy_text(dependency.registry, allocator) or_return,
			branch = copy_text(dependency.branch, allocator) or_return,
		}
	}
	s.requirements = requirements
	slice.sort(names)
	s.dependencies = names
	s.workflows = copy_workflows(p.definitions, allocator) or_return
	return s, true
}

@(private)
refusal_copy :: proc(problem: string, allocator: runtime.Allocator) -> string {
	reason, failed := strings.clone(problem[:min(len(problem), 512)], allocator)
	if failed != nil || reason == "" {return SNAPSHOT_MEMORY}
	return reason
}

// Validate the directory at path exactly as `package validate` does and hand out
// the facts and definition bytes of that sample. Everything belongs to
// allocator, which is expected to be an arena: a refusal publishes no part of
// the snapshot, and copies made before it stay until the arena goes.
snapshot :: proc(path, cwd: string, allocator := context.allocator) -> (s: Snapshot, err: string) {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {return {}, SNAPSHOT_MEMORY}
	defer vmem.arena_destroy(&arena)
	return snapshot_within(path, cwd, vmem.arena_allocator(&arena), allocator)
}

// snapshot with its working memory given by the caller, who releases it. The
// result never borrows from scratch.
@(private)
snapshot_within :: proc(path, cwd: string, scratch, allocator: runtime.Allocator) -> (s: Snapshot, err: string) {
	// lifetime: latch is this frame; every container using it dies with scratch.
	latch := Latch{backing = scratch}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator

	problem := "cannot resolve the working directory"
	p: Package
	if root, ok := real_path(cwd); ok {
		full: string
		full, problem = typed_path(root, path)
		if latch.failed {return {}, SNAPSHOT_MEMORY}
		if problem == "" {p, problem = validate_package(full)}
	}
	if latch.failed {return {}, SNAPSHOT_MEMORY}
	if problem != "" {return {}, refusal_copy(problem, allocator)}
	copied, ok := snapshot_copy(p, allocator)
	if !ok || latch.failed {return {}, SNAPSHOT_MEMORY}
	return copied, ""
}

@(private)
scope_copy :: proc(captured: Scope_Capture, allocator: runtime.Allocator) -> (v: Verified_Scope, ok: bool) {
	v.lock_name = copy_text(captured.lock.file, allocator) or_return
	v.lock_bytes = copy_bytes(captured.lock.bytes, allocator) or_return
	packages, err := make([]Verified_Package, len(captured.packages), allocator)
	if err != nil {return}
	for p, i in captured.packages {
		packages[i] = {
			name      = copy_text(p.name, allocator) or_return,
			version   = copy_text(p.version, allocator) or_return,
			workflows = copy_workflows(p.definitions, allocator) or_return,
		}
	}
	v.packages = packages
	return v, true
}

// The checks of `package list --scope`, twice against concurrent change, handing
// out what they admitted. Ownership is that of snapshot.
verified_scope :: proc(scope, cwd, home: string, allocator := context.allocator) -> (Verified_Scope, string) {
	return verified_scope_impl(scope, cwd, home, -1, allocator)
}

// The caller retains the exclusive guard on the requested store across this
// call and uses the same descriptor to protect publication.
verified_scope_guarded :: proc(scope, cwd, home: string, guard: i32, allocator := context.allocator) -> (Verified_Scope, string) {
	if guard < 0 {return {}, refusal_copy("missing exclusive package store guard", allocator)}
	return verified_scope_impl(scope, cwd, home, guard, allocator)
}

@(private)
verified_scope_impl :: proc(scope, cwd, home: string, guard: i32, allocator: runtime.Allocator) -> (Verified_Scope, string) {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {return {}, SNAPSHOT_MEMORY}
	defer vmem.arena_destroy(&arena)
	// lifetime: latch is this frame; every container using it dies with the arena.
	latch := Latch{backing = vmem.arena_allocator(&arena)}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator

	if scope != "project" && scope != "user" {return {}, refusal_copy("scope must be project or user", allocator)}
	root, ok := real_path(cwd)
	if !ok {return {}, refusal_copy("cannot resolve the working directory", allocator)}
	user := ""
	if strings.has_prefix(home, "/") {
		if resolved, found := real_path(home); found {user = resolved}
	}
	if scope == "user" && user == "" {return {}, refusal_copy("home directory is unavailable", allocator)}
	lock_root := root if scope == "project" else join(user, ".noko")
	store_root := join(root if scope == "project" else user, ".noko/packages")
	if latch.failed {return {}, SNAPSHOT_MEMORY}
	first, problem := capture_scope(lock_root, store_root, guard)
	if latch.failed {return {}, SNAPSHOT_MEMORY}
	if problem != "" {return {}, refusal_copy(problem, allocator)}
	interrupt_point("read")
	again, changed := capture_scope(lock_root, store_root, guard)
	if latch.failed {return {}, SNAPSHOT_MEMORY}
	if changed != "" {return {}, refusal_copy(changed, allocator)}
	if first.evidence != again.evidence {return {}, refusal_copy("package evidence changed while reading", allocator)}
	copied, whole := scope_copy(again, allocator)
	if !whole {return {}, SNAPSHOT_MEMORY}
	return copied, ""
}
