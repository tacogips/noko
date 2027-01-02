#+build darwin
package settings_screen

import "core:fmt"

import appmodel "../../appmodel"
import appshell "../../appshell"
import lc "../../localconfig"
import screenfence "../fence"
import txt "../../../vendor/emaki/odin/gekko/text"
import ui "../../../vendor/emaki/odin/gekko/ui"

@(private)
KIND_NEW :: u8(10)
@(private)
KIND_BYTE :: u8(11)
@(private)
KIND_ERASE :: u8(12)
@(private)
KIND_CANCEL_DRAFT :: u8(13)
@(private)
KIND_REVIEW :: u8(14)
@(private)
KIND_CANCEL_CREATE :: u8(15)
@(private)
KIND_YES_CREATE :: u8(16)
@(private)
NAME_KEYS :: "abcdefghijklmnopqrstuvwxyz0123456789-_"

@(private)
Confirm_Purpose :: enum {Remove, Create}

@(private)
Create_View :: struct {
	sequence:   u64,
	editor:     u64, // key stamp of this editor's buttons
	stamp:      u64, // profile observation that authorized the draft
	draft:      lc.Profile_Name,
	overflow:   bool,
	name:       lc.Profile_Name, // frozen at Review; kept after posting
	key:        u64, // canonical action key
	ticket:     u64,
	answered:   bool,
	code:       u8,
	note_stamp: u64,
}

@(private)
create_available :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data) -> bool {
	return s.write_ticket == 0 && s.creation.ticket == 0 &&
	       data.stamp != 0 && data.stamp <= screenfence.MAX_STAMP &&
	       !v.shell.model.health[v.section].failed && can_create(&data.profiles)
}

@(private)
draft_live :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data) -> bool {
	return s.creation.stamp == data.stamp && create_available(s, v, data)
}

@(private)
valid_draft :: proc(s: ^Screen_State, data: ^Data) -> bool {
	if s.creation.overflow {return false}
	name, ok := lc.profile_name(lc.name_string(&s.creation.draft))
	if !ok {return false}
	_, exists := profile_named(&data.profiles, name)
	return !exists
}

// The buttons for one draft and the confirmation have separate identities.
@(private)
begin_create :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data, key: u64) -> bool {
	c := &s.creation
	if c.editor != 0 || s.confirm.phase != .Idle || !create_available(s, v, data) ||
	   !appshell.view_presented(v) || key != screenfence.key_make(data.stamp, 0) ||
	   c.sequence >= screenfence.MAX_STAMP {return false}
	c.sequence += 1
	c.editor, c.stamp = c.sequence, data.stamp
	c.draft, c.overflow = {}, false
	s.note_n = 0
	return true
}

@(private)
cancel_create :: proc(s: ^Screen_State) -> bool {
	if s.creation.editor == 0 && !(s.purpose == .Create && armed(s)) {return false}
	s.creation.editor, s.creation.draft, s.creation.overflow = 0, {}, false
	if s.purpose == .Create {
		step(s, {kind = .Back})
		s.purpose = .Remove
	}
	return true
}

@(private)
draw_editor :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, area: ui.Rect) {
	if !appshell.frame_push_clip(f, area) {return}
	defer appshell.frame_pop_clip(f)
	x, width := area.left + 24, area.width - 48
	y := area.top
	cols := int(width / 36)
	shown := lc.name_string(&s.creation.draft)
	if shown == "" {shown = "Enter a profile name"}
	measure, err := txt.font_measure(&f.fonts[appshell.Style.Strong], shown)
	if area.width < 348 || cols < 1 || err != .None || measure.advance > f64(width) ||
	   y + 72 + f32((len(NAME_KEYS)+cols-1)/cols)*36 > area.top + area.height {
		appshell.frame_label(f, "Enlarge the window to enter a profile name.", .Small, x, y + 18, width, v.theme.ink)
		return
	}
	appshell.frame_label(f, shown, .Strong, x, y + 20, width, v.theme.ink)
	note := "Use 1–32 characters. Start with a lowercase letter."
	if s.creation.overflow {note = "A profile name can have at most 32 characters. Press Backspace before reviewing."}
	if !s.creation.overflow {
		if data, ok := data_of(v); ok {
			if _, exists := profile_named(&data.profiles, s.creation.draft); exists {note = "That profile already exists."}
		}
	}
	appshell.frame_label(f, note, .Small, x, y + 41, width, v.theme.ink_secondary)
	y += 52
	keys := NAME_KEYS
	for i in 0 ..< len(keys) {
		r := ui.Rect{x + f32(i % cols) * 36, y + f32(i / cols) * 36, 32, 30}
		// An otherwise valid addition at the length limit reports overflow.
		_, valid := lc.profile_name(keys[i:i+1])
		allowed := s.creation.draft.n != 0 || valid
		if allowed {
			appshell.frame_button(f, r, {KIND_BYTE, screenfence.key_make(s.creation.editor, i)},
				keys[i:i+1], 9, v.theme.subtle, v.theme.ink)
		} else {
			appshell.frame_label(f, keys[i:i+1], .Small, r.left + 9, r.top + 19, 20, v.theme.ink_secondary)
		}
	}
}

