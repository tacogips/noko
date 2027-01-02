# Read subscription usage from the CLI

On macOS, use `noko ai subscription-usage` to poll one explicitly authorized
profile and source. List the query and its limits without opening a profile
or consuming a grant.

```sh
noko ai --help --queries
noko ai subscription-usage --help
```

A trusted local launcher must pass a fresh private read pipe on the
descriptor named by `--quota-grant-fd`. In this example it passes fd 3 and
delegates profile `blue` in the explicit catalog at `$ROOT`.

```sh
noko ai subscription-usage --profile-dir "$ROOT" --profile blue \
  --vendor muse-acp --source allowance --quota-grant-fd 3
```

| Vendor | Source |
| --- | --- |
| `claude-code` | `oauth` |
| `codex` | `wham` or `session` |
| `gemini` | `status` |
| `antigravity` | `status` |
| `muse-acp` | `allowance` |
| `kiro-acp` | `text` |

Pass each required option once. An option may use a separate value or
`--option=value`. Protocol defaults to `1.0`. The optional
`--executable` asserts the exact absolute bridge path already named by
the launcher. The grant identifies one profile, vendor and source against
the current catalog revision and member generation. The selected profile
can be inactive in the catalog. Changing the profile or source requires
a matching grant. Poll again with a new invocation and a fresh pipe.

The authorized bridge runs with its private working directory and home,
a fixed `PATH`, and stdin at EOF. It must implement the [quota bridge and
private grant protocol](quotaquery.md#local-authority-and-profile-changes).
Stock vendor commands require a bridge that returns the contracted document
for the selected source.

Success prints one compact JSON object followed by LF. The object contains
`vendor`, `status`, `sample` and `headroom`. Sample percentages and credit
amounts use millionths of percentage points or units. Times are UTC Unix
milliseconds. A `stale` sample preserves observed values and hit flags.
Current samples report `available` or `limit_hit`. Headroom is the exact
remaining ratio based on the most utilized window, with the hit flag and
earliest known reset. Credit-only samples have null headroom. A null field
represents an absent value.

Usage mistakes exit 2. An unsupported vendor, source pairing or version
and all acquisition failures exit 1. A failed acquisition leaves stdout
empty and writes one `noko ai subscription-usage: CODE` line to stderr
when the sink is available. For example, `denied` indicates a mismatched
grant, `expired_grant` indicates an expired grant, and `missing` indicates
that the bridge supplied no measurement. An interrupted poll reports
`cancelled`. When output delivery fails, the command exits 1. Discard
an incomplete line and treat a new poll as a separate attempt.

To inspect a response you already have, use the existing offline
`noko ai quota` command. Its stdin and output contract are described in
[the quota operator guide](noko-quota-operator.md).
