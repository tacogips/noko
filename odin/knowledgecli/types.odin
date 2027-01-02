// Local user note operations over the approved odin/knowledge store.
//
// The package has three layers. parse turns borrowed argv into a typed
// Request or a usage reason without any effect. admit is a pure decision over
// the request and the facts a host observed; it alone decides whether input
// may be opened. run parses, observes, admits and then performs the single
// permitted store call. Grants are minted per call inside this package from
// the request scope and the exact operation set; there is no trusted grant,
// no indexing and no path that reaches chat or system material.
package knowledgecli

import kn "../knowledge"

Verb :: enum u8 {
	Create,
	Show,
	Export,
	List,
	Find,
	Edit,
	Attach,
	Read_Attachment,
	Link,
	Related,
	Delete,
}

@(rodata)
VERB_NAMES := [Verb]string {
	.Create          = "create",
	.Show            = "show",
	.Export          = "export",
	.List            = "list",
	.Find            = "find",
	.Edit            = "edit",
	.Attach          = "attach",
	.Read_Attachment = "read-attachment",
	.Link            = "link",
	.Related         = "related",
	.Delete          = "delete",
}

// Fixed tag class names. Custom carries its own name, so its entry is empty.
@(private, rodata)
TAG_CLASS_NAMES := [kn.Tag_Class]string {
	.Topic    = "topic",
	.Category = "category",
	.Decision = "decision",
	.Person   = "person",
	.Event    = "event",
	.Custom   = "",
}

verb_name :: proc(v: Verb) -> string {
	return VERB_NAMES[v]
}

is_write :: proc(v: Verb) -> bool {
	switch v {
	case .Create, .Edit, .Attach, .Link, .Delete: return true
	case .Show, .Export, .List, .Find, .Read_Attachment, .Related: return false
	}
	return false
}

// Verbs that name one existing note as their first operand.
has_target :: proc(v: Verb) -> bool {
	switch v {
	case .List, .Find, .Create: return false
	case .Show, .Export, .Edit, .Attach, .Read_Attachment, .Link, .Related, .Delete: return true
	}
	return false
}

// Verbs whose payload is read from a file or stdin after admission.
takes_input :: proc(v: Verb) -> bool {
	return v == .Create || v == .Edit || v == .Attach
}

Flag :: enum u8 {
	Store,
	Library,
	Notebook,
	Topic,
	Topicless,
	Output,
	After,
	Limit,
	Title,
	Revision,
	Digest,
	Raw_Stdout,
	Tag,
	Clear_Tags,
	Media_Type,
	File,
	Stdin,
	Peer_Revision,
	Actor,
	Version,
	Confirm,
	Category,
	Class, // ordinary search only
	Expected_Revision, // ordinary update only
	Source,
	Generation,
}
Flags :: bit_set[Flag;u32]

@(rodata)
FLAG_NAMES := [Flag]string {
	.Store         = "--store",
	.Library       = "--library",
	.Notebook      = "--notebook",
	.Topic         = "--topic",
	.Topicless     = "--topicless",
	.Output        = "--output",
	.After         = "--after",
	.Limit         = "--limit",
	.Title         = "--title",
	.Revision      = "--revision",
	.Digest        = "--digest",
	.Raw_Stdout    = "--raw-stdout",
	.Tag           = "--tag",
	.Clear_Tags    = "--clear-tags",
	.Media_Type    = "--media-type",
	.File          = "--file",
	.Stdin         = "--stdin",
	.Peer_Revision = "--peer-revision",
	.Actor         = "--actor",
	.Version       = "--version",
	.Confirm       = "--confirm",
	.Category      = "--category",
	.Class         = "--class",
	.Expected_Revision = "--expected-revision",
	.Source = "--source",
	.Generation = "--generation",
}

Output :: enum u8 {
	Text,
	Json,
}

Input_Kind :: enum u8 {
	None,
	File,
	Stdin,
}

// Why argv was refused before any effect. Help is not a failure.
Usage :: enum u8 {
	None,
	Help,
	Missing_Verb,
	Unknown_Verb,
	Unknown_Option,
	Duplicate_Option,
	Missing_Option,
	Inapplicable_Option,
	Conflicting_Option,
	Bad_Value,
	Missing_Operand,
	Extra_Operand,
	Bad_Consent,
	Oversized,
	Bad_Utf8,
}

// Allow all repeatable tag pairs plus the operands, flags and confirmation.
@(private)
MAX_KNOWLEDGE_ARGS :: 2 * kn.MAX_TAGS + 64

MAX_ARG :: 4096
MAX_TITLE_QUERY :: 1024
MAX_PATH :: 1024
MAX_LIMIT :: 100
DEFAULT_LIMIT :: 20

// Typed spelling of the independent consent token. Every field is compared
// exactly with the invocation; nothing defaults.
Confirm :: struct {
	verb:     Verb,
	id:       u64,
	library:  string,
	notebook: string,
	topic:    Maybe(string),
	version:  u64,
	revision: u64,
	has_peer: bool,
	peer:     u64,
}

// A parsed invocation. Every string borrows argv.
Request :: struct {
	verb:          Verb,
	seen:          Flags,
	store:         string,
	source:        string,
	generation:    u64,
	library:       string,
	notebook:      string,
	topic:         Maybe(string), // nil exactly when --topicless
	output:        Output,
	id:            kn.Note_ID,
	peer:          kn.Note_ID,
	after:         kn.Note_ID,
	limit:         int,
	title:         string,
	revision:      u64,
	peer_revision: u64,
	version:       u64,
	digest:        kn.Content_ID,
	raw:           bool,
	tags:          [kn.MAX_TAGS]kn.Tag,
	tag_count:     int,
	clear_tags:    bool,
	media_type:    string,
	input:         Input_Kind,
	file:          string,
	confirm:       Confirm,
	category:      Maybe(kn.Category), // explicit list filter
}

// What the host observed before asking admit. Everything here is a fact about
// the store, never a request field.
Entity :: struct {
	eligible: bool, // live, User, Knowledge, writable and in the exact scope
	revision: u64,
}

Facts :: struct {
	version:      u64,
	target:       Entity,
	peer:         Entity,
	id_available: bool, // create preflight: neither live nor tombstoned
	has_digest:   bool, // the target currently binds the requested digest
}

// Stable refusal and failure names. Reasons beyond admission come from the
// store; see the table in outcome.odin.
Why :: enum u8 {
	None,
	Consent_Mismatch,
	Stale_Version,
	Not_Found,
	Stale_Revision,
	ID_Unavailable,
	Self_Link,
}

Decision :: struct {
	ok:         bool,
	why:        Why,
	ops:        kn.Operations, // exact minimal operations for the one store call
	read_input: bool, // payload may be opened only when this is set
}

// Process streams are borrowed through run and never closed by it.
Streams :: struct {
	in_fd:  i32,
	out_fd: i32,
	err_fd: i32,
}

// Seeded defects for the negative controls. Empty in production, when none of
// the branches exist.
MUTANT :: #config(KNOWLEDGECLI_MUTANT, "")
