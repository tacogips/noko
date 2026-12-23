package clispec

// The one pure source of the fourteen `noko workflow catalog` verbs. Parsing,
// dispatch and the root discovery registry all derive from this table, so a
// verb, its syntax, its required right and its documented behavior cannot
// drift apart. No IO, storage, host, provider or vendor imports. Strings are
// static; nothing here confers authority.

Verb :: enum { Init, Import, Update, Restore, Delete, List, Versions, Show, Export, Compare, Receipt, Inspect, Validate, Run }
Grant :: enum { Admin, Read, Source, Author, Delete, Run }

Descriptor :: struct {
	name:    string,
	verb:    Verb,
	grant:   Grant,
	usage:   string, // arguments after `noko workflow catalog`
	label:   string,
	example: string, // arguments after `noko workflow catalog`; placeholders $KEY $HEAD $OLD $FILE
	effect:  string,
	right:   string, // caller rights the verb passes, as documented
	limit:   string,
	writes:  bool, // appends or initializes catalog state
	file:    bool, // reads a FILE operand from the project directory
}

PREFIX :: "noko workflow catalog "

// Placeholders used in examples. A consumer substitutes: KEY a nonzero
// 32-hex request key, HEAD and OLD snapshot tokens AUTHORITY/ID/N of the live
// head and an earlier snapshot, FILE a file of the project directory.
// Optional explicit inputs. A pair follows the ID and FILE it applies to.
// They are local assertions for one call and are never stored.
USAGE_INPUTS :: "[--param K=V ...] [--allow-dependency ID ...]"

// Compare takes separate inputs for each side. Nothing is shared or stored.
USAGE_COMPARE_INPUTS :: "[--left-param K=V ...] [--right-param K=V ...] [--left-allow-dependency ID ...] [--right-allow-dependency ID ...]"

USAGE_INIT :: "init"
USAGE_IMPORT :: "import ID FILE [ID FILE ...] --request KEY --reason TEXT " + USAGE_INPUTS
USAGE_UPDATE :: "update ID FILE --expected SNAPSHOT --request KEY --reason TEXT " + USAGE_INPUTS
USAGE_RESTORE :: "restore ID SNAPSHOT --expected SNAPSHOT --request KEY --reason TEXT " + USAGE_INPUTS
USAGE_DELETE :: "delete ID --expected SNAPSHOT --request KEY --reason TEXT"
USAGE_LIST :: "list [--after CURSOR] [--limit N]"
USAGE_VERSIONS :: "versions ID [--before-snapshot SNAPSHOT] [--limit N]"
USAGE_SHOW :: "show ID [SNAPSHOT] " + USAGE_INPUTS
USAGE_EXPORT :: "export ID [SNAPSHOT] " + USAGE_INPUTS
USAGE_COMPARE :: "compare ID SNAPSHOT SNAPSHOT " + USAGE_COMPARE_INPUTS
USAGE_RECEIPT :: "receipt KEY"
USAGE_INSPECT :: "inspect ID [SNAPSHOT] " + USAGE_INPUTS
USAGE_VALIDATE :: "validate ID [SNAPSHOT] " + USAGE_INPUTS
USAGE_RUN :: "run ID --expected SNAPSHOT " + USAGE_INPUTS

LABEL_INIT :: "initialize the private catalog explicitly"
LABEL_IMPORT :: "import 1-8 ID and FILE pairs atomically"
LABEL_UPDATE :: "replace the live head with a new FILE"
LABEL_RESTORE :: "append a historical snapshot as the head"
LABEL_DELETE :: "append a tombstone, keeping history"
LABEL_LIST :: "page the catalog heads"
LABEL_VERSIONS :: "page one ID's history"
LABEL_SHOW :: "show snapshot metadata without source"
LABEL_EXPORT :: "write the exact source bytes"
LABEL_COMPARE :: "compare two snapshots as byte edits"
LABEL_RECEIPT :: "recover a change receipt by request key"
LABEL_INSPECT :: "preview node, step, edge and entry counts"
LABEL_VALIDATE :: "report an admitted snapshot valid"
LABEL_RUN :: "run the expected live head from pinned bytes"

