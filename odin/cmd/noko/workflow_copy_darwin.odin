package main

import catalog "../../catalog"
import fr "../../flowrun"
import fp "../../flowplan"
import ph "../../planhost"
import pdfcli "../../pdfcli"
import wc "../../workflowcopy"
import publisher "../../workflowcopy/local"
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
	allocator:  mem.Allocator,
}

@(private = "file")
copy_say :: proc(message: string) {
	_ = pdfcli.write_all(.Err, message)
	_ = pdfcli.write_all(.Err, "\n")
}

@(private = "file")
copy_evidence :: proc(d: ^catalog.Detail, id: string) -> wc.Evidence {
	return {authority = d.authority, id = id, sequence = d.sequence, commit = d.commit, revision = d.revision, instance = d.instance}
}

// The current head. A failed read gives zero evidence, which matches nothing.
@(private = "file")
copy_head :: proc(data: rawptr) -> wc.Evidence {
	s := (^Copy_Source)(data)
	d, err := catalog.detail_inputs(s.owner, s.caller, s.id, {}, true, {}, s.allocator)
	if err != .None {return {}}
	defer catalog.release_detail(&d)
	if d.kind == .Delete || string(d.id[:d.id_len]) != s.id {return {}}
	return copy_evidence(&d, s.id)
}

@(private = "file")
copy_matches_revision :: proc(s: ^Copy_Source, sequence: i64, tree: []wc.Entry) -> bool {
	key := catalog.Snapshot{authority = s.authority, id = s.id, sequence = sequence}
	d, err := catalog.detail_inputs(s.owner, s.caller, s.id, key, true, {}, s.allocator)
	if err != .None {return false}
	defer catalog.release_detail(&d)
	bytes, render_err := wc.render(d.bytes, s.id, s.result, s.allocator)
	if render_err != .None {return false}
	defer delete(bytes, s.allocator)
	expected := [1]wc.Entry{{path = wc.BUNDLE_FILE, kind = .File, bytes = bytes}}
	return wc.same_tree(tree, expected[:])
}

// An existing tree is owned only when it is the complete export of this source
// at one verified revision with the same output identity.
@(private = "file")
copy_owned :: proc(data: rawptr, tree: []wc.Entry) -> bool {
	s := (^Copy_Source)(data)
	query := catalog.Query{kind = .Versions, id = s.id, limit = catalog.default_limits().max_page}
	for {
		reply, err := catalog.read(s.owner, s.caller, query, s.allocator)
		if err != .None {return false}
		found := false
		for i in 0 ..< reply.count {
			entry := reply.entries[i]
			if entry.kind != .Delete && copy_matches_revision(s, entry.sequence, tree) {
				found = true
				break
			}
		}
		next := reply.next
		catalog.release_reply(&reply)
		if found {return true}
		if next == (catalog.Cursor{}) {return false}
		query.cursor = next
	}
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
	// Cleanup that was attempted and did not succeed.
	unfinished, unclosed, unreleased: bool,
}

