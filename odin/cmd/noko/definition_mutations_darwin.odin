#+build darwin
package main

// The local catalog behind the public definition GraphQL contract. Only public
// catalog procedures are used. Atomic import retention has no public catalog
// procedure and is refused. See
// docs/migration/noko-graphql-definition-contracts.md and
// docs/migration/noko-definition-history-query.md.

import "core:crypto"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"
import catalog "../../catalog"
import de "../../definitionedit"
import dg "../../definitiongraphql"
import fp "../../flowplan"
import planhost "../../planhost"

DEFINITION_SOURCE_LIMIT :: 16
@(private = "file")
SOURCE_MODE :: u16(0o600)

// parent is an owned descriptor of the directory that holds the pinned file.
// name and leaf borrow argv.
Definition_Source :: struct {
	name, leaf: string,
	parent:     i32,
}

// Keep the host at one address while its hooks are in use.
Definition_Host :: struct {
	root:         catalog.Verified_Root,
	caller:       catalog.Caller,
	allocator:    mem.Allocator,
	sources:      [DEFINITION_SOURCE_LIMIT]Definition_Source,
	source_count: int,
	allow_export: bool,
	audit_policy: Definition_Audit_Policy, // nil keeps the stored labels
	audit_ctx:    rawptr,
	api:          dg.Api,
}

// Redacts or refuses the stored labels for one reader. false fails the whole
// result. Returned strings are copied by the caller.
Definition_Audit_Policy :: #type proc(ctx: rawptr, principal: dg.Principal, actor, reason: string) -> (string, string, bool)

// A stored actor is kind:actor of bounded halves, see the catalog label limits.
@(private = "file")
AUDIT_ACTOR_MAX :: 129
@(private = "file")
AUDIT_REASON_MAX :: 256

definition_host_init :: proc(host: ^Definition_Host, root: catalog.Verified_Root, caller: catalog.Caller, allow_export: bool, allocator: mem.Allocator, audit_policy: Definition_Audit_Policy = nil, audit_ctx: rawptr = nil) {
	host^ = {root = root, caller = caller, allocator = allocator, allow_export = allow_export, audit_policy = audit_policy, audit_ctx = audit_ctx}
	grants: dg.Grants
	if caller.read {grants += {.Read}}
	if caller.author {grants += {.Author}}
	if caller.source {grants += {.Source}}
	dg.init(&host.api, {id = caller.principal, grants = grants}, definition_hooks(host))
}

definition_host_destroy :: proc(host: ^Definition_Host) {
	for source in host.sources[:host.source_count] {_ = posix.close(posix.FD(source.parent))}
	host.source_count = 0
}

