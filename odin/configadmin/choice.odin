package configadmin

// The durable spelling of a saved vendor and model pair, and its membership in
// the choices of one checked runtime snapshot. Spelling alone grants nothing.

import "core:strings"

VENDOR_ANTHROPIC :: DEFAULT_VENDOR
VENDOR_OPENAI :: "openai"
VENDOR_GOOGLE :: "google"
// Every custom registration has its own vendor key, the prefix and the whole ID.
CUSTOM_VENDOR_PREFIX :: "instance/"
// The registration ID and model bounds of the provider metadata grammar.
MAX_INSTANCE_ID :: 64
MAX_CHOICE_MODEL :: 128
RESERVED_MODEL :: "default"

// One selectable pair. Strings borrow the snapshot that produced it.
Choice :: struct {
	vendor, model: string,
	is_default:    bool, // the configured default model of this vendor's backend
}

// Targeted negative control for the replay gate. Production builds leave this
// empty. The accepted value is sibling.
@(private)
CHOICE_MUTANT :: #config(CONFIGADMIN_CHOICE_MUTANT, "")

@(private)
custom_vendor :: proc(vendor: string) -> bool {
	return len(vendor) > len(CUSTOM_VENDOR_PREFIX) && vendor[:len(CUSTOM_VENDOR_PREFIX)] == CUSTOM_VENDOR_PREFIX
}

// Both halves must name one offered pair.
choice_member :: proc(choices: []Choice, vendor, model: string) -> bool {
	for choice in choices {
		same := choice.vendor == vendor
		if CHOICE_MUTANT == "sibling" && custom_vendor(choice.vendor) && custom_vendor(vendor) {same = true}
		if same && choice.model == model {return true}
	}
	return false
}

// [a-z0-9][a-z0-9/_-]{0,63}. An internal slash is part of the ID.
valid_instance_id :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_INSTANCE_ID {return false}
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || (i > 0 && (c == '/' || c == '_' || c == '-'))) {return false}
	}
	return true
}

// Syntax of a stored pair. Membership is decided against a live snapshot.
valid_choice_syntax :: proc(vendor, model: string) -> bool {
	switch vendor {
	case VENDOR_ANTHROPIC, VENDOR_OPENAI, VENDOR_GOOGLE:
	case:
		if !custom_vendor(vendor) || !valid_instance_id(vendor[len(CUSTOM_VENDOR_PREFIX):]) {return false}
	}
	return model != RESERVED_MODEL && clean(model, MAX_CHOICE_MODEL) && strings.trim_space(model) != ""
}

// What one managed listener observation means for the saved HTTP settings.
Http_Status :: struct {
	bound_port:       Maybe(u16),
	restart_required: bool,
	running:          bool,
}

// listener is absent when the host manages no listener. A restart is needed
// whenever the bound port differs from the enabled configured port.
http_status :: proc(enabled: bool, configured: u16, listener: Maybe(u16)) -> Http_Status {
	bound, running := listener.?
	settled := running ? enabled && bound == configured : !enabled
	return Http_Status{bound_port = listener, restart_required = !settled, running = running}
}
