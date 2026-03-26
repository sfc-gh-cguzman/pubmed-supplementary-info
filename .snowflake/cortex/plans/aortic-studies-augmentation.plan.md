# Plan: Augment PubMed Agent with Aortic Studies Search + Supplementary Content

## Context & Recommendation

**Should you keep the PubMed CKE?** Yes - keep it. The CKE provides 72M general biomedical articles that are valuable for broad research questions. The aortic studies service is a focused complement, not a replacement. Your agent will be more powerful with both: general search for exploratory queries, and the aortic-specific service (with supplementary data) for deep domain-specific questions.

## Architecture

```
User Query
    │
    ▼
MEDCPT_PUBMED_SP_AGENT (updated with 2 tools)
    │
    ├── Tool 1: pubmed_general_search ──► SEARCH_PUBMED_MEDCPT_SP
    │                                         │
    │                                         ▼
    │                               PUBMED_OA_MEDCPT_SEARCH_SVC (72M rows)
    │
    └── Tool 2: aortic_studies_search ──► SEARCH_AORTIC_STUDIES_SP
                                              │
                                              ▼
                                    AORTIC_STUDIES_SEARCH_SVC (~2-5K rows)
                                              │
                                              ▼
                                    AORTIC_STUDIES_EMBEDDINGS
                                    ├── Main article chunks (from existing 72M table, filtered by PMCID)
                                    └── Supplementary PDF chunks (newly ingested)
```

## Data Flow for Supplementary Ingestion

```
AORTIC_STUDIES (94 distinct PMCIDs)
    │
    ▼ For each PMCID:
Fetch JSON from S3: https://pmc-oa-opendata.s3.amazonaws.com/{PMCID}.{version}/{PMCID}.{version}.json
    │
    ▼ Extract media_urls, filter for mmc*.pdf
Download supplementary PDFs via HTTPS
    │
    ▼ Parse PDF → text (PARSE_DOCUMENT or PyPDF/pdfplumber)
    │
    ▼ Chunk text (match existing chunking strategy)
    │
    ▼ Embed with MedCPT Article Encoder (medcpt_embedder_svc_v7)
    │
    ▼ Insert into AORTIC_STUDIES_EMBEDDINGS
```

## Step 1: Supplementary PDF Ingestion Pipeline

Build a Python stored procedure or notebook that:

1. **Discover versions**: For each PMCID, try version 1 first (`{PMCID}.1/{PMCID}.1.json`). The PMC bucket follows this pattern. If version 1 fails, try incrementing.
2. **Fetch JSON metadata**: GET the JSON, extract `media_urls` array
3. **Filter supplementary PDFs**: Only keep URLs matching `mmc*.pdf` pattern (ignore `gr*.jpg`, `fx*.jpg` images)
4. **URL conversion**: Convert `s3://pmc-oa-opendata/X?md5=...` → `https://pmc-oa-opendata.s3.amazonaws.com/X` (strip query params)
5. **Download PDFs**: Fetch via HTTPS (no auth needed, confirmed accessible)
6. **Extract text**: Use Snowflake `PARSE_DOCUMENT` (preferred - stays in Snowflake) or Python `pdfplumber`/`PyPDF2` for text extraction
7. **Chunk**: Split extracted text into chunks matching existing strategy (~512-1024 tokens)
8. **Stage results**: Load into a staging table with columns: `PMCID`, `SUPPLEMENT_FILENAME`, `CHUNK_TEXT`, `CHUNK_INDEX`

**Key consideration**: Supplementary PDFs are mostly figures with captions and small tables. Text content will be sparse but valuable (e.g., Table S1 impedance values, figure captions describing experimental conditions). ~94 articles × 1-3 supplementary PDFs each = ~100-300 PDFs total.

## Step 2: Embed Supplementary Chunks

Use the existing MedCPT Article Encoder SPCS service:
```sql
SELECT medcpt_embedder_svc_v7!embed(chunk_text):EMBEDDING AS embedding
FROM aortic_supplementary_staging;
```

