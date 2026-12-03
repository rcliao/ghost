# Architecture

Ghost is a persistent memory system for AI agents. Single binary, SQLite-backed, zero server dependencies.

## High-Level Overview

```
┌─────────────────────────────────────────────────┐
│                  Consumers                       │
│  CLI (ghost put/get/search)  │  MCP Server       │
│  Library (memory.go)         │  (stdio transport) │
└──────────────┬───────────────┴──────┬────────────┘
               │                      │
       ┌───────▼───────┐     ┌────────▼────────┐
       │  internal/cli  │     │ internal/mcpserver│
       │  (Cobra cmds)  │     │ (MCP tools)      │
       └───────┬────────┘     └────────┬─────────┘
               │                       │
               └───────────┬───────────┘
                           │
                  ┌────────▼────────┐
                  │  internal/store  │
                  │  Store interface │
                  │  SQLiteStore     │
                  └──┬───────┬───┬──┘
                     │       │   │
          ┌──────────▼┐  ┌──▼──┐ ┌▼──────────────┐
          │  chunker   │  │model│ │  embedding     │
          │ (text→     │  │     │ │ (Ollama/OpenAI)│
          │  chunks)   │  │     │ │                │
          └────────────┘  └─────┘ └────────────────┘
```

## Package Map

| Package | Purpose | Size |
|---------|---------|------|
| `cmd/ghost` | Entrypoint — delegates to `cli.RootCmd.Execute()` | 13 LOC |
| `internal/cli` | Cobra commands for all CLI subcommands | ~3400 LOC |
| `internal/store` | `Store` interface + `SQLiteStore` — CRUD, search, context assembly, edges, reflect lifecycle, freshness, GC, eval | ~13,500 LOC |
| `internal/capture` | LLM-free memory extraction: regex intent classifiers + entity salience → candidates | ~440 LOC |
| `internal/procedure` | Frequent-sequence workflow miner (procedural induction) | ~141 LOC |
| `internal/entity` | Rule-based NER + TF-IDF topic extraction (used by capture, auto-linking, relink) | ~399 LOC |
| `internal/embedding` | Pluggable embeddings (local all-MiniLM / Ollama / OpenAI) + local cross-encoder reranker | ~880 LOC |
| `internal/chunker` | Markdown-aware text splitting (~400 char targets) | 193 LOC |
| `internal/ingest` | Markdown file parser (H2 → sections → memories) | 154 LOC |
| `internal/mcpserver` | MCP server over stdio (11 tools: put, patch, get, search, context, expand, consolidate, curate, reflect, edge, edge_candidates) | ~556 LOC |
| `internal/dash` | Terminal dashboard for inspecting memory state | ~387 LOC |
| `internal/model` | Core data types: `Memory`, `Chunk`, `FileRef` | 69 LOC |
| `memory.go` | Public library API — re-exports from internal packages | ~102 LOC |

## Data Model

### Memory

The core unit. Indexed by `(namespace, key)` with automatic versioning.

```
Memory {
  ID             string      // ULID
  NS             string      // agent namespace (e.g. "agent:pikamini")
  Key            string      // unique within namespace, descriptive
  Content        string      // the actual memory text
  Kind           string      // semantic | episodic | procedural
  Tier           string      // sensory | stm | ltm | dormant (lifecycle stage)
  Pinned         bool        // always loaded in context, exempt from decay
  Priority       string      // low | normal | high | critical
  Importance     float64     // 0.0–1.0 continuous score
  Version        int         // auto-incremented on update
  Supersedes     string      // ID of previous version
  Tags           []string    // categorization; filter in Search, boost in Context (identity, lore, project:ghost, chat:123)
  AccessCount    int         // incremented on every retrieval
  UtilityCount   int         // incremented when directly useful (query-hit, not edge passenger)
  UsedCount      int         // caller-reported actual use (curate --op used); JSON used_count, omitted when 0; not in ranking yet
  Ease           float64     // spaced-repetition decay resistance (1.0 neutral; grows with utility)
  EstTokens      int         // rough token estimate (len/4 + 20)
  TTL/ExpiresAt              // optional expiration
}
```

### Chunk

Text segments (~400 chars) for search indexing. Each memory is split into chunks on store.

### FileRef

Links a memory to a file path with a relationship type (modified, created, deleted, read).

