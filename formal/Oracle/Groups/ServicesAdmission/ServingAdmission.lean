import Oracle.Groups.ServicesAdmission.Codecs.ServingAdmission
namespace Oracle.Groups.ServicesAdmission.ServingAdmission
open Lean Oracle NokoSpec.Services.ServingAdmission
private def obj := Json.mkObj
private def s := Json.str
private def controller (n : String) (current : Json) := obj [("next", s n), ("current", current)]
private def generation (id : String) (lease : Json) := obj [("id", s id), ("lease", lease)]
private def lease := obj [("requestId", s "r"), ("deadline", s "10")]
private def controllerHandler (f : Controller → Controller) (j : Json) : Except String Json := do
  Codec.object ["controller"] j
  return controllerCodec.encode (f (← controllerCodec.decode (← j.getObjVal? "controller")))
private def closeHandler (j : Json) : Except String Json := do
  Codec.object ["controller", "generation", "lease"] j
  return Codec.encodeOptional controllerCodec.encode (close (← controllerCodec.decode (← j.getObjVal? "controller")) (← Codec.u64 (← j.getObjVal? "generation")) (← leaseCodec.decode (← j.getObjVal? "lease")))
private def confirmHandler (j : Json) : Except String Json := do
  Codec.object ["active", "requestId", "now"] j
  return toJson (confirm (← generationCodec.decode (← j.getObjVal? "active")) (← j.getObjValAs? String "requestId") (← Codec.u64 (← j.getObjVal? "now")))
private def delayHandler (j : Json) : Except String Json := do
  Codec.object ["cooperativeElapsed", "abortJoinElapsed"] j
  return Codec.encodeU64 (shutdownDelayMs (← Codec.u64 (← j.getObjVal? "cooperativeElapsed")) (← Codec.u64 (← j.getObjVal? "abortJoinElapsed")))
def entries : List OracleEntry := [
  -- Publishing increments next and replaces any current generation with an unleased one.
  ⟨"Services.ServingAdmission", "publish", ``publish, controllerHandler publish,
   [(obj [("controller", controller "1" .null)], controller "2" (generation "2" .null)),
    (obj [("controller", controller "0" (generation "0" lease))], controller "1" (generation "1" .null))]⟩,
  -- Stopping removes the active generation and preserves the counter.
  ⟨"Services.ServingAdmission", "stop", ``stop, controllerHandler stop,
   [(obj [("controller", controller "1" (generation "1" lease))], controller "1" .null),
    (obj [("controller", controller "0" .null)], controller "0" .null)]⟩,
  -- A matching generation gains the lease; an absent generation cannot be closed.
  ⟨"Services.ServingAdmission", "close", ``close, closeHandler,
   [(obj [("controller", controller "1" (generation "1" .null)), ("generation", s "1"), ("lease", lease)], controller "1" (generation "1" lease)),
    (obj [("controller", controller "1" .null), ("generation", s "1"), ("lease", lease)], .null)]⟩,
  -- The owner is valid before deadline; equality with the deadline has expired.
  ⟨"Services.ServingAdmission", "confirm", ``confirm, confirmHandler,
   [(obj [("active", generation "1" lease), ("requestId", s "r"), ("now", s "9")], toJson true),
    (obj [("active", generation "1" lease), ("requestId", s "r"), ("now", s "10")], toJson false)]⟩,
  -- Each phase is independently capped at 250 and 100 milliseconds.
  ⟨"Services.ServingAdmission", "shutdownDelayMs", ``shutdownDelayMs, delayHandler,
   [(obj [("cooperativeElapsed", s "10"), ("abortJoinElapsed", s "20")], s "30"),
    (obj [("cooperativeElapsed", s "251"), ("abortJoinElapsed", s "101")], s "350")]⟩]
end Oracle.Groups.ServicesAdmission.ServingAdmission
