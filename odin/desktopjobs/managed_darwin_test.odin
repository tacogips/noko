#+test
#+build darwin
package desktopjobs

import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:testing"
import app "../appmodel"
import as "../appservice"
import wh "../workerhost"

@(private = "file")
Managed_Fixture :: struct {
	guard: Generation_Guard,
	observation: Generation_Observation,
	control: Managed_Control,
	stamp: app.Desktop_Stamp,
	full_reads, name_reads, drift_read: int,
}

@(private = "file")
managed_fixture :: proc(t: ^testing.T, f: ^Managed_Fixture, j: ^Jobs, resolve: bool = true) -> bool {
	owner := Generation_Owner{
		parent = {pid = 125, birth = 4300}, caller = {0 = 1}, run_id = {0 = 2}, uid = u32(posix.geteuid()),
	}
	session := Generation_Session{0 = 9}
	pin := Generation_Pin{
		roots = {run = {device = 1, inode = 10}, workspace = {device = 1, inode = 11}, install = {device = 1, inode = 12}, home = {device = 1, inode = 13}},
		status = {
			result = .Clean, cleanup_ok = true, sidecars_ok = true,
			receipt = {root = {device = 1, inode = 12}, sequence = 1, current = {generation = {0 = 1}, digest = {0 = 2}},
				transaction = {0 = 3}},
			current = {file = {device = 1, inode = 14}, contents = {device = 1, inode = 15}, macos = {device = 1, inode = 16}, digest = {0 = 4}},
		},
		app = {file = {id = {device = 1, inode = 17}, metadata = {size = 20, mode = 0o100755, uid = owner.uid}},
			image = {dev = 1, ino = 17, sha = {0 = 10}}},
		cli = {file = {id = {device = 1, inode = 18}, metadata = {size = 20, mode = 0o100755, uid = owner.uid}},
			image = {dev = 1, ino = 18, sha = {0 = 11}}},
	}
	pin.app.image.path_len = copy(pin.app.image.path[:], "/private/managed/Noko.app/Contents/MacOS/noko-app")
	pin.cli.image.path_len = copy(pin.cli.image.path[:], "/private/managed/Noko.app/Contents/MacOS/noko")
	for &member, i in pin.status.current.members {
		member = {kind = Generation_Member_Kind(i + 1), mode = 0o755}
	}
	pin.status.current.members[3].length, pin.status.current.members[3].digest = 20, pin.cli.image.sha
	pin.status.current.members[4].length, pin.status.current.members[4].digest = 20, pin.app.image.sha
	f.observation = {
		status = pin.status, app = pin.app.image, cli = pin.cli.image,
		names = {
			opened = pin.roots, named = pin.roots, tree = pin.status.current.file,
			contents = pin.status.current.contents, macos = pin.status.current.macos,
			app_named = pin.app.file, app_held = pin.app.file, cli_named = pin.cli.file, cli_held = pin.cli.file,
			owner = owner, lease_contended = true, channel_live = true,
		},
	}
	approval := Generation_Approval{
		review = {selected = pin.status.receipt, retained = pin.status.receipt, review = {0 = 8}},
		pin = pin, owner = owner, session = session, issued = 100, deadline = 300,
	}
	process := Generation_Process{pid = 126, birth = 4400}
	challenge := Generation_Challenge{
		entry = .Managed, handoff = true, exact_frame = true, frame_session = session, reply_session = session,
		frame_owner = owner, peer = owner, frame_child = process, spawned = process, self = process,
		frame_issued = 100, frame_deadline = 300, now = 110, resolved_app = pin.app.image, names = f.observation.names,
	}
	if !testing.expect(t, generation_approve(&f.guard, &approval, &f.observation).decision == .Approved) ||
	   !testing.expect(t, generation_exec(&f.guard, session, &f.observation).decision == .Accepted) ||
	   !testing.expect(t, generation_challenge(&f.guard, session, &challenge).decision == .Accepted) ||
	   !testing.expect(t, generation_election(&f.guard, session, &f.observation, .Elected).decision == .Accepted) {
		return false
	}
	if resolve && !testing.expect(t, generation_sibling(&f.guard, session, &f.observation, &pin.cli.image, true).decision == .Accepted) {
		return false
	}
	f.control = .Live
	f.stamp = {owner = {0 = 1}, root = {device = 1, inode = 19}, profile = {0 = 'p'}, profile_n = 1, selection_generation = 1}
	j.allocator, j.home, j.ready = context.allocator, "/private/managed-fixture", true
	j.managed_mode = true
	j.dir, j.owner, j.app_pin = -1, -1, {device = f.stamp.root.device, inode = f.stamp.root.inode}
	j.managed = {
		guard = &f.guard, session = session, user = f,
		full = proc(user: rawptr) -> (Generation_Observation, bool) {
			f := (^Managed_Fixture)(user)
			f.full_reads += 1
			observed := f.observation
			if f.full_reads == f.drift_read {observed.status.current.members[5].digest[0] ~= 1}
			return observed, true
		},
		names = proc(user: rawptr) -> (Generation_Names, bool) {
			f := (^Managed_Fixture)(user)
			f.name_reads += 1
			return f.observation.names, true
		},
		control = proc(user: rawptr) -> Managed_Control {return (^Managed_Fixture)(user).control},
	}
	j.authority = {
		user = f,
		observe = proc(user: rawptr) -> app.Desktop_Stamp {return (^Managed_Fixture)(user).stamp},
		verify = proc(_: rawptr, _: app.Desktop_Admission) -> (Reviewed, bool) {
			return {replacement = {revision = {0 = 3}, instance = {0 = 4}}}, true
		},
	}
	return true
}

