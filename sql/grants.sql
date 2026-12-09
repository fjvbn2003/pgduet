-- pgduet: one-time privilege setup so that pgduet runs as a role that is NOT
-- a superuser. Run it once on EACH node, as a superuser (the statements below
-- that grant REPLICATION and pg_create_subscription need one), connected to
-- the database pgduet will manage:
--
--   psql -d app -v role=pgduet -f sql/grants.sql
--   psql -d app -v role=pgduet -v owner=app_owner -f sql/grants.sql
--
-- Variables
--   role    the role pgduet runs as and the peer logs in as (default: pgduet)
--   owner   optional: a role that owns the application tables. The pgduet role
--           is made a member of it, which gives it the owner's privileges
--           (needed to add columns and triggers). Leave it out when the pgduet
--           role owns the tables itself, which is the simpler and safer setup
--           (docs/unprivileged.md, "Who owns the tables").
--
-- The script sets no password: it would end up in your shell history. Set it
-- afterwards with \password <role> in psql (it prompts and sends only a hash).
-- It is idempotent: running it again changes nothing.
--
-- What each statement is for (PostgreSQL 16 documentation, section 31.9
-- "Logical Replication: Security", and CREATE ROLE / CREATE SUBSCRIPTION):
--   LOGIN REPLICATION          the peer logs in with this role to stream changes
--                              and to create and drop its replication slot here
--   pg_create_subscription     CREATE SUBSCRIPTION by a non-superuser
--   CREATE ON DATABASE         CREATE SCHEMA pgduet, CREATE PUBLICATION,
--                              CREATE SUBSCRIPTION
--   USAGE, CREATE ON public    tables created by "pgduet ddl" and by
--                              "init --copy-schema" (PostgreSQL 15 and later no
--                              longer let every role create in public)

\set ON_ERROR_STOP on
\if :{?role}
\else
  \set role pgduet
\endif

SELECT format('CREATE ROLE %I LOGIN REPLICATION', :'role')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'role') \gexec

-- an existing role keeps its password; only the two attributes are added
SELECT format('ALTER ROLE %I LOGIN REPLICATION', :'role') \gexec

-- the pgduet role must not be a superuser, or this whole setup is moot
SELECT CASE WHEN rolsuper THEN 'WARNING: role ' || rolname || ' is a superuser; this script grants nothing it does not already have'
            ELSE 'role ' || rolname || ': LOGIN ' || rolcanlogin || ', REPLICATION ' || rolreplication END AS role_state
FROM pg_roles WHERE rolname = :'role';

SELECT format('GRANT pg_create_subscription TO %I', :'role') \gexec
SELECT format('GRANT CREATE ON DATABASE %I TO %I', current_database(), :'role') \gexec
SELECT format('GRANT USAGE, CREATE ON SCHEMA public TO %I', :'role')
WHERE to_regnamespace('public') IS NOT NULL \gexec

\if :{?owner}
-- INHERIT so ownership checks pass, SET so the apply worker (run_as_owner =
-- false, the default) can switch to the table owner. Both are the defaults of
-- GRANT role TO role in PostgreSQL 16; they are spelled out to be explicit.
SELECT format('GRANT %I TO %I WITH INHERIT TRUE, SET TRUE', :'owner', :'role') \gexec
\endif

-- What the role can do now, for the record
SELECT has_database_privilege(:'role', current_database(), 'CREATE') AS create_on_database,
       pg_has_role(:'role', 'pg_create_subscription', 'USAGE') AS create_subscription,
       (SELECT rolreplication FROM pg_roles WHERE rolname = :'role') AS replication;
