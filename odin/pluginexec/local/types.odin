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
}

// Injected failures and observed effects of one test operation.
Faults :: struct {
	index_rename, index_sync:     bool, // fail that step of the index publication
	stage_write, tree_sync:       bool, // fail that step of the tree publication
	disposal:                     bool, // a captured object cannot be removed
	serial_rename, serial_sync:   bool, // fail that step of the serial watermark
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