@(private = "file")
managed_admission :: proc(f: ^Managed_Fixture, args: []string, mode: app.Desktop_Mode) -> app.Desktop_Admission {
	digest, _ := desktop_operation(args)
	profile, _ := app.desktop_text("p")
	identity, _ := app.desktop_text("fixture")
	return {
		ticket = 1, key = {stamp = f.stamp, section_generation = 1},
		choice = {mode = mode, operation = digest, preview = {0 = 1}, instance = {
			root = {device = 1, inode = 23}, profile = profile, identity = identity, scope = .User, revision = 1,
			birth = {revision = {0 = 1}, instance = {0 = 2}}, digests = {revision = {0 = 1}, instance = {0 = 2}},
		}},
		args = args, catalog_config_fd = -1, catalog_store_fd = -1,
	}
}

@(test)
managed_jobs_refuse_missing_or_foreign_binding_before_sibling_resolution :: proc(t: ^testing.T) {
	f: Managed_Fixture
	j: Jobs
	if !managed_fixture(t, &f, &j, false) {return}
	runtime: app.Desktop_Runtime
	supervisor: as.Supervisor
	missing, opened := open_elected_managed(nil, &runtime, &supervisor, {}, context.allocator)
	testing.expect(t, missing == nil && !opened && runtime.jobs == nil)
	wrong_binding := j.managed
	wrong_binding.session[0] ~= 1
	table, bound := open_managed_pinned(j.home, {}, j.authority, wrong_binding, context.allocator, {})
	testing.expect(t, table == nil && !bound && f.full_reads == 0)
	f.drift_read = 1
	table, bound = open_managed_pinned(j.home, {}, j.authority, j.managed, context.allocator, {})
	testing.expect(t, table == nil && !bound && f.full_reads == 1)
	view := generation_view(&f.guard)
	testing.expect(t, view.startup == .Sibling && view.life == .Stopping && view.fenced)
}

