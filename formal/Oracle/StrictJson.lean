import Lean

namespace Oracle.StrictJson
open Lean

private def numberChar (c : Char) : Bool :=
  c.isDigit || c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E'

private def validNumber (s : String) : Bool :=
  match s.toInt? with
  | some n => toString n == s
  | none => false

/-- Check number spellings before Lean's JSON parser normalizes them. -/
private def scan : Nat → List Char → Bool → Bool → List Char → Except String Unit
  | 0, _, _, _, _ => .error "JSON input exceeds scanner fuel"
  | _ + 1, [], true, _, _ => .error "unterminated string"
  | _ + 1, [], false, _, token =>
    if token.isEmpty || validNumber (String.ofList token.reverse) then .ok ()
    else .error "noncanonical JSON number"
  | fuel + 1, 'u' :: a :: b :: c :: d :: cs, true, true, token =>
    if a.toLower == 'd' && ('8' ≤ b.toLower && b.toLower ≤ 'b') then
      match cs with
      | '\\' :: 'u' :: e :: f :: g :: h :: rest =>
        if e.toLower == 'd' && ('c' ≤ f.toLower && f.toLower ≤ 'f') &&
            g.isHexDigit && h.isHexDigit && c.isHexDigit && d.isHexDigit then
          scan fuel rest true false token
        else .error "invalid unicode surrogate pair"
      | _ => .error "missing low surrogate"
    else if a.toLower == 'd' && ('c' ≤ b.toLower && b.toLower ≤ 'f') then
      .error "unexpected low surrogate"
    else scan fuel cs true false token
  | fuel + 1, c :: cs, true, escaped, token =>
    if escaped then scan fuel cs true false token
    else if c == '\\' then scan fuel cs true true token
    else if c == '"' then scan fuel cs false false token
    else scan fuel cs true false token
  | fuel + 1, c :: cs, false, _, token =>
    if !token.isEmpty then
      if numberChar c then scan fuel cs false false (c :: token)
      else if validNumber (String.ofList token.reverse) then
        scan fuel (c :: cs) false false []
      else .error "noncanonical JSON number"
    else if c == '"' then scan fuel cs true false []
    else if c == '-' || c == '+' || c.isDigit then scan fuel cs false false [c]
    else scan fuel cs false false []

def parse (s : String) : Except String Json := do
  scan (2 * s.length + 2) s.toList false false []
  Json.parse s

end Oracle.StrictJson
