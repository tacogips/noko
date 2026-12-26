package main

// `noko config` without profile flags: the default config.toml. This shim
// parses flags, reads HOME and XDG_CONFIG_HOME and prints the result of
// odin/configtoml. Rejected arguments are never echoed by usage errors.

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"
import ct "../../configtoml"

Config_Sub :: enum u8 {
	Path,
	Show,
	Init,
	Validate,
	Set,
}

CONFIG_SUB_NAMES := [Config_Sub]string{
	.Path = "path",
	.Show = "show",
	.Init = "init",
	.Validate = "validate",
	.Set = "set",
}

// Any of these, bare or attached with "=", keeps the profile grammar.
PROFILE_MODE_FLAGS := [3]string{"--profile-dir", "--profile", "--expected-revision"}

OUTPUT_FLAG :: "--output"

Config_Command :: struct {
	sub:              Config_Sub,
	alternate_output: bool, // json instead of text or toml
	have_output:      bool,
	effective, force: bool,
	key, value:       string,
	// Replaced only by a test; nil is configtoml.path_exists.
	probe:            proc(path: string, allocator: mem.Allocator) -> ct.Probe,
}

Config_Outcome :: struct {
	out, err: string,
	code:     int,
}

config_sub_of :: proc(name: string) -> (Config_Sub, bool) {
	for sub in Config_Sub {
		if CONFIG_SUB_NAMES[sub] == name {return sub, true}
	}
	return .Path, false
}

// True when local_main should hand the arguments to the config.toml commands.
config_file_selected :: proc(args: []string) -> bool {
	if len(args) == 0 {return false}
	if _, ok := config_sub_of(args[0]); !ok {return false}
	if len(args) == 2 && is_help_flag(args[1]) {return false}
	for arg in args[1:] {
		for flag in PROFILE_MODE_FLAGS {
			if arg == flag || (strings.has_prefix(arg, flag) && len(arg) > len(flag) && arg[len(flag)] == '=') {
				return false
			}
		}
	}
	return true
}

@(private = "file")
set_output :: proc(c: ^Config_Command, value: string) -> bool {
	if c.have_output {return false}
	c.have_output = true
	switch value {
	case "json": c.alternate_output = true
	case "text": return c.sub != .Show
	case "toml": return c.sub == .Show
	case: return false
	}
	return true
}

// args[0] is the subcommand.
parse_config_command :: proc(args: []string) -> (c: Config_Command, ok: bool) {
	if len(args) == 0 {return}
	c.sub = config_sub_of(args[0]) or_return
	positionals := 0
	for i := 1; i < len(args); i += 1 {
		t := args[i]
		switch {
		case t == OUTPUT_FLAG:
			if i + 1 >= len(args) {return}
			i += 1
			set_output(&c, args[i]) or_return
		case strings.has_prefix(t, OUTPUT_FLAG + "="):
			set_output(&c, t[len(OUTPUT_FLAG) + 1:]) or_return
		case t == "--effective" && c.sub == .Show:
			c.effective = true
		case t == "--force" && c.sub == .Init:
			c.force = true
		case c.sub == .Set:
			// A value may begin with "-" but a key may not.
			switch positionals {
			case 0:
				if strings.has_prefix(t, "-") {return}
				c.key = t
			case 1: c.value = t
			case: return
			}
			positionals += 1
		case:
			return
		}
	}
	if c.sub == .Set && positionals != 2 {return}
	return c, true
}

// Builds one JSON object from already encoded values.
@(private = "file")
json_object :: proc(fields: [][2]string) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '{')
	for f, i in fields {
		if i > 0 {strings.write_byte(&b, ',')}
		ct.write_quoted(&b, f[0])
		strings.write_byte(&b, ':')
		strings.write_string(&b, f[1])
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private = "file")
js :: proc(s: string) -> string {
	return ct.quoted(s, context.allocator)
}

@(private = "file")
jb :: proc(v: bool) -> string {
	return v ? "true" : "false"
}

@(private = "file")
line :: proc(parts: ..string) -> string {
	return strings.concatenate({strings.concatenate(parts), "\n"})
}

