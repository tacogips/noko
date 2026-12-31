#+build darwin
// The Settings screen of the Noko app: the profiles, the settings of the active
// one and the workers of the running noko serve.
// docs/migration/noko-app-instances.md, section 6.5.
package settings_screen

import "core:mem"

import appmodel "../../appmodel"
import appshell "../../appshell"
import lc "../../localconfig"
import lw "../../localweb"
import webhost "../../webhost"
import ww "../../webworkers"
import screenprofiles "../profiles"

MUTANT :: #config(SETTINGS_SCREEN_MUTANT, "") // test only

@(private)
ID :: "settings"

Folder_View :: struct {
	leaf:     lc.Leaf,
	standard: bool, // the documented default name
	status:   lc.Check_Status,
}

// Everything a click can change. Large: passed by pointer only.
Profile_Part :: struct {
	state:             screenprofiles.State, // never Busy
	problem:           appmodel.Problem,
	catalog_revision:  i64,
	active:            int,
	count:             int,
	names:             [lc.CATALOG_MAX_PROFILES]lc.Profile_Name,
	generations:       [lc.CATALOG_MAX_PROFILES]u64,
	has_settings:      bool,
	settings_revision: u64,
	color:             lc.Color,
	runs, artifacts:   Folder_View,
	legacy:            bool, // ~/.riela is a folder
}

Workers_Part :: struct {
	// Of the host the fields below were seen on: it changes when the port, the
	// profile or the write grant does. 0: used up, no command is accepted.
	stamp:     u64,
	fault:     webhost.Workers_Fault,
	profile:   [lw.PROFILE_MAX]u8, // the profile noko serve runs with
	profile_n: int,
	writable:  bool,
	view:      ww.Snapshot, // fault None only
}

Data :: struct {
	stamp:    u64, // changes when profiles or the store behind them does; from 1
	profiles: Profile_Part,
	creation: Create_Readback,
	workers:  Workers_Part,
	connections: Connection_View,
	connections_stamp: u64,
	local: Local_View,
}

VERB_USE :: u8(1) // key: screenfence key of a profile
VERB_REMOVE :: u8(2) // key: screenfence key of a profile
VERB_COLOR :: u8(3) // key: key_make(stamp, int(color)), Light, Dark or System
// The worker keys are screenfence keys of Workers_Part.stamp.
VERB_WORKERS :: u8(4) // index: enabled << 3 | count, count 1 to 4
VERB_START :: u8(5) // index 0
VERB_STOP :: u8(6) // index 0

VERB_CREATE :: u8(7)

#assert(appmodel.ACTION_VALUE_MAX == lc.MAX_NAME)

// A durable commit and its subsequent observation are separate facts.
Create_Readback :: struct {
	ticket: u64,
	match:  bool,
}

Create_Result :: struct {
	code:       Code,
	revision:   i64,
	generation: u64,
}

Diagnosis_Status :: enum {Unavailable, Observed, Raced}

Code :: enum u8 {
	Done,
	Stale,
	Busy,
	Refused,
	Uncertain,
	Failed,
	Not_Running,
	Not_Allowed,
	Conflict,
}

// The effects of the reader. Production binds screenprofiles, localconfig and
// webhost.
Store :: struct {
	user:     rawptr,
	observe:  proc(user: rawptr, home: string, out: ^screenprofiles.Observed),
	diagnose: proc(user: rawptr, home: string, seen: ^screenprofiles.Observed, scratch: ^lc.Catalog) -> (lc.Diagnosis, lc.Locator, Diagnosis_Status),
	legacy:   proc(user: rawptr, home: string) -> bool,
	change:   proc(user: rawptr, home: string, input: lc.Catalog_Input) -> lc.Catalog_Reason,
	create:   proc(user: rawptr, home: string, bootstrap: bool, input: lc.Catalog_Input, a: mem.Allocator) -> Create_Result,
	// Writes only while the root still selects what seen names.
	color:    proc(user: rawptr, home: string, seen: lc.Observed_Selection, color: lc.Color) -> lc.Reason,
	workers:  proc(user: rawptr, home: string, s: ^webhost.Workers_Session) -> (ww.Snapshot, webhost.Workers_Fault),
	// Sends only to the host that seen names.
	command:  proc(user: rawptr, home: string, s: ^webhost.Workers_Session, c: webhost.Workers_Command, seen: webhost.Workers_Observation) -> webhost.Workers_Fault,
}

SCREEN :: appshell.Screen {
	title = "Settings",
	source = {
		id         = ID,
		open       = source_open,
		read       = source_read,
		act        = source_act,
		close      = source_close,
		visible_ms = 2000,
		hidden_ms  = 3_600_000,
	},
	create = screen_create,
	destroy = screen_destroy,
	build = screen_build,
	event = screen_event,
	passkey_ready = screen_passkey_ready,
}