@(private)
draw_create_bar :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, bar, left_button, right_button: ui.Rect) -> bool {
	c := &s.creation
	if s.purpose == .Create && armed(s) {
		text: [80]u8
		prompt := appshell.Prompt{
			question = fmt.bprintf(text[:], "Create profile %s?", lc.name_string(&c.name)),
			yes = "Yes, create", keep = "Cancel",
			yes_to = {KIND_YES_CREATE, s.confirm.run}, keep_to = {KIND_CANCEL_CREATE, s.confirm.run},
		}
		if appshell.frame_confirm(f, v.theme, bar, prompt) {s.prompt_drawn = s.confirm.run}
		return true
	}
	if c.editor == 0 {return false}
	key := screenfence.key_make(c.editor, 0)
	width := min(BUTTON, (bar.width - 48) / 3)
	right := ui.Rect{right_button.left + right_button.width - width, right_button.top, width, right_button.height}
	left := ui.Rect{right.left - width - 8, left_button.top, width, left_button.height}
	erase := ui.Rect{left.left - width - 8, left.top, width, left.height}
	if c.draft.n != 0 {
		appshell.frame_button(f, erase, {KIND_ERASE, key}, "Backspace", BUTTON_PAD, v.theme.subtle, v.theme.ink)
	}
	appshell.frame_button(f, left, {KIND_CANCEL_DRAFT, key}, "Cancel", BUTTON_PAD, v.theme.subtle, v.theme.ink)
	data, ok := data_of(v)
	if ok && draft_live(s, v, data) && valid_draft(s, data) {
		appshell.frame_button(f, right, {KIND_REVIEW, key}, "Review", BUTTON_PAD, v.theme.pill, v.theme.ink_inverse)
	}
	return true
}

@(private)
edit_create :: proc(s: ^Screen_State, v: ^appshell.View, t: appshell.Target) -> bool {
	c := &s.creation
	if c.editor == 0 || !appshell.view_presented(v) {return false}
	data, ok := data_of(v)
	if !ok || !draft_live(s, v, data) {return cancel_create(s)}
	index, live := screenfence.key_open(t.key, c.editor, len(NAME_KEYS))
	if !live {return false}
	if t.kind == KIND_BYTE {
		if c.draft.n == lc.MAX_NAME {
			c.overflow = true
			return true
		}
		if c.overflow {return false}
		name := c.draft
		keys := NAME_KEYS
		name.buf[name.n] = keys[index]
		name.n += 1
		parsed, valid := lc.profile_name(lc.name_string(&name))
		if !valid {return false}
		c.draft = parsed
		return true
	}
	if index != 0 {return false}
	switch t.kind {
	case KIND_CANCEL_DRAFT: return cancel_create(s)
	case KIND_ERASE:
		if c.draft.n == 0 {return false}
		c.draft.n -= 1
		c.draft.buf[c.draft.n] = 0
		c.overflow = false
		return true
	case KIND_REVIEW:
		if !valid_draft(s, data) || c.sequence >= screenfence.MAX_STAMP {return false}
		c.sequence += 1
		c.name = c.draft
		c.editor, c.draft = 0, {}
		c.key = screenfence.key_make(data.stamp, 0)
		s.purpose = .Create
		// A prompt always has a different key from the row-zero action.
		prompt := screenfence.key_make(c.sequence, 1)
		changed, _ := step(s, {kind = .Arm, run = prompt, live = true})
		return changed
	}
	return false
}

@(private)
confirm_create :: proc(s: ^Screen_State, v: ^appshell.View, key: u64) -> bool {
	c := &s.creation
	if s.purpose != .Create || !armed(s) || key != s.confirm.run ||
	   key != s.prompt_drawn || !appshell.view_presented(v) {return false}
	data, ok := data_of(v)
	live := ok && draft_live(s, v, data) && c.key == screenfence.key_make(data.stamp, 0)
	if live {
		_, duplicate := profile_named(&data.profiles, c.name)
		_, valid := lc.profile_name(lc.name_string(&c.name))
		live = valid && !duplicate
	}
	changed, send := step(s, {kind = .Confirm, live = live})
	if send {
		ticket, posted := appmodel.hub_post_value(v.shell.model.hub, v.section, VERB_CREATE, c.key, c.name.buf[:c.name.n])
		if posted {
			c.ticket = ticket
			step(s, {kind = .Posted, ticket = ticket})
		} else {
			v.shell.refused += {v.section}
			step(s, {kind = .Refused})
			set_note(s, "Too many requests are waiting. Review the name again.")
			s.purpose = .Remove
		}
	}
	if s.confirm.phase == .Idle {s.purpose = .Remove}
	return changed
}

@(private)
settle_create :: proc(s: ^Screen_State, v: ^appshell.View) {
	c := &s.creation
	if c.ticket == 0 || !c.answered {return}
	data, ok := data_of(v)
	if c.code == u8(Code.Done) || c.code == u8(Code.Uncertain) {
		if !ok || v.shell.model.health[v.section].failed ||
		   appshell.view_acted(v) < c.ticket || data.creation.ticket != c.ticket {return}
		switch {
		case data.profiles.state == .Refused:
			if c.code == u8(Code.Uncertain) {
				set_note(s, "Creation is uncertain and the profiles could not be read.")
			} else {
				set_note(s, "The profiles could not be read after creation.")
			}
		case c.code == u8(Code.Uncertain):
			outcome_note(s, VERB_CREATE, c.code, &c.name)
		case data.creation.match:
			text: [100]u8
			set_note(s, fmt.bprintf(text[:], "Created profile %s.", lc.name_string(&c.name)))
		case:
			set_note(s, "The profiles changed before creation could be confirmed.")
		}
	} else {
		outcome_note(s, VERB_CREATE, c.code, &c.name)
	}
	if ok {c.note_stamp = data.stamp}
	c.ticket, c.answered = 0, false
	s.purpose = .Remove
}

@(private)
create_blocks_profiles :: proc(s: ^Screen_State) -> bool {
	return s.creation.editor != 0 || s.creation.ticket != 0 || (s.purpose == .Create && armed(s))
}
