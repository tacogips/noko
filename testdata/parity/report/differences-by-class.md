# Ratified parity differences by class (P11-E6-SIGNOFF)

Generated from `testdata/parity/differences.toml` and `testdata/parity/differences/*.toml` (289 records, 0 PROPOSED). Every record is listed with its full ID under its class and reason (D-P11-RATIFY final).


## upstream-absent (133 records)

- Noko plugin lifecycle and installed command execution have no equivalent Riela plugin CLI. -- 34 record(s): DIFF-PLUG-BINARY-NOKO-INSTAGRAM-READER-39E5C6DF, DIFF-PLUG-BINARY-NOKO-INSTAGRAM-WRITER-A16BA45E, DIFF-PLUG-BINARY-NOKO-META-MARKETING-READER-DE3D320F, DIFF-PLUG-BINARY-NOKO-META-MARKETING-WRITER-2E152AB6, DIFF-PLUG-BINARY-NOKO-THREAD-READER-4F62AAAD, DIFF-PLUG-BINARY-NOKO-THREAD-WRITER-6226EB04, DIFF-PLUG-BINARY-NOKO-X-READER-7A89F1A6, DIFF-PLUG-BINARY-NOKO-X-WRITER-8776EAE1, DIFF-PLUG-OTHER-A1-INSTAGRAM-DISABLED, DIFF-PLUG-OTHER-A1-INSTAGRAM-ENABLED, DIFF-PLUG-OTHER-A1-INSTAGRAM-INSTALLED, DIFF-PLUG-OTHER-A1-INSTAGRAM-LIFECYCLE, DIFF-PLUG-OTHER-A1-META-MARKETING-DISABLED, DIFF-PLUG-OTHER-A1-META-MARKETING-ENABLED, DIFF-PLUG-OTHER-A1-META-MARKETING-INSTALLED, DIFF-PLUG-OTHER-A1-META-MARKETING-LIFECYCLE, DIFF-PLUG-OTHER-A1-THREAD-DISABLED, DIFF-PLUG-OTHER-A1-THREAD-ENABLED, DIFF-PLUG-OTHER-A1-THREAD-INSTALLED, DIFF-PLUG-OTHER-A1-THREAD-LIFECYCLE, DIFF-PLUG-OTHER-A1-X-DISABLED, DIFF-PLUG-OTHER-A1-X-ENABLED, DIFF-PLUG-OTHER-A1-X-INSTALLED, DIFF-PLUG-OTHER-A1-X-LIFECYCLE, DIFF-PLUG-PLUGIN-META-MARKETING-COMMANDS-META-MARKETING-READER-1C408AF2, DIFF-PLUG-PLUGIN-META-MARKETING-COMMANDS-META-MARKETING-WRITER-9B99B4C5, DIFF-PLUG-PLUGIN-THREAD-COMMANDS-THREAD-READER-61103321, DIFF-PLUG-PLUGIN-THREAD-COMMANDS-THREAD-WRITER-8F43D974, DIFF-PLUG-PLUGIN-X-COMMANDS-X-READER-F14FFF6B, DIFF-PLUG-TOOL-NOKO-META-MARKETING-READER-4077EC5C, DIFF-PLUG-TOOL-NOKO-META-MARKETING-WRITER-026A9DCD, DIFF-PLUG-TOOL-NOKO-THREAD-READER-3B02EDD3, DIFF-PLUG-TOOL-NOKO-THREAD-WRITER-92ABE8FA, DIFF-PLUG-TOOL-NOKO-X-READER-120F5E01
- Synthetic executables check the Noko host lifecycle, not actual plugin binaries. -- 17 record(s): DIFF-P11-GMAIL-LIFECYCLE, DIFF-P11-GMAIL-LIFECYCLE-CONTRACT-2, DIFF-P11-GMAIL-LIFECYCLE-CONTRACT-3, DIFF-P11-GMAIL-LIFECYCLE-CONTRACT-4, DIFF-P11-GMAIL-LIFECYCLE-CONTRACT-5, DIFF-P11-GMAIL-LIFECYCLE-CONTRACT-6, DIFF-P11-GMAIL-LIFECYCLE-CONTRACT-7, DIFF-P11-GOOGLE-CALENDAR-LIFECYCLE, DIFF-P11-GOOGLE-CALENDAR-LIFECYCLE-CONTRACT-2, DIFF-P11-GOOGLE-CALENDAR-LIFECYCLE-CONTRACT-3, DIFF-P11-GOOGLE-DOCUMENTS-LIFECYCLE, DIFF-P11-GOOGLE-DOCUMENTS-LIFECYCLE-CONTRACT-2, DIFF-P11-GOOGLE-DOCUMENTS-LIFECYCLE-CONTRACT-3, DIFF-P11-GOOGLE-DOCUMENTS-LIFECYCLE-CONTRACT-4, DIFF-P11-GOOGLE-DOCUMENTS-LIFECYCLE-CONTRACT-5, DIFF-P11-GOOGLE-DOCUMENTS-LIFECYCLE-CONTRACT-6, DIFF-P11-GOOGLE-DOCUMENTS-LIFECYCLE-CONTRACT-7
- Noko plugin lifecycle has no equivalent Riela CLI. -- 16 record(s): DIFF-PLUG-OTHER-A1-INSTAGRAM-DISABLED-JSON, DIFF-PLUG-OTHER-A1-INSTAGRAM-ENABLED-JSON, DIFF-PLUG-OTHER-A1-INSTAGRAM-INSTALLED-JSON, DIFF-PLUG-OTHER-A1-INSTAGRAM-LIFECYCLE-JSON, DIFF-PLUG-OTHER-A1-META-MARKETING-DISABLED-JSON, DIFF-PLUG-OTHER-A1-META-MARKETING-ENABLED-JSON, DIFF-PLUG-OTHER-A1-META-MARKETING-INSTALLED-JSON, DIFF-PLUG-OTHER-A1-META-MARKETING-LIFECYCLE-JSON, DIFF-PLUG-OTHER-A1-THREAD-DISABLED-JSON, DIFF-PLUG-OTHER-A1-THREAD-ENABLED-JSON, DIFF-PLUG-OTHER-A1-THREAD-INSTALLED-JSON, DIFF-PLUG-OTHER-A1-THREAD-LIFECYCLE-JSON, DIFF-PLUG-OTHER-A1-X-DISABLED-JSON, DIFF-PLUG-OTHER-A1-X-ENABLED-JSON, DIFF-PLUG-OTHER-A1-X-INSTALLED-JSON, DIFF-PLUG-OTHER-A1-X-LIFECYCLE-JSON
- Installed plugin action CLI has no equivalent Riela plugin CLI. -- 8 record(s): DIFF-PLUG-PLUGIN-META-MARKETING-ACTIONS-DELETE-9BD74472, DIFF-PLUG-PLUGIN-META-MARKETING-ACTIONS-READ-09E9AFDF, DIFF-PLUG-PLUGIN-META-MARKETING-ACTIONS-WRITE-E2B9F67E, DIFF-PLUG-PLUGIN-THREAD-ACTIONS-READ-C7964DB8, DIFF-PLUG-PLUGIN-THREAD-ACTIONS-WRITE-8980B623, DIFF-PLUG-PLUGIN-X-ACTIONS-COLLECT-135DA900, DIFF-PLUG-PLUGIN-X-ACTIONS-DIGEST-E9FB2DCC, DIFF-PLUG-PLUGIN-X-ACTIONS-READ-3F1ED12E
- The pinned Riela catalog does not provide this ACP worker. -- 5 record(s): acp-kiro-cancel-upstream-absent, acp-kiro-text-upstream-absent, acp-opencode-cancel-upstream-absent, acp-opencode-permission-denied-upstream-absent, acp-opencode-prompt-upstream-absent
- Riela rejects plugin lifecycle commands; the installed lifecycle is a Noko contract. -- 3 record(s): DIFF-P11-GOOGLE-ANALYTICS-LIFECYCLE, DIFF-P11-GOOGLE-MARKETING-LIFECYCLE, DIFF-P11-GOOGLE-SERVICE-LIFECYCLE
- Installed plugin command execution has no equivalent Riela plugin CLI. -- 3 record(s): DIFF-PLUG-BINARY-NOKO-META-MARKETING-DELETER-44068DB4, DIFF-PLUG-PLUGIN-META-MARKETING-COMMANDS-META-MARKETING-DELETER-20B0D3E4, DIFF-PLUG-TOOL-NOKO-META-MARKETING-DELETER-987A7B59
- Noko denies permission requests unless workflow policy permits them; Cursor and Kiro forward Ask requests and cancel other modes. -- 2 record(s): acp-cursor-denial-upstream-absent, acp-kiro-denial-upstream-absent
- The slice requested noko-only; Riela uses an addon trust model and has no equivalent per-release sandbox approval. -- 2 record(s): DIFF-I11-TRUSTA-01, DIFF-I11-TRUSTA-02
- Plugin installation and enablement are Noko lifecycle operations. -- 2 record(s): DIFF-P11-OTHER-A2-LIFECYCLE, DIFF-P11-OTHER-B1-LIFECYCLE
- Pinned Instagram gateway CLI selects its provider URL internally, so an upstream outbound trace cannot be redirected to the required loopback mock. This concerns test evidence rather than feature availability. -- 1 record(s): DIFF-0057
- No pinned upstream counterpart is identified for the google-calendar operations in this inventory; outbound comparison is unverifiable. This does not assert feature absence in Noko. -- 1 record(s): DIFF-0058
- No pinned upstream counterpart is identified for the google-document-ocr operations in this inventory; outbound comparison is unverifiable. This does not assert feature absence in Noko. -- 1 record(s): DIFF-0059
- No pinned upstream counterpart is identified for the google-marketing operations in this inventory; outbound comparison is unverifiable. This does not assert feature absence in Noko. -- 1 record(s): DIFF-0060
- No pinned upstream counterpart is identified for the google-service operations in this inventory; outbound comparison is unverifiable. This does not assert feature absence in Noko. -- 1 record(s): DIFF-0061
- No pinned upstream counterpart is identified for the s3 operations in this inventory; outbound comparison is unverifiable. This does not assert feature absence in Noko. -- 1 record(s): DIFF-0062
- No pinned upstream counterpart is identified for the tiktok-business operations in this inventory; outbound comparison is unverifiable. This does not assert feature absence in Noko. -- 1 record(s): DIFF-0063
- No pinned upstream counterpart is identified for the webhooky operations in this inventory; outbound comparison is unverifiable. This does not assert feature absence in Noko. -- 1 record(s): DIFF-0064
- No pinned upstream counterpart is identified for the x operations in this inventory; outbound comparison is unverifiable. This does not assert feature absence in Noko. -- 1 record(s): DIFF-0065
- No pinned upstream counterpart is identified for the youtube operations in this inventory; outbound comparison is unverifiable. This does not assert feature absence in Noko. -- 1 record(s): DIFF-0066
- The owner requested OpenCode coverage; the pinned Riela 0.3.13 catalog has no OpenCode SDK worker. -- 1 record(s): opencode-acp-upstream-absent
- The owner requested OpenRouter Decisions coverage; Riela 0.3.13 has no OpenRouter Decisions provider. -- 1 record(s): openrouter-decisions-upstream-absent
- Pinned Riela returns ROUTINE_UNAVAILABLE to the authenticated configuration GraphQL requests exercised by these cases. -- 1 record(s): DIFF-CONFIGURATION-ROUTINE-UNAVAILABLE
- Riela sandbox container commands return usage while Noko supports registry operations. -- 1 record(s): DIFF-CONTAINER-REGISTRY-ABSENT
- The default-selection step uses Noko runtime default to resolve the registered profile; Riela receives the equivalent concrete runtime and image. -- 1 record(s): DIFF-CONTAINER-EXECUTION-SELECTION
- Apple Container PluginIpc must fail closed when the virtiofs Unix socket probe fails. The listener fixture does not yet expose that outcome to the parity runner; this contract remains unverified. -- 1 record(s): DIFF-I11-APPLE-01
- Unverified: the host has no reachable container engine, the Linux guest engine is not provisioned to the host parity runner, and the Noko-only comparator cannot assert filesystem snapshots. -- 1 record(s): DIFF-I11-NATIVE-01
- Supersedes DIFF-0052's PolicyBlocked contract: command nodes execute in a verified guest. Unverified by parity because the harness supplies null stdin and cannot send a worker request. Riela uses a different worker protocol. -- 1 record(s): DIFF-I11-NODEWORKER-01
- Explicit cwd grants are a Noko plugin command contract. -- 1 record(s): DIFF-I11-TRUSTB-01
- Pinned Riela 0.3.13 has no PDF inspection or manipulation command, addon or plugin; it links a PDF library only for document-to-markdown conversion. Noko pdf behavior is verified against its own contract. -- 1 record(s): DIFF-0069
- Riela does not expose the Noko plugin lifecycle commands. -- 1 record(s): DIFF-P11-OTHER-B2-LIFECYCLE
- Riela exposes the conversion addon through node execution, not this standalone CLI. -- 1 record(s): DIFF-P11-OTHER-B2-DIRECT
- Noko uses an installed plugin action; Riela runs the addon node. Missing input yields Noko invalidArgument (exit 2) and Riela policyBlocked (exit 1). -- 1 record(s): DIFF-P11-OTHER-B2-WORKFLOW
- Riela has no installed anydoc direct command; Noko denies it before parsing. -- 1 record(s): DIFF-P11-OTHER-B2-DENIAL
- Riela exposes Apple workflows rather than the Noko standalone command interface. PENDING: node run apple-gateway-config-validate reports missing add-on resolver for apple-gateway-config-validate. -- 1 record(s): DIFF-P11-APPLE-CLI
- Riela has no Noko plugin install, enable, disable, or uninstall lifecycle. -- 1 record(s): DIFF-P11-APPLE-LIFECYCLE
- Standalone tools validate local configuration; Apple tools have no credentials. This tests a missing config file, not a permission denial. PENDING: node run apple-gateway-config-validate reports missing add-on resolver for apple-gateway-config-validate. -- 1 record(s): DIFF-P11-APPLE-CONFIG
- The standalone_alarm_create_sends_automation_with_input test verifies delivery and content at the injected loopback automation boundary; notification delivery through HelperTransport is not covered by this mock. The parity help fixture remains a separate projection. -- 1 record(s): DIFF-P11-APPLE-OUTBOUND
- Riela returns exit class failure and Noko returns usage on missing input, so a direct exit-class comparison mismatches. Their stderr formats differ, and the runner has no expected-Riela contract for independent assertions; Riela evidence is recorded but not independently checked. -- 1 record(s): DIFF-PLUG-OTHER-A1-X-ADDONS
- Fixed origin prevents loopback redirection; see crates/plugins/instagram/core/src/transport.rs:31. The runner rejects side-effects comparisons for Noko-only cases. -- 1 record(s): DIFF-PLUG-OTHER-A1-INSTAGRAM-OUTBOUND
- Fixed origin prevents loopback redirection; see crates/plugins/thread/core/src/request.rs:26. The runner rejects side-effects comparisons for Noko-only cases. -- 1 record(s): DIFF-PLUG-OTHER-A1-THREAD-OUTBOUND
- Fixed origin prevents loopback redirection; see crates/plugins/meta-marketing/read/src/transport.rs:11. The runner rejects side-effects comparisons for Noko-only cases. -- 1 record(s): DIFF-PLUG-OTHER-A1-META-MARKETING-OUTBOUND
- Plugin command execution denies networking at crates/services/noko-plugin/src/launcher/command.rs:214; a loopback request remains pending. The runner does not support side-effects comparisons in Noko-only cases. -- 1 record(s): DIFF-PLUG-OTHER-A1-X-OUTBOUND
- Installed plugin action and command resolution is a Noko CLI surface. -- 1 record(s): DIFF-P11-OTHER-A2-RESOLUTION
- Installed plugin action dispatch and workflow usage use different CLI surfaces. -- 1 record(s): DIFF-P11-OTHER-A2-ADDON
- These cases exercise installed Noko executable wrappers. -- 1 record(s): DIFF-P11-OTHER-A2-STANDALONE
- Noko exposes installed plugin executables; Riela exposes gateway commands but rejects HTTP loopback URLs. -- 1 record(s): DIFF-P11-A3-WRIKE-CLI
- Riela 0.3.13 s3 and webhooky help probes show the general Riela usage rather than matching commands. Installed node equivalents remain unverified; upstream-absent differences are ratified in impl-plans/records/p7-decisions.md:663. -- 1 record(s): DIFF-P11-OTHER-B1-PRENETWORK
- Pinned Riela 0.3.13 rejects the plugin command while Noko exposes plugin operations. -- 1 record(s): DIFF-PLUGIN-COMMAND-ABSENT
- Riela 0.3.13 rejects the plugin command. The cases exercise Noko commands and invalid arguments; successful release and download operations require fixtures. -- 1 record(s): DIFF-PLUGIN-P11-HELP-ABSENT
- Noko-only plugin commands reject unknown options with CLI usage exit 2; pinned Riela has no equivalent plugin command. -- 1 record(s): DIFF-PLUGIN-INVALID-OPTION

