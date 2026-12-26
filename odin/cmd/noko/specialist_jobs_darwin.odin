package main

// Host of the specialist job leaves: argv, paths, catalog admission, output and
// exit codes. See docs/migration/noko-cli-specialist-lifecycle.md.

import catalog "../../catalog"
import flowrun "../../flowrun"
import pdfcli "../../pdfcli"
import sc "../../specialistcatalog"
import cli "../../specialistcli"
import host "../../specialisthost"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

@(private = "file")
CONFIG_LIMIT :: 1024 * 1024

@(private)
job_error :: proc(message: string) -> int {
	_ = pdfcli.write_all(.Err, fmt.tprintf("specialist: %s\n", message))
	return 1
}

@(private)
job_status_text :: proc(status: host.Status) -> string {
	switch status {
	case .Ok: return ""
	case .Absent: return "not found"
	case .Unsafe_Path: return "unsafe state path"
	case .Foreign_Store: return "foreign or damaged state store"
	case .Store_Failed: return "state store failed"
	case .Not_Found: return "not found"
	case .Invalid_Transition: return "invalid state transition"
	case .Conflict: return "request conflicts with prior request"
	case .Version_Conflict: return "task version conflict"
	case .Delivery_Fence: return "delivery fence refused"
	case .Lease_Held: return "specialist service lease is held"
	case .Invalid_Launch_Phase: return "invalid launch phase"
	}
	return "refused"
}

@(private)
job_reply :: proc(text: string) -> int {
	when ODIN_TEST {
		if job_reply_sent != nil {
			strings.write_string(job_reply_sent, text)
			return 0
		}
	}
	if !pdfcli.write_all(.Out, text) {return job_error("writing the result failed")}
	return 0
}

// Test seam: when set, receives the replies instead of standard output.
// lifetime: a test owns the builder and clears the seam before the builder ends.
// The seam belongs to the thread that set it.
when ODIN_TEST {
	@(private, thread_local)
	job_reply_sent: ^strings.Builder
}

// Whether the job root and a catalog directory are separate trees. The zero value
// is not an acceptance.
@(private)
Job_Apart :: enum u8 {
	Unknown, // a stat failed, so nothing is proven
	Apart,
	Overlaps,
	Out_Of_Memory,
}

// Follows links like stat(2) and returns .NONE or the reason it failed.
// lifetime: path and st are borrowed for this call only.
@(private)
Job_Stat :: proc(path: cstring, st: ^posix.stat_t) -> posix.Errno

// Follows links like realpath(3) and returns .NONE or the reason it failed.
// lifetime: path and resolved are borrowed for this call only.
@(private)
Job_Resolve :: proc(path: cstring, resolved: ^[posix.PATH_MAX]u8) -> posix.Errno

// What the path checks and the config read allocate from and ask, and what a
// submission encodes its stored request and its reply into.
@(private)
Job_Probe :: struct {
	scratch: mem.Allocator,
	stat:    Job_Stat,
	resolve: Job_Resolve,
	request: mem.Allocator,
	reply:   mem.Allocator,
}

// Test seam: a set member replaces an allocator, which is otherwise the
// temporary one, stat(2) or realpath(3).
// lifetime: a test owns the data of the allocator and clears the seam before it
// ends. The seam belongs to the thread that set it.
when ODIN_TEST {
	@(private, thread_local)
	job_probe_seam: Job_Probe
}

@(private)
job_stat :: proc(path: cstring, st: ^posix.stat_t) -> posix.Errno {
	if posix.stat(path, st) == .OK {return .NONE}
	return posix.errno()
}

@(private)
job_resolve :: proc(path: cstring, resolved: ^[posix.PATH_MAX]u8) -> posix.Errno {
	if posix.realpath(path, raw_data(resolved[:])) != nil {return .NONE}
	return posix.errno()
}