@(private = "file")
open_directory :: proc(parent: i32, part: string) -> i32 {
	name, err := strings.clone_to_cstring(part, context.temp_allocator)
	if err != nil {return -1}
	return i32(posix.openat(posix.FD(parent), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
}

@(private = "file")
regular_file :: proc(parent: i32, leaf: string) -> bool {
	name, err := strings.clone_to_cstring(leaf, context.temp_allocator)
	if err != nil {return false}
	fd := i32(posix.openat(posix.FD(parent), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return false}
	defer _ = posix.close(posix.FD(fd))
	info: posix.stat_t
	return posix.fstat(posix.FD(fd), &info) == .OK && posix.S_ISREG(info.st_mode)
}

// Pin one NAME=PATH binding below the project directory. No component may be
// a link, empty, "." or "..".
definition_host_bind :: proc(host: ^Definition_Host, project: i32, binding: string) -> bool {
	split := strings.index_byte(binding, '=')
	if split <= 0 || host.source_count >= DEFINITION_SOURCE_LIMIT {return false}
	name, path := binding[:split], binding[split + 1:]
	if !catalog.valid_id(name) || len(path) == 0 || path[0] == '/' {return false}
	for source in host.sources[:host.source_count] {
		if source.name == name {return false}
	}
	parent := open_directory(project, ".")
	if parent < 0 {return false}
	keep := false
	defer if !keep {_ = posix.close(posix.FD(parent))}
	rest := path
	for {
		end := strings.index_byte(rest, '/')
		part := rest if end < 0 else rest[:end]
		if part == "" || part == "." || part == ".." || strings.index_byte(part, 0) >= 0 {return false}
		if end < 0 {break}
		next := open_directory(parent, part)
		if next < 0 {return false}
		_ = posix.close(posix.FD(parent))
		parent = next
		rest = rest[end + 1:]
	}
	if !regular_file(parent, rest) {return false}
	host.sources[host.source_count] = {name, rest, parent}
	host.source_count += 1
	keep = true
	return true
}

// ---------------------------------------------------------------------------
// Hooks
// ---------------------------------------------------------------------------

@(private = "file")
find_source :: proc(host: ^Definition_Host, workflow: string) -> (Definition_Source, bool) {
	for source in host.sources[:host.source_count] {
		if source.name == workflow {return source, true}
	}
	return {}, false
}

@(private = "file")
keep_bytes :: proc(bytes: []u8, arena: mem.Allocator) -> ([]u8, bool) {
	if bytes == nil {return nil, true}
	out, err := make([]u8, len(bytes), arena)
	if err != nil {return nil, false}
	copy(out, bytes)
	return out, true
}

@(private = "file")
publication_error :: proc(e: catalog.Error) -> dg.Domain_Error {
	#partial switch e {
	case .None: return .None
	case .Unauthorized: return .Scope_Insufficient
	case .Conflict, .Invalid_Target, .Invalid_Input, .Request_Conflict, .Missing, .Reserved, .Full, .Unsupported:
		return .Definition_Conflict_Or_Invalid
	}
	return .Definition_Unavailable
}

definition_hook_resolve :: proc(ctx: rawptr, _: dg.Principal, name: string) -> (string, bool) {
	return name, catalog.valid_id(name)
}

@(private = "file")
hook_current :: proc(ctx: rawptr, _: dg.Principal, workflow: string, arena: mem.Allocator) -> (info: dg.Version_Info, found: bool, failure: dg.Domain_Error) {
	host := cast(^Definition_Host)ctx
	owner, open_err := catalog.open(host.root, .Existing, host.allocator)
	if open_err != .None {return {}, false, .Definition_Unavailable}
	defer _ = catalog.close(&owner)
	result, err := catalog.current_definition(&owner, host.caller, workflow, host.allocator)
	defer catalog.release_definition_result(&result)
	if err == .Missing {return {}, false, .None}
	if err != .None {return {}, false, .Definition_Unavailable}
	document, kept := keep_bytes(result.document, arena)
	if !kept {return {}, false, .Definition_Unavailable}
	return {result.version, result.revision, document}, true, .None
}

@(private = "file")
read_sequence :: proc(owner: ^catalog.Owner, host: ^Definition_Host, caller: catalog.Caller, workflow: string, sequence: i64, arena: mem.Allocator) -> ([]u8, bool) {
	if sequence <= 0 {return nil, false}
	key := catalog.Snapshot{authority = owner.root.authority, id = workflow, sequence = sequence}
	detail, err := catalog.detail(owner, caller, workflow, key, caller.source, host.allocator)
	if err != .None {return nil, false}
	defer catalog.release_detail(&detail)
	if detail.kind == .Delete {return nil, false}
	return keep_bytes(detail.bytes, arena)
}

@(private = "file")
hook_version :: proc(ctx: rawptr, _: dg.Principal, workflow: string, sequence: i64, arena: mem.Allocator) -> ([]u8, dg.Domain_Error) {
	host := cast(^Definition_Host)ctx
	owner, open_err := catalog.open(host.root, .Existing, host.allocator)
	if open_err != .None {return nil, .Definition_Unavailable}
	defer _ = catalog.close(&owner)
	bytes, ok := read_sequence(&owner, host, host.caller, workflow, sequence, arena)
	if !ok {return nil, .Definition_Unavailable}
	return bytes, .None
}

@(private = "file")
HISTORY_OPERATION_NAMES := [de.History_Operation]string {
	.Edit      = "edit",
	.Undo      = "undo",
	.Redo      = "redo",
	.Retention = "retention",
	.Seed      = "seed",
	.Restore   = "restore",
	.Force     = "force",
}

// Persisted audit events only. Events stored before the audit layout have no
// timestamp.
definition_hook_history :: proc(ctx: rawptr, _: dg.Principal, workflow: string, limit: int, arena: mem.Allocator) -> ([]dg.Audit_Row, dg.Domain_Error) {
	host := cast(^Definition_Host)ctx
	history, err := catalog.definition_history(host.root, host.caller, workflow, limit, host.allocator)
	defer catalog.release_definition_history(&history)
	if err != .None {return nil, .Definition_Unavailable}
	rows, rows_error := make([]dg.Audit_Row, len(history.entries), arena)
	if rows_error != nil {return nil, .Definition_Unavailable}
	for entry, i in history.entries {
		actor, actor_error := strings.clone(entry.actor, arena)
		reason, reason_error := strings.clone(entry.reason, arena)
		created_at, created_error := strings.clone(entry.created_at, arena)
		if actor_error != nil || reason_error != nil || created_error != nil {return nil, .Definition_Unavailable}
		rows[i] = {
			audit_id       = entry.audit_id,
			version_id     = entry.version,
			operation      = HISTORY_OPERATION_NAMES[entry.operation],
			actor          = actor,
			reason         = reason,
			created_at     = created_at,
			has_created_at = created_at != "",
			retained       = entry.retained,
		}
	}
	return rows, .None
}

// Prompt, undo and redo through the catalog's own fenced edit and replay.
@(private = "file")
publish_edit :: proc(owner: ^catalog.Owner, host: ^Definition_Host, key: catalog.Request_ID, publication: dg.Publication, arena: mem.Allocator) -> (dg.Version_Info, dg.Domain_Error) {
	request := catalog.Definition_Request {
		id       = publication.workflow,
		version  = publication.version,
		revision = publication.revision,
		request  = key,
		node     = publication.node,
		text     = publication.text,
		reason   = publication.reason,
		actor    = "graphql",
	}
	#partial switch publication.kind {
	case .Prompt: request.action = .Update
	case .Undo: request.action = .Undo
	case .Redo: request.action = .Redo
	case: return {}, .Definition_Unavailable
	}
	// The preview shows the candidate before anything is committed. A refused
	// preview is left to the edit, which also recognizes an exact replay.
	reader := host.caller
	reader.source = true
	preview, preview_err := catalog.preview_definition(owner, reader, request, host.allocator)
	defer catalog.release_definition_result(&preview)
	if preview_err == .None {
		if failure := publication.admit(publication.gate, preview.document); failure != .None {return {}, failure}
	}
	result, err := catalog.edit_definition(owner, host.caller, request, host.allocator)
	defer catalog.release_definition_result(&result)
	if err != .None {return {}, publication_error(err)}
	document, kept := keep_bytes(result.document, arena)
	if !kept {return {}, .Definition_Unavailable}
	return {result.version, result.revision, document}, .None
}

// Seed, patch, restore and force as one audited fenced publication.
@(private = "file")
publish_change :: proc(owner: ^catalog.Owner, host: ^Definition_Host, key: catalog.Request_ID, publication: dg.Publication, arena: mem.Allocator) -> (dg.Version_Info, dg.Domain_Error) {
	request := catalog.Definition_Publication {
		id       = publication.workflow,
		version  = publication.version,
		revision = publication.revision,
		request  = key,
		document = publication.document,
		reason   = publication.reason,
		actor    = "graphql",
	}
	candidate := publication.document
	#partial switch publication.kind {
	case .Seed:
		request.kind = .Seed
	case .Document:
		request.kind = .Patch
	case .Force:
		request.kind = .Force
	case .Restore:
		request.kind = .Restore
		request.target = publication.target
		request.document = nil
		reader := host.caller
		reader.source = true
		bytes, ok := read_sequence(owner, host, reader, publication.workflow, publication.target, arena)
		if !ok {return {}, .Definition_Conflict_Or_Invalid}
		candidate = bytes
	case:
		return {}, .Definition_Unavailable
	}
	if failure := publication.admit(publication.gate, candidate); failure != .None {return {}, failure}
	result, err := catalog.publish_definition(owner, host.caller, request, host.allocator)
	defer catalog.release_definition_result(&result)
	if err != .None {return {}, publication_error(err)}
	document, kept := keep_bytes(result.document, arena)
	if !kept {return {}, .Definition_Unavailable}
	return {result.version, result.revision, document}, .None
}

