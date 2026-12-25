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

@(private = "file")
copy_report :: proc(report: ^publisher.Report, destination: string) -> int {
	switch report.status {
	case .Published:
		if pdfcli.write_all(.Out, destination) && pdfcli.write_all(.Out, "\n") {return 0}
		copy_say(fmt.tprintf("published %s but reporting failed", destination))
	case .Exists:
		copy_say("destination already exists; use --overwrite")
	case .Foreign:
		copy_say("destination is not an owned workflow bundle")
	case .Stale:
		copy_say("workflow source changed during publication")
	case .Invalid_Destination:
		copy_say("invalid destination")
	case .Unsafe_Destination:
		copy_say("invalid destination: the parent must be an owned mode 0700 directory without links, and every directory above it must belong to you or root and not be writable by others")
	case .Invalid_Bundle:
		copy_say("workflow source cannot be exported")
	case .Busy:
		copy_say("destination parent is busy")
	case .Failed:
		copy_say("publication failed and the destination is unchanged")
	case .Recovery_Required:
		copy_say(fmt.tprintf("recovery required: inspect %s", publisher.retained(report)))
	case .Committed_Unclean:
		copy_say(fmt.tprintf("published %s but cleanup is incomplete at %s", destination, publisher.retained(report)))
	case .Out_Of_Memory:
		copy_say("out of memory")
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
	defer catalog_close_root(root)
	owner, open_err := catalog.open(root, .Existing, context.allocator)
	if open_err != .None {return catalog_exit(open_err)}
	defer _ = catalog.close(&owner)
	caller := catalog.Caller{principal = "local", read = true, source = true}
	detail, read_err := catalog.detail_inputs(&owner, caller, source, {}, true, {}, context.allocator)
	if read_err == .Missing {
		copy_say(fmt.tprintf("unknown workflow '%s'", source))
		return 1
	}
	if read_err != .None {return catalog_exit(read_err)}
	defer catalog.release_detail(&detail)
	if detail.kind == .Delete || string(detail.id[:detail.id_len]) != source || detail.authority == ([16]u8{}) || detail.sequence <= 0 || detail.commit <= 0 {
		copy_say("catalog evidence does not match the source")
		return 1
	}
	// The selection fences this head while the writer lock is held.
	key := catalog.Snapshot{authority = detail.authority, id = source, sequence = detail.sequence}
	selection, select_err := catalog.select_plan(&owner, caller, key, detail.revision, detail.instance, context.allocator)
	if select_err != .None {return catalog_exit(select_err)}
	defer _ = catalog.finish(&selection)

	bytes, identity := wc.render(detail.bytes, source, result_id, context.allocator)
	if identity == .Legacy {
		copy_say("unsupported legacy workflowId definition")
		return 1
	}
	if identity != .None {
		copy_say("workflow definition identity cannot be proven")
		return 1
	}
	defer delete(bytes)
	if !wc.rename_is_confined(detail.bytes, bytes, source, result_id) {
		copy_say("workflow definition identity cannot be proven")
		return 1
	}
	if result_id != source {
		plan, _, compile_err := catalog.compile_candidate(result_id, bytes, ph.definition_caps(), context.allocator)
		if compile_err != .None {
			copy_say("renamed definition is not admissible")
			return 1
		}
		fp.release(&plan)
	}

	source_state := Copy_Source{owner = &owner, caller = caller, id = source, result = result_id, authority = detail.authority, allocator = context.allocator}
	tree := [1]wc.Entry{{path = wc.BUNDLE_FILE, kind = .File, bytes = bytes}}
	forbidden := [2]publisher.Identity{{root.device, root.inode}, {root.config_device, root.config_inode}}
	request := publisher.Request {
		destination = destination,
		tree = tree[:],
		selected = copy_evidence(&detail, source),
		overwrite = parsed.overwrite,
		forbidden = forbidden[:],
		host = {data = &source_state, head = copy_head, owned = copy_owned},
	}
	report := publisher.publish(&request, context.allocator)
	return copy_report(&report, destination)
}