@(private)
job_probe :: proc() -> Job_Probe {
	temporary := context.temp_allocator
	probe := Job_Probe{scratch = temporary, stat = job_stat, resolve = job_resolve, request = temporary, reply = temporary}
	when ODIN_TEST {
		if job_probe_seam.scratch.procedure != nil {probe.scratch = job_probe_seam.scratch}
		if job_probe_seam.stat != nil {probe.stat = job_probe_seam.stat}
		if job_probe_seam.resolve != nil {probe.resolve = job_probe_seam.resolve}
		if job_probe_seam.request.procedure != nil {probe.request = job_probe_seam.request}
		if job_probe_seam.reply.procedure != nil {probe.reply = job_probe_seam.reply}
	}
	return probe
}

// A component that is not there cannot be any directory.
@(private)
job_missing :: proc(code: posix.Errno) -> bool {
	return code == .ENOENT || code == .ENOTDIR
}

// Inodes are compared for every existing prefix of path, so case aliases and
// links are caught too.
@(private = "file")
job_prefix_relation :: proc(path, directory: string, probe: Job_Probe) -> Job_Apart {
	target, st: posix.stat_t
	name, failed := strings.clone_to_cstring(directory, probe.scratch)
	if failed != nil {return .Out_Of_Memory}
	if code := probe.stat(name, &target); code != .NONE {
		return .Apart if job_missing(code) else .Unknown
	}
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' {continue}
		name, failed = strings.clone_to_cstring(path[:i], probe.scratch)
		if failed != nil {return .Out_Of_Memory}
		if code := probe.stat(name, &st); code != .NONE {
			if job_missing(code) {continue}
			return .Unknown
		}
		if st.st_dev == target.st_dev && st.st_ino == target.st_ino {return .Overlaps}
	}
	return .Apart
}

@(private)
job_roots_apart :: proc(job, directory: string) -> Job_Apart {
	if catalog_run_nested(job, directory) {return .Overlaps}
	probe := job_probe()
	if found := job_prefix_relation(job, directory, probe); found != .Apart {return found}
	return job_prefix_relation(directory, job, probe)
}

// An empty reason means that job is apart from every tree. fatal means that this
// could not be decided, which says nothing about the job. Reasons are static.
@(private)
job_roots_reason :: proc(job: string, trees: []string) -> (reason: string, fatal: bool) {
	for tree in trees {
		switch job_roots_apart(job, tree) {
		case .Apart:
		case .Overlaps: return "state root overlaps the workflow catalog", false
		case .Unknown: return ROOTS_UNKNOWN, true
		case .Out_Of_Memory: return OUT_OF_MEMORY, true
		}
	}
	return "", false
}

// The exact file text, from the scratch allocator of the probe. Anything but a
// bounded regular UTF-8 file that was read and closed without error is refused.
@(private)
job_read_config :: proc(path: string) -> (string, bool) {
	scratch := job_probe().scratch
	name, unnamed := strings.clone_to_cstring(path, scratch)
	if unnamed != nil {return "", false}
	fd := posix.open(name, {.NONBLOCK, .CLOEXEC}, {})
	if fd < 0 {return "", false}
	text, read := job_read_open(fd, scratch)
	// The one close. It is not repeated after an error.
	if posix.close(fd) != .OK || !read {return "", false}
	return text, true
}

@(private = "file")
job_read_open :: proc(fd: posix.FD, scratch: mem.Allocator) -> (string, bool) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) || st.st_size < 0 || st.st_size > CONFIG_LIMIT {return "", false}
	data, failed := make([]u8, int(st.st_size) + 1, scratch)
	if failed != nil {return "", false}
	used := 0
	for used < len(data) {
		n := posix.read(fd, raw_data(data[used:]), uint(int(len(data)) - used))
		if n < 0 {
			if posix.errno() == .EINTR {continue}
			return "", false
		}
		if n == 0 {break}
		used += int(n)
	}
	text := string(data[:used])
	return text, used == int(st.st_size) && utf8.valid_string(text)
}

