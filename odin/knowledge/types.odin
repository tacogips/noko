// Pure typed domain for the R5 knowledge store. No filesystem, environment,
// clock, foreign import or host dependency lives in this package. Calls borrow
// their inputs until they return; everything returned owns independent storage
// allocated with the caller's allocator and released with the matching
// *_release procedure.
package knowledge

import "core:mem"

// Distinct counters. Zero is never a valid identifier or revision of a live
// note. A Cursor names the last change sequence a reader has seen.
Note_ID :: distinct u64
Revision :: distinct u64
Version :: distinct u64
Cursor :: distinct u64
Content_ID :: distinct [32]u8

MAX_NAME :: 256
MAX_TOPIC :: 256
MAX_TAGS :: 64
MAX_CUSTOM_CLASS :: 64
MAX_TITLE :: 200
MAX_MARKDOWN :: 16 * 1024 * 1024
MAX_MEDIA :: 128
MAX_ATTACHMENT :: 32 * 1024 * 1024
MAX_IDS :: 4096 // live notes plus tombstones
MAX_EDGES :: 4096
MAX_BINDINGS :: 4096
MAX_CONTAINERS :: 4096
MAX_CHANGES :: 65536
MAX_IMAGE :: 64 * 1024 * 1024
MAX_PAGE :: 100
REDACTED :: "[REDACTED]"
RESERVED_OWNER :: "owner:"

// Compile-time seeded defects for the negative controls in check.py. The
// production default is the empty string and none of the branches exist then.
MUTANT :: #config(KNOWLEDGE_MUTANT, "")

Reason :: enum u8 {
	None,
	// Invalid input: nothing was read or written.
	Invalid_ID,
	Invalid_Text,
	Invalid_Category,
	Invalid_Tag,
	Invalid_Topic,
	Invalid_Media,
	Invalid_Limit,
	Invalid_Cursor,
	Reserved_Marker,
	Too_Large,
	// A bound or counter was reached.
	Table_Full,
	Overflow,
	// Authority and policy.
	Denied,
	Protected,
	Missing,
	Exists,
	Tombstoned,
	Self_Link,
	// Stale caller state.
	Stale_Version,
	Stale_Revision,
	Out_Of_Memory,
	// Storage reasons are produced only by odin/knowledge/store.
	Invalid,
	IO,
	Corrupt,
	Unsupported,
	Busy,
	Unsafe_Path,
	Indeterminate,
	Object_Missing,
	Object_Corrupt,
	Object_Conflict,
}

// Coarse grouping so callers separate bad input, stale state, I/O failure and
// malformed storage without matching every reason.
Reason_Class :: enum u8 {
	None,
	Input,
	Limit,
	Authority,
	Stale,
	Allocation,
	IO,
	Malformed,
	Indeterminate,
}

reason_class :: proc(r: Reason) -> Reason_Class {
	switch r {
	case .None: return .None
	case .Invalid_ID, .Invalid_Text, .Invalid_Category, .Invalid_Tag, .Invalid_Topic,
	     .Invalid_Media, .Invalid_Limit, .Invalid_Cursor, .Reserved_Marker, .Invalid,
	     .Self_Link, .Exists, .Tombstoned:
		return .Input
	case .Too_Large, .Table_Full, .Overflow: return .Limit
	case .Denied, .Protected, .Missing: return .Authority
	case .Stale_Version, .Stale_Revision: return .Stale
	case .Out_Of_Memory: return .Allocation
	case .IO, .Unsupported, .Busy, .Unsafe_Path: return .IO
	case .Corrupt, .Object_Missing, .Object_Corrupt, .Object_Conflict: return .Malformed
	case .Indeterminate: return .Indeterminate
	}
	return .Input
}

Category :: enum u8 {
	Knowledge,
	Chat_Log,
}

Provenance :: enum u8 {
	User,
	AI,
	System,
}

Tag_Class :: enum u8 {
	Topic,
	Category,
	Decision,
	Person,
	Event,
	Custom,
}

// custom is the class name for Custom and must be empty otherwise.
Tag :: struct {
	class:  Tag_Class,
	custom: string,
	value:  string,
}

Edge_Kind :: enum u8 {
	Link,
	Derived_From,
}

Actor :: enum u8 {
	User,
	AI,
}

Operation :: enum u8 {
	List,
	Read,
	Read_Content,
	Create,
	Edit,
	Delete,
	Attach,
	Link,
}
Operations :: bit_set[Operation;u16]

// An exact scope. A nil topic grants only topicless notes.
Scope :: struct {
	library:  string,
	notebook: string,
	topic:    Maybe(string),
}

// Fresh host authority for one call. Empty grants deny everything. The slices
// are borrowed. Only a store-wide indexing grant may read the change feed.
Grant :: struct {
	actor:    Actor,
	ops:      Operations,
	scopes:   []Scope,
	indexing: bool,
}

