#+build darwin
// The reader behind the screen. It runs on the worker thread only.
//
// A part is read the first time, after a refresh, an action or a failure, or
// when its file changed (invariant T3). Each part keeps its last good content
// in one of two arenas while the other is filled, so that a failed read hides
// nothing (T2).
package topics_screen

import "core:mem"
import "core:mem/virtual"
import "core:strings"

import "./disclosure"
import profiles "../profiles"
import jobs "../../topicjobs"
import appmodel "../../appmodel"
import appservice "../../appservice"

// Identity of a part's file: a change means new content.
Stamp :: struct {
	present:              bool,
	device, inode, size:  u64,
	seconds, nanoseconds: i64,
}

Part_Result :: enum u8 {
	Read,
	Busy,
	Failed,
}

Owner :: enum u8 {
	Alive,
	Lost,
}

// The effects of the reader; production_store binds the real ones. A part that does not exist is .Read and empty.
// why is written for .Failed only. The outputs live in a.
Store :: struct {
	user:   rawptr,
	stamp:  proc(user: rawptr, home: string, part: Part) -> Stamp,
	topics: proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Topic_In, why: ^appmodel.Problem) -> Part_Result,
	board:  proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Task_In, why: ^appmodel.Problem) -> Part_Result,
	agents: proc(user: rawptr, home: string, a: mem.Allocator, out: ^[]Agent_In, more: ^bool, why: ^appmodel.Problem) -> Part_Result,
	owner:  proc(user: rawptr, home, id: string) -> Owner,
	cancel: proc(user: rawptr, home, id: string) -> Act_Code,
	pause:  proc(user: rawptr, home, topic: string, pause: bool) -> Act_Code, // false: resume
}

@(private)
Kept :: struct {
	arenas:  [2]virtual.Arena, // the content lives in arenas[live]
	live:    int,
	loaded:  bool,
	again:   bool,
	stamp:   Stamp, // of the content
	seen:    Stamp, // of the last look
	busy:    int, // times in a row
	problem: appmodel.Problem,
}

// Allocated with new and never copied: an arena must not move.
Reader :: struct {
	store:     Store,
	detail_host: ^Detail_Host, // lifetime: the host outlives the hub
	detail_profile_scratch: profiles.Observed,
	detail_profile: disclosure.Profile,
	detail_request, detail_page: disclosure.Request,
	detail_next: jobs.Cursor,
	work:      ^Work_State,
	home:      string, // lifetime: borrowed from Env, which outlives the hub
	allocator: mem.Allocator,
	scratch:   virtual.Arena, // reset before each assemble
	parts:     [Part]Kept,
	topics:    []Topic_In, // lifetime: parts[.Topics].arenas[live]
	tasks:     []Task_In, // lifetime: parts[.Board].arenas[live]
	agents:    []Agent_In, // lifetime: parts[.Agents].arenas[live]
	more:      bool,
	dirty:     bool, // something changed and was not published
}

@(private)
BUSY_LIMIT :: 3

reader_open :: proc(store: Store, home: string, a: mem.Allocator) -> (^Reader, bool) {
	r, err := new(Reader, a)
	if err != nil {return nil, false}
	r.store, r.home, r.allocator = store, home, a
	ok := virtual.arena_init_growing(&r.scratch) == nil
	for &part in r.parts {
		for &arena in part.arenas {
			if ok {ok = virtual.arena_init_growing(&arena) == nil}
		}
	}
	if !ok {
		reader_close(r)
		return nil, false
	}
	return r, true
}

// Also accepts nil and a half-started Reader.
reader_close :: proc(r: ^Reader) {
	if r == nil {return}
	if host := r.detail_host; host != nil {detail_revoke(host, detail_request(host))}
	work_close(r.work)
	for &part in r.parts {
		for &arena in part.arenas {
			virtual.arena_destroy(&arena)
		}
	}
	virtual.arena_destroy(&r.scratch)
	free(r, r.allocator)
}

// Sets the problem of a part; true when the text is new.
@(private)
complain :: proc(k: ^Kept, text: string) -> bool {
	if appmodel.problem_text(&k.problem) == text {return false}
	appmodel.problem_set(&k.problem, text)
	return true
}

// Reads one part into its spare arena and takes it over only when that worked.
@(private)
read_part :: proc(r: ^Reader, part: Part, now: Stamp) {
	k := &r.parts[part]
	spare := 1 - k.live
	virtual.arena_free_all(&k.arenas[spare])
	a := virtual.arena_allocator(&k.arenas[spare])
	why: appmodel.Problem
	result: Part_Result
	stored: []Topic_In
	tasks: []Task_In
	agents: []Agent_In
	more: bool
	switch part {
	case .Topics: result = r.store.topics(r.store.user, r.home, a, &stored, &why)
	case .Board: result = r.store.board(r.store.user, r.home, a, &tasks, &why)
	case .Agents: result = r.store.agents(r.store.user, r.home, a, &agents, &more, &why)
	}
	switch result {
	case .Read:
		k.live = spare
		switch part {
		case .Topics: r.topics = stored
		case .Board: r.tasks = tasks
		case .Agents: r.agents, r.more = agents, more
		}
		k.stamp, k.loaded = now, true
		k.again, k.busy, k.problem = false, 0, {}
		r.dirty = true
	case .Busy:
		k.again = true
		if k.busy < BUSY_LIMIT {k.busy += 1}
		if k.busy >= BUSY_LIMIT && complain(k, "in use by another program.") {r.dirty = true}
	case .Failed:
		k.again = true
		k.busy = 0
		if complain(k, appmodel.problem_text(&why)) {r.dirty = true}
	}
}

