package instances

// The bounded historical configuration of one definition, beside the
// environment map that decision.Env keeps. The shapes follow the Rust camelCase
// types at a5e62e1a. Nothing here opens a path, resolves a variable or runs a
// command. See docs/migration/noko-instance-public-compatibility.md.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import d "decision"

CONFIGURATION_BYTES :: 16 * 1024
CONFIGURATION_DEPTH :: 8
CONFIGURATION_STRING_BYTES :: 1024
CONFIGURATION_ITEMS :: 32
KEY_MAX :: 16
KEY_BYTES :: 64

DEFAULT_VARIABLES :: "defaultVariables"
NODE_PATCHES :: "nodePatches"
RESOLUTION :: "environmentResolution"
SOURCE_FORMAT_DEFAULT :: "json"
SOURCE_TIMEOUT_DEFAULT :: 30
CONTAINER_DEFAULT :: "default"
RUNTIME_AUTO :: "auto"
BACKEND_CONTAINER :: "container"
PROFILE_BYTES :: 64
ADMISSION_CAPACITY_MAX :: 64
ADMISSION_WEIGHT_DEFAULT :: 1
ADMISSION_WAIT_DEFAULT :: 600
ADMISSION_SECONDS_MAX :: 3600

// Runtime names a container profile may not take.
@(private, rodata)
RESERVED_PROFILES := [?]string{"default", "auto", "apple-container", "docker", "podman"}

// Variables the sandbox host owns, so no declaration may name them.
@(private, rodata)
HOST_VARIABLES := [?]string{"HOME", "TMPDIR", "TMP", "TEMP", "RIELA_ADDON_STATE_DIR", "VEMNA_ADDON_STATE_DIR"}
@(private, rodata)
LOADER_PREFIXES := [?]string{"LD_", "DYLD_"}

// The key names of one stored map. Values never leave the store.
Key_Names :: struct {
	count: u8,
	n:     [KEY_MAX]u8,
	b:     [KEY_MAX][KEY_BYTES]u8,
}

key_name :: proc "contextless" (names: ^Key_Names, at: int) -> string {
	return string(names.b[at][:names.n[at]])
}

@(private)
Shape :: enum u8 {
	Configuration,
	Resolution,
	Source,
	Node_Patch,
	Sandbox,
	Container,
	Mount,
	Credential,
	Admission,
	Text,
	Model,
	Flag,
	Count,
	Seconds,
	Free,
	Text_List,
	Source_List,
	Mount_List,
	Credential_List,
	Text_Map,
	Free_Map,
	Patch_Map,
	Source_Format,
	Backend,
	Agent_Sandbox,
	Effort,
	Sandbox_Backend,
	Network,
	Runtime,
	Container_Choice,
}

// The members of each object shape. An unknown member is refused.
@(private)
member_shape :: proc(parent: Shape, name: string) -> (Shape, bool) {
	#partial switch parent {
	case .Configuration:
		switch name {
		case "workingDirectory", "environmentFilePath": return .Text, true
		case RESOLUTION: return .Resolution, true
		case DEFAULT_VARIABLES: return .Free_Map, true
		case NODE_PATCHES: return .Patch_Map, true
		}
	case .Resolution:
		switch name {
		case "required": return .Text_List, true
		case "sources": return .Source_List, true
		}
	case .Source:
		switch name {
		case "id": return .Text, true
		case "names", "command": return .Text_List, true
		case "format": return .Source_Format, true
		case "timeoutSeconds": return .Seconds, true
		}
	case .Node_Patch:
		switch name {
		case "executionBackend": return .Backend, true
		case "agentSandbox": return .Agent_Sandbox, true
		case "sandbox": return .Sandbox, true
		case "model": return .Model, true
		case "effort": return .Effort, true
		}
	case .Sandbox:
		switch name {
		case "backend": return .Sandbox_Backend, true
		case "networkPolicy": return .Network, true
		case "readPaths", "writePaths", "credentialPaths", "environment": return .Text_List, true
		case "credentials": return .Credential_List, true
		case "container": return .Container_Choice, true
		case "ephemeralHome": return .Flag, true
		case "credentialEnvironment": return .Text_Map, true
		case "admission": return .Admission, true
		}
	case .Container:
		switch name {
		case "image", "profile", "runnerPath": return .Text, true
		case "runtime": return .Runtime, true
		case "networkPolicy": return .Network, true
		case "mounts": return .Mount_List, true
		}
	case .Mount:
		switch name {
		case "source", "target": return .Text, true
		case "readOnly": return .Flag, true
		}
	case .Credential:
		switch name {
		case "source", "homePath": return .Text, true
		}
	case .Admission:
		switch name {
		case "directoryEnvironment": return .Text, true
		case "capacity", "weight", "waitTimeoutSeconds", "minimumRemainingSeconds": return .Count, true
		}
	}
	return .Free, false
}

