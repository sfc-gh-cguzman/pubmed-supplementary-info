# PubMed Aortic Studies Supplementary Content Pipeline

An augmented PubMed research agent that combines 72M+ PubMed Open Access articles with AI-processed supplementary materials (figures, PDFs) from 94 curated aortic studies. Built entirely on Snowflake using Cortex AI functions, Cortex Search, and Cortex Agents.

## Architecture

```
┌─────────────────────────────────────────────────────────────────────┐
│                        CORTEX AGENT                                 │
│              AORTIC_RESEARCH_AGENT                                  │
│                                                                     │
│  ┌───────────────────────┐    ┌──────────────────────────────────┐  │
│  │  pubmed_general_search│    │  aortic_supplementary_search     │  │
│  │  (cortex_search)      │    │  (cortex_search)                 │  │
│  └──────────┬────────────┘    └───────────────┬──────────────────┘  │
└─────────────┼─────────────────────────────────┼─────────────────────┘
              │                                 │
              ▼                                 ▼
┌─────────────────────────┐    ┌──────────────────────────────────────┐
│  CKE Marketplace Share  │    │  AORTIC_SUPPLEMENTARY_SEARCH_SVC     │
│  PUBMED_OA_CKE_SEARCH   │    │  352 chunks, arctic-embed            │
│  _SERVICE                │    │  incremental refresh (1hr)           │
│  72M articles            │    │  change tracking on source table     │
│  arctic-embed            │    └───────────────┬──────────────────────┘
└─────────────────────────┘                     │
                                                ▼
                               ┌──────────────────────────────────────┐
                               │  AORTIC_SUPPLEMENTARY_DOCS           │
                               │  AI-processed chunks with citations  │
                               └───────────────┬──────────────────────┘
                                                │
                          ┌─────────────────────┼─────────────────────┐
                          │                     │                     │
                          ▼                     ▼                     ▼
                   ┌──────────────┐   ┌──────────────┐   ┌──────────────────┐
                   │ AI_COMPLETE  │   │AI_PARSE_DOC  │   │ AI_PARSE_DOC     │
                   │ pixtral-large│   │ LAYOUT mode  │   │ LAYOUT mode      │
                   │ 340 JPGs     │   │ 8 PDFs       │   │ 4 TIFs           │
                   └──────┬───────┘   └──────┬───────┘   └────────┬─────────┘
                          │                  │                     │
                          └──────────────────┼─────────────────────┘
                                             │
                               ┌─────────────┴────────────────────────┐
                               │  @SUPPLEMENTARY_FILES stage          │
                               │  352 files (directory enabled)       │
                               └───────────────┬──────────────────────┘
                                                │
                               ┌────────────────┴─────────────────────┐
                               │  DOWNLOAD_SUPPLEMENTARY_FILES_SP     │
                               │  Phase 1: HTTP download from PMC S3  │
                               │  ETAG + MD5 change detection         │
                               │  + ALTER STAGE REFRESH                │
                               └──────────────────────────────────────┘
```

## Database Objects

All objects live in `EW_AIT_PUBMED_DB.PUBMED`.

### Tables

| Table | Rows | Purpose |
|-------|------|---------|
| `AORTIC_STUDIES` | 94 | Curated list of aortic study PMCIDs |
| `AORTIC_SUPPLEMENTARY_FILES_META` | 352 | Download metadata: one row per staged file with MD5, ETAG, SOURCE_URL |
| `AORTIC_SUPPLEMENTARY_DOCS` | 352 | AI-processed content chunks fed to Cortex Search (change tracking ON) |
| `AORTIC_SUPPLEMENTARY_INGEST_LOG` | 352 | Incremental processing log for ETAG/MD5 change detection |

### Stage

| Stage | Files | Purpose |
|-------|-------|---------|
| `@SUPPLEMENTARY_FILES` | 352 | Internal stage with directory enabled. Holds downloaded images + PDFs |

