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
	// Every byte the command prints goes here.
	say:     proc(data: rawptr, stream: pdfcli.Stream, text: string) -> bool,
}

// What one copy has acquired. copy_release is its only release, on every path.
@(private = "file")
Copy_Held :: struct {
	root:      catalog.Verified_Root,
	owner:     catalog.Owner,
	detail:    catalog.Detail,
	selection: catalog.Selection,
	root_open, owner_open, detail_open, selected: bool,
}

// The selection, the detail, the owner, then the folders, each once. False when
// a release failed. A retained owner keeps its database and both folders fenced
// until the process ends.
@(private = "file")
copy_release :: proc(held: ^Copy_Held, host: Copy_Host) -> bool {
	clean := true
	if held.selected {
		held.selected = false
		err := host.finish(host.data, &held.selection) if host.finish != nil else catalog.finish(&held.selection)
		clean = err == .None
	}
	if held.detail_open {
		held.detail_open = false
		catalog.release_detail(&held.detail)
	}
	if held.owner_open {
		held.owner_open = false
		state: catalog.Close_State
		if host.close != nil {
			state = host.close(host.data, &held.owner)
		} else {
			state, _ = catalog.close_checked(&held.owner)
		}
		if state == .Retained {
			held.root_open = false
			return false
		}
		if state != .Closed {clean = false}
	}
	if held.root_open {
		held.root_open = false
		release := host.release if host.release != nil else catalog_release_folder
		if !catalog_close_root_with(held.root, release, host.data) {clean = false}
	}
	return clean
}

// clean is false when releasing the catalog failed. A published destination
// stays and is reported as such, without a retry. Any other result keeps its own
// diagnosis and gains one for the cleanup.
@(private = "file")
copy_finish_report :: proc(host: Copy_Host, report: ^publisher.Report, destination: string, clean: bool) -> int {
	code := copy_report(host, report, destination, clean)
	if !clean && report.status != .Published {
		copy_say(host, "catalog cleanup failed")
	}
	return code
}

@(private = "file")
copy_report :: proc(host: Copy_Host, report: ^publisher.Report, destination: string, clean: bool) -> int {
	switch report.status {
	case .Published:
		if !clean {
			copy_say(host, fmt.tprintf("published %s but catalog cleanup failed", destination))
			return 1
		}
		if copy_write(host, .Out, destination) && copy_write(host, .Out, "\n") {return 0}
		copy_say(host, fmt.tprintf("published %s but reporting failed", destination))
	case .Exists:
		copy_say(host, "destination already exists; use --overwrite")
	case .Foreign:
		copy_say(host, "destination is not an owned workflow bundle")
	case .Stale:
		copy_say(host, "workflow source changed during publication")
	case .Invalid_Destination:
		copy_say(host, "invalid destination")
	case .Unsafe_Destination:
		copy_say(host, "invalid destination: the parent must be an owned mode 0700 directory without links, and every directory above it must belong to you or root and not be writable by others")
	case .Invalid_Bundle:
		copy_say(host, "workflow source cannot be exported")
	case .Busy:
		copy_say(host, "destination parent is busy")
	case .Failed:
		copy_say(host, "publication failed and the destination is unchanged")
	case .Recovery_Required:
		copy_say(host, fmt.tprintf("recovery required: inspect %s", publisher.retained(report)))
	case .Committed_Unclean:
		copy_say(host, fmt.tprintf("published %s but cleanup is incomplete at %s", destination, publisher.retained(report)))
	case .Out_Of_Memory:
		copy_say(host, "out of memory")
	}
	return 1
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

	host := host
	held: Copy_Held
	outcome := copy_publish(&held, &host, source, result_id, destination, parsed.overwrite)
	clean := copy_release(&held, host)
	if outcome.attempted {return copy_finish_report(host, &outcome.report, destination, clean)}
	code := copy_refuse(host, outcome.refusal, source)
	if !clean {copy_say(host, "catalog cleanup failed")}
	return code
}

// Why nothing was published. It holds values only, so it is printed after the
// catalog is released and a blocked stream keeps no lock.
@(private = "file")
Copy_Refusal :: struct {
	err:     catalog.Error, // a catalog failure, else .None
	text:    string,        // static, used when err is .None
	unknown: bool,          // the source is not in the catalog
}