@(private = "file")
config_usage :: proc(message: string) -> Config_Outcome {
	return {err = line("noko: error: ", message), code = 2}
}

@(private = "file")
admission_text :: proc(path: string, e: ct.Admission_Error) -> string {
	return line("invalid configuration at ", path, ": ", e.message)
}

@(private = "file")
config_show :: proc(c: Config_Command, loc: ct.Location, a: ct.Admission) -> Config_Outcome {
	if a.state == .Invalid {return {err = admission_text(loc.path, a.error), code = 1}}
	if c.effective {
		text: string
		complete: bool
		if c.alternate_output {
			text, complete = ct.effective_json(a.config, true, context.allocator)
		} else {
			text, complete = ct.effective_toml(a.config, context.allocator)
		}
		if !complete {return out_of_memory(false)}
		return {out = line(text)}
	}
	if a.state == .Absent_Defaults {
		if c.alternate_output {
			return {out = line(json_object({{"path", js(loc.path)}, {"exists", jb(false)}, {"config", "{}"}}))}
		}
		return {out = line("# ", loc.path, " does not exist; using defaults")}
	}
	if c.alternate_output {
		text, complete := ct.render_json(a.root, true, context.allocator)
		if !complete {return out_of_memory(false)}
		return {out = line(text)}
	}
	return {out = a.text}
}

@(private = "file")
config_validate :: proc(c: Config_Command, loc: ct.Location, a: ct.Admission) -> Config_Outcome {
	valid := a.state != .Invalid
	if !c.alternate_output {
		if !valid {return {err = admission_text(loc.path, a.error), code = 1}}
		if a.present {return {out = line("valid: ", loc.path)}}
		return {out = line("valid (using defaults; ", loc.path, " does not exist)")}
	}
	errors := "[]"
	if !valid {
		errors = strings.concatenate({"[", json_object({{"kind", js(ct.kind_name(a.error.kind))}, {"path", js(loc.path)}, {"message", js(a.error.message)}}), "]"})
	}
	return {
		out = line(json_object({{"valid", jb(valid)}, {"path", js(loc.path)}, {"source", js(ct.source_name(loc.source))}, {"exists", jb(a.present)}, {"errors", errors}})),
		code = valid ? 0 : 1,
	}
}

@(private = "file")
config_init :: proc(c: Config_Command, loc: ct.Location, home: string) -> Config_Outcome {
	// An incomplete template reaches no directory.
	template, complete := ct.default_template(home, context.allocator)
	if !complete {return out_of_memory(false)}
	return config_init_reply(c, loc, ct.write_config_atomic(loc, template, c.force, context.allocator))
}

// A replaced but unconfirmed file is not "initialized", and its error names say
// that it was written.
config_init_reply :: proc(c: Config_Command, loc: ct.Location, e: ct.Write_Error) -> Config_Outcome {
	if e == .None {
		if c.alternate_output {
			return {out = line(json_object({{"initialized", jb(true)}, {"path", js(loc.path)}, {"source", js(ct.source_name(loc.source))}, {"forced", jb(c.force)}}))}
		}
		return {out = line("initialized ", loc.path)}
	}
	message := strings.concatenate({ct.write_error_message(e), " at ", loc.path})
	if c.alternate_output {
		return {out = line(json_object({{"initialized", jb(false)}, {"path", js(loc.path)}, {"error", js(ct.write_error_name(e))}, {"message", js(message)}})), code = 1}
	}
	return {err = line(message), code = 1}
}

@(private = "file")
config_set :: proc(c: Config_Command, loc: ct.Location, home: string) -> Config_Outcome {
	return config_set_reply(c, loc, ct.set_config_key(loc, home, c.key, c.value, context.allocator))
}

