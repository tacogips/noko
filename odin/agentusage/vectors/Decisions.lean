import Agentusage

open Agentusage

-- Records: case TAB step TAB key TAB value; keys are emitted in fixed order.
def num (xs : Array String) (i : Nat) : Nat := (xs[i]?.getD "0").toNat?.getD 0
def str (xs : Array String) (i : Nat) : String := xs[i]?.getD ""
def present (mask bit value : Nat) : Option Nat :=
  if (mask / 2^bit) % 2 == 1 then some value else none

def usage (xs : Array String) : UsageInput := Id.run do
  let mask := num xs 17
  let bits := num xs 25
  let sign : Nat := bits / 2^63
  let exponent : Nat := (bits / 2^52) % 2048
  let fraction : Nat := bits % (2^52 : Nat)
  let mut cost : Option Nat := none
  if (mask / 128) % 2 == 1 then
    if exponent == 2047 || (sign == 1 && (exponent != 0 || fraction != 0)) then
      return .invalidUsage
    let sig := if exponent == 0 then fraction else 2^52 + fraction
    let exp : Int := if exponent == 0 then -1074 else (exponent : Int) - 1075
    match costFromSigExp sig exp with
    | .range => return .rangeErr
    | .ok n => cost := some n
  return .valid {
    addVal := fun f => match f with
      | .input => present mask 0 (num xs 18)
      | .output => present mask 1 (num xs 19)
      | .cachedInput => present mask 2 (num xs 20)
      | .total => present mask 3 (num xs 21)
      | .reasoningOutput => present mask 4 (num xs 22)
      | .costNano => cost
    gaugeVal := fun f => match f with
      | .contextUsed => present mask 5 (num xs 23)
      | .contextWindow => present mask 6 (num xs 24) }

def key (x : Array String) : Key := {
  run := num x 3, generation := num x 4, routeId := num x 5,
  serial := num x 6, step := num x 7, wave := num x 8, item := num x 9,
  provider := match str x 10 with | "Claude_Code" => .claudeCode | "Codex" => .codex | _ => .invalid,
  transport := match str x 11 with | "Claude_Stream" => .claudeStream | "Codex_App_Server" => .codexAppServer | _ => .invalid }

def kind (s : String) : ObsKind := match s with
  | "Patch" => .patch | "Replace" => .replace | "Reset" => .reset | _ => .invalid
def disposition (s : String) : Disposition := match s with
  | "Success" => .success | "Failed" => .failed | "Cancelled" => .cancelled
  | "Timed_Out" => .timedOut | "Unknown" => .unknown | _ => .invalid
def mode (s : String) : FinalMode := match s with
  | "None" => .none | "Patch" => .patch | "Replace" => .replace | "Discard" => .discard | _ => .invalid

def fields : List (String × AddField) := [("input", .input), ("output", .output), ("cachedInput", .cachedInput), ("total", .total), ("reasoningOutput", .reasoningOutput), ("costNano", .costNano)]
def emit (c s k v : String) : IO Unit := IO.println s!"{c}\t{s}\t{k}\t{v}"
def opt (v : Option Nat) : String := match v with | none => "absent" | some n => toString n

def statusName : Status → String
  | .applied => "Applied" | .invalidArgument => "Invalid_Argument" | .wrongRun => "Wrong_Run"
  | .invalidKey => "Invalid_Key" | .empty => "Empty" | .wrongOwner => "Wrong_Owner"
  | .pending => "Pending" | .closed => "Closed" | .stale => "Stale"
  | .duplicate => "Duplicate" | .conflict => "Conflict" | .gap => "Gap"
  | .limit => "Limit" | .invalidEvent => "Invalid_Event" | .badEpoch => "Bad_Epoch"
  | .invalidUsage => "Invalid_Usage" | .range => "Range" | .overflow => "Overflow"
  | .unpublished => "Unpublished" | .shortBuffer => "Short_Buffer"
def dispName : Disposition → String
  | .invalid => "Invalid" | .success => "Success" | .failed => "Failed"
  | .cancelled => "Cancelled" | .timedOut => "Timed_Out" | .unknown => "Unknown"
def kindName : ObsKind → String
  | .invalid => "Invalid" | .patch => "Patch" | .replace => "Replace" | .reset => "Reset"
def modeName : FinalMode → String
  | .invalid => "Invalid" | .none => "None" | .patch => "Patch" | .replace => "Replace" | .discard => "Discard"
def providerName : Provider → String
  | .invalid => "Invalid" | .claudeCode => "Claude_Code" | .codex => "Codex"
def transportName : Transport → String
  | .invalid => "Invalid" | .claudeStream => "Claude_Stream" | .codexAppServer => "Codex_App_Server"
def emitSample (c n p : String) (u : Sample) : IO Unit := do
  for (name, f) in fields do emit c n (p ++ name) (opt (u.addVal f))
  emit c n (p ++ "contextUsed") (opt (u.gaugeVal .contextUsed))
  emit c n (p ++ "contextWindow") (opt (u.gaugeVal .contextWindow))

