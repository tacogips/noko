#+build darwin
package main

// Host of the historical manager commands of `noko graphql` and `noko gql`
// (docs/migration/noko-cli-graphql-session-manager-client.md). It reads inputs,
// binds one store and runs one in-process request on the existing historical
// manager schema. Decisions live in odin/graphmanagercli.

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import flowapi "../../flowapi"
import gmc "../../graphmanagercli"
import mg "../../managergraphql"
import mj "../../managerjournal"
import mp "../../managerpolicy"
import pdfcli "../../pdfcli"
import rs "../../runtimesession"
import runhost "../../runhost"
import trl "../../taskreconcile/local"
import gql "../../../vendor/odin-graphql/graphql"

// The prefix the caller typed, for help only.
graphql_prefix :: proc() -> string {
	return "gql" if len(os.args) > 1 && os.args[1] == "gql" else "graphql"
}

// The committed run and revision borrowed for one write.
Graphql_Manager_Fence :: struct {
	run_id, revision: u64,
}

// Stands between the schema and the owner and admits at most one call.
Graphql_Manager_Guard :: struct {
	gate:      gmc.Gate,
	asked:     gmc.Action,
	confirmed: Graphql_Manager_Fence,
	inner:     Manager_Perform_Proc,
	inner_ctx: rawptr,
}

@(private = "file")
graphql_manager_action :: proc(allow: Manager_Allow) -> gmc.Action {
	switch allow {
	case .Read: return .Session
	case .Send: return .Send
	case .Replay: return .Replay
	case .Retry: return .Retry
	}
	return .Session
}

graphql_manager_perform :: proc(ctx: rawptr, root: string, call: ^Manager_Call) {
	guard := (^Graphql_Manager_Guard)(ctx)
	verdict := gmc.decide(&guard.gate, {
		valid = true,
		asked = guard.asked,
		issued = graphql_manager_action(call.allow),
		bound = len(root) > 0,
		run_id = call.run_id,
		fence = call.req.revision,
		confirmed_run = guard.confirmed.run_id,
		confirmed_fence = guard.confirmed.revision,
	})
	if verdict != .Dispatch {
		call.reply = {code = .Unavailable}
		return
	}
	guard.inner(guard.inner_ctx, root, call)
}

@(private = "file")
manager_line :: proc(line: string) -> int {
	_ = pdfcli.write_all(.Err, line)
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

// A refusal made before the schema runs, in the same words as one made by it.
@(private = "file")
manager_refused :: proc(code: mp.Code, action: gmc.Action, a: mem.Allocator) -> int {
	response, err := mg.refusal_response(code, a)
	if err != .None { return manager_line("out of memory") }
	_, failure := gmc.decode(response.body, action, a)
	return manager_line(failure)
}

@(private = "file")
manager_print :: proc(text: string, code: int) -> int {
	return code if pdfcli.write_all(.Out, text) else manager_line("write failed")
}

// A bounded regular file, verbatim.
@(private = "file")
manager_file :: proc(path: string, a: mem.Allocator) -> (string, bool) {
	buffer, n, status := flowapi.read_local_source(path, a)
	if status != .Ok || n > gmc.INPUT_BYTES { return "", false }
	return string(buffer[:n]), true
}

// An owned directory without group or other access, reached through no link.
@(private = "file")
manager_private_directory :: proc(path: string, a: mem.Allocator) -> bool {
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' { continue }
		name, err := strings.clone_to_cstring(path[:i], a)
		if err != nil { return false }
		st: posix.stat_t
		if posix.lstat(name, &st) != .OK { return false }
		mode := u32(transmute(posix._mode_t)st.st_mode)
		if mode & 0o170000 != 0o040000 { return false }
		if i == len(path) && (mode & 0o077 != 0 || u32(st.st_uid) != u32(posix.geteuid())) { return false }
	}
	return true
}

@(private = "file")
manager_environment :: proc(name: cstring) -> string {
	value := posix.getenv(name)
	return "" if value == nil else string(value)
}

// An explicit store is exclusive. Without one only the canonical default
// database selects its existing directory. Nothing is created.
@(private = "file")
manager_store :: proc(c: gmc.Command, a: mem.Allocator) -> (root: string, failure: string) {
	if store, given := gmc.option(c, .Store); given { return store, "" }
	home := manager_environment("HOME")
	database, invalid := trl.resolve_database(home, manager_environment("XDG_CONFIG_HOME"), a)
	if invalid != "" { return "", "invalid configuration" }
	selected, canonical := gmc.default_root(home, database)
	if !canonical { return "", "configured database has no local run root" }
	if !runhost.root_spelling_ok(selected) || !manager_private_directory(selected, a) {
		return "", "local session store is unavailable"
	}
	return selected, ""
}

@(private = "file")
manager_borrowed :: proc(ctx: rawptr, evidence: ^runhost.Manager_Evidence) {
	fence := (^Graphql_Manager_Fence)(ctx)
	fence.run_id, fence.revision = evidence.run_id, evidence.revision
}

