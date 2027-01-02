package agentusage

import agent "../../vendor/miko/agent"

// The one checked descriptor of every Miko vendor. A provider keeps its own
// identity even when several providers share a transport.

Row_Style :: enum u8 {
	Invalid,
	Serial,
	Standalone,
}

Descriptor :: struct {
	transport: Transport,
	label:     string, // static
	style:     Row_Style,
}

// Explicit conversion. The enums are never cast into each other. On failure
// the result is Invalid.
vendor_provider :: proc(v: agent.Vendor) -> (Provider, bool) {
	switch v {
	case .ClaudeCode:  return .Claude_Code, true
	case .Codex:       return .Codex, true
	case .Antigravity: return .Antigravity, true
	case .PiRpc:       return .Pi_Rpc, true
	case .CursorAcp:   return .Cursor_Acp, true
	case .KiroAcp:     return .Kiro_Acp, true
	case .OpenCodeAcp: return .Open_Code_Acp, true
	case .MuseAcp:     return .Muse_Acp, true
	case .Cursor:      return .Cursor, true
	case .CursorApi:   return .Cursor_Api, true
	case .OpenAi:      return .Open_Ai, true
	case .Anthropic:   return .Anthropic, true
	case .Gemini:      return .Gemini, true
	case .OpenRouter:  return .Open_Router, true
	}
	return .Invalid, false
}

describe :: proc(p: Provider) -> (Descriptor, bool) {
	switch p {
	case .Invalid:       return {}, false
	case .Claude_Code:   return {transport = .Claude_Stream, label = "claude", style = .Serial}, true
	case .Codex:         return {transport = .Codex_App_Server, label = "codex", style = .Serial}, true
	case .Antigravity:   return {transport = .Acp, label = "antigravity", style = .Serial}, true
	case .Pi_Rpc:        return {transport = .Pi_Rpc, label = "pi-rpc", style = .Serial}, true
	case .Cursor_Acp:    return {transport = .Acp, label = "cursor-acp", style = .Serial}, true
	case .Kiro_Acp:      return {transport = .Acp, label = "kiro-acp", style = .Serial}, true
	case .Open_Code_Acp: return {transport = .Acp, label = "opencode-acp", style = .Serial}, true
	case .Muse_Acp:      return {transport = .Acp, label = "muse-acp", style = .Serial}, true
	case .Cursor:        return {transport = .Cursor_Cli, label = "cursor", style = .Standalone}, true
	case .Cursor_Api:    return {transport = .Http, label = "cursor-api", style = .Serial}, true
	case .Open_Ai:       return {transport = .Http, label = "openai", style = .Serial}, true
	case .Anthropic:     return {transport = .Http, label = "anthropic", style = .Serial}, true
	case .Gemini:        return {transport = .Http, label = "gemini", style = .Serial}, true
	case .Open_Router:   return {transport = .Http, label = "openrouter", style = .Serial}, true
	}
	return {}, false
}