@(private)
has_required :: proc(shape: Shape, object: json.Object) -> bool {
	#partial switch shape {
	case .Source: return "id" in object && "names" in object && "command" in object
	case .Mount: return "source" in object && "target" in object
	case .Credential: return "source" in object && "homePath" in object
	case .Admission: return "directoryEnvironment" in object
	}
	return true
}

// The accepted spellings of an enum. Aliases are stored in canonical form.
@(private)
canonical_spelling :: proc(shape: Shape, text: string) -> (string, bool) {
	#partial switch shape {
	case .Source_Format:
		switch text {
		case "json", "env0": return text, true
		}
	case .Backend:
		switch text {
		case "codex-agent", "claude-code-agent", "cursor-cli-agent", "kiro-acp-agent", "opencode-acp-agent",
		     "muse-acp-agent", "pi-rpc-agent", "antigravity-agent", "official/openai-sdk",
		     "official/anthropic-sdk", "official/gemini-sdk", "official/cursor-sdk":
			return text, true
		case "kiroAcpAgent": return "kiro-acp-agent", true
		case "opencodeAcpAgent": return "opencode-acp-agent", true
		case "museAcpAgent": return "muse-acp-agent", true
		case "piRpcAgent": return "pi-rpc-agent", true
		}
	case .Agent_Sandbox:
		switch text {
		case "read-only", "workspace-write", "danger-full-access": return text, true
		}
	case .Effort:
		switch text {
		case "low", "medium", "high", "xhigh": return text, true
		}
	case .Sandbox_Backend:
		switch text {
		case "auto", "container", "seatbelt", "bubblewrap": return text, true
		}
	case .Network:
		switch text {
		case "denied", "egress-allowed": return text, true
		}
	case .Runtime:
		switch text {
		case "auto", "default", "apple-container", "docker", "podman": return text, true
		}
	}
	return "", false
}

@(private)
text_fits :: proc(s: string) -> bool {
	return len(s) <= CONFIGURATION_STRING_BYTES && strings.index_byte(s, 0) < 0
}

// Depth, counts and string lengths of free JSON.
@(private)
free_ok :: proc(value: json.Value, depth: int) -> bool {
	if depth > CONFIGURATION_DEPTH { return false }
	switch v in value {
	case json.Null, json.Integer, json.Boolean:
		return true
	case json.Float:
		return f64(v) - f64(v) == 0 // finite
	case json.String:
		return text_fits(string(v))
	case json.Array:
		if len(v) > CONFIGURATION_ITEMS { return false }
		for item in v {
			if !free_ok(item, depth + 1) { return false }
		}
		return true
	case json.Object:
		if len(v) > CONFIGURATION_ITEMS { return false }
		for name, item in v {
			if !text_fits(name) || !free_ok(item, depth + 1) { return false }
		}
		return true
	}
	return false
}

