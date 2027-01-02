package flowplan

// The container node of noko-plan-2 (docs/migration/noko-container-steps.md
// section 4): its closed schema, lowering and read accessors.

MAX_CONTAINER_ARGS           :: 64
DEFAULT_CONTAINER_TIMEOUT_MS :: 300000
MAX_CONTAINER_TIMEOUT_MS     :: 3600000

// The name and image grammars of odin/containerregistry, stated again because
// this package imports no registry. A consumer test compares the two.
@(private)
MAX_CONTAINER_PROFILE :: 64
@(private)
MAX_CONTAINER_IMAGE :: 512

@(private)
DEFAULT_CONTAINER_WORKSPACE :: "/workspace"

Container_View :: struct {
	profile, runtime, image: string, // empty when not given
	cwd, workspace:          string, // empty when not given
	args, env:               u32,
	cpus, memory_mib, pids:  u32,
	timeout_ms:              u32,
	output:                  Command_Output,
	accept_any, repeatable:  bool,
}

@(private)
Container_Record :: struct {
	profile, runtime, image, cwd, mount: Span, // empty when not given
	has_workspace:                      bool,
	first_arg, n_args, first_env, n_env: u32,
	cpus, memory_mib, pids, timeout_ms:  u32,
	output:                              Command_Output,
	accept_any, repeatable:              bool,
}

@(private)
container_alnum :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

@(private)
container_profile_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > MAX_CONTAINER_PROFILE {return false}
	switch name {
	case "default", "auto", "docker", "podman", "apple-container": return false
	}
	for i in 0 ..< len(name) {
		c := name[i]
		if !container_alnum(c) && !(i > 0 && (c == '-' || c == '_')) {return false}
	}
	return true
}

@(private)
container_image_name :: proc(image: string) -> bool {
	if len(image) == 0 || len(image) > MAX_CONTAINER_IMAGE || !container_alnum(image[0]) {return false}
	for i in 0 ..< len(image) {
		c := image[i]
		if !container_alnum(c) && c != '/' && c != ':' && c != '@' && c != '.' && c != '_' && c != '-' {return false}
	}
	return true
}

@(private)
has_control :: proc(text: string) -> bool {
	for i in 0 ..< len(text) {
		if text[i] < 0x20 || text[i] == 0x7f {return true}
	}
	return false
}

// "/" or an absolute path of clean components without control characters.
@(private)
guest_path :: proc(path: string) -> bool {
	if path == "/" {return true}
	if len(path) < 2 || len(path) > MAX_COMMAND_PATH || path[0] != '/' || has_control(path) {return false}
	return clean_components(path[1:])
}

// True when a equals b or lies below it.
@(private)
path_within :: proc(a, b: string) -> bool {
	return len(a) >= len(b) && a[:len(b)] == b && (len(a) == len(b) || a[len(b)] == '/')
}

@(private)
guest_mount :: proc(path: string) -> bool {
	if path == "/" || !guest_path(path) {return false}
	for i in 0 ..< len(path) {
		switch path[i] {
		case ':', ',', '"', '=', ' ': return false
		}
	}
	for reserved in ([?]string{"/proc", "/sys", "/dev", "/run", "/var/run"}) {
		if path_within(path, reserved) || path_within(reserved, path) {return false}
	}
	return true
}

// The program may be a bare name that the image resolves.
@(private)
guest_program :: proc(program: string) -> bool {
	if len(program) == 0 || program[0] == '-' || has_control(program) {return false}
	start := 0
	for i in 0 ..= len(program) {
		if i < len(program) {
			if program[i] == '{' && i + 1 < len(program) && program[i + 1] == '{' {return false}
			if program[i] != '/' {continue}
		}
		if program[start:i] == ".." {return false}
		start = i + 1
	}
	return true
}

@(private)
schema_container_command :: proc(s: ^Schema, i: u32) -> bool {
	if s.tape[i].kind != .Array {return reject(s, i, .Wrong_Type)}
	count := 0
	for j := i + 1; j < s.tape[i].next; j = s.tape[j].next {
		if count == MAX_CONTAINER_ARGS {return reject(s, j, .Count_Limit)}
		if count == 0 {
			if !literal_text(s, j, MAX_COMMAND_PATH) {return false}
			if !guest_program(decoded(s, j)) {return reject(s, j, .Invalid_Value)}
		} else if s.tape[j].kind == .Object {
			f: Fields
			if !fields(s, j, {"param"}, 1, &f) || !id_field(s, f.values[0]) {return false}
		} else if !literal_text(s, j, MAX_COMMAND_TEXT) {return false}
		count += 1
	}
	return count > 0 || reject(s, i, .Count_Limit)
}

