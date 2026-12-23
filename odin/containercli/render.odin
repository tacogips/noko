package containercli

// Compact JSON and `key: value` text. Object keys are written in lexical order
// in both forms.

import "core:strings"
import reg "../containerregistry"

@(private)
json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"' || c == '\\':
			strings.write_byte(b, '\\')
			strings.write_byte(b, c)
		case c < 0x20:
			hex := "0123456789abcdef"
			strings.write_string(b, "\\u00")
			strings.write_byte(b, hex[c >> 4])
			strings.write_byte(b, hex[c & 15])
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private)
target_fields :: proc(b: ^strings.Builder, target: reg.Target, name: string, named: bool, is_default: bool, json: bool) {
	if json {
		strings.write_byte(b, '{')
		if named {
			strings.write_string(b, "\"default\":")
			strings.write_string(b, "true," if is_default else "false,")
		}
		strings.write_string(b, "\"image\":")
		json_string(b, target.image)
		if named {
			strings.write_string(b, ",\"name\":")
			json_string(b, name)
		}
		strings.write_string(b, ",\"runner_path\":")
		if target.runner_path == "" {
			strings.write_string(b, "null")
		} else {
			json_string(b, target.runner_path)
		}
		strings.write_string(b, ",\"runtime\":")
		json_string(b, reg.runtime_name(target.runtime))
		strings.write_byte(b, '}')
		return
	}
	if named {
		strings.write_string(b, "default: ")
		strings.write_string(b, "true\n" if is_default else "false\n")
	}
	strings.write_string(b, "image: ")
	strings.write_string(b, target.image)
	if named {
		strings.write_string(b, "\nname: ")
		strings.write_string(b, name)
	}
	strings.write_string(b, "\nrunner path: ")
	strings.write_string(b, "null" if target.runner_path == "" else target.runner_path)
	strings.write_string(b, "\nruntime: ")
	strings.write_string(b, reg.runtime_name(target.runtime))
	strings.write_byte(b, '\n')
}

render_list :: proc(b: ^strings.Builder, snapshot: ^reg.Snapshot, json: bool) {
	if json {
		strings.write_string(b, "{\"containers\":[")
		for profile, i in snapshot.profiles {
			if i > 0 {strings.write_byte(b, ',')}
			target_fields(b, profile.target, profile.name, true, reg.is_selected(snapshot, profile.name), true)
		}
		strings.write_string(b, "]}\n")
		return
	}
	if len(snapshot.profiles) == 0 {
		strings.write_string(b, "No container profiles configured.\n")
	}
	for profile in snapshot.profiles {
		target_fields(b, profile.target, profile.name, true, reg.is_selected(snapshot, profile.name), false)
	}
}

render_profile :: proc(b: ^strings.Builder, snapshot: ^reg.Snapshot, index: int, json: bool) {
	profile := snapshot.profiles[index]
	target_fields(b, profile.target, profile.name, true, reg.is_selected(snapshot, profile.name), json)
	if json {strings.write_byte(b, '\n')}
}

// The concrete triple of a default or a resolved selection.
render_target :: proc(b: ^strings.Builder, target: reg.Target, json: bool) {
	target_fields(b, target, "", false, false, json)
	if json {strings.write_byte(b, '\n')}
}

// ok is false when no default is configured.
render_default :: proc(b: ^strings.Builder, snapshot: ^reg.Snapshot, json: bool) -> (ok: bool) {
	switch snapshot.selected.kind {
	case .None:
		return false
	case .Concrete:
		render_target(b, snapshot.selected.target, json)
	case .Named:
		if json {
			strings.write_string(b, "{\"profile\":")
			json_string(b, snapshot.selected.name)
			strings.write_string(b, "}\n")
		} else {
			strings.write_string(b, "profile: ")
			strings.write_string(b, snapshot.selected.name)
			strings.write_byte(b, '\n')
		}
	}
	return true
}
