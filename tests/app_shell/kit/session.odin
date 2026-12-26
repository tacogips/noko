#+build darwin
// The one owner of a real hub and its worker in a driver, and its control.
package kit

import "core:fmt"
import "core:sys/posix"

import appmodel "../../../odin/appmodel"
import appservice "../../../odin/appservice"

Config :: struct {
	grace_ms: int, // for the worker to stop
	visible:  bool, // the read periods of a visible window
}

// What a session acquires and releases; the control replaces them.
Effects :: struct {
	ctx:    rawptr, // lifetime: owned by the caller of session_run
	open:   proc(ctx: rawptr) -> (^appservice.Supervisor, bool),
	create: proc(ctx: rawptr, env: appmodel.Env, sources: []appmodel.Source) -> (^appmodel.Hub, bool),
	start:  proc(ctx: rawptr, supervisor: ^appservice.Supervisor, hub: ^appmodel.Hub, visible: bool) -> bool,
	stop:   proc(ctx: rawptr, supervisor: ^appservice.Supervisor, grace_ms: int) -> bool,
	model:  proc(ctx: rawptr, model: ^appmodel.Model),
	hub:    proc(ctx: rawptr, hub: ^appmodel.Hub),
}

Session :: struct {
	supervisor: ^appservice.Supervisor, // owned by session_run
	hub:        ^appmodel.Hub, // owned by session_run
	model:      appmodel.Model, // owned by session_run
}

End :: enum u8 {
	Refused, // the session was not set up; what was acquired is released
	Stopped, // the worker was joined and everything released
	Stuck, // the worker did not stop: nothing it may use was released
}

production :: proc() -> Effects {
	return {
		open = proc(ctx: rawptr) -> (^appservice.Supervisor, bool) {
			return appservice.open(posix.FD(-1), appservice.DEFAULT_TIMING, context.allocator)
		},
		create = proc(ctx: rawptr, env: appmodel.Env, sources: []appmodel.Source) -> (^appmodel.Hub, bool) {
			return appmodel.hub_create(env, sources, context.allocator)
		},
		start = proc(ctx: rawptr, supervisor: ^appservice.Supervisor, hub: ^appmodel.Hub, visible: bool) -> bool {
			if visible {appmodel.hub_set_visible(hub, true)}
			return appservice.spawn(supervisor, appmodel.hub_service(hub)) == .None
		},
		stop = proc(ctx: rawptr, supervisor: ^appservice.Supervisor, grace_ms: int) -> bool {
			return appservice.shutdown(supervisor, grace_ms)
		},
		model = proc(ctx: rawptr, model: ^appmodel.Model) {appmodel.model_destroy(model)},
		hub = proc(ctx: rawptr, hub: ^appmodel.Hub) {appmodel.hub_destroy(hub)},
	}
}

// Runs body on a real hub and worker. The worker is always joined before the
// model and then the hub are destroyed. A worker that does not stop keeps them,
// and the supervisor: the caller then fails and the process ends.
// env is borrowed by the hub and must live as long as the process.
session_run :: proc(
	fx: Effects,
	config: Config,
	env: appmodel.Env,
	sources: []appmodel.Source,
	body: proc(s: ^Session, user: rawptr) -> int,
	user: rawptr,
) -> (code: int, end: End) {
	supervisor, opened := fx.open(fx.ctx)
	if !opened {
		fmt.eprintln("driver: no supervisor")
		return 1, .Refused
	}
	hub, made := fx.create(fx.ctx, env, sources)
	if !made {
		fmt.eprintln("driver: no hub")
		// No thread was started: this frees the supervisor.
		if !fx.stop(fx.ctx, supervisor, config.grace_ms) {return 1, .Stuck}
		return 1, .Refused
	}
	if !fx.start(fx.ctx, supervisor, hub, config.visible) {
		fmt.eprintln("driver: no worker")
		if !fx.stop(fx.ctx, supervisor, config.grace_ms) {return 1, .Stuck}
		fx.hub(fx.ctx, hub)
		return 1, .Refused
	}
	s := Session{supervisor = supervisor, hub = hub, model = {hub = hub}}
	code = body(&s, user)
	if !fx.stop(fx.ctx, supervisor, config.grace_ms) {
		fmt.eprintln("driver: the worker did not stop")
		return 1, .Stuck
	}
	fx.model(fx.ctx, &s.model)
	fx.hub(fx.ctx, hub)
	return code, .Stopped
}

// Calls then only when first succeeded, so that nothing is posted before the
// first snapshot.
after_first :: proc(
	s: ^Session,
	user: rawptr,
	first: proc(s: ^Session, user: rawptr) -> bool,
	then: proc(s: ^Session, user: rawptr) -> int,
) -> int {
	if !first(s, user) {
		fmt.eprintln("driver: no first snapshot")
		return 1
	}
	return then(s, user)
}

// ---- control -----------------------------------------------------------------

// The effects and requests of one controlled session, in order.
Steps :: struct {
	names:     [32]string, // lifetime: static strings
	keys:      [16]u64, // of the requests
	count:     int,
	key_count: int,
	over:      bool, // one did not fit: the lists are not whole
}

// The request a step makes of the source after its line was written: the live
// one posts, a control only notes it. False: the request was not made.
Act :: proc(ctx: rawptr, verb: u8, key: u64) -> bool