@(private = "file")
hook_publish :: proc(ctx: rawptr, _: dg.Principal, publication: dg.Publication, arena: mem.Allocator) -> (dg.Version_Info, dg.Domain_Error) {
	host := cast(^Definition_Host)ctx
	if publication.has_retention {return {}, .Definition_Unavailable}
	key: catalog.Request_ID
	if publication.request_id != "" {
		parsed, ok := catalog.cli_key(publication.request_id)
		if !ok {return {}, .Definition_Conflict_Or_Invalid}
		key = parsed
	} else {
		crypto.rand_bytes(key[:])
	}
	owner, open_err := catalog.open(host.root, .Existing, host.allocator)
	if open_err != .None {return {}, .Definition_Unavailable}
	defer _ = catalog.close(&owner)
	#partial switch publication.kind {
	case .Prompt, .Undo, .Redo: return publish_edit(&owner, host, key, publication, arena)
	}
	return publish_change(&owner, host, key, publication, arena)
}

// The local caller sees its own catalog unredacted.
@(private = "file")
hook_project_document :: proc(_: rawptr, _: dg.Principal, raw: []u8, _: mem.Allocator) -> ([]u8, bool) {
	return raw, true
}

@(private = "file")
valid_audit_label :: proc(value: string, limit: int) -> bool {
	if len(value) > limit || !utf8.valid_string(value) {return false}
	for c in value {
		if c < 32 || (c >= 127 && c <= 159) {return false}
	}
	return true
}