// Check one typed value, trim models and rewrite enum aliases in place. A null
// member of the top-level patch means omitted. It is removed, so it erases
// nothing on merge. Nested typed objects refuse null.
@(private)
shape_ok :: proc(shape: Shape, value: ^json.Value, depth: int) -> bool {
	if depth > CONFIGURATION_DEPTH { return false }
	switch shape {
	case .Configuration, .Resolution, .Source, .Node_Patch, .Sandbox, .Container, .Mount, .Credential, .Admission:
		object, is_object := value^.(json.Object)
		if !is_object || len(object) > CONFIGURATION_ITEMS { return false }
		names: [CONFIGURATION_ITEMS]string
		count := 0
		for name in object {
			names[count] = name
			count += 1
		}
		for name in names[:count] {
			child, known := member_shape(shape, name)
			if !known { return false }
			item := object[name]
			if _, is_null := item.(json.Null); shape == .Configuration && (is_null || item == nil) {
				delete_key(&object, name)
				continue
			}
			if !shape_ok(child, &item, depth + 1) { return false }
			object[name] = item
		}
		value^ = object
		if !has_required(shape, object) { return false }
		#partial switch shape {
		case .Sandbox: return sandbox_ok(object)
		case .Admission: return admission_ok(object)
		}
		return true
	case .Text:
		text, ok := value^.(json.String)
		return ok && text_fits(string(text))
	case .Model:
		text, ok := value^.(json.String)
		if !ok || !text_fits(string(text)) { return false }
		trimmed := strings.trim_space(string(text))
		value^ = json.String(trimmed)
		return trimmed != ""
	case .Flag:
		_, ok := value^.(json.Boolean)
		return ok
	case .Count:
		number, ok := value^.(json.Integer)
		return ok && i64(number) >= 0
	case .Seconds:
		#partial switch v in value^ {
		case json.Integer: return i64(v) > 0
		case json.Float: return f64(v) > 0 && f64(v) - f64(v) == 0
		}
		return false
	case .Free:
		return free_ok(value^, depth)
	case .Text_List, .Source_List, .Mount_List, .Credential_List:
		list, ok := value^.(json.Array)
		if !ok || len(list) > CONFIGURATION_ITEMS { return false }
		child: Shape = .Text
		#partial switch shape {
		case .Source_List: child = .Source
		case .Mount_List: child = .Mount
		case .Credential_List: child = .Credential
		}
		for i in 0 ..< len(list) {
			if !shape_ok(child, &list[i], depth + 1) { return false }
		}
		return true
	case .Text_Map, .Free_Map, .Patch_Map:
		object, ok := value^.(json.Object)
		if !ok || len(object) > CONFIGURATION_ITEMS { return false }
		child: Shape = .Text
		#partial switch shape {
		case .Free_Map: child = .Free
		case .Patch_Map: child = .Node_Patch
		}
		names: [CONFIGURATION_ITEMS]string
		count := 0
		for name in object {
			names[count] = name
			count += 1
		}
		for name in names[:count] {
			if !text_fits(name) { return false }
			item := object[name]
			if !shape_ok(child, &item, depth + 1) { return false }
			object[name] = item
		}
		value^ = object
		return true
	case .Source_Format, .Backend, .Agent_Sandbox, .Effort, .Sandbox_Backend, .Network, .Runtime:
		text, ok := value^.(json.String)
		if !ok { return false }
		spelled, known := canonical_spelling(shape, string(text))
		if known { value^ = json.String(spelled) }
		return known
	case .Container_Choice:
		if text, ok := value^.(json.String); ok { return string(text) == CONTAINER_DEFAULT }
		return shape_ok(.Container, value, depth)
	}
	return false
}

// The cross-field rules of the historical Sandbox. Every member already has its
// typed shape. Omitted members take the historical defaults for these checks
// only. The stored declaration keeps what was supplied.

@(private)
member_text :: proc(object: json.Object, name: string, fallback := "") -> string {
	text, ok := object[name].(json.String)
	return string(text) if ok else fallback
}

@(private)
member_list :: proc(object: json.Object, name: string) -> []json.Value {
	list, ok := object[name].(json.Array)
	return list[:] if ok else nil
}

@(private)
member_count :: proc(object: json.Object, name: string, fallback: i64) -> i64 {
	number, ok := object[name].(json.Integer)
	return i64(number) if ok else fallback
}

@(private)
variable_ok :: proc(name: string) -> bool {
	if !d.identifier_ok(name) { return false }
	for held in HOST_VARIABLES {
		if name == held { return false }
	}
	for prefix in LOADER_PREFIXES {
		if strings.has_prefix(name, prefix) { return false }
	}
	return true
}

@(private)
has_control_byte :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] < 32 || s[i] == 127 { return true }
	}
	return false
}

// Take the next slash separated segment of a path.
@(private)
next_segment :: proc(rest: ^string) -> (segment: string, more: bool) {
	at := strings.index_byte(rest^, '/')
	if at < 0 { return rest^, false }
	segment = rest^[:at]
	rest^ = rest^[at + 1:]
	return segment, true
}

