import Agentpolicy

open Agentpolicy

private def statusName : AssessStatus → String
  | .available => "Available"
  | .limitHit => "Limit_Hit"
  | .expired => "Expired"
  | .stale => "Stale"
  | .unauthorized => "Unauthorized"
  | .tokenExpired => "Token_Expired"
  | .unavailable => "Unavailable"
  | .unsupported => "Unsupported"
  | .invalidUsage => "Invalid_Usage"

-- All observations use captured=100. A reset at 110 and TTL=20
-- exercise strictly different equality boundaries.
private def samples : List (List SubWindow) :=
  let w : SubWindow := ⟨.fiveHour, 18000, 2500, false, some 110⟩
  let live : SubWindow := ⟨.weekly, 604800, 4000, false, none⟩
  [[], [w], [{ w with hit := true }], [{ w with utilizationBps := 10000 }],
   [{ w with utilizationBps := 0 }], [w, live], [{ w with hit := true }, live],
   [w, { live with utilizationBps := 10000 }], [{ w with durationS := 1 }]]


private def verdict : Option FinalReason → String
  | none => "None"
  | some .ok => "Ok"
  | some (.stop .cancelled) => "Stopped.Cancelled"
  | some (.stop .timeout) => "Stopped.Timeout"
  | some (.stop _) => "Stopped.Other"
  | some .contractViolation => "Contract_Violation"
  | some .outOfMemory => "Out_Of_Memory"
  | some .cancelled => "Cancelled"
  | some .emptyResponse => "Empty_Response"
  | some .protocol => "Protocol"
  | some .process => "Process"
  | some .transport => "Transport"
  | some .driverFailed => "Driver_Failed"
  | some .cleanupFailed => "Cleanup_Failed"
  | some .truncated => "Truncated"
  | some .refused => "Refused"
  | some .toolStop => "Tool_Stop"
  | some .unverified => "Unverified"
  | some .invalidResult => "Invalid_Result"
  | some .invalidUsage => "Invalid_Usage"

private def settlements : IO Unit := do
  let t : Ticket := ⟨⟨1,2,3,4,5,6⟩,42⟩
  let running := step (step (initMachine t true 4096 1048576) (.begin t)) (.dispatch t)
  for oom in [false,true] do
    for output in [false,true] do
      for usage in [false,true] do
        let f : FinishFacts := ⟨true,1,.none,.none,false,.endTurn,oom,output,usage,true,none⟩
        let variants := [f, {f with finalStop := some .timeout}, {f with finalStop := some .timeout},
          {f with attempts := 0}, {f with attempts := 2}, {f with primaryErr := .outOfMemory},
          {f with primaryErr := .cancelled}, {f with primaryErr := .emptyResponse},
          {f with primaryErr := .protocol}, {f with primaryErr := .process},
          {f with primaryErr := .transport}, {f with primaryErr := .other},
          {f with closeErr := .other}, {f with stopClass := .maxTokens},
          {f with stopClass := .refusal}, {f with stopClass := .toolUse},
          {f with stopClass := .absentOrUnknown}, {f with driverUnknown := true},
          {f with usagePresent := false}, {f with returned := false}]
        for (facts,k) in variants.zipIdx do
          let pre := if k == 1 then step running (.stop t .cancelled) else running
          let post := step pre (.finish t facts)
          unless step post (.finish t facts) == post do throw (IO.userError "finish not idempotent")
          let spent := post.grant == .spent
          IO.println s!"finish {k} {oom} {output} {usage} {verdict post.settledReason} {spent} {post.published} {post.usageCommitted} {post.cleanupFailed} {post.unresolved}"

def main : IO Unit := do
  let statuses : List SubStatus := [.available, .limitHit, .unauthorized, .tokenExpired, .unavailable, .stale]
  for (status, k) in statuses.zipIdx do
    for credits in [:4] do
      for (windows, j) in samples.zipIdx do
        for now in [99, 109, 110, 119, 120] do
          let snap : SubSnapshot := ⟨.codex, .oauthApi, 100, status, credits != 0,
            credits != 3, credits >= 2, windows⟩
          let a := assess .codex .oauthApi (some snap) now 20
          let remaining := a.minRemainingBps.getD 0
          IO.println s!"{k} {credits} {j} {now} {statusName a.status} {a.minRemainingBps.isSome} {remaining} {a.hasCredits} {a.activeCount} {a.elapsedCount}"
  settlements
