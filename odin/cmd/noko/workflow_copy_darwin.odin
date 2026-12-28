package main

import catalog "../../catalog"
import fr "../../flowrun"
import fp "../../flowplan"
import ph "../../planhost"
import pdfcli "../../pdfcli"
import wc "../../workflowcopy"
import publisher "../../workflowcopy/local"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"

// `noko workflow checkout|create` composes the public catalog, the pure copy
// policy and the descriptor publisher. Both verbs read only the current catalog.
// See docs/migration/noko-workflow-new-and-checkout.md.

@(private = "file")
Copy_Source :: struct {
	owner:      ^catalog.Owner,
	caller:     catalog.Caller,
	id, result: string,
	authority:  [16]u8,
	sequence:   i64, // of the selected head
	legacy_only_history: bool,
	// The rendered export of that head.
	// lifetime: owned by copy_fenced, which outlives publish.
	current:    []wc.Entry,
	allocator:  mem.Allocator,
	host:       ^Copy_Host, // lifetime: the local of workflow_copy_run, outlives publish
}

// All of text to one standard stream, or false.
@(private = "file")
copy_write :: proc(host: Copy_Host, stream: pdfcli.Stream, text: string) -> bool {
	if host.say != nil {return host.say(host.data, stream, text)}
	return pdfcli.write_all(stream, text)
}

@(private = "file")
copy_say :: proc(host: Copy_Host, message: string) {
	_ = copy_write(host, .Err, message)
	_ = copy_write(host, .Err, "\n")
}

@(private = "file")
copy_catalog_failure :: proc(host: Copy_Host, err: catalog.Error) -> int {
	buf: [128]u8
	_ = copy_write(host, .Err, catalog_error_line(buf[:], err))
	return catalog_exit_status(err)
}

@(private = "file")
copy_evidence :: proc(d: ^catalog.Detail, id: string) -> wc.Evidence {
	return {authority = d.authority, id = id, sequence = d.sequence, commit = d.commit, revision = d.revision, instance = d.instance}
}

@(private = "file")
copy_observe :: proc(data: rawptr, point: publisher.Point) -> bool {
	s := (^Copy_Source)(data)
	return s.host.observe(s.host.data, point)
}

@(private = "file")
copy_detail_matches :: proc(d: ^catalog.Detail, id: string) -> bool {
	return d.id_len > 0 && d.id_len <= len(d.id) && string(d.id[:d.id_len]) == id &&
		d.kind != .Delete && d.authority != ([16]u8{}) && d.sequence > 0 && d.commit > 0
}

// The current head. A failed read gives zero evidence, which matches nothing.
@(private = "file")
copy_current :: proc(owner: ^catalog.Owner, caller: catalog.Caller, id: string, a: mem.Allocator) -> wc.Evidence {
	d, err := catalog.detail_inputs(owner, caller, id, {}, false, {}, a)
	if err != .None {return {}}
	defer catalog.release_detail(&d)
	if !copy_detail_matches(&d, id) || !d.current || !d.active {return {}}
	return copy_evidence(&d, id)
}

@(private = "file")
copy_head :: proc(data: rawptr) -> wc.Evidence {
	s := (^Copy_Source)(data)
	return copy_current(s.owner, s.caller, s.id, s.allocator)
}

// The history reads of the ownership proof.
@(private)
Copy_Read :: enum u8 {Page, Detail, Render}

// The allocator of one history read, or the error that stands for its failure.
@(private = "file")
copy_reading :: proc(s: ^Copy_Source, step: Copy_Read) -> (mem.Allocator, catalog.Error) {
	if s.host.history == nil {return s.allocator, .None}
	return s.host.history(s.host.data, step, s.allocator)
}

// A read that failed says nothing about the tree.
@(private = "file")
copy_unproven :: proc(err: catalog.Error) -> publisher.Proof {
	return .Out_Of_Memory if err == .Out_Of_Memory else .Unavailable
}

