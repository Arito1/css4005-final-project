-- Run once by pg-bootstrap on a new primary, as the postgres superuser.
-- Passwords come from SSM Parameter Store through environment variables.
-- The passwordcheck module is already loaded, so a weak password would stop this script.
\getenv admin_pw ADMIN_PW
\getenv rw_pw RW_PW
\getenv ro_pw RO_PW
\getenv repl_pw REPL_PW

CREATE ROLE admin      LOGIN PASSWORD :'admin_pw' CONNECTION LIMIT 5;   -- owns the schema, not used by the app
CREATE ROLE app_rw     LOGIN PASSWORD :'rw_pw'    CONNECTION LIMIT 80;  -- the app: data only, no DDL
CREATE ROLE app_ro     LOGIN PASSWORD :'ro_pw'    CONNECTION LIMIT 10;  -- reports, also on the replica
CREATE ROLE replicator LOGIN PASSWORD :'repl_pw'  REPLICATION CONNECTION LIMIT 5;

CREATE DATABASE campus OWNER admin;
REVOKE ALL ON DATABASE campus FROM PUBLIC;
GRANT CONNECT ON DATABASE campus TO app_rw, app_ro;

\connect campus
SET ROLE admin;

-- Same columns as the Item model in app/db.py. The app finds the table and creates nothing.
CREATE TABLE items (
    id              SERIAL PRIMARY KEY,
    title           VARCHAR(200) NOT NULL,
    description     TEXT NOT NULL,
    created_at      TIMESTAMP NOT NULL,
    attachment_key  VARCHAR(300),
    attachment_name VARCHAR(200),
    attachment_type VARCHAR(100)
);

GRANT USAGE ON SCHEMA public TO app_rw, app_ro;
GRANT SELECT, INSERT, UPDATE, DELETE ON items TO app_rw;
GRANT USAGE ON SEQUENCE items_id_seq TO app_rw;
GRANT SELECT ON items TO app_ro;