@(test)
managed_jobs_publish_only_a_matching_one_use_cursor :: proc(t: ^testing.T) {
	f: Managed_Fixture
	j: Jobs
	if !managed_fixture(t, &f, &j) {return}
	defer testing.expect(t, pending_clear(&j.pending[0], j.allocator))
	args := [?]string{"instance", "reload"}
	ad := managed_admission(&f, args[:], .Instance_Reload)
	catalog, selected := managed_select(&j, .Catalog_Run, f.stamp)
	if !testing.expect(t, selected) {return}
	testing.expect(t, managed_before_reserve(&j, catalog))
	testing.expect(t, !managed_before_reserve(&j, catalog))
	testing.expect(t, launch_managed(&j, ad, catalog, nil).state == .Refused)
	managed_abandon(&j, catalog)
	request, admitted := managed_select(&j, .Instance_Reload, f.stamp)
	if !testing.expect(t, admitted) {return}
	wrong_request := request
	wrong_request.session[0] ~= 1
	testing.expect(t, launch(&j, ad, nil).state == .Refused)
	testing.expect(t, launch_managed(&j, ad, {}, nil).state == .Refused)
	testing.expect(t, launch_managed(&j, ad, wrong_request, nil).state == .Refused)
	guard := j.managed.guard
	j.managed.guard = nil
	testing.expect(t, launch(&j, ad, nil).state == .Refused)
	testing.expect(t, launch_managed(&j, ad, request, nil).state == .Refused)
	j.managed.guard = guard

	allocator := j.allocator
	j.allocator = mem.Allocator{
		procedure = proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
			loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
			return nil, .Out_Of_Memory
		},
	}
	rejected := launch_managed(&j, ad, request, nil)
	j.allocator = allocator
	testing.expect(t, rejected.state == .Refused)
	_, found := generation_request_view(&f.guard, request)
	testing.expect(t, !found && j.last_ticket == 0)
	testing.expect(t, !j.pending[0].present && snapshot(&j, f.stamp)[0].ticket == 0)
	request, admitted = managed_select(&j, .Instance_Reload, f.stamp)
	if !testing.expect(t, admitted) {return}

	reads := f.full_reads
	if !testing.expect(t, launch_managed(&j, ad, request, nil).state == .Pending) {return}
	managed_abandon(&j, request)
	view, enqueued := generation_request_view(&f.guard, request)
	testing.expect(t, enqueued && view.next == .Before_Slot && view.ticket == ad.ticket)
	ad.ticket += 1
	testing.expect(t, launch_managed(&j, ad, request, nil).state == .Refused)
	testing.expect(t, j.last_ticket == 1 && snapshot(&j, f.stamp)[0].outcome.state == .Pending && f.full_reads == reads)
	drain(&j)
	slot_turn(&j, 0)
	_, found = generation_request_view(&f.guard, request)
	testing.expect(t, !found && snapshot(&j, f.stamp)[0].outcome.state == .Cancelled)
}

@(test)
managed_jobs_control_loss_retires_offers_and_refuses_reservation :: proc(t: ^testing.T) {
	f: Managed_Fixture
	j: Jobs
	if !managed_fixture(t, &f, &j) {return}
	args := [?]string{"workflow", "run"}
	ad := managed_admission(&f, args[:], .Catalog_Run)
	offer := Offer{
		view = {key = ad.key, target = ad.choice.instance.identity, mode = ad.choice.mode},
		start = proc(_: rawptr, _: u64, _: app.Desktop_Key, _: ^as.Signal) -> app.Desktop_Outcome {return {}},
	}
	serial, published := offer_publish(&j, offer)
	if !testing.expect(t, published && offer_snapshot(&j, f.stamp).serial == serial) {return}
	request, selected := managed_select(&j, .Catalog_Run, f.stamp)
	if !testing.expect(t, selected) {return}
	source, selected_source := managed_select(&j, .Instance_Run, f.stamp)
	if !testing.expect(t, selected_source) {return}
	// The owner's synchronous veto reaches enqueue before the service poll.
	_ = generation_lose_owner(&f.guard, j.managed.session)
	ad.choice.mode = .Instance_Run
	testing.expect(t, launch_managed(&j, ad, source, nil).state == .Refused && j.last_ticket == 0)
	testing.expect(t, !j.pending[0].present && !j.draining)
	f.control = .Lost
	managed_poll(&j)
	testing.expect(t, generation_view(&f.guard).lost && !ready(&j))
	testing.expect(t, !managed_before_reserve(&j, request))
	testing.expect(t, !managed_preflight(&j, f.stamp))
	testing.expect(t, offer_snapshot(&j, f.stamp).serial == 0)
	_, taken := offer_take(&j, serial, ad.key)
	testing.expect(t, !taken)
	managed_abandon(&j, request)
	_, present := generation_request_view(&f.guard, request)
	testing.expect(t, !present && j.last_ticket == 0)
}

