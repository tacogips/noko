// Package containerregistry holds the typed local container profile snapshot,
// its validation, transitions and default selection. It performs no IO and
// starts no process. The store, the CLI and replay share these decisions.
package containerregistry

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

MAX_PROFILES :: 256
MAX_DOCUMENT_BYTES :: 256 * 1024
MAX_NEW_IMAGE_BYTES :: 512
MAX_STORED_IMAGE_BYTES :: 1024
MAX_PATH_TAIL_BYTES :: 4095
MAX_NEW_NAME_BYTES :: 63
MAX_STORED_NAME_BYTES :: 64

Runtime :: enum u8 {
	Podman,
	Docker,
	Apple_Container,
}

// Absent means the document carries no cgroupManager field.
Cgroup :: enum u8 {
	Absent,
	Systemd,
	Cgroupfs,
	Auto,
}

// An empty runner_path means no runner is recorded.
Target :: struct {
	runtime:     Runtime,
	image:       string,
	runner_path: string,
	cgroup:      Cgroup,
}

Profile :: struct {
	name:   string,
	target: Target,
}

Default_Kind :: enum u8 {
	None,
	Named,
	Concrete,
}

Default :: struct {
	kind:   Default_Kind,
	name:   string,
	target: Target,
}

// Profiles stay sorted by name in ascending byte order. The snapshot owns every
// string it holds.
Snapshot :: struct {
	profiles:  [dynamic]Profile,
	selected:  Default,
	allocator: mem.Allocator,
}

Status :: enum u8 {
	Ok,
	Invalid_Name,
	Invalid_Image,
	Invalid_Path,
	Invalid_Cgroup,
	Exists,
	Capacity,
	Unavailable,
	Selected,
	Out_Of_Memory,
}

status_text :: proc(status: Status) -> string {
	switch status {
	case .Ok: return "ok"
	case .Invalid_Name: return "invalid container profile name"
	case .Invalid_Image: return "invalid container image"
	case .Invalid_Path: return "invalid container runner path"
	case .Invalid_Cgroup: return "cgroup manager requires podman"
	case .Exists: return "container profile already exists"
	case .Capacity: return "too many container profiles"
	case .Unavailable: return "container profile unavailable"
	case .Selected: return "container profile is the default"
	case .Out_Of_Memory: return "out of memory"
	}
	return "container registry error"
}

runtime_parse :: proc(text: string) -> (runtime: Runtime, ok: bool) {
	switch text {
	case "podman": return .Podman, true
	case "docker": return .Docker, true
	case "apple-container": return .Apple_Container, true
	}
	return .Podman, false
}

runtime_name :: proc(runtime: Runtime) -> string {
	switch runtime {
	case .Podman: return "podman"
	case .Docker: return "docker"
	case .Apple_Container: return "apple-container"
	}
	return "podman"
}

name_reserved :: proc(name: string) -> bool {
	if name == "default" || name == "auto" {return true}
	_, is_runtime := runtime_parse(name)
	return is_runtime
}

@(private)
is_alnum :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

// The grammar of a name that registration may create.
valid_new_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > MAX_NEW_NAME_BYTES || name_reserved(name) {return false}
	for i in 0 ..< len(name) {
		c := name[i]
		lower := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if !lower && !(i > 0 && c == '-') {return false}
	}
	return true
}

// The wider grammar of names that an existing document may hold.
valid_stored_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > MAX_STORED_NAME_BYTES || name_reserved(name) {return false}
	for i in 0 ..< len(name) {
		c := name[i]
		if !is_alnum(c) && !(i > 0 && (c == '-' || c == '_')) {return false}
	}
	return true
}

valid_image :: proc(image: string, limit: int) -> bool {
	if len(image) == 0 || len(image) > limit || !is_alnum(image[0]) {return false}
	for i in 0 ..< len(image) {
		c := image[i]
		if !is_alnum(c) && c != '/' && c != ':' && c != '@' && c != '.' && c != '_' && c != '-' {return false}
	}
	return true
}

