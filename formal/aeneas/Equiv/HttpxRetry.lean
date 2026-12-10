import NokoHttpx
import NokoSpec.Foundation.Httpx
import NokoRetry
import NokoSpec.Foundation.Retry

/-! Bounded comparisons of extracted retry arithmetic with its model.
Dispatch comparisons exercise each write-retry decision branch. -/
open Aeneas Aeneas.Std

private def resultNat (r : Result U64) : Option Nat :=
  match r.match with
  | .ok v => some v.val
  | _ => none

#guard resultNat (noko_retry.jitter.sat_add_ms 2#u64 3#u64) == some (NokoSpec.Foundation.Retry.satAdd 2 3)
#guard resultNat (noko_retry.jitter.sat_add_ms 4611686018427387904#u64 1#u64) == some (NokoSpec.Foundation.Retry.satAdd (2^62) 1)
#guard resultNat (noko_retry.jitter.sat_mul_pow2_ms 3#u64 2#u32) == some (NokoSpec.Foundation.Retry.satMulPow2 3 2)
#guard resultNat (noko_retry.jitter.sat_mul_pow2_ms 0#u64 63#u32) == some (NokoSpec.Foundation.Retry.satMulPow2 0 63)
#guard resultNat (noko_retry.jitter.sat_mul_pow2_ms 1#u64 63#u32) == some (NokoSpec.Foundation.Retry.satMulPow2 1 63)
#guard resultNat (noko_retry.jitter.cap_delay_ms (some 10#u64) 12#u64) == some (NokoSpec.Foundation.Retry.capDelay (some 10) 12)
#guard resultNat (noko_retry.jitter.cap_delay_ms none 4611686018427387905#u64) == some (NokoSpec.Foundation.Retry.capDelay none (2^62 + 1))

private def retryCode (d : noko_httpx.stage.WriteRetryDecision) : Nat :=
  match d with | .Retry => 0 | .Stop => 1 | .Unknown => 2
private def modelRetryCode (d : NokoSpec.Common.WriteRetry.Decision) : Nat :=
  match d with | .retry => 0 | .stop => 1 | .unknown => 2
private def retryCheck (written hasStatus safe : Bool) : Bool :=
  let status := if hasStatus then some 200#u16 else none
  let actual : noko_httpx.dispatch.DispatchFailure := ⟨.None, .None, written, false, status⟩
  let model : NokoSpec.Foundation.Httpx.Failure := ⟨.none, .none, written, false, if hasStatus then some 200 else none⟩
  match (actual.write_retry_decision safe).match with
  | .ok d => retryCode d == modelRetryCode (NokoSpec.Foundation.Httpx.writeRetryDecision model safe)
  | _ => false
#guard [false, true].all fun written => [false, true].all fun status =>
  [false, true].all fun safe => retryCheck written status safe

private def stageCode (s : noko_httpx.stage.Stage) : Nat :=
  match s with
  | .None => 0 | .Dns => 1 | .Connect => 2 | .Tls => 3
  | .RequestWriting => 4 | .RequestWritten => 5 | .Response => 6
private def modelStage (s : noko_httpx.stage.Stage) : NokoSpec.Foundation.Httpx.Stage :=
  match s with
  | .None => .none | .Dns => .dns | .Connect => .connect | .Tls => .tls
  | .RequestWriting => .requestWriting | .RequestWritten => .requestWritten | .Response => .response
private def classifyCheck (best cur : noko_httpx.stage.Stage) (pre attached handover failed https : Bool)
    (status : Bool) (err : Option noko_httpx.observer.ErrInfo) : Bool :=
  let t : noko_httpx.dispatch.DispatchTracker := ⟨⟨cur, true⟩, best, pre, attached, handover, failed, https⟩
  let m : NokoSpec.Foundation.Httpx.Tracker := ⟨⟨modelStage cur, true⟩, modelStage best, pre, attached, handover, failed, https⟩
  let me := err.map fun e => (⟨e.is_context, e.is_dns⟩ : NokoSpec.Foundation.Httpx.ErrInfo)
  let mf := NokoSpec.Foundation.Httpx.classify m (if status then some 200 else none) me
  match (t.classify (if status then some 200#u16 else none) err).match with
  | .ok f => stageCode f.stage == mf.stage.rank && stageCode f.last_stage == mf.lastStage.rank &&
      f.bytes_written == mf.bytesWritten && f.reused_conn == mf.reused && f.status.isSome == mf.status.isSome
  | _ => false
#guard classifyCheck .None .None false false false false false false none
#guard classifyCheck .Tls .RequestWriting true false false false false false none
#guard classifyCheck .Tls .RequestWriting true true true true true false (some ⟨false, true⟩)
#guard classifyCheck .None .Connect false true false true false false (some ⟨false, true⟩)
#guard classifyCheck .None .Connect false true false true true false (some ⟨false, false⟩)
#guard classifyCheck .None .Connect false true false true false false (some ⟨false, false⟩)
#guard classifyCheck .None .Connect false true false true false false (some ⟨true, false⟩)
#guard classifyCheck .Tls .RequestWritten false true false true false true none
#guard classifyCheck .RequestWriting .RequestWritten false true false true false false none