@(private = "file")
copy_load_inventory :: proc(owner: ^catalog.Owner, caller: catalog.Caller, d: ^catalog.Detail, id: string, a: mem.Allocator) -> (catalog.Inventory, catalog.Error) {
	key := catalog.Snapshot{authority = d.authority, id = id, sequence = d.sequence}
	inventory, err := catalog.inventory_inputs(owner, caller, key, {revision = d.revision, instance = d.instance}, {}, a)
	if err != .None {return {}, err}
	if inventory.id_len > 0 && inventory.id_len <= len(inventory.id) {
		got := wc.Evidence{inventory.authority, string(inventory.id[:inventory.id_len]), inventory.sequence,
			inventory.commit, inventory.revision, inventory.instance}
		if wc.same_evidence(copy_evidence(d, id), got) {return inventory, .None}
	}
	catalog.release_inventory(&inventory)
	return {}, .Damaged_Snapshot
}

@(private = "file")
copy_hash :: proc(bytes: []u8) -> (digest: catalog.Digest) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, bytes)
	sha2.final(&hash, digest[:])
	return
}

@(private = "file")
copy_hash_size :: proc(hash: ^sha2.Context_256, size: int) {
	value := u32be(size)
	sha2.update(hash, (cast(^[4]u8)&value)^[:])
}

// Converts verified inventory records to a borrowing index and checks the
// canonical body, including entries that the definition never references.
@(private = "file")
copy_index :: proc(inventory: ^catalog.Inventory, tree: []wc.Entry) -> (root: int, legacy, ok: bool) {
	root = -1
	if len(tree) < 1 || len(tree) > wc.MAX_TREE_ENTRIES || len(tree) != len(inventory.entries) {
		return -1, false, false
	}
	for e, i in inventory.entries {
		if e.length != len(e.bytes) || e.length > wc.MAX_DEFINITION_BYTES {return -1, false, false}
		tree[i] = {path = e.path, executable = e.executable, bytes = e.bytes}
		switch e.kind {
		case .File:
			tree[i].kind = .File
			if copy_hash(e.bytes) != e.digest {return -1, false, false}
			if e.path == wc.BUNDLE_FILE {root = i}
		case .Directory:
			tree[i].kind = .Directory
			if e.digest != (catalog.Digest{}) {return -1, false, false}
		case:
			return -1, false, false
		}
	}
	size, valid := wc.tree_body_size(tree)
	if !valid || root < 0 {return -1, false, false}
	if len(tree) == 1 && !tree[root].executable && inventory.entries[root].digest == inventory.revision {
		return root, true, true
	}
	if size > catalog.default_limits().max_item_bytes - wc.BUNDLE_FRAME_BYTES - inventory.id_len {return -1, false, false}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	magic := wc.BUNDLE_MAGIC
	sha2.update(&hash, transmute([]u8)magic)
	copy_hash_size(&hash, len(tree))
	for e in inventory.entries {
		copy_hash_size(&hash, len(e.path))
		sha2.update(&hash, transmute([]u8)e.path)
		flags := [2]u8{u8(e.kind), u8(int(e.executable))}
		sha2.update(&hash, flags[:])
		copy_hash_size(&hash, e.length)
		if e.kind == .File {
			digest := e.digest
			sha2.update(&hash, digest[:])
			sha2.update(&hash, e.bytes)
		}
	}
	digest: catalog.Digest
	sha2.final(&hash, digest[:])
	return root, false, digest == inventory.revision
}

@(private = "file")
copy_render :: proc(tree: []wc.Entry, root: int, legacy: bool, source, result: string, a: mem.Allocator) -> (wc.Identity_Error, catalog.Error) {
	original := tree[root].bytes
	bytes, err := wc.render(original, source, result, a)
	if err != .None {return err, .None}
	if !wc.rename_is_confined(original, bytes, source, result) {
		delete(bytes, a)
		return .Malformed, .None
	}
	tree[root].bytes = bytes
	if source == result {return .None, .None}
	admitted := copy_admit_rename(tree, root, legacy, result, a)
	if admitted != .None {
		tree[root].bytes = original
		delete(bytes, a)
	}
	return .None, admitted
}

