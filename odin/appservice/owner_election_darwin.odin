#+build darwin
package appservice

import "core:crypto"
import "core:mem"
import "core:sys/posix"
import "core:time"
import "../approot"

@(private)
attach_owner :: proc(o: ^Desktop_Owner, deadline: time.Tick, obs: $O, trials: $T) -> Desktop_Election {
	when O != Owner_Unobserved {
		owner_note_entry(obs, &obs.attach_open)
		obs.attach_open.operand = i64(o.dir)
		obs.attach_deadline = deadline._nsec
	}
	client := open_lock(o.dir, OPEN_LOCK)
	when O != Owner_Unobserved {
		obs.attach_open.value = client
		owner_note_done(obs, &obs.attach_open)
	}
	if client < 0 {return .Refused}
	defer {
		when O != Owner_Unobserved {
			owner_note_entry(obs, &obs.attach_close)
			obs.attach_close.operand = i64(client)
		}
		closed := posix.close(client) == .OK
		if !closed {o.fault = true}
		when O != Owner_Unobserved {
			obs.attach_close.value = closed
			if !closed {
				obs.attach_close.native_set = true
				obs.attach_close.native_error = i64(posix.errno())
			}
			owner_note_done(obs, &obs.attach_close)
		}
	}
	held := false
	request: Rendezvous
	for {
		done: bool
		election: Desktop_Election
		echo: Rendezvous
		when O == Owner_Unobserved {
			done, election, echo = attach_attempt(o, client, deadline, &held, &request, obs)
			if echo.nonce != {} {return attach_confirm(o, request, echo, obs)}
		} else {
			index := obs.attach_count
			if index < len(trials) {
				trial := &trials[index]
				obs.attach_count += 1
				done, election, echo = attach_attempt(o, client, deadline, &held, &request, trial)
				if echo.nonce != {} {return attach_confirm(o, request, echo, trial)}
			} else {
				// Observation capacity cannot change the real continuation.
				obs.duplicate = true
				done, election, echo = attach_attempt(o, client, deadline, &held, &request, Owner_Unobserved{})
				if echo.nonce != {} {return attach_confirm(o, request, echo, Owner_Unobserved{})}
			}
		}
		if done {return election}
		time.sleep(15 * time.Millisecond)
	}
}