// Absolute, normalized, bounded UTF-8 without ASCII controls.
valid_path :: proc(path: string) -> bool {
	if len(path) < 2 || path[0] != '/' {return false}
	tail := len(path) - 1
	if tail > MAX_PATH_TAIL_BYTES || !utf8.valid_string(path) {return false}
	start := 1
	for i in 1 ..= len(path) {
		if i < len(path) {
			if path[i] < 0x20 || path[i] == 0x7f {return false}
			if path[i] != '/' {continue}
		}
		part := path[start:i]
		if part == "" || part == "." || part == ".." {return false}
		start = i + 1
	}
	return true
}

target_status :: proc(target: Target, image_limit: int) -> Status {
	if target.cgroup != .Absent && target.runtime != .Podman {return .Invalid_Cgroup}
	if !valid_image(target.image, image_limit) {return .Invalid_Image}
	if target.runner_path != "" && !valid_path(target.runner_path) {return .Invalid_Path}
	return .Ok
}

// The removal comparison that the Lean theorem states. A selected profile may
// leave only when forced.
removal_allowed :: proc(member, selected, force: bool) -> bool {
	return member && (!selected || force)
}

// Registration may insert below capacity, or replace an existing name at any
// size when asked to.
register_decision :: proc(member, replace: bool, count: int) -> Status {
	if member {
		return .Ok if replace else .Exists
	}
	return .Ok if count < MAX_PROFILES else .Capacity
}

snapshot_init :: proc(snapshot: ^Snapshot, allocator := context.allocator) {
	snapshot^ = {}
	snapshot.allocator = allocator
	snapshot.profiles.allocator = allocator
}

@(private)
target_destroy :: proc(target: ^Target, allocator: mem.Allocator) {
	delete(target.image, allocator)
	delete(target.runner_path, allocator)
	target^ = {}
}

@(private)
default_destroy :: proc(selected: ^Default, allocator: mem.Allocator) {
	delete(selected.name, allocator)
	target_destroy(&selected.target, allocator)
	selected^ = {}
}

snapshot_destroy :: proc(snapshot: ^Snapshot) {
	for &profile in snapshot.profiles {
		delete(profile.name, snapshot.allocator)
		target_destroy(&profile.target, snapshot.allocator)
	}
	delete(snapshot.profiles)
	default_destroy(&snapshot.selected, snapshot.allocator)
	snapshot^ = {}
}

@(private)
copy_target :: proc(target: Target, allocator: mem.Allocator) -> (out: Target, ok: bool) {
	out = {runtime = target.runtime, cgroup = target.cgroup}
	err: mem.Allocator_Error
	out.image, err = strings.clone(target.image, allocator)
	if err != nil {return {}, false}
	if target.runner_path != "" {
		out.runner_path, err = strings.clone(target.runner_path, allocator)
		if err != nil {
			delete(out.image, allocator)
			return {}, false
		}
	}
	return out, true
}

// Binary search. index is the insert position when the name is absent.
find :: proc(snapshot: ^Snapshot, name: string) -> (index: int, found: bool) {
	low, high := 0, len(snapshot.profiles)
	for low < high {
		middle := (low + high) / 2
		other := snapshot.profiles[middle].name
		if other == name {return middle, true}
		if other < name {low = middle + 1} else {high = middle}
	}
	return low, false
}

is_selected :: proc(snapshot: ^Snapshot, name: string) -> bool {
	return snapshot.selected.kind == .Named && snapshot.selected.name == name
}

// Store a copy of a validated entry at its sorted position. On failure the
// snapshot is unchanged.
@(private)
put :: proc(snapshot: ^Snapshot, name: string, target: Target) -> Status {
	index, found := find(snapshot, name)
	copied, ok := copy_target(target, snapshot.allocator)
	if !ok {return .Out_Of_Memory}
	if found {
		target_destroy(&snapshot.profiles[index].target, snapshot.allocator)
		snapshot.profiles[index].target = copied
		return .Ok
	}
	key, err := strings.clone(name, snapshot.allocator)
	if err != nil {
		target_destroy(&copied, snapshot.allocator)
		return .Out_Of_Memory
	}
	if _, append_err := inject_at(&snapshot.profiles, index, Profile{key, copied}); append_err != nil {
		delete(key, snapshot.allocator)
		target_destroy(&copied, snapshot.allocator)
		return .Out_Of_Memory
	}
	return .Ok
}