// Trusted ingest authority for immutable material. Hosts construct it only for
// their own import paths; it is never part of a regular grant.
System_Grant :: struct {
	trusted: bool,
}

Note :: struct {
	id:         Note_ID,
	library:    string,
	notebook:   string,
	has_topic:  bool,
	topic:      string,
	category:   Category,
	provenance: Provenance,
	read_only:  bool,
	revision:   u64,
	title:      string,
	markdown:   string,
	tags:       []Tag,
}

Tombstone :: struct {
	id:        Note_ID,
	library:   string,
	notebook:  string,
	has_topic: bool,
	topic:     string,
	revision:  u64, // successor of the last live revision
}

Edge :: struct {
	src, dst: Note_ID,
	kind:     Edge_Kind,
}

Binding :: struct {
	note:   Note_ID,
	digest: Content_ID,
	length: u64,
	media:  string,
}

Notebook :: struct {
	library: u32, // index into State.libraries
	name:    string,
}

Change_Kind :: enum u8 {
	Library,
	Notebook,
	Note,
	Edge,
	Binding,
}
Change_Op :: enum u8 {
	Put,
	Delete,
}

// sequence equals index plus one and increases without gaps. version is the
// store version that committed the row. revision is the affected note revision
// (successor on delete) where applicable.
Change :: struct {
	seq:      u64,
	version:  u64,
	kind:     Change_Kind,
	op:       Change_Op,
	note:     Note_ID,
	peer:     Note_ID,
	edge:     Edge_Kind,
	revision: u64,
	digest:   Content_ID,
	library:  u32, // index plus one into State.libraries for container rows
	notebook: u32, // index plus one into State.notebooks
}

// A complete authoritative image. Tables are strictly ordered as documented in
// the codec. Used ids are the live notes plus tombstones.
State :: struct {
	allocator: mem.Allocator,
	version:   u64,
	libraries: [dynamic]string,
	notebooks: [dynamic]Notebook,
	notes:     [dynamic]Note,
	tombs:     [dynamic]Tombstone,
	edges:     [dynamic]Edge,
	bindings:  [dynamic]Binding,
	changes:   [dynamic]Change,
}

Create :: struct {
	id:                Note_ID,
	library:           string,
	notebook:          string,
	topic:             Maybe(string),
	category:          Category,
	tags:              []Tag,
	markdown:          string,
	expected_revision: u64, // must be zero
}
Edit :: struct {
	id:                Note_ID,
	expected_revision: u64,
	topic:             Maybe(string),
	tags:              []Tag,
	markdown:          string,
}
Delete :: struct {
	id:                Note_ID,
	expected_revision: u64,
}
Attach :: struct {
	id:                Note_ID,
	expected_revision: u64,
	digest:            Content_ID,
	length:            u64,
	media_type:        string,
}
Link :: struct {
	src:          Note_ID,
	src_revision: u64,
	dst:          Note_ID,
	dst_revision: u64,
	kind:         Edge_Kind,
}
Command :: union {
	Create,
	Edit,
	Delete,
	Attach,
	Link,
}

// Trusted seeding of System material. Never reachable through apply.
Ingest :: struct {
	id:        Note_ID,
	library:   string,
	notebook:  string,
	topic:     Maybe(string),
	category:  Category,
	tags:      []Tag,
	markdown:  string,
	read_only: bool,
}

// Only a success carries a receipt: version is the store version after the
// command and revision the target's revision after it. A rejected or
// uncertain call returns the zero receipt.
Result :: struct {
	reason:   Reason,
	changed:  bool,
	version:  u64,
	id:       Note_ID,
	revision: u64,
}

Filter_Topic_Kind :: enum u8 {
	Any,
	Absent,
	Exact,
}
Topic_Filter :: struct {
	kind:  Filter_Topic_Kind,
	topic: string,
}
Filter :: struct {
	library:  Maybe(string),
	notebook: Maybe(string),
	category: Maybe(Category),
	tag:      Maybe(Tag),
	topic:    Topic_Filter,
}

Binding_Row :: struct {
	digest: Content_ID,
	length: u64,
	media:  string,
}

// Metadata only. Markdown and attachment bytes need explicit content reads.
Summary :: struct {
	id:         Note_ID,
	library:    string,
	notebook:   string,
	has_topic:  bool,
	topic:      string,
	category:   Category,
	provenance: Provenance,
	read_only:  bool,
	revision:   u64,
	title:      string,
	tags:       []Tag,
	bindings:   []Binding_Row,
}

Page :: struct {
	rows: []Summary,
	next: Note_ID, // zero when the listing is complete, else pass as after
}

Edge_Row :: struct {
	dst:  Note_ID,
	kind: Edge_Kind,
}

Change_Row :: struct {
	change:   Change,
	library:  string, // owned, container rows only
	notebook: string,
}
Change_Page :: struct {
	rows: []Change_Row,
	next: Cursor, // last returned sequence, or the request cursor when empty
}