## d15-rust-native (95 records)

- With no target or workflow, Noko reports usage with exit 2 on stderr; Riela reports exit 1 in JSON on stdout. -- 2 record(s): DIFF-I11-MANAGER-04, DIFF-I11-MANAGER-05
- Both commands fail for the missing schedule; Noko writes a plain diagnostic while Riela emits a JSON error. -- 2 record(s): DIFF-EVENTS-SCHEDULES-REFUSAL-CANCEL, DIFF-EVENTS-SCHEDULES-REFUSAL-INSPECT
- P2: SQLite REAL-to-TEXT float formatting uses Rust-native canonical digest formatting. -- 1 record(s): DIFF-0018
- P4: Workflow input filters use a Rust JavaScript engine. -- 1 record(s): DIFF-0019
- P8: Persisted timestamps require strict RFC 3339; authored inputs use bounded lenient parsing. -- 1 record(s): DIFF-0020
- P16: Compressed history bytes may differ; decoded payloads must match structurally. -- 1 record(s): DIFF-0021
- Noko denies agent permission requests unless workflow policy allows them, while Riela's synthetic Cursor flow grants them. Cursor and Kiro forward permission requests in Ask mode and cancel them in other modes. -- 1 record(s): DIFF-0070
- Riela uses runtime-records/.riela and Noko uses .noko in the session store. -- 1 record(s): acp-session-store-layout
- Riela uses provider add --id with a manifest driver; Noko uses provider save with a positional ID and native driver. -- 1 record(s): DIFF-CATALOG-PROVIDER-SAVE
- Noko provider refresh records an availability report; API-key availability checks the environment rather than contacting the vendor. -- 1 record(s): DIFF-CATALOG-PASSIVE-REFRESH
- Both commands succeed but present different platform installation instructions. -- 1 record(s): DIFF-CONTAINER-SETUP-DRY-RUN
- Riela reports backendCapabilities, containerRuntimes and summary status; Noko reports tools, sandbox_backends, containers and storage instead. Riela storage reports noStores as an error, while Noko succeeds with an empty stores array. These check sets are not equivalent. -- 1 record(s): DIFF-DOCTOR-REPORT
- Noko emits a named events envelope; the populated command regression verifies this shape. -- 1 record(s): DIFF-EVENTS-LIST-OUTPUT
- Noko emits a named replies envelope; the populated command regression verifies this shape. -- 1 record(s): DIFF-EVENTS-REPLIES-OUTPUT
- Noko emits a named schedules envelope; the populated command regression verifies this shape. -- 1 record(s): DIFF-EVENTS-SCHEDULES-LIST-OUTPUT
- For an accepted empty configuration, Riela returns a status and paths while Noko returns an empty diagnostics array. -- 1 record(s): DIFF-EVENTS-VALIDATE-OUTPUT
- Noko returns receipt identity and replay status as JSON fields rather than Riela's records envelope. parity_fixture_replay_after_dry_run_dispatches_and_preserves_receipt checks dispatch and receipt identity. -- 1 record(s): DIFF-EVENTS-RECEIPT-IDENTITY
- Harness example demonstrates equivalent argument ordering with a product-specific invocation override. -- 1 record(s): DIFF-EXAMPLE-OVERRIDES
- The pinned Riela git-push addon reports policyBlocked for local and file remotes. -- 1 record(s): DIFF-GIT-PUSH-LOCAL-TRANSPORT
- The same authenticated introspection request returns ROUTINE_UNAVAILABLE from Riela and schema data from Noko; this transport difference requires review. -- 1 record(s): DIFF-GRAPHQL-SCHEMA-TRANSPORT
- POST-1.0 COMPAT GAP: Riela wraps 1,677 SDL lines in a JSON records event; Noko emits its own 848-line SDL with different types and fields. Bucket C (1.1 alias layer, est. 350-600+ lines) per D-P11-BUCKET-A-RULINGS. -- 1 record(s): DIFF-SWEEP2-GRAPHQL-ALIAS-SCHEMA
- Noko accepts the synthetic Claude hook payload while the pinned Riela CLI rejects this vendor; this records an upstream capability difference. -- 1 record(s): DIFF-HOOK-CLAUDE-UPSTREAM
- Noko accepts the synthetic Cursor hook payload while the pinned Riela CLI rejects this vendor; this records an upstream capability difference. -- 1 record(s): DIFF-HOOK-CURSOR-UPSTREAM
- Riela ignores the paging option on serve; Noko rejects it as invalid usage, as specified by D-P11-IMPL11. -- 1 record(s): DIFF-I11-BEFORESNAP-01
- Riela needs an explicit user scope for this registered workflow; Noko additionally resolves the user workflow automatically. Both use a snapshots object for JSON output. -- 1 record(s): DIFF-I11-BEFORESNAP-02
- Both exit 2 for an unknown cursor; Noko provides a different diagnostic and resolves the user scope automatically. -- 1 record(s): DIFF-I11-BEFORESNAP-03
- Both exit 1 for an unsafe cursor; Noko provides a different diagnostic and resolves the user scope automatically. -- 1 record(s): DIFF-I11-BEFORESNAP-04
- The harness requires a difference for args_noko overrides; Riela and Noko use separate synthetic workflow and mock fixture formats. The compared exit classes match in all four cases. -- 1 record(s): DIFF-IMPL11-INSTANCE-MOCK-FORMAT
- Noko names workflow and execution explicitly while Riela accepts a positional persisted session identifier. -- 1 record(s): DIFF-I11-MANAGER-01
- Noko names workflow, execution and communication explicitly while Riela accepts a positional communication identifier. -- 1 record(s): DIFF-I11-MANAGER-02
- Both products now return exit 1 for missing manager arguments; Noko writes diagnostics to stderr and Riela writes them to stdout. -- 1 record(s): DIFF-I11-MANAGER-03
- Noko rejects a cyclic nested external chain at admission; Riela 0.3.13 times out. -- 1 record(s): DIFF-IMPL11-NESTED-CYCLE
- Noko fails closed for an inbound router workflow without an operator grant and includes a binding-specific diagnostic; routed emit remains deferred. -- 1 record(s): DIFF-I11-PERSONA-UNGRANTED
- Each product requires its own workflow fixture and emits the created identity at a different JSON path. -- 1 record(s): DIFF-P11-INSTANCE-FIXTURE
- Cross-format runs reject both fixtures: Riela reports a dictionary type mismatch at mode; Noko reports unknown field main-worker. See P11-E3-NOW-WF-A2-R6/mock-shapes.log, captured with prebuilt SHA-256 ea28e1ec940d888234c44403caad0b884490f2f19cda617358d39244f22160e9. -- 1 record(s): DIFF-LOOP-MOCK-SHAPES
- Riela session IDs use stdout-line extraction; Noko IDs use the /sessionId JSON projection. -- 1 record(s): DIFF-LOOP-SESSION-ID
- Riela accepts --session-store and Noko uses its isolated default HOME. -- 1 record(s): DIFF-LOOP-HISTORY-STORE
- Riela accepts --session-store; Noko rejects that flag and --output. Both commands use the same isolated store, and Riela's multi-document output requires stdout-line session ID extraction. -- 1 record(s): DIFF-LOOP-FINDINGS-STORE
- Riela receives an explicit session store; Noko set, show, regress and clear use the isolated HOME default. -- 1 record(s): DIFF-LOOP-BASELINE-STORE
- POST-1.0 COMPAT GAP: Target 1.1: Populated Riela rows expose entryMode, loopEvidenceRecorded, loopRequired and possiblyStale; Noko lacks durable inputs or agreed derivation for all four fields. Restoring the full contract needs persisted lineage, evidence and policy state plus a staleness definition across runtime and store layers. -- 1 record(s): DIFF-LOOP-LIST-ROW-FIELDS
- D25 separates plugins from workflow packages: node_install_rejects_workflow_package directs users to noko package install <path>. -- 1 record(s): DIFF-SWEEP2-NODE-INSTALL-OPTIONS
- Riela reports no package manifests in the synthetic project root while Noko returns its built-in catalog; a shared package fixture is still needed. -- 1 record(s): DIFF-SWEEP2-LIST-ROOTS
- POST-1.0 COMPAT GAP: Target 1.1: Riela returns a packages envelope and exit 1 for invalid options; Noko returns nodes and exit 2. Populated package mappings require further evidence. See compat-gaps.md for the estimate. -- 1 record(s): DIFF-SWEEP2-SEARCH-ROOTS
- Bucket C: stdout, stderr or event envelope and presentation differ (field names, wrapper objects, plain-text layout). Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-ENVELOPE
- Bucket C: the pinned Riela page has no noko-csrf meta tag, so the shared probe cannot be driven; feat-impl11-csrf-browser-mutation covers the refusal. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-CSRF-PROBE
- Bucket C: stale deferred contract: storage container is now implemented and succeeds; payload shape differs. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-STORAGE-STALE
- Bucket C: voice listen is now implemented and listens until the step timeout, so the deferred contract cannot be graded. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-VOICE-LISTEN
- Bucket C: fixture provisions no PluginIpc action; its contract is authored as unverified, and the launch is refused with external_callee_unauthorized. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-APPLE-UNPROVISIONED
- Bucket C: Noko plugin or add-on admission rejects a Riela-only construct (reserved namespace link, add-on id, uninstalled media plugin); Rust tests cover the Noko contract. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-PLUGIN-FIXTURE
- Bucket C: Noko rejects the cyclic nested chain at admission (external_callee_cycle); ratified fail-fast difference. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-CYCLE
- Bucket C: project-scope external callees are visible only to the local host owner, so an API-key launch returns external_callee_unauthorized (fail closed). Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-FANOUT-SCOPE
- Bucket C: Noko resolves meta field __typename for any valid key and lacks the /api/v1/workflows/sources route; a read key is still refused (403 scope_insufficient) on real mutations, see read-key-scope-check.log. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-SERVE-AUTH
- Bucket B: argument and usage errors exit 2 in Noko; Riela exits 0 or 1. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-EXIT2
- Bucket C: both transports refuse the configuration mutation; error code differs (CONFIGURATION_UNAVAILABLE vs ROUTINE_UNAVAILABLE). Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-CONFIG-GQL
- Bucket C: bootstrap, health and overview bodies differ: Noko advertises the workflows capability only and uses serviceName. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-HOST-SHAPE
- Bucket C: the standalone Noko host does not mount these console and editor REST routes (404 Unknown API route); no state changes. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-ROUTES
- Bucket C: a Riela option or argument form is not supported by this Noko command; Noko rejects it explicitly. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-FLAG
- Bucket C: Noko answers read-only schema introspection where the Riela transport refuses it. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-INTROSPECTION
- Bucket C: a missing .noko store is reported as an error exit where Riela answers accepted:false. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-MISSING-STORE
- Bucket C: Noko succeeds (usage, skipped, dry-run or no-op output) where Riela rejects the same input; no destructive effect observed. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-LENIENT
- Bucket C: loop gates, promote and recover apply stricter or different admission (pinned source, readiness issues, workflow lookup) and fail without changing state. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-LOOP
- Bucket C: session status executions omit the backend field. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-BACKEND-FIELD
- Bucket C: memory commands emit {"records":[...]} where Riela emits a bare array, so the compared event pointer is absent. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-MEMORY-ENVELOPE
- Bucket C: session state layout differs (Noko: sessions/runtime-message-log.sqlite and .noko locks; Riela: runtime-records and artifact snapshots); nothing is deleted; read commands may create the store. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-STATE-LAYOUT
- Bucket C: task, specialist and call subcommands use different argument and not-found contracts for missing synthetic ids. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-SPECIALIST-TASK
- Bucket C: Noko mounts passkey auth routes that Riela lacks; the anonymous status reply is signed-out and exposes no user data. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-WEB-AUTH
- Bucket C: Noko does not honor the Riela-side agent executable override used by this live-contract probe. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-CODEX-SEAM
- Bucket C: missing credential or resolver configuration exits 2 in the Noko Wrike plugin and 1 in the reference; both nonzero. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-MISSING-CRED
- Security: Noko admits writeOwnership read-only fanout only when every node of the branch chain has a provable read-only sandbox and tool policy, and names the first node and missing proof. Riela 0.3.13 admits a branch node declaring a writable sandbox. -- 1 record(s): DIFF-P11-RIELA-FANOUT-READ-ONLY-PROOF
- Bucket C IntendedDifference. When a backend reports input and output tokens but no total, Noko derives total_tokens = input + output so budgets stay enforceable; the accepted ruling says Riela leaves it nil. A reported total always wins (driver usage tests and the adapter monitored-path test). The executable case runs claude-code-agent, where Riela 0.3.13 also reports input plus output, so it asserts equal totals. -- 1 record(s): DIFF-P11-TOKENS-DERIVED-TOTAL
- POST-1.0 COMPAT GAP: Target 1.1: Riela reports package validation metadata and JSON errors while Noko returns name, version and digest or a generic error. See compat-gaps.md for the estimate. -- 1 record(s): DIFF-PACKAGE-VALIDATE-OUTPUT
- Riela packs the legacy source manifest, while Noko checked packing rejects that manifest; these lifecycle cases use a native Noko source to exercise subsequent operations. Both products accept the tested legacy archive. -- 1 record(s): DIFF-PACKAGE-CHECKED-PACK-LEGACY
- POST-1.0 COMPAT GAP: Target 1.1: pack and install reject --output and lack Riela's structured package result; accepting the flag alone would not supply the script-visible output. See compat-gaps.md for the estimate. -- 1 record(s): DIFF-PACKAGE-NO-OUTPUT-OPTION
- Riela packs a source containing riela-package.json; Noko rejects checked packing of that legacy source. -- 1 record(s): DIFF-PACKAGE-LEGACY-SOURCE-PACK
- POST-1.0 COMPAT GAP: Target 1.1: Riela status includes command metadata and rich package validation, workflow, backend, environment and cache fields absent from Noko lock-entry output; see compat-gaps.md for the estimate. -- 1 record(s): DIFF-PACKAGE-STATUS-OUTPUT
- With the same clean workflow, Riela writes riela-package.json and prints a summary; Noko writes noko-package.json and prints the directory. -- 1 record(s): DIFF-PACKAGE-INIT-MANIFEST
- In an isolated home, Noko install, disable, enable and uninstall succeeded with empty stdout; pinned Riela rejected each corresponding plugin command as unexpected arguments. Parity cases still need to exercise this difference. -- 1 record(s): DIFF-PLUG-GOOGLE-DOCUMENT-OCR-LIFECYCLE
- Noko exits 2 for argument errors; Riela exits 1. Missing-credential behavior is tracked separately as a product defect. -- 1 record(s): DIFF-P11-A3-WRIKE-PRENETWORK-EXIT
- In an isolated home, Noko install, enable, disable and uninstall succeeded with empty stdout; the pinned Riela CLI rejected the corresponding lifecycle commands. The existing cases do not yet exercise this difference. -- 1 record(s): DIFF-PLUG-YOUTUBE-LIFECYCLE-ABSENT
- The matrix_loopback_delivery_and_read_back test verifies delivery and read-back against a synthetic loopback homeserver; the parity fixture still has no live homeserver. -- 1 record(s): DIFF-REST-SPECIALIST-LIVE
- POST-1.0 COMPAT GAP: Target 1.1: Riela reports conversions, pruning, reconciliation and work remaining; Noko reports SQLite page statistics. See compat-gaps.md for estimate. -- 1 record(s): DIFF-RETENTION-COMPACT-OUTPUT
- Data-loss safety: `gc --session-store DIR` without --scope processes only DIR; Riela 0.3.13 also processes the user and project stores. An explicit store also never removes directories from the shared application artifact root and lists them in targets[].skippedArtifacts. The cited case passes --scope all, where target selection still matches Riela; the narrowed selection and kept artifacts are pinned by tests/cli_gc_envelope.rs. -- 1 record(s): DIFF-RETENTION-GC-STORE-SCOPE
- routine_event_root_actions_preserve_target_and_results verifies populated event sources, bindings, targets and action results; action-specific record formatting still differs. -- 1 record(s): DIFF-SWEEP2-ROUTINE-ID-SHAPE
- Noko uses mode and nodes while Riela uses node-keyed response objects. -- 1 record(s): DIFF-SESSION-MOCK-FORMAT
- Noko now exposes Riela-compatible session.sessionId and retains the additional top-level sessionId for existing consumers. The scenario still uses that additional path for Noko. -- 1 record(s): DIFF-SESSION-RUN-OUTPUT
- For the missing specialist cancellation in run 1796404231778721000-96288, both products exit 1; Riela emits a JSON not_found response on stdout and Noko emits a text error on stderr. -- 1 record(s): DIFF-SPECIALIST-CANCEL-ERROR-ENVELOPE
- In run 1796405585885479000-41514 both exit 1 for a missing specialist; Riela emits a JSON not_found response on stdout and Noko emits a text error on stderr. -- 1 record(s): DIFF-SPECIALIST-STATUS-ERROR-ENVELOPE
- Each product reads its own store layout (Noko refuses an unmigrated Riela generation-13 store), so the session-store argument and database byte statistics differ. Target statistics are compared as equivalent; Noko also keeps its own top-level fields. -- 1 record(s): DIFF-STORAGE-GC-REPORT
- In run 1796405585885479000-41514 both reject the unsupported submit subcommand with exit 2; Riela emits JSON on stdout and Noko emits text on stderr. -- 1 record(s): DIFF-TASK-SUBMIT-ERROR-ENVELOPE
- POST-1.0 COMPAT GAP: Target 1.1: Both accept --field promptTemplate, but Riela returns detailed audit and version objects while Noko returns only a version ID. The parity line-event parser cannot parse Riela multiline JSON. See P11-E5F-RATIFY/compat-gaps.md and P11-E5F-RATIFY-R/workflow-parity.log. -- 1 record(s): DIFF-WORKFLOW-PROMPT-FIELD
- Noko appends the workflow reference to the supplied definition directory; the Riela import setup uses the workflow directory directly. -- 1 record(s): DIFF-WORKFLOW-DEFINITION-DIR
- For the same destination, Riela appends the workflow name while Noko writes directly to the destination. -- 1 record(s): DIFF-WORKFLOW-CREATE-DESTINATION
- Riela writes a runtime snapshot and message log under the specified artifact root as well as runtime records under the session store. Noko writes its runtime database and locks under the session store and creates no files under the specified artifact root in these synthetic runs. Ratified by D-P11-ARTIFACT-PERSISTENCE as Bucket C (output and storage shape, not input): the snapshot and message log are reachable through noko session and GraphQL. -- 1 record(s): DIFF-WORKFLOW-RUN-ARTIFACT-PERSISTENCE

