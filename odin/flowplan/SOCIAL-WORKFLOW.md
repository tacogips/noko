# Saved social family integration

The shared compiler and host consume each family spec's nonzero `ID` and
closed `Operands`. The stem and exported type prefix are respectively
`x/X`, `youtube/YouTube`, `thread/Thread`, `instagram/Instagram`,
`tiktokbusiness/TikTok_Business`, `googlemarketing/Google_Marketing`,
`googleanalytics/Google_Analytics` and `metamarketing/Meta_Marketing`.

Supply these procedures in `flowplan/native_STEM.odin` using the literal
package stem in each procedure name.

```odin
STEM_workflow_lookup :: proc(local: string) -> Social_Row
STEM_workflow_row :: proc(id: SPEC.ID) -> Social_Row
STEM_workflow_decode :: proc(id: SPEC.ID, value: Social_Literal) -> (SPEC.Operands, bool)
```

Lookup and reverse lookup must agree on the exact canonical name. Return a
zero row for anything unavailable to a saved workflow. Set `approval` for
any step with an effect, including a local write. Decode using the checked
literal cursor. Reject missing, conflicting and surplus operands, and check
file references against row limits. Return closed, allocation-free values
which borrow only the supplied literal bytes and decoded strings. Never
retain the cursor. The compiler runs decoding during validation and lowering.

In `runhost/STEM.odin`, supply
`STEM_workflow_rights(view: fp.PREFIX_View, grant: ^PREFIX_Grant, preview: bool) -> bool`.
This is pure. Check the exact required primary and secondary permissions,
including operand values, file paths, target assertions, paid authority and
all counts. Refuse extras. With `preview` true, the approval and apply-only
assertions are empty. The other rights authorize only exact read-side
preflight during preview.

In `cmd/noko/STEM_workflow_darwin.odin`, supply
`STEM_workflow_preview`, `STEM_workflow_bind` and `STEM_workflow_run` with
the respective signatures in `rh.PREFIX_Workflow_Hooks`. The installed
service adapter and the family connector's call to
`social_workflow_preview(args, .PREFIX)` share these callbacks. Accept
arguments beginning with the local operation and including exact account,
grant, snapshot, step and admissible rights. The family direct handler
delegates snapshot preview before credential, file or endpoint access.

Bind returns a nonzero stable commitment over the exact preview, policy,
credential generations, immutable effect plan and existing approval
identity. Fresh binding requires an unused approval. Reopen binding may
inspect consumed approval evidence without reissuing or dispatching. It
must produce the same commitment from the original coordinate and rights.
Never recursively invoke host liveness from bind.

Run borrows the dispatch, arguments and buffers through the physical join.
Check `rh.native_service_dispatch_valid` before any I/O and use the pinned
dispatch coordinate to consume the approval. Call host liveness outside
account and file locks, and the nonblocking active callback under locks.
Never recover a host result from family status. For offline tests supply
typed preview, bind and run hooks backed by the family's synthetic policy,
clock, pinned files, journal, transport and fault callbacks. Keep them out
of ambient configuration and the production CLI.
