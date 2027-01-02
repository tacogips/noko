// `workflow manifest validate`: argv, source selection and the ordered
// decision. File access enters only through Workflow_Reader. Nothing is
// written, installed or executed.
package pkgcli

import "base:runtime"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:strings"
import view "../pkgview"

Workflow_Source :: enum u8 {
	Noko,
	Riela,
}

// The step that stopped the command. Done is the only success.
Workflow_Stage :: enum u8 {
	Parse,
	Read,
	Decode,
	Execution,
	Done,
}

// The streams are owned by the allocator given to the call.
Workflow_Result :: struct {
	streams: Outcome,
	stage:   Workflow_Stage,
	source:  Workflow_Source,
}

// read is called at most once. A nonempty failure is the whole diagnostic.
// The bytes must stay valid until the command returns.
Workflow_Reader :: struct {
	data: rawptr,
	read: proc(data: rawptr, path: string) -> (bytes: []u8, failure: string),
}

@(private)
NATIVE_REFUSAL :: "D20: legacy native-bundle execution is unsupported; migrate to noko-plugin.toml"

@(private)
LEGACY_MANIFEST :: "riela-package.json"

// Only the exact final component selects the legacy source. Trailing
// separators and "." components do not change the final component.
workflow_source :: proc(path: string) -> Workflow_Source {
	rest := path
	for {
		if strings.has_suffix(rest, "/") {
			rest = rest[:len(rest) - 1]
		} else if strings.has_suffix(rest, "/.") {
			rest = rest[:len(rest) - 2]
		} else {
			break
		}
	}
	slash := strings.last_index_byte(rest, '/')
	return .Riela if rest[slash + 1:] == LEGACY_MANIFEST else .Noko
}

// Native entries are never admitted by the current source. The legacy source
// admits them for inspection only.
workflow_execution_refused :: proc(native: bool, source: Workflow_Source, executable: bool) -> bool {
	return native && (source == .Noko || executable)
}

@(private)
Workflow_Args :: struct {
	path, dir:                             string,
	has_path, has_dir, executable, json: bool,
}

@(private)
parse_workflow_args :: proc(args: []string) -> (c: Workflow_Args, usage: string) {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if len(arg) < 2 || arg[0] != '-' {
			if c.has_path {return c, "invalid manifest arguments"}
			c.path, c.has_path = arg, true
			continue
		}
		// Short options, the terminator and attached values are not long flags.
		if arg[1] != '-' || len(arg) == 2 || strings.index_byte(arg, '=') >= 0 {
			return c, "invalid manifest arguments"
		}
		switch arg {
		case "--workflow-definition-dir", "--session-store", "--mutable", "--exclude-mutable":
			return c, fmt.aprintf(
				"%s has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands",
				arg,
			)
		case "--executable":
			c.executable = true
		case "--working-dir", "--output":
			if i + 1 >= len(args) {return c, fmt.aprintf("missing value for %s", arg)}
			value := args[i + 1]
			if len(value) >= 2 && value[0] == '-' {return c, fmt.aprintf("value for %s must not start with '-'", arg)}
			i += 1
			if arg == "--working-dir" {
				c.dir, c.has_dir = value, true
			} else {
				if value != "json" && value != "text" {return c, "invalid output format"}
				c.json = value == "json"
			}
		case:
			return c, fmt.aprintf("unsupported option %s", arg)
		}
	}
	if !c.has_path {return c, "missing manifest path"}
	return c, ""
}

// An absolute component replaces the base. Nothing is canonicalized.
@(private)
workflow_join :: proc(base, rel: string) -> string {
	if strings.has_prefix(rel, "/") {return rel}
	if strings.has_suffix(base, "/") {return strings.concatenate({base, rel})}
	return strings.concatenate({base, "/", rel})
}

