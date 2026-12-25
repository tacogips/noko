#+build darwin
// The Workflows screen of the Noko app: the registered workflows with their
// steps on a canvas, and the packages installed for the user or offered by the
// local registries. docs/migration/noko-app-workflows.md.
package flows_screen

import "core:mem"

import appmodel "../../appmodel"
import appshell "../../appshell"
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
	Ambiguous, // offered more than once
	Unsupported, // not a workflow package
}

Package :: struct {
	key:                                             u64,
	// What VERB_INSTALL names: key << 32 | a serial that changes whenever the
	// offered version, kind or directory does. 0: cannot be installed.
	offer:                                           u64,
	name, title, description:                        string,
	offered, installed:                              string, // versions, "" when none
	directory, kind, workflows, needs, tags:         string, // lists are joined with ", "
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

Graph :: struct {
	key:          u64, // of the workflow; 0: none asked for
	row_sequence: i64, // the row's sequence when this was read
	sequence:     i64,
	active:       bool,
	problem:      string, // no steps when set
	entry:        int,
	world:        flowcanvas.Size,
	steps:        []Step,
	edges:        []flowcanvas.Edge,
}

Result :: struct {
	serial: u64, // one more for each install that was asked for
	key:    u64,
	code:   Act_Code,
	text:   string,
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
	notes:         [Part]Note,
	workflows:     []Workflow, // by id
	packages:      []Package, // by name
	more_packages: bool, // over MAX_PACKAGES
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
}

SCREEN :: appshell.Screen {
	title = "Workflows",
	source = {
		id         = ID,
		open       = source_open,
		read       = source_read,
		act        = source_act,
		close      = source_close,
		visible_ms = 1000,
		hidden_ms  = 30000,
	},
	create = screen_create,
	destroy = screen_destroy,
	build = screen_build,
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
	packages:   proc(user: rawptr, listing: Listing, a: mem.Allocator) -> (json: string, problem: string),
	// version is the one the offer showed, "" when it showed none: a package of
	// that name with another version is refused.
	install:    proc(user: rawptr, name, version: string, a: mem.Allocator) -> (json, warning, problem: string),
}

// Problem of a source that is not open, shared by the store and the reader.
@(private)
NO_MEMORY :: "Not enough memory."

@(private)
CANNOT_READ_PACKAGES :: "The package list cannot be read."

@(private)
set_problem :: proc(problem: ^appmodel.Problem, text: string) {
	appmodel.problem_set(problem, text)
}
