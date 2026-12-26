// Pure schema validation, the default template and allowlisted edits.
package configtoml

import "core:mem"
import "core:strings"

@(private)
OUT_OF_MEMORY :: "out of memory while reading the configuration"

@(private)
invalid :: proc(kind: Admission_Kind, message: string) -> Admission_Error {
	return {kind, message}
}

// A managed section: nil when absent, an error when present and not a table.
@(private)
section :: proc(t: ^Table, name: string) -> (out: ^Table, ok: bool) {
	v, found := table_get(t, name)
	if !found {return nil, true}
	out, ok = v.(^Table)
	return
}

// Super tables such as [plugin] are unmanaged, so another type is ignored.
@(private)
nested_parent :: proc(root: ^Table, name: string) -> ^Table {
	v, _ := table_get(root, name)
	t, _ := v.(^Table)
	return t
}

@(private)
known_keys :: proc(t: ^Table, allowed: []string) -> bool {
	for e in t.entries {
		if e.removed {continue}
		found := false
		for name in allowed {
			if e.key == name {found = true}
		}
		if !found {return false}
	}
	return true
}

@(private)
optional_string :: proc(t: ^Table, name: string) -> (out: Maybe(string), ok: bool) {
	if t == nil {return nil, true}
	v, found := table_get(t, name)
	if !found {return nil, true}
	s := v.(string) or_return
	return s, true
}

@(private)
override_path :: proc(value: Maybe(string), fallback: string) -> (string, bool) {
	s, ok := value.?
	if !ok {return fallback, true}
	return s, is_valid_abs_path(s)
}

// Validate the four managed sections of a parsed document and resolve them
// against home. Unmanaged content is never inspected.
validate_document :: proc(root: ^Table, home: string, allocator: mem.Allocator) -> (config: Runtime_Config, error: Admission_Error) {
	if !is_valid_abs_path(home) {return config, invalid(.Invalid_Path, "missing or invalid home directory")}
	paths, paths_ok := section(root, "paths")
	tools, tools_ok := section(root, "tools")
	catalog: ^Table
	catalog_ok := true
	if plugin := nested_parent(root, "plugin"); plugin != nil {catalog, catalog_ok = section(plugin, "catalog")}
	container: ^Table
	container_ok := true
	if sandbox := nested_parent(root, "sandbox"); sandbox != nil {container, container_ok = section(sandbox, "default_container")}
	if !paths_ok || !tools_ok || !catalog_ok || !container_ok {
		return config, invalid(.Toml_Syntax, "a managed section must be a TOML table")
	}
	if paths != nil && !known_keys(paths, {"database", "artifact_root", "event_root", "web_auth_root"}) {
		return config, invalid(.Unknown_Field, "unknown field in [paths]")
	}
	if tools != nil && !known_keys(tools, {"git_executable", "voice_helper_path"}) {
		return config, invalid(.Unknown_Field, "unknown field in [tools]")
	}
	if catalog != nil && !known_keys(catalog, {"url", "registry_id", "keys"}) {
		return config, invalid(.Unknown_Field, "unknown field in [plugin.catalog]")
	}
	if container != nil && !known_keys(container, {"profile", "runtime", "image"}) {
		return config, invalid(.Unknown_Field, "unknown field in [sandbox.default_container]")
	}

	database, ok1 := optional_string(paths, "database")
	artifact_root, ok2 := optional_string(paths, "artifact_root")
	event_root, ok3 := optional_string(paths, "event_root")
	web_auth_root, ok4 := optional_string(paths, "web_auth_root")
	git, ok5 := optional_string(tools, "git_executable")
	voice, ok6 := optional_string(tools, "voice_helper_path")
	url, ok7 := optional_string(catalog, "url")
	registry, ok8 := optional_string(catalog, "registry_id")
	profile, ok9 := optional_string(container, "profile")
	runtime, ok10 := optional_string(container, "runtime")
	image, ok11 := optional_string(container, "image")
	if !(ok1 && ok2 && ok3 && ok4 && ok5 && ok6 && ok7 && ok8 && ok9 && ok10 && ok11) {
		return config, invalid(.Toml_Syntax, "a managed value must be a string")
	}
	keys: []string
	if catalog != nil {
		if v, found := table_get(catalog, "keys"); found {
			list, is_array := v.(^Array)
			if !is_array {return config, invalid(.Toml_Syntax, "plugin.catalog.keys must be a string array")}
			exact, err := make([]string, len(list.items), allocator)
			if err != nil || len(exact) != len(list.items) {return config, invalid(.Unreadable, OUT_OF_MEMORY)}
			for item, i in list.items {
				s, is_string := item.(string)
				if !is_string {return config, invalid(.Toml_Syntax, "plugin.catalog.keys must be a string array")}
				exact[i] = s
			}
			keys = exact
		}
	}

	if s, set := profile.?; set && (s == "" || has_space(s)) {
		return config, invalid(.Invalid_Default_Container, "sandbox.default_container.profile must be a non-empty name without whitespace")
	}
	if s, set := image.?; set && (s == "" || has_space(s)) {
		return config, invalid(.Invalid_Default_Container, "sandbox.default_container.image must be a non-empty image reference without whitespace")
	}
	if s, set := runtime.?; set && !valid_container_runtime(s) {
		return config, invalid(.Invalid_Default_Container, "sandbox.default_container.runtime must be one of apple-container, docker, podman")
	}
	if s, set := url.?; set && !valid_catalog_url(s) {
		return config, invalid(.Invalid_Url, "invalid URL for plugin.catalog.url")
	}

	defaults, joined := default_runtime_paths(home, allocator)
	if !joined {return config, invalid(.Unreadable, OUT_OF_MEMORY)}
	config.paths = defaults
	p := &config.paths
	good: [6]bool
	p.database, good[0] = override_path(database, p.database)
	p.artifact_root, good[1] = override_path(artifact_root, p.artifact_root)
	p.event_root, good[2] = override_path(event_root, p.event_root)
	p.web_auth_root, good[3] = override_path(web_auth_root, p.web_auth_root)
	p.git_executable, good[4] = git, git == nil || is_valid_abs_path(git.?)
	p.voice_helper_path, good[5] = voice, voice == nil || is_valid_abs_path(voice.?)
	for g in good {
		if !g {return config, invalid(.Invalid_Path, "paths and tools values must be valid absolute paths")}
	}
	p.plugin_catalog_url = url
	p.default_container = {profile, runtime, image}
	config.plugin_catalog = {url, registry, keys}
	return config, {}
}