// Quoting of an unknown key in the reference diagnostic.
@(private)
quoted_key :: proc(key: string) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '"')
	for r in key {
		switch r {
		case '"': strings.write_string(&b, `\"`)
		case '\\': strings.write_string(&b, `\\`)
		case '\n': strings.write_string(&b, `\n`)
		case '\r': strings.write_string(&b, `\r`)
		case '\t': strings.write_string(&b, `\t`)
		case 0: strings.write_string(&b, `\0`)
		case:
			if r < 0x20 || (r >= 0x7f && r <= 0x9f) {
				fmt.sbprintf(&b, "\\u{{%x}}", int(r))
			} else {
				strings.write_rune(&b, r)
			}
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

// The allowed keys of an object are the names and aliases of its schema.
@(private)
unknown_key :: proc(v: Value, path: string, fields: []Field) -> string {
	if v.kind != .Object {return ""}
	next_key: for k in v.keys {
		for f in fields {
			if k == f.name || (f.alias != "" && k == f.alias) {continue next_key}
		}
		return fmt.aprintf("unsupported key %s at %s", quoted_key(k), path)
	}
	return ""
}

@(private)
elements_of :: proc(v: Value, key: string) -> []Value {
	x, ok := get(v, key)
	return x.items if ok && x.kind == .Array else nil
}

@(private)
unknown_in_list :: proc(v: Value, key, parent: string, fields: []Field) -> string {
	for x, i in elements_of(v, key) {
		if e := unknown_key(x, fmt.aprintf("%s/%s/%d", parent, key, i), fields); e != "" {return e}
	}
	return ""
}

// First unknown key in the reference traversal order.
@(private)
unsupported_key :: proc(raw: Value) -> string {
	if e := unknown_key(raw, "/", MANIFEST_FIELDS); e != "" {return e}
	if x, ok := get(raw, "workflow"); ok {
		if e := unknown_key(x, "/workflow", WORKFLOW_FIELDS); e != "" {return e}
	}
	if e := unknown_in_list(raw, "workflows", "", WORKFLOW_FIELDS); e != "" {return e}
	for field in ([]string{"plugins", "addons"}) {
		for x, i in elements_of(raw, field) {
			path := fmt.aprintf("/%s/%d", field, i)
			if e := unknown_key(x, path, PLUGIN_FIELDS); e != "" {return e}
			if execution, ok := get(x, "execution"); ok {
				if e := unknown_key(execution, fmt.aprintf("%s/execution", path), EXECUTION_FIELDS); e != "" {return e}
			}
			if e := unknown_in_list(x, "capabilities", path, CAPABILITY_FIELDS); e != "" {return e}
		}
	}
	if e := unknown_in_list(raw, "skills", "", SKILL_FIELDS); e != "" {return e}
	for x, i in elements_of(raw, "dependencies") {
		path := fmt.aprintf("/dependencies/%d", i)
		if e := unknown_key(x, path, DEPENDENCY_FIELDS); e != "" {return e}
		for field in ([]string{"plugins", "addons"}) {
			for pin, j in elements_of(x, field) {
				at := fmt.aprintf("%s/%s/%d", path, field, j)
				if e := unknown_key(pin, at, PIN_FIELDS); e != "" {return e}
				grants, ok := get(pin, "capabilityGrant")
				if !ok || grants.kind != .Object {continue}
				for grant, k in grants.items {
					where_ := fmt.aprintf("%s/capabilityGrant/%s", at, grants.keys[k])
					if e := unknown_key(grant, where_, GRANT_FIELDS); e != "" {return e}
				}
			}
		}
	}
	if e := unknown_in_list(raw, "environmentVariables", "", ENVIRONMENT_FIELDS); e != "" {return e}
	if x, ok := get(raw, "loop"); ok {
		if e := unknown_key(x, "/loop", LOOP_FIELDS); e != "" {return e}
	}
	if x, ok := get(raw, "integrity"); ok {
		if e := unknown_key(x, "/integrity", INTEGRITY_FIELDS); e != "" {return e}
		if e := unknown_in_list(x, "signatures", "/integrity", SIGNATURE_FIELDS); e != "" {return e}
	}
	return ""
}

@(private)
is_null :: proc(v: Value, key: string) -> bool {
	x, ok := get(v, key)
	return ok && x.kind == .Null
}

// Workflow policy: a defaulted field that is not optional rejects null.
@(private)
null_default :: proc(raw: Value) -> bool {
	if integrity, ok := get(raw, "integrity"); ok {
		if is_null(integrity, "algorithm") || is_null(integrity, "digestAlgorithm") {return true}
		for x in elements_of(integrity, "signatures") {
			if is_null(x, "algorithm") {return true}
		}
	}
	for x in elements_of(raw, "environmentVariables") {
		if is_null(x, "required") || is_null(x, "secret") {return true}
	}
	return false
}

@(private)
out_of_range :: proc(v: Value, key: string) -> bool {
	x, ok := get(v, key)
	if !ok {return false}
	_, fits := parse_limit(x.s)
	return !fits
}

// Workflow policy: unsigned fields are checked for u64 overflow.
@(private)
integer_overflow :: proc(v: Value) -> bool {
	for plugin in elements_of(v, "plugins") {
		if execution, ok := get(plugin, "execution"); ok && out_of_range(execution, "abiVersion") {return true}
	}
	for dependency in elements_of(v, "dependencies") {
		for pin in elements_of(dependency, "plugins") {
			if out_of_range(pin, "abiVersion") {return true}
		}
	}
	loop, ok := get(v, "loop")
	return ok && out_of_range(loop, "minimumEvidenceSchemaVersion")
}

// Unicode White_Space only, so a version of spaces is blank.
@(private)
blank :: proc(s: string) -> bool {
	for r in s {
		switch r {
		case '\t' ..= '\r', ' ', 0x85, 0xa0, 0x1680, 0x2000 ..= 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000:
		case: return false
		}
	}
	return true
}

@(private)
hex_exact :: proc(s: string, length: int) -> bool {
	if len(s) != length {return false}
	for i in 0 ..< len(s) {
		switch s[i] {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case: return false
		}
	}
	return true
}

@(private)
safe_path :: proc(path: string, allow_root: bool) -> bool {
	for r in path {
		if r >= 0x80 && r <= 0x9f {return false}
	}
	return view.safe_relative(path, allow_root)
}

@(private)
UNSAFE_PATH :: "unsafe package-relative path"

@(private)
valid_pin :: proc(pin: Value, source: Workflow_Source) -> bool {
	name := text_of(pin, "name")
	if blank(text_of(pin, "version")) {return false}
	return view.valid_package_name(name) if source == .Noko else !blank(name)
}

// Semantic checks of a typed manifest, in the reference order.
@(private)
semantic_problem :: proc(v: Value, source: Workflow_Source) -> string {
	name := text_of(v, "name")
	if !view.valid_package_name(name) {return "invalid package name"}
	if version, ok := get(v, "version"); ok {
		if blank(version.s) {return "empty package version"}
	} else if source == .Noko {
		return "missing package version"
	}
	if integrity, ok := get(v, "integrity"); ok {
		algorithm := "sha256"
		if x, has := get(integrity, "algorithm"); has {algorithm = x.s}
		digest := text_of(integrity, "digest")
		prefixed := strings.has_prefix(digest, "sha256:") && hex_exact(digest[len("sha256:"):], 64)
		format, has_format := get(integrity, "format")
		current := prefixed && has_format && format.s == "noko-pkg-sha256-v1"
		legacy := source == .Riela && !has_format && (prefixed || hex_exact(digest, 64))
		if algorithm != "sha256" || !(current || legacy) {return "invalid integrity"}
	} else if source == .Noko {
		return "missing integrity"
	}
	checksum, has_checksum := get(v, "checksum")
	kind, has_kind := get(v, "checksumAlgorithm")
	if has_checksum || has_kind {
		paired := has_checksum && has_kind && source == .Riela
		if !paired || kind.s != "md5" || !hex_exact(checksum.s, 32) {return "invalid legacy checksum"}
	}
	for field in ([]string{"workflowDirectory", "skillDirectory"}) {
		if x, ok := get(v, field); ok && !safe_path(x.s, true) {return UNSAFE_PATH}
	}
	if x, ok := get(v, "workflow"); ok && x.kind == .String && !safe_path(x.s, true) {return UNSAFE_PATH}
	for x in elements_of(v, "workflows") {
		if x.kind == .String && !safe_path(x.s, true) {return UNSAFE_PATH}
	}
	for skill in elements_of(v, "skills") {
		if blank(text_of(skill, "name")) {return "empty skill name"}
		if !safe_path(text_of(skill, "sourcePath"), false) {return UNSAFE_PATH}
	}
	for plugin in elements_of(v, "plugins") {
		if !valid_pin(plugin, source) {return "invalid plugin metadata"}
		if !safe_path(text_of(plugin, "sourcePath"), false) {return UNSAFE_PATH}
		execution, ok := get(plugin, "execution")
		if !ok {continue}
		for field in ([]string{"entrypoint", "containerfilePath"}) {
			if x, has := get(execution, field); has && !safe_path(x.s, false) {return UNSAFE_PATH}
		}
	}
	for dependency in elements_of(v, "dependencies") {
		id := dependency.s
		if dependency.kind != .String {
			for pin in elements_of(dependency, "plugins") {
				if !valid_pin(pin, source) {return "invalid dependency plugin pin"}
			}
			id = text_of(dependency, "packageId")
		}
		if !view.valid_package_name(id) || id == name {return "invalid dependency package ID"}
	}
	return ""
}

@(private)
native_entry :: proc(v: Value) -> bool {
	for plugin in elements_of(v, "plugins") {
		if execution, ok := get(plugin, "execution"); ok && text_of(execution, "kind") == "native-bundle" {
			return true
		}
	}
	for dependency in elements_of(v, "dependencies") {
		for pin in elements_of(dependency, "plugins") {
			if text_of(pin, "executionKind") == "native-bundle" {return true}
		}
	}
	return false
}

// Parse, unknown keys, algorithm presence, types and semantics, in order.
// problem is empty or the reason after "INVALID_MANIFEST: ".
@(private)
workflow_decode :: proc(data: []u8, source: Workflow_Source) -> (native: bool, problem: string) {
	raw, ok := parse_json(data)
	if !ok {return false, "malformed JSON"}
	if e := unsupported_key(raw); e != "" {return false, e}
	if source == .Noko && lacks_algorithm(raw) {return false, "missing integrity algorithm"}
	v, shaped := normalize_object(raw, MANIFEST_FIELDS)
	if !shaped || null_default(raw) || integer_overflow(v) {return false, "unsupported or malformed field"}
	if e := semantic_problem(v, source); e != "" {return false, e}
	return native_entry(v), ""
}

@(private)
Workflow_Step :: struct {
	code:     int,
	out, err: string,
	stage:    Workflow_Stage,
	source:   Workflow_Source,
}

@(private)
refusal :: proc(code: int, message: string, stage: Workflow_Stage, source: Workflow_Source) -> Workflow_Step {
	line := strings.concatenate({message, "\n"})
	return {code, "", line, stage, source}
}

@(private)
decide_bytes :: proc(data: []u8, source: Workflow_Source, executable, json: bool) -> Workflow_Step {
	native, problem := workflow_decode(data, source)
	if problem != "" {return refusal(1, invalid(problem), .Decode, source)}
	if workflow_execution_refused(native, source, executable) {
		return refusal(1, NATIVE_REFUSAL, .Execution, source)
	}
	return {0, `{"valid":true}` + "\n" if json else "manifest is valid\n", "", .Done, source}
}

@(private)
decide_command :: proc(args: []string, cwd: string, reader: Workflow_Reader) -> Workflow_Step {
	c, usage := parse_workflow_args(args)
	if usage != "" {return refusal(2, usage, .Parse, .Noko)}
	dir := workflow_join(cwd, c.dir) if c.has_dir else cwd
	path := workflow_join(dir, c.path)
	source := workflow_source(path)
	data, failed := reader.read(reader.data, path)
	if failed != "" {return refusal(1, failed, .Read, source)}
	return decide_bytes(data, source, c.executable, c.json)
}

// Records any failed scratch allocation so a partial decode never succeeds.
@(private)
Scratch_Guard :: struct {
	inner:  runtime.Allocator,
	failed: bool,
}

@(private)
guard_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	guard := (^Scratch_Guard)(data)
	bytes, err := guard.inner.procedure(guard.inner.data, mode, size, alignment, old_memory, old_size, location)
	if err == .Out_Of_Memory {guard.failed = true}
	return bytes, err
}

@(private)
publish :: proc(step: Workflow_Step, failed: bool, allocator: runtime.Allocator) -> Workflow_Result {
	if failed {
		return {owned(1, "", "out of memory\n", allocator), step.stage if step.stage != .Done else .Decode, step.source}
	}
	return {owned(step.code, step.out, step.err, allocator), step.stage, step.source}
}

// Pure validation of manifest bytes. Destroy result.streams once.
workflow_validate_bytes :: proc(
	data: []u8,
	source: Workflow_Source,
	executable, json: bool,
	allocator := context.allocator,
) -> Workflow_Result {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {return {Outcome{code = 1}, .Decode, source}}
	defer vmem.arena_destroy(&arena)
	guard := Scratch_Guard{inner = vmem.arena_allocator(&arena)}
	context.allocator = runtime.Allocator{guard_proc, &guard}
	context.temp_allocator = context.allocator
	step := decide_bytes(data, source, executable, json)
	return publish(step, guard.failed, allocator)
}

// The whole command. args is the tail after `workflow manifest validate`.
// args and cwd are borrowed for this call only.
workflow_execute :: proc(
	args: []string,
	cwd: string,
	reader: Workflow_Reader,
	allocator := context.allocator,
) -> Workflow_Result {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {return {Outcome{code = 1}, .Parse, .Noko}}
	defer vmem.arena_destroy(&arena)
	guard := Scratch_Guard{inner = vmem.arena_allocator(&arena)}
	context.allocator = runtime.Allocator{guard_proc, &guard}
	context.temp_allocator = context.allocator
	step := decide_command(args, cwd, reader)
	return publish(step, guard.failed, allocator)
}
