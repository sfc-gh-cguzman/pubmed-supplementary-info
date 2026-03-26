-- =============================================================================
-- Task DAG: Daily automated pipeline (6am PT)
--
-- DAG chain:
--   DOWNLOAD_TASK (root, cron) — includes ALTER STAGE REFRESH
--       └─> PROCESS_TASK
--
-- To suspend: ALTER TASK ... DOWNLOAD_TASK SUSPEND; (suspends entire DAG)
-- To resume:  Resume child first, then root.
-- To run now: EXECUTE TASK AORTIC_PIPELINE_DOWNLOAD_TASK;
-- =============================================================================

USE DATABASE EW_AIT_PUBMED_DB;
USE SCHEMA PUBMED;

-- Root task: Download new/changed files from PMC S3 + refresh stage (daily at 6am PT)
CREATE OR REPLACE TASK AORTIC_PIPELINE_DOWNLOAD_TASK
    WAREHOUSE = COMPUTE_WH
    SCHEDULE = 'USING CRON 0 6 * * * America/Los_Angeles'
AS
    CALL EW_AIT_PUBMED_DB.PUBMED.DOWNLOAD_SUPPLEMENTARY_FILES_SP(0);

-- Child task: AI-process new/changed files into searchable chunks
CREATE OR REPLACE TASK AORTIC_PIPELINE_PROCESS_TASK
    WAREHOUSE = COMPUTE_WH
    AFTER EW_AIT_PUBMED_DB.PUBMED.AORTIC_PIPELINE_DOWNLOAD_TASK
AS
    CALL EW_AIT_PUBMED_DB.PUBMED.PROCESS_SUPPLEMENTARY_CONTENT_SP();

-- Resume child first, then root
ALTER TASK AORTIC_PIPELINE_PROCESS_TASK RESUME;
ALTER TASK AORTIC_PIPELINE_DOWNLOAD_TASK RESUME;

-- =============================================================================
-- Manual trigger (runs the full DAG immediately):
--   EXECUTE TASK EW_AIT_PUBMED_DB.PUBMED.AORTIC_PIPELINE_DOWNLOAD_TASK;
--
-- Check task history:
--   SELECT * FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY(
--       SCHEDULED_TIME_RANGE_START => DATEADD('day', -1, CURRENT_TIMESTAMP()),
--       TASK_NAME => 'AORTIC_PIPELINE_DOWNLOAD_TASK'
--   )) ORDER BY SCHEDULED_TIME DESC;
-- =============================================================================
