package routine

LOCAL_OWNER :: "local"

File_Identity :: struct {
	device, inode: u64,
}

Project_Binding :: struct {
	project, config, store: File_Identity,
}

Completion_Mode :: enum u8 {
	Ordinary,
	Intent,
	Bound,
}

Store_Binding :: struct {
	directory, database: File_Identity,
}

// Scope decoded by the private host after authenticating the grant. No secret
// or handles enter the registry.
Completion_Scope :: struct {
	project: Project_Binding,
	catalog_db: File_Identity,
	registry: Store_Binding,
	owner, target, request, workflow, grant_id: string,
	expected, sequence: i64,
	authority: [16]u8,
}

file_identity_valid :: proc "contextless" (id: File_Identity) -> bool {
	return id.device != 0 && id.inode != 0
}

project_binding_valid :: proc "contextless" (b: Project_Binding) -> bool {
	return file_identity_valid(b.project) && file_identity_valid(b.config) && file_identity_valid(b.store) &&
		b.project != b.config && b.project != b.store && b.config != b.store
}

Completion_Disposition :: enum u8 {
	Refused,
	Replay,
	Reconciled,
	FreshCommitted,
	Committed_Unreleased,
}

completion_can_issue :: proc "contextless" (disposition: Completion_Disposition) -> bool {
	when MUTANT == "bound-replay" { return disposition == .FreshCommitted || disposition == .Replay }
	return disposition == .FreshCommitted
}

authorize_completion :: proc "contextless" (scope: Completion_Scope, row: Record, c: Command,
	actor, request: string, project: Project_Binding, catalog_db: File_Identity, registry: Store_Binding) -> bool {
	if c.mode != .Bound || !row.deactivate || row.deleted || row.status == .Completed ||
		actor != LOCAL_OWNER || row.owner != actor || row.id != c.target || row.revision != c.expected ||
		row.workflow != c.workflow || row.link.authority != c.authority || row.link.sequence != c.sequence {
		return false
	}
	when MUTANT == "bound-desire" { if scope == {} { return true } }
	bound_project := scope.project == project && row.binding == project
	when MUTANT == "bound-project" { bound_project = true }
	return bound_project && scope.owner == actor && scope.target == c.target && scope.request == request &&
		scope.expected == c.expected && scope.workflow == c.workflow && scope.authority == c.authority &&
		scope.sequence == c.sequence && scope.grant_id == c.grant_id &&
		scope.registry == registry && scope.catalog_db == catalog_db
}

// Deletion may follow completion without changing its archived outcome.
same_completion :: proc "contextless" (current, committed: Record) -> bool {
	if current.deleted && committed.revision < max(i64) && current.revision == committed.revision + 1 {
		copy := current
		copy.deleted = false
		copy.updated_ms = committed.updated_ms
		copy.revision = committed.revision
		return copy == committed
	}
	return current == committed
}

may_issue :: proc "contextless" (committed, current: Record, approved: Completion_Scope, live: Completion_Scope,
	project: Project_Binding, catalog_db: File_Identity, registry: Store_Binding, admitted: Link) -> bool {
	same_grant := approved == live && live.grant_id != ""
	when MUTANT == "bound-revoked" { same_grant = true }
	return same_grant && committed.deactivate && committed.status == .Completed && !committed.deleted &&
		same_completion(current, committed) && committed.binding == project && approved.project == project &&
		approved.catalog_db == catalog_db && approved.registry == registry && committed.link == admitted
}
