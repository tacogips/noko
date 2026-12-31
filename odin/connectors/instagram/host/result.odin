package instagram_host

import "core:fmt"
import ig ".."
import spec "../spec"
import writer "../writer"
import soc "../../soceffects"

@(private)
render_receipt :: proc(code: int, receipt: soc.Outcome, session: string, out: []u8) -> Result {
 if out == nil {return {code = code, outcome = receipt}}
 result := receipt
 stage: [4800]u8
 number: [128]u8
 b := ig.Buffer{bytes = stage[:]}
 ig.put(&b, `{"category":`)
 ig.quote(&b, fmt.bprintf(number[:], "%v", receipt.category))
 ig.put(&b, fmt.bprintf(number[:], `,"phase":%d,"confirmed":%d,"acknowledged":%d,"durable":%v`,
  receipt.phase, receipt.confirmed, receipt.acknowledged, receipt.durable))
 if receipt.durable && receipt.correlation_len > 0 {
  ig.put(&b, `,"correlation":`)
  ig.quote(&b, string(result.correlation[:receipt.correlation_len]))
 }
 if session != "" {
  ig.put(&b, `,"uri":`)
  ig.quote(&b, session)
 }
 ig.put(&b, "}\n")
 if b.failed || b.used > len(out) {return {code = 1, outcome = receipt}}
 n := copy(out, stage[:b.used])
 result.written = n
 return {code, n, result}
}

@(private)
render_preview :: proc(out: []u8, approval: soc.Approval, prepared: ^writer.Prepared) -> (int, bool) {
 buffer: [1600]u8
 n, rendered := soc.render_approval(buffer[:], approval)
 if !rendered || n < 2 {return 0, false}
 b := ig.Buffer{bytes = buffer[:], used = n-2}
 view := prepared.view
 values := view.selection.values
 ig.put(&b, `,"operation":`)
 ig.quote(&b, spec.get(view.id).name)
 ig.put(&b, `,"target_account":`)
 ig.quote(&b, values[.Target_Account])
 if recipient := values[.Recipient_Igsid]; recipient != "" {
  ig.put(&b, `,"recipient":`)
  ig.quote(&b, recipient)
 }
 wire := prepared.phases[0].wire
 ig.put(&b, `,"wire_sha256":"`)
 hex := "0123456789abcdef"
 for c in wire {ig.byte(&b, hex[c>>4]); ig.byte(&b, hex[c&15])}
 ig.byte(&b, '"')
 if len(prepared.plan.files) == 1 {
  file := prepared.plan.files[0]
  ig.put(&b, `,"file_sha256":"`)
  for c in file.digest {ig.byte(&b, hex[c>>4]); ig.byte(&b, hex[c&15])}
  ig.byte(&b, '"')
  added: [64]u8
  ig.put(&b, fmt.bprintf(added[:], `,"file_bytes":%d`, file.length))
 }
 ig.put(&b, "}\n")
 if b.failed || b.used > len(out) {return 0, false}
 return copy(out, b.bytes[:b.used]), true
}