### Edge (DAG)

Weighted, typed associations between memories for graph-based retrieval (spreading activation). Edges are first-class objects with their own lifecycle metadata.

```
Edge {
  FromID         string     // source memory ID
  ToID           string     // target memory ID
  Rel            string     // relates_to | contradicts | depends_on | refines | contains | merged_into | caused_by | prevents | implies
  Weight         float64    // 0.0–1.0, strength of association
  AccessCount    int        // incremented on co-retrieval
  LastAccessedAt *time.Time // for future decay calculation
}
```

Default weights by relation type:
- **Core**: contradicts=0.9, refines=0.8, depends_on=0.7, contains=0.6, relates_to=0.5, merged_into=0.0 (audit trail only)
- **Reasoning**: implies=0.8, caused_by=0.75, prevents=0.7 (for cognitive-memory traversal; not auto-linked, require explicit creation)

**Auto-linking**: On `put`, Ghost computes embedding similarity against existing memories in the same namespace. Memories above the threshold (default 0.85, configurable via `GHOST_EDGE_THRESHOLD`) automatically get `relates_to` edges.

**Re-linking**: When a memory is versioned (new ID), all edges referencing the old ID are updated to point to the new ID.

### Link (legacy)

Semantic relationships between memories: `relates_to`, `contradicts`, `depends_on`, `refines`, `contains`, `merged_into`. Reasoning relations: `caused_by`, `prevents`, `implies` — candidates come from pair rules (see Pair Rules), labels from a caller or `ghost infer-edges` (LLM-assisted, offline). Migrated to `memory_edges` table on startup.

## Storage Layer

### SQLite (pure Go, no CGo)

Uses `modernc.org/sqlite` with WAL mode. Single file at `~/.ghost/memory.db` (configurable via `--db` flag or `$GHOST_DB`).

### Schema

| Table | Purpose |
|-------|---------|
| `memories` | Core records with all metadata columns |
| `chunks` | Text segments with optional embedding vectors |
| `chunks_fts` | FTS5 virtual table for full-text search |
| `memory_edges` | Weighted directed edges for DAG retrieval |
| `memory_links` | Legacy directed edges (migrated to memory_edges) |
| `memory_files` | File path references |
| `reflect_rules` | Condition→action rules for the reflect engine |
| `pair_rules` | Condition→action rules over pair features: `propose` a relation for a caller to decide, or `assert` it (needs measured precision) |
| `rule_events` | Audit trace of every rule firing (features seen, action, edge written) with `reviewed`/`verdict`; disagree removes an asserted edge. Carries a `source` so lifecycle decisions can write it later |

### Migrations

Schema evolution uses `ALTER TABLE ADD COLUMN` with safe defaults — executed on every startup, idempotent. No migration framework; the `migrate()` method in `sqlite.go` handles everything.

FTS5 is kept in sync with chunks via `AFTER INSERT/DELETE/UPDATE` triggers.

## Namespace & Tag Conventions

### Namespaces

Namespaces represent **agent identity** — each namespace is one agent's isolated memory space.

| Namespace | Purpose |
|-----------|---------|
| `agent:<name>` | Per-agent memory space (e.g. `agent:pikamini`, `agent:coder`) |

Memories are isolated by namespace — no cross-namespace visibility.

### Tags (First-Class Filtering)

Tags replace the old namespace hierarchy for categorization. Use tags to classify what a memory is about:

| Tag | Purpose |
|-----|---------|
| `identity` | Core agent persona (name, personality, appearance) |
| `lore` | Background knowledge (relationships, fun facts) |
| `chat:<id>` | Per-conversation context |
| `project:<name>` | Project knowledge |
| `learning` | Accumulated insights |
| `convention` | Coding/writing rules |
| `capability` | What the agent can do |
| `user:<name>` | Per-user preferences |

**In `Context`, tags bias rather than filter.** `ContextParams.Tags` multiplies matching memories' scores (×1.8, the same magnitude as `ForUser`/`ForScope`) and excludes nothing, so a relevant memory that lacks a tag still surfaces. Tagged candidates are pulled in as a second search arm (`tagged_pool` stage) so a tag guarantees pool membership even when the untagged top-50 is crowded. `TagMode: "filter"` (CLI `--tag-mode filter`, MCP `tag_mode`) restores the hard AND filter for callers that mean it. `Search` keeps tags as a filter — it is the low-level API. Changed 2026-09-26 on an agent's own proposal from its recall misses.