// An owner takes its lock before the record becomes active and never takes it
// again, so an answer of .Lost is final until the part is read again. False
// when a stop arrived.
@(private)
probe_owners :: proc(r: ^Reader, stop: ^appservice.Signal) -> bool {
	for &agent in r.agents {
		if agent.lost || (agent.state != .Starting && agent.state != .Running) {continue}
		if stop != nil && appservice.signal_stopped(stop) {return false}
		owner := r.store.owner(r.store.user, r.home, agent.id)
		if owner == .Lost && MUTANT != "lost_is_working" {
			agent.lost = true
			r.dirty = true
		}
	}
	return true
}

@(private)
problem_prefix :: proc "contextless" (part: Part) -> string {
	switch part {
	case .Topics: return "Topics: "
	case .Board: return "Task board: "
	case .Agents: return "Agent tasks: "
	}
	return ""
}

@(private)
publish :: proc(r: ^Reader, draft: ^appmodel.Draft, stop: ^appservice.Signal) -> bool {
	data, ok := appmodel.draft_new(draft, Data)
	if !ok {return false}
	scratch := virtual.arena_allocator(&r.scratch)
	virtual.arena_free_all(&r.scratch)
	if !assemble(data, r.topics, r.tasks, r.agents, r.more, draft.allocator, scratch) ||
	   !work_snapshot(r.work, &data.work, draft.allocator) {return false}
	for part in Part {
		k := &r.parts[part]
		if k.loaded {data.known += {part}}
		if !k.loaded && k.problem.n == 0 {data.loading = true}
		if k.problem.n == 0 {continue}
		text, err := strings.concatenate({problem_prefix(part), appmodel.problem_text(&k.problem)}, draft.allocator)
		if err != nil {return false}
		data.problems[part] = text
	}
	if r.detail_host != nil {
		data.profile = r.detail_profile
		detail_read(r, data, draft.allocator, stop)
	}
	return true
}

reader_read :: proc(
	r: ^Reader,
	full: bool,
	stop: ^appservice.Signal,
	draft: ^appmodel.Draft,
	problem: ^appmodel.Problem,
) -> appmodel.Read_Status {
	if r.home == "" {
		appmodel.problem_set(problem, "HOME is not set.")
		return .Failed
	}
	// A full read must not be forgotten when a stop or a busy store cuts it.
	if full {
		for &k in r.parts {k.again = true}
	}
	for part in Part {
		if stop != nil && appservice.signal_stopped(stop) {return .Unchanged}
		k := &r.parts[part]
		// Before the read, so that a write during it is seen next time.
		now := r.store.stamp(r.store.user, r.home, part)
		need := !k.loaded || k.again
		if !need && now != k.stamp {
			// The topic store waits for one quiet pass, so that a burst of edits
			// does not meet the shared lock of the app.
			need = part != .Topics || now == k.seen
		}
		k.seen = now
		when MUTANT == "board_always" {
			if part == .Board {need = true}
		}
		if need {read_part(r, part, now)}
	}
	if !probe_owners(r, stop) {return .Unchanged}
	if work_read(r.work) {r.dirty = true}
	if r.detail_host != nil {
		profile := detail_profile(r.home, &r.detail_profile_scratch)
		if profile != r.detail_profile {
			r.detail_profile = profile
			r.dirty = true
		}
		// Detail never comes from the last-good arenas or the quiet pass.
		if r.detail_request.ticket != 0 {r.dirty = true}
	}
	if !r.dirty {return .Unchanged}
	if !publish(r, draft, stop) {
		if r.detail_request.ticket != 0 {
			detail_revoke(r.detail_host, r.detail_request)
			r.detail_request, r.detail_page, r.detail_next = {}, {}, {}
		}
		appmodel.problem_set(problem, "Not enough memory.")
		return .Failed
	}
	r.dirty = false
	return .Published
}

// The one kept entry with this key, else ok false.
@(private)
find_agent :: proc(r: ^Reader, key: u64) -> (id: string, ok: bool) {
	found := 0
	for agent in r.agents {
		if key_of(agent.id) == key {
			id = agent.id
			found += 1
		}
	}
	return id, found == 1
}

@(private)
find_topic :: proc(r: ^Reader, key: u64) -> (id: string, ok: bool) {
	found := 0
	for topic in r.topics {
		if key_of(topic.id) == key {
			id = topic.id
			found += 1
		}
	}
	return id, found == 1
}

reader_act :: proc(r: ^Reader, action: appmodel.Action) -> u8 {
	if action.verb >= u8(Detail_Verb.Receipt) && action.verb <= u8(Detail_Verb.Back) {
		return detail_action(r, action)
	}
	if action.verb >= u8(Work_Verb.Open) && action.verb <= u8(Work_Verb.Cancel) {return u8(work_action(r.work, action))}
	switch action.verb {
	case VERB_CANCEL, VERB_PAUSE, VERB_RESUME:
	case:
		return appmodel.CODE_UNSUPPORTED
	}
	if action.key == 0 {return u8(Act_Code.Gone)}
	cancel := action.verb == VERB_CANCEL
	id: string
	ok: bool
	if cancel {
		id, ok = find_agent(r, action.key)
		when MUTANT == "any_key" {
			if len(r.agents) > 0 {id, ok = r.agents[0].id, true}
		}
	} else {
		id, ok = find_topic(r, action.key)
	}
	if !ok {return u8(Act_Code.Gone)}
	code: Act_Code
	if cancel {
		code = r.store.cancel(r.store.user, r.home, id)
		r.parts[.Agents].again = true
	} else {
		code = r.store.pause(r.store.user, r.home, id, action.verb == VERB_PAUSE)
		r.parts[.Topics].again = true
	}
	return u8(code)
}
