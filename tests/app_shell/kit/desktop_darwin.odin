#+build darwin
package kit

import "core:fmt"
import "core:os"
import "core:time"
import app "../../../odin/appmodel"
import as "../../../odin/appservice"
import shell "../../../odin/appshell"
import settings "../../../odin/appscreens/settings"
import jobs "../../../odin/desktopjobs"

Desktop_Session :: struct {
	owner: ^as.Desktop_Owner,
	runtime: app.Desktop_Runtime,
	table: ^jobs.Jobs,
	hooks: jobs.Hooks,
	user: rawptr,
	body: proc(session: ^Session, desktop: ^Desktop_Session) -> int,
}

desktop_session_run :: proc(home: string, screens: []shell.Screen, config: Config,
	body: proc(session: ^Session, desktop: ^Desktop_Session) -> int, user: rawptr, hooks: jobs.Hooks = {}) -> int {
	owner, elected := as.desktop_owner_open(home, context.allocator)
	if elected != .Elected {return 1}
	d := Desktop_Session{
		owner = owner, user = user, body = body, hooks = hooks,
		runtime = {owner = owner, observe = as.desktop_owner_observe,
			selection = as.desktop_owner_select, change = as.desktop_owner_change_raw},
	}
	sources: [shell.MAX_SCREENS]app.Source
	listed, fits := shell.screen_sources(screens, &sources)
	if !fits {_ = as.desktop_owner_close(owner); return 1}
	for &source in listed {
		if source.id == settings.SCREEN.source.id {source = settings.native_desktop_source(source)}
	}
	fx := production()
	fx.ctx, fx.start, fx.stop = &d, desktop_start, desktop_stop
	code, end := session_run(fx, config, {home = home, desktop = &d.runtime}, listed, desktop_body, &d)
	// lifetime: the borrowed fixture and owner survive through physical join.
	if end == .Stuck {os.exit(1)}
	jobs_closed := jobs.destroy(d.table)
	owner_closed := as.desktop_owner_close(owner)
	if !jobs_closed || !owner_closed || end != .Stopped {return 1}
	fmt.println("joined desktop services")
	return code
}

@(private)
desktop_start :: proc(user: rawptr, supervisor: ^as.Supervisor, hub: ^app.Hub, visible: bool) -> bool {
	d := (^Desktop_Session)(user)
	if as.spawn(supervisor, as.desktop_owner_service(d.owner)) != .None {return false}
	ok: bool
	d.table, ok = jobs.open_elected(d.owner, &d.runtime, supervisor, context.allocator, d.hooks)
	if !ok {return false}
	return production().start(nil, supervisor, hub, visible)
}

@(private)
desktop_stop :: proc(user: rawptr, supervisor: ^as.Supervisor, grace_ms: int) -> bool {
	d := (^Desktop_Session)(user)
	as.desktop_owner_stop(d.owner)
	jobs.drain(d.table)
	return as.shutdown(supervisor, grace_ms)
}

@(private)
desktop_body :: proc(s: ^Session, user: rawptr) -> int {
	d := (^Desktop_Session)(user)
	// The driver owns an offscreen Desk. No platform window is opened.
	as.desktop_owner_attached(d.owner, true)
	stamp := app.desktop_observe(&d.runtime)
	start := time.tick_now()
	for time.tick_since(start) < 5*time.Second {
		if _, live := as.desktop_owner_launch(d.owner, stamp); live && jobs.ready(d.table) {
			code := d.body(s, d)
			_ = app.hub_stop(s.hub)
			return code
		}
		time.sleep(10*time.Millisecond)
	}
	fmt.eprintln("desktop readiness did not publish")
	return 1
}