## d21-remediation (27 records)

- Explicitly excluded legacy command: gateway. -- 1 record(s): DIFF-0007
- Explicitly excluded legacy command: riela-addon-worker. -- 1 record(s): DIFF-0008
- Explicitly excluded legacy command: kaiba instance. -- 1 record(s): DIFF-0009
- Explicitly excluded legacy command: graphql note-document. -- 1 record(s): DIFF-0010
- Explicitly excluded legacy command: serve --note-api. -- 1 record(s): DIFF-0011
- Explicitly excluded legacy command: serve --note-root. -- 1 record(s): DIFF-0012
- Explicitly excluded legacy command: noko/apple-* workflow plugins. -- 1 record(s): DIFF-0013
- Explicitly excluded legacy command: package registry sync. -- 1 record(s): DIFF-0014
- Explicitly excluded legacy command: workflow run --workflow-json. -- 1 record(s): DIFF-0015
- Explicitly excluded legacy command: workflow run --workflow-json-file. -- 1 record(s): DIFF-0016
- Explicitly excluded legacy command: deprecated alias binaries (google-documents and google-marketing reader alias). -- 1 record(s): DIFF-0017
- F1: Reject event offset paths escaping the event root. -- 1 record(s): DIFF-0022
- F2: Meta marketing apply fails closed before credentials or HTTP. -- 1 record(s): DIFF-0023
- F4: Incompatible work store schema fails closed. -- 1 record(s): DIFF-0024
- F8: Package checksum and archive paths use NFC and reject symlink roots; integrity inspection rejects duplicate normalized paths and unsafe roots. -- 1 record(s): DIFF-0025
- F10: Open blocking findings prevent gate acceptance. -- 1 record(s): DIFF-0026
- F11: Production TOML rejects literal secrets. -- 1 record(s): DIFF-0027
- P3: Native dlopen addons are superseded by manifest subprocess plugins. -- 1 record(s): DIFF-0028
- P12: Package archives enforce size limits and safe paths; ArchiveError::LimitExceeded reports archive exceeds resource limits, and InvalidArchive reports invalid or unsupported package archive. -- 1 record(s): DIFF-0029
- P14: GC refuses unsafe symlink traversal. -- 1 record(s): DIFF-0030
- F5: x-digest replaces a hardcoded default account with required explicit account configuration. -- 1 record(s): DIFF-0054
- Bucket C: git publish needs explicit git authority, off by default (fail closed). Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-GIT-AUTHORITY
- Bucket C IntendedDifference. After an advisory failure on the last branch node Noko stops the branch before the join. Riela 1ef4e014 runs the join inside each branch and again in the parent, so the join executes twice. Verified by advisory_failure_before_the_join_completes_the_branch (crates/core/noko-runner/tests/fanout_change_tracking/advisory_join.rs). -- 1 record(s): DIFF-P11-ADVISORY-JOIN
- Bucket C IntendedDifference with package-side remediation. 15 installed packages whose nodeFile branch agents declare neither a read-only agentSandbox nor an agentToolPolicy are rejected under B2b (read-only external fanout needs a proof). Verified by inline_and_node_file_branches_get_identical_admission (crates/core/noko-runner/tests/fanout_node_file_proof.rs). -- 1 record(s): DIFF-P11-NODEFILE-READONLY
- 33 of 58 installed package workflows are stale relative to Riela: 30 route a conditional label from an agent node without output.jsonSchema or jsonSchemaFrom, and 3 (the task-watchdog workflows) template an agent output that declares no schema. Riela 1ef4e014 (WorkflowValidation.swift) rejects both at validation and the installed Riela rejects the same packages. Noko validate rejects them as run already did. -- 1 record(s): DIFF-P11-RIELA-LOOP-B1-STALE-PACKAGES
- fable-and-improve-codex and fable-and-improve-opus require kaiba/memory-recall and kaiba/memory-consolidate. Noko excludes kaiba integrations, parses the ids and reports each plugin as not installed. -- 1 record(s): DIFF-P11-RIELA-LOOP-KAIBA-ADDONS
- D16 excludes the Riela apple-* workflow catalog entries; Noko provides standalone Apple tools instead. DIFF-0013 is the inventory registry entry for this same decision; this overlay supplies Apple-specific evidence. PENDING: Riela node list reports no package roots found; searched: ${fixture}/.riela/packages; pass --registry-url <github-repo> or --local-path <registry-checkout>. -- 1 record(s): DIFF-PLUG-APPLE-D16-STANDALONE

