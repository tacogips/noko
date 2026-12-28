package workflowdescription

import "core:mem"
import "core:strings"
import "core:unicode"

// Omitted and explicit default are different declarations. Trusted support
// matches the entire selection, including image, runner and ephemeral HOME.
Sandbox_Backend :: enum u8 {Auto, Seatbelt, Bubblewrap, Container}
Container_Selector :: enum u8 {Omitted, Default, Profile, Auto, Docker, Podman, Apple_Container}
Sandbox_Selection :: struct {
	backend: Sandbox_Backend,
	selector: Container_Selector,
	profile, image, runner: string,
	ephemeral_home: bool,
}

@(private)
ascii_alnum :: proc(c: u8) -> bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
}

@(private)
valid_profile :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 64 || !ascii_alnum(name[0]) {return false}
	switch name {
	case "default", "auto", "docker", "podman", "apple-container": return false
	}
	for i in 0 ..< len(name) {
		c := name[i]
		if !ascii_alnum(c) && c != '-' && c != '_' {return false}
	}
	return true
}

@(private)
valid_image :: proc(name: string) -> bool {
	if len(name) == 0 || name[0] == '-' {return false}
	for c in name {
		if unicode.is_space(c) || c < 32 || c >= 127 && c <= 159 {return false}
	}
	return true
}

@(private)
valid_runner :: proc(path: string) -> bool {
	if !strings.has_prefix(path, "/") {return false}
	for i in 0 ..< len(path) {
		if path[i] < 32 || path[i] == 127 {return false}
	}
	rest := path
	has_component := false
	for len(rest) > 0 {
		end := strings.index_byte(rest, '/')
		part := rest if end < 0 else rest[:end]
		if part == "." || part == ".." {return false}
		has_component = has_component || len(part) != 0
		if end < 0 {break}
		rest = rest[end+1:]
	}
	return has_component
}

@(private)
sandbox_selection :: proc(value: Value) -> (s: Sandbox_Selection, ok: bool) {
	if value.kind != .Object {return {}, false}
	container: Value
	stated := false
	for key, i in value.keys {
		v := value.items[i]
		switch key {
		case "backend":
			if v.kind != .String {return {}, false}
			switch v.text {
			case "auto": s.backend = .Auto
			case "seatbelt": s.backend = .Seatbelt
			case "bubblewrap": s.backend = .Bubblewrap
			case "container": s.backend = .Container
			case: return {}, false
			}
		case "container": container, stated = v, true
		case "ephemeralHome":
			if v.kind != .True && v.kind != .False {return {}, false}
			s.ephemeral_home = v.kind == .True
		case: return {}, false
		}
	}
	if s.backend != .Container {return s, !stated && !s.ephemeral_home}
	if !stated {return s, true}
	if container.kind == .String && container.text == "default" {
		s.selector = .Default
		return s, true
	}
	if container.kind != .Object {return {}, false}
	runtime := ""
	for key, i in container.keys {
		v := container.items[i]
		if v.kind != .String || v.text == "" {return {}, false}
		switch key {
		case "profile":
			if !valid_profile(v.text) {return {}, false}
			s.profile = v.text
		case "image":
			if !valid_image(v.text) {return {}, false}
			s.image = v.text
		case "runnerPath":
			if !valid_runner(v.text) {return {}, false}
			s.runner = v.text
		case "runtime": runtime = v.text
		case: return {}, false
		}
	}
	if s.profile != "" {
		s.selector = .Profile
		return s, runtime == ""
	}
	if len(container.items) == 0 || runtime == "default" {
		s.selector = .Default
		return s, s.image == "" && s.runner == ""
	}
	switch runtime {
	case "", "auto": s.selector = .Auto
	case "docker": s.selector = .Docker
	case "podman": s.selector = .Podman
	case "apple-container": s.selector = .Apple_Container
	case: return {}, false
	}
	return s, true
}

// The patch document owns the replacement arrays; the projected payload
// borrows them through rendering.
@(private)
canonical_sandbox :: proc(value: ^Value, a: mem.Allocator) -> Refusal {
	selection, valid := sandbox_selection(value^)
	if !valid {return .Unsupported_Sandbox}
	if selection.selector != .Default {return .None}
	i := member_index(value^, "container")
	container := &value.items[i]
	if container.kind == .Object && len(container.items) != 0 {return .None}
	canonical := new_value(.Object, a)
	if !set_member(&canonical, "runtime", {kind = .String, text = "default"}) {
		release_arrays(&canonical)
		return .Out_Of_Memory
	}
	destroy_value(container)
	container^ = canonical
	return .None
}