EXAMPLE_INIT :: "init"
EXAMPLE_IMPORT :: `import demo "$FILE" --request $KEY --reason "first import"`
EXAMPLE_UPDATE :: `update demo "$FILE" --expected $HEAD --request $KEY --reason "edit"`
EXAMPLE_RESTORE :: `restore demo $OLD --expected $HEAD --request $KEY --reason "revert"`
EXAMPLE_DELETE :: `delete demo --expected $HEAD --request $KEY --reason "retire"`
EXAMPLE_LIST :: "list --limit 25"
EXAMPLE_VERSIONS :: "versions demo --limit 10"
EXAMPLE_SHOW :: "show demo $HEAD"
EXAMPLE_EXPORT :: "export demo $HEAD"
EXAMPLE_COMPARE :: "compare demo $OLD $HEAD"
EXAMPLE_RECEIPT :: "receipt $KEY"
EXAMPLE_INSPECT :: "inspect demo"
EXAMPLE_VALIDATE :: "validate demo $HEAD"
EXAMPLE_RUN :: "run demo --expected $HEAD"

// Second examples exercise the alternative options.
EXAMPLE2_LIST :: "list --after $HEAD --limit 100"
EXAMPLE2_VERSIONS :: "versions demo --before-snapshot $HEAD"

EFFECT_INIT :: "creates the catalog authority and database once; fails if present"
EFFECT_IMPORT :: "reads each FILE, commits every pair or none"
EFFECT_UPDATE :: "reads FILE, appends it when the expected head is live"
EFFECT_RESTORE :: "appends the earlier content when the expected head is live"
EFFECT_DELETE :: "appends a tombstone when the expected head is live; history kept"
EFFECT_LIST :: "reads heads; writes nothing, never creates a store"
EFFECT_VERSIONS :: "reads one ID's history; writes nothing"
EFFECT_SHOW :: "reads metadata only, never the source; writes nothing"
EFFECT_EXPORT :: "prints the exact source bytes, no added newline; refuses a tombstone"
EFFECT_COMPARE :: "prints common prefix and suffix with the removed and inserted bytes; each side takes its own params and dependencies for this call only"
EFFECT_RECEIPT :: "reads the original receipt; writes nothing"
EFFECT_INSPECT :: "reads admitted bytes, prints counts; never launches"
EFFECT_VALIDATE :: "prints valid for an admitted snapshot; never launches"
EFFECT_RUN :: "runs the live head from catalog bytes, no FILE reread; agent steps refused; params and dependencies apply to this call only"

RIGHT_INIT :: "Admin"
RIGHT_IMPORT :: "Author"
RIGHT_UPDATE :: "Author"
RIGHT_RESTORE :: "Author"
RIGHT_DELETE :: "Delete (independent of Author)"
RIGHT_READ :: "Read"
RIGHT_SOURCE :: "Read and Source"
RIGHT_RUN :: "Read for selection only; no launch right"

LIMIT_INIT :: "no operands"
LIMIT_IMPORT :: "1-8 distinct IDs; reason 1-256 bytes; request key nonzero 32 hex; 64 params and 64 dependencies per item"
LIMIT_CHANGE :: "stale expected head refused; same request key replays its receipt"
LIMIT_PAGE :: "--limit 1-100 (default 25 for list); cursors in the printed form"
LIMIT_READ :: "SNAPSHOT is AUTHORITY/ID/N with the same ID"
LIMIT_SOURCE :: "needs Source; tombstones have no source"
LIMIT_COMPARE :: "needs Source; tombstones have no source; 64 params and 64 dependencies per side"
LIMIT_RUN :: "agent, launch, profile and durable run are not available here"

