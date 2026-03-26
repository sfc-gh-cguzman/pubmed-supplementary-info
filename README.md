# PubMed Aortic Studies - Supplementary Content Pipeline

Augmented PubMed research agent that combines 72M+ PubMed Open Access articles with AI-processed supplementary materials (figures, PDFs) from 94 curated aortic studies. Built on Snowflake using Cortex AI functions, Cortex Search, and Cortex Agents.

## Architecture

```
                         ┌──────────────────────────────────────┐
                         │         CORTEX AGENT                 │
                         │    AORTIC_RESEARCH_AGENT             │
                         ├──────────────┬───────────────────────┤
                         │ pubmed_      │ aortic_               │
                         │ general_     │ supplementary_        │
                         │ search       │ search                │
                         └──────┬───────┴───────────┬───────────┘
                                │                   │
                    ┌───────────▼──────┐  ┌─────────▼────────────────┐
                    │ CKE Marketplace  │  │ AORTIC_SUPPLEMENTARY_    │
                    │ 72M articles     │  │ SEARCH_SVC               │
                    │ arctic-embed     │  │ 352 chunks, 1hr refresh  │
                    └──────────────────┘  └─────────┬────────────────┘
                                                    │
                          ┌─────────────────────────▼──────────────────┐
                          │         AORTIC_SUPPLEMENTARY_DOCS          │
                          │     AI-processed chunks with citations     │
                          └──────┬──────────────┬──────────────┬───────┘
                                 │              │              │
                          AI_COMPLETE    AI_PARSE_DOC    AI_PARSE_DOC
                          pixtral-large  LAYOUT mode     LAYOUT mode
                          340 JPGs       8 PDFs          4 TIFs
                                 │              │              │
                          ┌──────▼──────────────▼──────────────▼───────┐
                          │      @SUPPLEMENTARY_FILES stage            │
                          │      352 files (directory enabled)         │
                          └────────────────────┬───────────────────────┘
                                               │
                          ┌────────────────────▼───────────────────────┐
                          │    DOWNLOAD_SUPPLEMENTARY_FILES_SP         │
                          │    HTTP download from PMC S3               │
                          │    ETAG + MD5 change detection             │
                          └────────────────────────────────────────────┘
```

## Prerequisites

- Snowflake account (Enterprise or higher)
- `PUBMED_BIOMEDICAL_RESEARCH_CORPUS` Marketplace listing (CKE share with 72M articles)
- `ALLOW_ALL_EAI` external access integration (HTTP access to PMC S3)
- Warehouse: `COMPUTE_WH`

## Quick start

### 1. Initial setup

Run DDLs in order:

```sql
-- ddl/01_database_and_schema.sql
-- ddl/02_tables.sql
-- ddl/03_stage.sql
```

Seed the curated study list:

```sql
INSERT INTO EW_AIT_PUBMED_DB.PUBMED.AORTIC_STUDIES
SELECT DISTINCT PMCID FROM SFSE_PUBMED_DB.PUBMED.AORTIC_STUDIES;
```

Create stored procedures:

```sql
-- stored_procedures/01_download_supplementary_files_sp.sql
-- stored_procedures/02_process_supplementary_content_sp.sql
```

### 2. Run the pipeline

```sql
USE DATABASE EW_AIT_PUBMED_DB;
USE SCHEMA PUBMED;

-- Phase 1: Download files from PMC Open Access S3 (pass 0 for all, or N to limit)
CALL DOWNLOAD_SUPPLEMENTARY_FILES_SP(0);

-- Phase 2: AI-process files into searchable chunks
CALL PROCESS_SUPPLEMENTARY_CONTENT_SP();
```

### 3. Create search and agent

```sql
-- ddl/04_cortex_search_service.sql
-- ddl/05_cortex_agent.sql
```

### 4. Schedule (optional)

```sql
-- ddl/06_tasks.sql
-- DAG runs daily at 6am PT: DOWNLOAD_TASK → PROCESS_TASK
```

## Pipeline phases

| Phase | Stored procedure | What it does |
|-------|-----------------|--------------|
| 1 - Download | `DOWNLOAD_SUPPLEMENTARY_FILES_SP(N)` | Fetches PMC S3 metadata JSON per PMCID, downloads images/PDFs to `@SUPPLEMENTARY_FILES`, bulk MERGEs metadata, refreshes stage |
| 2 - AI Process | `PROCESS_SUPPLEMENTARY_CONTENT_SP()` | Diffs against ingest log, runs `AI_COMPLETE(pixtral-large)` on images and `AI_PARSE_DOCUMENT(LAYOUT)` on PDFs/TIFs in parallel via `collect_nowait()`, MERGEs ingest log |

Both phases are incremental and idempotent. Re-running skips already-processed files unless the MD5 hash changed.

## Database objects

All objects live in `EW_AIT_PUBMED_DB.PUBMED`.

| Object | Type | Purpose |
|--------|------|---------|
| `AORTIC_STUDIES` | Table (94 rows) | Curated PMCID list |
| `AORTIC_SUPPLEMENTARY_FILES_META` | Table (352 rows) | Download metadata with MD5, ETAG, source URLs |
| `AORTIC_SUPPLEMENTARY_DOCS` | Table (352 rows) | AI-processed content chunks (change tracking ON) |
| `AORTIC_SUPPLEMENTARY_INGEST_LOG` | Table (352 rows) | Incremental processing log |
| `@SUPPLEMENTARY_FILES` | Stage | Internal stage with directory enabled |
| `AORTIC_SUPPLEMENTARY_SEARCH_SVC` | Cortex Search | arctic-embed-m-v1.5, 1hr incremental refresh |
| `AORTIC_RESEARCH_AGENT` | Cortex Agent | Dual cortex_search tools (72M general + 352 supplementary) |

## Incremental change detection

| Level | Key | Behavior |
|-------|-----|----------|
| Download | `(PMCID, FILENAME, MD5_HASH)` | Skips if file+hash already in `FILES_META` |
| AI Processing | `(PMCID, SOURCE_FILE, MD5_HASH)` | Skips if already in `INGEST_LOG`; deletes stale chunks on hash change |
| Search Index | Change tracking on `DOCS` | Cortex Search auto-refreshes within 1hr |

## Using the agent

Access via Snowsight: **AI & ML > Snowflake Intelligence > AORTIC_RESEARCH_AGENT**

Example questions:

- "What supplementary tables compare Q-wave vs non-Q-wave MI in aortic stenosis?"
- "Show me figures related to TAVR mortality risk and the IMPACT score"
- "What are the latest treatment guidelines for bicuspid aortic valve disease?"
- "Summarize the evidence on premature mortality from aortic stenosis, including any supplementary cost data"

## File structure

```
pubmed-supplementary-info/
├── README.md
├── documentation.md                                  # Detailed technical documentation
├── architecture.drawio                               # Architecture diagram (draw.io)
├── ddl/
│   ├── 01_database_and_schema.sql
│   ├── 02_tables.sql
│   ├── 03_stage.sql
│   ├── 04_cortex_search_service.sql
│   ├── 05_cortex_agent.sql
│   └── 06_tasks.sql
├── stored_procedures/
│   ├── 01_download_supplementary_files_sp.sql        # Phase 1: HTTP download
│   └── 02_process_supplementary_content_sp.sql       # Phase 2: AI processing
└── scripts/
    └── run_pipeline.sql                              # Full execution + verification queries
```