@(private = "file")
copy_admit_rename :: proc(tree: []wc.Entry, root: int, legacy: bool, id: string, a: mem.Allocator) -> catalog.Error {
	source := tree[root].bytes
	if legacy {
		plan, diagnostic, err := catalog.compile_candidate(id, source, ph.definition_caps(), a)
		if diagnostic.code == .Out_Of_Memory {return .Out_Of_Memory}
		if err == .None {fp.release(&plan)}
		return err
	}
	size, valid := wc.tree_body_size(tree)
	if !valid || size > catalog.default_limits().max_item_bytes - wc.BUNDLE_FRAME_BYTES - len(id) {return .Invalid_Input}
	assets: [wc.MAX_TREE_ENTRIES]fp.Bundle_Asset
	for e, i in tree {
		assets[i] = {path = e.path, directory = e.kind == .Directory, executable = e.executable, bytes = e.bytes}
	}
	projection, projected := fp.resolve_bundle(source, assets[:len(tree)], a)
	if projected == .Out_Of_Memory {return .Out_Of_Memory}
	if projected != .None {return .Invalid_Input}
	defer {mem.zero_slice(projection[:]); delete(projection)}
	plan, diagnostic, err := catalog.compile_candidate(id, projection[:], ph.bundle_definition_caps(), a)
	if diagnostic.code == .Out_Of_Memory {return .Out_Of_Memory}
	if err == .None {fp.release(&plan)}
	return err
}

@(private = "file")
copy_matches_revision :: proc(s: ^Copy_Source, entry: ^catalog.Page_Entry, tree: []wc.Entry) -> publisher.Proof {
	if entry.id_len <= 0 || entry.id_len > len(entry.id) || string(entry.id[:entry.id_len]) != s.id ||
		entry.sequence <= 0 || entry.sequence >= s.sequence || entry.commit <= 0 {return .Unavailable}
	key := catalog.Snapshot{authority = s.authority, id = s.id, sequence = entry.sequence}
	allocator, refused := copy_reading(s, .Detail)
	if refused != .None {return copy_unproven(refused)}
	d, err := catalog.detail_inputs(s.owner, s.caller, s.id, key, false, {}, allocator)
	if err != .None {return copy_unproven(err)}
	defer catalog.release_detail(&d)
	if !copy_detail_matches(&d, s.id) || d.authority != key.authority || d.sequence != entry.sequence ||
		d.kind != entry.kind || d.commit != entry.commit {return .Unavailable}
	inventory, loaded := copy_load_inventory(s.owner, s.caller, &d, s.id, allocator)
	if loaded != .None {return copy_unproven(loaded)}
	defer catalog.release_inventory(&inventory)
	if len(inventory.entries) > wc.MAX_TREE_ENTRIES {return .Unavailable}
	index: [wc.MAX_TREE_ENTRIES]wc.Entry
	want := index[:len(inventory.entries)]
	root, legacy, valid := copy_index(&inventory, want)
	if !valid {return .Unavailable}
	allocator, refused = copy_reading(s, .Render)
	if refused != .None {return copy_unproven(refused)}
	identity, admitted := copy_render(want, root, legacy, s.id, s.result, allocator)
	if identity == .Out_Of_Memory || admitted == .Out_Of_Memory {return .Out_Of_Memory}
	if identity != .None || admitted != .None {return .Unavailable}
	defer delete(want[root].bytes, allocator)
	return .Match if wc.same_tree(tree, want) else .Mismatch
}

// An existing tree is owned only when it is the complete export of this source
// at one verified revision with the same output identity. A tree no revision
// could own and the selected head's own export are decided without history.
@(private = "file")
copy_prove :: proc(data: rawptr, tree: []wc.Entry) -> publisher.Proof {
	s := (^Copy_Source)(data)
	root := false
	for e in tree {
		if e.path == wc.BUNDLE_FILE && e.kind == .File {root = true}
	}
	if !root {return .Mismatch}
	if wc.same_tree(tree, s.current) {return .Match}
	if s.legacy_only_history && (len(tree) != 1 || tree[0].executable) {return .Mismatch}
	query := catalog.Query{kind = .Versions, id = s.id, limit = catalog.default_limits().max_page}
	for {
		allocator, refused := copy_reading(s, .Page)
		if refused != .None {return copy_unproven(refused)}
		reply, err := catalog.read(s.owner, s.caller, query, allocator)
		if err != .None {return copy_unproven(err)}
		proof := publisher.Proof.Mismatch
		for i in 0 ..< reply.count {
			entry := &reply.entries[i]
			// The head was compared above.
			if entry.kind == .Delete || entry.sequence == s.sequence {continue}
			proof = copy_matches_revision(s, entry, tree)
			if proof != .Mismatch {break}
		}
		next := reply.next
		catalog.release_reply(&reply)
		if proof != .Mismatch || next == (catalog.Cursor{}) {return proof}
		query.cursor = next
	}
}

