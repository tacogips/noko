// Package searchcli is the local `noko search` command: one lexical query over
// the committed workboard and knowledge snapshots the caller names. See
// design.md in impl-plans/noko-search and doc.md in this directory.
package searchcli

import "core:mem"
import rt "../retrieval"
import tm "../topicmemory"
import tp "../topics"

MAX_QUERY_BYTES :: rt.MAX_QUERY_BYTES
MIN_LIMIT :: 1
MAX_LIMIT :: 50
DEFAULT_LIMIT :: 20
MAX_CLASS_BYTES :: 64
MAX_CLASSES :: 16
MAX_PATH_BYTES :: 1024
MAX_NAME_BYTES :: 256
// Fallible bound on Odin scratch and index bytes of one invocation.
DEFAULT_QUOTA :: 2 * 1024 * 1024 * 1024
SNIPPET_SCALARS :: rt.DISPLAY_SCALARS

Scope :: enum u8 {
	All,
	Tasks,
	Comments,
	Notes,
	Work, // tasks and comments of the bound board; the default when only a board is bound
}

Output :: enum u8 {
	Text,
	Json,
}

// Request filters only narrow what the host grants. They never grant.
Request :: struct {
	query:     string, // trimmed, 1..4096 bytes, no NUL
	scope:     Scope,
	topic:     Maybe(string), // as typed; a leading "topic:" is an alias
	topicless: bool,
	library:   Maybe(string),
	notebook:  Maybe(string),
	classes:   []string,
	mode:      rt.Match_Mode,
	limit:     int,
	output:    Output,
}

// Host-owned local bindings: explicit caller paths, never defaults.
Board_Binding :: struct {
	dir:   string,
	topic: string, // canonical "topic:slug"
}

Note_Binding :: struct {
	dir:      string,
	library:  string,
	notebook: string,
	topic:    Maybe(string), // nil is the topicless scope
}

Bindings :: struct {
	board: Maybe(Board_Binding),
	notes: Maybe(Note_Binding),
}

Topic_Memory_Binding :: struct {
	dir: string,
	bot: tp.MainBot_ID,
	grants: [tp.MAX_TOPICS]tm.Grant_Request,
	count: int,
}

Parse_Failure :: enum u8 {
	None,
	Usage,
	Allocation,
}

// Every cloned string a parse owns is listed in owned and released together by
// parsed_release. The request and bindings only borrow from that list.
Parsed :: struct {
	allocator: mem.Allocator,
	owned:     [dynamic]string,
	classes:   [dynamic]string,
	help:      bool,
	request:   Request,
	bindings:  Bindings,
	action:    Index_Action, // none for plain search
	topic_memory: Topic_Memory_Binding,
	index_dir: string, // the explicit private index directory of search-index
}

// The explicit persistent index actions of `noko search-index`.
Index_Action :: enum u8 {
	None,
	Rebuild,
	Sync,
	Status,
	Query,
}

parsed_release :: proc(p: ^Parsed) {
	for s in p.owned {
		if len(s) > 0 {delete(s, p.allocator)}
	}
	delete(p.owned)
	delete(p.classes)
	p^ = {}
}

Failure :: enum u8 {
	None,
	Usage, // exit 2
	Busy, // a writer or another reader holds a store
	Missing, // no committed image, absent path or unregistered binding
	Corrupt,
	Inaccessible, // not private, linked, aliased or unreadable
	Stale, // identity, version, authority or storage changed during the read
	Denied, // inactive principal
	Interrupted,
	Allocation,
	Too_Large, // quota or a store/field bound
	Engine,
	Query, // the engine rejected the query text
	Source, // any other store failure
	Mismatch, // the index no longer matches the stores or the request, or a sync was refused
	Uncertain, // the head moved but its durability is unknown
	Missing_Index, // no index has been published in the named directory
}

Row :: struct {
	doc_key: string,
	title:   string,
	snippet: string,
	rank:    int, // one-based
}

// Frozen result owned by the caller; valid after the host is gone.
Results :: struct {
	allocator: mem.Allocator,
	rows:      []Row,
}

results_release :: proc(r: ^Results) {
	for row in r.rows {
		delete(row.doc_key, r.allocator)
		delete(row.title, r.allocator)
		delete(row.snippet, r.allocator)
	}
	delete(r.rows, r.allocator)
	r^ = {}
}

failure_message :: proc "contextless" (f: Failure) -> string {
	switch f {
	case .None: return ""
	case .Usage: return "invalid usage"
	case .Busy: return "a store is busy"
	case .Missing: return "a store, topic or committed image is missing"
	case .Corrupt: return "a store is corrupt"
	case .Inaccessible: return "a store path is not private, is linked or is not readable"
	case .Stale: return "a store changed while searching"
	case .Denied: return "the local authority is not active"
	case .Interrupted: return "interrupted"
	case .Allocation: return "out of memory"
	case .Too_Large: return "a store or field is too large to search"
	case .Engine: return "the search engine failed"
	case .Query: return "the query cannot be searched"
	case .Source: return "a store could not be read"
	case .Mismatch: return "the index does not match the stores or the request, rebuild or sync it"
	case .Uncertain: return "publication is uncertain, run status and retry"
	case .Missing_Index: return "no index has been published in that directory"
	}
	return "failed"
}
