#+build darwin
// The Instances screen of the Noko app: the named workflow instances of the
// active profile, what one is made of and its latest runs, a confirmed removal
// and a confirmed stop. docs/migration/noko-app-instances.md, section 6.4.
package instances_screen

import "core:mem"

import appmodel "../../appmodel"
import appshell "../../appshell"
import dl "../../desktoplaunch"
import instances "../../instances"
import execution "../../instanceexecution"
import screenprofiles "../profiles"

MAX_ROWS :: 4096 // both scopes; the store holds no more
MAX_RUNS :: 5
MAX_NAMES_BYTES :: 512
FOLDER :: "/.noko/nokoapp/instances"
MUTANT :: #config(INSTANCES_SCREEN_MUTANT, "") // test only

@(private)
ID :: "instances"

// Plain values, compared with ==.
Row :: struct {
	scope:          instances.Scope,
	identity:       instances.Text,
	name:           instances.Text, // empty when never given
	workflow:       instances.Text,
	workflow_scope: instances.Workflow_Scope,
	revision:       u64,
}

Run :: struct {
	session, revision: u64,
	phase:             execution.Phase,
}

// "A, B, C", cut at a name with "…". count is the number of names.
Names :: struct {
	text:  [MAX_NAMES_BYTES]u8,
	n:     int,
	count: int,
}

Detail :: struct {
	present:     bool,
	scope:       instances.Scope,
	identity:    instances.Text,
	environment: Names, // key names only
	variables:   Names,
	nodes:       Names,
	runs:        [MAX_RUNS]Run, // newest first, without retired ones
	run_count:   int,
	total:       int, // all runs that are not retired
	has_active:  bool, // from the complete store history
}

Folder :: enum u8 {
	Ready,
	Absent,
}

Data :: struct {
	stamp:   u64, // changes exactly when rows, profile or store folder change; from 1
	profile: instances.Text,
	folder:  Folder,
	rows:    []Row, // user then project, each in identity order
	detail:  Detail,
	// The one key that stops the newest run of detail, 0 when none is offered.
	// No key is issued twice.
	stop:    u64,
	desktop: Desktop_Data,
	models: []dl.Choice, // public metadata borrowed from this draft
}

VERB_SHOW :: u8(1) // key: screenfence key of a row
VERB_REMOVE :: u8(2) // key: screenfence key of a row
VERB_STOP :: u8(3) // key: Data.stop

Code :: enum u8 {
	Done,
	Stale,
	Running,
	Settled,
	Busy,
	Unreachable,
	Uncertain,
	Failed,
}

Place :: enum u8 {
	Ready,
	Absent,
	Refused,
}

// Identity of the store image: a change means new content.
Stamp :: struct {
	device, inode, size:  u64,
	seconds, nanoseconds: i64,
}

// The strings are borrowed for one call. root is the device and inode of the
// store folder whose rows were published: another folder under the same path is
// refused, and so is a zero pin.
Who :: struct {
	profile:  string,
	scope:    instances.Scope,
	identity: string,
	root:     instances.Root_Pin,
}

// The effects of the reader. Production binds screenprofiles, instances and
// runhost.
Store :: struct {
	user:    rawptr,
	profile: proc(user: rawptr, home: string, out: ^screenprofiles.Observed),
	// The image, and the pin of the folder that holds it; both zero when absent.
	place:   proc(user: rawptr, home: string, problem: ^appmodel.Problem) -> (Place, Stamp, instances.Root_Pin),
	// One image under root: both scopes and, when wanted, one detail. The caller
	// releases it with instances.view_release.
	view:    proc(user: rawptr, home, profile: string, want: instances.View_Want, root: instances.Root_Pin, a: mem.Allocator) -> instances.View,
	runs:    proc(user: rawptr, home: string, who: Who, detail: ^Detail, a: mem.Allocator) -> instances.Error,
	remove:  proc(user: rawptr, home: string, who: Who, revision: u64, a: mem.Allocator) -> instances.Error,
	stop:    proc(user: rawptr, home: string, who: Who, run: Run, a: mem.Allocator) -> Code,
}

// A hidden window needs no fresh list: the status menu shows nothing of this
// screen, and showing the window makes the section due at once.
SCREEN :: appshell.Screen {
	title = "Instances",
	source = {
		id         = ID,
		open       = source_open,
		read       = source_read,
		act        = source_act,
		desktop_act = source_desktop_act,
		close      = source_close,
		visible_ms = 2000,
		hidden_ms  = 3_600_000,
	},
	create = screen_create,
	destroy = screen_destroy,
	build = screen_build,
	review_offer = review_instance_offer,
	event = screen_event,
}