// Entry for argv after `graphql ACTION` or `gql ACTION`.
graphql_manager_main :: proc(word: string, args: []string) -> int {
	command := gmc.parse(word, args)
	if store, given := gmc.option(command, .Store); given && command.kind == .Run && !runhost.root_spelling_ok(store) {
		command.kind = .Usage
	}
	if command.kind == .Usage {
		_ = pdfcli.write_all(.Err, gmc.USAGE)
		return 2
	}
	storage: virtual.Arena
	if virtual.arena_init_growing(&storage) != nil { return manager_line("out of memory") }
	defer virtual.arena_destroy(&storage)
	a := virtual.arena_allocator(&storage)
	#partial switch command.kind {
	case .Help:
		return manager_print(gmc.help_text(graphql_prefix(), command, a), 0)
	case .Missing_Target:
		body, ok := gmc.missing_target(command, a)
		if !ok { return manager_line("out of memory") }
		return manager_print(strings.concatenate({body, "\n"}, a), 1)
	}
	return graphql_manager_run(command, a)
}

@(private = "file")
graphql_manager_run :: proc(command: gmc.Command, a: mem.Allocator) -> int {
	// Every input is read and checked before any store is opened.
	inputs: gmc.Inputs
	inputs.message = command.values[.Message]
	if path, given := gmc.option(command, .Message_File); given {
		content, ok := manager_file(path, a)
		if !ok { return manager_line("cannot read message file") }
		inputs.message = content
	}
	for o in ([]gmc.Option{.Actions, .Attachments}) {
		value, given := gmc.option(command, o)
		if !given { continue }
		content := value
		if strings.has_prefix(value, "@") {
			read, ok := manager_file(value[1:], a)
			if !ok { return manager_line(strings.concatenate({"cannot read ", gmc.OPTION_NAMES[o]}, a)) }
			content = read
		}
		switch gmc.classify_array(content) {
		case .Absent:
		case .Empty:
			if o == .Actions { inputs.actions = true } else { inputs.attachments = true }
		case .Unsupported:
			return manager_refused(.Invalid_Input, command.action, a)
		case .Malformed:
			return manager_line(strings.concatenate({"invalid ", gmc.OPTION_NAMES[o]}, a))
		}
	}
	if !gmc.inputs_safe(command, inputs) { return manager_refused(.Invalid_Input, command.action, a) }
	root, failure := manager_store(command, a)
	if failure != "" { return manager_line(failure) }

	// A write is fenced to the run and revision that committed evidence holds.
	fence: Graphql_Manager_Fence
	if gmc.writes(command.action) {
		id, canonical := runhost.canonical_run_id(command.values[.Execution])
		if !canonical { return manager_refused(.Session_Not_Found, command.action, a) }
		switch runhost.manager_borrow(root, id, manager_borrowed, &fence, a) {
		case .Used:
		case .Missing: return manager_refused(.Session_Not_Found, command.action, a)
		case .Unsupported: return manager_refused(.Invalid_Input, command.action, a)
		case .Unavailable: return manager_refused(.Unavailable, command.action, a)
		}
	}

	allow: Manager_Allow
	switch command.action {
	case .Session: allow = .Read
	case .Send: allow = .Send
	case .Replay: allow = .Replay
	case .Retry: allow = .Retry
	}
	guard := Graphql_Manager_Guard{asked = command.action, confirmed = fence, inner = manager_perform}
	server := new(Manager_Legacy, a)
	if server == nil { return manager_line("out of memory") }
	if !manager_legacy_init(server, allow, root, fence.run_id, fence.revision, graphql_manager_perform, &guard) || !manager_legacy_mount_ok(server) {
		return manager_refused(.Unavailable, command.action, a)
	}
	server.faults = mj.faults_from_env()
	// The one-shot lifecycle of the served host, without a listener.
	session := &server.session
	defer {
		_ = rs.rs_stop(session)
		for _ in 0 ..< 4 {
			if !rs.rs_release(session) { break }
		}
	}
	if !rs.rs_prepare(session, true) || !rs.rs_bind(session, true) || !rs.rs_begin(session) || !rs.rs_identify(session, true) {
		return manager_refused(.Unavailable, command.action, a)
	}
	defer _ = rs.rs_finish(session, true)
	body, encoded := gmc.encode(command, inputs, a)
	if !encoded { return manager_line("out of memory") }
	response, err := manager_legacy_execute_proc(rawptr(server), manager_legacy_principal(server), body, manager_legacy_limits(), a)
	if err != .None { return manager_line(gmc.DEFAULT_ERROR_CODE + ":" + gmc.DEFAULT_ERROR_MESSAGE) }
	defer gql.destroy_response(&response, a)
	selected, refused := gmc.decode(response.body, command.action, a)
	if refused != "" { return manager_line(refused) }
	return manager_print(gmc.render(selected, command.text, a), 0)
}