### Stored Procedures

| Procedure | Phase | Purpose |
|-----------|-------|---------|
| `DOWNLOAD_SUPPLEMENTARY_FILES_SP(INTEGER)` | 1 | Download files from PMC S3 to stage. Pass 0 for all, or N to limit |
| `PROCESS_SUPPLEMENTARY_CONTENT_SP()` | 2 | AI-process files into searchable chunks with async parallel execution |

### Cortex Search Service

| Service | Rows | Embedding | Refresh |
|---------|------|-----------|---------|
| `AORTIC_SUPPLEMENTARY_SEARCH_SVC` | 352 | snowflake-arctic-embed-m-v1.5 (auto) | Incremental, 1hr target lag |

### Cortex Agent

| Agent | Tools | Purpose |
|-------|-------|---------|
| `AORTIC_RESEARCH_AGENT` | 2x cortex_search | Dual-search research assistant |

## Pipeline Phases

### Phase 1: Download (`DOWNLOAD_SUPPLEMENTARY_FILES_SP`)

1. Reads PMCIDs from `AORTIC_STUDIES`
2. Fetches article metadata JSON from PMC Open Access S3: `https://pmc-oa-opendata.s3.amazonaws.com/{PMCID}.{version}/{PMCID}.{version}.json`
3. Extracts `media_urls` (images + PDFs) with `?md5=` params for change detection
4. Looks up ETAG, ARTICLE_URL, ARTICLE_CITATION from CKE view (`PUBMED_BIOMEDICAL_RESEARCH_CORPUS.OA_COMM.PUBMED_OA_VW`)
5. Downloads files via HTTP to `@SUPPLEMENTARY_FILES/{PMCID}/{filename}`
6. Collects all metadata into a Snowpark DataFrame, writes as temp table, single MERGE into `FILES_META`
7. Refreshes the stage directory (`ALTER STAGE REFRESH`) so `TO_FILE()` can see new files

**Incremental behavior:** Skips files where `(PMCID, FILENAME, MD5_HASH)` already exists in `FILES_META`.

### Phase 2: AI Processing (`PROCESS_SUPPLEMENTARY_CONTENT_SP`)

1. Diffs `FILES_META` against `INGEST_LOG` on `(PMCID, SOURCE_FILE, MD5_HASH)` to find new/changed files
2. Deletes stale chunks from `DOCS` for changed files
3. Fires two async parallel queries via `collect_nowait()`:
   - **Images (JPG/PNG):** `AI_COMPLETE('pixtral-large', prompt, TO_FILE(@stage, path))` — multimodal LLM describes each figure
   - **PDFs + TIFs:** `AI_PARSE_DOCUMENT(TO_FILE(@stage, path), {'mode': 'LAYOUT', 'extract_images': true})` — extracts markdown text
4. Waits for both jobs to complete via `job.result()`
5. Single MERGE into `INGEST_LOG` with chunk counts, ETAG, MD5

**Incremental behavior:** Only processes files not yet in `INGEST_LOG` or whose `MD5_HASH` changed.

### Cortex Search Service

- Source query reads from `AORTIC_SUPPLEMENTARY_DOCS` (change tracking enabled)
- Automatically embeds `CHUNK` column with `snowflake-arctic-embed-m-v1.5`
- Incremental refresh with 1-hour target lag
- Attributes: `PMCID`, `SOURCE_TYPE`, `ARTICLE_URL`, `ARTICLE_CITATION`, `SOURCE_URL`

### Cortex Agent

Dual `cortex_search` tools:

| Tool | Service | id_column | title_column | Description |
|------|---------|-----------|--------------|-------------|
| `pubmed_general_search` | CKE (72M articles) | `ARTICLE_URL` | `ACCESSIONID` | General biomedical queries |
| `aortic_supplementary_search` | Custom (352 chunks) | `ARTICLE_URL` | `PMCID` | Supplementary figures, PDFs, tables |

