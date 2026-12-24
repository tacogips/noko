package configadmin

// Pure typed decisions of the six administrative configuration mutations
// (docs/migration/noko-graphql-admin-configuration.md). No filesystem,
// transport, provider or CLI dependency. Every string in a Record or Request
// borrows from the caller for the duration of the call. Nothing allocates.

import "core:strings"

REVISION_CAPACITY :: u64(2147483647)

DEFAULT_ASSISTANCE :: "on"
DEFAULT_VENDOR :: "anthropic"
DEFAULT_COLOR_SCHEME :: "system"
DEFAULT_PORT :: u16(8080)

COLOR_OPTIONS := [3]string{DEFAULT_COLOR_SCHEME, "light", "dark"}

Kind :: enum u8 {
	None,
	Assistant,
	Http,
	Add_Directory,
	Storage,
	Instance,
	Event,
}

field_name :: proc(k: Kind) -> string {
	switch k {
	case .None: return ""
	case .Assistant: return "updateAssistantConfiguration"
	case .Http: return "updateHTTPServerConfiguration"
	case .Add_Directory: return "addWorkflowDirectoryConfiguration"
	case .Storage: return "updateWorkflowStorageConfiguration"
	case .Instance: return "updateWorkflowInstanceConfiguration"
	case .Event: return "registerEventSourceConfiguration"
	}
	return ""
}

kind_of :: proc(field: string) -> Kind {
	for k in Kind {
		if k != .None && field_name(k) == field {return k}
	}
	return .None
}

Outcome :: enum u8 {
	Admit,
	Denied,
	Conflict,
	Exhausted,
	Invalid,
	Unavailable,
	Io,
}

// The operator's launch assertions. Client data never widens them.
Grant :: struct {
	kind:            Kind,
	name:            string,
	directory:       string,
	storage:         string,
	identity:        string,
	workflow:        string,
	source_identity: string,
	workdir:         string,
}

Request :: struct {
	kind:                                      Kind,
	expected_revision:                         i64,
	expected_profile:                          string, // unused by Http
	assistance, vendor, model:                 Maybe(string),
	port:                                      Maybe(i64),
	enabled:                                   Maybe(bool),
	path:                                      string,
	directory:                                 string, // empty means reset
	identity:                                  string,
	workdir:                                   Maybe(string),
	variables:                                 Maybe(string), // JSON object text
	event:                                     Event,
	binding_source, binding_workflow:          string,
	// Shape facts found while decoding. They refuse after the fences.
	malformed, unsupported:                    bool,
}

// The storage target that a request selects.
storage_target :: proc(req: ^Request, default_storage: string) -> string {
	if req.directory == "" {return default_storage}
	return req.directory
}

// Does the launch grant cover this request's field and scope?
grant_covers :: proc(g: ^Grant, req: ^Request, default_storage: string) -> bool {
	if g.kind == .None || g.kind != req.kind {return false}
	switch req.kind {
	case .None: return false
	case .Assistant, .Http: return true
	case .Add_Directory: return req.path == g.directory
	case .Storage: return storage_target(req, default_storage) == g.storage
	case .Instance:
		if req.identity != g.identity {return false}
		if dir, present := req.workdir.?; present && strings.trim_space(dir) != "" {
			return dir == g.workdir
		}
		return true
	case .Event: return req.identity == g.identity
	}
	return false
}

Gate :: struct {
	principal, covered, profile: bool,
	expected:                    i64,
	stored:                      u64,
	base, valid:                 bool,
}

// The conjunction proved in proofs/Configadmin.lean. An admitted revision is
// exactly the stored one plus one and never passes REVISION_CAPACITY.
gate :: proc(g: Gate) -> (outcome: Outcome, next: u64) {
	if !g.principal || !g.covered {return .Denied, g.stored}
	if !g.profile {return .Conflict, g.stored}
	if g.expected <= 0 || u64(g.expected) != g.stored {return .Conflict, g.stored}
	if g.stored >= REVISION_CAPACITY {return .Exhausted, g.stored}
	if !g.base {return .Conflict, g.stored}
	if !g.valid {return .Invalid, g.stored}
	return .Admit, g.stored + 1
}

// Host facts gathered around the pure transition.
Facts :: struct {
	principal, base: bool,
	name:            string,
	stored:          u64,
	probe:           Outcome, // .Admit when the path facts are acceptable
}

// The whole staged decision. rec is a private candidate: the caller discards it
// unless the outcome is .Admit.
decide :: proc(rec: ^Record, req: ^Request, g: ^Grant, default_storage: string, choices: []Choice, facts: Facts) -> (outcome: Outcome, next: u64) {
	applied := facts.probe
	if applied == .Admit {applied = apply(rec, req, g, default_storage, choices)}
	outcome, next = gate(Gate{
		principal = facts.principal,
		covered = grant_covers(g, req, default_storage),
		profile = g.name == facts.name && (req.kind == .Http || req.expected_profile == facts.name),
		expected = req.expected_revision,
		stored = facts.stored,
		base = facts.base,
		valid = applied == .Admit,
	})
	if outcome == .Invalid {outcome = applied}
	return
}