// The operations of one copy that a test may replace. A nil procedure is the real
// one. A replaced release may report an error after it has released.
@(private)
Copy_Host :: struct {
	data:    rawptr, // lifetime: owned by the caller of workflow_copy_run, outlives it
	root:    proc(data: rawptr) -> (catalog.Verified_Root, bool),
	finish:  proc(data: rawptr, selection: ^catalog.Selection) -> catalog.Error,
	close:   proc(data: rawptr, owner: ^catalog.Owner) -> catalog.Close_State,
	release: proc(fd: i32, data: rawptr) -> bool,
	observe: proc(data: rawptr, point: publisher.Point) -> bool,
	// Stands before each history read: it may replace that read's allocator or
	// fail it. nil reads with the given one.
	history: proc(data: rawptr, step: Copy_Read, a: mem.Allocator) -> (mem.Allocator, catalog.Error),
	// Every byte the command prints goes here.
	say:     proc(data: rawptr, stream: pdfcli.Stream, text: string) -> bool,
}

// How the work under the catalog owner ended. None is not a result and fails.
@(private)
Copy_End :: enum u8 {
	None,
	// The catalog refused to open, read or select.
	Catalog_Error,
	Unknown_Source,
	Refused,
	// The publisher ran; report says how it ended.
	Reported,
}

// A value: nothing in it borrows the owner, the detail or the selection.
// message is a literal and report holds its own path bytes.
@(private)
Copy_Outcome :: struct {
	end:     Copy_End,
	message: string,
	failed:  catalog.Error,
	report:  publisher.Report,
	// A release that was attempted, once, and reported an error.
	unclean: bool,
}

// The steps of one copy, replaceable in package tests. The steps up to
// close_root run under the catalog owner and print nothing; write and exit are
// used only after it. work returns a Refused or Reported outcome.
@(private)
Copy_Steps :: struct {
	ctx:        rawptr,
	open:       proc(ctx: rawptr) -> catalog.Error,
	detail:     proc(ctx: rawptr) -> catalog.Error,
	// False when the detail does not describe the requested source.
	evidence:   proc(ctx: rawptr) -> bool,
	select:     proc(ctx: rawptr) -> catalog.Error,
	work:       proc(ctx: rawptr) -> Copy_Outcome,
	finish:     proc(ctx: rawptr) -> bool,
	release:    proc(ctx: rawptr),
	close:      proc(ctx: rawptr) -> catalog.Close_State,
	// Every folder is released once, whatever is reported.
	close_root: proc(ctx: rawptr) -> bool,
	write:      proc(ctx: rawptr, stream: pdfcli.Stream, data: string) -> bool,
	// Writes a catalog error and returns its exit status.
	exit:       proc(ctx: rawptr, err: catalog.Error) -> int,
}

// An acquired selection is finished once, after the last callback.
@(private = "file")
copy_selected :: proc(steps: Copy_Steps) -> Copy_Outcome {
	if err := steps.select(steps.ctx); err != .None {return {end = .Catalog_Error, failed = err}}
	outcome := steps.work(steps.ctx)
	outcome.unclean = !steps.finish(steps.ctx)
	return outcome
}

@(private = "file")
copy_detailed :: proc(steps: Copy_Steps) -> Copy_Outcome {
	err := steps.detail(steps.ctx)
	if err == .Missing {return {end = .Unknown_Source}}
	if err != .None {return {end = .Catalog_Error, failed = err}}
	outcome := Copy_Outcome{end = .Refused, message = "catalog evidence does not match the source"}
	if steps.evidence(steps.ctx) {outcome = copy_selected(steps)}
	steps.release(steps.ctx)
	return outcome
}

// The owner holds the writer lock of the catalog from open to close. A retained
// owner keeps its database and both folders fenced until the process ends, so
// the folders stay open too. Nothing is retried.
@(private = "file")
copy_held :: proc(steps: Copy_Steps) -> Copy_Outcome {
	outcome: Copy_Outcome
	if err := steps.open(steps.ctx); err != .None {
		outcome = {end = .Catalog_Error, failed = err}
	} else {
		outcome = copy_detailed(steps)
		state := steps.close(steps.ctx)
		if state != .Closed {outcome.unclean = true}
		if state == .Retained {return outcome}
	}
	if !steps.close_root(steps.ctx) {outcome.unclean = true}
	return outcome
}

