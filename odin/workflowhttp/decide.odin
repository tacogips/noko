package workflowhttp

// The closed argument grammar of `noko workflow run --http`. Pure: it opens
// nothing, and no refusal repeats an argument.

import "../adapter"
import fr "../flowrun"

MAX_ARGS :: 32
MIN_FD :: 3
MAX_FD :: 65535

Request :: struct {
	help:           bool,
	route:          adapter.Route,
	provider, grant_provider, model, grant_model, endpoint, grant_endpoint: string,
	credential_fd:  i32,
	revoke_fd:      i32, // -1 when absent
	max_steps:      u32,
	deadline_ms:    u64,
	usage:          bool,
	path:           string,
}

// True when the tail after `workflow run` selects this form: the exact token
// --http is an option name before the file. A tail that starts with --store is
// the durable form and never selected.
claims :: proc "contextless" (tail: []string) -> bool {
	if len(tail) == 0 || tail[0] == "--store" {
		return false
	}
	for i := 0; i < len(tail); i += 1 {
		switch tail[i] {
		case "--http":
			return true
		case "--authorize-launch", "--usage", "--help":
		case "--grant-provider", "--model", "--grant-model", "--endpoint", "--grant-endpoint",
		     "--credential-fd", "--revoke-fd", "--max-steps", "--deadline-ms":
			i += 1
		case:
			return false
		}
	}
	return false
}

@(private)
decimal :: proc "contextless" (s: string, lo, hi: u64) -> (n: u64, ok: bool) {
	if len(s) < 1 || len(s) > 8 || (s[0] == '0' && len(s) > 1) {
		return 0, false
	}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
		n = n * 10 + u64(s[i] - '0')
	}
	return n, n >= lo && n <= hi
}

@(private)
Opt :: enum u8 {
	Authorize, Http, Grant_Provider, Model, Grant_Model, Endpoint, Grant_Endpoint,
	Credential_Fd, Revoke_Fd, Max_Steps, Deadline_Ms, Usage,
}

@(private)
opt_names := [Opt]string {
	.Authorize = "--authorize-launch", .Http = "--http", .Grant_Provider = "--grant-provider", .Model = "--model",
	.Grant_Model = "--grant-model", .Endpoint = "--endpoint", .Grant_Endpoint = "--grant-endpoint",
	.Credential_Fd = "--credential-fd", .Revoke_Fd = "--revoke-fd", .Max_Steps = "--max-steps",
	.Deadline_Ms = "--deadline-ms", .Usage = "--usage",
}

@(private)
REQUIRED :: bit_set[Opt]{.Authorize, .Http, .Grant_Provider, .Model, .Grant_Model, .Endpoint, .Grant_Endpoint, .Credential_Fd}

// Each option at most once, the file last and never starting with a dash.
decide :: proc(tail: []string) -> (req: Request, ok: bool) {
	if len(tail) == 2 && tail[0] == "--http" && tail[1] == "--help" {
		return {help = true}, true
	}
	if len(tail) < 2 || len(tail) > MAX_ARGS {
		return {}, false
	}
	req = {credential_fd = -1, revoke_fd = -1, max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS}
	seen: bit_set[Opt]
	i := 0
	for i < len(tail) - 1 {
		opt: Opt
		found := false
		for name, o in opt_names {
			if tail[i] == name {
				opt, found = o, true
				break
			}
		}
		if !found || opt in seen {
			return {}, false
		}
		seen += {opt}
		i += 1
		if opt == .Authorize || opt == .Usage {
			req.usage = req.usage || opt == .Usage
			continue
		}
		if i >= len(tail) - 1 {
			return {}, false
		}
		v := tail[i]
		i += 1
		n: u64
		good := true
		switch opt {
		case .Authorize, .Usage:
		case .Http:           req.provider = v
		case .Grant_Provider: req.grant_provider = v
		case .Model:          req.model = v
		case .Grant_Model:    req.grant_model = v
		case .Endpoint:       req.endpoint = v
		case .Grant_Endpoint: req.grant_endpoint = v
		case .Credential_Fd:
			n, good = decimal(v, MIN_FD, MAX_FD)
			req.credential_fd = i32(n)
		case .Revoke_Fd:
			n, good = decimal(v, MIN_FD, MAX_FD)
			req.revoke_fd = i32(n)
		case .Max_Steps:
			n, good = decimal(v, 1, fr.MAX_BUDGET)
			req.max_steps = u32(n)
		case .Deadline_Ms:
			n, good = decimal(v, 1, fr.MAX_DEADLINE_MS)
			req.deadline_ms = n
		}
		if !good || len(v) == 0 {
			return {}, false
		}
	}
	if i != len(tail) - 1 || seen & REQUIRED != REQUIRED || req.credential_fd == req.revoke_fd {
		return {}, false
	}
	req.path = tail[i]
	if len(req.path) == 0 || len(req.path) > fr.MAX_PATH_BYTES || req.path[0] == '-' {
		return {}, false
	}
	req.route, ok = adapter.parse_http_provider(req.provider)
	return req, ok
}