// A continuation is internal to the caller, never a successful election.
@(private)
attach_attempt :: proc(o: ^Desktop_Owner, client: posix.FD, deadline: time.Tick,
	held: ^bool, request: ^Rendezvous, obs: $O) -> (bool, Desktop_Election, Rendezvous) {
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_deadline.entry != 0
		obs.order += 1
		obs.client_deadline.entry = obs.order
		obs.client_deadline.operand = deadline._nsec
	}
	live := open_live(deadline._nsec)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_deadline.completed = obs.order
		obs.client_deadline.value = live
	}
	if !live {return true, .Refused, {}}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_chain.entry != 0
		obs.order += 1
		obs.client_chain.entry = obs.order
	}
	chain := owner_chain(o)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_chain.completed = obs.order
		obs.client_chain.value = chain
	}
	if !chain {return true, .Refused, {}}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_app_lock.entry != 0
		obs.order += 1
		obs.client_app_lock.entry = obs.order
	}
	app_lock := log_flock(i32(o.lock), 2 | 4)
	busy := app_lock != 0 && contended()
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_app_lock.completed = obs.order
		obs.client_app_lock.value = app_lock
	}
	when O != Owner_Unobserved {obs.app_contended = busy}
	if app_lock == 0 {return true, .Elected if request.nonce == {} else .Refused, {}}
	if !busy {return true, .Refused, {}}
	if !held^ {
		when O != Owner_Unobserved {
			obs.duplicate |= obs.client_serial_lock.entry != 0
			obs.order += 1
			obs.client_serial_lock.entry = obs.order
		}
		serial_lock := log_flock(i32(client), 2 | 4)
		held^ = serial_lock == 0
		serial_busy := !held^ && contended()
		when O != Owner_Unobserved {
			obs.order += 1
			obs.client_serial_lock.completed = obs.order
			obs.client_serial_lock.value = serial_lock
		}
		when O != Owner_Unobserved {obs.serial_contended = serial_busy}
		if !held^ && !serial_busy {return true, .Refused, {}}
	}
	if !held^ {return false, .Refused, {}}
	st: posix.stat_t
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_pin.entry != 0
		obs.order += 1
		obs.client_pin.entry = obs.order
	}
	pinned := checked_file(o.dir, OPEN_LOCK, client, &st)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_pin.completed = obs.order
		obs.client_pin.value = pinned
	}
	if !pinned {return true, .Refused, {}}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_ready.entry != 0
		obs.order += 1
		obs.client_ready.entry = obs.order
	}
	ready: Rendezvous
	status: File_State
	when O == Owner_Unobserved {ready, status = read_rendezvous(o.dir, READY_FILE, 1)}
	else {ready, status = read_rendezvous_sample(o.dir, READY_FILE, 1, obs, &obs.client_ready_image)}
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_ready.completed = obs.order
		obs.client_ready.value = ready
		obs.client_ready.status = status
	}
	if status != .Private || ready.stamp.root != o.pin || ready.lock != o.lock_pin {return false, .Refused, {}}
	if request.nonce == {} {
		request^ = ready
		request.expiry = deadline._nsec
		crypto.rand_bytes(request.nonce[:])
		when O != Owner_Unobserved {obs.submission = request^}
		if request.nonce == {} {return true, .Refused, {}}
		when O != Owner_Unobserved {
			obs.duplicate |= obs.client_submit.entry != 0
			obs.order += 1
			obs.client_submit.entry = obs.order
		}
		published: bool
		when O == Owner_Unobserved {published = publish_rendezvous(o.dir, OPEN_FILE, 2, request^)}
		else {published = publish_rendezvous_sample(o.dir, OPEN_FILE, 2, request^, obs, &obs.client_write)}
		when O != Owner_Unobserved {
			obs.order += 1
			obs.client_submit.completed = obs.order
			obs.client_submit.value = published
		}
		if !published {return true, .Refused, {}}
		return false, .Refused, {}
	}
	if request.stamp != ready.stamp || request.incarnation != ready.incarnation {return true, .Refused, {}}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_reply.entry != 0
		obs.order += 1
		obs.client_reply.entry = obs.order
	}
	reply: Rendezvous
	got: File_State
	when O == Owner_Unobserved {reply, got = read_rendezvous(o.dir, REPLY_FILE, 3)}
	else {reply, got = read_rendezvous_sample(o.dir, REPLY_FILE, 3, obs, &obs.client_reply_image)}
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_reply.completed = obs.order
		obs.client_reply.value = reply
		obs.client_reply.status = got
	}
	if got != .Private || reply != request^ {return false, .Refused, {}}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_echo_live.entry != 0
		obs.order += 1
		obs.client_echo_live.entry = obs.order
		obs.client_echo_live.operand = reply.expiry
	}
	echo_live := open_live(reply.expiry)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_echo_live.completed = obs.order
		obs.client_echo_live.value = echo_live
	}
	if !echo_live {return false, .Refused, {}}
	return true, .Refused, reply
}

@(private)
attach_confirm :: proc(o: ^Desktop_Owner, request, reply: Rendezvous, obs: $O) -> Desktop_Election {
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_confirm_ready.entry != 0
		obs.order += 1
		obs.client_confirm_ready.entry = obs.order
	}
	current: Rendezvous
	status: File_State
	when O == Owner_Unobserved {current, status = read_rendezvous(o.dir, READY_FILE, 1)}
	else {current, status = read_rendezvous_sample(o.dir, READY_FILE, 1, obs, &obs.client_confirm_image)}
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_confirm_ready.completed = obs.order
		obs.client_confirm_ready.value = current
		obs.client_confirm_ready.status = status
	}
	if status != .Private || current.stamp != request.stamp || current.incarnation != request.incarnation {return .Refused}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_confirm_chain.entry != 0
		obs.order += 1
		obs.client_confirm_chain.entry = obs.order
	}
	chain := owner_chain(o)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_confirm_chain.completed = obs.order
		obs.client_confirm_chain.value = chain
	}
	if !chain {return .Refused}
	when O != Owner_Unobserved {
		obs.duplicate |= obs.client_confirm_live.entry != 0
		obs.order += 1
		obs.client_confirm_live.entry = obs.order
		obs.client_confirm_live.operand = reply.expiry
	}
	live := open_live(reply.expiry)
	when O != Owner_Unobserved {
		obs.order += 1
		obs.client_confirm_live.completed = obs.order
		obs.client_confirm_live.value = live
	}
	return .Attached if live else .Refused
}


// The observed specialization supplies caller-owned slots through obs.
// These helpers are instantiated only on that path.
@(private)
owner_note_entry :: proc(obs: $O, slot: $S) {
	obs.duplicate |= slot.entry != 0 || obs.order == max(u32)
	if obs.order < max(u32) {obs.order += 1}
	slot.entry = obs.order
}

@(private)
owner_note_done :: proc(obs: $O, slot: $S) {
	obs.duplicate |= slot.entry == 0 || slot.completed != 0 || obs.order == max(u32)
	if obs.order < max(u32) {obs.order += 1}
	slot.completed = obs.order
}

