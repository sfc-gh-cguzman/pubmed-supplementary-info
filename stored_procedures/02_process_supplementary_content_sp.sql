-- =============================================================================
-- Phase 2 SP: AI-process supplementary files into searchable chunks
--
-- Detects new/changed files by comparing FILES_META against INGEST_LOG
-- on (PMCID, SOURCE_FILE, MD5_HASH). Deletes stale chunks for changed files.
-- Runs bulk AI processing in parallel:
--   - AI_COMPLETE(pixtral-large) for JPG/PNG images
--   - AI_PARSE_DOCUMENT for PDFs and TIF images
-- Logs all processed files to INGEST_LOG for future incremental detection.
--
-- Uses collect_nowait() for async parallel execution of image and PDF/TIF
-- processing queries — warehouse parallelizes AI function calls.
--
-- Usage:
--   CALL EW_AIT_PUBMED_DB.PUBMED.PROCESS_SUPPLEMENTARY_CONTENT_SP();
--
-- Prerequisites:
--   - Tables: AORTIC_SUPPLEMENTARY_FILES_META, AORTIC_SUPPLEMENTARY_DOCS,
--             AORTIC_SUPPLEMENTARY_INGEST_LOG
--   - Stage: @SUPPLEMENTARY_FILES (with directory refreshed)
--   - Phase 1 (DOWNLOAD_SUPPLEMENTARY_FILES_SP) must have run first
-- =============================================================================

USE DATABASE EW_AIT_PUBMED_DB;
USE SCHEMA PUBMED;

CREATE OR REPLACE PROCEDURE PROCESS_SUPPLEMENTARY_CONTENT_SP()
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'run'
EXECUTE AS CALLER
AS
$$
from snowflake.snowpark import Session

