-- =============================================================================
-- Tables
-- =============================================================================

USE DATABASE EW_AIT_PUBMED_DB;
USE SCHEMA PUBMED;

-- 94 curated aortic study PMCIDs (source of truth)
CREATE TABLE IF NOT EXISTS AORTIC_STUDIES (
    PMCID VARCHAR(16777216)
);

-- Seed from existing curated list (one-time)
-- INSERT INTO AORTIC_STUDIES
-- SELECT DISTINCT PMCID FROM SFSE_PUBMED_DB.PUBMED.AORTIC_STUDIES;

-- Download metadata: one row per file downloaded from PMC Open Access S3
CREATE OR REPLACE TABLE AORTIC_SUPPLEMENTARY_FILES_META (
    PMCID          VARCHAR NOT NULL,
    FILENAME       VARCHAR NOT NULL,
    FILE_TYPE      VARCHAR,           -- 'image' or 'pdf'
    STAGE_PATH     VARCHAR,           -- relative path on stage: {PMCID}/{FILENAME}
    MD5_HASH       VARCHAR,           -- from ?md5= param in media_url
    ARTICLE_URL    VARCHAR,           -- PMC article page URL
    ARTICLE_CITATION VARCHAR,         -- citation string from CKE
    CKE_ETAG       VARCHAR,           -- ETAG from CKE for change detection
    DOWNLOADED_AT  TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    SOURCE_URL     VARCHAR,           -- original public S3 URL (permanent, no expiry)
    PRIMARY KEY (PMCID, FILENAME)
);

-- AI-processed content chunks for Cortex Search indexing
CREATE OR REPLACE TABLE AORTIC_SUPPLEMENTARY_DOCS (
    PMCID            VARCHAR,
    SOURCE_FILE      VARCHAR,
    SOURCE_TYPE      VARCHAR,         -- 'figure' or 'pdf_text'
    CHUNK_ID         VARCHAR,         -- {PMCID}::{FILENAME}::{type}_{idx}
    CHUNK            VARCHAR,         -- AI-generated description or parsed text
    ARTICLE_URL      VARCHAR,
    ARTICLE_CITATION VARCHAR,
    SOURCE_URL       VARCHAR          -- direct link to the original file on PMC S3
);

ALTER TABLE AORTIC_SUPPLEMENTARY_DOCS SET CHANGE_TRACKING = TRUE;

-- Incremental processing log: tracks what has been AI-processed
CREATE OR REPLACE TABLE AORTIC_SUPPLEMENTARY_INGEST_LOG (
    PMCID          VARCHAR NOT NULL,
    CKE_ETAG       VARCHAR,
    SOURCE_FILE    VARCHAR NOT NULL,
    SOURCE_URL     VARCHAR,
    MD5_HASH       VARCHAR,
    CHUNKS_CREATED INTEGER,
    INGESTED_AT    TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    PRIMARY KEY (PMCID, SOURCE_FILE)
);