// Admit one profile read from a document. Duplicate names are refused.
load_profile :: proc(snapshot: ^Snapshot, name: string, target: Target) -> Status {
	if !valid_stored_name(name) {return .Invalid_Name}
	if status := target_status(target, MAX_STORED_IMAGE_BYTES); status != .Ok {return status}
	_, found := find(snapshot, name)
	if found {return .Exists}
	if len(snapshot.profiles) >= MAX_PROFILES {return .Capacity}
	return put(snapshot, name, target)
}

register :: proc(snapshot: ^Snapshot, name: string, target: Target, replace: bool) -> Status {
	if !valid_new_name(name) {return .Invalid_Name}
	if status := target_status(target, MAX_NEW_IMAGE_BYTES); status != .Ok {return status}
	_, found := find(snapshot, name)
	if status := register_decision(found, replace, len(snapshot.profiles)); status != .Ok {return status}
	return put(snapshot, name, target)
}

remove :: proc(snapshot: ^Snapshot, name: string, force: bool) -> Status {
	index, found := find(snapshot, name)
	selected := is_selected(snapshot, name)
	if !removal_allowed(found, selected, force) {
		return .Unavailable if !found else .Selected
	}
	// Clear the reference first because name may alias the removed profile.
	if selected {default_destroy(&snapshot.selected, snapshot.allocator)}
	delete(snapshot.profiles[index].name, snapshot.allocator)
	target_destroy(&snapshot.profiles[index].target, snapshot.allocator)
	ordered_remove(&snapshot.profiles, index)
	return .Ok
}

// Select an existing profile by name.
select_profile :: proc(snapshot: ^Snapshot, name: string) -> Status {
	if _, found := find(snapshot, name); !found {return .Unavailable}
	key, err := strings.clone(name, snapshot.allocator)
	if err != nil {return .Out_Of_Memory}
	default_destroy(&snapshot.selected, snapshot.allocator)
	snapshot.selected = {kind = .Named, name = key}
	return .Ok
}

// Copy a concrete target into the default. image_limit separates documents from
// new CLI input.
select_target :: proc(snapshot: ^Snapshot, target: Target, image_limit := MAX_NEW_IMAGE_BYTES) -> Status {
	if status := target_status(target, image_limit); status != .Ok {return status}
	copied, ok := copy_target(target, snapshot.allocator)
	if !ok {return .Out_Of_Memory}
	default_destroy(&snapshot.selected, snapshot.allocator)
	snapshot.selected = {kind = .Concrete, target = copied}
	return .Ok
}

clear_default :: proc(snapshot: ^Snapshot) {
	default_destroy(&snapshot.selected, snapshot.allocator)
}

Register :: struct {
	name:    string,
	target:  Target,
	replace: bool,
}
Remove :: struct {
	name:  string,
	force: bool,
}
Select_Profile :: struct {
	name: string,
}
Select_Target :: struct {
	target: Target,
}
Clear_Default :: struct {}

Change :: union {
	Register,
	Remove,
	Select_Profile,
	Select_Target,
	Clear_Default,
}

// Every refusal leaves the snapshot unchanged.
apply :: proc(snapshot: ^Snapshot, change: Change) -> Status {
	switch c in change {
	case Register: return register(snapshot, c.name, c.target, c.replace)
	case Remove: return remove(snapshot, c.name, c.force)
	case Select_Profile: return select_profile(snapshot, c.name)
	case Select_Target: return select_target(snapshot, c.target)
	case Clear_Default:
		clear_default(snapshot)
		return .Ok
	}
	return .Unavailable
}