// Catalog locks do not wait. A running service admits a job right after its
// submit commits, so a second submit often meets that short hold.
@(private = "file")
ADMIT_ATTEMPTS :: 100
@(private = "file")
ADMIT_WAIT :: 20 * time.Millisecond

// The message of a transport for a {{message}} literal. refused is set when the
// workflow does not compile with it.
@(private)
Job_Message :: struct {
	text:    string,
	refused: bool,
	// Test seam: when set, holds what the message is decoded into and filled
	// with, in place of the temporary allocator. lifetime: the caller owns its
	// data for the whole preflight.
	memory:  mem.Allocator,
}

// How one admission ended. The zero value is a plain refusal. Out_Of_Memory is
// not a verdict on the job: the caller must not skip it and continue.
@(private)
Job_Admission :: enum u8 {
	Refused,
	Admitted,
	Out_Of_Memory,
}

@(private = "file")
job_refusal :: proc(failed: catalog.Error) -> Job_Admission {
	return .Out_Of_Memory if failed == .Out_Of_Memory else .Refused
}

// Admits one active user owned head through the public catalog API and releases
// every catalog lock before returning. A plan is compiled from the verified
// bytes only when asked, with plans, and the caller releases it. A busy catalog is tried
// again: it waits up to two seconds in total, besides the attempts themselves.
// Every other refusal is final at once.
@(private)
job_admit_workflow :: proc(config_root, store_root, workflow: string, plan: ^^flowrun.Plan = nil, message: ^Job_Message = nil, plans := context.allocator) -> (binding: host.Binding, result: Job_Admission) {
	for attempt in 1 ..= ADMIT_ATTEMPTS {
		admitted, done, busy := job_admit_once(config_root, store_root, workflow, plan, message, plans)
		if !busy || attempt == ADMIT_ATTEMPTS {return admitted, done}
		time.sleep(ADMIT_WAIT)
	}
	return {}, .Refused
}

