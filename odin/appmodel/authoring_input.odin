package appmodel

import "core:crypto"
import "core:mem"
import appservice "../appservice"
import "core:sync"

AUTHOR_INPUT_MAX :: 524_288

// The hub owns the single pending input. Only the bound source action can move
// it out, and its handler wipes it before returning.
@(private)
Author_Input :: struct {
	data: []u8,
	action: Action,
}

@(private)
author_input_clear :: proc(h: ^Hub) {
	if len(h.author_input.data) != 0 {
		mem.zero_explicit(raw_data(h.author_input.data), len(h.author_input.data))
		delete(h.author_input.data, h.allocator)
	}
	h.author_input = {}
}

hub_authoring :: proc(h: ^Hub) -> bool {
	return h != nil && h.env.authoring_hub == h
}

hub_post_authoring :: proc(h: ^Hub, section: int, verb: u8, key: u64, text: string, expected := Desktop_Stamp{}) -> (ticket: u64, ok: bool) {
	if !hub_authoring(h) || section < 0 || section >= h.count || h.sources[section].id != "flows" ||
	   len(text) == 0 || len(text) > AUTHOR_INPUT_MAX {return 0, false}
	{
		sync.mutex_lock(&h.mutex)
		defer sync.mutex_unlock(&h.mutex)
		stamp := desktop_observe(h.env.desktop)
		if h.stopped || h.next_ticket == max(u64) || h.author_input.data != nil ||
		   (expected != {} && stamp != expected) ||
		   h.queued + h.running + h.outcome_count >= h.room || h.queued >= MAX_ACTIONS {return 0, false}
		data, err := make([]u8, len(text), h.allocator)
		if err != nil {return 0, false}
		copy(data, text)
		h.next_ticket += 1
		ticket = h.next_ticket
		action := Action{ticket = ticket, section = section, verb = verb, key = key, value_n = 16, selection = stamp}
		crypto.rand_bytes(action.value[:action.value_n])
		h.author_input = {data, action}
		h.queue[(h.queue_first + h.queued) % MAX_ACTIONS] = action
		h.queued += 1
	}
	appservice.signal_notify(&h.signal)
	return ticket, true
}

hub_take_authoring :: proc(h: ^Hub, action: Action) -> []u8 {
	if !hub_authoring(h) {return nil}
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if h.author_input.action != action || action.ticket == 0 ||
	   action.selection != desktop_observe(h.env.desktop) {return nil}
	data := h.author_input.data
	h.author_input = {}
	return data
}

hub_release_authoring :: proc(h: ^Hub, moved: []u8) {
	if len(moved) == 0 {return}
	mem.zero_explicit(raw_data(moved), len(moved))
	delete(moved, h.allocator)
}
