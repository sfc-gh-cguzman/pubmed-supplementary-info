---
name: "ew-ait-pubmed-augmentation"
created: "2026-03-26T03:35:31.478Z"
status: pending
---

# Plan: EW AIT PubMed Aortic Studies Augmentation

## Overview

Create `EW_AIT_PUBMED_DB` with a Cortex Search Service over supplementary content (PDFs + images) from aortic study PMC articles. Use AI\_PARSE\_DOCUMENT with `extract_images: true` for PDFs, and AI\_COMPLETE (pixtral-large) for standalone images. Pair with CKE search in a dual-tool Cortex Agent.

## Architecture

```
┌─────────────────────────────────────────────────────────┐
│                    Cortex Agent                          │
│   (EW_AIT_PUBMED_DB.PUBMED.AORTIC_PUBMED_AGENT)        │
│   YAML spec, cortex_search tool type                    │
├──────────────────────┬──────────────────────────────────┤
│  Tool 1: General     │  Tool 2: Aortic Supplementary    │
│  PubMed Search       │  Content Search                  │
│                      │                                   │
│  cortex_search →     │  cortex_search →                  │
│  CKE SEARCH SVC      │  AORTIC_SUPPLEMENTARY_SEARCH_SVC │
│  (72M articles,      │  (~hundreds of chunks,            │
│   arctic-embed)      │   arctic-embed, auto)             │
│                      │                                   │
│  PUBMED_BIOMEDICAL_  │  EW_AIT_PUBMED_DB.PUBMED          │
│  RESEARCH_CORPUS     │  .AORTIC_SUPPLEMENTARY_DOCS       │
│  .OA_COMM            │                                   │
└──────────────────────┴──────────────────────────────────┘
```

## Supplementary Content Processing Pipeline

```
For each PMCID in AORTIC_STUDIES:
  1. Fetch {PMCID}.1/{PMCID}.1.json from S3
  2. Extract media_urls
  3. For each media file:
     ┌─────────────────────────┐
     │  mmc*.pdf               │ → Stage → AI_PARSE_DOCUMENT(LAYOUT, extract_images=true)
     │  (supplementary PDFs)   │   → Markdown text chunks (tables, text)
     │                         │   → Extracted images → AI_COMPLETE(pixtral-large) → descriptions
     ├─────────────────────────┤
     │  gr*.jpg, fx*.jpg       │ → Stage → AI_COMPLETE(pixtral-large, 'Describe this figure')
     │  (standalone figures)   │   → Figure description chunks
     └─────────────────────────┘
  4. All chunks → AORTIC_SUPPLEMENTARY_DOCS table
```

### Why process images?

Supplementary PDFs contain SEM images, CV curves, Nyquist plots, charge-discharge curves — the figures contain data not in the text (e.g., visual morphology, curve shapes). AI\_COMPLETE with pixtral-large can describe these, making them searchable.

### Standalone images (gr\*.jpg, fx\*.jpg)

These are figures from the article body. The CKE already has the article text, but the figure descriptions add visual context not captured in text alone.

## Incremental Refresh Strategy

**INGEST\_LOG table** tracks: `(PMCID, SOURCE_FILE)` PK + `CKE_ETAG`, `MD5_HASH`, `INGESTED_AT`

- **New PMCIDs** → fully process
- **ETAG changed** → re-fetch JSON, compare md5s per file
- **md5 unchanged** → skip
- **Re-runs safe** — idempotent upsert

## Tables

```
-- Curated list of PMCIDs
CREATE TABLE EW_AIT_PUBMED_DB.PUBMED.AORTIC_STUDIES (PMCID VARCHAR);

-- Supplementary content chunks
CREATE TABLE EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_DOCS (
    PMCID VARCHAR,
    SOURCE_FILE VARCHAR,       -- "mmc1.pdf", "gr1.jpg", "fx1.jpg"
    SOURCE_TYPE VARCHAR,       -- "pdf_text", "pdf_image", "figure"
    CHUNK_ID VARCHAR,          -- PMCID::SOURCE_FILE::chunk_index
    CHUNK VARCHAR,             -- parsed text or image description
    ARTICLE_URL VARCHAR,
    ARTICLE_CITATION VARCHAR
);

-- Incremental log
CREATE TABLE EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_INGEST_LOG (
    PMCID VARCHAR,
    CKE_ETAG VARCHAR,
    SOURCE_FILE VARCHAR,
    SOURCE_URL VARCHAR,
    MD5_HASH VARCHAR,
    CHUNKS_CREATED INTEGER,
    INGESTED_AT TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    PRIMARY KEY (PMCID, SOURCE_FILE)
);
```

## Cortex Agent (YAML spec)

```
tools:
  - tool_spec:
      type: "cortex_search"
      name: "pubmed_general_search"
      description: "Search 72M+ PubMed Open Access articles for biomedical research. Use for general questions about any biomedical topic."
  - tool_spec:
      type: "cortex_search"
      name: "aortic_supplementary_search"
      description: "Search supplementary materials (PDFs, figures, tables) from curated aortic studies. Use for questions about experimental details, supplementary data, figures, impedance values, SEM images, and other detailed findings from aortic research."

tool_resources:
  pubmed_general_search:
    name: "PUBMED_BIOMEDICAL_RESEARCH_CORPUS.OA_COMM.PUBMED_OA_CKE_SEARCH_SERVICE"
    max_results: "10"
    id_column: "CHUNK_ID"
  aortic_supplementary_search:
    name: "EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_SEARCH_SVC"
    max_results: "10"
    id_column: "CHUNK_ID"

instructions:
  orchestration: |
    Route questions based on topic:
    - General biomedical questions → pubmed_general_search
    - Questions about supplementary data, figures, tables, experimental details
      from aortic studies → aortic_supplementary_search
    - When in doubt, search both tools
    Always cite ARTICLE_URL in responses.
```

## Implementation Tasks

1. Create DB/schema/tables + stage
2. Build Python SP for ingestion pipeline (fetch JSON, download files, stage, parse, chunk)
3. Run initial ingestion for 94 PMCIDs
4. Create Cortex Search Service
5. Create Cortex Agent
6. Test and document
