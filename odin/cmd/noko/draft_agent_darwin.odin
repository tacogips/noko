#+build darwin
package main

// The agent behind POST /api/v1/workflow-editor/drafts
// (docs/migration/noko-workflow-draft.md). HOME, the model default, the turn
// folders and the threads live here. The decisions are in odin/webeditor.

import "../../agentaccess"
import delegate "../../delegate"
import mc "../../modelconfig"
import pdfcli "../../pdfcli"
import webcli "../../webcli"
import webhost "../../webhost"
import "core:mem"

import draftagent "../../webhost/draftagent"

@(private = "file")
draft_say :: proc(parts: ..string) {
	_ = pdfcli.write_all(.Err, "noko serve: error: ")
	for p in parts {_ = pdfcli.write_all(.Err, p)}
	_ = pdfcli.write_all(.Err, "\n")
}

// Validates the whole grant before the listener exists. Writes its own error.
@(private = "file")
draft_agent_open :: proc(config: webcli.Draft_Config, allocator: mem.Allocator) -> (drafter: webhost.Drafter, exit: int) {
	agent, known := delegate.agent_parse(config.agent)
	if !known {
		draft_say("unknown --editor-agent")
		return {}, 2
	}
	route, routed := mc.route_parse(config.agent)
	if !routed {
		draft_say("this agent cannot write a draft")
		return {}, 2
	}
	access, stated := agentaccess.resolve(config.access, config.access != "")
	if !stated {
		draft_say("--editor-agent-access is read-only, workspace-write or danger-full-access")
		return {}, 2
	}
	if config.home != "" && agent != .Claude_Code {
		draft_say("--editor-agent-home is only used by claude-code")
		return {}, 2
	}
 if config.model == "" {
  model, code := configured_model(route, allocator)
  if code != 0 {return {}, code}
  config_model := config
  config_model.model = model
  defer delete(model, allocator)
  return draft_agent_ready(config_model, agent, route, access.level, allocator)
 }
 return draft_agent_ready(config, agent, route, access.level, allocator)
}

@(private = "file")
draft_agent_ready :: proc(config: webcli.Draft_Config, agent: delegate.Agent, route: mc.Route, level: agentaccess.Level, allocator: mem.Allocator) -> (webhost.Drafter, int) {
 if !mc.model_ok(route, config.model) {
  draft_say("invalid model for ", config.agent, ": ", mc.model_rule_text(route))
  return {}, 2
 }
 home := process_home()
 agent_home := config.home if config.home != "" else home
 drafter, message, code := draftagent.open(agent, route, level, config.executable, home, agent_home, config.model, config.deadline_ms, allocator)
 if message != "" {draft_say(message)}
 return drafter, code
}

// Installed before main, so main.odin needs no change.
@(init)
draft_agent_install :: proc "contextless" () {
	webcli.draft_install({open = draft_agent_open, close = draftagent.draft_agent_close})
}
