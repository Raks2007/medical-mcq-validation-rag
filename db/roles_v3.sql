-- =============================================================================
-- Medical MCQ Validation and RAG Generation System
-- Roles and database-level privileges for schema V3
--
-- Run ONCE per database, as a superuser (or a role with CREATEROLE that also
-- owns the database), BEFORE db/schema_v3.sql:
--
--   psql -v ON_ERROR_STOP=1 -d mcq -f db/roles_v3.sql
--   psql -v ON_ERROR_STOP=1 -1 -d mcq -f db/schema_v3.sql
--
-- Role model
--   mcq_owner  NOLOGIN, not superuser. Owns every table and function in the
--              schema. SECURITY DEFINER functions run as this role. Used only
--              for migrations and privileged maintenance (via SET ROLE).
--   mcq_app    NOLOGIN group role for the FastAPI service and the workers.
--              Gets only the table/column/function privileges granted at the
--              end of schema_v3.sql. Login roles are created as members, e.g.
--                CREATE ROLE mcq_api LOGIN IN ROLE mcq_app;
--                \password mcq_api
--
-- Neither role may be a superuser or have BYPASSRLS: superusers and table
-- owners can disable triggers, which would void the schema's guarantees.
-- =============================================================================

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mcq_owner') THEN
        CREATE ROLE mcq_owner NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mcq_app') THEN
        CREATE ROLE mcq_app NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
    END IF;
END;
$$;

-- Fail loudly if an existing role was set up unsafely.
DO $$
DECLARE
    r RECORD;
BEGIN
    FOR r IN SELECT rolname FROM pg_roles
             WHERE rolname IN ('mcq_owner', 'mcq_app') AND (rolsuper OR rolbypassrls) LOOP
        RAISE EXCEPTION 'role % must not be SUPERUSER or BYPASSRLS', r.rolname;
    END LOOP;
    IF pg_has_role('mcq_app', 'mcq_owner', 'MEMBER') THEN
        RAISE EXCEPTION 'mcq_app must not be a member of mcq_owner';
    END IF;
END;
$$;

-- Extensions need elevated privileges; create them here so schema_v3.sql
-- can run entirely as mcq_owner.
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- Schema access. Nobody but mcq_owner may create objects in public, so a
-- SECURITY DEFINER function's search_path (pg_catalog, public, pg_temp)
-- cannot be hijacked by an object planted by another role.
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE, CREATE ON SCHEMA public TO mcq_owner;
GRANT USAGE ON SCHEMA public TO mcq_app;
