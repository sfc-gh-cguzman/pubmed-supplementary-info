-- =============================================================================
-- Internal Stage for supplementary files (images + PDFs)
-- =============================================================================

USE DATABASE EW_AIT_PUBMED_DB;
USE SCHEMA PUBMED;

CREATE STAGE IF NOT EXISTS SUPPLEMENTARY_FILES
    ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE')
    DIRECTORY = (ENABLE = TRUE);
