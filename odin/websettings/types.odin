// Package websettings holds the pure decisions of the loopback settings
// surface for scoped API keys and server-open. It borrows facts for one call and
// returns bounded values. It has no transport, storage, clock or entropy.
// See docs/migration/noko-legacy-web-settings.md.
package websettings

MAX_KEYS :: 64
NAME_MAX :: 200
ID_MAX :: 64
DIGEST_BYTES :: 32
TOKEN_PREFIX :: "noko_"
PLUGIN_PREFIX :: "noko_plg_"
TOKEN_PAYLOAD_LEN :: 43
TOKEN_LEN :: len(TOKEN_PREFIX) + TOKEN_PAYLOAD_LEN
// The legacy default when no operator changed the policy.
REQUIRE_CLIENT_KEY_DEFAULT :: true

Purpose :: enum u8 {
	Client,
	Worker,
}

Scope :: enum u8 {
	Read,
	Operate,
	Admin,
}

Activation :: enum u8 {
	Provisional,
	Active,
	Revoked,
}

purpose_names := [Purpose]string {
	.Client = "client",
	.Worker = "worker",
}

scope_names := [Scope]string {
	.Read    = "read",
	.Operate = "operate",
	.Admin   = "admin",
}

activation_names := [Activation]string {
	.Provisional = "provisional",
	.Active      = "active",
	.Revoked     = "revoked",
}

// Owned bounded text, so records never borrow a request or a row.
Text :: struct($N: int) {
	len:   int,
	bytes: [N]u8,
}

text_of :: proc(t: ^$T/Text) -> string {
	return string(t.bytes[:t.len])
}

text_make :: proc($N: int, value: string) -> (t: Text(N), ok: bool) {
	if len(value) > N {return {}, false}
	t.len = copy(t.bytes[:], value)
	return t, true
}

// Public metadata. It never holds a token or a digest.
Record :: struct {
	id:          Text(ID_MAX),
	name:        Text(NAME_MAX),
	purpose:     Purpose,
	worker_id:   Text(ID_MAX), // empty means no worker binding
	scope:       Scope,
	created_at:  i64,
	has_expires: bool,
	expires_at:  i64,
	has_revoked: bool,
	revoked_at:  i64,
	activation:  Activation,
}

// The only persistent secret material is the digest.
Stored_Key :: struct {
	record: Record,
	digest: [DIGEST_BYTES]u8,
}

State :: struct {
	require_client_key: bool,
	revision:           u64,
	count:              int,
	keys:               [MAX_KEYS]Stored_Key,
}

initial_state :: proc() -> State {
	return State{require_client_key = REQUIRE_CLIENT_KEY_DEFAULT}
}

// Revocation dominates whatever activation was stored.
effective_activation :: proc(record: Record) -> Activation {
	if record.has_revoked || record.activation == .Revoked {return .Revoked}
	return record.activation
}

// Identifiers are bounded visible ASCII without separators or quoting.
id_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > ID_MAX {return false}
	for i in 0 ..< len(id) {
		switch id[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		case:
			return false
		}
	}
	return true
}

// A one-time plaintext token in the ordinary namespace. Plugin tokens belong
// elsewhere and are never accepted or issued here.
token_admitted :: proc(token: string) -> bool {
	if len(token) != TOKEN_LEN || token[:len(TOKEN_PREFIX)] != TOKEN_PREFIX {return false}
	if token[:len(PLUGIN_PREFIX)] == PLUGIN_PREFIX {return false}
	for i in len(TOKEN_PREFIX) ..< len(token) {
		switch token[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		case:
			return false
		}
	}
	return true
}
