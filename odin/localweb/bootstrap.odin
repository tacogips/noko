package localweb

// The bootstrap decision and its bounded encoder. Both are pure. The key
// invariant is proved in proofs/Bootstrap.lean. The host supplies checked
// facts and owns every read. See docs/migration/noko-web-bootstrap-values.md.

// One operation the live host supports. The order is the wire order. A label
// states host support, never caller rights or guaranteed success.
Capability :: enum u8 {
	Workflows,
	Instance_Actions,
	Workflow_Editor,
	Workflow_Editor_Write,
	Workers,
	Workers_Write,
}

Capabilities :: bit_set[Capability; u8]

@(private)
CAPABILITY_LABELS := [Capability]string {
	.Workflows             = "workflows",
	.Instance_Actions      = "instance-actions",
	.Workflow_Editor       = "workflow-editor",
	.Workflow_Editor_Write = "workflow-editor-write",
	.Workers               = "workers",
	.Workers_Write         = "workers-write",
}

// The successful mounts and grants of one host at one moment. Dispatch and
// reporting both start here. Console reads are always installed.
Mounts :: struct {
	instance_writes:  bool,
	editor:           bool,
	editor_writable:  bool,
	workers:          bool,
	workers_writable: bool,
}

capabilities_of :: proc(mounts: Mounts) -> Capabilities {
	set := Capabilities{.Workflows}
	if mounts.instance_writes {set += {.Instance_Actions}}
	if mounts.editor {set += {.Workflow_Editor}}
	if mounts.editor_writable {set += {.Workflow_Editor_Write}}
	if mounts.workers {set += {.Workers}}
	if mounts.workers_writable {set += {.Workers_Write}}
	return set
}

// The desired listener settings read from one coherent configuration image.
Desired :: struct {
	port:     u16, // never zero
	enabled:  bool,
	revision: u64, // never zero
}

// Zero is the stored spelling of an unset port. Unset and false enabled flags
// both arrive here as false.
desired_facts :: proc(stored_port, default_port: u16, enabled: bool, revision: u64) -> Desired {
	port := stored_port if stored_port != 0 else default_port
	return {port, enabled, revision}
}

Bootstrap_Facts :: struct {
	requested_port: u16, // zero asked the operating system for a port
	bound_port:     u16, // the verified socket port
	desired:        Maybe(Desired), // absent without a configuration grant
	capabilities:   Capabilities,
}

Bootstrap_View :: struct {
	configured_port:  u16,
	bound_port:       u16,
	enabled:          bool,
	revision:         Maybe(u64), // absent is encoded as zero
	restart_required: bool,
	capabilities:     Capabilities,
}

// Refuses facts that no admitted host can produce. A refusal yields no view.
bootstrap_decide :: proc(facts: Bootstrap_Facts) -> (view: Bootstrap_View, ok: bool) {
	if facts.bound_port == 0 {return {}, false}
	if facts.requested_port != 0 && facts.requested_port != facts.bound_port {return {}, false}
	set := facts.capabilities
	if .Workflow_Editor_Write in set && .Workflow_Editor not_in set {return {}, false}
	if .Workers_Write in set && .Workers not_in set {return {}, false}

	view.bound_port = facts.bound_port
	view.capabilities = set
	desired, granted := facts.desired.?
	if granted {
		if desired.port == 0 || desired.revision == 0 {return {}, false}
		view.configured_port = desired.port
		view.enabled = desired.enabled
		view.revision = desired.revision
		view.restart_required = !desired.enabled || desired.port != facts.bound_port
	} else {
		// A fixed request equals the bound port and a zero request resolves to it.
		view.configured_port = facts.bound_port
		view.enabled = true
	}
	return view, true
}

@(private)
Document :: struct {
	buf:  []u8,
	n:    int,
	full: bool,
}

@(private)
put :: proc(d: ^Document, text: string) {
	if d.full || len(text) > len(d.buf) - d.n {
		d.full = true
		return
	}
	d.n += copy(d.buf[d.n:], text)
}

@(private)
put_number :: proc(d: ^Document, value: u64) {
	digits: [20]u8
	at := len(digits)
	rest := value
	for {
		at -= 1
		digits[at] = u8('0' + rest % 10)
		rest /= 10
		if rest == 0 {break}
	}
	put(d, string(digits[at:]))
}

@(private)
put_flag :: proc(d: ^Document, value: bool) {
	put(d, "true" if value else "false")
}

// The live token is exactly TOKEN_BYTES lowercase hex characters.
@(private)
token_valid :: proc(token: string) -> bool {
	if len(token) != TOKEN_BYTES {return false}
	for i in 0 ..< len(token) {
		switch token[i] {
		case '0' ..= '9', 'a' ..= 'f':
		case: return false
		}
	}
	return true
}

// Sorted compact bootstrap document in buf. Token and profile are checked so
// that neither needs JSON escaping. Nothing partial is ever returned.
bootstrap_body :: proc(buf: []u8, token, profile: string, view: Bootstrap_View) -> (body: string, ok: bool) {
	if !token_valid(token) || !profile_valid(profile) {return "", false}
	revision, present := view.revision.?
	if !present {revision = 0}

	d := Document{buf = buf}
	put(&d, `{"apiVersion":"v1","capabilities":[`)
	first := true
	for label, capability in CAPABILITY_LABELS {
		if capability not_in view.capabilities {continue}
		if !first {put(&d, ",")}
		first = false
		put(&d, `"`)
		put(&d, label)
		put(&d, `"`)
	}
	put(&d, `],"csrfToken":"`)
	put(&d, token)
	put(&d, `","hostKind":"server","profile":"`)
	put(&d, profile)
	put(&d, `","revision":`)
	put_number(&d, revision)
	put(&d, `,"server":{"boundPort":`)
	put_number(&d, u64(view.bound_port))
	put(&d, `,"configuredPort":`)
	put_number(&d, u64(view.configured_port))
	put(&d, `,"isEnabled":`)
	put_flag(&d, view.enabled)
	put(&d, `,"restartRequired":`)
	put_flag(&d, view.restart_required)
	put(&d, `,"revision":`)
	put_number(&d, revision)
	put(&d, `,"state":"running"}}`)
	if d.full {
		for &character in buf[:d.n] {character = 0}
		return "", false
	}
	return string(buf[:d.n]), true
}