// The rule of command steps, and no line break in a literal value: the engine
// reads the variables from a file of one line each.
@(private)
schema_container_env :: proc(s: ^Schema, i: u32) -> bool {
	if !schema_command_env(s, i) {return false}
	for j := i + 1; j < s.tape[i].next; j = s.tape[j].next {
		value := lookup_member(s, j, "value")
		if value == 0 {continue}
		text := decoded(s, value)
		for k in 0 ..< len(text) {
			if text[k] == '\r' || text[k] == '\n' {return reject(s, value, .Invalid_Text)}
		}
	}
	return true
}

@(private)
schema_container_number :: proc(s: ^Schema, i, lowest, highest: u32) -> bool {
	if !positive(s, i, highest) {return false}
	return validated_uint(s, i) >= lowest || reject(s, i, .Invalid_Value)
}

@(private)
schema_container_resources :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	if !fields(s, i, {"cpuMax", "memoryMaxMb", "pidsMax"}, 0, &f) {return false}
	cpus, memory, pids := f.values[0], f.values[1], f.values[2]
	if cpus != 0 && !schema_container_number(s, cpus, 1, 4) {return false}
	if memory != 0 && !schema_container_number(s, memory, 64, 4096) {return false}
	return pids == 0 || schema_container_number(s, pids, 16, 512)
}

@(private)
schema_container_workspace :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	if !fields(s, i, {"mode", "mountPath"}, 1, &f) {return false}
	mode, mount := f.values[0], f.values[1]
	if !choice(s, mode, {"ephemeral"}) {return false}
	if mount == 0 {return true}
	if !literal_text(s, mount, MAX_COMMAND_PATH) {return false}
	return guest_mount(decoded(s, mount)) || reject(s, mount, .Invalid_Value)
}

// Which of profile, runtime and image may stand together (section 4, selection).
@(private)
schema_container_selection :: proc(s: ^Schema, profile, runtime, image: u32) -> bool {
	if profile != 0 {
		if !literal_text(s, profile, MAX_CONTAINER_PROFILE) {return false}
		if !container_profile_name(decoded(s, profile)) {return reject(s, profile, .Invalid_Value)}
	}
	if runtime != 0 && !choice(s, runtime, {"docker", "podman", "apple-container"}) {return false}
	if image != 0 {
		if !literal_text(s, image, MAX_CONTAINER_IMAGE) {return false}
		if !container_image_name(decoded(s, image)) {return reject(s, image, .Invalid_Value)}
	}
	if runtime != 0 && (profile != 0 || image == 0) {return reject(s, runtime, .Invalid_Value)}
	if image != 0 && profile == 0 && runtime == 0 {return reject(s, image, .Invalid_Value)}
	return true
}

@(private)
schema_container :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	if !fields(s, i, {"command", "output", "profile", "runtime", "image", "env", "cwd", "workspace", "resources",
	    "networkPolicy", "timeoutMs", "accept", "repeatable"}, 2, &f) {return false}
	command, output := f.values[0], f.values[1]
	profile, runtime, image := f.values[2], f.values[3], f.values[4]
	env, cwd, workspace, resources := f.values[5], f.values[6], f.values[7], f.values[8]
	network, timeout, accept, repeatable := f.values[9], f.values[10], f.values[11], f.values[12]
	if !schema_container_command(s, command) || !choice(s, output, {"stdout", "status", "report"}) {return false}
	if !schema_container_selection(s, profile, runtime, image) {return false}
	if env != 0 && !schema_container_env(s, env) {return false}
	if cwd != 0 {
		if !literal_text(s, cwd, MAX_COMMAND_PATH) {return false}
		if !guest_path(decoded(s, cwd)) {return reject(s, cwd, .Invalid_Value)}
	}
	if workspace != 0 && !schema_container_workspace(s, workspace) {return false}
	if resources != 0 && !schema_container_resources(s, resources) {return false}
	if network != 0 && !choice(s, network, {"disabled", "denied", "none"}) {return false}
	if timeout != 0 && !positive(s, timeout, MAX_CONTAINER_TIMEOUT_MS) {return false}
	if accept != 0 {
		if !choice(s, accept, {"success", "any"}) {return false}
		if decoded(s, accept) == "any" && decoded(s, output) == "stdout" {return reject(s, accept, .Invalid_Value)}
	}
	return repeatable == 0 || schema_boolean(s, repeatable)
}

@(private)
container_span :: proc(s: ^Schema, obj: u32, name: string) -> Span {
	at := lookup_member(s, obj, name)
	return token_span(s.tape[at]) if at != 0 else {}
}

