-- =============================================================================
-- Phase 1 SP: Download supplementary files from PMC Open Access S3
--
-- Reads AORTIC_STUDIES for PMCIDs, fetches media_urls from PMC S3 JSON,
-- downloads images/PDFs to @SUPPLEMENTARY_FILES stage, and bulk MERGEs
-- metadata into AORTIC_SUPPLEMENTARY_FILES_META.
--
-- Incremental: skips files where (PMCID, FILENAME, MD5_HASH) already exists.
--
-- Usage:
--   CALL EW_AIT_PUBMED_DB.PUBMED.DOWNLOAD_SUPPLEMENTARY_FILES_SP(0);  -- all PMCIDs
--   CALL EW_AIT_PUBMED_DB.PUBMED.DOWNLOAD_SUPPLEMENTARY_FILES_SP(10); -- limit 10
--
-- Prerequisites:
--   - ALLOW_ALL_EAI external access integration
--   - Tables: AORTIC_STUDIES, AORTIC_SUPPLEMENTARY_FILES_META
--   - Stage:  @SUPPLEMENTARY_FILES
--   - Access to PUBMED_BIOMEDICAL_RESEARCH_CORPUS.OA_COMM.PUBMED_OA_VW
-- =============================================================================

USE DATABASE EW_AIT_PUBMED_DB;
USE SCHEMA PUBMED;

CREATE OR REPLACE PROCEDURE DOWNLOAD_SUPPLEMENTARY_FILES_SP(PMCID_LIMIT INTEGER DEFAULT 0)
RETURNS VARIANT
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python', 'requests')
HANDLER = 'run'
EXTERNAL_ACCESS_INTEGRATIONS = (ALLOW_ALL_EAI)
EXECUTE AS CALLER
AS
$$
import requests
import json
import re
import os
import tempfile
from snowflake.snowpark import Session
from snowflake.snowpark.types import StructType, StructField, StringType

def extract_md5_from_url(url):
    match = re.search(r'[?&]md5=([a-f0-9]+)', url)
    return match.group(1) if match else None

def s3_url_to_https(s3_url):
    clean = re.sub(r'\?.*$', '', s3_url)
    clean = clean.replace('s3://pmc-oa-opendata/', '')
    return f'https://pmc-oa-opendata.s3.amazonaws.com/{clean}'

def get_filename_from_url(url):
    clean = re.sub(r'\?.*$', '', url)
    return clean.split('/')[-1]

