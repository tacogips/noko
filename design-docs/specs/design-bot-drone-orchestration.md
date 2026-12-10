# Future Architecture: Bot-Drone Orchestration, Topics, and Unidirectional Multi-Node Delegation

This document specifies the future orchestration architecture for **noko**, introducing a clear split between direct workflow execution (`noko run`) and Bot-mediated task orchestration (`noko send`), a per-machine **Main Bot** managing **Topic**-scoped **Drones**, asynchronous per-Drone supervision, direct zero-context-bloat user delivery, native GPUI observability, and unidirectional **Main-to-Sub** multi-node delegation over the Tailcat + Yamux + JSON-RPC 2.0 mesh.

**Related Specifications**:
- [decisions.md](decisions.md) — Binding owner rulings (`D1`-`D29`), including `D25` Clean-Break Precedence over `riela`, `D26` Drone-to-Drone Communication Policy, `D27` Two-Layer Per-Drone Supervision, `D28` `noko tui` Bot Mode & ACP Delegating Orchestrator, and `D29` Autonomous `monja` Pull-Queue, Read-Only Review Gate, Two-Phase Merge Queue & Declarative Config
- [design-tui-bot-orchestrator.md](design-tui-bot-orchestrator.md) — Orca/`herdr`-style `noko tui` full-parity terminal workspace and T3-style ACP cross-harness delegation/handoff
- [architecture.md](architecture.md) — Core workspace crate graph and security invariants
- [command.md](command.md) — Current CLI command surface
- [design-distributed-tailcat-p2p.md](design-distributed-tailcat-p2p.md) — Tailcat + Yamux + JSON-RPC 2.0 transport, epoch fencing, and artifact streaming
- [design-node-stall-recovery.md](design-node-stall-recovery.md) — Built-in D18 Node Stall Watchdog and escalating recovery
- [design-server-cli-bots-ask.md](design-server-cli-bots-ask.md) — Existing `noko-bot`, `noko-memory`, and board/activity primitives
- [design-gpui-desktop.md](design-gpui-desktop.md) — Native GPUI desktop host (`noko-app`)

---

## 1. Overview and Core Model

### 1.1 Clean-Break Precedence Policy (`D25`): Reuse Capabilities, Break Legacy Conflicts

Per binding owner ruling **D25** ([decisions.md](decisions.md)), this architecture **reuses proven `riela`-era capabilities** as building blocks, while **discarding `riela` backward compatibility whenever a conflict exists**:

| Domain | Reused Capabilities | Clean Break (New Design Supersedes `riela`) |
|--------|---------------------|---------------------------------------------|
| **CLI Entrypoints** | Workflow execution engine, variable/sandbox/watchdog flags, structured `text`/`json`/`jsonl` output. | `noko run <workflow>` and `noko send <instruction>` become the canonical top-level entrypoints. Conflicting legacy `riela` command shapes or compatibility aliases are removed rather than maintained in parallel. |
| **Bot & Q&A Surface** | `noko-memory`, `noko-observe`, activity journals, permission/question waiting primitives, and `noko-workflow` validation. | The per-machine **Main Bot** (Topic-scoped Drones + `DroneOutputRef` direct Q&A delivery) supersedes the legacy `riela` split between flat multi-bot records and a separate `Ask` assistant (`noko-ask`) wherever they overlap. |
| **Distributed Execution & Remotes** | `noko-ai-agents` subscription usage reporting, `noko-sandbox` (`D22`/`D24`), and `noko-runner`. | The Tailcat + Yamux + JSON-RPC 2.0 **Node Bot** mesh and unidirectional Main-to-Sub delegation supersede legacy `riela` HTTP polling workers (`/distributed/v1/worker`), paired-remote GraphQL forwarding, and `riela` `rp1.` wire interop whenever they conflict. |
| **Persistence & Schemas** | `noko-sqlitex` / `noko-store`, `noko-fsafe`, `noko-redact`. | Native `noko` tables (`topics`, `drones`, `bot_session_epochs`, `drone_outputs`) are designed cleanly without `riela` schema migration shims, `$rielaRetain` naming, or `RIELA_*` compatibility constraints. |

### 1.2 Two Primary Entrypoints: `noko run` vs. `noko send`

`noko` separates **deterministic direct execution** from **delegated orchestration**:

| Command | Target | Primary Use Case |
|---------|--------|------------------|
| `noko run <workflow> [flags]` | Executes a specific workflow definition directly. | Workflow development, CI/automation, debugging, and deterministic runs where the caller explicitly chooses the workflow. |
| `noko send <instruction> [flags]` | Sends a natural-language instruction or question to the machine's **Main Bot**. | Everyday interactive work: the Main Bot resolves the **Topic**, locates or generates an appropriate workflow, places it on a local or remote node, spawns a **Drone**, monitors it, and delivers results back to the user. |

### 1.3 Entity Hierarchy and Three-Bot Separation