// The absolute form of a path with empty, dot and double-dot segments resolved.
// out holds any absolute input of up to its own length.
@(private)
normalized :: proc(path: string, out: []u8) -> string {
	n := 0
	rest := path
	for more := true; more; {
		part: string
		part, more = next_segment(&rest)
		switch part {
		case "", ".":
		case "..":
			for n > 0 {
				n -= 1
				if out[n] == '/' { break }
			}
		case:
			if n + 1 + len(part) > len(out) { return "" }
			out[n] = '/'
			n += 1 + copy(out[n + 1:], part)
		}
	}
	if n == 0 { n = copy(out, "/") }
	return string(out[:n])
}

// An absolute path without control bytes that does not name the root.
@(private)
host_path_ok :: proc(path: string) -> bool {
	buffer: [CONFIGURATION_STRING_BYTES]u8
	return strings.has_prefix(path, "/") && !has_control_byte(path) && normalized(path, buffer[:]) != "/"
}

@(private)
relative_target_ok :: proc(target: string) -> bool {
	if has_control_byte(target) { return false }
	rest := target
	for more := true; more; {
		part: string
		part, more = next_segment(&rest)
		if part == "" || part == "." || part == ".." { return false }
	}
	return true
}

// Equal targets, or one inside the other.
@(private)
targets_overlap :: proc(a, b: string) -> bool {
	short, long := a, b
	if len(short) > len(long) { short, long = long, short }
	return strings.has_prefix(long, short) && (len(long) == len(short) || long[len(short)] == '/')
}

// Unicode White_Space and control code points.
@(private)
blank_or_control :: proc(r: rune) -> bool {
	switch r {
	case 0 ..= 0x20, 0x7f ..= 0xa0, 0x1680, 0x2000 ..= 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000:
		return true
	}
	return false
}

@(private)
image_ok :: proc(image: string) -> bool {
	if image == "" || image[0] == '-' { return false }
	for r in image {
		if blank_or_control(r) { return false }
	}
	return true
}

@(private)
profile_ok :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > PROFILE_BYTES { return false }
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
		case '_', '-':
			if i == 0 { return false }
		case: return false
		}
	}
	for reserved in RESERVED_PROFILES {
		if name == reserved { return false }
	}
	return true
}

@(private)
runner_path_ok :: proc(path: string) -> bool {
	if !host_path_ok(path) { return false }
	rest := path
	for more := true; more; {
		part: string
		part, more = next_segment(&rest)
		if part == "." || part == ".." { return false }
	}
	return true
}

@(private)
mounts_ok :: proc(mounts: []json.Value, read_only: bool) -> bool {
	for item, i in mounts {
		mount, is_object := item.(json.Object)
		if !is_object { return false }
		source, target := member_text(mount, "source"), member_text(mount, "target")
		if source == "" || source == "/" || !strings.has_prefix(target, "/") { return false }
		if strings.index_any(source, "\x00,:") >= 0 || strings.index_any(target, "\x00,:") >= 0 { return false }
		buffer, earlier: [CONFIGURATION_STRING_BYTES]u8
		place := normalized(target, buffer[:])
		if place == "/" { return false }
		for other in mounts[:i] {
			held, held_object := other.(json.Object)
			if !held_object || normalized(member_text(held, "target"), earlier[:]) == place { return false }
		}
		if flag, present := mount["readOnly"].(json.Boolean); read_only && present && !bool(flag) { return false }
	}
	return true
}

// The string form and an object without overrides select the registered default.
@(private)
container_ok :: proc(value: json.Value, ephemeral: bool) -> bool {
	object, is_object := value.(json.Object)
	if !is_object { return true } // The only accepted string is the default.
	image, has_image := object["image"].(json.String)
	profile, has_profile := object["profile"].(json.String)
	runner, has_runner := object["runnerPath"].(json.String)
	overridden := has_image || has_profile || has_runner
	runtime := member_text(object, "runtime", RUNTIME_AUTO if overridden else CONTAINER_DEFAULT)
	if runtime == CONTAINER_DEFAULT && overridden { return false }
	if has_profile && (runtime != RUNTIME_AUTO || !profile_ok(string(profile))) { return false }
	if has_image && !image_ok(string(image)) { return false }
	if has_runner && !runner_path_ok(string(runner)) { return false }
	return mounts_ok(member_list(object, "mounts"), ephemeral)
}

