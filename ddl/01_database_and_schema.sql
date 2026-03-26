-- =============================================================================
-- EW_AIT_PUBMED_DB: Database and Schema Setup
-- =============================================================================

USE ROLE SYSADMIN;

CREATE DATABASE IF NOT EXISTS EW_AIT_PUBMED_DB;
CREATE SCHEMA IF NOT EXISTS EW_AIT_PUBMED_DB.PUBMED;

USE DATABASE EW_AIT_PUBMED_DB;
USE SCHEMA PUBMED;