@(private)
owner_open :: proc(home: string, a: mem.Allocator, obs: $O, trials: $T) -> (^Desktop_Owner, Desktop_Election) {
	when O != Owner_Unobserved {owner_note_entry(obs, &obs.allocation)}
	o, err := new(Desktop_Owner, a)
	when O != Owner_Unobserved {
		obs.allocation.value = err == nil
		owner_note_done(obs, &obs.allocation)
	}
	if err != nil {return nil, .Refused}
	o.home, o.allocator = home, a
	o.app, o.dir, o.lock = -1, -1, -1
	state := Desktop_Election.Refused
	defer if o != nil && state != .Elected {
		when O == Owner_Unobserved {_ = owner_close(o, obs, obs)}
		else {_ = owner_close(o, obs, &obs.close)}
	}
	when O != Owner_Unobserved {owner_note_entry(obs, &obs.app_open)}
	fd, status := approot.open(home, .App, true)
	when O != Owner_Unobserved {
		obs.app_open.operand, obs.app_open.value = i64(fd), status
		owner_note_done(obs, &obs.app_open)
	}
	if status != .Ready {return nil, .Refused}
	o.app = posix.FD(fd)
	st: posix.stat_t
	when O != Owner_Unobserved {owner_note_entry(obs, &obs.app_meta)}
	app_meta_ok := dir_meta(o.app, &st)
	when O != Owner_Unobserved {
		obs.app_meta.value = app_meta_ok
		owner_note_done(obs, &obs.app_meta)
	}
	if !app_meta_ok {return nil, .Refused}
	o.pin = pin_of(&st)
	when O != Owner_Unobserved {owner_note_entry(obs, &obs.run_open)}
	o.dir = open_run(o.app)
	when O != Owner_Unobserved {
		obs.run_open.value = o.dir
		owner_note_done(obs, &obs.run_open)
	}
	if o.dir < 0 {return nil, .Refused}
	when O != Owner_Unobserved {owner_note_entry(obs, &obs.run_meta)}
	run_meta_ok := dir_meta(o.dir, &st)
	when O != Owner_Unobserved {
		obs.run_meta.value = run_meta_ok
		owner_note_done(obs, &obs.run_meta)
	}
	if !run_meta_ok {return nil, .Refused}
	when O != Owner_Unobserved {owner_note_entry(obs, &obs.lock_open)}
	o.lock = open_lock(o.dir, APP_LOCK)
	when O != Owner_Unobserved {
		obs.lock_open.value = o.lock
		owner_note_done(obs, &obs.lock_open)
	}
	if o.lock < 0 {return nil, .Refused}
	when O != Owner_Unobserved {owner_note_entry(obs, &obs.lock_meta)}
	lock_meta_ok := checked_file(o.dir, APP_LOCK, o.lock, &st)
	when O != Owner_Unobserved {
		obs.lock_meta.value = lock_meta_ok
		owner_note_done(obs, &obs.lock_meta)
	}
	if !lock_meta_ok {return nil, .Refused}
	o.lock_pin = pin_of(&st)
	when O != Owner_Unobserved {owner_note_entry(obs, &obs.first_chain)}
	first_chain_ok := owner_chain(o)
	when O != Owner_Unobserved {
		obs.first_chain.value = first_chain_ok
		owner_note_done(obs, &obs.first_chain)
	}
	if !first_chain_ok {return nil, .Refused}
	when O != Owner_Unobserved {
		owner_note_entry(obs, &obs.flock)
		obs.flock.operand = i64(o.lock)
	}
	locked := log_flock(i32(o.lock), 2 | 4)
	busy := locked != 0 && contended()
	when O != Owner_Unobserved {
		obs.flock.value, obs.busy = locked, busy
		owner_note_done(obs, &obs.flock)
	}
	if locked != 0 {
		if !busy {return nil, .Refused}
		out := attach_owner(o, time.tick_add(time.tick_now(), OPEN_LIMIT), obs, trials)
		when O != Owner_Unobserved {obs.attach_outcome = out}
		if out != .Elected {
			closed: bool
			when O == Owner_Unobserved {closed = owner_close(o, obs, obs)}
			else {closed = owner_close(o, obs, &obs.close)}
			o = nil
			return nil, out if closed else .Refused
		}
		if o.fault {return nil, .Refused}
	}
	when O != Owner_Unobserved {owner_note_entry(obs, &obs.second_chain)}
	second_chain_ok := owner_chain(o)
	when O != Owner_Unobserved {
		obs.second_chain.value = second_chain_ok
		owner_note_done(obs, &obs.second_chain)
	}
	if !second_chain_ok {return nil, .Refused}
	when O != Owner_Unobserved {owner_note_entry(obs, &obs.prior)}
	prior: Rendezvous
	prior_state: File_State
	when O == Owner_Unobserved {prior, prior_state = read_rendezvous(o.dir, READY_FILE, 1)}
	else {prior, prior_state = read_rendezvous_sample(o.dir, READY_FILE, 1, obs, &obs.prior_record)}
	when O != Owner_Unobserved {
		obs.prior.value, obs.prior.status = prior, prior_state
		owner_note_done(obs, &obs.prior)
	}
	if prior_state == .Private {
		when O != Owner_Unobserved {
			owner_note_entry(obs, &obs.root_match)
			obs.root_pins = {prior.stamp.root, o.pin}
		}
		root_matches := prior.stamp.root == o.pin
		when O != Owner_Unobserved {
			obs.root_match.value = root_matches
			owner_note_done(obs, &obs.root_match)
		}
		if !root_matches {return nil, .Refused}
		when O != Owner_Unobserved {
			owner_note_entry(obs, &obs.lock_match)
			obs.lock_pins = {prior.lock, o.lock_pin}
		}
		lock_matches := prior.lock == o.lock_pin
		when O != Owner_Unobserved {
			obs.lock_match.value = lock_matches
			owner_note_done(obs, &obs.lock_match)
		}
		if !lock_matches {return nil, .Refused}
	}
	// Only the exclusive owner retires old records. OPEN stays queued.
	for name, occurrence in ([3]cstring{READY_FILE, PROCESS_FILE, REPLY_FILE}) {
		_ = occurrence
		retired: bool
		when O == Owner_Unobserved {retired = retire_record(o.dir, name)}
		else {retired = retire_record_observed(o.dir, name, obs, &obs.retire[occurrence])}
		if !retired {return nil, .Refused}
	}
	for name, occurrence in ([2]cstring{OPEN_FILE, OPEN_LOCK}) {
		_ = occurrence
		found: File_State
		when O == Owner_Unobserved {found = file_at(o.dir, name, &st)}
		else {found = owner_check_election_name(o.dir, name, &st, obs, occurrence)}
		if found == .Unsafe {return nil, .Refused}
	}
	crypto.rand_bytes(o.owner_id[:])
	when O != Owner_Unobserved {
		obs.owner_id = o.owner_id
		obs.order += 1
		obs.draw_owner = obs.order
	}
	crypto.rand_bytes(o.incarnation[:])
	when O != Owner_Unobserved {
		obs.incarnation = o.incarnation
		obs.order += 1
		obs.draw_incarnation = obs.order
	}
	if o.owner_id == {} || o.incarnation == {} {return nil, .Refused}
	when O != Owner_Unobserved {owner_note_entry(obs, &obs.selection)}
	selection_ok := update_selection(o)
	when O != Owner_Unobserved {
		obs.selection.value = selection_ok
		owner_note_done(obs, &obs.selection)
	}
	if !selection_ok {return nil, .Refused}
	state = .Elected
	when O != Owner_Unobserved {
		obs.order += 1
		obs.transferred = obs.order
	}
	return o, state
}

