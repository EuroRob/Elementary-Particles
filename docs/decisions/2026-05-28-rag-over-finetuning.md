---
type: Note
state: organized
ep_tier: research
ep_particle: research-01
belongs_to: "[[RESEARCH_BRAIN_ARCHITECTURE]]"
related_to:
  - "[[ELEMENTARY_PARTICLES_ERM]]"
  - "[[UNIFIED_RELATIONSHIP_MODEL]]"
decision_date: "2026-05-28"
updated: "2026-11-21"
status: active
---

# ADR: RAG + Graph Memory over Fine-Tuning

**Date:** 2026-05-28  
**Status:** Active  
**Tier:** research | **Particle:** research-01  

## Context

When building the Research Brain, a question arose: should the LLM be
fine-tuned on the research corpus, or should a RAG + external memory
architecture be used instead?

## Decision

**RAG + graph memory** — do not fine-tune initially.

## Reasoning

| Concern | Fine-Tuning | RAG + Graph |
|---------|------------|-------------|
| Newly released papers | ✗ Stale after training cutoff | ✓ Updated nightly |
| Source citations | ✗ Model hallucinates sources | ✓ Grounded in retrieved docs |
| Cost to update | ✗ Full retraining run | ✓ Ingest pipeline re-runs |
| Auditability | ✗ Opaque | ✓ Citations visible in response |
| Infrastructure | ✗ GPU + training pipeline needed | ✓ Runs on existing gpu-01 |

The base Qwen model already contains extensive world knowledge from pretraining.
What it *cannot* know is: papers published after its cutoff, our personal
research corpus, niche domain annotations, or evolving citation relationships.
RAG with Neo4j citation traversal closes all of those gaps.

## When Fine-Tuning Would Make Sense (Future Phase 3)

- Domain-specific *tone* or formatting (e.g. structured literature review style)
- Custom ontology extraction tasks
- Specialized entity/claim extraction with a private schema

Fine-tuning is deferred until Phase 3 of the Research Brain roadmap.

## Consequences

- Qdrant + Neo4j + Elasticsearch are required infrastructure (not optional)
- MemPalace session memory bridges the gap between RAG (static retrieval) and
  conversational continuity
- Research quality is bounded by ingestion coverage and embedding model quality;
  `nomic-embed-text` was chosen for its 768-dim quality/speed balance

## Update 2026-11-21: what was actually built, and Particle Search

The decision stands: retrieval and external memory, no fine-tuning. The
architecture under "Consequences" did not happen as written. This section
records what runs today and where it goes next. The text above is left as
decided.

### What runs today

| Planned (2026-05-28) | Built |
|---|---|
| Qdrant for vectors | **pgvector** in the `research_brain` database on pg-01 (`scripts/research_brain/`, `docs/CLIMATE_RESEARCH_BRAIN.md`). Qdrant exists only in the podcast stack. |
| Elasticsearch for text | **Postgres full-text search** in the same database. es-01/es-02 serve News Intelligence and Diskover, not the Research Brain. |
| Neo4j citation traversal | Not built for the Research Brain. Relations are Postgres tables. The only Neo4j is OSemSearch's own document-entity graph (Neo4j 3.5 on VM 106). |
| Qwen base model | `gpu01-primary` = Ministral 3 14B Instruct at 16K context, through LiteLLM. |
| `nomic-embed-text`, 768 dimensions | Unchanged, at 2,048 tokens context. |
| MemPalace session memory | Designed (`docs/Research_Brain_MemPalace.md`), not built. |

One rule was added in practice and has proven itself: **the model extracts
and maps claims, code judges them.** Verdicts come from `methods.py`
(AR(1)-corrected OLS, Theil-Sen, Mann-Kendall, percentiles against ERA5), and
the model never sees a source's name or perspective. The 14B model misreads
tables, so numbers in answers come from code too (`ask.py`'s numbers guard).

### Next: Particle Search as the retrieval layer

OSemSearch (VM 106) already holds what the original design wanted from
Elasticsearch and Neo4j: Solr full-text search over about 680,000 documents
(news, RSS, research feeds, 25,000 Calibre ebook files), spaCy entity tagging,
and an entity graph. It is now maintained as **Particle Search**
(git.home.example.org/owner/Particle-Search, plan in `docs/PROJECT_PLAN.md` there).
The direction:

1. The Research Brain retrieves documents from Particle Search instead of a
   separate store; every answer cites an indexed document.
2. Vector search moves into Solr when Particle Search upgrades Solr (plan step
   B4): one engine for keyword and meaning search. pgvector stays for the
   Research Brain's own tables until that works.
3. A read-only MCP server gives DOMO and the Concierge access, with citations.
4. Code judges, the model writes: unchanged.
5. The claims ledger gains forward-looking claims (projections) with a check
   date, scored by code when the date comes.
6. Retrieval quality is measured: a fixed set of questions with known source
   documents, scored before and after every change.
7. Fine-tuning stays deferred. The claims ledger is building the labeled data
   a later extraction model would need, which is the Phase 3 case above.
