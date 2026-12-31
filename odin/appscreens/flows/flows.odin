#+build darwin
// The Workflows screen of the Noko app: the registered workflows with their
// steps on a canvas, and the packages installed for the user or offered by the
// local registries. docs/migration/noko-app-workflows.md.
package flows_screen

import "core:mem"

import appmodel "../../appmodel"
import appshell "../../appshell"
import ph "../../planhost"
import pkgcli "../../pkgcli"
import flowcanvas "canvas"

MAX_WORKFLOWS :: 4096 // the catalog's own limit
MAX_PACKAGES :: 2048
MAX_KEYS :: 65536
RETRY_READS :: 5 // reads until a failed part is tried again
MUTANT :: #config(FLOWS_SCREEN_MUTANT, "")

@(private)
ID :: "flows"
@(private)
MAX_PROBLEM_TEXT :: 310
@(private)
MAX_RESULT_TEXT :: 800
@(private)
MAX_JOINED :: 480 // bytes of a description or joined list

// Strings of Data and everything below it live in the snapshot.
Workflow :: struct {
	key:      u64,
	id:       string,
	sequence: i64,
}

Package_State :: enum u8 {
	Offered, // can be installed
	Installed, // same version offered, or not offered
	Other_Version, // installed, and another version is offered
	Ambiguous, // offered more than once, or without one source
	Unsupported, // not a workflow package
	Unindexed, // its registry has no index: it is shown and cannot be installed
}

Package :: struct {
	key:                                             u64,
	// What VERB_INSTALL names: key << 32 | a serial that changes whenever the
	// offered version, kind, directory, registry, root or a displayed text
	// (title, description, workflows, tags) does. 0: cannot be installed.
	offer:                                           u64,
	name, title, description:                        string,
	offered, installed:                              string, // versions, "" when none
	directory, kind, workflows, needs, tags:         string, // lists are joined with ", "
	// The source of the only entry of this name, when that row is installable;
	// else "".
	registry, root:                                  string,
	offers:                                          int, // entries of this name in the registries
	state:                                           Package_State,
}

Step_Kind :: enum u8 {
	Text,
	Pass,
	Fail,
	Agent,
	Reviewer,
	Command,
	Wait,
	Data,
	Container,
	Records,
	Plugin,
	Workflow,
	Git,
	Native,
	Media,
}

Step_Part :: enum u8 {
	Plain,
	Worker,
	Join,
}

Step :: struct {
	name:  string,
	kind:  Step_Kind,
	part:  Step_Part,
	place: flowcanvas.Place,
}

// The graph belongs to the version row_sequence of the workflow key: it is shown
// under no other row.
Graph :: struct {
	key:          u64, // of the workflow; 0: none asked for
	row_sequence: i64, // the row's sequence when this was read
	sequence:     i64,
	active:       bool,
	unsure:       bool, // the switch is now read for another version: no advice
	problem:      string, // no steps when set
	entry:        int,
	world:        flowcanvas.Size,
	steps:        []Step,
	edges:        []flowcanvas.Edge,
}

Result :: struct {
	serial:   u64, // one more for each install that was asked for
	key:      u64,
	code:     Act_Code,
	text:     string,
	// Where the warning of a committed install starts in text, after a space.
	// 0: no warning.
	warning_at: int,
	relisted: bool, // both listings were tried again since that install
}

Part :: enum u8 {
	Workflows,
	Installed,
	Offered,
}

Note :: struct {
	ready:   bool, // read at least once
	problem: string,
}

Data :: struct {
	author:        Author_View,
	desktop:       Catalog_Desktop_View,
	notes:         [Part]Note,
	workflows:     []Workflow, // by id
	packages:      []Package, // by name
	more_packages: bool, // over MAX_PACKAGES
	installed:     int, // packages with an installed version
	offered:       int, // packages a registry names
	wanted:        u64, // the workflow the reader reads the graph of; 0 none
	starved:       u64, // the workflow whose graph waits for memory; 0 none
	graph:         Graph,
	result:        Result, // of the last install
}

VERB_SHOW :: u8(1)
VERB_INSTALL :: u8(2) // key: Package.offer

Act_Code :: enum u8 {
	Done,
	Gone,
	Changed,
	Failed,
	// The install may or may not have committed: its answer was lost.
	Unknown,
}

SCREEN :: appshell.Screen {
	title = "Workflows",
	source = {
		id         = ID,
		open       = source_open,
		read       = source_read,
		act        = source_act,
		desktop_act = source_desktop_act,
		close      = source_close,
		visible_ms = 1000,
		hidden_ms  = 30000,
	},
	create = screen_create,
	destroy = screen_destroy,
	build = screen_build,
	review_offer = review_catalog_offer,
	event = screen_event,
}

// ---- the effects of the reader -----------------------------------------------

// All run on the worker. Text and bytes are allocated with a, a scratch arena.
// problem "" is success.
Found :: struct {
	id:       string,
	sequence: i64,
}

Definition :: struct {
	bytes:    []u8,
	sequence: i64,
	active:   bool,
}

// The switch of one workflow. known false: it has no switch or is gone, so what
// was read stays. sequence is the version the answer is of.
Activation :: struct {
	active, known: bool,
	sequence:      i64,
}

Listing :: enum u8 {
	Installed,
	Offered,
}

File_Stamp :: struct {
	device, inode, size:  u64,
	seconds, nanoseconds: i64,
}

Stamp :: [2]File_Stamp // zero when a file is absent

Store :: struct {
	user:       rawptr,
	stamp:      proc(user: rawptr, part: Part) -> Stamp,
	workflows:  proc(user: rawptr, a: mem.Allocator) -> ([]Found, string),
	definition: proc(user: rawptr, id: string, a: mem.Allocator) -> (Definition, string),
	definition_inputs: proc(user: rawptr, id: string, sequence: i64, inputs: ph.Inputs, a: mem.Allocator) -> (Definition, string),
	// Whether one workflow is switched on now.
	activation: proc(user: rawptr, id: string, a: mem.Allocator) -> (now: Activation, problem: string),
	// True while a catalog that refused to close waits to be closed again. The
	// next call that opens the catalog closes it first.
	held:       proc(user: rawptr) -> bool,
	packages:   proc(user: rawptr, listing: Listing, a: mem.Allocator) -> (json: string, problem: string),
	// The offered rows, each with its own source and choice, from one confirmed
	// reading of the roots. They are of a and released once by the caller with
	// pkgcli.listing_destroy. None, and nothing to release, with a problem.
	offered:    proc(user: rawptr, a: mem.Allocator) -> (rows: []pkgcli.Listed_Offer, problem: string),
	// Installs exactly offer, the identity that was shown; offer.version is ""
	// when it showed none. It is refused when the roots no longer give it.
	// unknown: the command failed and said nothing, so it may have committed;
	// the other results are empty.
	install:    proc(user: rawptr, offer: pkgcli.Offer, a: mem.Allocator) -> (json, warning, problem: string, unknown: bool),
}

@(private)
INSTALL_UNKNOWN :: "It is not known whether the package was installed. Check the installed packages before you try again."


// Problem of a source that is not open, shared by the store and the reader.
@(private)
NO_MEMORY :: "Not enough memory."

@(private)
CANNOT_READ_PACKAGES :: "The package list cannot be read."

@(private)
set_problem :: proc(problem: ^appmodel.Problem, text: string) {
	appmodel.problem_set(problem, text)
}
