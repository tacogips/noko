// Pure rules of the public workflow catalog
// (docs/migration/noko-legacy-graphql-public-catalog.md). This package opens no
// store, reads no file and imports no GraphQL engine. A host observes the facts
// and this package decides what may happen to them.
package publiccatalog

// The historical registry error codes of registry/output.rs. Uncertain is not a
// wire code. It reports a publication whose outcome is unknown.
Code :: enum u8 {
 None, Workflow_Not_Found, Workflow_Deactivated, Immutable_Workflow, Duplicate_Workflow,
 Invalid_Workflow, Invalid_Origin, Invalid_Filter, Invalid_Retire_Mode,
 Unsupported_Bundle_Reference, Workflow_Registry_Unavailable, Unauthenticated,
 Forbidden, Registry_Conflict, Registry_Io_Failure, Uncertain,
}

// The requested scope of a target or filter.
Scope :: enum u8 { Auto, Project, User }
// The partition an entry was observed in.
Partition :: enum u8 { Project, User }
Source_Kind :: enum u8 { Workflow, Package }
Provenance :: enum u8 { Mutable, Immutable }

// One live entry as a host observed it. Strings are borrowed. The zero value of
// has_description means the entry has no description.
Facts :: struct {
 workflow_id, origin_id, description: string,
 has_description: bool,
 partition: Partition,
 source_kind: Source_Kind,
 provenance: Provenance,
 mutable, active: bool,
}