## d25-superseded (12 records)

- D25 retires this command family. -- 5 record(s): DIFF-P11-ABSENCE-0001, DIFF-P11-ABSENCE-0002, DIFF-P11-ABSENCE-0003, DIFF-P11-ABSENCE-0004, DIFF-P11-ABSENCE-0005
- ask retired by D25; see Retired by D25 rows in crates/core/noko-surface/src/catalog_rows.rs. -- 1 record(s): DIFF-0001
- remote retired by D25; see Retired by D25 rows in crates/core/noko-surface/src/catalog_rows.rs. -- 1 record(s): DIFF-0002
- flat bot CRUD retired by D25; see Retired by D25 rows in crates/core/noko-surface/src/catalog_rows.rs. -- 1 record(s): DIFF-0003
- worker retired by D25; see Retired by D25 rows in crates/core/noko-surface/src/catalog_rows.rs. -- 1 record(s): DIFF-0004
- serve pairing retired by D25; see Retired by D25 rows in crates/core/noko-surface/src/catalog_rows.rs. -- 1 record(s): DIFF-0005
- legacy HTTP polling worker exercises the retired worker command shape; see Retired by D25 rows in crates/core/noko-surface/src/catalog_rows.rs. -- 1 record(s): DIFF-0006
- The pairing redeem web API is superseded by D25. -- 1 record(s): DIFF-0068