def process (l : Ledger) (x : Array String) : IO Ledger := do
  let c := str x 0
  let n := str x 1
  let k := key x
  let op := str x 2
  let result := match op with
    | "init" => step l (.init k.run)
    | "reserve" => step l (.reserve k)
    | "observe" => step l (.observe k { seq := num x 12, epoch := num x 13, kind := kind (str x 14), usage := usage x })
    | "finish" => step l (.finish k { seq := num x 12, epoch := num x 13, disposition := disposition (str x 15), mode := mode (str x 16), usage := usage x })
    | "read" => (l, if !l.initialized || k.serial == 0 || k.serial > 256 then .invalidArgument else
        match (l.slots k.serial).phase with | .empty => .empty | .open_ => .pending | .sealed => .applied)
    | _ => (l, Status.invalidArgument)
  let (ledger, status) := result
  emit c n "status" (statusName status)
  for serial in [1:257] do
    let sl := ledger.slots serial
    if sl.phase != .empty then
      let p := s!"slot.{serial}."
      emit c n (p ++ "phase") (match sl.phase with | .empty => "Empty" | .open_ => "Open" | .sealed => "Sealed")
      for (name, value) in [("run", sl.key.run), ("generation", sl.key.generation), ("routeId", sl.key.routeId), ("serial", sl.key.serial), ("step", sl.key.step), ("wave", sl.key.wave), ("item", sl.key.item)] do
        emit c n (p ++ "key." ++ name) (toString value)
      emit c n (p ++ "key.provider") (providerName sl.key.provider)
      emit c n (p ++ "key.transport") (transportName sl.key.transport)
      emit c n (p ++ "read.status") (match sl.phase with | .empty => "Empty" | .open_ => "Pending" | .sealed => "Applied")
      if sl.phase == .sealed then
        let rp := p ++ "read."
        for (name, value) in [("run", sl.key.run), ("generation", sl.key.generation), ("routeId", sl.key.routeId), ("serial", sl.key.serial), ("step", sl.key.step), ("wave", sl.key.wave), ("item", sl.key.item)] do
          emit c n (rp ++ "key." ++ name) (toString value)
        emit c n (rp ++ "key.provider") (providerName sl.key.provider)
        emit c n (rp ++ "key.transport") (transportName sl.key.transport)
        emit c n (rp ++ "epoch") (toString sl.epoch)
        emit c n (rp ++ "disposition") (dispName sl.disposition)
        emit c n (rp ++ "contextUsed") (opt (sl.cur.gaugeVal .contextUsed))
        emit c n (rp ++ "contextWindow") (opt (sl.cur.gaugeVal .contextWindow))
      match sl.lastEvent with
      | none => emit c n (p ++ "last.present") "false"
      | some event =>
        emit c n (p ++ "last.present") "true"
        match event with
        | .obs seq epoch kind sample =>
          emit c n (p ++ "last.type") "Observe"
          emit c n (p ++ "last.seq") (toString seq)
          emit c n (p ++ "last.epoch") (toString epoch)
          emit c n (p ++ "last.kind") (kindName kind)
          emitSample c n (p ++ "last.sample.") sample
        | .fin seq epoch disp mode sample =>
          emit c n (p ++ "last.type") "Finish"
          emit c n (p ++ "last.seq") (toString seq)
          emit c n (p ++ "last.epoch") (toString epoch)
          emit c n (p ++ "last.disposition") (dispName disp)
          emit c n (p ++ "last.mode") (modeName mode)
          emitSample c n (p ++ "last.sample.") sample
      emit c n (p ++ "seq") (toString sl.seq)
      emit c n (p ++ "epoch") (toString sl.epoch)
      emit c n (p ++ "disposition") (dispName sl.disposition)
      for (name, f) in fields do
        emit c n (p ++ name ++ ".current") (opt (sl.cur.addVal f))
        if sl.phase == .sealed then
          emit c n (p ++ "read." ++ name ++ ".sum") (toString (sl.rowSum f))
          emit c n (p ++ "read." ++ name ++ ".known") (toString (sl.rowKnown f))
        emit c n (p ++ name ++ ".bankedSum") (toString (sl.bankedSum f))
        emit c n (p ++ name ++ ".bankedKnown") (toString (sl.bankedKnown f))
        emit c n (p ++ name ++ ".sum") (toString (sl.rowSum f))
        emit c n (p ++ name ++ ".known") (toString (sl.rowKnown f))
      emit c n (p ++ "contextUsed") (opt (sl.cur.gaugeVal .contextUsed))
      emit c n (p ++ "contextWindow") (opt (sl.cur.gaugeVal .contextWindow))
  for (name, filter) in [("all", Filter.all), ("claude", Filter.claudeCode), ("codex", Filter.codex)] do
    let s := summary ledger filter
    emit c n s!"summary.{name}.pending" (toString s.pending)
    emit c n s!"summary.{name}.sealed" (toString s.sealed)
    for d in [Disposition.success, .failed, .cancelled, .timedOut, .unknown] do
      emit c n s!"summary.{name}.disposition.{dispName d}" (toString (s.dispCount d))
    for (fieldName, f) in fields do
      let fs := s.field f
      let p := s!"summary.{name}.{fieldName}."
      emit c n (p ++ "sum") (toString fs.sum)
      emit c n (p ++ "known") (toString fs.knownIntervals)
      emit c n (p ++ "intervals") (toString fs.totalIntervals)
      emit c n (p ++ "fullRows") (toString fs.fullRows)
      emit c n (p ++ "class") (match classifyField s.pending fs with | .absent => "Absent" | .partial_ => "Partial" | .complete => "Complete")
  return ledger

def main (args : List String) : IO Unit := do
  let path ← match args with
    | [p] => pure p
    | _ => throw (IO.userError "expected inputs.tsv path")
  let data ← IO.FS.readFile path
  let mut ledger := emptyLedger
  let mut previous := ""
  for line in data.splitOn "\n" do
    if !line.isEmpty && !line.startsWith "#" && !line.startsWith "case\t" then
      let x := (line.splitOn "\t").toArray
      if x.size != 26 then throw (IO.userError "invalid TSV row")
      if str x 0 != previous then
        ledger := emptyLedger
        previous := str x 0
      ledger ← process ledger x