// How closing the catalog owner ended. Only Retained still needs its folders.
@(private)
Copy_Close :: enum u8 {
	Retained, // the owner is still open and keeps its descriptors
	Cleanup_Failed, // the owner was consumed, a release failed
	Closed,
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
	close:      proc(ctx: rawptr) -> Copy_Close,
	// False when a folder could not be released.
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
	outcome.unfinished = !steps.finish(steps.ctx)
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

// The owner holds the writer lock of the catalog from open to close. A close
// that retains it keeps its folders in this process too: it is reported and not
// retried, and process exit drops them. Otherwise, also after a failed open,
// the folders are released once.
@(private = "file")
copy_held :: proc(steps: Copy_Steps) -> Copy_Outcome {
	outcome: Copy_Outcome
	if err := steps.open(steps.ctx); err != .None {
		outcome = {end = .Catalog_Error, failed = err}
	} else {
		outcome = copy_detailed(steps)
		closed := steps.close(steps.ctx)
		outcome.unclosed = closed != .Closed
		if closed == .Retained {return outcome}
	}
	outcome.unreleased = !steps.close_root(steps.ctx)
	return outcome
}

// A stalled stream may take long to fail, so neither stream is written before
// copy_held has closed the owner. A failed cleanup is told after the result,
// which is never rolled back or hidden, and the command does not succeed.
@(private)
copy_complete :: proc(steps: Copy_Steps, source, destination: string) -> int {
	outcome := copy_held(steps)
	status := copy_report(steps, &outcome, source, destination)
	if outcome.unfinished {copy_tell(steps, "catalog selection did not close cleanly")}
	if outcome.unclosed {copy_tell(steps, "catalog did not close cleanly")}
	if outcome.unreleased {copy_tell(steps, "catalog folders did not close cleanly")}
	if status == 0 && (outcome.unfinished || outcome.unclosed || outcome.unreleased) {status = 1}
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
// workflow_copy_main. owner, detail and selection are filled and released by
// the steps.
@(private = "file")
Copy_Run :: struct {
	root:                   ^catalog.Verified_Root,
	owner:                  catalog.Owner,
	caller:                 catalog.Caller,
	detail:                 catalog.Detail,
	selection:              catalog.Selection,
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
	detail, err := catalog.detail_inputs(&run.owner, run.caller, run.source, {}, true, {}, context.allocator)
	if err == .None {run.detail = detail}
	return err
}

@(private = "file")
copy_checked :: proc(ctx: rawptr) -> bool {
	run := (^Copy_Run)(ctx)
	d := &run.detail
	return d.kind != .Delete && string(d.id[:d.id_len]) == run.source && d.authority != ([16]u8{}) && d.sequence > 0 && d.commit > 0
}

// The selection fences this head while the writer lock is held.
@(private = "file")
copy_select :: proc(ctx: rawptr) -> catalog.Error {
	run := (^Copy_Run)(ctx)
	key := catalog.Snapshot{authority = run.detail.authority, id = run.source, sequence = run.detail.sequence}
	selection, err := catalog.select_plan(&run.owner, run.caller, key, run.detail.revision, run.detail.instance, context.allocator)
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
	bytes, identity := wc.render(run.detail.bytes, run.source, run.result_id, context.allocator)
	if identity == .Legacy {
		return copy_refusal("unsupported legacy workflowId definition")
	}
	if identity != .None {
		return copy_refusal("workflow definition identity cannot be proven")
	}
	defer delete(bytes)
	if !wc.rename_is_confined(run.detail.bytes, bytes, run.source, run.result_id) {
		return copy_refusal("workflow definition identity cannot be proven")
	}
	if run.result_id != run.source {
		plan, _, compile_err := catalog.compile_candidate(run.result_id, bytes, ph.definition_caps(), context.allocator)
		if compile_err != .None {
			return copy_refusal("renamed definition is not admissible")
		}
		fp.release(&plan)
	}

	// lifetime: source_state and everything request borrows outlive the
	// synchronous publish call, which runs before the selection is finished.
	source_state := Copy_Source{owner = &run.owner, caller = run.caller, id = run.source, result = run.result_id, authority = run.detail.authority, allocator = context.allocator}
	tree := [1]wc.Entry{{path = wc.BUNDLE_FILE, kind = .File, bytes = bytes}}
	forbidden := [2]publisher.Identity{{run.root.device, run.root.inode}, {run.root.config_device, run.root.config_inode}}
	request := publisher.Request {
		destination = run.destination,
		tree = tree[:],
		selected = copy_evidence(&run.detail, run.source),
		overwrite = run.overwrite,
		forbidden = forbidden[:],
		host = {data = &source_state, head = copy_head, owned = copy_owned},
	}
	return {end = .Reported, report = publisher.publish(&request, context.allocator)}
}

@(private = "file")
copy_finish :: proc(ctx: rawptr) -> bool {
	return catalog.finish(&(^Copy_Run)(ctx).selection) == .None
}

@(private = "file")
copy_release :: proc(ctx: rawptr) {
	catalog.release_detail(&(^Copy_Run)(ctx).detail)
}

// catalog.close returns an error only while it still holds every descriptor.
@(private = "file")
copy_close :: proc(ctx: rawptr) -> Copy_Close {
	return .Closed if catalog.close(&(^Copy_Run)(ctx).owner) == .None else .Retained
}

// Releases each distinct folder descriptor of root once, also when the first
// release fails. false when one did. Nothing is retried.
@(private)
copy_release_folders :: proc(root: catalog.Verified_Root, ctx: rawptr, release: proc(ctx: rawptr, fd: i32) -> bool) -> bool {
	released := release(ctx, root.store_fd)
	if root.config_fd != root.store_fd && !release(ctx, root.config_fd) {
		released = false
	}
	return released
}

@(private = "file")
copy_release_folder :: proc(ctx: rawptr, fd: i32) -> bool {
	return posix.close(posix.FD(fd)) == .OK
}

@(private = "file")
copy_close_root :: proc(ctx: rawptr) -> bool {
	return copy_release_folders((^Copy_Run)(ctx).root^, nil, copy_release_folder)
}

@(private = "file")
copy_write :: proc(ctx: rawptr, stream: pdfcli.Stream, data: string) -> bool {
	return pdfcli.write_all(stream, data)
}

@(private = "file")
copy_exit :: proc(ctx: rawptr, err: catalog.Error) -> int {
	return catalog_exit(err)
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
	fr.native_ignore_sigpipe()
	scratch: [512]u8
	parsed, message := workflow_copy_parse(args, scratch[:])
	if message != "" {
		copy_say(message)
		return 2
	}
	name := parsed.name
	if name == "" || name == "." || name == ".." || strings.index_byte(name, '/') >= 0 {
		copy_say("invalid workflow name")
		return 1
	}
	source := name
	if parsed.has_source {source = parsed.source}
	if !catalog.valid_id(source) {
		copy_say(fmt.tprintf("unknown workflow '%s'", source))
		return 1
	}
	verb := wc.Verb.Checkout
	if word == "create" {verb = .Create}
	result_id := wc.output_id(verb, source, name)
	if result_id != source && !catalog.valid_id(result_id) {
		copy_say("invalid workflow name")
		return 1
	}
	requested := name
	if parsed.has_destination {requested = parsed.destination}
	destination, resolved := copy_destination(requested)
	if !resolved || requested == "" || !wc.valid_destination(destination) {
		copy_say("invalid destination")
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
		copy_say("unsupported scope 'user': the catalog has no durable user visibility")
		return 1
	case .Unbound_Project:
		copy_say("scope 'project' requires a catalog project binding")
		return 1
	case .Ok:
	}

	root, valid_root := catalog_read_root()
	if !valid_root {
		copy_say("catalog configuration is unavailable")
		return 1
	}
	// lifetime: everything run borrows lives in this frame, and copy_complete
	// is synchronous. copy_complete releases root unless the owner is retained.
	run := Copy_Run{
		root = &root, caller = {principal = "local", read = true, source = true},
		source = source, result_id = result_id, destination = destination, overwrite = parsed.overwrite,
	}
	return copy_complete({
		ctx = &run, open = copy_open, detail = copy_read, evidence = copy_checked, select = copy_select,
		work = copy_fenced, finish = copy_finish, release = copy_release, close = copy_close,
		close_root = copy_close_root, write = copy_write, exit = copy_exit,
	}, source, destination)
}