## impl11-deferred (12 records)

- P7-D6 / AMB-18: the TUI is gated on the Phase 7 extension waves. Output is headless text/json/jsonl. -- 1 record(s): DIFF-0032
- P7-ED1: GitRemoteRef sync is gated on the Phase 7 extension waves. -- 1 record(s): DIFF-0034
- P7-ED2: remote multi-client Main Bot access is gated on the Phase 7 extension waves. -- 1 record(s): DIFF-0035
- P7-ED3: non-CLI escalation channels are gated on the Phase 7 extension waves. -- 1 record(s): DIFF-0036
- P7-ED4: declarative tool setup on Sub is gated on the Phase 7 extension waves. -- 1 record(s): DIFF-0037
- Upstream kaiba addon descriptors without a current D20 disposition await the native kaiba store in the Phase 7 extension waves. The legacy deferred class is used for this after-ext deferral. -- 1 record(s): DIFF-0056
- media_voicevox_does_not_disclose_unrelated_provider_credential verifies synthetic grants, loopback request headers and body, and output files; catalog_local_providers_publish_synthetic_audio verifies the command runner does not inherit or receive the unrelated credential in its environment. The HTTP path spawns no process, so a subprocess environment does not apply. -- 1 record(s): DIFF-I11-MEDIAA-01
- Architect ruling D-P11-MEDIA-RETENTION defers artifact retention expiry: grants have no expiry and production publishing does not set artifact expiry, so a typed expired artifact or grant error is unavailable. expired_media_request_never_dispatches_to_provider verifies request deadline rejection without dispatch. -- 1 record(s): DIFF-I11-MEDIAA-02
- Unverified: the host has no reachable container engine and the Linux guest engine is not provisioned to the host parity runner. The existing fixture does not establish successful native execution. -- 1 record(s): DIFF-I11-NATIVE-02
- The parity fixture remains unauthorized; cli_serve_external_fanout_launches_with_authenticated_token verifies an authorized owner binding fans out and a foreign binding is rejected before session or invocation persistence. -- 1 record(s): DIFF-IMPL11-SERVEFANOUT
- The parity harness still lacks a seeded takeover fixture; release_credential_guards_persisted_state_and_reclaim verifies persisted refusal, release and reclaim with matching and incorrect credentials. -- 1 record(s): DIFF-I11-TAKEOVER-01
- Live microphone capture is owner-gated (opt-in live smoke); the Riela leg enumerates devices instead of opening a microphone, and the deferred comparator checks Noko only. -- 1 record(s): DIFF-0044