### Design Rationale

- **Namespace = agent identity.** One DB can host multiple agents. Each is isolated.
- **Tags = flexible metadata.** Categories are tags, not namespace segments.
- **Pinned = chronic accessibility.** Replaces the old `identity` tier. Based on cognitive science — self-knowledge is chronically accessible LTM, not a separate memory store.
- **No enforced schema.** These are conventions, not constraints.

## Retrieval Pipeline

### Search

Three methods fused via **Reciprocal Rank Fusion** (RRF, k=60):

1. **FTS5** — Full-text search with stop-word filtering and priority/recency scoring
2. **LIKE fallback** — Per-term substring matching across content, keys, and chunks
3. **Vector embeddings** — Cosine similarity via all-MiniLM-L6-v2 (enabled by default, pure Go)

RRF merges ranked results: `score = Σ 1/(60 + rank_i)` across methods.

**Default tier exclusion**: `dormant` and `sensory` tiers are excluded from search results by default. Use `IncludeAll: true` to search all tiers.

**Temporal intent detection**: Queries containing time-related keywords (yesterday, recent, latest, etc.) trigger temporal-aware ranking — FTS weight drops from 0.5→0.2, recency weight rises from 0.3→0.7, and episodic-kind memories get a +0.3 boost in RRF fusion.

### Context Assembly

Three-phase greedy packing within a token budget:

1. **Phase 1 (Pinned)**: Load all `pinned = true` memories, ordered by importance. Fills up to `budget/3`.
2. **Phase 2 (Search)**: Query-relevant memories scored by composite metric, filterable by tags.
3. **Phase 3 (Edge Expansion)**: Implements spreading activation (Collins & Loftus, 1975). For each seed from Phase 2, follow top-K outgoing edges (sorted by weight). Neighbors enter the candidate pool with propagated scores: `propagated = seed_score × edge_weight × damping`. Memories that appear as both direct hits and edge neighbors get additive boost (capped at `MaxBoostFactor × direct_score`). **`contradicts` edges** bypass the normal cap — contradicting memories get a minimum score of 80% of the seed's score, ensuring conflicts are always surfaced. **Parent boosting**: when a seed is a child of a `contains` parent, the parent is pulled into the candidate pool with at least the child's score — ensuring summaries appear even when the query matches children but not the summary. **Containment suppression**: before packing, children of `contains` parents in the candidate pool are suppressed to avoid redundancy. Final pool is re-sorted and greedy-packed into remaining budget.

**Edge passengers and the `MinScore` floor**: Phase 3 runs before the `MinScore` floor, and typed-edge arrivals are exempt from it, so each edge arrival records which pool members (or pinned memories) propagated to it (`contextCandidate.arrivedFrom`). Immediately after the floor, an edge arrival survives only if at least one of those sources survives: a pinned memory, a direct hit that passed or was rescued by the floor, or, recursively, another surviving edge arrival. A multi-hop chain therefore needs to reach a surviving seed. Reserve-class arrivals (`contradicts`, `depends_on`, `prevents`, reviewed, and PPR force-included contradictions) follow the same rule. They keep their exemption and hoist while their seed is shown, and are dropped with it otherwise, because the reserve exists to qualify something that is in context. Direct hits (including authority-reserved statements) and PPR mass arrivals carry no provenance and are not affected. The count appears as `stages.orphan_edge_dropped`. With no floor set, nothing is dropped. Motivating case: a deploy query returned only "run make migrate first" (via `refines`, score 0.03) after the floor had dropped the staging-deploy memory that pulled it in.

**Personalized-PageRank multi-hop (opt-in, `GHOST_PPR=1`)**: replaces the single-hop Phase-3 with a pure-Go damped random-walk-with-restart over the namespace's edge graph (`internal/store/ppr.go`), seeded from the Phase-2 scores. It reaches 2–3 hops and rewards multi-path convergence (a memory reachable from several seeds accumulates mass) — signal single-hop discards. The `contradicts` force-include and `contains` parent-boosting passes are preserved outside the PPR blend. Off by default so the strong single-hop path can't regress; A/B on the multi-hop eval slice. Substrate is real: ~52% of live edges are entity/topic *bridges*, not similarity echoes (see `TestPPRAblationEdgeProvenance`).

