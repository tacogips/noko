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

@(private)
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

@(private)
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
	classifier: ^Classifier_Shape,
	classifier_ids: []string,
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

// The immutable facts of one selection, kept so that a later job of the same
// pass need not enumerate the catalog again. Nothing is trusted from them: the
// head, the publication rule, the authority and both digests are read again.
@(private)
Job_Fact :: struct {
	authority:          [16]u8,
	sequence:           i64,
	revision, instance: catalog.Digest,
}

// The selections of one pass by both roots and the workflow. lifetime: the pass
// owns the map and its keys, in the allocator the map was made with.
@(private)
Job_Selections :: struct {
	facts: map[string]Job_Fact,
}

// Catalog enumerations made by this thread.
when ODIN_TEST {
	@(private, thread_local)
	job_scans: int
}

@(private = "file")
job_selection_key :: proc(config_root, store_root, workflow: string) -> (string, bool) {
	key, error := strings.concatenate({config_root, "\x00", store_root, "\x00", workflow}, context.temp_allocator)
	return key, error == nil && len(key) == len(config_root) + len(store_root) + len(workflow) + 2
}

// A fact that cannot be kept is selected again by the next job.
@(private = "file")
job_remember :: proc(selections: ^Job_Selections, key: string, fact: Job_Fact) {
	if kept, found := &selections.facts[key]; found {
		kept^ = fact
		return
	}
	allocator := selections.facts.allocator
	owned, error := strings.clone(key, allocator)
	if error != nil || len(owned) != len(key) {return}
	if _, failed := map_insert(&selections.facts, owned, fact); failed != nil {delete(owned, allocator)}
}

// Admits one active user owned head through the public catalog API and releases
// every catalog lock before returning. A plan is compiled from the verified
// bytes only when asked, with plans, and the caller releases it. A busy catalog is tried
// again: it waits up to two seconds in total, besides the attempts themselves.
// Every other refusal is final at once. With selections a workflow that an
// earlier call admitted is not enumerated again while its head stands.
@(private)
job_admit_workflow :: proc(config_root, store_root, workflow: string, plan: ^^flowrun.Plan = nil, message: ^Job_Message = nil, plans := context.allocator, selections: ^Job_Selections = nil) -> (binding: host.Binding, result: Job_Admission) {
	key: string
	keyed: bool
	if selections != nil {key, keyed = job_selection_key(config_root, store_root, workflow)}
	for attempt := 1; attempt <= ADMIT_ATTEMPTS; attempt += 1 {
		known: Maybe(Job_Fact)
		if keyed {
			if fact, found := selections.facts[key]; found {known = fact}
		}
		fact: Job_Fact
		admitted, done, busy, stale := job_admit_once(config_root, store_root, workflow, plan, message, plans, known, &fact)
		if stale {
			// The head moved since it was read: it is selected afresh.
			owned, _ := delete_key(&selections.facts, key)
			delete(owned, selections.facts.allocator)
			attempt -= 1
			continue
		}
		if done == .Admitted && keyed {job_remember(selections, key, fact)}
		if !busy || attempt == ADMIT_ATTEMPTS {return admitted, done}
		time.sleep(ADMIT_WAIT)
	}
	return {}, .Refused
}

// Which release of an admission a test breaks. Held is the release of a catalog
// that was kept.
@(private)
Job_Release :: enum u8 {
	Reader,
	Selection,
	Owner,
	Config_Root,
	Store_Root,
	Held,
}

// A release in fail is made and then reports an error. One in retain is not
// made: the catalog owner stays open. roots_closed counts the closes of roots.
@(private)
Job_Release_Faults :: struct {
	fail, retain: bit_set[Job_Release],
	roots_closed: int,
}

// lifetime: a test owns the value and clears the seam before it ends. The seam
// belongs to the thread that set it.
when ODIN_TEST {
	@(private, thread_local)
	job_release_seam: ^Job_Release_Faults
}

// A catalog owner whose SQLite did not close, with the two roots it stands on.
// The owner is closed before either root.
// lifetime: the admitting thread holds it until a later admission on that
// thread has closed the owner, or until the process ends.
@(private)
Job_Held :: struct {
	owner:             catalog.Owner,
	config_fd, store_fd: i32,
	live:              bool,
}

@(private, thread_local)
job_held: Job_Held

@(private = "file")
job_close_owner :: proc(owner: ^catalog.Owner, which: Job_Release) -> catalog.Close_State {
	when ODIN_TEST {
		if f := job_release_seam; f != nil && which in f.retain {return .Retained}
	}
	state, _ := catalog.close_checked(owner)
	when ODIN_TEST {
		if f := job_release_seam; f != nil && which in f.fail && state == .Closed {return .Cleanup_Failed}
	}
	return state
}

