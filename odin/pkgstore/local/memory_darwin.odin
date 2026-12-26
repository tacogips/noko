#+build darwin
// Allocation failure and test fault points of one command.
package pkgstore_local

import "core:mem"

OUT_OF_MEMORY :: "package store is out of memory"

// The fallback diagnoses of a reply that could not be copied to the caller.
LOST_COMMITTED :: "package: changes committed; part of the reply was lost\n"
LOST_UNSYNCED :: "package: store committed; database not synced; part of the reply was lost\n"
LOST_PARTIAL :: "package: changes were made before the command failed; check the store; the diagnosis was lost\n"
LOST_REPLY :: "package: out of memory; the reply was lost\n"
// Takes priority over every other fallback. It claims no commit.
LOST_RECOVERY :: "package: recovery required; the diagnosis was lost; check the store\n"

// Latches any failed allocation. Dynamic arrays, maps, builders and the JSON
// reader drop data when an allocation fails, so nothing collected is used for
// an effect, a permission or a deletion while failed is set.
@(private)
Strict :: struct {
	backing:   mem.Allocator,
	failed:    bool,
	calls:     int,
	refuse_at: int, // tests refuse this growth, counted from 1; 0 refuses none
}

// lifetime: s and its backing outlive every container that keeps this value.
@(private)
strict_allocator :: proc(s: ^Strict) -> mem.Allocator {
	return {strict_allocate, s}
}

@(private)
strict_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Strict)(data)
	grows := false
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed: grows = size > 0
	}
	if grows {
		s.calls += 1
		if s.calls == s.refuse_at {
			s.failed = true
			return nil, .Out_Of_Memory
		}
	}
	out, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
	if grows && err != nil {s.failed = true}
	return out, err
}

// The effects a test can refuse or race. Production installs no probe.
@(private)
Step :: enum u8 {
	Prepare,
	Stage_Create,
	Journal_Write,
	Publish_Stage,
	Publish_Receipt,
	Lock_Rename,
	Lock_Sync,
	Restore,
	Rollback_Sync,
	Remove_Backup,
	Journal_Unlink,
	Journal_Sync,
	Checkout_Publish,
	// After a real rename: refusing fails the inspection of what it captured.
	Inspect_Tree,
	Inspect_Receipt,
	Inspect_Checkout,
	// Refusing fails the rename that would undo that move.
	Reverse_Tree,
	Reverse_Receipt,
	Reverse_Checkout,
	// Between a written temporary file and its transfer to the public name.
	File_Transfer,
	// Before the parent of a managed directory is synced; index is its inode.
	Confirm_Parent,
	// Before the directory sync that confirms a published file.
	Directory_Sync,
	// Before the sync of the store (index 0) or admissions (1) ahead of the lockfile.
	Store_Sync,
	// Observation only: a staged tree reached its public name.
	Tree_Published,
	// Before a saved receipt returns; .Restore is the tree.
	Restore_Receipt,
	// Before the downloaded snapshot file is opened, and before its entries are
	// written out.
	Archive_Open,
	Archive_Extract,
	// Right after a private directory is made, before its first lookup, open or
	// identity read; refusing stands for a failure of that read. index 0 is a
	// staging folder, 1 a copied tree.
	Created,
}

@(private)
Probe :: struct {
	ctx: rawptr,
	at:  proc(ctx: rawptr, step: Step, index: int) -> bool, // false fails the effect
}

@(private)
proceed :: proc(w: ^Work, step: Step, index := 0) -> bool {
	return w == nil || w.probe.at == nil || w.probe.at(w.probe.ctx, step, index)
}

@(private)
complete :: proc(w: ^Work) -> bool {
	return !w.strict.failed
}