*(Terminology note: "Bot" and "Drone" draw their mental model from Martha Wells' *The Murderbot Diaries* — autonomous, persona-driven Bots supervising lightweight, scoped Drones over a live feed.)*

Every `noko` control-plane machine separates **orchestration**, **knowledge/research**, and **machine-to-machine mesh communication** into three distinct Bot roles:

1. **Main Bot (`OrchestratorBot`, Human-Facing — 1 active per control-plane machine)**:
   - Realized as a long-lived **workflow instance** (dogfooding `noko`'s workflow runtime rather than hard-coding orchestration logic).
   - Maintains a configurable **Persona** and a **single logical session** backed by `noko-memory`.
   - **Never performs heavy execution directly** (coding, building, web research, or deep Q&A). Its job is task orchestration, `monja`-style hierarchical kanban task tracking, workflow selection/generation, placement, Drone supervision, and user escalation.
   - Hands off questions and research requests to the **Knowledge / Research Bot**.
   - Organizes all state, memory partitions, tasks, and active Drones by **Topic** (e.g., `topic:noko`).
2. **Knowledge / Research Bot (`KnowledgeBot` / `ResearchBot`, Human-Facing — 1 active per control-plane machine)**:
   - Dedicated knowledge manager and research lead. Takes conversational initiative (主導権) whenever the user asks a question or requests investigation (either handed off from the Main Bot or invoked directly).
   - Performs RAG over **`kaiba`-model knowledge** (notes, ontology tags, tantivy + personalized PageRank graph expansion) and **`monja`-model hierarchical tasks**, and spawns read-only **Research Drones** when deeper codebase/web investigation is required.
   - Archives raw research chat transcripts into `kaiba`'s **`chat-log` category** and distills/organizes findings into structured **knowledge categories**.
3. **Node Bot (`MeshBot` / `SubBot`, Machine-to-Machine — 1 active per node)**:
   - Built directly on the epoch-fenced **Representative Bot** protocol in [design-distributed-tailcat-p2p.md](design-distributed-tailcat-p2p.md).
   - Never interacts with humans directly.
   - Advertises machine load, active Drone count, AI agent subscription quota headroom, installed toolchains, and local workflow catalog digests to peer nodes, and executes delegated Drones received from an authorized Main Node.
4. **Topic (`topic:<slug>`)**:
   - First-class organizational unit representing a git repository (`topic:noko`), a project (`topic:q4-launch`), or a general domain (`topic:general`), mapped onto the top-level hierarchy of the `monja`-style work-item tree.
   - Scopes memory (`topic-<id>`), default workspace paths, sandbox policies (`D24`), and delegation eligibility.
5. **Drone (Child-Bot)**:
   - An isolated workflow execution spawned by the Main Bot (execution Drones) or Knowledge Bot (read-only research Drones) under a specific `Topic` (locally or on a delegated Sub-Node).
   - Paired 1:1 with an asynchronous background monitor (`DroneMonitorTask`).

```mermaid
flowchart TD
    USER["User (CLI: noko send / noko research / GPUI: noko-app)"]

    subgraph MAIN_NODE["Main Node (e.g. macOS Laptop)"]
        MB["Main Bot (Orchestrator Workflow + Persona + Memory)"]
        KB["Knowledge / Research Bot (RAG + Research + Distillation)"]
        MONJA["Task Store (monja Hierarchical Kanban Tree)"]
        KAIBA["Knowledge Store (kaiba Notes + Ontology + chat-log + tantivy/Graph)"]
        T1["Topic: topic:noko (Git Repo)"]
        D_RES["Research Drone (Read-Only)"]
        M1["Async DroneMonitorTask"]
        M2["Async DroneMonitorTask (Remote Watch)"]
        NB_MAIN["Main NodeBot (Tailcat + Yamux)"]
    end

    subgraph SUB_NODE["Sub Node (e.g. Linux Build Box)"]
        NB_SUB["Sub NodeBot (Tailcat + Yamux)"]
        D2["Delegated Drone (rust-dev workflow)"]
        M2_SUB["Local D18 Stall Watchdog"]
    end

    USER -- "noko send (tasks / questions)" --> MB
    USER <-- "Direct chat OR click embedded portal card" --> KB
    MB -- "Handoff Q&A + embed portal card" --> KB
    MB --> MONJA
    MB --> T1
    KB <--> KAIBA
    KB --> MONJA
    KB --> D_RES
    D_RES --- M1
    M1 -- "Progress / Escalation" --> KB
    MB -- "Delegate (Unidirectional)" --> NB_MAIN
    NB_MAIN <== "Tailcat + Yamux + JSON-RPC 2.0" ==> NB_SUB
    NB_SUB --> D2
    D2 --- M2_SUB
    M2_SUB -- "Progress / Escalation / Result" --> NB_SUB
    M2 --- NB_MAIN
    M2 -- "Timeout / Disconnect / Escalation" --> MB
    D2 -. "Artifact / Direct Result Stream" .-> USER
```

---

## 2. Architectural Improvements Over the Initial Concept

The following design refinements resolve subtle scaling, security, and operational edge cases in the initial concept:

| # | Area | Initial Concept | Architectural Improvement |
|---|------|-----------------|---------------------------|
| 1 | **Bot Cardinality vs. Topics** | 1 Bot per machine, and also managed per Topic. | Keep **1 Main Bot per control-plane machine** (single conversational identity and persona) while partitioning its memory, active Drone registry, policies, and GUI tree by **`Topic`**. Avoids fracturing user conversation across dozens of bots while preserving clean project isolation. |
| 2 | **Context Bloat & Prompt Injection** | Drone collects answer and pastes it through the Bot without the Bot needing to see it. | Formalize a **Zero-Context-Bloat Direct Delivery (`DroneOutputRef`)** contract. Drones write full user-facing payloads to durable storage/streams; the UI/CLI renders them directly into the user's thread. The Main Bot receives only a tiny metadata receipt (`<= 256` bytes summary + `result_ref`), preventing both LLM context exhaustion and indirect prompt injection from untrusted Drone content into the privileged Main Bot. |
| 3 | **Single-Session Continuity** | Bot runs in 1 session and carries memory via `noko-memory`. | Model the Bot as a **Single Logical Session** backed by **Rolling Context Epochs** (`BotSessionEpoch`). When context approaches token thresholds or the host restarts, `noko-memory` persists a compacted handover snapshot + active Drone table and seamlessly starts a fresh backend epoch without breaking user history. |
| 4 | **Dynamic Workflow Generation Safety** | Bot searches existing workflows or generates a new one on demand. | Classify generated workflows into **Read-Only** (auto-executable inside a strict read-only `noko-sandbox`) vs. **Mutating/Privileged** (must pass `noko-workflow` static validation, `D24` sandbox binary policy, and a configurable user approval gate before running, with optional promotion to the persistent registry). |
| 5 | **Per-Drone Monitoring Overhead** | Background monitor process per Drone. | Implement each monitor as a lightweight async **Tokio `DroneMonitorTask`** inside a structured `JoinSet` (not a separate OS process), unified directly with the **D18 Node Stall Watchdog** (`design-node-stall-recovery.md`), plus alert coalescing/debouncing so mass failures (e.g., network drop or rate limit) do not flood the user. |
| 6 | **Remote Git / Workspace Sync** | Delegate heavy Rust compile workflows to another machine. | Define explicit **Topic Workspace Sync Strategies** (`GitRemoteRef`, `GitBundleDelta`, `PreSyncedCheckout` with shared `SCCACHE_DIR`/`CARGO_HOME`) so Sub-Nodes receive the exact target commit or local uncommitted diff and return patches/commits cleanly. |
| 7 | **Portable Workflow Shipping Security** | Ship workflow + parameters to Sub-Node; optionally install tools. | Ship content-addressed SHA-256 workflow bundles over Yamux `artifact` streams. Sub-Nodes accept bundles **only** from their trusted Main `TailcatPeerId`, validate against local `noko-workflow` + `D24` sandbox ceilings, and restrict tool setup to pre-provisioned environments or opt-in declarative `mise`/container setup (never arbitrary remote shell scripts). |
| 8 | **AI Subscription Quota Privacy** | Nodes share remaining AI subscription quotas. | Each node uses its own locally provisioned AI credentials (`noko-ai-agents` `subscription-usage` / `read_rate_limits`) and advertises **only normalized quota headroom** (remaining ratio, reset window, rate-limit state) — never raw API keys or auth tokens. |
| 9 | **Unidirectional Delegation Guard** | Delegation flows Main -> Sub only. | Enforce `max_hops = 1` and role-based RPC gating (`NodeRole::Main` vs. `NodeRole::Sub`) at the protocol layer so Sub-Nodes can never delegate back to Main or chain-delegate to other nodes. |

---

## 3. CLI Interface Design

### 3.1 Direct Execution (`noko run`)

`noko run` is the canonical top-level entrypoint for direct workflow execution, reusing the underlying `noko-runner` execution flags (`--variables`, sandbox/container options, D18 stall recovery overrides):

```bash
# Direct workflow execution (local development / CI / explicit runs)
noko run <workflow> [--variables <json|@file>] [--working-dir <dir>] [--output text|json|jsonl]
```

### 3.2 Bot-Mediated Execution (`noko send`)

`noko send` submits an instruction or question to the local machine's Main Bot:

```bash
# Send an instruction (topic auto-inferred from git repo / cwd, or explicitly specified)
noko send "Run full cargo nextest and fix any clippy warnings" --topic noko

# Ask a question via Main Bot (auto-handed off to Knowledge / Research Bot)
noko send "Which crates depend on noko-httpx?" --topic noko

# Invoke Knowledge / Research Bot directly (bypasses Main Bot)
noko research "How does noko-httpx enforce SSRF protection?" --topic noko
noko research "Summarize our recent architecture decisions on D25" --topic noko

# Fire-and-forget asynchronous dispatch (returns drone_id immediately; monitor in GUI or CLI)
noko send "Refactor the parser module and run benchmarks" --topic noko --detach

# Force execution locality or target node override
noko send "Run release build" --topic noko --node linux-build-01
noko send "Quick grep check" --topic noko --local
```

Key flags for `noko send`:

| Flag | Behavior |
|------|----------|
| `--topic <slug>` | Explicitly targets `topic:<slug>`. If omitted, inferred from `--working-dir` git root or resolved by Main Bot memory (defaulting to `topic:general`). |
| `--detach` | Returns `{ bot_id, topic, drone_id, placement_node }` immediately without blocking on Drone completion. |
| `--local` / `--node <node-id>` | Overrides placement scheduler to run locally or pin to a specific eligible Sub-Node (fails closed if ineligible). |
| `--workflow <id>` | Optional hint to prefer a specific registered workflow while still running under Bot/Topic/Drone supervision. |
| `--after <drone-id>` | Repeat up to eight times to authorize same-Topic previous outputs for read-only use by the new Drone. |
| `--output text\|json\|jsonl` | In `text` mode, streams direct Drone output (`DroneOutputRef`) cleanly to stdout; in `jsonl` mode, emits structured Bot routing, Drone progress, escalation, and final output frames. |

### 3.3 Management Commands (`noko topic`, `noko drone`, `noko mesh`)

The store CLI uses `noko board`; `noko task` remains the Work Runtime command (AMB-02 ratified). These management and store surfaces ship in the Phase 7 extension waves.

```bash
# Research threads
noko research show <thread> [--output text|json]
noko research close <thread>
noko research promote <thread> --title <title>

# Topic management
noko topic list
noko topic create <slug> --repo <path> [--allow-delegate-tag rust-dev]
noko topic show <slug>
noko topic set-policy <slug> [policy flags]

# Drone inspection and interaction
noko drone list [--topic <slug>] [--status running|waiting|failed]
noko drone status <drone-id> [--follow] [--export-workflow <dir>]
noko drone approve <proposal-id> [--reject]
noko drone answer <drone-id> --request <req-id> [--option <id> | --text <reply>]
noko drone cancel <drone-id>

# Multi-node mesh status and delegation rules
noko mesh init --env-id <id> --role main|sub [--listen <tailnet-ip:port>] --tailscale-socket <abs-path> [--reset]
noko mesh peer add <env-id> --peer-id <stable-id> --role main|sub [--addr <ip:port>]
noko mesh peer remove <env-id>
noko mesh peer list [--output text|json]
noko mesh serve
noko mesh nodes [--output text|json]
noko mesh telemetry [<node-id>] [--output text|json]
noko mesh delegate-policy set <node-id> --allow-tags rust-dev,heavy-compile
noko mesh delegate-policy show <node-id>

# Unified Rust-native search across kaiba knowledge & monja tasks (usable by humans, Bots, and Drones)
noko search <query> [--scope all|knowledge|tasks] [--topic <slug>] [--class <tag-class>] [--jev-filter] [--jev-threshold 0.65] [--limit <n>] [--output json|text]
noko knowledge search|show|add|list ...
noko board list|show|create|move|locate|unlocate|status|comment|promote|link|view ...
```

---

## 4. Main Bot Architecture

### 4.1 Bot as a Workflow Instance with Persona and 3-Tier Memory

The Main Bot runs as a managed **orchestrator workflow instance** (`noko/main-bot`) rather than ad-hoc hardcoded control loops:

- **Persona Configuration** (`~/.noko/bot/persona.toml`):
  - `name`, `system_prompt` / tone instructions, `default_vendor` / `default_model` (lightweight fast model suitable for routing).
  - `auto_generate_readonly: bool` (default `true`): allow immediate execution of generated read-only Drones.
  - `require_approval_for_generated_mutations: bool` (default `true`): require user confirmation before running a newly generated workflow with write/command/network-mutation capabilities.
  - `escalation_channels`: CLI, GPUI `NeedsYou` lane, OS notification, or configured chat bridge (`noko-events`).
- **3-Tier Memory Continuity (`noko-memory`)**:
  1. **Global Bot Memory (`bot-main`)**: User preferences, Persona directives, cross-topic conventions, node preferences.
  2. **Topic Memory (`topic-<slug>`)**: Repository architecture notes, recurring workflow bindings, past decisions, and Topic-specific constraints.
  3. **Rolling Session Epoch Snapshot (`BotSessionEpoch`)**: Because the Bot operates as one continuous logical session across many instructions, when the active backend session reaches its context budget (e.g., 75% of model window) or restarts, `noko-memory` writes a structured handover digest (recent decisions + active Drone summary table) and rotates to `epoch + 1` transparently.

### 4.2 Routing Flow: Search, Load-or-Generate, and Direct Delivery

```mermaid
sequenceDiagram
    participant U as User (CLI / GPUI)
    participant MB as Main Bot (1 Logical Session)
    participant REG as Workflow Registry & Mesh Catalog
    participant DR as Drone (Local or Sub-Node)
    participant MON as Async DroneMonitorTask

    U->>MB: noko send "Check failing tests in noko"
    MB->>MB: Resolve Topic (topic:noko) & Load Topic Memory
    MB->>REG: Search workflows (tags, description, local + mesh)
    alt Matching registered workflow found
        REG-->>MB: WorkflowRef (e.g. rust-test-triage)
    else No match found
        MB->>MB: Generate draft workflow.json
        MB->>MB: Static validate (noko-workflow + D24 sandbox policy)
        opt Mutating workflow & approval required
            MB->>U: Request approval (preview workflow + sandbox bounds)
            U-->>MB: Approved
        end
    end
    MB->>DR: Spawn Drone (placement: local or eligible Sub-Node)
    MB->>MON: Spawn async DroneMonitorTask (JoinSet)
    loop While Drone Active
        DR-->>MON: Step progress / D18 heartbeat / events
        opt Timeout, StallExhausted, or User Question
            MON->>MB: DroneEscalationEvent
            MB->>U: Notify user & request answer
            U-->>MB: User reply / decision
            MB->>DR: Forward answer to Drone
        end
    end
    DR->>DR: Persist full output -> DroneOutputRef
    DR-->>U: Stream / render DroneOutputRef directly (Bot does NOT ingest full payload)
    DR-->>MB: Compact Receipt { drone_id, status, summary <= 256B, output_ref }
    MB->>MB: Update Topic Memory & close DroneMonitorTask
```

### 4.3 Zero-Context-Bloat Direct Delivery Contract (`DroneOutputRef`)

To guarantee that the Main Bot never wastes tokens or risks indirect prompt injection reading untrusted Drone responses:

```rust
// Strictly typed receipt delivered to Main Bot context (zero untrusted free text)
pub struct DroneCompletionReceipt {
    pub drone_id: DroneId,
    pub topic: TopicId,
    pub status: DroneTerminalStatus,
    pub exit_code: Option<i32>,
    pub steps_completed: u32,
    pub artifact_count: u32,
    pub output_ref: DroneOutputRef, // opaque handle; authorized by (caller, topic) on read
}
```

- **CLI (`noko send`)**: Subscribes to `output_ref` (authorized against caller and Topic scope) and streams the Drone's Markdown/text/JSON payload directly to stdout.
- **GPUI (`noko-app`)**: Renders the `output_ref` card inline in the Bot's conversation timeline under the Drone's Topic badge, clearly attributed to the Drone (`via drone #104 · rust-test-triage`).
- **Strict Bot Context Isolation**: Only the strictly typed `DroneCompletionReceipt` (zero untrusted free-text summary, never the raw `output_ref` body) enters the Main Bot's LLM conversation history. If the user asks to summarize or follow up on a Drone artifact, the Main Bot routes `previous_output_refs` to an isolated **Knowledge / Research Bot** or follow-up **Drone** — never ingesting untrusted output into the privileged Main Bot prompt.
- **Resolved-Launch Approval Binding**: Policy and user-approval checks run on the **fully resolved `LaunchPlan`** (equally covering registered workflows, archetype parameters, and generated workflows), binding any approval to the immutable SHA-256 digest of `(workflow_digest, resolved_params, workspace_snapshot, executor, effective_d24_policy)` so parameter or resolution drift invalidates approval.

### 4.4 Knowledge / Research Bot, `kaiba` Knowledge Model, `monja` Hierarchical Kanban & Embedded Portal UI

#### Native Adoption of `kaiba` and `monja` Data Models

`noko` natively adopts the proven **data models** of `tacogips/kaiba` and `tacogips/monja` as first-class local-first SQLite stores inside `noko`:

1. **Task Store (`monja` Hierarchical Kanban / Unified Work-Item Tree)**:
   - Models Folders / Projects (`Topic`) -> Tasks -> Subtasks in a single Wrike-style unified work-item hierarchy.
   - Supports multi-location placement (a task can appear under multiple topics/views), Kanban Board and List views over any item's children, sequential references, and threaded task comments (convertible into subtasks).
   - Links work items directly to active/completed **Drones** and supporting **`kaiba` knowledge notes**.
2. **Knowledge Store (`kaiba` Ontology-Oriented Note & RAG Model)**:
   - Organizes durable knowledge as Libraries -> Notebooks -> Markdown Notes (first `# ` heading as title) with **ontology-oriented tags and classes** (`topic`, `person`, `event`, `decision`, `chat-log`, domain categories), tag hierarchies, explicit **provenance** (`human`, `ai`, `system`), note-to-note links, and content-addressed attachments.
   - **Persistent Pure-Rust Search Engine (`tantivy` + CJK bigram analyzer) + Agentic Search + Optional Jev Filter/Reranker**:
     1. **Stage 1 — Local Candidate Recall (`tantivy` + CJK bigram analyzer)**: Because both `kaiba` and `monja` are ported natively into Rust, `noko` uses an embedded **`tantivy` + CJK bigram analyzer** (in-crate CJK bigram tokenization behind a Tokenizer seam; lindera deferred to P7-D4 pending an approved vendored dictionary; tantivy is the sole text index (AMB-14)) search engine, persisting index segments on disk via `MmapDirectory` (`~/.noko/search-index/`, `0700`, with an incremental SQLite sync watermark so restarts open instantaneously with zero re-indexing; SQLite remains the source of truth for delta catch-up or schema-upgrade rebuilds) — fused with ontology tag/class filtering and personalized PageRank graph expansion (`note-retrieval-fusion`).
        Topicless documents have no topic facet and cannot satisfy the topic authorization clause, so topic-scoped retrieval never returns them. LocalOwner access requires the explicit topicless scope defined by P7-E18/E26.
     2. **Stage 2 — Optional Jev Relevance Filter & Reranker (TypeSafe AI)**: An opt-in `RelevanceFilter` stage (`--jev-filter` / `retrieval.jev.enabled = true`) calls TypeSafe AI's **Jev** classification/decision engine (`Noul` binary relevance probability `[0, 1]` or `Score` rubric over `noko-httpx` with credentials via `kinko` / composition-root `EnvMap`, redacted snippets, bounded candidate cap `<= 50`, and explicit timeout) to discard irrelevant false positives and rerank hits by calibrated utility before passing context to the generative LLM. Offline or when disabled, retrieval runs purely locally on Stage 1.
     3. **Stage 3 — Agentic Search Loop**: `KnowledgeBot` and Research Drones perform bounded multi-step agentic search (issuing `noko search` / `retrieve` calls, following `kaiba` note links and `monja` work-item hierarchies, refining queries, and compressing results via optional Jev filtering) under strict round and byte budgets.
   - **Unified CLI & Tool Access for Bots and Drones**: Search and read/write operations over `kaiba` knowledge and `monja` tasks are exposed both as `noko` CLI commands (`noko search`, `noko knowledge ...`, `noko board ...`) and as structured tools available to `MainBot`, `KnowledgeBot`, and **each Drone** (gated by capability/sandbox policy — read-only Drones receive read-only search/show access; authorized Bots/Drones may create tasks, comments, or distilled notes).
   - **Boundary with `noko-memory`**: `noko-memory` holds short-to-medium-term operational Bot state (Persona directives, rolling `BotSessionEpoch` handover snapshots, active Drone receipts). The `kaiba`-model Knowledge Store holds durable, searchable, category-organized long-term knowledge and archived chat transcripts.

#### Research Handoff, Embedded Portal UI (小窓), and Knowledge Distillation

When a user sends a question or research request to the **Main Bot** (or invokes the **Knowledge / Research Bot** directly via `noko research` / GPUI):

```mermaid
sequenceDiagram
    participant U as User (GPUI / CLI)
    participant MB as Main Bot (Orchestrator)
    participant KB as Knowledge / Research Bot
    participant STORE as kaiba (Knowledge) + monja (Tasks)
    participant DR as Research Drone (Read-Only)

    U->>MB: Question / research request
    MB->>KB: Handoff (topic, query) -> ResearchThreadRef
    MB-->>U: Reply with compact Embedded Portal Card (小窓) bound to ResearchThreadRef
    KB->>STORE: Hybrid RAG (tantivy + CJK bigram analyzer + PageRank over kaiba & monja)
    opt Deeper codebase or web investigation needed
        KB->>DR: Spawn read-only Research Drone
        DR-->>KB: Findings + DroneOutputRef
    end
    KB-->>U: Stream answer into Embedded Portal Card
    U->>KB: Click portal card -> focus Research Bot chat (KB holds initiative)
    U->>KB: Follow-up questions ("Compare option B", "Check crate X")
    KB->>STORE: Archive raw transcript -> kaiba [chat-log] category
    KB->>STORE: Distill & link structured summary -> kaiba [knowledge category]
    opt User decides to act on findings
        KB->>MB: "Create Task & Hand Back" (monja work item + kaiba note link)
    end
```

- **Embedded Portal Card (小窓) in GPUI (`noko-app`)**:
  - Inside the Main Bot's chat timeline, the Main Bot does **not** duplicate the Research Bot's full answer or pull it into its own context. Instead, it renders a compact **Embedded Research Portal Card** bound to `ResearchThreadRef` showing status (`Searching kaiba/monja`, `Running Research Drone #108`, or answer preview).
  - Clicking the card opens/focuses the **Knowledge / Research Bot Chat Pane** (side-by-side split or expandable modal/drawer) directly on that thread, giving the Knowledge Bot full conversational initiative (主導権) for multi-turn follow-ups.
  - A one-click **"Create Task / Hand to Main Bot"** action in the Research Pane creates a `monja` work item linked to the `kaiba` note and routes execution back to the Main Bot.
- **Two-Stage `kaiba` Archival and Distillation**:
  1. **Raw Transcript Archival (`chat-log` category)**: Every Research Bot conversation is automatically saved as a provenance-tagged note in `kaiba`'s `chat-log` category (tagged with `topic:<slug>` and linked to any Research Drone artifacts).
  2. **Category Distillation**: At thread completion (or via periodic upkeep), the Knowledge Bot distills durable findings into the appropriate `kaiba` knowledge categories (updating existing notes or creating linked category notes with backlinks to the raw `chat-log` source), avoiding duplicate noise in RAG retrieval.

---

## 5. Asynchronous Per-Drone Monitoring and Escalation

Each active Drone is paired with a dedicated, lightweight **Tokio `DroneMonitorTask`** owned by the Main Bot's supervisor `JoinSet` (bound to a per-Drone `CancellationToken`).

```mermaid
stateDiagram-v2
    [*] --> Queued: Drone created
    Queued --> Starting: Placed (local or Sub-Node)
    Starting --> Running: First step / backend event
    Running --> Stalled: D18 stall threshold exceeded
    Stalled --> Running: D18 nudge / rerun / handover succeeded
    Stalled --> Failed: D18 recovery exhausted (attempt terminal; escalate to authorize new attempt)
    Running --> WaitingUser: QuestionRequested or PermissionRequested
    WaitingUser --> Running: User answered via Main Bot
    WaitingUser --> Disconnected: Sub-Node heartbeat offline
    Running --> Disconnected: Sub-Node heartbeat offline
    Disconnected --> Running: Sub-Node reconnected & TaskId resumed
    Disconnected --> Failed: Reconnect grace expired or user aborted
    Running --> Completed: Terminal success (DroneOutputRef ready)
    Running --> Failed: Terminal workflow error
    Running --> Cancelling: Operator or Bot cancel requested
    Cancelling --> Cancelled: Teardown confirmed (CancelAck)
```

### Monitor Responsibilities

1. **D18 Stall Watchdog Integration**: Reuses [design-node-stall-recovery.md](design-node-stall-recovery.md) (`nudge` -> `rerun` -> `handover_restart`) inside the Drone's workflow runner before bothering the user.
2. **Escalation Triggers**: Notifies the Main Bot only on actionable states:
   - `QuestionRequested` / `PermissionRequested` (Drone needs human decision).
   - `HardTimeout` / `StallExhausted` (automated recovery failed).
   - `QuotaExhausted` (AI vendor rate limit hit mid-run; offers failover to another node/vendor).
   - `NodeDisconnected` (delegated Sub-Node lost Tailcat heartbeat).
3. **Alert Coalescing (Anti-Storm)**: If multiple Drones emit escalations within a short window (e.g., 5s), the Main Bot batches them into a prioritized summary notification rather than spamming individual alerts.

### Autonomous `monja` Pull-Queue, Read-Only Review Gate, Two-Phase Merge Queue & Declarative Config (`D29`, `serve`-Only)

**Release note (D-P7-BD9-DEFER):** Production autonomous pools are deferred past 1.0. Enabled pools are validated and rejected with `AUTONOMY_NOT_AVAILABLE`; the autonomy library and storage layer remain available for development and testing. A host-enabled pool without any resolved enabled topics does not prevent serve startup.

Rather than forcing users to hand-wire complex multi-agent DAGs, `noko` exposes **`autonomousPool`**, **`monitorInstance` (`D27`)**, and node-level scheduling attributes (`conflictZones`, `maxAttempts`, `maxMergeFailures`) as **declarative configuration blocks** on `workflow.json` (`defaults`, `nodes[]`, `steps[]`) and `TopicConfig` (same 3-boundary validation and inheritance pattern as `D18` `stallRecovery`, active only under `ExecutionMode::Serve`):

- **Execution Profiles & Monotonic Scope-Separated Ceilings**:
  - Presets: `profile: "economy"` (single sequential Drone loop, `maxSlots = 1`, lowest token cost per task) vs. `profile: "throughput"` (ramped multi-Drone pull-queue, read-only reviewer gate, two-phase optimistic merge, proactive worker rotation, periodic + on-drain discovery).
  - **Pool-scoped keys** (`profile`, `maxSlots`, `globalTokenBudget`, `maxCycles`, host-only `reviewGate.enabled`) resolve strictly from `Host ceiling ∩ TopicConfig ∩ RunRequest` (host `.economy` always wins; disabling `reviewGate` is host-only widening). **Task-scoped keys** (`conflictZones`, `maxAttempts`, `maxMergeFailures`) resolve from `Step > Node > Workflow defaults`.
- **1. Event-Driven Zero-LLM Pull-Queue, Per-Provider 429 Ramp, Proactive Rotation & Fenced Leases**:
  - `MainBot` plans and categorizes tasks in `noko-tasks` (`monja`) with `category`/`scope_tags`, `depends_on`, repo-keyed hierarchical path-prefix `conflict_zones` (empty zones on mutating tasks lock the whole repo), `priority` (with aging barrier against starvation of multi-zone tasks), and a **Task-Class Approval Binding** over `(workflow_digest, resolved_params, executor_class, effective_d24_policy, conflict_zones, integration_branch_lineage)`.
  - Pool sizing enforces `active_count < current_slots <= effective_max`, ramps gradually with **per-provider 429 multiplicative decrease + `Retry-After` cooldown** (draining over-limit workers without killing them), retires idle workers promptly, and proactively **rotates workers after `retireAfterTasks` (`>= 1`, default `5`, counting submitted + in-flight tasks)**. Role-based routing (`roleRouting`: `planner`, `reviewer`, `worker`, `discovery`) assigns each role to its optimal ACP harness/model.
  - Event-driven `BEGIN IMMEDIATE` `claim_next_task` (`Claimed -> Dispatched`, compensating release on `Rejected` from §7.3 placement) holds `conflict_zones` across **`InProgress`, `PendingReview`, `ApprovedForMerge`, AND `VerifyingIntegration`**, renews leases on authoritative `agent/heartbeat` (never `drone/progress`), propagates `leased_until` in `drone/delegate`, requires an `OutboxDrainToken` before reaping after wake/reconnect, fences `submitForReview`/review/merge on `(task_id, attempt_epoch)`, and transitions poison-pill tasks to `Blocked` (`NeedsHuman`) on `maxAttempts` / `maxMergeFailures`.
- **2. Independent Read-Only Reviewer Gate (SHA-Bound) & Two-Phase Optimistic Sandboxed Merge Queue**:
  - Mutating Drones NEVER self-merge; on `submitForReview`, the control plane captures immutable `head_sha` (validating untrusted `GitBundleDelta` bundles first) and revokes worker write access before entering `PendingReview`.
  - An independent **read-only Reviewer Drone** (`reviewer_id != author_drone_id`, zero workspace write access, own `ReviewLease` & `pendingReviewSlaMinutes`) inspects `head_sha` for `spec_compliance`, `no_fake_data`, `real_data_source`, and in-zone diff paths, binding `reviewed_sha` on `ApprovedForMerge` (30m SLA escalation ladder: re-queue integrator -> `Blocked` releasing zones).
  - **Phase 1 (`prepareMerge`, parallel-safe outside lock)**: Rebases and runs crate tests inside a dedicated `noko-sandbox` worktree (`core.hooksPath=/dev/null`) against `base_sha`, persisting `(task_id, epoch, base_sha, candidate_sha, patch_id)` in a durable merge-intent row (with crash/cancel `abortMerge` recovery so locks never leak).
  - **Phase 2 (`commitMerge`, inside short durable lock)**: Fast-forwards **`noko/integration/<topic>`** ONLY if `tip == base_sha` and `reviewed_sha` matches (conflict-free rebase with equal `patch_id` allowed; semantic diff returns to `PendingReview`). If `tip != base_sha`, returns **`StaleBase`** (stays `ApprovedForMerge`, charges separate `rebase_retries`, never `merge_failures`).
  - **Post-Merge Full Regression (`VerifyingIntegration`, still holding zones)**: Runs the wider workspace integration suite; pass advances `last_green_sha` and marks `Done` (releasing zones and unlocking dependents); failure marks the integration branch **Red** (blocking claims, merges, and promotion), lands a revert commit under the lock (never `git reset`), and returns the task to `Todo`/`Blocked` with `merge_failures + 1`. Promotion to `main` uses a per-repo lock and fast-forwards only from `last_green_sha` when `main` is not checked out (or on explicit operator action).
- **3. Typed, Approval-Gated, Tip-Aware Periodic + On-Drain Discovery Loop**:
  - Triggers on queue drain (zero `Todo`, `InProgress`, `PendingReview`, `ApprovedForMerge`, `VerifyingIntegration` AND zero outstanding `Proposed` discovery items) and/or periodic cadence only when `integration_tip != last_scanned_tip`. If `Todo` is non-empty with zero claimable and zero active items (or stuck review/merge SLA breached), escalates **Stalled Backlog**.
  - Discovery Drones emit strictly typed findings (`test_id`, `spec_ref`, `failure_class`, bounded redacted excerpt) deduplicated across ALL statuses (`Proposed`..`Cancelled`); control plane creates discovered tasks as **`Proposed` (`approved = false`, `origin = Discovery`)**, promoted only via operator `approveProposed` (assigning `conflict_zones` + approval class) in `NeedsYouQueue` or explicit Topic opt-in. Persisted `cycles_used` and global `token_budget` + kill switch cap all roles.

### Workflow-Instance Supervision, Intervention & Handover Restart for Bots and Drones (`D27`, `serve`-Only)

Because `Main Bot`, `Knowledge Bot`, and Drones all execute as `noko` workflow instances under `noko serve`, instance-level supervision applies uniformly across **both Bots and Drones** in **`serve` mode only** (direct `noko run` executions NEVER spawn Monitor Workflow Instances and rely solely on built-in `D18` node stall recovery) and prevents mid-flight triage from concentrating on the single `Main Bot` LLM session:

- **Execution Mode Gate**: Active **only** when running under `noko serve` (`ExecutionMode::Serve`). Direct CLI runs (`ExecutionMode::DirectRun` / `noko run`) unconditionally reject or skip monitor-instance attachment.
- **Lifecycle Loop**: On top of the mandatory zero-LLM Rust baseline (`DroneMonitorTask` / Bot Daemon Watchdog), a heavy or long-running `serve`-managed workflow instance may attach an opt-in **Monitor Workflow Instance** that:
  1. Periodically inspects the target workflow instance's status and progress on a **configurable check interval** (default `15m` / `900s`).
  2. **Intervenes** on anomalies or stalls by sending a corrective message to the target's management/control session.
  3. **Restarts with Handover** if intervention fails or `D18` recovery is exhausted: cancels and drains the stalled instance, then launches a replacement workflow instance seeded with a bounded, `noko-redact`-sanitized handover bundle (stalled session context + workflow execution logs + checkpoint/workspace state, or `BotSessionEpoch` snapshot for Bots).
  4. **Auto-Cleanup & Recreation on Forced Resume**: When the target workflow instance succeeds (or reaches any terminal state), the monitor instance is no longer needed and terminates/is deleted automatically. If a completed workflow session is ever forcibly resumed or continued under `serve`, `noko` simply creates and attaches a fresh monitor instance.
- **Ephemeral, Side-Effect-Free Design**:
  - A Monitor Workflow Instance owns **zero authoritative state** and has **no workspace or external write side effects** (read-only access to target status/logs; limited to idempotent control-plane actions `intervene`, `handover_restart`, and `escalate`).
  - Supervision counters (`intervention_count`, `instance_restart_count`, `monitor_epoch`) are persisted on the **target workflow's durable record**, so deleting and recreating a monitor instance at any time is safe and preserves restart limits.
- **Mandatory Safety Invariants**:
  1. **`serve`-Only Gate**: Monitor workflow instances are never attached under `noko run`.
  2. **Layered above `D18` (No Watchdog Races)**: `D18` handles fast node-level stalls (`nudge` -> node `HandoverRestart`) inside the runner first; instance-level supervision runs on the coarser cadence (e.g., `15m`) or on `StallExhausted`/workflow-level hangs.
  3. **Confirmed Teardown & Single-Writer Fence**: The stalled instance MUST be cancelled and drained (or confirmed via remote `CancelAck` + epoch fence) before launching the replacement instance so old and new instances cannot mutate shared workspaces or state concurrently.
  4. **Finite Supervision Root & Bounded Restarts**: Monitor workflow instances are marked `system-supervisor` (non-monitored), instance restarts are capped (`max_instance_restarts`) before escalating to the operator/parent, and root supervision of `Main Bot` terminates in the deterministic non-LLM Rust daemon/control plane.
  5. **Prompt-Injection Isolation**: Any monitor workflow inspecting raw Drone logs or outputs is treated as untrusted-data-exposed and MUST obey the `DroneOutputRef` firewall, emitting only strictly typed receipts/escalations to `Main Bot`.

---

## 6. Topic Management and GPUI Observability (`noko-app`)

The Topic domain is part of orchestration. The GPUI views in §6.2 are a separate desktop-project design and carry no Noko implementation or verification dependency.

### 6.1 Topic Domain Model

Every Topic is stored in `noko-store` (`topics` table) and bound to a dedicated `noko-memory` namespace:

| Field | Description |
|-------|-------------|
| `topic_id` | Canonical slug (`topic:noko`, `topic:blog`, `topic:general`). |
| `kind` | `GitRepo { root_path, default_remote, sync_mode } \| Project { root_path? } \| General`. |
| `memory_id` | Bound `noko-memory` partition (`topic-<slug>`). |
| `delegation_policy` | Allowed delegation tags, permitted Sub-Nodes, or `LocalOnly`. |
| `sandbox_policy` | Default `D24` `SandboxPluginBinaryPolicy` ceiling for Drones in this Topic. |
| `preferred_workflows` | Pinned or frequently used workflow IDs for fast lookup. |

### 6.2 Native GPUI Desktop Views (`noko-app`)

Extending [design-gpui-desktop.md](design-gpui-desktop.md), `noko-app` adds a **Bot & Topic Command Center** rendered with 16ms frame-coalesced `HostEvent` streams:

1. **Hierarchical Bot -> Topic -> Drone Tree**:
   - Root node shows the Main Bot (Persona, active Session Epoch, token budget, and overall Mesh health).
   - Second level lists Topics (`topic:noko`, `topic:blog`, etc.) with active/waiting/failed Drone badges.
   - Third level lists Drones under each Topic with execution location (`local` vs. `node:linux-build-01`), elapsed time, and status (`Running`, `WaitingUser`, `Stalled`, `Completed`).
2. **Live Drone Workflow Progress Inspector**:
   - Selecting any Drone displays its live **Workflow DAG / Step Timeline** (completed, active, pending steps), current step elapsed time, D18 Stall Watchdog status, live redacted stdout/ACP activity tail, and direct operator controls (`Answer`, `Approve`, `Pause`, `Cancel`, `Handover`).
   - Completed Drones display their `DroneOutputRef` payload directly in the detail pane.
3. **Node Mesh & Quota Dashboard**:
   - Displays all paired Tailcat nodes (`Main` + `Sub` nodes) with real-time CPU/RAM load, active Drone slots, remaining AI agent subscription quota bars per vendor (`ClaudeCode`, `Codex`, `Gemini`, etc.), and registered delegatable tags/workflows.

---

## 7. Multi-Node Communication and Unidirectional Delegation

### 7.1 Complete Versioned Wire Contract (`mesh/v2`) Over Tailcat + Yamux + JSON-RPC 2.0

Building directly on [design-distributed-tailcat-p2p.md](design-distributed-tailcat-p2p.md) (which provides Tailcat peer authentication, epoch fencing, reserved control-stream budgets, and raw binary Yamux `artifact` streams), the **Node Bot** defines a single versioned `mesh/v2` RPC catalog mapped 1:1 to `TailcatBotMesh.lean`. Legacy symmetric `task/submit` and multi-hop forwarding are disabled in `mesh/v2`; return traffic from a Sub-Node is bound strictly to an accepted `(task_id, known_epoch)` and grants zero execution authority:

| Method | Kind | Stream Class | Allowed Direction (Auth Role) | Purpose & Ownership Contract |
|--------|------|--------------|-------------------------------|------------------------------|
| `agent/hello` | Req -> Resp | `control` | Main <-> Sub | Handshake, `TailcatPeerId <-> EnvId` binding, `mesh/v2` negotiation, monotonic `epoch` fencing, declared `NodeRole`. |
| `agent/heartbeat` | Req -> Resp | `control` | Main <-> Sub | Liveness probe (`seq`) -> ack (`seq`). Offline peers require fresh `agent/hello`. |
| `agent/goodbye` | Notification | `control` | Main <-> Sub | Graceful session teardown. |
| `node/telemetry` | Req/Notify | `control` | Sub -> Main (push) / Main -> Sub (pull) | Normalized load, active Drone slots, AI vendor quota headroom, `delegatableTags`, and `capabilityTags` (`auth:*`, `plugin:*`). |
| `node/workflows.list` | Req -> Resp | `control` | Main -> Sub | Queries locally cached `(workflow_id, content_sha256, tags)` digests. |
| `workflow/bundle.push` | Req -> Resp | `task` + `artifact` | Main -> Sub ONLY | Ships a content-addressed bundle bound to `(session, topic_id, task_id, max_bytes)` over an `artifact` stream. |
| `drone/delegate` | Req -> Resp | `task` | Main -> Sub ONLY | Admits a hop-zero (`hop_count == 0`, `max_hops = 1`) Drone atomically with Sub slot reservation. Returns `Accepted \| DuplicateInFlight \| ReplayTerminal \| Rejected(reason)`. |
| `drone/cancel` | Req -> Resp | `control` | Main -> Sub ONLY | Cancels a queued or running delegated Drone; returns `CancelAck(stopped_at)` **only after** underlying attempt teardown is confirmed. |
| `drone/progress` | Notification | `task` | Sub -> Main (active `task_id`) | Streams step progress and D18 watchdog events to Main's `DroneMonitorTask` (non-authoritative UI/monitor projection). |
| `drone/escalate` | Req -> Resp | `control` | Sub -> Main (active `task_id`) | Proxies `QuestionRequested` or `PermissionRequested` (`request_id`, `attempt_id`) to Main Bot; Sub buffers in durable outbox if Main is asleep. |
| `drone/answer` | Req -> Resp | `control` | Main -> Sub ONLY | Delivers single-resolution user answer/decision bound to `(task_id, attempt_id, request_id, known_epoch)`; buffered in Main outbox on reconnect. |
| `drone/result` | Req -> Resp | `task` + `artifact` | Sub -> Main (active `task_id`) | Delivers typed `DroneCompletionReceipt` + raw binary/text `DroneOutputRef` and optional git patch/bundle artifacts; Sub buffers until Main ACKs. |

**Control-Plane Priority & Latency Bounds**: Beyond reserved `maxControlStreams`, Yamux scheduling enforces strict priority for `control` streams over `data`/`artifact` streams, bounded per-stream send queues, and explicit write/handler deadlines so saturated or stalled `artifact` transfers cannot starve `agent/heartbeat` or `drone/cancel`.

**Runner / Mesh / Supervisor State Mapping & Lost-ACK Fence**:
- **Single Executor Fence (No Duplicate Execution on Lost ACK)**: Before transmitting `drone/delegate`, Main durably persists `(task_id, selected_sub_node, attempt_epoch)`. If the acceptance ACK is lost due to timeout or disconnect, Main MUST NOT spill over to a second Sub-Node; it retries idempotently against the persisted Sub-Node and may reschedule on another node **only after** receiving a confirmed `Rejected(...)` or confirmed teardown `CancelAck` (or an enforceable lease/epoch expiry fence). Sub-Node admission and slot accounting execute atomically.
- **D18 / Mesh / Supervisor Alignment**: While a Drone is active on a Sub-Node, the mesh task stays `.running`; `WaitingUser` and `Disconnected` are supervisor sub-states over an active `.running` task. When D18 exhausts local recovery, the runner terminates that attempt as `Failed { kind: Stalled }`; the supervisor surfaces an escalation to the user to authorize launching a **new** attempt rather than mutating a terminal runner. Terminal states (`Completed`, `Failed`, `Cancelled`) are strictly absorbing.

### 7.2 Node Telemetry and AI Subscription Quota Snapshot

Each node's `NodeBot` periodically (e.g., every 15s + on Drone start/finish) emits a bounded telemetry snapshot:

```json
{
  "nodeId": "linux-build-01",
  "role": "sub",
  "load": {
    "cpuUtilization": 0.22,
    "memoryFreeMib": 24576,
    "diskFreeMib": 180000,
    "activeDrones": 1,
    "maxDrones": 4
  },
  "delegatableTags": ["rust-dev", "heavy-compile", "linux-x64"],
  "toolchains": ["rust:1.100", "mise", "podman"],
  "aiQuotas": [
    { "vendor": "codex", "remainingRatio": 0.84, "rateLimited": false, "resetsAt": "2026-12-01T18:00:00Z" },
    { "vendor": "claudeCode", "remainingRatio": 0.41, "rateLimited": false, "resetsAt": "2026-12-01T20:00:00Z" }
  ],
  "workflowCatalogDigest": "sha256:9f3a..."
}
```

AI quota values are collected locally via `noko-ai-agents`'s existing `subscription-usage` / `read_rate_limits` drivers. Raw tokens or billing credentials never leave the node.

### 7.3 Unidirectional Placement Scheduler (Main -> Sub)

When the Main Bot spawns a Drone, it evaluates placement in two deterministic phases:

1. **Hard Eligibility Filter**:
   - Node heartbeat state is `Online` (not `Suspected` or `Offline`).
   - Node is explicitly authorized in `Topic.delegation_policy` and advertises all required `delegatableTags` (e.g., `rust-dev`).
   - Node satisfies required `toolchains` / container runtime (`D22`) and `D24` sandbox ceiling.
   - Node has available Drone slot (`activeDrones < maxDrones`) and non-exhausted AI subscription quota for the workflow's required vendor(s).
2. **Soft Ranking Score**:
   - Prefer nodes with **lower normalized load** (CPU/RAM/slot pressure).
   - Prefer nodes with **higher remaining AI subscription quota** for the required vendor.
   - Bonus for **warm Topic locality** (node already holds a synced git checkout + warm `SCCACHE_DIR`/`CARGO_HOME` for `topic:noko`).
   - Bonus for **workflow cache hit** (node already has `content_sha256`).
   - If the workflow is lightweight (e.g., quick Q&A or small file read), default to **local** execution to avoid network and sync latency.

### 7.4 Portable Workflow Shipping, Staging Boundary, and Tool Provisioning

Nodes do **not** need identical pre-installed workflow sets, and every staging/setup step executes inside the security boundary:

1. **Authorized, Bounded Bundle Transfer**: Main checks the target Sub-Node's advertised `(workflow_id, content_sha256)`. On cache miss, Main pushes the content-addressed bundle via `workflow/bundle.push` bound to `(authenticated_main_peer, epoch, topic_id, task_id)` with strict byte and disk-space caps.
2. **Confined Extraction & Verification**: Sub-Node extracts into an owner-only `noko-fsafe` staging directory (rejecting symlinks/traversal), verifies the SHA-256 digest before any file is published to the executable cache, validates with `noko-workflow`, and intersects sandbox/plugin requirements with the Sub-Node's local `D24` ceiling (monotonic restriction). Stale-epoch or mismatched-digest transfers are discarded without publishing.
3. **Tool Requirements (Pinned & Confined)**:
   - **Default (Recommended)**: Sub-Nodes are pre-provisioned for their declared `delegatableTags` (e.g., Rust toolchain + `mise` already installed on `linux-build-01`). If a required tool is missing, `drone/delegate` fails closed with `MissingToolchain`.
   - **Declarative Setup**: Deferred to P7-ED4; missing tools or capabilities fail closed.
4. **Workspace Sync Security Boundary**:
   - Dirty-tree diffs sent from Main (`PreSyncedCheckout` / `GitBundleDelta`) include **only tracked, non-gitignored files** (explicitly excluding `.env*`, secret files, and untracked binaries unless explicitly allowlisted by Topic policy), and all remote `git apply` / `git checkout` / `git bundle unbundle` operations run inside `noko-sandbox` with git hooks disabled (`core.hooksPath=/dev/null`).
   - Temporary remote refs (`GitRemoteRef`, `refs/noko/drones/<id>`) require explicit Topic-level remote authorization and are scoped exclusively to the Drone's isolated ref namespace.

### 7.5 Topic Workspace Synchronization for Delegated Drones

For code-modifying or compilation-heavy Topics (such as `topic:noko`), each Topic declares a `sync_mode`:

| Sync Mode | Mechanism | Best For |
|-----------|-----------|----------|
| `PreSyncedCheckout` (opt-in for heavy Rust repos) | Sub-Node maintains a persistent Topic clone/worktree with shared `SCCACHE_DIR` and `CARGO_HOME`. Main sends target commit SHA + optional uncommitted diff patch (`git diff`); Sub-Node applies it in an isolated worktree and returns resulting patch/branch on completion. | Fast incremental `cargo build` / `cargo nextest` on remote build boxes without cold rebuilds. |
| `GitRemoteRef` (deferred P7-ED1) | Main pushes a temporary ref (e.g., `refs/noko/drones/<id>`) to a shared git remote; Sub-Node fetches, executes, and pushes result ref back. | Teams or multi-machine setups already sharing a private git server. |
| `GitBundleDelta` (default) | Main streams a self-contained `git bundle` over Yamux `artifact` stream; Sub-Node unpacks into an ephemeral workspace and streams back a result bundle/patch. | Offline/LAN Tailcat setups without a shared git remote. |

---

## 8. Security and Isolation Invariants

1. **Prompt-Injection Firewall**: Untrusted web/code/tool outputs gathered by Drones stay inside `DroneOutputRef` and never enter the Main Bot's LLM context automatically.
2. **Strict Unidirectional Authority (`max_hops = 1`)**: Only a paired `NodeRole::Main` peer (`TailcatPeerId`) may invoke `drone/delegate` or `workflow/bundle.push` on a `NodeRole::Sub` node. Sub-Nodes reject delegation from other Sub-Nodes and never delegate back to Main.
3. **Sub-Node Local Policy Supremacy (`D24`)**: A delegated Drone's effective sandbox and plugin binary policy is `sub_node_policy ∩ topic_policy ∩ workflow_policy`. A Main Node can never force a Sub-Node to run unconfined or execute a locally denied plugin binary.
4. **Zero Credential Shipping**: AI agent subscriptions and API keys stay local to each node; only redacted quota ratios are shared in `node/telemetry`.
5. **Secret Redaction**: All `DroneCompletionReceipt` summaries, escalation prompts, and `noko-memory` snapshots pass through `noko-redact` before persistence or transmission.
6. **Autonomous Pull-Queue & Discovery Trust Boundary (`D29`)**: Discovery Drones emit strictly typed, redacted findings (never raw scheduling metadata or auto-approved mutating tasks); discovered tasks start `Proposed` (`approved = false`); `conflict_zones` hold across `InProgress`, `PendingReview`, `ApprovedForMerge`, and `VerifyingIntegration` (empty zones default to whole-repo lock); reviewer approval binds immutable `reviewed_sha` with `reviewer_id != author_drone_id`; merge verification runs inside `noko-sandbox` on `noko/integration/<topic>` (promoting only from `last_green_sha` under a per-repo lock); and all task completions/reviews/merges are epoch-fenced on `(task_id, attempt_epoch)`.

---

## 9. Resolved Design Questions

1. **Approval (EXT-02):** All mutating launches require an unrevoked token bound to the exact LaunchDigest; generated mutations always require a human issuer. Read-only launches need no token.
2. **Workspace sync (EXT-03):** GitBundleDelta is the default; PreSyncedCheckout is opt-in. GitRemoteRef is deferred to P7-ED1.
3. **Host and clients (EXT-04):** One locked host per machine uses a local durable inbox; remote multi-client access is deferred to P7-ED2.
4. **Workflow promotion (EXT-05):** Generated workflows remain ephemeral and can be exported with `noko drone status <id> --export-workflow <dir>` for explicit registration.

---

## 10. Architectural Concerns and Design TODOs

The following concerns were identified during architectural review and must be resolved before finalizing the formal specification and implementation plans:

- [x] **Follow-up UX with invisible `DroneOutputRef` (Execution Drones)**: While Q&A/research follow-ups are now handled directly by the **Knowledge / Research Bot** via the Embedded Portal Card (Section 4.4), execution Drones spawned by the Main Bot still hide full payloads from the Main Bot. Design a Drone-to-Drone handoff mechanism (`previous_output_refs: Vec<DroneOutputRef>`) so follow-up execution Drones can read prior Drone artifacts directly without polluting the Main Bot's context.
  Resolution: EXT-06: Up to eight same-Topic references are authorized together and mounted read-only; output bytes never enter Main context.
- [x] **`kaiba` knowledge distillation deduplication and `kaiba`/`monja` native Rust schema alignment**: Define the exact native `noko-store` SQLite schema subset ported from `kaiba` (`note-store.erd.jsonl`: libraries, notebooks, notes, ontology tags, links, tantivy/PageRank index, `chat-log` vs. knowledge categories) and `monja` (unified hierarchical work-item tree, multi-location, kanban views, threaded comments), plus deduplication rules so automatic distillation from `chat-log` into knowledge categories updates existing notes rather than creating noisy duplicates.
  Resolution: EXT-19: Archive on close, then distill with AMB-15 revision guards and an idempotent ledger; stale revisions create a note.
- [x] **Main Bot concurrency bottleneck and laptop sleep/wake SPOF**: A single Main Bot LLM session risks head-of-line blocking urgent `drone answer` / `drone cancel` / status actions behind slow workflow-generation turns, and remote Sub-Nodes lose their escalation target if the Main machine sleeps. Split the Main Bot into a deterministic non-LLM Rust control plane + async LLM routing queue, and define Sub-Node durable outbox buffering (`design-distributed-tailcat-p2p.md`) and offline escalation timeouts.
  Resolution: EXT-07: A deterministic control plane bypasses the bounded routing queue; durable outboxes and timeout/fencing handle disconnection.
- [x] **Dynamic workflow generation latency and brittleness**: Generating a full `workflow.json` DAG from scratch for every unmatched ad-hoc instruction adds latency and validation-retry risk. Specify a 3-tier resolution order: (1) registered workflow match, (2) pre-validated built-in parameterized archetype Drones (`drone/readonly-qa`, `drone/code-task`, `drone/web-research`), and (3) full dynamic DAG generation only for novel multi-stage pipelines.
  Resolution: EXT-08: Resolve registered workflows, validated archetypes, then explicitly enabled generation, with mechanically derived capabilities.
- [x] **Concurrent git mutations within the same Topic**: Multiple mutating Drones running concurrently on the same `GitRepo` Topic (local or remote) can conflict or corrupt uncommitted local files. Require isolated git worktrees and dedicated branches (`noko/drone-<id>`) per mutating Drone, returning reviewable patches/branches (or optional per-Topic single-writer locking).
  Resolution: EXT-09: Mutating Drones use isolated worktrees and branches; a per-repository lock serializes worktree operations.
- [x] **Stale telemetry and burst placement races**: Periodic telemetry (e.g., 15s) lags behind rapid burst dispatches, risking overloading a single Sub-Node or exhausting its AI quota. Add optimistic local slot/quota reservations on the Main Bot (reconciled on ACK/telemetry) and Sub-Node authoritative admission rejection (`Rejected::Overloaded` / `Rejected::QuotaExhausted`) with automatic spillover to the next eligible Sub-Node.
  Resolution: EXT-10: Persist expiring reservations, reject stale telemetry, and spill over only after confirmed rejection or cancellation.
- [x] **Missing non-AI credentials and plugin capabilities on Sub-Nodes**: Delegated workflows may depend on non-AI secrets or plugins (e.g., GitHub auth, private registry tokens, `kinko` secrets, specific `noko-plugin`s) not provisioned on a Sub-Node. Extend `node/telemetry` to advertise capability/auth presence tags (e.g., `auth:github`, `plugin:web`, never secret values) and enforce them in the Placement Scheduler's hard eligibility filter.
  Resolution: EXT-11: Advertise bounded capability-presence tags only and enforce them in placement eligibility.
- [x] **Remove superseded work from the Phase 6–8 schedule**. The [D25 exit gate](../../impl-plans/SCHEDULE.md#d25-scope-and-merge-gate) tracks removal of draft runtime exposure separately.
  Resolution: D25: The schedule tracks superseded scope separately.
- [x] **Complete the delegated Drone control contract**. §7.1 references `drone/answer` without a method entry, and §3.3 exposes cancellation without a delegated cancellation contract. Specify task and epoch binding, duplicate replies, and confirmed teardown before planning mesh acceptance.
  Resolution: EXT-12: Bind answers and cancellation to task, attempt and epoch; resolve answers once and acknowledge cancellation after teardown.

## Phase 7 implementation profile

- **Crates (EXT-26):** `crates/services/noko-bot`, `noko-orchestrator`, and `noko-mesh` are default members. The root composition adapts runner, server and other services through ports; those dependencies do not enter the three crates.
- **Host (EXT-04):** A `bot/host.lock` flock and lease ensure one host. `noko serve` with bots enabled is persistent; foreground send/research may start an ephemeral host. A SQLite inbox uses transactional claims and idempotency keys; detach requires a persistent host.
- **Approval (EXT-02):** Registered mutations may receive policy tokens by default; archetypes require human approval unless explicitly enabled; generated mutations always require human approval. Tokens bind the launch digest and proposals expire after 24 hours.
- **Output durability (EXT-22):** Stage, fsync, hash and rename output before atomically recording output and receipt; issue at most one receipt per Drone attempt. Remote output is verified and committed idempotently before ACK.
- **Deferred to IMPL-11:** P7-ED1 GitRemoteRef, P7-ED2 remote multi-client access, P7-ED3 non-CLI escalation, and P7-ED4 declarative Sub tool setup. P7-D4 defers lindera. Phase 7 uses CLI escalation and pre-provisioned tools.