def run(session: Session):
    results = {
        "stale_chunks_deleted": 0,
        "images_processed": 0,
        "pdfs_tifs_processed": 0,
        "ingest_log_total_rows": 0,
        "total_chunks_inserted": 0
    }

    session.sql("""
        CREATE OR REPLACE TEMPORARY TABLE EW_AIT_PUBMED_DB.PUBMED._TMP_PENDING_FILES AS
        SELECT
            m.PMCID, m.FILENAME, m.FILE_TYPE, m.STAGE_PATH, m.MD5_HASH,
            m.ARTICLE_URL, m.ARTICLE_CITATION, m.CKE_ETAG, m.SOURCE_URL,
            CASE WHEN l.PMCID IS NULL THEN 'new' ELSE 'changed' END AS CHANGE_TYPE
        FROM EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_FILES_META m
        LEFT JOIN EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_INGEST_LOG l
            ON m.PMCID = l.PMCID AND m.FILENAME = l.SOURCE_FILE
        WHERE l.PMCID IS NULL
           OR l.MD5_HASH IS DISTINCT FROM m.MD5_HASH
    """).collect()

    counts = session.sql("""
        SELECT
            SUM(CASE WHEN FILE_TYPE = 'image' AND LOWER(FILENAME) NOT LIKE '%.tif' AND LOWER(FILENAME) NOT LIKE '%.tiff' THEN 1 ELSE 0 END) AS IMG_CNT,
            SUM(CASE WHEN FILE_TYPE = 'pdf' THEN 1 ELSE 0 END) AS PDF_CNT,
            SUM(CASE WHEN FILE_TYPE = 'image' AND (LOWER(FILENAME) LIKE '%.tif' OR LOWER(FILENAME) LIKE '%.tiff') THEN 1 ELSE 0 END) AS TIF_CNT,
            COUNT(*) AS TOTAL
        FROM EW_AIT_PUBMED_DB.PUBMED._TMP_PENDING_FILES
    """).collect()[0]

    img_cnt = counts["IMG_CNT"] or 0
    pdf_cnt = counts["PDF_CNT"] or 0
    tif_cnt = counts["TIF_CNT"] or 0
    total = counts["TOTAL"] or 0

    results["pending_images"] = img_cnt
    results["pending_pdfs"] = pdf_cnt
    results["pending_tifs"] = tif_cnt

    if total == 0:
        results["message"] = "No new or changed files to process"
        return results

    stale = session.sql("""
        DELETE FROM EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_DOCS d
        USING EW_AIT_PUBMED_DB.PUBMED._TMP_PENDING_FILES p
        WHERE d.PMCID = p.PMCID AND d.SOURCE_FILE = p.FILENAME AND p.CHANGE_TYPE = 'changed'
    """).collect()
    results["stale_chunks_deleted"] = stale[0][0] if stale and stale[0][0] else 0

    async_jobs = []

    if img_cnt > 0:
        img_job = session.sql("""
            INSERT INTO EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_DOCS
                (PMCID, SOURCE_FILE, SOURCE_TYPE, CHUNK_ID, CHUNK, ARTICLE_URL, ARTICLE_CITATION, SOURCE_URL)
            SELECT
                p.PMCID, p.FILENAME, 'figure',
                p.PMCID || '::' || p.FILENAME || '::fig_0',
                '[Figure: ' || p.FILENAME || '] ' || AI_COMPLETE(
                    'pixtral-large',
                    'Describe this scientific figure in detail. Include any data values, labels, axes, trends, and observations. This figure is from a biomedical research article about aortic studies.',
                    TO_FILE('@EW_AIT_PUBMED_DB.PUBMED.SUPPLEMENTARY_FILES', p.STAGE_PATH)
                ),
                p.ARTICLE_URL, p.ARTICLE_CITATION, p.SOURCE_URL
            FROM EW_AIT_PUBMED_DB.PUBMED._TMP_PENDING_FILES p
            WHERE p.FILE_TYPE = 'image'
              AND LOWER(p.FILENAME) NOT LIKE '%.tif'
              AND LOWER(p.FILENAME) NOT LIKE '%.tiff'
        """).collect_nowait()
        async_jobs.append(("images", img_job))

    if pdf_cnt + tif_cnt > 0:
        doc_job = session.sql("""
            INSERT INTO EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_DOCS
                (PMCID, SOURCE_FILE, SOURCE_TYPE, CHUNK_ID, CHUNK, ARTICLE_URL, ARTICLE_CITATION, SOURCE_URL)
            WITH parsed_docs AS (
                SELECT
                    p.PMCID, p.FILENAME, p.FILE_TYPE, p.ARTICLE_URL, p.ARTICLE_CITATION, p.SOURCE_URL,
                    AI_PARSE_DOCUMENT(
                        TO_FILE('@EW_AIT_PUBMED_DB.PUBMED.SUPPLEMENTARY_FILES', p.STAGE_PATH),
                        {'mode': 'LAYOUT', 'extract_images': true}
                    ) AS DOC
                FROM EW_AIT_PUBMED_DB.PUBMED._TMP_PENDING_FILES p
                WHERE p.FILE_TYPE = 'pdf'
                   OR (p.FILE_TYPE = 'image' AND (LOWER(p.FILENAME) LIKE '%.tif' OR LOWER(p.FILENAME) LIKE '%.tiff'))
            )
            SELECT
                PMCID, FILENAME,
                CASE WHEN FILE_TYPE = 'pdf' THEN 'pdf_text' ELSE 'figure' END,
                PMCID || '::' || FILENAME || '::' || CASE WHEN FILE_TYPE = 'pdf' THEN 'pdf_0' ELSE 'fig_0' END,
                CASE WHEN FILE_TYPE = 'pdf'
                    THEN '[PDF: ' || FILENAME || '] ' || DOC:content::VARCHAR
                    ELSE '[Figure: ' || FILENAME || '] ' || COALESCE(DOC:content::VARCHAR, 'TIF image from aortic study')
                END,
                ARTICLE_URL, ARTICLE_CITATION, SOURCE_URL
            FROM parsed_docs
            WHERE DOC:content IS NOT NULL AND LENGTH(DOC:content::VARCHAR) > 0
        """).collect_nowait()
        async_jobs.append(("docs", doc_job))

    for label, job in async_jobs:
        job_result = job.result()
        row_count = job_result[0][0] if job_result and job_result[0] else 0
        if label == "images":
            results["images_processed"] = row_count
        else:
            results["pdfs_tifs_processed"] = row_count

    results["total_chunks_inserted"] = (results.get("images_processed") or 0) + (results.get("pdfs_tifs_processed") or 0)

    session.sql("""
        MERGE INTO EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_INGEST_LOG AS tgt
        USING (
            SELECT
                p.PMCID, p.CKE_ETAG, p.FILENAME AS SOURCE_FILE,
                p.SOURCE_URL, p.MD5_HASH,
                COALESCE(c.CHUNKS_CREATED, 0) AS CHUNKS_CREATED
            FROM EW_AIT_PUBMED_DB.PUBMED._TMP_PENDING_FILES p
            LEFT JOIN (
                SELECT PMCID, SOURCE_FILE, COUNT(*) AS CHUNKS_CREATED
                FROM EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_DOCS
                GROUP BY PMCID, SOURCE_FILE
            ) c ON p.PMCID = c.PMCID AND p.FILENAME = c.SOURCE_FILE
        ) AS src
        ON tgt.PMCID = src.PMCID AND tgt.SOURCE_FILE = src.SOURCE_FILE
        WHEN MATCHED THEN UPDATE SET
            CKE_ETAG = src.CKE_ETAG, SOURCE_URL = src.SOURCE_URL,
            MD5_HASH = src.MD5_HASH, CHUNKS_CREATED = src.CHUNKS_CREATED,
            INGESTED_AT = CURRENT_TIMESTAMP()
        WHEN NOT MATCHED THEN INSERT
            (PMCID, CKE_ETAG, SOURCE_FILE, SOURCE_URL, MD5_HASH, CHUNKS_CREATED, INGESTED_AT)
        VALUES (src.PMCID, src.CKE_ETAG, src.SOURCE_FILE, src.SOURCE_URL,
                src.MD5_HASH, src.CHUNKS_CREATED, CURRENT_TIMESTAMP())
    """).collect()

    log_count = session.sql("SELECT COUNT(*) AS CNT FROM EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_INGEST_LOG").collect()[0]["CNT"]
    results["ingest_log_total_rows"] = log_count

    session.sql("DROP TABLE IF EXISTS EW_AIT_PUBMED_DB.PUBMED._TMP_PENDING_FILES").collect()

    return results
$$;