// report counts only when attempted, refusal only when not.
@(private = "file")
Copy_Outcome :: struct {
	attempted: bool,
	refusal:   Copy_Refusal,
	report:    publisher.Report,
}

// Prints one refusal and gives its exit status.
@(private = "file")
copy_refuse :: proc(host: Copy_Host, refusal: Copy_Refusal, source: string) -> int {
	if refusal.err != .None {return copy_catalog_failure(host, refusal.err)}
	if refusal.unknown {
		copy_say(host, fmt.tprintf("unknown workflow '%s'", source))
	} else {
		copy_say(host, refusal.text)
	}
	return 1
}

// Acquires into held and publishes. It prints nothing and releases nothing that
// held records.
@(private = "file")
copy_publish :: proc(held: ^Copy_Held, host: ^Copy_Host, source, result_id, destination: string, overwrite: bool) -> (out: Copy_Outcome) {
	valid_root: bool
	if host.root != nil {
		held.root, valid_root = host.root(host.data)
	} else {
		held.root, valid_root = catalog_read_root()
	}
	if !valid_root {
		out.refusal.text = "catalog configuration is unavailable"
		return
	}
	held.root_open = true
	open_err: catalog.Error
	held.owner, open_err = catalog.open(held.root, .Existing, context.allocator)
	if open_err != .None {
		out.refusal.err = open_err
		return
	}
	held.owner_open = true
	caller := catalog.Caller{principal = "local", read = true, source = true}
	read_err: catalog.Error
	held.detail, read_err = catalog.detail_inputs(&held.owner, caller, source, {}, true, {}, context.allocator)
	if read_err == .Missing {
		out.refusal.unknown = true
		return
	}
	if read_err != .None {
		out.refusal.err = read_err
		return
	}
	held.detail_open = true
	detail := &held.detail
	if detail.kind == .Delete || string(detail.id[:detail.id_len]) != source || detail.authority == ([16]u8{}) || detail.sequence <= 0 || detail.commit <= 0 {
		out.refusal.text = "catalog evidence does not match the source"
		return
	}
	// The selection fences this head while the writer lock is held.
	key := catalog.Snapshot{authority = detail.authority, id = source, sequence = detail.sequence}
	select_err: catalog.Error
	held.selection, select_err = catalog.select_plan(&held.owner, caller, key, detail.revision, detail.instance, context.allocator)
	if select_err != .None {
		out.refusal.err = select_err
		return
	}
	held.selected = true

	bytes, identity := wc.render(detail.bytes, source, result_id, context.allocator)
	if identity == .Legacy {
		out.refusal.text = "unsupported legacy workflowId definition"
		return
	}
	if identity != .None {
		out.refusal.text = "workflow definition identity cannot be proven"
		return
	}
	defer delete(bytes)
	if !wc.rename_is_confined(detail.bytes, bytes, source, result_id) {
		out.refusal.text = "workflow definition identity cannot be proven"
		return
	}
	if result_id != source {
		plan, _, compile_err := catalog.compile_candidate(result_id, bytes, ph.definition_caps(), context.allocator)
		if compile_err != .None {
			out.refusal.text = "renamed definition is not admissible"
			return
		}
		fp.release(&plan)
	}

	source_state := Copy_Source{owner = &held.owner, caller = caller, id = source, result = result_id, authority = detail.authority, allocator = context.allocator, host = host}
	tree := [1]wc.Entry{{path = wc.BUNDLE_FILE, kind = .File, bytes = bytes}}
	forbidden := [2]publisher.Identity{{held.root.device, held.root.inode}, {held.root.config_device, held.root.config_inode}}
	request := publisher.Request {
		destination = destination,
		tree = tree[:],
		selected = copy_evidence(detail, source),
		overwrite = overwrite,
		forbidden = forbidden[:],
		host = {data = &source_state, head = copy_head, owned = copy_owned},
	}
	if host.observe != nil {request.host.observe = copy_observe}
	out.report = publisher.publish(&request, context.allocator)
	out.attempted = true
	return
}
