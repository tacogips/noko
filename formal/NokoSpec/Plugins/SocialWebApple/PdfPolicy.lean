import NokoSpec.Foundation.Fsafe
namespace NokoSpec.Plugins.SocialWebApple.PdfPolicy
inductive PdfErrorKind where
  | usage | policyDenied | tierDenied | outputExists | pathEscape | invalidPdf | unsupported
  | limitExceeded | timeout | passwordRequired | wrongPassword | io | libraryPanic | workerFailed | internal
  deriving DecidableEq, Repr

def kindName : PdfErrorKind → String
  | .usage => "usage" | .policyDenied => "policyDenied" | .tierDenied => "tierDenied"
  | .outputExists => "outputExists" | .pathEscape => "pathEscape" | .invalidPdf => "invalidPdf"
  | .unsupported => "unsupported" | .limitExceeded => "limitExceeded" | .timeout => "timeout"
  | .passwordRequired => "passwordRequired" | .wrongPassword => "wrongPassword" | .io => "io"
  | .libraryPanic => "libraryPanic" | .workerFailed => "workerFailed" | .internal => "internal"

def exitCode : PdfErrorKind → Nat
  | .usage => 2
  | .policyDenied | .tierDenied | .outputExists | .pathEscape => 3
  | .invalidPdf | .unsupported => 4
  | .limitExceeded | .timeout => 5
  | .passwordRequired | .wrongPassword => 6
  | .io => 7
  | .libraryPanic | .workerFailed | .internal => 8
structure PdfLimits where
  maxInputBytes : Nat
  maxObjects : Nat
  maxPages : Nat
  maxStreamBytes : Nat
  maxTotalDecompressedBytes : Nat
  maxOutputBytes : Nat
  maxTextBytes : Nat
  maxExtractedFiles : Nat
  maxMergeInputs : Nat
  timeoutMs : Nat
  deriving DecidableEq, Repr

def validPdfLimits (l : PdfLimits) : Bool :=
  [(l.maxInputBytes, 1073741824), (l.maxObjects, 5000000), (l.maxPages, 100000),
   (l.maxStreamBytes, 1073741824), (l.maxTotalDecompressedBytes, 4294967296),
   (l.maxOutputBytes, 4294967296), (l.maxTextBytes, 16777216),
   (l.maxExtractedFiles, 1000), (l.maxMergeInputs, 64), (l.timeoutMs, 600000)].all
    (fun (v, cap) => decide (0 < v ∧ v ≤ cap))
inductive Tier where
  | reader | full
  deriving DecidableEq, Repr
inductive PdfOperation where
  | info | outline | text | pages | attachments | images | extractAttachments | extractImages | validate
  | merge | split | extractPages | deletePages | reorder | rotate | setMetadata | optimize | decrypt | encrypt
  | workflowRead | workflowWrite
  deriving DecidableEq, Repr

def isWrite : PdfOperation → Bool
  | .merge | .split | .extractPages | .deletePages | .reorder | .rotate | .setMetadata
  | .optimize | .decrypt | .encrypt | .workflowWrite => true
  | _ => false

def admit (tier : Tier) (op : PdfOperation) (_pluginMode : Bool) : Option PdfErrorKind :=
  if tier == .reader && isWrite op then some .tierDenied else none
structure OutputRequest where
  inPlace : Bool
  inPlaceFlag : Bool
  targetExists : Bool
  force : Bool
  sameAsInput : Bool
  pluginMode : Bool
  deriving DecidableEq, Repr

def decideOutput (r : OutputRequest) : Option PdfErrorKind :=
  if (r.inPlace && (!r.inPlaceFlag || r.pluginMode)) || (r.sameAsInput && !r.inPlace) then some .policyDenied
  else if r.targetExists && !r.force then some .outputExists else none
private def parseNumber (s : String) : Option Nat := do
  if s.isEmpty || !s.toList.all (fun c => c ≥ '0' && c ≤ '9') then none else
    let n ← s.toNat?
    if n ≤ 4294967295 then some n else none
private def parseItem (s : String) (pageCount : Nat) : Option (List Nat) := do
  let pieces := s.splitOn "-"
  let (a, b) ← match pieces with
    | [a] => some (a, some a)
    | [a, b] => some (a, if b.isEmpty then none else some b)
    | _ => none
  let start ← parseNumber a
  let last ← match b with
    | none => some pageCount
    | some b => parseNumber b
  if start == 0 || last > pageCount || start > last then none
  else some ((List.range (last - start + 1)).map (· + start))
def parsePageSelection (spec : String) (pageCount : Nat) : Option (List Nat) := do
  let ranges ← (spec.splitOn ",").mapM (fun s => parseItem s pageCount)
  pure <| ranges.flatten.foldl (fun acc n => if acc.contains n then acc else acc ++ [n]) []
private def isSeparator (c : Char) : Bool := c == '/' || c == '\\'
private def isTrim (c : Char) : Bool := c == '.' || c == ' '
private def cleanChar (c : Char) : Bool := c.toNat > 31 && c.toNat != 127 && c != ':'
def sanitizeEmbeddedName (raw : String) (index : Nat) : String :=
  let segment := raw.toList.reverse.takeWhile (fun c => !isSeparator c) |>.reverse
  let clean := segment.filter cleanChar
  let name := ((clean.dropWhile isTrim).reverse.dropWhile isTrim).reverse.take 120
  let s := String.ofList name
  let candidate := if s == "" || s == "." || s == ".." || s.contains '/' || s.contains '\\' then
    "attachment-" ++ toString index ++ ".bin"
  else s
  if candidate == "" || candidate.contains '/' || candidate.contains '\\' then "attachment.bin" else candidate

theorem reader_never_admits_write (op : PdfOperation) (pm : Bool) (h : isWrite op = true) :
    admit .reader op pm = some .tierDenied := by simp [admit, h]
theorem inPlace_requires_flag (r : OutputRequest) (h : r.inPlace = true) (hf : r.inPlaceFlag = false) :
    decideOutput r = some .policyDenied := by simp [decideOutput, h, hf]
theorem error_exit_codes_nonzero (k : PdfErrorKind) : 2 ≤ exitCode k := by cases k <;> decide
theorem sanitized_name_nonempty_no_separator (raw : String) (index : Nat) :
    sanitizeEmbeddedName raw index ≠ "" ∧
      (sanitizeEmbeddedName raw index).contains '/' = false ∧
      (sanitizeEmbeddedName raw index).contains '\\' = false := by
  simp only [sanitizeEmbeddedName]
  repeat' (split <;> simp_all)

end NokoSpec.Plugins.SocialWebApple.PdfPolicy
