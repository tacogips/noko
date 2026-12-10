# Parity case format

Each TOML case has an `id`, `products`, `netguard`, `steps`, `mocks`, `normalize`, and `compare`. Unknown fields are rejected. Select cases by ID using `--case 'glob1,glob2'`; a comma separates patterns. Never put checkout-specific absolute paths in a case.

Optional `companions` lists baseline companion names used by the case; each declared binary must match its pinned digest. Optional `fixture` names a directory relative to `testdata/parity`. The runner copies it into the isolated project directory, rejects symlinks and expands tokens in UTF-8 files. Binary files are copied unchanged. Optional `env` is a table of environment variables, and `ports` is an array of names. `${case_tmp}`, `${fixture}`, `${home}`, `${product}`, `${port:name}`, and `${mock:name}` expand in inputs. `${product}` is the selected product name, allowing equivalent product-specific fixture formats. Named ports are loopback ports allocated by the runner; an application must bind its port promptly. Output paths and values are normalized back to tokens.

Named port reservations remain bound until immediately before the first product process is spawned, when all remaining reservations are released, including ports referenced only by fixture files. Later processes must bind promptly; another process can claim a port during handover.

`http_mocks` is an array of named services. Each service has `name` and `routes`; each route has `method`, `path`, and ordered `responses` with `status`, optional `body`, `delay_ms`, `truncate_at`, and `redirect`. `${mock:name}` is the base URL. The runner owns and stops these loopback servers and records their request traces.

For a Noko-only feature, set `products = ["noko"]` and use one `upstream-absent` comparison. Supply `[expected_noko]` with a nonnegative `exit` or an `exit_class`, `error_class` (empty when absent), and a stdout contract. Use `literal:...` for an exact match or `contains:...` for a nonempty substring. Its projection selects the command evidence or a case whose first step is the command. No Riela process or recorded evidence is used.

Steps are ordered. `cli` accepts `args` and `timeout_ms`; `bounded-run` accepts `args`, `duration_ms`, `signal`, and `timeout_ms` and records the `bounded-run` exit class; `daemon-start` additionally accepts `ready_file`, numeric `port`, or `ready_port = "${port:name}"`; `http` accepts `method`, loopback `url`, optional `headers` and `body`, and `timeout_ms`. `http-stream` accepts a loopback `url`, optional `headers` and `max_events`, and `timeout_ms`; collection is bounded by time or event count and parses SSE data fields or newline-delimited JSON, including chunked transfer encoding. `shutdown` accepts `signal`, `timeout_ms`, and optional `port`; the runner waits for the daemon and checks port release. Other steps include `graphql`, `signal`, `restart`, `wait`, and `fs-snapshot`. Each step has a timeout. HTTP headers may include synthetic Authorization values; do not use real credentials.

`fs-snapshot` takes `paths` include globs, optional `exclude` globs, optional `root`, and `timeout_ms`. The `fs-changes` comparison projects the evidence object and requires zero-based `before_step` and `after_step` indices selecting snapshots in ascending order. An expected JSON array can require a particular change set; an empty array expresses a dry run. `event-order` compares ordered event subsequences. `side-effects` compares recorded mock requests and snapshot paths. Compare only declared projections and use field-scoped normalization.

`netguard = "proxy"` requires a platform guard that blocks direct external connections as well as the recorder. Unsupported platforms fail closed. Proxy-aware clients must use the provided proxy; the recorder does not provide unrestricted internet access.

`netguard = "sandbox"` and `"proxy"` on macOS allow loopback IP and unix sockets inside a harness case root (`noko-parity-<pid>-<n>`) only, so a daemon can probe its own control socket on restart. `netguard = "nested-seatbelt"` runs both products without the outer wrapper, because macOS refuses a nested seatbelt. It is admitted only for macOS cases whose commands are `sandbox run --backend seatbelt [--allow-network] -- /usr/bin/curl` with `--fail`, `--silent`, `--noproxy` and a final `${mock:...}` URL; anything else is Inconclusive before a process starts.

`mock_trace` and `egress_log` are cumulative through each step. `mock_trace_delta` and `egress_delta` contain entries added since the preceding step and can be selected directly by a comparison projection. The `side-effects` rule accepts a projection to `mock_trace_delta` to compare only that step’s mock requests; use `equivalent` to compare `egress_delta`. Entries recorded during final recorder shutdown belong to the final step.

Process steps `cli`, `cli-start`, `bounded-run`, and `daemon-start` accept an interpolated `env` table that overrides case environment values. `cli-start` takes a unique `handle` and `args`; `cli-signal` takes that handle and a signal, and `cli-wait` takes the handle and a timeout. A timed-out CLI records its output and timeout class. `git-setup` creates a local bare remote and a seeded clone with tracking; `git-inspect` records remote and upstream configuration. Both take `timeout_ms`.

`cli-signal` can specify `ready_file`, a project-relative file to await before signaling. The synthetic agent writes `agent-ready` on a blocked Codex turn, or the file named by `PARITY_AGENT_READY_FILE` on an ACP prompt; this lets cancellation cases wait until the workflow is blocked in the agent.

An `[agent_script]` table with `text`, `model`, `request_permission`, and `wait_for_cancel` provisions synthetic Cursor and Kiro ACP executables. `${agent:cursor}` and `${agent:kiro}` expand to their paths; `${shim_dir}` identifies their PATH shim directory. These fixtures are isolated to the case.

The runner uses a short per-case temporary root on macOS to accommodate product-owned Unix socket paths. Startup failures include the product exit status and stderr in the inconclusive reason.

Inventory overlay example (`inventory/map/<area>.toml`):

```toml
[[mapping]]
id = "existing-inventory-row-id"
scenarios = ["feat-example-scenario"]
```

Each ID must already exist in the pinned inventory. Scenario IDs are merged without duplicates.

A step can refer to an earlier step's stdout with `${step:<index-or-name>:<json-pointer>}` or `${step:<index-or-name>:stdout-line:<regex>}`. The latter requires exactly one capture group. References resolve independently for each product when the step starts; missing steps, invalid JSON or pointers, and unmatched captures fail the case. In later output evidence, resolved values are normalized back to tokens only when they contain at least six ASCII letters, digits, underscores, or hyphens and occur at identifier boundaries (the adjacent characters are not letters, digits, underscores, or hyphens). Short values and other shapes remain literal, so product-specific values of those forms can cause mismatches. The source step’s stdout and stderr, and those of preceding steps, retain their original values for step-token normalization. Use only earlier steps, and avoid secrets in scenario outputs.

Steps may specify `args_noko`, `args_riela`, `env_noko`, and `env_riela` when product command shapes differ. An override requires `difference = "DIFF-..."`, identifying a matching difference whose case list includes this case. Arguments override the shared arguments for that product; product-specific environment entries override shared step environment entries. The matrix identifies the difference used to justify each override.

Difference overlays live in `differences/<area>.toml` and use the same `[[difference]]` format as `differences.toml`. IDs must be unique across the ledger and all overlays. A `decision_ref` beginning `PROPOSED:` identifies a proposed difference: coverage counts it as covered, while reports list it separately for ratification. Per-case reports include each comparison rule and its projection so that narrow comparisons are visible.


A comparison may specify `projection_riela` and `projection_noko` to select corresponding fields with different product JSON shapes. Each defaults to `projection` when omitted. Declare the underlying product difference in the area overlay.
