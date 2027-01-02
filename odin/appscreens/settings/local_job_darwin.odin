#+build darwin
package settings_screen

import "core:fmt"
import app "../../appmodel"
import service "../../appservice"
import shell "../../appshell"
import jobs "../../desktopjobs"
import wh "../../workerhost"
import ui "../../../vendor/emaki/odin/gekko/ui"

LOCAL_START :: u8(30)
LOCAL_STOP :: u8(31)
LOCAL_OPEN :: u8(32)
KIND_LOCAL_START :: u8(80)
KIND_LOCAL_STOP :: u8(81)
KIND_LOCAL_OPEN :: u8(82)

Local_Settings :: struct {
	runtime: ^app.Desktop_Runtime,
}

@(private)
Local_View :: struct {
	enabled, available: bool,
	offer: jobs.Offer_View,
	observed: [wh.DESKTOP_SLOTS]jobs.Observation,
}

reader_attach_local :: proc(r: ^Reader, wiring: Local_Settings) {
	if r != nil {r.local = wiring}
}

@(private)
read_local :: proc(r: ^Reader) -> Local_View {
	runtime := r.local.runtime
	if runtime == nil {return {}}
	if runtime.jobs == nil {return {enabled = true}}
	j := (^jobs.Jobs)(runtime.jobs)
	stamp := app.desktop_observe(runtime)
	return {true, jobs.ready(j), jobs.offer_snapshot(j, stamp), jobs.snapshot(j, stamp)}
}

reader_local_act :: proc(r: ^Reader, action: app.Action, stop: ^service.Signal) -> (result: u8, handled: bool) {
	if action.verb != LOCAL_START && action.verb != LOCAL_STOP && action.verb != LOCAL_OPEN {return 0, false}
	runtime := r.local.runtime
	if runtime == nil || runtime.jobs == nil {return u8(Code.Refused), true}
	j := (^jobs.Jobs)(runtime.jobs)
	stamp := app.desktop_observe(runtime)
	result = u8(Code.Stale)
	if action.selection != stamp {return result, true}
	if action.verb == LOCAL_START {
		seen := r.local_last.offer
		if seen.serial == 0 || action.key != seen.serial || seen.key.stamp != stamp {return result, true}
		offer, taken := jobs.offer_take(j, seen.serial, seen.key)
		if !taken {return result, true}
		return u8(local_code(offer.start(offer.user, action.ticket, seen.key, stop).state)), true
	}
	for &row in r.local_last.observed {
		if local_job_key(&row) != action.key || row.outcome.key.stamp != stamp {continue}
		if action.verb == LOCAL_STOP && row.busy && runtime.stop != nil {
			return u8(local_code(runtime.stop(runtime.jobs, row.ticket, row.outcome.key).state)), true
		}
		// Opening is delivered as a typed key by the shell on its main turn.
		if action.verb == LOCAL_OPEN && app.run_reference_valid(row.outcome.run) {return u8(Code.Done), true}
	}
	return result, true
}

@(private)
local_code :: proc(state: app.Desktop_State) -> Code {
	#partial switch state {
	case .Pending, .Requested, .Committed, .Completed, .Cancelled: return .Done
	case .Busy: return .Busy
	case .Stale: return .Stale
	case .Refused: return .Refused
	case .Indeterminate: return .Uncertain
	}
	return .Failed
}

@(private)
local_state :: proc(state: app.Desktop_State) -> string {
	#partial switch state {
	case .Pending: return "Pending admission"
	case .Requested: return "Stop requested"
	case .Committed: return "Committed"
	case .Completed: return "Completed"
	case .Cancelled: return "Cancelled"
	case .Failed: return "Failed"
	case .Refused: return "Refused"
	case .Indeterminate: return "Indeterminate"
	case .Busy: return "Busy"
	case .Stale: return "Selection changed"
	}
	return ""
}

@(private)
local_height :: proc(data: ^Data, ready: bool) -> f32 {
	if !ready || !data.local.enabled {return 0}
	h := f32(26)
	if !data.local.available {return h + 26}
	if data.local.offer.serial != 0 {h += 70}
	for row in data.local.observed {
		if row.outcome.state != .None {h += 38}
	}
	return h
}