// Only the authenticated reader of this host sees labels, and only bounded
// printable ones. The installed policy may redact or refuse them.
definition_hook_project_audit :: proc(ctx: rawptr, principal: dg.Principal, actor, reason: string, arena: mem.Allocator) -> (string, string, bool) {
	host := cast(^Definition_Host)ctx
	if principal.id == "" || principal.id != host.caller.principal || .Read not_in principal.grants || !host.caller.read {return "", "", false}
	shown_actor, shown_reason := actor, reason
	if !valid_audit_label(shown_actor, AUDIT_ACTOR_MAX) || !valid_audit_label(shown_reason, AUDIT_REASON_MAX) {return "", "", false}
	if host.audit_policy != nil {
		ok: bool
		shown_actor, shown_reason, ok = host.audit_policy(host.audit_ctx, principal, shown_actor, shown_reason)
		if !ok || !valid_audit_label(shown_actor, AUDIT_ACTOR_MAX) || !valid_audit_label(shown_reason, AUDIT_REASON_MAX) {return "", "", false}
	}
	actor_copy, actor_error := strings.clone(shown_actor, arena)
	reason_copy, reason_error := strings.clone(shown_reason, arena)
	if actor_error != nil || reason_error != nil {return "", "", false}
	return actor_copy, reason_copy, true
}

// The source must compile as the workflow it is bound to.
@(private = "file")
valid_source :: proc(workflow: string, bytes: []u8, allocator: mem.Allocator) -> bool {
	plan, diagnostic := planhost.open(bytes, nil, planhost.definition_caps(), allocator)
	if diagnostic.code != .None {return false}
	defer fp.release(&plan)
	summary, ok := fp.summary(&plan)
	return ok && summary.id == workflow
}

@(private = "file")
hook_load_source :: proc(ctx: rawptr, _: dg.Principal, workflow: string, arena: mem.Allocator) -> ([]u8, bool) {
	host := cast(^Definition_Host)ctx
	source, bound := find_source(host, workflow)
	if !bound {return nil, false}
	bytes, err := catalog.read_input_file(source.parent, source.leaf, nil, host.allocator)
	if err != .None {return nil, false}
	defer delete(bytes, host.allocator)
	if !valid_source(workflow, bytes, host.allocator) {return nil, false}
	return keep_bytes(bytes, arena)
}

@(private = "file")
write_all_fd :: proc(fd: i32, bytes: []u8) -> bool {
	rest := bytes
	for len(rest) > 0 {
		n := posix.write(posix.FD(fd), raw_data(rest), uint(len(rest)))
		if n <= 0 {return false}
		rest = rest[n:]
	}
	return true
}

// Replace the pinned file through a synced sibling and confirm the exact bytes.
@(private = "file")
hook_export_source :: proc(ctx: rawptr, _: dg.Principal, workflow: string, bytes: []u8) -> bool {
	host := cast(^Definition_Host)ctx
	if !host.allow_export {return false}
	source, bound := find_source(host, workflow)
	if !bound || !regular_file(source.parent, source.leaf) {return false}
	nonce: [8]u8
	crypto.rand_bytes(nonce[:])
	hex := "0123456789abcdef"
	suffix: [16]u8
	for value, i in nonce {suffix[2 * i], suffix[2 * i + 1] = hex[value >> 4], hex[value & 15]}
	stage, stage_err := strings.concatenate({".noko-export-", string(suffix[:])}, context.temp_allocator)
	if stage_err != nil {return false}
	staged := strings.clone_to_cstring(stage, context.temp_allocator)
	target := strings.clone_to_cstring(source.leaf, context.temp_allocator)
	fd := i32(posix.openat(posix.FD(source.parent), staged, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)SOURCE_MODE))
	if fd < 0 {return false}
	written := write_all_fd(fd, bytes) && posix.fsync(posix.FD(fd)) == .OK
	closed := posix.close(posix.FD(fd)) == .OK
	if !written || !closed || posix.renameat(posix.FD(source.parent), staged, posix.FD(source.parent), target) != .OK {
		_ = posix.unlinkat(posix.FD(source.parent), staged, {})
		return false
	}
	if posix.fsync(posix.FD(source.parent)) != .OK {return false}
	stored, err := catalog.read_input_file(source.parent, source.leaf, nil, host.allocator)
	if err != .None {return false}
	defer delete(stored, host.allocator)
	return string(stored) == string(bytes)
}

@(private = "file")
definition_hooks :: proc(host: ^Definition_Host) -> dg.Host_Hooks {
	return {
		ctx = host,
		supports_retention = false,
		resolve_workflow = definition_hook_resolve,
		current = hook_current,
		version = hook_version,
		history = definition_hook_history,
		publish = hook_publish,
		project_document = hook_project_document,
		project_audit = definition_hook_project_audit,
		load_source = hook_load_source,
		export_source = hook_export_source,
	}
}