This reuses the same embedding model that powers the main 72M index, ensuring vector compatibility.

## Step 3: AORTIC_STUDIES_EMBEDDINGS Table

```sql
CREATE TABLE AORTIC_STUDIES_EMBEDDINGS (
    KEY VARCHAR,
    ETAG VARCHAR,
    ARTICLE_CITATION VARCHAR,
    ACCESSIONID VARCHAR,          -- PMCID
    LAST_UPDATED_UTC DATE,
    PMID VARCHAR,
    RETRACTED VARCHAR,
    LICENSE ARRAY,
    CHUNK_ID VARCHAR,             -- UUID, unique per chunk
    CHUNK VARCHAR,                -- text content
    ARTICLE_URL VARCHAR,
    EMBEDDING VECTOR(FLOAT, 768),
    SOURCE_TYPE VARCHAR           -- 'article' or 'supplementary'
);
```

Populate with:
1. **Existing article chunks**: `INSERT ... SELECT ... FROM PUBMED_OA_MEDCPT_FULL_EMBEDDINGS WHERE ACCESSIONID IN (SELECT DISTINCT PMCID FROM AORTIC_STUDIES)`
2. **Supplementary chunks**: Insert from the staging table with generated UUIDs and metadata

Expected size: ~2,000-5,000 rows (main article chunks) + ~500-1,500 rows (supplementary) = manageable.

## Step 4: Cortex Search Service

```sql
CREATE CORTEX SEARCH SERVICE AORTIC_STUDIES_SEARCH_SVC
  VECTOR INDEXES (EMBEDDING)
  PRIMARY KEY (CHUNK_ID)
  WAREHOUSE = PUBMED_ADHOC_WH    -- XSmall is fine for ~5K rows
  TARGET_LAG = '1 hour'           -- faster refresh for smaller dataset
AS (
  SELECT * FROM AORTIC_STUDIES_EMBEDDINGS
);
```

## Step 5: Search Stored Procedure

Mirror `SEARCH_PUBMED_MEDCPT_SP` but target `AORTIC_STUDIES_SEARCH_SVC`:
- Same MedCPT query encoding via `medcpt_query_encoder_svc`
- Return `SOURCE_TYPE` column so agent knows if result is from main article or supplementary
- Return `CHUNK`, `ARTICLE_URL`, `KEY`, `SOURCE_TYPE`

## Step 6: Updated Agent

Add second tool to the agent specification:
```json
{
    "tools": [
        {
            "tool_spec": {
                "type": "generic",
                "name": "pubmed_general_search",
                "description": "Search across ALL 72M+ PubMed Open Access articles..."
            }
        },
        {
            "tool_spec": {
                "type": "generic",
                "name": "aortic_studies_search",
                "description": "Search a curated collection of aortic studies including supplementary materials (tables, figures, experimental data) not available in the main article text..."
            }
        }
    ]
}
```

Update orchestration instructions:
- Route aortic stenosis/valve/cardiovascular-specific queries to `aortic_studies_search`
- Route general biomedical queries to `pubmed_general_search`
- Agent can use both tools for comprehensive answers

## Step 7: Deployment Script

Create `7-aortic-studies-search-service.sql` following the project convention with full documentation headers.

## Key Design Decisions

| Decision | Choice | Rationale |
|----------|--------|-----------|
| Keep PubMed CKE? | **Yes** | 72M articles provide breadth; aortic service provides depth |
| PDF parsing method | **PARSE_DOCUMENT preferred** | Stays in Snowflake, no external dependencies |
| Embedding model | **MedCPT Article Encoder (existing)** | Vector compatibility with query encoder |
| Search service warehouse | **PUBMED_ADHOC_WH (XSmall)** | ~5K rows doesn't need Large |
| TARGET_LAG | **1 hour** | Small dataset refreshes fast |
| SOURCE_TYPE column | **Yes** | Lets agent distinguish supplementary from main content |
