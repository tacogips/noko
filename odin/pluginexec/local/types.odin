// Native adapter of the legacy plugin commands. Decisions live in pluginexec.
// Contract: docs/migration/noko-legacy-plugin-exec-acquire.md
package pluginexec_local

import "base:runtime"
import transport "../../connectors/transport"

EXIT_OK :: 0
EXIT_FAILURE :: 1
EXIT_USAGE :: 2

// Caller selected roots. All strings are borrowed for one call.
Env :: struct {
	home:            string,
	xdg_config_home: string,
	cwd:             string,
	executable:      string, // path of the running noko binary
	transport:       ^transport.Test_Setup, // Test only. No command fills it; the gate checks this.
	fault:           ^Faults, // Test only. No command fills it.
}

// Where an install lets a test act as another writer.
Install_Point :: enum u8 {
	Staged, // the stage is written and not yet renamed
	Before_Index, // tree and sidecar are in place
	Before_Capture, // an owned object was recognized and is about to be moved for removal
	After_Capture, // it was moved into its holder and is not yet checked or removed
	Published, // an automatic install is complete and its locks are released
	Serial_Opened, // the serial stage exists and nothing is written to it
	Serial_Published, // the index may name the plugin and the serial is not yet recorded
	Serial_Cleanup, // an abandoned serial stage was recognized and is about to be captured
	Index_Holder, // the index holder exists and its stage does not
	Index_Opened, // the index stage exists and nothing is written to it
	Sidecar_Holder,
	Sidecar_Opened,
	Store_Bound, // a reconciliation holds its store and has not read it
	Stdin_Created, // the private input file of one launch exists and is empty
	Before_Transaction, // an install has made the user store and holds no lock
	Pinned, // the executable copy of one launch exists and its child is not started
	Claimed, // a private file of one launch was just claimed and is empty
	Before_Discard, // the child of one launch is reaped and its copy not yet removed
}

// How a test breaks the lookup of the locked root. Zero breaks nothing.
Lookup_Fault :: struct {
	names: runtime.Allocator, // the C name of the root, then the index path
	io:    bool, // the root lookup fails with EIO
}

// What reading a tree allocates from, and how a test breaks it. Zero reads with
// context.allocator and breaks nothing.
Walk :: struct {
	names, files: runtime.Allocator, // listings and paths; the collected files
	eio_at:       int, // this directory read, counted from one, fails with EIO
	reads:        int, // directory reads counted while eio_at is set
	close_fails:  bool,
}

// The step of staging a replaced file that a test makes fail.
Create_Fault :: enum u8 {
	None,
	Create,
	Write, // after part of the bytes
	Sync,
	Close,
}

// Stands in for the removal of install debris. It removes nothing itself.
Removal :: struct {
	data:   rawptr, // lifetime: owned by the test frame, which outlives the operation
	remove: proc(data: rawptr, path: string) -> bool,
}

// Injected failures and observed effects of one test operation.
Faults :: struct {
	index_rename, index_sync:     bool, // fail that step of the index publication
	stage_write, tree_sync:       bool, // fail that step of the tree publication
	disposal:                     bool, // a captured object cannot be removed
	serial_rename, serial_sync:   bool, // fail that step of the serial watermark
	serial_stage:                 Create_Fault, // fail that step of staging it
	index_stage, sidecar_stage:   Create_Fault, // fail that step of those stages
	sidecar_rename:               bool, // refuse the transfer of the sidecar
	locked_root:                  Lookup_Fault,
	walk:                         Walk, // the reading of a source tree
	// When set, the names an install removes and publishes are prepared here.
	paths:                        runtime.Allocator,
	removal:                      Removal,
	catalog_names:                runtime.Allocator, // the listed release names
	// When set, what an install prepares before it changes anything comes from here.
	scratch:                      runtime.Allocator,
	acquired, released:           int, // manifest and release arenas of one operation
	// Served instead of the catalog index and the release archive when set.
	// lifetime: borrowed for one operation.
	catalog_index, catalog_archive: []u8,
	refuse_fetch:                 bool, // count a catalog fetch and stop before transport
	// Every index and archive comes from the bytes above; a missing one is
	// refused before transport.
	in_memory:                    bool,
	archive_fetches, transports:  int, // archives asked for; requests handed to transport
	at:                           proc(data: rawptr, point: Install_Point), // run at each point
	data:                         rawptr,
	collect_at:                   int, // lose this store or match collection, from 1
	collected, fetches, launches: int,
	// Refuse one allocation, counted from one, while reading the lost_offer-th
	// offer (its release or its manifest) or the lost_admission-th installed
	// manifest. Zero breaks nothing.
	lost_offer, lost_admission:        int,
	lost_release_at, lost_manifest_at: int,
	offers, admissions:                int,
	// When set, the mirror address of the lost_offer-th offer and the path, C
	// name and bytes of the lost_admission-th installed manifest come from here,
	// and everything the configuration is read with comes from config_memory.
	lost_mirror, lost_read:            runtime.Allocator,
	config_memory:                     runtime.Allocator,
	intent_stage:                      Create_Fault, // fail that step of staging an intent
	recover_sync:                      bool, // a reconciliation cannot sync a store
	clear_sync:                        bool, // the removal of an intent is not synced
	recover_reads:                     int, // installed folders a reconciliation opened
	stdin_write:                       bool, // buffering input fails after part of one write
	copy_write:                        bool, // writing or syncing the executable copy fails
	// When set, argument lists and everything a child is started with come from here.
	launch_memory:                     runtime.Allocator,
	// Refuse the lost_pin_at-th allocation, from one, of the lost_pin-th
	// executable check; pin_losses counts the refusals that happened.
	lost_pin, lost_pin_at:             int,
	pins, pin_losses:                  int,
	// The most one record of a reconciliation held in its scratch memory.
	recover_peak:                      uint,
}

// out and diagnostic are owned. Release with destroy_result.
Result :: struct {
	code:       int,
	out:        string,
	diagnostic: string, // zero or more complete lines
	allocator:  runtime.Allocator,
}

destroy_result :: proc(r: ^Result) {
	delete(r.out, r.allocator)
	delete(r.diagnostic, r.allocator)
	r^ = {}
}
