package local

// Validate the caller's original limits and all authority before allocating a
// runner view. The host is borrowed and no callback is invoked here.
import "core:unicode/utf8"
import fp ".."
import fr "../../flowrun"
import pm "../../profilemodels"

@(private)
config_error :: proc(code: fp.Code, field: string, child: string = "") -> (d: fp.Diagnostic) {
 d.code, d.phase, d.at.root = code, .Execution, .Config
 d.at.segments[0] = {field, 0}
 d.at.count = 1
 if child != "" {d.at.segments[1] = {child, 0}; d.at.count = 2}
 return
}

@(private)
absolute_path :: proc(s: string, limit: int) -> bool {
 if len(s) == 0 || len(s) > limit || s[0] != '/' || !utf8.valid_string(s) {return false}
 for b in transmute([]u8)s {if b == 0 {return false}}
 return true
}

// The route rule was already checked by the grant in fr.grant_valid.
@(private)
model_valid :: proc(s: string) -> bool {
 return pm.valid(s, .Open)
}

@(private)
preflight :: proc(p: ^fp.Plan, caps: fp.Capabilities, cfg: fr.Run_Config, host: fr.Host, review := false, only: Maybe(fp.Step_Index) = nil) -> fp.Diagnostic {
 s, ok := fp.summary(p)
 if !ok {return config_error(.Internal, "plan")}
 if cfg.run_id == 0 {return config_error(.Internal, "run_id")}
 if host.now_ms == nil {return config_error(.Internal, "driver", "now_ms")}
 if cfg.deadline_ms < 1 || cfg.deadline_ms > fr.MAX_DEADLINE_MS {return config_error(.Usage, "deadline_ms")}
 if cfg.max_steps < 1 || cfg.max_steps > fr.MAX_BUDGET {return config_error(.Usage, "max_steps")}
 d := fp.admit(p, caps)
 if d.code != .None {return d}
 if s.agents > 0 && cfg.grant == nil {return config_error(.Denied, "grant")}
 if g := cfg.grant; g != nil {
  if !absolute_path(g.executable, fr.MAX_PATH_BYTES) || !absolute_path(g.working_dir, fr.MAX_WORKDIR_BYTES) ||
     !absolute_path(g.home, fr.MAX_HOME_BYTES) || (len(g.model) > 0 && !model_valid(g.model)) {
   return config_error(.Usage, "grant")
  }
  // After the grant checks and before any driver callback.
  refusal: fr.Access_Refusal
  if ordinal, selected := only.?; selected {
   refusal = step_access_refusal(p, ordinal, g)
  } else if review {
   refusal = review_access_refusal(p)
  } else {
   refusal = access_refusal(p, g)
  }
  if refusal.refused {return access_diagnostic(p, refusal.node)}
 }
 if s.agents > 0 && host.start == nil {return config_error(.Internal, "driver", "start")}
 if s.agents > 0 && host.join == nil {return config_error(.Internal, "driver", "join")}
 // A typed response needs the durable host. Refused before any callback.
 if _, status := fp.question(p); status != .Absent {return {code=.Unsupported, phase=.Graph}}
 return {}
}

// Whole-plan validation before a catalog call reserves a receipt.
check_call :: proc(p: ^fp.Plan, caps: fp.Capabilities, cfg: fr.Run_Config) -> fp.Diagnostic {
 return preflight(p,caps,cfg,fr.Host{now_ms=no_clock,start=bridge_start,join=bridge_join})
}