// A stalled stream may take long to fail, so neither stream is written before
// copy_held has released the catalog. A published destination stays when a
// release failed: it is reported as such, without a retry and without the
// success line. Any other result keeps its own diagnosis and gains one for the
// cleanup.
@(private)
copy_complete :: proc(steps: Copy_Steps, source, destination: string) -> int {
	outcome := copy_held(steps)
	status := copy_report(steps, &outcome, source, destination)
	if outcome.unclean && !(outcome.end == .Reported && outcome.report.status == .Published) {
		copy_tell(steps, "catalog cleanup failed")
	}
	return status
}

@(private = "file")
copy_tell :: proc(steps: Copy_Steps, message: string) {
	_ = steps.write(steps.ctx, .Err, message)
	_ = steps.write(steps.ctx, .Err, "\n")
}

@(private = "file")
copy_report :: proc(steps: Copy_Steps, outcome: ^Copy_Outcome, source, destination: string) -> int {
	switch outcome.end {
	case .None:
		copy_tell(steps, "workflow copy did not run")
		return 1
	case .Catalog_Error:
		return steps.exit(steps.ctx, outcome.failed)
	case .Unknown_Source:
		copy_tell(steps, fmt.tprintf("unknown workflow '%s'", source))
		return 1
	case .Refused:
		copy_tell(steps, outcome.message)
		return 1
	case .Reported:
	}
	report := &outcome.report
	switch report.status {
	case .Published:
		if outcome.unclean {
			copy_tell(steps, fmt.tprintf("published %s but catalog cleanup failed", destination))
			return 1
		}
		if steps.write(steps.ctx, .Out, destination) && steps.write(steps.ctx, .Out, "\n") {return 0}
		copy_tell(steps, fmt.tprintf("published %s but reporting failed", destination))
	case .Exists:
		copy_tell(steps, "destination already exists; use --overwrite")
	case .Foreign:
		copy_tell(steps, "destination is not an owned workflow bundle")
	case .Stale:
		copy_tell(steps, "workflow source changed during publication")
	case .Invalid_Destination:
		copy_tell(steps, "invalid destination")
	case .Unsafe_Destination:
		copy_tell(steps, "invalid destination: the parent must be an owned mode 0700 directory without links, and every directory above it must belong to you or root and not be writable by others")
	case .Invalid_Bundle:
		copy_tell(steps, "workflow source cannot be exported")
	case .Busy:
		copy_tell(steps, "destination parent is busy")
	case .Failed:
		copy_tell(steps, "publication failed and the destination is unchanged")
	case .Recovery_Required:
		copy_tell(steps, fmt.tprintf("recovery required: inspect %s", publisher.retained(report)))
	case .Committed_Unclean:
		copy_tell(steps, fmt.tprintf("published %s but cleanup is incomplete at %s", destination, publisher.retained(report)))
	case .Out_Of_Memory:
		copy_tell(steps, "out of memory")
	}
	return 1
}

// What the steps acquire and read, borrowed from the frame of
// workflow_copy_run. owner, detail and selection are filled and released by
// the steps.
@(private = "file")
Copy_Run :: struct {
	host:                   ^Copy_Host,
	root:                   ^catalog.Verified_Root,
	owner:                  catalog.Owner,
	caller:                 catalog.Caller,
	detail:                 catalog.Detail,
	selection:              catalog.Selection,
	inventory:              catalog.Inventory,
	tree:                   []wc.Entry,
	single:                 [1]wc.Entry,
	root_index:             int,
	legacy:                 bool,
	source, result_id:      string,
	destination:            string,
	overwrite:              bool,
}

@(private = "file")
copy_open :: proc(ctx: rawptr) -> catalog.Error {
	run := (^Copy_Run)(ctx)
	owner, err := catalog.open(run.root^, .Existing, context.allocator)
	if err == .None {run.owner = owner}
	return err
}

@(private = "file")
copy_read :: proc(ctx: rawptr) -> catalog.Error {
	run := (^Copy_Run)(ctx)
	detail, err := catalog.detail_inputs(&run.owner, run.caller, run.source, {}, false, {}, context.allocator)
	if err == .None {run.detail = detail}
	return err
}

@(private = "file")
copy_checked :: proc(ctx: rawptr) -> bool {
	run := (^Copy_Run)(ctx)
	d := &run.detail
	return copy_detail_matches(d, run.source) && d.current
}