@(private)
container_number :: proc(s: ^Schema, obj: u32, name: string, fallback: u32) -> u32 {
	if obj == 0 {return fallback}
	at := lookup_member(s, obj, name)
	return validated_uint(s, at) if at != 0 else fallback
}

// Copies the final record of one container node into the flat plan-owned tables,
// which command and container nodes share.
@(private)
lower_container :: proc(p: ^Preparation, b: ^Backing, node: int, obj: u32) -> Diagnostic {
	s := &p.schema
	container := lookup_member(s, obj, "container")
	record := &b.containers[node]
	record.profile = container_span(s, container, "profile")
	record.runtime = container_span(s, container, "runtime")
	record.image = container_span(s, container, "image")
	record.cwd = container_span(s, container, "cwd")
	if workspace := lookup_member(s, container, "workspace"); workspace != 0 {
		record.has_workspace = true
		record.mount = container_span(s, workspace, "mountPath")
	}
	resources := lookup_member(s, container, "resources")
	record.cpus = container_number(s, resources, "cpuMax", 1)
	record.memory_mib = container_number(s, resources, "memoryMaxMb", 512)
	record.pids = container_number(s, resources, "pidsMax", 128)
	record.timeout_ms = container_number(s, container, "timeoutMs", DEFAULT_CONTAINER_TIMEOUT_MS)
	switch decoded(s, lookup_member(s, container, "output")) {
	case "stdout": record.output = .Stdout
	case "status": record.output = .Status
	case "report": record.output = .Report
	}
	if accept := lookup_member(s, container, "accept"); accept != 0 {record.accept_any = decoded(s, accept) == "any"}
	if repeatable := lookup_member(s, container, "repeatable"); repeatable != 0 {
		record.repeatable = s.tape[repeatable].kind == .True
	}
	command := lookup_member(s, container, "command")
	record.first_arg = b.n_args
	for j := command + 1; j < s.tape[command].next; j = s.tape[j].next {
		if b.n_args == MAX_PLAN_COMMAND_ARGS {return {code = .Count_Limit, phase = .Resolution, at = locate(s, s.tape[j].start)}}
		b.args[b.n_args] = resolved_text(p, j)
		b.n_args += 1
		record.n_args += 1
	}
	env := lookup_member(s, container, "env")
	record.first_env = b.n_env
	if env == 0 {return {}}
	for j := env + 1; j < s.tape[env].next; j = s.tape[j].next {
		if b.n_env == MAX_PLAN_COMMAND_ENV {return {code = .Count_Limit, phase = .Resolution, at = locate(s, s.tape[j].start)}}
		row := &b.envs[b.n_env]
		row.name = token_span(s.tape[lookup_member(s, j, "name")])
		secret := lookup_member(s, j, "secret")
		row.secret = secret != 0
		row.value = token_span(s.tape[secret if secret != 0 else lookup_member(s, j, "value")])
		b.n_env += 1
		record.n_env += 1
	}
	return {}
}

@(private)
container_record :: proc(p: ^Plan, i: Node_Index) -> (^Backing, ^Container_Record) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_nodes || b.graph.nodes[i].kind != .Container {return nil, nil}
	return b, &b.containers[i]
}

container :: proc(p: ^Plan, i: Node_Index) -> (Container_View, bool) {
	b, r := container_record(p, i)
	if r == nil {return {}, false}
	workspace := ""
	if r.has_workspace {
		workspace = material(b.pool, r.mount) if r.mount.size != 0 else DEFAULT_CONTAINER_WORKSPACE
	}
	return {
		profile = material(b.pool, r.profile), runtime = material(b.pool, r.runtime), image = material(b.pool, r.image),
		cwd = material(b.pool, r.cwd), workspace = workspace, args = r.n_args, env = r.n_env,
		cpus = r.cpus, memory_mib = r.memory_mib, pids = r.pids, timeout_ms = r.timeout_ms,
		output = r.output, accept_any = r.accept_any, repeatable = r.repeatable,
	}, true
}

container_arg :: proc(p: ^Plan, i: Node_Index, k: u32) -> (string, bool) {
	b, r := container_record(p, i)
	if r == nil || k >= r.n_args {return "", false}
	return material(b.pool, b.args[r.first_arg + k]), true
}

container_env :: proc(p: ^Plan, i: Node_Index, k: u32) -> (Command_Env, bool) {
	b, r := container_record(p, i)
	if r == nil || k >= r.n_env {return {}, false}
	row := b.envs[r.first_env + k]
	name, value := material(b.pool, row.name), material(b.pool, row.value)
	if row.secret {return {name = name, secret = value, is_secret = true}, true}
	return {name = name, value = value}, true
}