@(private = "file")
job_admit_once :: proc(config_root, store_root, workflow: string, plan: ^^flowrun.Plan, message: ^Job_Message, plans: mem.Allocator) -> (binding: host.Binding, result: Job_Admission, busy: bool) {
	config_fd := catalog_directory(config_root)
	if config_fd < 0 {return {}, .Refused, false}
	defer _ = posix.close(posix.FD(config_fd))
	store_fd := catalog_directory(store_root)
	if store_fd < 0 {return {}, .Refused, false}
	defer _ = posix.close(posix.FD(store_fd))
	config_stat, store_stat: posix.stat_t
	if posix.fstat(posix.FD(config_fd), &config_stat) != .OK || posix.fstat(posix.FD(store_fd), &store_stat) != .OK {return {}, .Refused, false}
	root := catalog.Verified_Root {
		store_fd      = store_fd,
		config_fd     = config_fd,
		device        = u64(store_stat.st_dev),
		inode         = u64(store_stat.st_ino),
		config_device = u64(config_stat.st_dev),
		config_inode  = u64(config_stat.st_ino),
	}
	caller := catalog.Caller{principal = "local", read = true, source = true}
	sequence: i64
	authority: [16]u8
	{
		reader, opened := catalog.open_reader(root)
		if opened != .None {return {}, job_refusal(opened), opened == .Busy}
		defer _ = catalog.close(&reader)
		set, listed := catalog.enumerate_active(&reader, caller, context.allocator)
		if listed != .None {return {}, job_refusal(listed), listed == .Busy}
		defer catalog.release_published(&set)
		authority = set.authority
		found := false
		for &entry in set.entries[:set.count] {
			if string(entry.id[:entry.id_len]) == workflow {
				sequence, found = entry.sequence, true
			}
		}
		if !found {return {}, .Refused, false}
	}
	owner, opened := catalog.open(root, .Existing, context.allocator)
	if opened != .None {return {}, job_refusal(opened), opened == .Busy}
	expected := catalog.Snapshot{authority = authority, id = workflow, sequence = sequence}
	selection, selected := catalog.select_durable(&owner, caller, expected, nil, {}, context.allocator)
	if selected != .None {
		_ = catalog.close(&owner)
		return {}, job_refusal(selected), selected == .Busy
	}
	checked := catalog.durable_check(&selection)
	revision := selection.revision
	instance := selection.instance
	compiled: ^flowrun.Plan
	code := flowrun.Code.None
	if plan != nil && checked == .None {compiled, code = flowrun.plan_compile(selection.bytes, plans)}
	// The message goes into the verified bytes after they compiled unchanged, and
	// the result is compiled again. It is never cut.
	if message != nil && checked == .None && code == .None && plan != nil {
		context.temp_allocator = message.memory if message.memory.procedure != nil else context.temp_allocator
		text := strings.builder_make(context.temp_allocator)
		filled, understood := cli.fill_message(string(selection.bytes), message.text, &text)
		if filled || !understood {
			flowrun.plan_release(&compiled)
			// The source compiled, so only memory can fail the filling. A
			// partial text is never compiled.
			if !understood {
				code = .Out_Of_Memory
			} else {
				compiled, code = flowrun.plan_compile(transmute([]u8)strings.to_string(text), plans)
				message.refused = code != .None && code != .Out_Of_Memory
			}
		}
	}
	released := catalog.durable_release(&selection)
	// Lack of memory comes before every other verdict and is never retried.
	if code == .Out_Of_Memory || checked == .Out_Of_Memory || released == .Out_Of_Memory {
		flowrun.plan_release(&compiled)
		return {}, .Out_Of_Memory, false
	}
	refused := message != nil && message.refused
	if checked != .None || released != .None || code != .None || refused {
		flowrun.plan_release(&compiled)
		return {}, .Refused, checked == .Busy
	}
	// The strings are checked before anything is published: a failed encoding
	// would leave a binding that names nothing.
	authority_hex, authority_ok := job_hex(authority[:])
	revision_hex, revision_ok := job_hex(revision[:])
	instance_hex, instance_ok := job_hex(instance[:])
	if !authority_ok || !revision_ok || !instance_ok {
		flowrun.plan_release(&compiled)
		return {}, .Out_Of_Memory, false
	}
	if plan != nil {plan^ = compiled}
	return host.Binding {
			config_root = config_root,
			store_root = store_root,
			authority = authority_hex,
			workflow = workflow,
			sequence = sequence,
			revision = revision_hex,
			instance = instance_hex,
		},
		.Admitted,
		false
}

// Test seam: allocates the digit strings of a binding instead of the temporary
// allocator when its procedure is set.
// lifetime: a test owns the data of the allocator and clears the seam before it
// ends. The seam belongs to the thread that set it.
when ODIN_TEST {
	@(private, thread_local)
	job_hex_allocator: mem.Allocator
}

// Exactly two lowercase hex digits for each byte, from the temporary allocator.
@(private = "file")
job_hex :: proc(bytes: []u8) -> (string, bool) {
	allocator := context.temp_allocator
	when ODIN_TEST {
		if job_hex_allocator.procedure != nil {allocator = job_hex_allocator}
	}
	digits, failed := hex.encode(bytes, allocator)
	if failed != nil || len(digits) != 2 * len(bytes) {return "", false}
	for digit in digits {
		switch digit {
		case '0' ..= '9', 'a' ..= 'f':
		case: return "", false
		}
	}
	return string(digits), true
}