// Consumes the selection. Retained leaves its owner open.
@(private = "file")
job_close_selection :: proc(selection: ^catalog.Durable_Selection) -> catalog.Close_State {
	when ODIN_TEST {
		if f := job_release_seam; f != nil && .Selection in f.retain {
			// The pin and the bytes are released; the owner is left as a busy
			// SQLite would leave it.
			selection.owner = nil
			_, _ = catalog.durable_release_checked(selection)
			return .Retained
		}
	}
	state, err := catalog.durable_release_checked(selection)
	// A pin that did not close is a failed release of a consumed owner.
	if state == .Closed && err != .None {state = .Cleanup_Failed}
	when ODIN_TEST {
		if f := job_release_seam; f != nil && .Selection in f.fail && state == .Closed {return .Cleanup_Failed}
	}
	return state
}

// The descriptor is closed once whatever it reports.
@(private = "file")
job_close_root :: proc(fd: i32, which: Job_Release) -> bool {
	closed := posix.close(posix.FD(fd)) == .OK
	when ODIN_TEST {
		if f := job_release_seam; f != nil {
			f.roots_closed += 1
			if which in f.fail {return false}
		}
	}
	return closed
}

// Closes a catalog kept from an earlier admission. false means that it is still
// open, so no other admission may start. A failed descriptor release belongs to
// the admission that was already refused.
@(private)
job_release_held :: proc() -> bool {
	if !job_held.live {return true}
	if job_close_owner(&job_held.owner, .Held) == .Retained {return false}
	_ = job_close_root(job_held.config_fd, .Config_Root)
	_ = job_close_root(job_held.store_fd, .Store_Root)
	job_held = {}
	return true
}

// One attempt. Nothing is published unless every catalog lock and both roots
// were released. busy is set only when the release was complete, so a retry
// never meets a fence of its own; stale only then too, and only for known.
@(private = "file")
job_admit_once :: proc(config_root, store_root, workflow: string, plan: ^^flowrun.Plan, message: ^Job_Message, plans: mem.Allocator, known: Maybe(Job_Fact), fact: ^Job_Fact) -> (binding: host.Binding, result: Job_Admission, busy, stale: bool) {
	if !job_release_held() {return {}, .Refused, false, false}
	config_fd := catalog_directory(config_root)
	if config_fd < 0 {return {}, .Refused, false, false}
	store_fd := catalog_directory(store_root)
	if store_fd < 0 {
		_ = job_close_root(config_fd, .Config_Root)
		return {}, .Refused, false, false
	}
	compiled: ^flowrun.Plan
	kept: catalog.Owner
	binding, result, busy, stale = job_admit_under(config_fd, store_fd, workflow, plan != nil, &compiled, &kept, message, plans, known, fact)
	refusal := Job_Admission.Out_Of_Memory if result == .Out_Of_Memory else Job_Admission.Refused
	if kept.db != nil {
		job_held = {kept, config_fd, store_fd, true}
		flowrun.plan_release(&compiled)
		return {}, refusal, false, false
	}
	config_closed := job_close_root(config_fd, .Config_Root)
	store_closed := job_close_root(store_fd, .Store_Root)
	if !config_closed || !store_closed {
		flowrun.plan_release(&compiled)
		return {}, refusal, false, false
	}
	if result != .Admitted {return {}, result, busy, stale}
	binding.config_root, binding.store_root, binding.workflow = config_root, store_root, workflow
	if plan != nil {plan^ = compiled}
	return binding, .Admitted, false, false
}