**Edge expansion defaults** (`EdgeExpansionConfig`):

| Parameter | Default | Purpose |
|-----------|---------|---------|
| `Enabled` | `true` | Enable/disable edge expansion |
| `Damping` | `0.3` | Caps propagated score relative to seed |
| `MaxEdgesPerSeed` | `5` | Limits fanout per seed memory |
| `MinEdgeWeight` | `0.1` | Edges below this are not traversed |
| `MaxExpansionTotal` | `50` | Total cap on new candidates from edges |
| `MaxBoostFactor` | `0.5` | Cap on additive boost for direct+edge hits |

These are overridable for experiments via `GHOST_EDGE_DAMPING`, `GHOST_EDGE_MIN_WEIGHT`, `GHOST_EDGE_MAX_PER_SEED`, `GHOST_EDGE_MAX_EXPANSION` and `GHOST_EDGE_MAX_BOOST`. Two A/B knobs exist for measuring whether edge expansion earns its tokens; both default off, so unset means unchanged behaviour:

- `GHOST_EDGE_EXPANSION=off` (also `0` / `false`) sets `Enabled=false`: no Phase 3 at all, only pinned and direct hits.
- `GHOST_EDGE_MIN_SCORE=<float>` (default `0` = off) drops, after either expansion path (single-hop or PPR) and before packing, candidates that arrived *only* via an edge (`Via=edge`, not a search hit or pinned) whose final score is below the value. Reserve-class arrivals (`contradicts`, `depends_on`, `prevents`, reviewed edges, authority-reserved statements, and PPR's force-included contradictions) are never dropped. The count appears as `stages.edge_min_score_dropped`. Motivation: session-start contexts carried many `contains`-parent passengers at final score 0.00–0.01.

**Composite scoring** (4 additive factors + multiplicative tier modifier):

Additive weights vary by memory kind to match cognitive retrieval patterns:

| Factor | Semantic | Episodic | Procedural |
|--------|----------|----------|------------|
| Relevance | 0.45 | 0.30 | 0.35 |
| Recency | 0.10 | 0.40 | 0.05 |
| Importance | 0.30 | 0.15 | 0.15 |
| Access freq | 0.15 | 0.15 | 0.45 |

The composite score is then multiplied by a **tier modifier** so that tier transitions
have meaningful impact on ranking (not just a small additive boost):

Tier multipliers: ltm=1.0, stm=0.8, dormant=0.15, sensory=0.1

**Per-memory token cap**: `MaxMemoryTokens` (default 400) limits how many tokens any single memory can contribute to the output. Memories exceeding the cap are automatically excerpted, preventing large memories from dominating the budget and leaving room for more diverse results. Set to `-1` to disable.

Memories that don't fully fit the remaining budget get excerpted (truncated with "...") if at least 25 tokens remain.

**Tracing (`via`)**: each memory in a context result (CLI `ghost context` JSON and MCP `ghost_context`) carries a `via` field saying how it entered the context. This explains, for example, why a memory scoring under `--min-score` is still present. It is computed after selection and never affects which memories are chosen, their order, or their scores.

| `via` | Meaning |
|---|---|
| `pinned` | Phase 1 pinned set |
| `search` | Direct Phase-2 hit at/above `MinScore`, or no floor set |
| `rescued` | Direct hit below `MinScore` kept by the relevance-confident rescue (relevance ≥ 0.35 and ≥ 0.8× the query's best relevance) |
| `edge` | Arrived by graph expansion: typed or `relates_to` spreading activation, `contains`-parent boosting from a matching child, or the PPR path |
| `reserved` | Carries the reserve class (`contradicts`, `depends_on`, `prevents`, a reviewed edge, or an authority-reserved statement). It is exempt from the floor and can be hoisted. The label is set even when the 1/3-budget hoist cap was full. The PPR path never marks reserve |
| `parent` | A `contains` parent substituted for 3+ children under budget pressure (`summary_of` lists them) |

Precedence, most specific first: `parent` > `reserved` > `rescued` / `edge` / `search`. A typed-edge arrival below the floor reports `edge` (or `reserved`), because typed edges are exempt from `MinScore`.

## Pair Rules (relationship logic as data)

Typed relations are where ghost's deterministic algorithms are meant to run, and they are not created by the hot path. Pair rules generate them from features, not from cosine neighbours (which are restatements: 0 causal pairs per 100 measured, against 8–12 for rule-generated candidates).

- `NewPairFeatures(a, b, df)` (`internal/store/pair_features.go`) is a pure function over two memories: shared entities with document frequency (date words excluded, whole-entity containment), days apart, token Jaccard, the newer side's cue class (`correction` outranks `causal`), same user/scope, key-prefix match.
- A `PairRule` (`internal/store/pair_rules.go`) is a `PairCond` over those features and a `PairAction`: `propose <rel>` surfaces the pair through `rule_events` for a caller or an out-of-band classifier to decide; `assert <rel>` writes the edge and requires `min_precision >= 0.8` measured on `testdata/pair_rules/fixture.json`. Two system rules are seeded, both `propose caused_by`.
- `RunPairRules` enumerates pairs from an entity index within a frequency band, fires the highest-priority matching rule once per pair, records a `rule_events` row per firing, and is idempotent. Agent self-maintenance keys (`briefing-`, `hb-`, `exchange-`…) are skipped by default.
- `ReviewRuleEvent` records `agree` or `disagree`. Agreeing with a proposal is what writes the edge; disagreeing removes an edge whether a rule asserted it or a reviewer accepted it.
- Retrieval consults the trace in exactly one place: edge expansion reads the set of agreed edges once per `Context` call, and an agreed edge may claim reserved budget even when its relation is accompany-class. Measured on a production snapshot at production settings, sixteen reviewed `caused_by` edges pulled their cause into context 6/16 times against 0/16 unreviewed, with no regressions; the in-repo eval is `TestEvalReviewedEdgeSurvivesTightBudget`. Unreviewed edges get no reservation, so the reserve class stays scarce.
- The store never decides `caused_by` / `prevents` / `implies` itself. `ghost infer-edges --provider jev|anthropic|claude` is the out-of-band classifier; `cmd/pairproto` is the kept verification harness (`--from-rules` runs the shipped path).

Design: `docs/research/pair-rules-design.md`.

## Reflect System

Rule-based lifecycle management. No LLM calls — purely deterministic.

Each rule has a **condition** (AND-joined fields) and an **action**:

Pinned memories (`pinned = true`) are exempt from all lifecycle rules — they skip rule evaluation entirely.

**Spaced-repetition ease (decay resistance).** Each memory carries an `ease` factor derived from proven usefulness: `ease = 1 + 0.2 × utility_count`, capped at 4.0 (utility 0 → ease 1.0, neutral). Reflect recomputes and persists it each cycle. The stale-LTM demotion threshold scales by ease, so a memory that proved useful N times survives idle stretches proportionally longer before demotion to `dormant` — durable preferences stay searchable across quiet periods, while never-useful memories decay on the normal 7-day schedule. Low-utility memories (ease ≈ 1.0) and the low-utility prune rule are unaffected.

**Utility signals.** Two counters, stored separately so neither drowns the other out:

- `utility_count` — retrieval-time credit: a memory that is a direct hit for a context query (not an edge-expansion passenger) gets +1 in `strengthenCoRetrievedEdges`. Feeds ease, the utility ratio, and the low-utility prune rule.
- `used_count` — caller-reported actual use: `ghost curate --op used` / `ghost_curate op=used`, sent when an agent was observed actually using an injected memory (e.g. by the ghost-lens Claude Code mod). +1 in place on the latest live version — no new version, no importance/tier/content change, no access/recency touch — and allowed on pinned and locked memories. Not carried to a new version (same as `utility_count`); round-trips through export/import. **Not yet used in ranking or lifecycle**; an A/B will decide how it feeds scoring.

| Built-in Rule | Condition | Action |
|---------------|-----------|--------|
| `sys-promote-sensory` | sensory, >1h old, >1 access | PROMOTE to STM |
| `sys-decay-sensory` | sensory, >4h old | DELETE |
| `sys-decay-unaccessed` | STM, >48h old, <10 accesses | DECAY importance ×0.95 (min 0.1) |
| `sys-promote-to-ltm` | STM, >72h old, >50 accesses | PROMOTE to LTM |
| `sys-demote-stale-ltm` | LTM, >168h since last access (scaled by ease), <2 accesses | DEMOTE to dormant |
| `sys-prune-low-utility` | >20 accesses, utility ratio <0.05 | DEMOTE to dormant |
| `sys-merge-similar` | STM, embedding similarity >0.9 | LINK (create `relates_to` edges, non-destructive) |
| `sys-dedup-all` | Any tier, embedding similarity >0.92 | DEDUP (archive duplicates to dormant, keep canonical) |

Rules are evaluated in two passes:
1. **Per-memory pass** — evaluated in priority order (first-match-wins). Sensory rules run at higher priority to quickly promote attended memories or discard unattended ones.
2. **Similarity pass** — rules with `cond_similarity_gt` run pairwise embedding comparison. Default strategy is `link_only` (non-destructive): creates `relates_to` edges between similar memories without deleting any content. The reflect response includes `linked_clusters` showing which groups were linked. The agent can then use `ghost clusters` to discover all clusters and `ghost consolidate` to create summaries when ready. Legacy `keep_highest_importance` strategy (destructive merge) is still available for custom rules.

Custom rules can be added via `ghost rule set`.

**Stored rules follow the code.** Rules live in the `reflect_rules` table, and Reflect reads them from there. On every open, built-ins are seeded (`INSERT OR IGNORE`) and then each built-in row still owned by the seeder (`created_by='system'`) is rewritten to its current definition in `builtinRules` (`reconcileBuiltinRules`). Rules written through `ghost rule set` / `RuleSet` are stamped with their author (`user` by default) and are never rewritten, so a hand-tuned built-in survives. Before this, a store kept the defaults it was created with forever: in October 2026 two live stores were still running March rows, one of which demoted every LTM memory seven days after creation.

### Consolidation Workflow (LCM-like Lossless Compaction)

When similar memories accumulate, the agent-driven consolidation flow is:

```
1. ghost reflect          → links similar memories, returns linked_clusters
2. ghost clusters -n ...  → shows all connected groups of similar memories
3. agent reviews clusters → decides which to consolidate, writes summary text
4. ghost consolidate      → creates summary parent with contains edges; the summary carries provenance — explicit `source_*` params win, else when every attributed source names one `source_user` → `observed` about that person, otherwise `self` (never an empty kind)
5. ghost context          → returns summary, suppresses children (parent boosting)
```

All original memories are preserved — summaries are derived views. This follows the LCM (Lossless Context Management) pattern: compaction creates materialized summaries while originals remain searchable.

### Edge Lifecycle

Edges have their own lifecycle managed alongside memory nodes:

- **Co-retrieval strengthening** (Hebbian learning — "fire together, wire together"): When two connected memories appear together in a `ghost_context` response, their shared edge is strengthened: `weight += 0.05 × (1 - weight)` (diminishing returns approaching 1.0), `access_count++`, `last_accessed_at` updated.
- **Auto-linking on put**: When a memory is stored, Ghost computes embedding similarity against existing memories in the same namespace. Memories above the threshold (default 0.85, configurable via `GHOST_EDGE_THRESHOLD`) automatically get `relates_to` edges with weight = similarity score.
- **Edge re-linking**: When a memory is versioned (new ID supersedes old), all edges referencing the old ID are updated to point to the new ID within the same transaction.
- **Edge decay**: During reflect, edges not accessed in 30+ days with <3 accesses have their weight multiplied by 0.9.
- **Edge pruning**: Edges with weight < 0.05 are automatically deleted during reflect.
- **Backfill (`ghost reflect --relink`)**: On demand, runs the multi-signal linker over a namespace — creating `relates_to` edges when memories share high cosine similarity, named entities, OR distinctive topics (TF-IDF). Unlike the hot-path auto-linker (cosine-only, embedder-required), this works even with no embeddings and rescues the isolated-island problem on an existing store. Idempotent (`INSERT OR IGNORE`); O(n²), a maintenance operation.

## MCP Server

Exposes 11 tools over stdio transport using `github.com/modelcontextprotocol/go-sdk`:
- `ghost_put` — Store/update a memory (auto-links similar via edges)
- `ghost_patch` — Edit a memory by applying a unified diff to its current content (preferred over `ghost_put` for edits — only touched lines change, and writes are guarded by context verification + compare-and-swap)
- `ghost_get` — Retrieve a specific memory by namespace and key
- `ghost_search` — Full-text search with ranking
- `ghost_context` — Budget-aware context assembly with edge expansion (includes `compaction_suggested` signal; supports `min_score` / `min_spread` noise filters)
- `ghost_expand` — List consolidation nodes (no key) or drill into a summary to get its children (with key)
- `ghost_consolidate` — Create a summary memory with contains edges to source memories in one operation
- `ghost_curate` — Instance-level lifecycle actions on individual memories (promote, demote, boost, diminish, archive, delete, pin, unpin, used)
- `ghost_edge` — Create, remove, or list weighted edges between memories for DAG-based retrieval
- `ghost_reflect` — Run lifecycle rules across all memories (promote, decay, prune, merge similar, edge decay)
- `ghost_edge_candidates` — Return `relates_to` pairs that do not yet have a typed reasoning edge, so the calling agent (itself an LLM) can classify them and commit edges via `ghost_edge`. Ghost does zero LLM work — the hot path AND this hygiene path stay LLM-free. For fully-automated batch inference without an agent in the loop, use the `ghost infer-edges` CLI instead, which does spawn an LLM.

Started via `ghost mcp-serve` subcommand. **Default namespace:** at start the server reads `$GHOST_NS`, then `$GHOST_AGENT_NS`; when one is set, every tool whose `ns` is otherwise required (put, get, patch, curate, edge, expand, consolidate, edge_candidates) fills an omitted `ns` from it and drops `ns` from that tool's schema `required` list. A set-but-invalid value fails server start. Tools where an empty `ns` already means "all namespaces" (`ghost_search`, `ghost_context`, `ghost_reflect`) are deliberately not defaulted, so existing cross-namespace calls keep their scope. See [Claude Code Setup](quickstart-claude-code.md) or [Integration Guide](integration-guide.md) for usage patterns.

### Automated Memory via Hooks

Claude Code hooks can automate memory capture without relying on the agent remembering to call `ghost_put`. Capture is **two-tier**:

- **Mechanical tier (LLM-free, default)** — `hooks/ghost-stop-heuristic.sh` pipes the user's own prompts to `ghost capture`, which extracts candidates with deterministic heuristics only: rule-based entity salience (`internal/entity`) plus regex intent classifiers (preference / correction / decision / gotcha / procedural / fact) in `internal/capture`. Each candidate gets an inferred kind, a mechanical importance score, and a descriptive key (cut to ≤60 bytes on a rune boundary), then flows through the normal `Put` dedup path. **Key-collision guard:** derived keys are generic and recur across unrelated facts, so before each Put `ghost capture` reads the key's live head (via a History read, which does not count as an access). If the head's content differs (case/whitespace-insensitive), the candidate is written under the first suffix (`key-a`..`key-z`, then `key-27`...) that is free or already holds the same content. Same-content restatements still version in place. Explicit `ghost put` / `ghost_put` keep plain versioning. No API key required; runs offline and instantly.
- **LLM tier (optional, higher fidelity)** — `hooks/ghost-stop.sh` and `hooks/ghost-precompact.sh` pipe the transcript to `claude -p` for extraction, then store via `ghost put`. The LLM can also emit candidates in `ghost capture`'s JSON shape and commit them via `ghost capture --json`, so both tiers converge on one write path. Zero latency cost (async).

The two tiers dedup against each other, so they can run together — mechanical always-on, LLM as an upgrade.

**Why the tiers read different inputs.** The mechanical tier reads a prompt buffer that `hooks/ghost-user-prompt.sh` appends `.prompt` to on every UserPromptSubmit — not the session transcript. A Claude Code transcript labels far more than user speech as `type: "user"`: harness control messages (`<task-notification>`, slash-command caveat/stdout wrappers), hook-injected context, skill bodies, and tool results all arrive that way. Salience scoring cannot tell those from prose, so transcript-fed mechanical capture stored schema fragments and skill documentation as memories, which retrieval then served back into every session. Successive pattern-strip guards did not hold — junk regenerated under new keys. Reading the prompt buffer removes that class of input by construction. The LLM tier still reads the full transcript, where a model can distinguish synthesis from noise.

See the [hooks section](quickstart-claude-code.md#2-add-hooks) in the Claude Code Setup guide.

## Library API

`memory.go` at the package root provides a public Go API by re-exporting internal types:

```go
import memory "github.com/rcliao/ghost"

store, _ := memory.NewSQLiteStore("path/to/db")
store.Put(ctx, memory.PutParams{NS: "project:x", Key: "fact", Content: "..."})
results, _ := store.Search(ctx, memory.SearchParams{Query: "something"})
```

The public `Store` interface is a subset of the internal one — core CRUD, search, context, reflect, and GC.

## CLI Commands

| Command | Description |
|---------|-------------|
| `put` | Store or update a memory |
| `patch` | Apply a unified diff to a memory's content (context-verified + compare-and-swap) |
| `capture` | Extract + store memories from raw text using deterministic heuristics (no LLM). Also ingests LLM-produced candidates via `--json` |
| `mine-procedures` | Induce recurring workflows from usage sequences (stdin) into procedural memories by frequency (no LLM) |
| `get` | Retrieve by namespace + key |
| `list` | List memories (filterable by ns, kind, tags) |
| `rm` | Soft-delete (or hard-delete) |
| `search` | Full-text search |
| `context` | Assemble relevant memories within token budget |
| `peek` | Lightweight index of memory state |
| `history` | Full version history of a key |
| `edge` | Create, remove, or list weighted edges between memories |
| `consolidate` | Create a summary memory with `contains` edges to source memories |
| `clusters` | Discover groups of similar memories connected by edges |
| `link` | Create/remove semantic relationships (legacy) |
| `files` | Manage file references |
| `tags` | List, rename, or remove tags |
| `ns` | Namespace operations (list, rm) |
| `source` | Manage source-identity aliases (declared equivalence of `source_user` spellings) |
| `reflect` | Run lifecycle rules |
| `rules` | Pair rules: `list`, `pairs` (run, `--dry-run`), `events` (`--unreviewed`), `review <id> --verdict agree\|disagree` |
| `infer-edges` | Out-of-band LLM classification of reasoning edges; `--provider claude\|anthropic\|jev` |
| `gc` | Garbage collect expired/stale memories; `--purge-deleted <age|all>` hard-removes soft-deleted rows + orphaned chunks; `--vacuum` reclaims disk |
| `stats` | Database statistics |
| `export` / `import` | JSON export/import |
| `ingest` | Parse markdown files into memories |
| `mcp` | Start MCP server on stdio |

## Dependencies

| Dependency | Purpose |
|------------|---------|
| `modernc.org/sqlite` | Pure Go SQLite (no CGo) |
| `github.com/spf13/cobra` | CLI framework |
| `github.com/oklog/ulid/v2` | Time-sortable unique IDs |
| `github.com/modelcontextprotocol/go-sdk` | MCP server protocol |
| `github.com/knights-analytics/hugot` | Local sentence embeddings (all-MiniLM-L6-v2 via GoMLX, pure Go) |

## Key Design Decisions

1. **No LLM calls inside the library.** Ghost is a storage and retrieval layer. Intelligence lives in the calling agent.

2. **Namespace over kind.** The 3-kind taxonomy classifies _what type_ of knowledge. Namespaces organize _who_ or _what project_ it belongs to.

3. **Explicit over implicit.** Importance, utility, and tier transitions are set by the caller or by deterministic rules — never silently inferred.

4. **Budget-aware retrieval.** Context assembly respects token budgets with greedy packing and excerpting.

5. **Backwards compatible storage.** Schema changes use `ALTER TABLE ADD COLUMN` with safe defaults. Existing data always remains readable.

## Embedding Providers

Ghost supports pluggable embedding providers via `GHOST_EMBED_PROVIDER`:

| Provider | Value | Description |
|----------|-------|-------------|
| **Local** (default) | `local` or unset | all-MiniLM-L6-v2 via hugot/GoMLX. Pure Go, no CGo. Model (~86MB) downloaded on first use to `~/.ghost/models/`. ~80ms per embedding. |
| Ollama | `ollama` | Local Ollama instance. Configurable model via `GHOST_EMBED_MODEL`. |
| OpenAI | `openai` | OpenAI-compatible API. Requires `OPENAI_API_KEY`. |
| Disabled | `none` | No vector embeddings. Search uses FTS5 + LIKE only. |

## DB Path Resolution

Priority order:
1. `--db` flag
2. `$GHOST_DB` env var
3. `$AGENT_MEMORY_DB` (legacy fallback)
4. `~/.ghost/memory.db`
