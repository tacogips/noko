# Native social connector discovery

On macOS, use family help to find the operation that matches your task. The
family guide explains account setup and local inspection commands. Operation
help shows exact syntax, a concrete example, permissions, effects, limits and
result format. Both run offline.

```sh
noko help connector tiktok-business
noko connector tiktok-business --skill
noko connector tiktok-business --help --operations
noko connector tiktok-business campaigns.list --help --operation
```

Use the same forms for each installed native family.

| Family | Example operation to look up |
| --- | --- |
| `x` | `account_me` |
| `youtube` | `videos` |
| `thread` | `me` |
| `instagram` | `media.list` |
| `tiktok-business` | `campaigns.list` |
| `google-marketing` | `google-ads.agency-search` |
| `google-analytics` | `ga_account` |
| `meta-marketing` | `ads.campaigns.list` |

Copy the operation suffix exactly into `--grant` and choose an account bound to
the required role and target. A discovery ID such as
`noko.connector.tiktok-business.campaigns.list` identifies a help entry.
Account management uses the family guide and the private credential channel.
Keep tokens outside argv and workflow definitions.

For saved definitions, use the shorter operation ID
`tiktok-business.campaigns.list` in `native.op` with version 1, the account
alias and the typed operands. Register the definition and use its snapshot.
Supply the matching `--connector-grant tiktok-business.campaigns.list@ACCOUNT`
and any secondary grants at run and resume. Discovery examples use fictional
accounts. Replace the alias only after checking the exact role and target.

For an effect, preview with `--plan` and review the target, content or file
fingerprints, effect and expiry. For saved effects, select the exact snapshot
and step during preview. Apply with the returned ID, digest and the target
assertions listed by help. Keep the same account and authorized operands.
Use `--status ID` with current exact status rights to inspect a saved receipt.
If delivery is uncertain, preserve the receipt and use the documented
reconciliation path with its separate reader rights.

Schema and capability pages can describe fields that cannot execute.
Use the operations list to check executable availability. Local configuration
validation and offline health output report local readiness. Consult
the family's help for separately authorized remote checks.

External Odin consumers use `operator.social_count`, `operator.social_at`,
`operator.social_lookup` and `operator.render_social`. Pass a relative index
to `social_at`. Its returned `Entry.index` is absolute, beginning at 217.
`social_lookup` takes the full `noko.connector.F.OP` discovery ID.
`render_social` borrows caller storage and returns an empty result on
an unknown ID or short buffer.
