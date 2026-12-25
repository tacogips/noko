#+test
package runhost

import "core:testing"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

@(private = "file")
command_header :: proc() -> rs.Header {
	h := rs.Header{identity = {run_id = 9}, limit = 4, deadline_ms = 10, commands = true}
	h.identity.definition[0], h.identity.policy[0] = 1, 2
	return h
}

@(private = "file")
reseal :: proc(bytes: ^[BINDING_BYTES]u8) {
	digest := sha256(bytes[:200])
	copy(bytes[200:], digest[:])
}

@(test)
command_binding_is_the_plan_magic_with_the_version_two_header :: proc(t: ^testing.T) {
	h := command_header()
	bytes, ok := build_binding_command(h, {0 = 3}, {0 = 4})
	testing.expect(t, ok && string(bytes[:8]) == BINDING_MAGIC_PLAN && string(bytes[8:16]) == "NOKORUN2")
	info, good := decode_binding_info(bytes[:])
	testing.expect(t, good && info.header.commands && info.kind == .Ordinary && info.version == .Plan_1 &&
		info.header.identity == h.identity)
	_, _, _, contract, decoded := decode_binding_contract(bytes[:])
	testing.expect(t, decoded && contract == .V1)
	// Only a command header is built this way, and never any other way.
	plain := h
	plain.commands = false
	_, ok = build_binding_command(plain, {}, {})
	testing.expect(t, !ok)
	_, ok = build_binding_plan(.Ordinary, h, {}, {})
	testing.expect(t, !ok)
	_, ok = build_binding(h, {}, {})
	testing.expect(t, !ok)
	// The version two header under another plan magic is refused.
	for magic in ([?]string{BINDING_MAGIC_PLAN_MODEL, BINDING_MAGIC_PLAN_PROFILE, BINDING_MAGIC_HTTP}) {
		other := bytes
		copy(other[:8], magic)
		reseal(&other)
		_, _, _, _, accepted := decode_binding_contract(other[:])
		testing.expect(t, !accepted)
	}
}

@(test)
no_binding_magic_takes_a_command_journal_header :: proc(t: ^testing.T) {
	h := command_header()
	enc, ok := st.encode_header(h)
	testing.expect(t, ok)
	plain := h
	plain.commands = false
	control, cok := st.encode_header(plain)
	testing.expect(t, cok)
	magics := [?]string{
		BINDING_MAGIC, BINDING_MAGIC_V2, BINDING_MAGIC_V3, BINDING_MAGIC_PLAN, BINDING_MAGIC_PLAN_MODEL,
		BINDING_MAGIC_PLAN_PROFILE, BINDING_MAGIC_DERIVED, BINDING_MAGIC_V4,
	}
	// Only the monitored binding takes a receipt for a monitored header.
	observed := h
	observed.commands, observed.monitored, observed.stall_ms = false, true, 5
	monitored, mok := st.encode_header(observed)
	testing.expect(t, mok)
	for magic in magics {
		bytes: [BINDING_BYTES]u8
		copy(bytes[:8], magic)
		copy(bytes[8:], enc[:])
		reseal(&bytes)
		_, _, _, _, accepted := decode_binding_contract(bytes[:])
		testing.expectf(t, !accepted, "%s took a command header", magic)
		_, encoded := encode_receipt({binding = bytes, revision = 1, run_id = h.identity.run_id})
		testing.expectf(t, !encoded, "%s got a receipt for a command header", magic)
		copy(bytes[8:], control[:])
		reseal(&bytes)
		_, _, _, _, accepted = decode_binding_contract(bytes[:])
		testing.expectf(t, accepted, "%s refused its control", magic)
		if magic == BINDING_MAGIC_V4 {
			copy(bytes[8:], monitored[:])
			reseal(&bytes)
		}
		_, encoded = encode_receipt({binding = bytes, revision = 1, run_id = h.identity.run_id})
		testing.expectf(t, encoded, "%s got no receipt for its control", magic)
	}
	for magic in ([?]string{BINDING_MAGIC_REVIEW, BINDING_MAGIC_CATALOG, BINDING_MAGIC_WINDOW}) {
		bytes: [BINDING_BYTES]u8
		copy(bytes[:8], magic)
		copy(bytes[8:], enc[:])
		reseal(&bytes)
		_, _, _, review := decode_binding_review(bytes[:])
		_, _, _, catalog := decode_binding_catalog(bytes[:])
		_, _, _, window := decode_window_binding(bytes[:])
		testing.expectf(t, !review && !catalog && !window, "%s took a command header", magic)
		_, encoded := encode_receipt({binding = bytes, revision = 1, run_id = h.identity.run_id})
		testing.expectf(t, !encoded, "%s got a receipt for a command header", magic)
		copy(bytes[8:], control[:])
		reseal(&bytes)
		_, _, _, review = decode_binding_review(bytes[:])
		_, _, _, catalog = decode_binding_catalog(bytes[:])
		_, _, _, window = decode_window_binding(bytes[:])
		testing.expectf(t, review || catalog || window, "%s refused its control", magic)
		_, encoded = encode_receipt({binding = bytes, revision = 1, run_id = h.identity.run_id})
		testing.expectf(t, encoded, "%s got no receipt for its control", magic)
	}
}

@(test)
the_commands_pair_is_removed_once_and_whole :: proc(t: ^testing.T) {
	buf: [32]string
	out, dir, found, ok := strip_commands({"--store", "/s", "--commands", "/w", "--authorize-launch", "f"}, &buf)
	testing.expect(t, ok && found && dir == "/w" && len(out) == 3 && out[2] == "f")
	// With an agent grant the authorization stays for it.
	out, _, _, ok = strip_commands({"--claude", "/c", "--authorize-launch", "--commands", "/w"}, &buf)
	testing.expect(t, ok && len(out) == 3 && out[2] == "--authorize-launch")
	out, _, found, ok = strip_commands({"--store", "/s"}, &buf)
	testing.expect(t, ok && !found && len(out) == 2)
	for bad in ([?][]string{
		{"--commands"},
		{"--commands", "/w"},
		{"--commands", "w", "--authorize-launch"},
		{"--commands", "/w/", "--authorize-launch"},
		{"--commands", "/w", "--authorize-launch", "--authorize-launch"},
		{"--commands", "/w", "--commands", "/w", "--authorize-launch"},
	}) {
		_, _, _, good := strip_commands(bad, &buf)
		testing.expect(t, !good)
	}
}

@(test)
the_fingerprint_seals_the_directory_and_the_agent_grant :: proc(t: ^testing.T) {
	grant := fr.Grant{model = "m"}
	commands :: proc(dir: string, has_grant: bool, grant: fr.Grant) -> [32]u8 {
		return seal_of_request({commands = true, command_dir = dir, has_grant = has_grant, grant = grant})
	}
	base := commands("/w", false, {})
	testing.expect(t, base == commands("/w", false, grant))
	testing.expect(t, base != commands("/x", false, {}))
	testing.expect(t, base != commands("/w", true, grant))
	other := grant
	other.model = "n"
	testing.expect(t, commands("/w", true, grant) != commands("/w", true, other))
	testing.expect(t, base != grant_fingerprint(false, {}))
}