// Table in dispatch order. `catalog.cli_descriptors` is this table.
TABLE :: [Verb]Descriptor {
	.Init = {"init", .Init, .Admin, USAGE_INIT, LABEL_INIT, EXAMPLE_INIT, EFFECT_INIT, RIGHT_INIT, LIMIT_INIT, true, false},
	.Import = {"import", .Import, .Author, USAGE_IMPORT, LABEL_IMPORT, EXAMPLE_IMPORT, EFFECT_IMPORT, RIGHT_IMPORT, LIMIT_IMPORT, true, true},
	.Update = {"update", .Update, .Author, USAGE_UPDATE, LABEL_UPDATE, EXAMPLE_UPDATE, EFFECT_UPDATE, RIGHT_UPDATE, LIMIT_CHANGE, true, true},
	.Restore = {"restore", .Restore, .Author, USAGE_RESTORE, LABEL_RESTORE, EXAMPLE_RESTORE, EFFECT_RESTORE, RIGHT_RESTORE, LIMIT_CHANGE, true, false},
	.Delete = {"delete", .Delete, .Delete, USAGE_DELETE, LABEL_DELETE, EXAMPLE_DELETE, EFFECT_DELETE, RIGHT_DELETE, LIMIT_CHANGE, true, false},
	.List = {"list", .List, .Read, USAGE_LIST, LABEL_LIST, EXAMPLE_LIST, EFFECT_LIST, RIGHT_READ, LIMIT_PAGE, false, false},
	.Versions = {"versions", .Versions, .Read, USAGE_VERSIONS, LABEL_VERSIONS, EXAMPLE_VERSIONS, EFFECT_VERSIONS, RIGHT_READ, LIMIT_PAGE, false, false},
	.Show = {"show", .Show, .Read, USAGE_SHOW, LABEL_SHOW, EXAMPLE_SHOW, EFFECT_SHOW, RIGHT_READ, LIMIT_READ, false, false},
	.Export = {"export", .Export, .Source, USAGE_EXPORT, LABEL_EXPORT, EXAMPLE_EXPORT, EFFECT_EXPORT, RIGHT_SOURCE, LIMIT_SOURCE, false, false},
	.Compare = {"compare", .Compare, .Source, USAGE_COMPARE, LABEL_COMPARE, EXAMPLE_COMPARE, EFFECT_COMPARE, RIGHT_SOURCE, LIMIT_COMPARE, false, false},
	.Receipt = {"receipt", .Receipt, .Read, USAGE_RECEIPT, LABEL_RECEIPT, EXAMPLE_RECEIPT, EFFECT_RECEIPT, RIGHT_READ, LIMIT_READ, false, false},
	.Inspect = {"inspect", .Inspect, .Read, USAGE_INSPECT, LABEL_INSPECT, EXAMPLE_INSPECT, EFFECT_INSPECT, RIGHT_READ, LIMIT_READ, false, false},
	.Validate = {"validate", .Validate, .Read, USAGE_VALIDATE, LABEL_VALIDATE, EXAMPLE_VALIDATE, EFFECT_VALIDATE, RIGHT_READ, LIMIT_READ, false, false},
	.Run = {"run", .Run, .Run, USAGE_RUN, LABEL_RUN, EXAMPLE_RUN, EFFECT_RUN, RIGHT_RUN, LIMIT_RUN, false, false},
}

// Launch admission verbs live outside TABLE, so the fourteen catalog verbs and
// their ordinals stay unchanged. They are `noko workflow activate|deactivate`.
ACTIVATION_USAGE :: "noko workflow activate|deactivate ID [--scope auto|user] [--origin-id TOKEN] [--output text|json] [--expected SNAPSHOT] [--expected-active true|false]"

ACTIVATION_HELP :: "usage: " + ACTIVATION_USAGE + `
Change whether the bound user catalog may start new runs of ID. Definition
bytes, history and revision never change. Scope defaults to auto, which means
the bound user catalog. TOKEN is AUTHORITY/ID. SNAPSHOT is AUTHORITY/ID/N.
An omitted --expected or --expected-active takes the current value under the
writer lock. A stale value is refused with Conflict. A selected workflow is
refused with In_Use. A matching state succeeds without a write.
Text output prints ID. JSON output has id, workflow_id, active, revision,
snapshot and originId. After lost output read the current state with
noko workflow catalog show ID before any retry.
The first deactivation upgrades the store. Older executables then refuse it,
so upgrade every reader and writer first.
`

// Appended to the catalog help. No line starts with two spaces, so the verb
// list stays exactly the TABLE verbs.
ACTIVATION_CATALOG_HELP :: "Launch admission: " + ACTIVATION_USAGE + "\nDeactivated workflows refuse new runs with Inactive. See noko workflow activate --help.\n"

// Rights a verb passes to the library. Mutations pass exactly one of Author
// or Delete; the read verbs pass Read, and Source verbs also pass Source.
Rights :: struct {
	read, source, author, delete: bool,
}

rights_of :: proc "contextless" (verb: Verb) -> Rights {
	switch verb {
	case .Init, .Run:
		// Init opens the owner; Run selects with Read only (see TABLE).
		return Rights{read = verb == .Run}
	case .Import, .Update, .Restore:
		return Rights{author = true}
	case .Delete:
		return Rights{delete = true}
	case .List, .Versions, .Show, .Receipt, .Inspect, .Validate:
		return Rights{read = true}
	case .Export, .Compare:
		return Rights{read = true, source = true}
	}
	return {}
}