@(private)
job_submit :: proc(command: ^cli.Command, cwd, job_root: string) -> int {
	if .Workflow not_in command.present {return job_error("--workflow is required")}
	if .Specialist_Config not_in command.present {return job_error("--specialist-config is required")}
	if command.id == "" || !utf8.valid_string(command.id) {return job_error("invalid request id")}
	catalog_value := command.values[.Catalog_Root] if .Catalog_Root in command.present else "state"
	scratch := job_probe().scratch
	store_root, store_found := sc.resolve_path_checked(cwd, catalog_value, scratch)
	config_root, config_found := sc.resolve_path_checked(cwd, ".noko/config", scratch)
	if store_found == .Out_Of_Memory || config_found == .Out_Of_Memory {return job_error(OUT_OF_MEMORY)}
	if store_found != .Ok || config_found != .Ok {return job_error("unsafe catalog path")}
	if reason, _ := job_roots_reason(job_root, {store_root, config_root}); reason != "" {return job_error(reason)}
	config_path, path_found := sc.resolve_path_checked(cwd, command.values[.Specialist_Config], scratch)
	if path_found == .Out_Of_Memory {return job_error(OUT_OF_MEMORY)}
	if path_found != .Ok {return job_error("unsafe specialist config path")}
	config, read := job_read_config(config_path)
	if !read {return job_error("cannot read specialist config")}
	variables := strings.builder_make(context.temp_allocator)
	source := command.values[.Variables] if .Variables in command.present else "{}"
	if !cli.canonical(source, &variables) {return job_error("invalid variables JSON")}
	binding, admitted := job_admit_workflow(config_root, store_root, command.values[.Workflow])
	if admitted == .Out_Of_Memory {return job_error("out of memory")}
	if admitted != .Admitted {return job_error("workflow selection failed")}
	// The stored request is complete or nothing is written.
	body := strings.builder_make(job_probe().request)
	if !cli.payload_checked(&body, command.values[.Workflow], config, strings.to_string(variables)) {return job_error(OUT_OF_MEMORY)}
	store, status := host.open_store(job_root, .Create, catalog_directory)
	if status != .Ok {return job_error(job_status_text(status))}
	defer host.close_store(&store)
	created, submitted := host.submit(&store, command.id, "cli", strings.to_string(body), binding)
	if submitted != .Ok {return job_error(job_status_text(submitted))}
	// The job is committed. A shortened reply is never sent; the same id then
	// reports created false.
	b := strings.builder_make(job_probe().reply)
	if !cli.submit_reply(&b, command.id, created) {return job_error(OUT_OF_MEMORY)}
	return job_reply(strings.to_string(b))
}

