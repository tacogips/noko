// The executable plugin manifest (noko-plugin.toml). Unknown keys refuse.
package pluginexec

import "base:runtime"
import "core:mem/virtual"
import "core:strings"
import reg "../pluginregistry"

Flag :: struct {
	name:        string,
	takes_value: bool,
	repeatable:  bool,
}

Stdin :: enum u8 {
	Buffered,
	Stream,
	Tty,
}

Command :: struct {
	name:        string,
	executable:  string,
	args:        []string,
	host_scopes: []string,
	stdin:       Stdin,
	cwd_write:   bool,
	has_flags:   bool,
	flags:       []Flag,
}

Action :: struct {
	name:         string,
	executable:   string,
	args:         []string,
	workflow_ids: []string,
	host_scopes:  []string,
	confine:      Confine, // read by plugin steps only
}

// Strings and slices are owned by arena. Release with destroy_manifest.
Manifest :: struct {
	id:           string,
	version:      string,
	builds:       int,
	events:       int,
	startup:      int,
	actions:      []Action,
	commands:     []Command,
	// Distinct executables named by any entry point, sorted.
	executables:  []string,
	arena:        ^virtual.Arena,
}

destroy_manifest :: proc(m: ^Manifest) {
	if m.arena != nil {
		virtual.arena_destroy(m.arena)
		free(m.arena)
	}
	m^ = {}
}

@(private)
only_keys :: proc(t: ^Table, allowed: []string) -> bool {
	for key in t.keys {
		known := false
		for name in allowed {
			if name == key {known = true}
		}
		if !known {return false}
	}
	return true
}

// A plugin relative path with no empty, dot or parent segment.
valid_relative_path :: proc(p: string) -> bool {
	if len(p) == 0 || len(p) > 255 || p[0] == '/' {return false}
	start := 0
	for i in 0 ..= len(p) {
		if i < len(p) && p[i] != '/' {
			if p[i] < 0x20 || p[i] == 0x7f || p[i] == '\\' {return false}
			continue
		}
		part := p[start:i]
		if part == "" || part == "." || part == ".." {return false}
		start = i + 1
	}
	return true
}

@(private)
strings_of :: proc(t: ^Table, key: string) -> (out: []string, ok: bool) {
	v, found := lookup(t, key)
	if !found {return nil, true}
	list := v.(^List) or_return
	error: runtime.Allocator_Error
	out, error = make([]string, len(list.items), list.items.allocator)
	if error != nil {return nil, false}
	for item, i in list.items {out[i] = item.(string) or_return}
	return out, true
}

@(private)
bool_of :: proc(t: ^Table, key: string) -> (out: bool, ok: bool) {
	v, found := lookup(t, key)
	if !found {return false, true}
	return v.(bool)
}

@(private)
tables_of :: proc(t: ^Table, key: string) -> (out: []Value, ok: bool) {
	v, found := lookup(t, key)
	if !found {return nil, true}
	list := v.(^List) or_return
	for item in list.items {
		_ = item.(^Table) or_return
	}
	return list.items[:], true
}

// "sandbox" and "timeout_seconds". A wrong value does not fail the manifest.
@(private)
read_confine :: proc(t: ^Table) -> (c: Confine) {
	if value, found := lookup(t, "sandbox"); found {
		word, is_text := value.(string)
		if !is_text {return {}}
		switch word {
		case "auto": c.backend = .Auto
		case "seatbelt": c.backend = .Seatbelt
		case "bubblewrap": c.backend = .Bubblewrap
		case "container": c.backend = .Container
		case: return {}
		}
	}
	if value, found := lookup(t, "timeout_seconds"); found {
		seconds, is_number := value.(i64)
		if !is_number || seconds < 1 || seconds > MAX_STEP_SECONDS {return {}}
		c.timeout_seconds = int(seconds)
	}
	c.valid = true
	return c
}

// name, executable, args and host_scopes shared by every entry point.
@(private)
entry :: proc(t: ^Table) -> (name, executable: string, args, scopes: []string, ok: bool) {
	name = lookup_string(t, "name") or_return
	if !slug(name) {return}
	executable = lookup_string(t, "executable") or_return
	if !valid_relative_path(executable) {return}
	args = strings_of(t, "args") or_return
	scopes = strings_of(t, "host_scopes") or_return
	_ = required_tier(scopes, false) or_return
	return name, executable, args, scopes, true
}

@(private)
read_flags :: proc(t: ^Table, c: ^Command) -> bool {
	v, found := lookup(t, "flags")
	if !found {return true}
	items := tables_of(t, "flags") or_return
	c.has_flags = true
	// A single empty table declares an empty grammar.
	if len(items) == 1 && len(items[0].(^Table).keys) == 0 {return true}
	list := v.(^List) or_return
	flags, error := make([]Flag, len(items), list.items.allocator)
	if error != nil {return false}
	c.flags = flags
	for item, i in items {
		f := item.(^Table)
		only_keys(f, {"name", "takes_value", "repeatable"}) or_return
		name := lookup_string(f, "name") or_return
		if !slug(name) {return false}
		takes, has_takes := lookup(f, "takes_value")
		if !has_takes {return false}
		c.flags[i] = {name, takes.(bool) or_return, bool_of(f, "repeatable") or_return}
		for other in c.flags[:i] {
			if other.name == name {return false}
		}
	}
	return true
}

