// Package containerrun runs one program in a local container through the engine
// client, with commandrun as its only process runner. It knows nothing about
// plans or journals (docs/migration/noko-container-steps.md sections 6.3 and 7).
package containerrun

CLIENT_VERB    :: "__container-client"
MAX_ARGV       :: 192
NAME_BYTES     :: 37 // "noko-" and 32 hexadecimal digits
IMAGE_ID_BYTES :: 71 // "sha256:" and 64 hexadecimal digits
MAX_NAMES      :: 32
INFO_FORMAT    :: "{{.OSType}} {{.MemoryLimit}} {{.SwapLimit}} {{.CPUCfsQuota}} {{.PidsLimit}}\n{{.DockerRootDir}}"
IMAGE_FORMAT   :: `{{.Id}} {{.Os}} {{with (index .Config "Volumes")}}{{len .}}{{else}}0{{end}}`

Engine :: struct {runner, endpoint, config_dir: string} // all borrowed

Launch :: struct {
	name, label, image_id:  string,
	cwd, workspace:         string,   // empty: not given
	args:                   []string, // args[0] is the program
	env_names:              []string,
	cpus, memory_mib, pids: u32,
}

// argv points into text and into the caller's strings, so a Client is filled in
// place and never copied.
Client :: struct {
	text: [8192]u8,
	n:    int,
	argv: [MAX_ARGV]string,
	argc: int,
}

@(private)
reset :: proc(c: ^Client) {
	c.n, c.argc = 0, 0
}

@(private)
push :: proc(c: ^Client, arg: string) -> bool {
	if c.argc >= MAX_ARGV {return false}
	c.argv[c.argc] = arg
	c.argc += 1
	return true
}

// One argument joined from parts, kept in the client's text.
@(private)
compose :: proc(c: ^Client, parts: ..string) -> bool {
	start := c.n
	for part in parts {
		if len(part) > len(c.text) - c.n {return false}
		c.n += copy(c.text[c.n:], part)
	}
	// lifetime: the argument borrows c.text, which lives as long as c.
	return push(c, string(c.text[start:c.n]))
}

@(private)
decimal :: proc(dst: ^[10]u8, value: u32) -> string {
	at := len(dst)
	n := value
	for {
		at -= 1
		dst[at] = '0' + u8(n % 10)
		n /= 10
		if n == 0 {break}
	}
	return string(dst[at:])
}

// RUNNER --host=ENDPOINT --config=CONFIG_DIR
@(private)
prefix :: proc(c: ^Client, e: Engine) -> bool {
	return push(c, e.runner) && compose(c, "--host=", e.endpoint) && compose(c, "--config=", e.config_dir)
}

// The exact start command of section 7.2. self is the running program, which the
// guard starts again as the helper that makes descriptor 3.
build_run :: proc(c: ^Client, self: string, e: Engine, l: Launch) -> bool {
	reset(c)
	if len(l.args) < 1 || len(l.env_names) > MAX_NAMES {return false}
	count, cpus, memory, pids: [10]u8
	if !push(c, self) || !push(c, CLIENT_VERB) || !push(c, e.config_dir) ||
	   !compose(c, decimal(&count, u32(len(l.env_names)))) {return false}
	for name in l.env_names {
		if !push(c, name) {return false}
	}
	if !prefix(c, e) {return false}
	for option in ([?]string{
		"run", "--rm", "--pull=never", "--read-only", "--privileged=false", "--cap-drop=ALL",
		"--security-opt=no-new-privileges", "--no-healthcheck", "--restart=no", "--log-driver=none",
	}) {
		if !push(c, option) {return false}
	}
	memory_text := decimal(&memory, l.memory_mib)
	if !compose(c, "--name=", l.name) || !compose(c, "--label=noko.run=", l.label) ||
	   !compose(c, "--cpus=", decimal(&cpus, l.cpus)) || !compose(c, "--memory=", memory_text, "m") ||
	   !compose(c, "--memory-swap=", memory_text, "m") || !compose(c, "--pids-limit=", decimal(&pids, l.pids)) ||
	   !push(c, "--env-file=/dev/fd/3") {return false}
	if l.cwd != "" && !compose(c, "--workdir=", l.cwd) {return false}
	if !compose(c, "--entrypoint=", l.args[0]) || !push(c, "--interactive") || !push(c, "--network=none") ||
	   !push(c, "--tmpfs=/tmp:rw,nosuid,nodev,mode=1777") {return false}
	if l.workspace != "" && l.workspace != "/tmp" &&
	   !compose(c, "--tmpfs=", l.workspace, ":rw,nosuid,nodev,mode=1777") {return false}
	if !push(c, "--") || !push(c, l.image_id) {return false}
	for arg in l.args[1:] {
		if !push(c, arg) {return false}
	}
	return true
}

build_info :: proc(c: ^Client, e: Engine) -> bool {
	reset(c)
	return prefix(c, e) && push(c, "info") && push(c, "--format") && push(c, INFO_FORMAT)
}

build_image :: proc(c: ^Client, e: Engine, image: string) -> bool {
	reset(c)
	return prefix(c, e) && push(c, "image") && push(c, "inspect") && push(c, "--format") &&
		push(c, IMAGE_FORMAT) && push(c, "--") && push(c, image)
}

build_remove :: proc(c: ^Client, e: Engine, name: string) -> bool {
	reset(c)
	return prefix(c, e) && push(c, "rm") && push(c, "--force") && push(c, "--volumes") && push(c, "--") && push(c, name)
}

build_list :: proc(c: ^Client, e: Engine, name: string) -> bool {
	reset(c)
	return prefix(c, e) && push(c, "container") && push(c, "ls") && push(c, "--all") && push(c, "--quiet") &&
		push(c, "--filter") && compose(c, "name=", name)
}

// The container name of a step from a digest of the run and the step.
step_name :: proc(dst: ^[NAME_BYTES]u8, digest: [32]u8) {
	hex := "0123456789abcdef"
	at := copy(dst[:], "noko-")
	for i in 0 ..< 16 {
		dst[at] = hex[digest[i] >> 4]
		dst[at + 1] = hex[digest[i] & 15]
		at += 2
	}
}

// The engine can enforce every limit: the first line says so, the second is the
// engine's root directory, and one LF ends the answer.
parse_info :: proc(text: string) -> bool {
	LIMITS :: "linux true true true true\n"
	if len(text) < len(LIMITS) + 2 || text[:len(LIMITS)] != LIMITS {return false}
	rest := text[len(LIMITS):]
	if rest[len(rest) - 1] != '\n' {return false}
	root := rest[:len(rest) - 1]
	if len(root) == 0 || root[0] != '/' {return false}
	for i in 0 ..< len(root) {
		if root[i] < 0x20 || root[i] == 0x7f {return false}
	}
	return true
}

// A Linux image with an id and no declared volume. id borrows text.
parse_image :: proc(text: string) -> (id: string, ok: bool) {
	TAIL :: " linux 0\n"
	if len(text) != IMAGE_ID_BYTES + len(TAIL) || text[IMAGE_ID_BYTES:] != TAIL || text[:7] != "sha256:" {return "", false}
	for i in 7 ..< IMAGE_ID_BYTES {
		switch text[i] {
		case '0' ..= '9', 'a' ..= 'f':
		case: return "", false
		}
	}
	return text[:IMAGE_ID_BYTES], true
}