@(private = "file")
job_task_reply :: proc(id: string, task: host.Task) -> int {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"owner":`)
	if task.has_owner {
		cli.write_string(&b, task.owner)
	} else {
		strings.write_string(&b, "null")
	}
	strings.write_string(&b, `,"state":`)
	cli.write_string(&b, task.state)
	strings.write_string(&b, `,"taskId":`)
	cli.write_string(&b, id)
	fmt.sbprintf(&b, ",\"version\":%d}}\n", task.version)
	return job_reply(strings.to_string(b))
}

@(private = "file")
job_reconcile :: proc(command: ^cli.Command, job_root: string) -> int {
	delivery := .Event_Id in command.present
	dispatch := .Task_Id in command.present
	number: i64
	if delivery || dispatch {
		option := cli.Option.Expected_Generation if delivery else cli.Option.Expected_Version
		parsed, ok := cli.parse_i64(command.values[option])
		if !ok {return job_error(fmt.tprintf("invalid %s", cli.OPTION_NAMES[option]))}
		number = parsed
	}
	store, status := host.open_store(job_root, .Write, catalog_directory)
	if status == .Absent && !delivery && !dispatch {
		return job_reply("{\"fenced\":0,\"runningDispatchesRequireRecovery\":0}\n")
	}
	if status != .Ok {return job_error(job_status_text(status))}
	defer host.close_store(&store)
	b := strings.builder_make(context.temp_allocator)
	switch {
	case delivery:
		event := command.values[.Event_Id]
		settled := host.reconcile_delivery(&store, event, number, command.values[.Remote_Receipt_Id])
		if settled != .Ok {return job_error(job_status_text(settled))}
		strings.write_string(&b, `{"eventId":`)
		cli.write_string(&b, event)
		strings.write_string(&b, ",\"reconciled\":true}\n")
	case dispatch:
		task := command.values[.Task_Id]
		settled := host.reconcile_dispatch(&store, task, command.values[.Request_Id], number, command.values[.Outcome], command.values[.Evidence])
		if settled != .Ok {return job_error(job_status_text(settled))}
		strings.write_string(&b, `{"reconciled":true,"taskId":`)
		cli.write_string(&b, task)
		strings.write_string(&b, "}\n")
	case:
		// Finishes the cancels of jobs that never started. The reply has no field
		// for them, as in the source.
		if _, cancelled := host.settle_cancelled(&store); cancelled != .Ok {return job_error(job_status_text(cancelled))}
		fenced, running, settled := host.fence(&store)
		if settled != .Ok {return job_error(job_status_text(settled))}
		fmt.sbprintf(&b, "{{\"fenced\":%d,\"runningDispatchesRequireRecovery\":%d}}\n", fenced, running)
	}
	return job_reply(strings.to_string(b))
}

// The default sessions directory ignores NOKO_STATE_DIR as the source did.
@(private = "file")
job_state_root :: proc(command: ^cli.Command, base: string) -> (string, bool) {
	if .State_Root in command.present {
		return sc.resolve_path(base, command.values[.State_Root], context.temp_allocator)
	}
	home, found := os.lookup_env_alloc("HOME", context.temp_allocator)
	if !found || len(home) == 0 || home[0] != '/' {return "", false}
	return sc.resolve_path(home, ".noko/nokoapp/sessions", context.temp_allocator)
}

specialist_jobs_main :: proc(tail: []string) -> int {
	command, ok := cli.parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, "specialist: invalid specialist arguments\n")
		return 2
	}
	if command.help {
		b := strings.builder_make(context.temp_allocator)
		cli.usage(command.leaf, &b)
		return job_reply(strings.to_string(b))
	}
	buffer: [CATALOG_PATH_MAX + 1]u8
	if posix.getcwd(raw_data(buffer[:]), len(buffer)) == nil {return job_error("unsafe working directory")}
	cwd := string(cstring(&buffer[0]))
	if .Working_Dir in command.present {
		resolved, fine := sc.resolve_path(cwd, command.values[.Working_Dir], context.temp_allocator)
		if !fine {return job_error("unsafe working directory")}
		cwd = resolved
	}
	job_root, rooted := job_state_root(&command, cwd)
	if !rooted {return job_error("unsafe state path")}
	switch command.leaf {
	case .Submit:
		return job_submit(&command, cwd, job_root)
	case .Reconcile:
		return job_reconcile(&command, job_root)
	case .Execute:
		return specialist_execute(&command, cwd, job_root)
	case .Serve:
		return specialist_serve(&command, cwd, job_root)
	case .Smoke:
		store, status := host.open_store(job_root, .Create, catalog_directory)
		if status != .Ok {return job_error(job_status_text(status))}
		defer host.close_store(&store)
		if checked := host.smoke(&store); checked != .Ok {return job_error(job_status_text(checked))}
		return job_reply("{\"state\":\"running\",\"store\":\"ok\",\"version\":2}\n")
	case .Status, .Cancel:
		access := host.Access.Read if command.leaf == .Status else host.Access.Write
		store, status := host.open_store(job_root, access, catalog_directory)
		if status != .Ok {return job_error(job_status_text(status))}
		defer host.close_store(&store)
		task: host.Task
		if command.leaf == .Status {
			task, status = host.task_read(&store, command.id)
		} else {
			task, status = host.cancel(&store, command.id)
		}
		if status != .Ok {return job_error(job_status_text(status))}
		return job_task_reply(command.id, task)
	}
	return 2
}