// Apply one patch to the candidate record. choices are the selectable pairs of
// the checked snapshot bound to this request.
apply :: proc(rec: ^Record, req: ^Request, g: ^Grant, default_storage: string, choices: []Choice) -> Outcome {
	if req.unsupported {return .Unavailable}
	if req.malformed {return .Invalid}
	switch req.kind {
	case .None: return .Invalid
	case .Assistant: return apply_assistant(rec, req, choices)
	case .Http: return apply_http(rec, req)
	case .Add_Directory: return add_directory(rec, req.path)
	case .Storage:
		target := storage_target(req, default_storage)
		if !valid_path(target) {return .Invalid}
		rec.storage = "" if target == default_storage else target
		return .Admit
	case .Instance: return apply_instance(rec, req, g)
	case .Event: return apply_event(rec, req, g)
	}
	return .Invalid
}

@(private)
apply_assistant :: proc(rec: ^Record, req: ^Request, choices: []Choice) -> Outcome {
	assistance, has_assistance := req.assistance.?
	vendor, has_vendor := req.vendor.?
	model, has_model := req.model.?
	if !has_assistance && !has_vendor && !has_model {return .Invalid}
	if has_assistance {
		if !valid_text(assistance) || strings.trim_space(assistance) == "" {return .Invalid}
		rec.assistance = assistance
	}
	if has_vendor || has_model {
		next_vendor, next_model := effective_model(rec, choices)
		if has_vendor {next_vendor = vendor}
		if has_model {next_model = model}
		if !choice_member(choices, next_vendor, next_model) {return .Invalid}
		rec.vendor, rec.model = next_vendor, next_model
	}
	return .Admit
}

// The saved pair, else the configured default choice of the default vendor,
// else that vendor without a model.
effective_model :: proc(rec: ^Record, choices: []Choice) -> (vendor, model: string) {
	if rec.vendor != "" {return rec.vendor, rec.model}
	for c in choices {
		if c.is_default && c.vendor == DEFAULT_VENDOR {return c.vendor, c.model}
	}
	return DEFAULT_VENDOR, ""
}

@(private)
apply_http :: proc(rec: ^Record, req: ^Request) -> Outcome {
	port, has_port := req.port.?
	enabled, has_enabled := req.enabled.?
	if !has_port && !has_enabled {return .Invalid}
	if has_port {
		if port < 1 || port > 65535 {return .Invalid}
		rec.port = u16(port)
	}
	if has_enabled {rec.enabled = .True if enabled else .False}
	return .Admit
}

// Sorted unique insertion. A duplicate is accepted and changes nothing here.
@(private)
add_directory :: proc(rec: ^Record, path: string) -> Outcome {
	if !valid_path(path) {return .Invalid}
	at := 0
	for at < rec.directory_count && rec.directories[at] < path {at += 1}
	if at < rec.directory_count && rec.directories[at] == path {return .Admit}
	if rec.directory_count >= MAX_DIRECTORIES {return .Invalid}
	for i := rec.directory_count; i > at; i -= 1 {rec.directories[i] = rec.directories[i - 1]}
	rec.directories[at] = path
	rec.directory_count += 1
	return .Admit
}

// The saved instance for the granted identity, added when new. A saved tuple
// that differs from the grant is never rebound.
@(private)
bound_instance :: proc(rec: ^Record, g: ^Grant) -> (^Instance, Outcome) {
	for &saved in rec.instances[:rec.instance_count] {
		if saved.identity != g.identity {continue}
		if saved.workflow != g.workflow || saved.source_identity != g.source_identity {return nil, .Unavailable}
		return &saved, .Admit
	}
	if !valid_id(g.identity) || !valid_id(g.workflow) || !valid_id(g.source_identity) {return nil, .Unavailable}
	if rec.instance_count >= MAX_INSTANCES {return nil, .Unavailable}
	added := &rec.instances[rec.instance_count]
	added^ = {}
	added.identity, added.workflow, added.source_identity = g.identity, g.workflow, g.source_identity
	rec.instance_count += 1
	return added, .Admit
}

@(private)
apply_instance :: proc(rec: ^Record, req: ^Request, g: ^Grant) -> Outcome {
	workdir, has_workdir := req.workdir.?
	variables, has_variables := req.variables.?
	if !has_workdir && !has_variables {return .Invalid}
	if !valid_id(req.identity) {return .Invalid}
	instance, found := bound_instance(rec, g)
	if found != .Admit {return found}
	if has_workdir {
		if strings.trim_space(workdir) == "" {
			instance.workdir = ""
		} else {
			if !valid_path(workdir) {return .Invalid}
			instance.workdir = workdir
		}
	}
	if has_variables {
		if !valid_variables(variables) {return .Invalid}
		instance.variables = "" if variables == "{}" else variables
	}
	return .Admit
}

@(private)
apply_event :: proc(rec: ^Record, req: ^Request, g: ^Grant) -> Outcome {
	incoming := req.event
	if !valid_id(req.identity) || !valid_event(&incoming) {return .Invalid}
	if req.binding_source != incoming.source_id || req.binding_workflow != g.workflow {return .Invalid}
	instance, found := bound_instance(rec, g)
	if found != .Admit {return found}
	at := -1
	for &saved, i in instance.events[:instance.event_count] {
		if saved.source_id == incoming.source_id {
			// The source is shared by every binding that names it.
			saved.kind, saved.schedule, saved.source_enabled = incoming.kind, incoming.schedule, incoming.source_enabled
		}
		if saved.binding_id == incoming.binding_id {at = i}
	}
	if at < 0 {
		if instance.event_count >= MAX_EVENTS {return .Unavailable}
		at = instance.event_count
		instance.event_count += 1
	}
	instance.events[at] = incoming
	return .Admit
}