def run(session: Session, pmcid_limit: int):
    results = {"downloaded": 0, "skipped_no_media": 0, "skipped_already_exists": 0, "errors": [], "pmcids_processed": 0}

    limit_clause = f" LIMIT {pmcid_limit}" if pmcid_limit and pmcid_limit > 0 else ""
    pmcids_df = session.sql(f"SELECT PMCID FROM EW_AIT_PUBMED_DB.PUBMED.AORTIC_STUDIES{limit_clause}").collect()
    pmcids = [row["PMCID"] for row in pmcids_df]
    results["total_pmcids"] = len(pmcids)

    existing_meta = set()
    meta_df = session.sql(
        "SELECT PMCID, FILENAME, MD5_HASH FROM EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_FILES_META"
    ).collect()
    for row in meta_df:
        existing_meta.add((row["PMCID"], row["FILENAME"], row["MD5_HASH"]))

    cke_etags = {}
    etag_df = session.sql("""
        SELECT DISTINCT ACCESSIONID, ETAG, ARTICLE_URL, ARTICLE_CITATION
        FROM PUBMED_BIOMEDICAL_RESEARCH_CORPUS.OA_COMM.PUBMED_OA_VW
        WHERE ACCESSIONID IN (SELECT PMCID FROM EW_AIT_PUBMED_DB.PUBMED.AORTIC_STUDIES)
    """).collect()
    for row in etag_df:
        cke_etags[row["ACCESSIONID"]] = {
            "etag": row["ETAG"],
            "article_url": row["ARTICLE_URL"],
            "article_citation": row["ARTICLE_CITATION"]
        }

    meta_rows = []

    for pmcid in pmcids:
        try:
            results["pmcids_processed"] += 1
            cke_info = cke_etags.get(pmcid, {})
            current_etag = cke_info.get("etag", "")
            article_url = cke_info.get("article_url", f"https://www.ncbi.nlm.nih.gov/pmc/articles/{pmcid}")
            article_citation = cke_info.get("article_citation", "")

            resp = None
            for version in ["1", "2", "3"]:
                json_url = f"https://pmc-oa-opendata.s3.amazonaws.com/{pmcid}.{version}/{pmcid}.{version}.json"
                try:
                    resp = requests.get(json_url, timeout=30)
                    if resp.status_code == 200: break
                except: continue

            if not resp or resp.status_code != 200:
                results["errors"].append(f"{pmcid}: JSON not found"); continue

            metadata = resp.json()
            media_urls = metadata.get("media_urls", [])

            if not media_urls: results["skipped_no_media"] += 1; continue

            for media_url in media_urls:
                filename = get_filename_from_url(media_url)
                md5 = extract_md5_from_url(media_url) or ""

                is_pdf = filename.lower().endswith('.pdf')
                is_image = filename.lower().endswith(('.jpg', '.jpeg', '.png', '.tif', '.tiff'))

                if not (is_pdf or is_image): continue

                if (pmcid, filename, md5) in existing_meta:
                    results["skipped_already_exists"] += 1; continue

                https_url = s3_url_to_https(media_url)

                try:
                    file_resp = requests.get(https_url, timeout=120)
                    if file_resp.status_code != 200:
                        results["errors"].append(f"{pmcid}/{filename}: HTTP {file_resp.status_code}"); continue
                except Exception as e:
                    results["errors"].append(f"{pmcid}/{filename}: {str(e)[:80]}"); continue

                stage_path = f"@EW_AIT_PUBMED_DB.PUBMED.SUPPLEMENTARY_FILES/{pmcid}"
                tmp_dir = tempfile.mkdtemp()
                local_file_path = os.path.join(tmp_dir, filename)
                with open(local_file_path, 'wb') as f: f.write(file_resp.content)
                try: session.file.put(local_file_path, stage_path, auto_compress=False, overwrite=True)
                finally: os.unlink(local_file_path); os.rmdir(tmp_dir)

                file_type = "pdf" if is_pdf else "image"
                meta_rows.append([pmcid, filename, file_type, f"{pmcid}/{filename}", md5, article_url, article_citation, current_etag, https_url])
                results["downloaded"] += 1

        except Exception as e:
            results["errors"].append(f"{pmcid}: {str(e)[:150]}")

    if meta_rows:
        schema = StructType([
            StructField("PMCID", StringType()), StructField("FILENAME", StringType()),
            StructField("FILE_TYPE", StringType()), StructField("STAGE_PATH", StringType()),
            StructField("MD5_HASH", StringType()), StructField("ARTICLE_URL", StringType()),
            StructField("ARTICLE_CITATION", StringType()), StructField("CKE_ETAG", StringType()),
            StructField("SOURCE_URL", StringType()),
        ])
        staging_df = session.create_dataframe(meta_rows, schema=schema)
        staging_df.write.mode("overwrite").save_as_table("EW_AIT_PUBMED_DB.PUBMED._TMP_DOWNLOAD_META", table_type="temporary")

        session.sql("""
            MERGE INTO EW_AIT_PUBMED_DB.PUBMED.AORTIC_SUPPLEMENTARY_FILES_META AS tgt
            USING EW_AIT_PUBMED_DB.PUBMED._TMP_DOWNLOAD_META AS src
            ON tgt.PMCID = src.PMCID AND tgt.FILENAME = src.FILENAME
            WHEN MATCHED THEN UPDATE SET
                FILE_TYPE = src.FILE_TYPE, STAGE_PATH = src.STAGE_PATH, MD5_HASH = src.MD5_HASH,
                ARTICLE_URL = src.ARTICLE_URL, ARTICLE_CITATION = src.ARTICLE_CITATION,
                CKE_ETAG = src.CKE_ETAG, SOURCE_URL = src.SOURCE_URL, DOWNLOADED_AT = CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT
                (PMCID, FILENAME, FILE_TYPE, STAGE_PATH, MD5_HASH, ARTICLE_URL, ARTICLE_CITATION, CKE_ETAG, SOURCE_URL)
            VALUES (src.PMCID, src.FILENAME, src.FILE_TYPE, src.STAGE_PATH, src.MD5_HASH,
                    src.ARTICLE_URL, src.ARTICLE_CITATION, src.CKE_ETAG, src.SOURCE_URL)
        """).collect()

    if results["downloaded"] > 0:
        session.sql("ALTER STAGE EW_AIT_PUBMED_DB.PUBMED.SUPPLEMENTARY_FILES REFRESH").collect()
        results["stage_refreshed"] = True
    else:
        results["stage_refreshed"] = False

    results["errors"] = results["errors"][:50]
    return results
$$;