config_set_reply :: proc(c: Config_Command, loc: ct.Location, r: ct.Set_Result) -> Config_Outcome {
	if r.status == .Updated {
		if c.alternate_output {
			effective, complete := ct.effective_json(r.config, false, context.allocator)
			if !complete {return out_of_memory(true)}
			return {out = line(json_object({{"updated", jb(true)}, {"key", js(c.key)}, {"path", js(loc.path)}, {"effective", effective}}))}
		}
		return {out = line("updated ", c.key, " in ", loc.path)}
	}
	code := r.status == .Usage ? 2 : 1
	if c.alternate_output {
		kind := "config_error"
		#partial switch r.status {
		case .Usage: kind = "invalid_value"
		case .Write_Unconfirmed: kind = ct.write_error_name(.Unconfirmed)
		}
		return {out = line(json_object({{"updated", jb(false)}, {"key", js(c.key)}, {"error", js(kind)}, {"message", js(r.message)}})), code = code}
	}
	return {err = line(r.message), code = code}
}

// Static text: it is used when nothing more can be allocated. maybe_written says
// that the file may already have been replaced.
@(private = "file")
out_of_memory :: proc(maybe_written: bool) -> Config_Outcome {
	if maybe_written {
		return {err = "noko: error: out of memory; check the file with `noko config validate`\n", code = 1}
	}
	return {err = "noko: error: out of memory\n", code = 1}
}

// Run a parsed command against explicit environment values. Empty means unset.
// The outcome strings live in allocator. A refused allocation anywhere in the
// command gives no reply text at all, only the failure.
config_file_execute :: proc(c: Config_Command, xdg, home: string, allocator: mem.Allocator) -> Config_Outcome {
	latch := ct.Alloc_Latch{backing = allocator}
	outcome := config_file_run(c, xdg, home, ct.latch_allocator(&latch))
	if latch.failed {return out_of_memory(c.sub == .Init || c.sub == .Set)}
	return outcome
}

// Nothing that keeps allocator, such as a parsed table, outlives this call.
@(private = "file")
config_file_run :: proc(c: Config_Command, xdg, home: string, allocator: mem.Allocator) -> Config_Outcome {
	context.allocator = allocator
	if !utf8.valid_string(xdg) {return config_usage(ct.locate_message(.Invalid_Xdg_Config_Home))}
	if !utf8.valid_string(home) {return config_usage(ct.locate_message(.Missing_Or_Invalid_Home))}
	loc, le := ct.resolve_config_path(xdg, home, allocator)
	if le == .Out_Of_Memory {return out_of_memory(false)}
	if le != .None {return config_usage(ct.locate_message(le))}
	if c.sub == .Path {
		// The plain path makes no claim about the file, so it needs no look.
		if !c.alternate_output {return {out = line(loc.path)}}
		probe := c.probe if c.probe != nil else ct.path_exists
		found := probe(loc.path, allocator)
		switch found {
		case .Out_Of_Memory: return out_of_memory(false)
		case .Unreadable: return {err = "noko: error: the configuration path cannot be inspected\n", code = 1}
		case .Absent, .Present:
		}
		return {out = line(json_object({{"path", js(loc.path)}, {"source", js(ct.source_name(loc.source))}, {"exists", jb(found == .Present)}}))}
	}
	if !ct.is_valid_abs_path(home) {return config_usage(ct.locate_message(.Missing_Or_Invalid_Home))}
	switch c.sub {
	case .Path:
	case .Show: return config_show(c, loc, ct.admit_config(loc, home, allocator))
	case .Validate: return config_validate(c, loc, ct.admit_config(loc, home, allocator))
	case .Init: return config_init(c, loc, home)
	case .Set: return config_set(c, loc, home)
	}
	return {code = 2}
}

config_file_main :: proc(args: []string) -> int {
	c, ok := parse_config_command(args)
	if !ok {return fail_usage()}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		_ = write_stderr("noko: error: out of memory\n")
		return 1
	}
	defer virtual.arena_destroy(&arena)
	xdg := string(posix.getenv("XDG_CONFIG_HOME"))
	home := string(posix.getenv("HOME"))
	r := config_file_execute(c, xdg, home, virtual.arena_allocator(&arena))
	if (r.out != "" && !write_stdout(r.out)) || (r.err != "" && !write_stderr(r.err)) {
		_ = write_stderr("noko: error: writing the result failed\n")
		return 1
	}
	return r.code
}