The agent routes questions based on topic and always cites `ARTICLE_URL` (parent paper) and `SOURCE_URL` (direct link to the figure/PDF on PMC S3).

## Incremental Refresh

The pipeline supports incremental runs. Re-running the same two CALLs will only process new/changed content:

```sql
-- Phase 1: Download new/changed files (includes stage refresh)
CALL DOWNLOAD_SUPPLEMENTARY_FILES_SP(0);

-- Phase 2: AI-process new/changed files
CALL PROCESS_SUPPLEMENTARY_CONTENT_SP();
```

Change detection works at two levels:

| Level | Detection Method | What It Compares |
|-------|-----------------|------------------|
| Download (Phase 1) | `(PMCID, FILENAME, MD5_HASH)` in `FILES_META` | Skips if file+hash already downloaded |
| AI Processing (Phase 2) | `(PMCID, SOURCE_FILE, MD5_HASH)` in `INGEST_LOG` | Skips if file+hash already processed; deletes stale chunks for changed files |
| Search Index | Change tracking on `DOCS` table | Cortex Search auto-refreshes within 1hr |

## File Breakdown

Current dataset (94 PMCIDs, 84 with supplementary media):

| Type | Count | AI Function |
|------|-------|-------------|
| JPG images | 340 | `AI_COMPLETE('pixtral-large', ...)` via `TO_FILE()` |
| TIF images | 4 | `AI_PARSE_DOCUMENT(... , {'mode': 'LAYOUT'})` |
| PDFs | 8 | `AI_PARSE_DOCUMENT(... , {'mode': 'LAYOUT', 'extract_images': true})` |

Note: `AI_COMPLETE` with `pixtral-large` does not support TIF files. TIFs are processed via `AI_PARSE_DOCUMENT` instead.

## External Dependencies

| Dependency | Purpose |
|------------|---------|
| `PUBMED_BIOMEDICAL_RESEARCH_CORPUS` (Marketplace) | CKE share with 72M PubMed articles + Cortex Search Service |
| `ALLOW_ALL_EAI` (External Access Integration) | HTTP access for Phase 1 SP to download from PMC S3 |
| PMC Open Access S3 bucket | Public, no auth: `https://pmc-oa-opendata.s3.amazonaws.com/` |

## File Structure

```
pubmed-supplementary-info/
├── documentation.md                                    # This file
├── ddl/
│   ├── 01_database_and_schema.sql                     # CREATE DATABASE/SCHEMA
│   ├── 02_tables.sql                                  # All table DDLs
│   ├── 03_stage.sql                                   # Internal stage
│   ├── 04_cortex_search_service.sql                   # Search service definition
│   └── 05_cortex_agent.sql                            # Agent spec with dual tools
├── stored_procedures/
│   ├── 01_download_supplementary_files_sp.sql         # Phase 1: HTTP download
│   └── 02_process_supplementary_content_sp.sql        # Phase 2: AI processing
└── scripts/
    └── run_pipeline.sql                               # Full execution script
```

## Accessing the Agent

The agent is accessible via **Snowflake Intelligence** in Snowsight:

1. Navigate to Snowsight → AI & ML → Snowflake Intelligence
2. Select `EW_AIT_PUBMED_DB.PUBMED.AORTIC_RESEARCH_AGENT`

### Sample Questions

**Supplementary content (aortic_supplementary_search):**
- "What supplementary tables compare Q-wave vs non-Q-wave MI in aortic stenosis?"
- "Show me figures related to TAVR mortality risk and the IMPACT score"
- "What gene expression data is available from RNA sequencing studies on aortic tissue?"

**General PubMed (pubmed_general_search):**
- "What are the latest treatment guidelines for bicuspid aortic valve disease?"
- "What is the evidence for TAVR vs SAVR in low-risk patients?"

**Both tools:**
- "Summarize the evidence on premature mortality from aortic stenosis, including any supplementary cost data"