// The catalog work of one attempt below two open roots, which stay the
// caller's. kept receives an owner whose SQLite did not close. compiled_out
// receives the plan, which is set only with Admitted. The binding lacks the
// three names of the caller. With known the catalog is not enumerated, and stale
// says that the head is no longer what known records.
@(private = "file")
job_admit_under :: proc(config_fd, store_fd: i32, workflow: string, wanted: bool, compiled_out: ^^flowrun.Plan, kept: ^catalog.Owner, message: ^Job_Message, plans: mem.Allocator, known: Maybe(Job_Fact), fact: ^Job_Fact) -> (binding: host.Binding, result: Job_Admission, busy, stale: bool) {
	config_stat, store_stat: posix.stat_t
	if posix.fstat(posix.FD(config_fd), &config_stat) != .OK || posix.fstat(posix.FD(store_fd), &store_stat) != .OK {return {}, .Refused, false, false}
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
	digests: Maybe(catalog.Digest_Pair)
	remembered, reused := known.?
	if reused {
		authority, sequence = remembered.authority, remembered.sequence
		digests = catalog.Digest_Pair{remembered.revision, remembered.instance}
	} else {
		when ODIN_TEST {job_scans += 1}
		reader, opened := catalog.open_reader(root)
		if opened != .None {return {}, job_refusal(opened), opened == .Busy, false}
		set, listed := catalog.enumerate_active(&reader, caller, context.allocator)
		found := false
		if listed == .None {
			authority = set.authority
			for &entry in set.entries[:set.count] {
				if string(entry.id[:entry.id_len]) == workflow {
					sequence, found = entry.sequence, true
				}
			}
			catalog.release_published(&set)
		}
		closed := job_close_owner(&reader, .Reader)
		if closed == .Retained {kept^ = reader}
		if listed != .None {return {}, job_refusal(listed), listed == .Busy && closed == .Closed, false}
		if closed != .Closed || !found {return {}, .Refused, false, false}
	}
	owner, opened := catalog.open(root, .Existing, context.allocator)
	if opened != .None {return {}, job_refusal(opened), opened == .Busy, false}
	expected := catalog.Snapshot{authority = authority, id = workflow, sequence = sequence}
	selection, selected := catalog.select_durable(&owner, caller, expected, digests, {}, context.allocator)
	if selected != .None {
		closed := job_close_owner(&owner, .Owner)
		if closed == .Retained {kept^ = owner}
		moved := reused && closed == .Closed && selected != .Busy && selected != .Out_Of_Memory
		return {}, job_refusal(selected), selected == .Busy && closed == .Closed, moved
	}
	// Without a listing the publication rule is asked of the head itself.
	checked := catalog.durable_publishable(&selection) if reused else catalog.durable_check(&selection)
	selection_revision := selection.revision
	selection_instance := selection.instance
	compiled: ^flowrun.Plan
	code := flowrun.Code.None
	if wanted && checked == .None {compiled, code = flowrun.plan_compile(selection.bytes, plans)}
	// The message goes into the verified bytes after they compiled unchanged, and
	// the result is compiled again. It is never cut.
	if message != nil && checked == .None && code == .None && wanted {
		context.temp_allocator = message.memory if message.memory.procedure != nil else context.temp_allocator
		if message.classifier != nil {
			code = classifier_fill_plan(&compiled, selection.bytes, message, plans)
		} else {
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
	}
	released := job_close_selection(&selection)
	if released == .Retained {kept^ = owner}
	// Lack of memory comes before every other verdict and is never retried.
	if code == .Out_Of_Memory || checked == .Out_Of_Memory {
		flowrun.plan_release(&compiled)
		return {}, .Out_Of_Memory, false, false
	}
	refused := message != nil && message.refused
	if checked != .None || released != .Closed || code != .None || refused {
		flowrun.plan_release(&compiled)
		moved := reused && released == .Closed && (checked == .Missing || checked == .Conflict)
		return {}, .Refused, checked == .Busy && released == .Closed, moved
	}
	// The strings are checked before anything is published: a failed encoding
	// would leave a binding that names nothing.
	authority_hex, authority_ok := job_hex(authority[:])
	revision_hex, revision_ok := job_hex(selection_revision[:])
	instance_hex, instance_ok := job_hex(selection_instance[:])
	if !authority_ok || !revision_ok || !instance_ok {
		flowrun.plan_release(&compiled)
		return {}, .Out_Of_Memory, false, false
	}
	fact^ = {authority, sequence, selection_revision, selection_instance}
	compiled_out^ = compiled
	return host.Binding {
			authority = authority_hex,
			sequence = sequence,
			revision = revision_hex,
			instance = instance_hex,
		},
		.Admitted,
		false,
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
job_task_reply :: proc(id: string, task: host.Task, classifier: host.Classifier_Selection) -> int {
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
	fmt.sbprintf(&b, ",\"version\":%d", task.version)
	if classifier.phase != "" {
		strings.write_string(&b, `,"classification":{"state":`)
		cli.write_string(&b, classifier.phase)
		if classifier.reason != "" {
			strings.write_string(&b, `,"reason":`)
			cli.write_string(&b, classifier.reason)
		}
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "}\n")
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
		classifier: host.Classifier_Selection
		if command.leaf == .Status {
			classifier, status = host.classifier_status(&store, command.id)
			if status != .Ok {return job_error(job_status_text(status))}
		}
		return job_task_reply(command.id, task, classifier)
	}
	return 2
}