@(private)
admission_ok :: proc(object: json.Object) -> bool {
	capacity := member_count(object, "capacity", 0)
	weight := member_count(object, "weight", ADMISSION_WEIGHT_DEFAULT)
	wait := member_count(object, "waitTimeoutSeconds", ADMISSION_WAIT_DEFAULT)
	return d.identifier_ok(member_text(object, "directoryEnvironment")) &&
		capacity >= 1 && capacity <= ADMISSION_CAPACITY_MAX && weight >= 1 && weight <= capacity &&
		wait >= 1 && wait <= ADMISSION_SECONDS_MAX &&
		member_count(object, "minimumRemainingSeconds", 0) <= ADMISSION_SECONDS_MAX
}

@(private)
sandbox_ok :: proc(object: json.Object) -> bool {
	for name in ([3]string{"readPaths", "writePaths", "credentialPaths"}) {
		for item in member_list(object, name) {
			path, is_text := item.(json.String)
			if !is_text || !host_path_ok(string(path)) { return false }
		}
	}
	targets: [2 * CONFIGURATION_ITEMS]string
	count := 0
	credentials := member_list(object, "credentials")
	for item in credentials {
		credential, is_object := item.(json.Object)
		if !is_object || !host_path_ok(member_text(credential, "source")) { return false }
		targets[count] = member_text(credential, "homePath")
		count += 1
	}
	flag, _ := object["ephemeralHome"].(json.Boolean)
	ephemeral := bool(flag)
	environment := member_list(object, "environment")
	for item in environment {
		name, is_text := item.(json.String)
		if !is_text || !variable_ok(string(name)) { return false }
	}
	mapped, _ := object["credentialEnvironment"].(json.Object)
	for name, item in mapped {
		target, is_text := item.(json.String)
		if !is_text || !ephemeral || !variable_ok(name) { return false }
		for held in environment {
			other, _ := held.(json.String)
			if string(other) == name { return false }
		}
		targets[count] = string(target)
		count += 1
	}
	for target, i in targets[:count] {
		if !relative_target_ok(target) { return false }
		for other in targets[:i] {
			if targets_overlap(target, other) { return false }
		}
	}
	container := member_text(object, "backend") == BACKEND_CONTAINER
	if ephemeral && (!container || len(credentials) > 0 || len(member_list(object, "credentialPaths")) > 0 ||
		   len(member_list(object, "writePaths")) > 0) {
		return false
	}
	declared, present := object["container"]
	if !present { return true }
	return container && container_ok(declared, ephemeral)
}

// Validate a patch of every member except environmentVariables, before any
// service call. Null members are removed and enum aliases normalized in place.
configuration_patch_ok :: proc(patch: ^json.Value) -> bool {
	if !shape_ok(.Configuration, patch, 0) { return false }
	object := patch^.(json.Object)
	for name in ([2]string{DEFAULT_VARIABLES, NODE_PATCHES}) {
		entry, present := object[name]
		if !present { continue }
		entries := entry.(json.Object)
		if len(entries) > KEY_MAX { return false }
		for key in entries {
			if len(key) > KEY_BYTES { return false }
		}
	}
	return true
}

// The serde defaults of a replaced environment resolution.
@(private)
resolution_defaults :: proc(value: json.Value, arena: mem.Allocator) -> json.Value {
	object := value.(json.Object)
	for name in ([2]string{"required", "sources"}) {
		if name not_in object { object[name] = json.Array(make([dynamic]json.Value, arena)) }
	}
	list := object["sources"].(json.Array)
	for i in 0 ..< len(list) {
		source := list[i].(json.Object)
		if "format" not_in source { source["format"] = json.String(SOURCE_FORMAT_DEFAULT) }
		if "timeoutSeconds" not_in source { source["timeoutSeconds"] = json.Integer(SOURCE_TIMEOUT_DEFAULT) }
		list[i] = source
	}
	return object
}