## platform-denial (5 records)

- Bucket C: no provisioned container engine on this host, or --options is unsupported by the backend; Noko fails closed (real-engine evidence belongs to the Lima sign-off). Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-NO-ENGINE
- Bucket C: native-node fixtures need a provisioned container engine; Noko fails closed. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-NATIVE-FIXTURE
- Bucket C: media tools require a Linux container; typed media-tools-unavailable on macOS. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-PLATFORM-MEDIA
- Bucket C: unverifiable outbound call: network is denied for the plugin, so both fail and the exit codes or bodies are not comparable. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-OUTBOUND-DENIED
- On macOS Noko refuses media tools before workflow dispatch until Apple Container admission; artifact attachment support remains pending. -- 1 record(s): DIFF-P11-OTHER-B2-MEDIA

## d25-clean-break (4 records)

- Noko uses authenticated GraphQL operator fields while Riela uses instance application routes. -- 1 record(s): DIFF-I11-OPERATOR-01
- Bucket B: D25 retired the command; Noko exits 2 with a retirement message, which the deferred compare rule cannot grade. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-D25-RETIRED
- Bucket B: the kaiba add-ons are excluded from Noko; validate reports the plugin as not installed. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-KAIBA
- Bucket B: node install is replaced by noko package install. Run 1796762699383300000-85036. -- 1 record(s): DIFF-P11-FINAL-NODE-INSTALL

## phase8-skipped (1 records)

- The Phase 8 GPUI desktop application was skipped by owner decision; noko-app has no corresponding executable. -- 1 record(s): DIFF-0067