note_step :: proc(steps: ^Steps, name: string) {
	if steps.count >= len(steps.names) {
		steps.over = true
		return
	}
	steps.names[steps.count] = name
	steps.count += 1
}

// Notes a request in place of the post. name is a static string.
note_request :: proc(steps: ^Steps, name: string, key: u64) {
	note_step(steps, name)
	if steps.key_count >= len(steps.keys) {
		steps.over = true
		return
	}
	steps.keys[steps.key_count] = key
	steps.key_count += 1
}

@(private)
Fake :: struct {
	fail:       string, // the step that is refused
	steps:      ^Steps, // lifetime: owned by the caller of session_run
	grace:      int, // of the last stop
	visible:    bool, // of the start
	supervisor: appservice.Supervisor, // never used: only its address is handed out
	hub:        appmodel.Hub, // never used: only its address is handed out
}

@(private)
note :: proc(ctx: rawptr, step: string) -> bool {
	f := (^Fake)(ctx)
	note_step(f.steps, step)
	return f.fail != step
}

@(private)
fake_effects :: proc(f: ^Fake) -> Effects {
	return {
		ctx = f,
		open = proc(ctx: rawptr) -> (^appservice.Supervisor, bool) {
			ok := note(ctx, "open")
			return &(^Fake)(ctx).supervisor, ok
		},
		create = proc(ctx: rawptr, env: appmodel.Env, sources: []appmodel.Source) -> (^appmodel.Hub, bool) {
			ok := note(ctx, "create")
			return &(^Fake)(ctx).hub, ok
		},
		start = proc(ctx: rawptr, supervisor: ^appservice.Supervisor, hub: ^appmodel.Hub, visible: bool) -> bool {
			(^Fake)(ctx).visible = visible
			return note(ctx, "start")
		},
		stop = proc(ctx: rawptr, supervisor: ^appservice.Supervisor, grace_ms: int) -> bool {
			(^Fake)(ctx).grace = grace_ms
			_ = note(ctx, "stop")
			return (^Fake)(ctx).fail != "stuck"
		},
		model = proc(ctx: rawptr, model: ^appmodel.Model) {_ = note(ctx, "model")},
		hub = proc(ctx: rawptr, hub: ^appmodel.Hub) {_ = note(ctx, "hub")},
	}
}

@(private)
Session_Line :: struct {
	fail:    string,
	code:    int,
	end:     string,
	log:     []string,
	grace:   int,
	visible: bool,
}

@(private)
Trace_Line :: struct {
	name:    string `json:"trace"`,
	code:    int,
	end:     string,
	log:     []string,
	keys:    []u64,
	grace:   int,
	visible: bool,
}

// Runs a driver's own steps as the body of a session on fake effects and writes
// what happened. body notes its requests in steps, after the lines it printed
// itself. The session and the body are synchronous: user and what it borrows
// need to live only for the call.
traced :: proc(name: string, config: Config, body: proc(s: ^Session, user: rawptr) -> int, user: rawptr, steps: ^Steps) -> bool {
	// Large: the fake supervisor and hub are inside.
	f, err := new(Fake, context.allocator)
	if err != nil {return false}
	defer free(f, context.allocator)
	steps^ = {}
	f.steps = steps
	code, end := session_run(fake_effects(f), config, {}, nil, body, user)
	if steps.over {
		fmt.eprintln("driver: too many steps to note")
		return false
	}
	line := Trace_Line{name, code, ENDS[end], steps.names[:steps.count], steps.keys[:steps.key_count], f.grace, f.visible}
	return emit(line, context.temp_allocator)
}

@(private)
ENDS := [End]string{.Refused = "Refused", .Stopped = "Stopped", .Stuck = "Stuck"}

@(private)
Home_Line :: struct {
	home_without_memory: string,
}

// The session owner under every refusal, once for each config, and the check of
// an accepted HOME without memory. It prints and judges nothing: the expected
// lines are in harness.require_sessions.
session_control :: proc(configs: []Config, home, scratch: string) -> int {
	none := Refusing{backing = context.temp_allocator}
	why := check_home(home, scratch, refusing(&none))
	if !emit(Home_Line{"Memory" if why == .Memory else "accepted or another refusal"}, context.temp_allocator) {return 1}
	body :: proc(s: ^Session, user: rawptr) -> int {
		return after_first(
			s,
			user,
			proc(s: ^Session, user: rawptr) -> bool {return note(user, "wait")},
			proc(s: ^Session, user: rawptr) -> int {return 0 if note(user, "post") else 1},
		)
	}
	steps: Steps
	for config in configs {
		for fail in ([?]string{"none", "open", "create", "start", "wait", "post", "stuck"}) {
			// Large: the fake supervisor and hub are inside.
			f, err := new(Fake, context.allocator)
			if err != nil {return 1}
			defer free(f, context.allocator)
			steps = {}
			f.fail, f.steps = fail, &steps
			code, end := session_run(fake_effects(f), config, {}, nil, body, f)
			line := Session_Line{fail, code, ENDS[end], steps.names[:steps.count], f.grace, f.visible}
			if !emit(line, context.temp_allocator) {return 1}
		}
	}
	return 0
}
