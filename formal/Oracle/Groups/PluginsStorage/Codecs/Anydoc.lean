import Oracle.Codec.Instances
import NokoSpec.Plugins.Storage.Anydoc

namespace Oracle.Groups.PluginsStorage.Anydoc
open Lean Oracle NokoSpec.Plugins.Storage.Anydoc NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy

def encodeAdmission : Except AnydocError (List String) → Json
  | .ok paths => Json.mkObj [("ok", toJson paths)]
  | .error e => Json.mkObj [("error", toJson (match e with
      | .policyBlocked => "policyBlocked"
      | .invalidPath => "invalidPath"
      | .tooManyDocuments => "tooManyDocuments"
      | _ => "other"))]

def encodeFormat : Option AnydocFormat → Json
  | some .pdf => toJson "pdf"
  | some .rtf => toJson "rtf"
  | _ => .null

def encodeEnvelope (e : WorkflowEnvelope) : Json := Json.mkObj [
  ("status", toJson e.status), ("exitCode", toJson (toString e.exitCode)),
  ("documentCount", toJson (toString e.documentCount)), ("convertedCount", toJson (toString e.convertedCount)),
  ("failedCount", toJson (toString e.failedCount)), ("markdown", toJson e.markdown),
  ("replyText", toJson e.replyText), ("hasMarkdown", toJson e.hasMarkdown),
  ("hasFailures", toJson e.hasFailures)]
end Oracle.Groups.PluginsStorage.Anydoc
