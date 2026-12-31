package modelfetch

// Model lists from a fixed table of sources. A request carries the source's own
// headers and, for a keyed source, the user's key for that provider. Nothing
// about the user, project, host or stored config leaves the machine.
// See docs/migration/noko-model-discovery.md sections 2 and 9.

import mc "../modelconfig"

Reason :: enum u8 {
	None,
	Usage,
	No_Source,
	Credential,
	Resolve,
	Connect,
	Tls,
	Timeout,
	Status,
	Redirect,
	Too_Large,
	Truncated,
	Content_Type,
	Malformed,
	Partial,
	Empty,
	Too_Many,
	Bad_Model,
	Bad_Default,
	Launch,
	Child,
	Cancelled,
	Memory,
	Unavailable,
	Stale,
	Denied,
	Unconfirmed_Pricing,
}

reason_text :: proc "contextless" (r: Reason) -> string {
	switch r {
	case .None:         return "ok"
	case .Usage:        return "usage"
	case .No_Source:    return "no_confirmed_source"
	case .Credential:   return "credential"
	case .Resolve:      return "resolve"
	case .Connect:      return "connect"
	case .Tls:          return "tls"
	case .Timeout:      return "timeout"
	case .Status:       return "status"
	case .Redirect:     return "redirect"
	case .Too_Large:    return "too_large"
	case .Truncated:    return "truncated"
	case .Content_Type: return "content_type"
	case .Malformed:    return "malformed"
	case .Partial:      return "partial"
	case .Empty:        return "empty"
	case .Too_Many:     return "too_many"
	case .Bad_Model:    return "bad_model"
	case .Bad_Default:  return "bad_default"
	case .Launch:       return "launch"
	case .Child:        return "child"
	case .Cancelled:    return "cancelled"
	case .Memory:       return "memory"
	case .Unavailable:  return "pricing_unavailable"
	case .Stale:        return "pricing_stale"
	case .Denied:       return "pricing_denied"
	case .Unconfirmed_Pricing: return "pricing_source_units_unconfirmed"
	}
	return "usage"
}

Request :: struct {
	route:                        mc.Route,
	source:                       mc.Source,
	credential:                   string, // borrowed, "" when keyless
	loopback_port:                u16,    // 0 in production
	executable, home, codex_home: string, // Codex only
	now:                          i64,
	cancel:                       proc() -> bool,
}

// Sent instead of a key on the plain loopback path, which never takes a real one.
LOOPBACK_TOKEN :: "loopback-fixture-token"

BODY_CAP :: 4 * 1024 * 1024
MODELS_DEV_CAP :: 16 * 1024 * 1024
ERROR_CAP :: 64 * 1024

@(private)
Endpoint :: struct {
	base, path: string,
	keyed:      bool,
}

@(private)
endpoint_of :: proc "contextless" (s: mc.Source) -> (Endpoint, bool) {
	#partial switch s {
	case .Anthropic_Api:
		return {"https://api.anthropic.com", "/v1/models?limit=1000", true}, true
	case .OpenAI_Api:
		return {"https://api.openai.com", "/v1/models", true}, true
	case .Gemini_Api:
		return {"https://generativelanguage.googleapis.com", "/v1beta/models?pageSize=1000", true}, true
	case .OpenRouter_Api:
		return {"https://openrouter.ai", "/api/v1/models", false}, true
	case .Models_Dev:
		return {"https://models.dev", "/api.json", false}, true
	}
	return {}, false
}

// True when the source takes the user's key for its provider.
source_keyed :: proc "contextless" (s: mc.Source) -> bool {
	e, ok := endpoint_of(s)
	return ok && e.keyed
}

// The provider ID models.dev files a route's models under.
@(private)
catalogue_provider :: proc "contextless" (r: mc.Route) -> string {
	#partial switch r {
	case .Claude_Code, .Anthropic: return "anthropic"
	case .OpenAI: return "openai"
	case .Gemini: return "google"
	}
	return ""
}