@(test)
managed_jobs_catalog_reservation_rechecks_status_and_stamp :: proc(t: ^testing.T) {
	for stamp_change in ([2]bool{false, true}) {
		f: Managed_Fixture
		j: Jobs
		if !managed_fixture(t, &f, &j) {return}
		request, selected := managed_select(&j, .Catalog_Run, f.stamp)
		if !testing.expect(t, selected) {return}
		defer managed_abandon(&j, request)
		if stamp_change {
			f.stamp.selection_generation += 1
		} else {
			f.drift_read = 2
		}
		testing.expect(t, !managed_before_reserve(&j, request))
		view, found := generation_request_view(&f.guard, request)
		testing.expect(t, found && view.next == .Catalog_Before_Reserve && view.ticket == 0)
		testing.expect(t, generation_view(&f.guard).fenced && f.full_reads == 2 && j.last_ticket == 0)
	}
}

@(private = "file")
managed_directory :: proc(t: ^testing.T, path: ^[1024]u8) -> posix.FD {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil) {return -1}
	n := len(fmt.bprintf(path[:len(path)-1], "%s/managed-jobs.XXXXXXXX", string(tmp)))
	if !testing.expect(t, n < len(path)-1 && posix.mkdtemp(raw_data(path[:])) != nil) {return -1}
	dir := posix.open(cstring(raw_data(path[:])), {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if dir < 0 {_ = posix.rmdir(cstring(raw_data(path[:])))}
	return dir
}

@(test)
managed_jobs_full_service_cuts_refuse_before_slot_or_spawn :: proc(t: ^testing.T) {
	for drift in ([2]int{2, 3}) {
		f: Managed_Fixture
		j: Jobs
		if !managed_fixture(t, &f, &j) {return}
		f.drift_read = drift
		path: [1024]u8
		dir := managed_directory(t, &path)
		if !testing.expect(t, dir >= 0) {return}
		defer testing.expect(t, posix.rmdir(cstring(raw_data(path[:]))) == .OK)
		defer testing.expect(t, posix.close(dir) == .OK)
		lock := posix.openat(dir, "app.lock", {.CREAT, .EXCL, .RDWR, .CLOEXEC}, {.IRUSR, .IWUSR})
		if !testing.expect(t, lock >= 0) {return}
		defer testing.expect(t, posix.unlinkat(dir, "app.lock", {}) == .OK)
		defer testing.expect(t, posix.close(lock) == .OK)
		j.dir, j.owner = i32(dir), i32(lock)
		if drift == 3 {
			fd, made := wh.desktop_slot_open(j.dir, 0, true)
			if !testing.expect(t, made && fd >= 0) {return}
			name: [40]u8
			leaf := wh.desktop_slot_name(0, "lock", &name)
			pin, pinned := wh.desktop_file_at(j.dir, leaf, fd)
			closed := posix.close(posix.FD(fd)) == .OK
			if !testing.expect(t, pinned && closed) {return}
			j.slots[0].saved = idle_record(0, 0, pin)
		}
		defer if drift == 3 {
			name: [40]u8
			testing.expect(t, posix.unlinkat(dir, wh.desktop_slot_name(0, "lock", &name), {}) == .OK)
		}
		args := [?]string{"instance", "reload", "--store", "/private/managed-fixture/.noko/nokoapp/instances",
			"--profile", "p", "--scope", "user", "--identity", "fixture", "--if-revision", "1",
			"--definition", "/private/managed-fixture/reload.json"}
		ad := managed_admission(&f, args[:], .Instance_Reload)
		request, selected := managed_select(&j, ad.choice.mode, f.stamp)
		if !testing.expect(t, selected && launch_managed(&j, ad, request, nil).state == .Pending) {return}
		slot_turn(&j, 0)
		testing.expect(t, f.full_reads == drift && f.name_reads == 0)
		testing.expect(t, j.slots[0].pid == 0 && snapshot(&j, f.stamp)[0].outcome.state == .Refused)
		_, saved := wh.desktop_slot_read(j.dir, 0)
		testing.expect(t, saved == .Missing && generation_view(&f.guard).fenced)
		_, present := generation_request_view(&f.guard, request)
		testing.expect(t, !present)
	}
}

@(private = "file")
managed_channel_request :: proc(t: ^testing.T, f: ^Managed_Fixture, j: ^Jobs) -> bool {
	args := [?]string{"instance", "run"}
	ad := managed_admission(f, args[:], .Instance_Run)
	request, selected := managed_select(j, ad.choice.mode, f.stamp)
	if !testing.expect(t, selected && launch_managed(j, ad, request, nil).state == .Pending) {return false}
	pending, visible, _ := take_pending(j, 0)
	defer testing.expect(t, release_pending(j, &pending))
	now := wh.now_ms()
	if !testing.expect(t, now != 0 && now <= max(u64) - 60_000) {return false}
	deadline := now + 60_000
	// Seed a post-spawn cursor. No subprocess is necessary to exercise the
	// production queue and flush against a real nonblocking Darwin socket.
	b := j.managed
	if !testing.expect(t, generation_job_check_full(b.guard, request, .Before_Slot, &f.observation,
	       f.stamp, 0, 0, false).decision == .Accepted) ||
	   !testing.expect(t, generation_job_check_full(b.guard, request, .Before_Spawn, &f.observation,
	       f.stamp, now, deadline, false).decision == .Accepted) {return false}
	j.slots[0].request, j.slots[0].key, j.slots[0].last = pending.request, pending.admission.key, visible
	j.slots[0].record = {ticket = pending.admission.ticket, deadline = deadline, binding = {mode = u8(ad.choice.mode)}}
	return true
}

@(test)
managed_jobs_recheck_names_on_each_authority_queue_and_flush :: proc(t: ^testing.T) {
	phases := [3]wh.Desktop_Phase{.Intent, .Prepared_Ack, .Start_Ack}
	for cut in 0 ..= len(phases)*2 {
		f: Managed_Fixture
		j: Jobs
		if !managed_fixture(t, &f, &j) || !managed_channel_request(t, &f, &j) {return}
		path: [1024]u8
		dir := managed_directory(t, &path)
		if !testing.expect(t, dir >= 0) {return}
		defer testing.expect(t, posix.rmdir(cstring(raw_data(path[:]))) == .OK)
		defer testing.expect(t, posix.close(dir) == .OK)
		lock := posix.openat(dir, "app.lock", {.CREAT, .EXCL, .RDWR, .CLOEXEC}, {.IRUSR, .IWUSR})
		if !testing.expect(t, lock >= 0) {return}
		defer testing.expect(t, posix.unlinkat(dir, "app.lock", {}) == .OK)
		defer testing.expect(t, posix.close(lock) == .OK)
		j.dir, j.owner = i32(dir), i32(lock)
		pair, opened := wh.desktop_socket_pair()
		if !testing.expect(t, opened) {return}
		s := &j.slots[0]
		s.channel = {fd = pair[0]}
		peer := wh.Desktop_Channel{fd = pair[1]}
		defer testing.expect(t, wh.desktop_channel_close(&s.channel))
		defer testing.expect(t, wh.desktop_channel_close(&peer))
		for phase, i in phases {
			if cut == 2*i {
				f.observation.names.cli_held.metadata.generation ~= 1
				want := Generation_Decision.Refused if phase == .Intent else .Indeterminate
				testing.expect(t, slot_queue(&j, 0, phase) == want)
				testing.expect(t, !s.channel.sending && wh.desktop_quiet(&peer) && generation_view(&f.guard).fenced)
				break
			}
			if !testing.expect(t, slot_queue(&j, 0, phase) == .Accepted && wh.desktop_quiet(&peer)) {return}
			if cut == 2*i+1 {
				f.observation.names.app_named.id.inode += 1
				want := Generation_Decision.Refused if phase == .Intent else .Indeterminate
				testing.expect(t, slot_flush(&j, 0, false, false) == want)
				testing.expect(t, s.channel.sending && s.channel.write_at == 0 && wh.desktop_quiet(&peer))
				testing.expect(t, generation_view(&f.guard).fenced)
				break
			}
			if !testing.expect(t, slot_flush(&j, 0, false, false) == .Accepted) {return}
			got, state := wh.desktop_receive(&peer)
			if !testing.expect(t, state == .Ready && got.phase == phase && got.record == s.record) {return}
		}
		expected := min(cut + 1, len(phases)*2)
		testing.expect(t, f.name_reads == expected && f.full_reads == 1)
		if cut == len(phases)*2 {
			s.saved.phase = .Confirmed
			f.control = .Stop
			managed_poll(&j)
			testing.expect(t, generation_view(&f.guard).life == .Stopping && !generation_view(&f.guard).fenced)
			testing.expect(t, wh.desktop_queue(&peer, {record = s.record, phase = .Finished}) &&
				wh.desktop_flush(&peer) == .Ready)
			slot_messages(&j, 0, true)
			view, found := generation_request_view(&f.guard, s.request)
			testing.expect(t, found && view.started && s.finished)
		}
	}
}

@(test)
managed_jobs_pending_flush_keeps_partial_intent_indeterminate :: proc(t: ^testing.T) {
	f: Managed_Fixture
	j: Jobs
	if !managed_fixture(t, &f, &j) || !managed_channel_request(t, &f, &j) {return}
	path: [1024]u8
	dir := managed_directory(t, &path)
	if !testing.expect(t, dir >= 0) {return}
	defer testing.expect(t, posix.rmdir(cstring(raw_data(path[:]))) == .OK)
	defer testing.expect(t, posix.close(dir) == .OK)
	lock := posix.openat(dir, "app.lock", {.CREAT, .EXCL, .RDWR, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, lock >= 0) {return}
	defer testing.expect(t, posix.unlinkat(dir, "app.lock", {}) == .OK)
	defer testing.expect(t, posix.close(lock) == .OK)
	j.dir, j.owner = i32(dir), i32(lock)
	pair, opened := wh.desktop_socket_pair()
	if !testing.expect(t, opened) {return}
	s := &j.slots[0]
	s.channel = {fd = pair[0]}
	defer testing.expect(t, wh.desktop_channel_close(&s.channel))
	defer testing.expect(t, posix.close(posix.FD(pair[1])) == .OK)
	if !testing.expect(t, slot_queue(&j, 0, .Intent) == .Accepted) {return}

	// Seed one real byte under the guard. Socket buffer sizing cannot
	// reliably force a short write of this small fixed frame on Darwin.
	sample := managed_send_sample(&j, 0)
	first := generation_flush(&f.guard, s.request, .Intent, &sample, proc(user: rawptr,
		phase: wh.Desktop_Phase, ticket: u64) -> Generation_Write {
		ch := (^wh.Desktop_Channel)(user)
		if ch.outgoing.phase != phase || ch.outgoing.record.ticket != ticket {return .Failed}
		bytes := (cast(^[size_of(wh.Desktop_Frame)]u8)&ch.outgoing)[:]
		if posix.write(posix.FD(ch.fd), raw_data(bytes), 1) != 1 {return .Failed}
		ch.write_at = 1
		return .Partial
	}, &s.channel)
	if !testing.expect(t, first.decision == .Partial) {return}

	f.observation.names.cli_named.id.inode += 1
	slot_messages(&j, 0, false)
	testing.expect(t, s.channel.fd < 0 && !s.refused && s.last.outcome.state == .Indeterminate)
	data: [size_of(wh.Desktop_Frame)]u8
	n := posix.read(posix.FD(pair[1]), raw_data(data[:]), uint(len(data)))
	testing.expect_value(t, n, 1)
	n = posix.read(posix.FD(pair[1]), raw_data(data[:]), uint(len(data)))
	testing.expect_value(t, n, 0)
	view, found := generation_request_view(&f.guard, s.request)
	testing.expect(t, found && view.partial && view.next == .Flush_Intent && generation_view(&f.guard).fenced)
}

@(test)
managed_jobs_catalog_and_reload_observe_the_existing_admitted_frame :: proc(t: ^testing.T) {
	path: [1024]u8
	dir := managed_directory(t, &path)
	if !testing.expect(t, dir >= 0) {return}
	defer testing.expect(t, posix.rmdir(cstring(raw_data(path[:]))) == .OK)
	defer testing.expect(t, posix.close(dir) == .OK)
	lock := posix.openat(dir, "app.lock", {.CREAT, .EXCL, .RDWR, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, lock >= 0) {return}
	defer testing.expect(t, posix.unlinkat(dir, "app.lock", {}) == .OK)
	defer testing.expect(t, posix.close(lock) == .OK)
	dir_pin, pinned := wh.desktop_dir_pin(i32(dir))
	if !testing.expect(t, pinned) {return}
	for mode in ([2]app.Desktop_Mode{.Catalog_Run, .Instance_Reload}) {
		f: Managed_Fixture
		j: Jobs
		if !managed_fixture(t, &f, &j) {return}
		j.dir, j.owner = i32(dir), i32(lock)
		args := [?]string{"workflow", "run"}
		ad := managed_admission(&f, args[:], mode)
		request, selected := managed_select(&j, mode, f.stamp)
		if !testing.expect(t, selected) {return}
		if mode == .Catalog_Run {
			if !testing.expect(t, managed_before_reserve(&j, request)) {return}
			ad.catalog_config_fd, ad.catalog_store_fd = i32(dir), i32(dir)
		}
		if !testing.expect(t, launch_managed(&j, ad, request, nil).state == .Pending) {return}
		pending, visible, _ := take_pending(&j, 0)
		defer testing.expect(t, release_pending(&j, &pending))
		now := wh.now_ms()
		if !testing.expect(t, now != 0 && now <= max(u64) - 60_000) {return}
		deadline := now + 60_000
		if !testing.expect(t, generation_job_check_full(&f.guard, request, .Before_Slot, &f.observation,
		       f.stamp, 0, 0, false).decision == .Accepted) ||
		   !testing.expect(t, generation_job_check_full(&f.guard, request, .Before_Spawn, &f.observation,
		       f.stamp, now, deadline, false).decision == .Accepted) {return}

		s := &j.slots[0]
		s.request, s.key, s.last = pending.request, pending.admission.key, visible
		s.record = {
			magic = wh.DESKTOP_MAGIC, version = wh.DESKTOP_WIRE_VERSION, slot = 0,
			child = 126, child_birth = 4400, generation = 1, ticket = ad.ticket, deadline = deadline,
			binding = {mode = u8(mode), app = j.app_pin, lifetime = dir_pin, store = dir_pin, operation = ad.choice.operation},
		}
		if !testing.expect(t, slot_write(&j, 0, idle_record(0, 0, dir_pin))) {return}
		defer {
			name: [40]u8
			testing.expect(t, posix.unlinkat(dir, wh.desktop_slot_name(0, "record", &name), {}) == .OK)
		}
		if !testing.expect(t, slot_write(&j, 0, wh.desktop_slot_record(s.record, .Intent))) {return}
		pair, opened := wh.desktop_socket_pair()
		if !testing.expect(t, opened) {return}
		s.channel = {fd = pair[0]}
		peer := wh.Desktop_Channel{fd = pair[1]}
		defer testing.expect(t, wh.desktop_channel_close(&s.channel))
		defer testing.expect(t, wh.desktop_channel_close(&peer))
		if !testing.expect(t, slot_queue(&j, 0, .Intent) == .Accepted &&
		       slot_flush(&j, 0, false, false) == .Accepted) {return}
		intent, got := wh.desktop_receive(&peer)
		if !testing.expect(t, got == .Ready && intent.phase == .Intent && intent.record == s.record) {return}
		if !testing.expect(t, wh.desktop_queue(&peer, {record = intent.record, phase = .Admitted}) &&
		       wh.desktop_flush(&peer) == .Ready) {return}

		slot_messages(&j, 0, false)
		view, found := generation_request_view(&f.guard, request)
		saved, status := wh.desktop_slot_read(j.dir, 0)
		testing.expect(t, found && view.started && s.last.outcome.state == .Committed)
		testing.expect(t, status == .Valid && saved.phase == .Acknowledged && saved == s.saved)
	}
}