// Number of named components, ignoring "." and repeated separators.
path_depth :: proc(p: string) -> int {
	n, start := 0, 0
	for i in 0 ..= len(p) {
		if i == len(p) || p[i] == '/' {
			part := p[start:i]
			if part != "" && part != "." {n += 1}
			start = i + 1
		}
	}
	return n
}

// The first configuration file. False, with no text, when any path or part
// could not be allocated.
default_template :: proc(home: string, allocator: mem.Allocator) -> (string, bool) {
	latch := Alloc_Latch{backing = allocator}
	a := latch_allocator(&latch)
	d, joined := default_runtime_paths(home, a)
	if !joined {return "", false}
	b := strings.builder_make(a)
	strings.write_string(&b, "# Noko configuration (mode 0600)\n\n[paths]\n")
	for field in ([][2]string{{"database", d.database}, {"artifact_root", d.artifact_root}, {"event_root", d.event_root}, {"web_auth_root", d.web_auth_root}}) {
		strings.write_string(&b, field[0])
		strings.write_string(&b, " = ")
		write_quoted(&b, field[1])
		strings.write_byte(&b, '\n')
	}
	if latch.failed {return "", false}
	return strings.to_string(b), true
}

Apply_Outcome :: enum u8 {
	Out_Of_Memory, // the zero value: the tree may hold part of the edit
	Applied,
	Not_A_Table,
}

// Set or, when value is absent, remove one dotted key. Unrelated content stays.
apply_dotted_key :: proc(root: ^Table, key: string, value: Maybe(string), allocator: mem.Allocator) -> Apply_Outcome {
	target := root
	rest := key
	for {
		dot := strings.index_byte(rest, '.')
		if dot < 0 {break}
		part := rest[:dot]
		rest = rest[dot + 1:]
		existing, found := table_get(target, part)
		if !found {
			if value == nil {return .Applied}
			target = child_table(target, part, .Header, allocator)
			if target == nil {return .Out_Of_Memory}
			continue
		}
		child, is_table := existing.(^Table)
		if !is_table {return value == nil ? .Applied : .Not_A_Table}
		target = child
	}
	if s, set := value.?; set {
		if !table_put(target, rest, s) {return .Out_Of_Memory}
	} else {
		table_remove(target, rest)
	}
	return .Applied
}

allowed_keys_message :: proc(allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "unknown configuration key; allowed keys: ")
	for k, i in SET_KEYS {
		if i > 0 {strings.write_string(&b, ", ")}
		strings.write_string(&b, k.name)
	}
	return strings.to_string(b)
}