@(private)
draw_local :: proc(s: ^Screen_State, v: ^shell.View, f: ^shell.Frame, data: ^Data, top: f32) {
	if !data.local.enabled {return}
	x, w := v.area.left + 24, v.area.width - 48
	theme := v.theme
	shell.frame_label(f, "Local workflow", .Strong, x, top + 20, w, theme.ink)
	y := top + 26
	if !data.local.available {
		shell.frame_label(f, "Local launches are unavailable. Check the companion installation.", .Small, x, y + 18, w, theme.ink_secondary)
		return
	}
	offer := &data.local.offer
	if offer.serial != 0 {
		target := app.desktop_string(&offer.target)
		buf: [200]u8
		warning := " · agent with full access" if offer.full_access else ""
		mode := "Run"
		if offer.mode == .Instance_Concurrent {mode = "Run concurrently"}
		if offer.mode == .Instance_Reload {mode = "Reload for future runs"}
		title := fmt.bprintf(buf[:], "%s · %s · %d steps · %d ms%s", target, mode, offer.max_steps, offer.deadline_ms, warning)
		shell.frame_label(f, title, .Small, x, y + 18, w, theme.ink_secondary)
		if s.local_ticket == 0 {
			shell.frame_button(f, {x, y+26, 190, 32}, {KIND_LOCAL_START, offer.serial},
				"Start local workflow", BUTTON_PAD, theme.pill, theme.ink_inverse)
		}
		y += 70
	}
	for &row in data.local.observed {
		if row.outcome.state == .None {continue}
		buf: [200]u8
		label := fmt.bprintf(buf[:], "%s  %s", app.desktop_string(&row.target), local_state(row.outcome.state))
		available := w
		key := local_job_key(&row)
		if key != 0 && s.local_ticket == 0 {
			if row.busy {
				shell.frame_button(f, ui.Rect{x+w-72, y, 72, 32}, {KIND_LOCAL_STOP, key},
					"Stop", BUTTON_PAD, theme.subtle, theme.ink)
				available -= 80
			}
			if app.run_reference_valid(row.outcome.run) {
				shell.frame_button(f, ui.Rect{x+available-132, y, 132, 32}, {KIND_LOCAL_OPEN, key},
					"Open Timeline", BUTTON_PAD, theme.subtle, theme.ink)
				available -= 140
			}
		}
		shell.frame_label(f, label, .Small, x, y + 21, available, theme.ink_secondary)
		y += 38
	}
}

@(private)
local_click :: proc(s: ^Screen_State, v: ^shell.View, t: shell.Target) -> bool {
	if s.local_ticket != 0 || armed(s) || create_blocks_profiles(s) || !shell.view_presented(v) {return false}
	data, ok := data_of(v)
	if !ok || !data.local.enabled {return false}
	verb: u8
	switch t.kind {
	case KIND_LOCAL_START:
		offer := data.local.offer
		if offer.serial == 0 || t.key != offer.serial {return false}
		if !shell.view_review_offer(v, offer.source, offer.key) {
			runtime := app.hub_env(v.shell.model.hub).desktop
			if runtime != nil {jobs.offer_invalidate((^jobs.Jobs)(runtime.jobs), offer.serial, offer.key)}
			app.hub_refresh(v.shell.model.hub)
			return true
		}
		verb = LOCAL_START
	case KIND_LOCAL_STOP, KIND_LOCAL_OPEN:
		for &row in data.local.observed {
			if local_job_key(&row) != t.key {continue}
			if t.kind == KIND_LOCAL_STOP && row.busy {verb = LOCAL_STOP}
			if t.kind == KIND_LOCAL_OPEN && app.run_reference_valid(row.outcome.run) {
				verb = LOCAL_OPEN
				s.local_ref = {row.outcome.key.stamp, row.outcome.run}
			}
		}
		if verb == 0 {return false}
	case: return false
	}
	ticket, posted := post(s, v, verb, t.key)
	if posted {s.local_ticket, s.local_verb = ticket, verb}
	return posted
}

// The shell dispatches the exact typed run reference after consuming the
// Settings event. This keeps Timeline on its existing main-thread open path.
Local_Open :: struct {
	stamp: app.Desktop_Stamp,
	run: app.Run_Reference,
}

@(private)
local_job_key :: proc(row: ^jobs.Observation) -> u64 {
	if row.ticket < u64(1)<<55 && row.ticket != 0 {return row.ticket}
	return row.recovered_key
}