// The open owner fences the verified inventory. A legacy file also retains
// its ordinary plan selection until all publication callbacks have returned.
@(private = "file")
copy_select :: proc(ctx: rawptr) -> catalog.Error {
	run := (^Copy_Run)(ctx)
	if !run.detail.active {return .Inactive}
	inventory, loaded := copy_load_inventory(&run.owner, run.caller, &run.detail, run.source, context.allocator)
	if loaded != .None {return loaded}
	run.inventory = inventory
	if len(run.inventory.entries) > wc.MAX_TREE_ENTRIES {return .Damaged_Snapshot}
	run.tree = run.single[:]
	if len(run.inventory.entries) > 1 {
		tree, err := make([]wc.Entry, len(run.inventory.entries), context.allocator)
		if err != nil {return .Out_Of_Memory}
		run.tree = tree
	}
	root, legacy, valid := copy_index(&run.inventory, run.tree)
	if !valid {return .Damaged_Snapshot}
	selected := copy_evidence(&run.detail, run.source)
	if !wc.same_evidence(selected, copy_current(&run.owner, run.caller, run.source, context.allocator)) {return .Conflict}
	run.legacy, run.root_index = legacy, root
	if !legacy {return .None}
	key := catalog.Snapshot{authority = selected.authority, id = selected.id, sequence = selected.sequence}
	selection, err := catalog.select_plan(&run.owner, run.caller, key, selected.revision, selected.instance, context.allocator)
	if err == .None {run.selection = selection}
	return err
}

@(private = "file")
copy_refusal :: proc(message: string) -> Copy_Outcome {
	return {end = .Refused, message = message}
}

@(private = "file")
copy_fenced :: proc(ctx: rawptr) -> Copy_Outcome {
	run := (^Copy_Run)(ctx)
	tree := run.tree
	root := run.root_index
	original := tree[root].bytes
	identity, admitted := copy_render(tree, root, run.legacy, run.source, run.result_id, context.allocator)
	if identity == .Legacy {return copy_refusal("unsupported legacy workflowId definition")}
	if admitted == .Out_Of_Memory {return {end = .Catalog_Error, failed = .Out_Of_Memory}}
	if identity != .None {return copy_refusal("workflow definition identity cannot be proven")}
	if admitted != .None {return copy_refusal("renamed definition is not admissible")}
	defer {delete(tree[root].bytes); tree[root].bytes = original}

	// lifetime: the inventory, index and rendered root outlive the synchronous
	// call. Only the legacy path has a selection to finish after publication.
	d := &run.detail
	source_state := Copy_Source{
		owner = &run.owner, caller = run.caller, id = run.source, result = run.result_id,
		authority = d.authority, sequence = d.sequence, current = tree,
		legacy_only_history = run.legacy && (d.sequence == 1 || (d.sequence == 2 && d.kind == .Update && d.parent == 1)),
		allocator = context.allocator, host = run.host,
	}
	forbidden := [2]publisher.Identity{{run.root.device, run.root.inode}, {run.root.config_device, run.root.config_inode}}
	request := publisher.Request {
		destination = run.destination,
		tree = tree,
		selected = copy_evidence(&run.detail, run.source),
		overwrite = run.overwrite,
		forbidden = forbidden[:],
		host = {data = &source_state, head = copy_head, prove = copy_prove},
	}
	if run.host.observe != nil {request.host.observe = copy_observe}
	return {end = .Reported, report = publisher.publish(&request, context.allocator)}
}

@(private = "file")
copy_finish :: proc(ctx: rawptr) -> bool {
	run := (^Copy_Run)(ctx)
	if !run.legacy {return true}
	if run.host.finish != nil {return run.host.finish(run.host.data, &run.selection) == .None}
	return catalog.finish(&run.selection) == .None
}

@(private = "file")
copy_release :: proc(ctx: rawptr) {
	run := (^Copy_Run)(ctx)
	if len(run.tree) > 1 {delete(run.tree)}
	run.tree = nil
	catalog.release_inventory(&run.inventory)
	catalog.release_detail(&run.detail)
}

@(private = "file")
copy_close :: proc(ctx: rawptr) -> catalog.Close_State {
	run := (^Copy_Run)(ctx)
	if run.host.close != nil {return run.host.close(run.host.data, &run.owner)}
	state, _ := catalog.close_checked(&run.owner)
	return state
}

