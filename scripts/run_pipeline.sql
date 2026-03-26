-- =============================================================================
-- Full Pipeline Execution Script
--
-- Run these in order for initial setup or incremental refresh.
-- =============================================================================

-- Step 0: Set context
USE ROLE SYSADMIN;
USE DATABASE EW_AIT_PUBMED_DB;
USE SCHEMA PUBMED;
USE WAREHOUSE COMPUTE_WH;

-- =============================================================================
-- INITIAL SETUP (run once)
-- =============================================================================
-- Execute DDLs in order:
--   ddl/01_database_and_schema.sql
--   ddl/02_tables.sql
--   ddl/03_stage.sql
--
-- Seed AORTIC_STUDIES:
--   INSERT INTO AORTIC_STUDIES SELECT DISTINCT PMCID FROM SFSE_PUBMED_DB.PUBMED.AORTIC_STUDIES;
--
-- Create stored procedures:
--   stored_procedures/01_download_supplementary_files_sp.sql
--   stored_procedures/02_process_supplementary_content_sp.sql

-- =============================================================================
-- PIPELINE EXECUTION (initial or incremental — same commands)
-- =============================================================================

-- Phase 1: Download new/changed files from PMC Open Access S3
--   Pass 0 for all PMCIDs, or a limit for testing (e.g., 10)
--   Automatically refreshes stage directory when new files are downloaded
CALL DOWNLOAD_SUPPLEMENTARY_FILES_SP(0);

-- Phase 2: AI-process new/changed files into searchable chunks
--   Images: AI_COMPLETE(pixtral-large) for descriptions
--   PDFs/TIFs: AI_PARSE_DOCUMENT for text extraction
--   Runs image and PDF/TIF processing in parallel via collect_nowait()
CALL PROCESS_SUPPLEMENTARY_CONTENT_SP();

-- =============================================================================
-- POST-PROCESSING (run once after initial setup, or after DDL changes)
-- =============================================================================
-- Create Cortex Search Service (auto-refreshes via change tracking):
--   ddl/04_cortex_search_service.sql
--
-- Create Cortex Agent:
--   ddl/05_cortex_agent.sql

-- =============================================================================
-- VERIFICATION QUERIES
-- =============================================================================

-- Check file download stats
SELECT FILE_TYPE, COUNT(*) AS files, COUNT(DISTINCT PMCID) AS pmcids
FROM AORTIC_SUPPLEMENTARY_FILES_META
GROUP BY FILE_TYPE;

-- Check AI-processed content
SELECT SOURCE_TYPE, COUNT(*) AS chunks, COUNT(DISTINCT PMCID) AS pmcids
FROM AORTIC_SUPPLEMENTARY_DOCS
GROUP BY SOURCE_TYPE;

-- Check ingest log for processed files
SELECT COUNT(*) AS logged_files FROM AORTIC_SUPPLEMENTARY_INGEST_LOG;

-- Verify search service status
SHOW CORTEX SEARCH SERVICES LIKE 'AORTIC_SUPPLEMENTARY_SEARCH_SVC' IN SCHEMA PUBMED;

-- Verify agent
SHOW AGENTS LIKE 'AORTIC_RESEARCH_AGENT' IN SCHEMA PUBMED;

-- =============================================================================
-- AUTOMATED DAILY SCHEDULE (see ddl/06_tasks.sql)
-- =============================================================================
-- Task DAG runs daily at 6am PT:
--   AORTIC_PIPELINE_DOWNLOAD_TASK (root, cron — includes stage refresh)
--       └─> AORTIC_PIPELINE_PROCESS_TASK
--
-- Manual trigger:
EXECUTE TASK EW_AIT_PUBMED_DB.PUBMED.AORTIC_PIPELINE_DOWNLOAD_TASK;

-- Check task run history:
SELECT NAME, STATE, SCHEDULED_TIME, COMPLETED_TIME, ERROR_MESSAGE
FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY(
    SCHEDULED_TIME_RANGE_START => DATEADD('day', -1, CURRENT_TIMESTAMP())
)) WHERE NAME LIKE 'AORTIC_PIPELINE%'
ORDER BY SCHEDULED_TIME DESC;
