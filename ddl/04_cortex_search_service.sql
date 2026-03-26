-- =============================================================================
-- Cortex Search Service: Aortic Supplementary Materials
-- =============================================================================

USE DATABASE EW_AIT_PUBMED_DB;
USE SCHEMA PUBMED;

CREATE OR REPLACE CORTEX SEARCH SERVICE AORTIC_SUPPLEMENTARY_SEARCH_SVC
    ON CHUNK
    ATTRIBUTES PMCID
    WAREHOUSE = COMPUTE_WH
    TARGET_LAG = '1 hour'
    AS (
        SELECT
            CHUNK_ID,
            CHUNK,
            PMCID,
            SOURCE_FILE,
            SOURCE_TYPE,
            ARTICLE_URL,
            ARTICLE_CITATION,
            SOURCE_URL
        FROM EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_DOCS
    );