@(private)
owner_check_election_name :: proc(dir: posix.FD, name: cstring, st: ^posix.stat_t, obs: $O, occurrence: int) -> File_State {
	slot := &obs.open_check[occurrence]
	owner_note_entry(obs, slot)
	obs.open_operands[occurrence].dir, obs.open_operands[occurrence].name = dir, owner_name_bytes(name)
	found := file_at(dir, name, st)
	slot.value = found
	owner_note_done(obs, slot)
	return found
}

@(private)
owner_close :: proc(o: ^Desktop_Owner, obs: $O, slot: $S) -> bool {
	when O != Owner_Unobserved {owner_note_entry(obs, slot)}
	ok := owner_close_body(o, obs, slot)
	when O != Owner_Unobserved {
		slot.result = ok
		owner_note_done(obs, slot)
	}
	return ok
}

@(private)
owner_close_body :: proc(o: ^Desktop_Owner, obs: $O, slot: $S) -> bool {
	if o == nil {return true}
	ok := !o.fault
	when O != Owner_Unobserved {slot.fault = o.fault}
	for fd, occurrence in ([3]posix.FD{o.dir, o.app, o.lock}) {
		_ = occurrence
		if fd < 0 {continue}
		when O != Owner_Unobserved {
			owner_note_entry(obs, &slot.fds[occurrence])
			slot.fds[occurrence].operand = i64(fd)
		}
		closed := posix.close(fd) == .OK
		when O != Owner_Unobserved {
			slot.fds[occurrence].value = closed
			if !closed {
				slot.fds[occurrence].native_set = true
				slot.fds[occurrence].native_error = i64(posix.errno())
			}
			owner_note_done(obs, &slot.fds[occurrence])
		}
		ok = closed && ok
	}
	free(o, o.allocator)
	when O != Owner_Unobserved {slot.freed = true}
	return ok
}