@(private = "file")
copy_close_root :: proc(ctx: rawptr) -> bool {
	run := (^Copy_Run)(ctx)
	release := run.host.release if run.host.release != nil else catalog_release_folder
	return catalog_close_root_with(run.root^, release, run.host.data)
}

@(private = "file")
copy_print :: proc(ctx: rawptr, stream: pdfcli.Stream, data: string) -> bool {
	return copy_write((^Copy_Run)(ctx).host^, stream, data)
}

@(private = "file")
copy_exit :: proc(ctx: rawptr, err: catalog.Error) -> int {
	return copy_catalog_failure((^Copy_Run)(ctx).host^, err)
}

// The resolved absolute destination. The result borrows the temporary allocator.
@(private = "file")
copy_destination :: proc(value: string) -> (string, bool) {
	if len(value) > 0 && value[0] == '/' {return value, true}
	buf: [wc.MAX_PATH_BYTES + 1]u8
	if posix.getcwd(raw_data(buf[:]), len(buf)) == nil {return "", false}
	cwd := string(cstring(&buf[0]))
	separator := "/"
	if cwd == "/" {separator = ""}
	joined, err := strings.concatenate({cwd, separator, value}, context.temp_allocator)
	return joined, err == nil
}

workflow_copy_main :: proc(word: string, args: []string) -> int {
	// Process wide, so it stays out of workflow_copy_run.
	fr.native_ignore_sigpipe()
	return workflow_copy_run(word, args, {})
}

// One whole command. Everything it acquires is released before it reports.
@(private)
workflow_copy_run :: proc(word: string, args: []string, host: Copy_Host) -> int {
	scratch: [512]u8
	parsed, message := workflow_copy_parse(args, scratch[:])
	if message != "" {
		copy_say(host, message)
		return 2
	}
	name := parsed.name
	if name == "" || name == "." || name == ".." || strings.index_byte(name, '/') >= 0 {
		copy_say(host, "invalid workflow name")
		return 1
	}
	source := name
	if parsed.has_source {source = parsed.source}
	if !catalog.valid_id(source) {
		copy_say(host, fmt.tprintf("unknown workflow '%s'", source))
		return 1
	}
	verb := wc.Verb.Checkout
	if word == "create" {verb = .Create}
	result_id := wc.output_id(verb, source, name)
	if result_id != source && !catalog.valid_id(result_id) {
		copy_say(host, "invalid workflow name")
		return 1
	}
	requested := name
	if parsed.has_destination {requested = parsed.destination}
	destination, resolved := copy_destination(requested)
	if !resolved || requested == "" || !wc.valid_destination(destination) {
		copy_say(host, "invalid destination")
		return 1
	}
	bound := false
	if parsed.scope == .Project {
		project := catalog_project_directory()
		if project >= 0 {
			bound = true
			_ = posix.close(posix.FD(project))
		}
	}
	switch wc.admit_scope(parsed.scope, bound) {
	case .Unsupported_User:
		copy_say(host, "unsupported scope 'user': the catalog has no durable user visibility")
		return 1
	case .Unbound_Project:
		copy_say(host, "scope 'project' requires a catalog project binding")
		return 1
	case .Ok:
	}

	// The seams of the steps point at this copy.
	host := host
	root: catalog.Verified_Root
	valid_root: bool
	if host.root != nil {
		root, valid_root = host.root(host.data)
	} else {
		root, valid_root = catalog_read_root()
	}
	if !valid_root {
		copy_say(host, "catalog configuration is unavailable")
		return 1
	}
	// lifetime: everything run borrows lives in this frame, and copy_complete
	// is synchronous. copy_complete releases root, or leaves it with a retained
	// owner until the process ends.
	run := Copy_Run{
		host = &host, root = &root, caller = {principal = "local", read = true, source = true},
		source = source, result_id = result_id, destination = destination, overwrite = parsed.overwrite,
	}
	return copy_complete({
		ctx = &run, open = copy_open, detail = copy_read, evidence = copy_checked, select = copy_select,
		work = copy_fenced, finish = copy_finish, release = copy_release, close = copy_close,
		close_root = copy_close_root, write = copy_print, exit = copy_exit,
	}, source, destination)
}