@(private)
encode_text :: proc(b: ^strings.Builder, text: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch {
		case c == '"' || c == '\\':
			strings.write_byte(b, '\\')
			strings.write_byte(b, c)
		case c < 0x20:
			fmt.sbprintf(b, "\\u%04x", c)
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

// Canonical JSON with bytewise member order.
@(private)
encode :: proc(b: ^strings.Builder, value: json.Value, arena: mem.Allocator) {
	number: [32]u8
	switch v in value {
	case json.Null: strings.write_string(b, "null")
	case json.Integer: strings.write_string(b, strconv.write_int(number[:], i64(v), 10))
	case json.Float:
		text := fmt.aprintf("%.17g", f64(v), allocator = arena)
		strings.write_string(b, text)
		if strings.index_any(text, ".eE") < 0 { strings.write_string(b, ".0") }
	case json.Boolean: strings.write_string(b, "true" if bool(v) else "false")
	case json.String: encode_text(b, string(v))
	case json.Array:
		strings.write_byte(b, '[')
		for item, i in v {
			if i > 0 { strings.write_byte(b, ',') }
			encode(b, item, arena)
		}
		strings.write_byte(b, ']')
	case json.Object:
		names := make([dynamic]string, 0, len(v), arena)
		for name in v { append(&names, name) }
		slice.sort(names[:])
		strings.write_byte(b, '{')
		for name, i in names {
			if i > 0 { strings.write_byte(b, ',') }
			encode_text(b, name)
			strings.write_byte(b, ':')
			encode(b, v[name], arena)
		}
		strings.write_byte(b, '}')
	case:
		strings.write_string(b, "null")
	}
}

@(private)
decode_document :: proc(document: string, arena: mem.Allocator) -> (json.Object, bool) {
	if document == "" { return json.Object(make(map[string]json.Value, allocator = arena)), true }
	value, err := json.parse(transmute([]u8)document, .JSON, true, arena)
	if err != .None { return nil, false }
	object, ok := value.(json.Object)
	return object, ok && stored_maps_ok(object)
}

// The stored members that reads and merges open. A tampered image may hold any
// shape, so both maps and every node entry must be objects.
@(private)
stored_maps_ok :: proc(document: json.Object) -> bool {
	for name in ([2]string{DEFAULT_VARIABLES, NODE_PATCHES}) {
		held, present := document[name]
		if !present { continue }
		entries, is_object := held.(json.Object)
		if !is_object { return false }
		if name != NODE_PATCHES { continue }
		for _, entry in entries {
			if _, entry_object := entry.(json.Object); !entry_object { return false }
		}
	}
	return true
}

// Merge a validated patch over a stored document. Strings and the resolution
// replace as units, default variables by key and node patches by node and
// member. An empty result is the empty document. arena owns every temporary and
// the returned text.
@(private)
configuration_merge :: proc(prior: string, patch: json.Value, arena: mem.Allocator) -> (document: string, why: Error) {
	merged, decoded := decode_document(prior, arena)
	if !decoded { return "", .Corrupt }
	changes: json.Object
	if patch != nil {
		is_object: bool
		changes, is_object = patch.(json.Object)
		if !is_object { return "", .Invalid_Input }
	}
	for name, change in changes {
		switch name {
		case DEFAULT_VARIABLES, NODE_PATCHES:
			entries := change.(json.Object)
			if len(entries) == 0 { continue }
			target: json.Object
			if held, present := merged[name]; present {
				is_object: bool
				target, is_object = held.(json.Object)
				if !is_object { return "", .Corrupt }
			} else {
				target = json.Object(make(map[string]json.Value, allocator = arena))
			}
			for key, entry in entries {
				old, known := target[key]
				if name == NODE_PATCHES && known {
					members, is_object := old.(json.Object)
					if !is_object { return "", .Corrupt }
					for member, item in entry.(json.Object) { members[member] = item }
					target[key] = members
				} else {
					target[key] = entry
				}
			}
			if len(target) > KEY_MAX { return "", .Limit }
			merged[name] = target
		case RESOLUTION:
			merged[name] = resolution_defaults(change, arena)
		case:
			merged[name] = change
		}
	}
	if len(merged) == 0 { return "", .None }
	b := strings.builder_make(arena)
	encode(&b, json.Value(merged), arena)
	if strings.builder_len(b) > CONFIGURATION_BYTES { return "", .Limit }
	return strings.to_string(b), .None
}

// Copy only the key names of one stored map.
@(private)
configuration_keys :: proc(document: json.Object, member: string, out: ^Key_Names, arena: mem.Allocator) -> bool {
	out^ = {}
	held, present := document[member]
	if !present { return true }
	entries, ok := held.(json.Object)
	if !ok || len(entries) > KEY_MAX { return false }
	names := make([dynamic]string, 0, len(entries), arena)
	for name in entries { append(&names, name) }
	slice.sort(names[:])
	for name, i in names {
		if len(name) > KEY_BYTES { return false }
		out.n[i] = u8(copy(out.b[i][:], name))
		out.count += 1
	}
	return true
}