@(private)
decode_manifest :: proc(root: ^Table, m: ^Manifest, allocator: runtime.Allocator) -> bool {
	only_keys(root, {"id", "name", "version", "min_noko_version", "description", "platforms", "build", "actions", "commands", "events", "startup"}) or_return
	m.id = lookup_string(root, "id") or_return
	name := lookup_string(root, "name") or_return
	m.version = lookup_string(root, "version") or_return
	if !reg.valid_id(m.id) || name == "" || !reg.valid_semver(m.version) {return false}
	platforms := strings_of(root, "platforms") or_return
	if _, declared := lookup(root, "platforms"); declared {
		supported := false
		for p in platforms {
			when ODIN_ARCH == .arm64 {
				if p == "darwin-arm64" || p == "macos-arm64" {supported = true}
			} else {
				if p == "darwin-x64" || p == "macos-x64" {supported = true}
			}
		}
		if !supported {return false}
	}
	builds := tables_of(root, "build") or_return
	events := tables_of(root, "events") or_return
	startup := tables_of(root, "startup") or_return
	m.builds, m.events, m.startup = len(builds), len(events), len(startup)

	paths := make([dynamic]string, allocator)
	actions := tables_of(root, "actions") or_return
	listed, listing := make([]Action, len(actions), allocator)
	if listing != nil {return false}
	m.actions = listed
	for item, i in actions {
		t := item.(^Table)
		only_keys(t, {"name", "executable", "args", "workflow_ids", "host_scopes", "description", "sandbox", "timeout_seconds"}) or_return
		a := &m.actions[i]
		a.name, a.executable, a.args, a.host_scopes = entry(t) or_return
		a.workflow_ids = strings_of(t, "workflow_ids") or_return
		a.confine = read_confine(t)
		for other in m.actions[:i] {
			if other.name == a.name {return false}
		}
		append(&paths, a.executable)
	}
	commands := tables_of(root, "commands") or_return
	declared, declaring := make([]Command, len(commands), allocator)
	if declaring != nil {return false}
	m.commands = declared
	for item, i in commands {
		t := item.(^Table)
		only_keys(t, {"name", "executable", "args", "description", "host_scopes", "timeout_seconds", "stdin", "cwd_access", "flags"}) or_return
		c := &m.commands[i]
		c.name, c.executable, c.args, c.host_scopes = entry(t) or_return
		if _, found := lookup(t, "stdin"); found {
			mode := lookup_string(t, "stdin") or_return
			switch mode {
			case "buffered":
				c.stdin = .Buffered
			case "stream":
				c.stdin = .Stream
			case "tty":
				c.stdin = .Tty
			case:
				return false
			}
		}
		if _, found := lookup(t, "cwd_access"); found {
			access := lookup_string(t, "cwd_access") or_return
			if access != "read" && access != "write" {return false}
			c.cwd_write = access == "write"
		}
		read_flags(t, c) or_return
		for other in m.commands[:i] {
			if other.name == c.name {return false}
		}
		append(&paths, c.executable)
	}
	// Sorted unique executable paths.
	for i in 1 ..< len(paths) {
		for j := i; j > 0 && strings.compare(paths[j], paths[j - 1]) < 0; j -= 1 {
			paths[j], paths[j - 1] = paths[j - 1], paths[j]
		}
	}
	kept := 0
	for p in paths {
		if kept > 0 && paths[kept - 1] == p {continue}
		paths[kept] = p
		kept += 1
	}
	m.executables = paths[:kept]
	return true
}

// memory.lost tells a text that was not judged from one that was refused.
parse_manifest :: proc(text: string, memory: ^Reader_Memory = nil) -> (m: Manifest, ok: bool) {
	own: Reader_Memory
	lent := memory != nil ? memory : &own
	arena := reader_arena(lent)
	if arena == nil {return {}, false}
	m.arena = arena
	allocator := watched(lent, virtual.arena_allocator(arena))
	root, parsed := parse_toml(text, allocator)
	// A lost append leaves a shorter manifest that still decodes.
	if !parsed || !decode_manifest(root, &m, allocator) || lent.lost {
		destroy_manifest(&m)
		return {}, false
	}
	return m, true
}

find_action :: proc(m: ^Manifest, name: string) -> (^Action, bool) {
	for &a in m.actions {
		if a.name == name {return &a, true}
	}
	return nil, false
}

find_command :: proc(m: ^Manifest, name: string) -> (^Command, bool) {
	for &c in m.commands {
		if c.name == name {return &c, true}
	}
	return nil, false
}

@(private)
same_strings :: proc(a, b: []string) -> bool {
	if len(a) != len(b) {return false}
	for v, i in a {
		if b[i] != v {return false}
	}
	return true
}

// An auto-installed command must be the one the publisher signed.
same_command :: proc(a, b: Command) -> bool {
	if a.name != b.name || a.executable != b.executable || a.stdin != b.stdin {return false}
	if a.cwd_write != b.cwd_write || a.has_flags != b.has_flags || len(a.flags) != len(b.flags) {return false}
	for f, i in a.flags {
		if b.flags[i] != f {return false}
	}
	return same_strings(a.args, b.args) && same_strings(a.host_scopes, b.host_scopes)
}

// An auto-installed action must be the one the publisher signed.
same_action :: proc(a, b: Action) -> bool {
	if a.name != b.name || a.executable != b.executable || a.confine != b.confine {return false}
	return same_strings(a.args, b.args) && same_strings(a.workflow_ids, b.workflow_ids) && same_strings(a.host_scopes, b.host_scopes)
}

// Hooks that only an explicit download may bring in.
has_hooks :: proc(m: ^Manifest) -> bool {
	return m.builds > 0 || m.events > 0 || m.startup > 0
}
