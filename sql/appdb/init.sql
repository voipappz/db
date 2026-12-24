-- The app database PostgREST serves, and the roles it switches between.
-- Run by the `appdb-init` service on every start; every statement is safe to
-- repeat. psql variables: db (the database name), pw (authenticator's password),
-- env (the application's uuid in voipappz-api; may be empty), reader_pw (the
-- password voipappz-api reads the change queue with; may be empty).
--
-- The three roles carry the names an app written for Supabase already grants
-- to, so its row rules load unchanged:
--   anon           no token
--   authenticated  a signed-in user
--   service_role   the app's own server; bypasses row rules
-- `authenticator` is the only one that can log in. PostgREST connects as it and
-- switches to the role named in the token. NOINHERIT: until it switches, it can
-- do nothing.

SELECT format('CREATE ROLE %I NOLOGIN', r)
  FROM unnest(ARRAY['anon', 'authenticated']) AS r
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) \gexec
SELECT 'CREATE ROLE service_role NOLOGIN BYPASSRLS'
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') \gexec
SELECT 'CREATE ROLE authenticator LOGIN NOINHERIT'
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticator') \gexec
ALTER ROLE authenticator PASSWORD :'pw';
GRANT anon, authenticated, service_role TO authenticator;

-- A voipappz-api user login carries no role, but it does carry the user's
-- application: "environment_uuids": ["<uuid>"]. PostgREST is told to read the
-- role from there (PGRST_JWT_ROLE_CLAIM_KEY), so the role it switches to is
-- named by that uuid. Only this application's uuid exists as a role: a user of
-- any other application on this server is refused before a row rule runs.
-- It is a member of `authenticated`, so rules written TO authenticated apply.
SELECT format('CREATE ROLE %I NOLOGIN INHERIT', :'env')
 WHERE :'env' <> '' AND NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'env') \gexec
SELECT format('GRANT authenticated TO %I', :'env') WHERE :'env' <> '' \gexec
SELECT format('GRANT %I TO authenticator', :'env') WHERE :'env' <> '' \gexec

SELECT format('CREATE DATABASE %I', :'db')
 WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'db') \gexec

\connect :db

-- Who is calling, for row rules. PostgREST puts the verified token's claims in
-- request.jwt.claims. A voipappz-api login names the user `user_uuid`; a
-- Supabase-style token names it `sub`.
CREATE SCHEMA IF NOT EXISTS auth;

CREATE OR REPLACE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb
$$;

CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT nullif(coalesce(auth.jwt() ->> 'sub', auth.jwt() ->> 'user_uuid'), '')::uuid
$$;

CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$
  -- A signed-in user's database role is named by the application's uuid.
  SELECT CASE WHEN current_user IN ('anon', 'service_role') THEN current_user::text ELSE 'authenticated' END
$$;

-- Postgres lets EVERYONE run a new function, so PostgREST would serve it at
-- /rpc/<name> to a caller with no token; one that runs with its owner's rights
-- (SECURITY DEFINER) skips the row rules as well. From here a function is
-- callable only by the roles it is granted to. Applies to functions created
-- after this, by the role that runs this file.
ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
GRANT EXECUTE ON FUNCTION auth.jwt(), auth.uid(), auth.role() TO anon, authenticated, service_role;

GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

-- CHANGES FOR AUDIT. A table the app marks with `SELECT audit.watch('public.orders')`
-- puts each insert, update and delete on the pgmq queue `changes`, in the same
-- transaction, with the user and the application from the token. voipappz-api
-- reads the queue as `changes_reader`, stores each change as an event and
-- tells the application's browsers (its `app_database` Provider names this
-- database). Skipped whole on a db image without pgmq.
SELECT EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pgmq') AS has_pgmq \gset
\if :has_pgmq
CREATE EXTENSION IF NOT EXISTS pgmq;
SELECT pgmq.create('changes') WHERE NOT EXISTS (SELECT 1 FROM pgmq.list_queues() WHERE queue_name = 'changes');

CREATE SCHEMA IF NOT EXISTS audit;

-- Runs with its owner's rights: a user's save reaches the queue through this
-- trigger, and no user can read or write the queue itself.
CREATE OR REPLACE FUNCTION audit.enqueue() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  PERFORM pgmq.send('changes', jsonb_build_object(
    'table', tg_table_schema || '.' || tg_table_name, 'op', tg_op, 'at', now(),
    'user_uuid', auth.uid(), 'application', auth.jwt() -> 'environment_uuids' ->> 0,
    'new', CASE WHEN tg_op <> 'DELETE' THEN to_jsonb(new) END,
    'old', CASE WHEN tg_op <> 'INSERT' THEN to_jsonb(old) END));
  RETURN coalesce(new, old);
END $$;

CREATE OR REPLACE FUNCTION audit.watch(tbl regclass) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE format('DROP TRIGGER IF EXISTS audit_changes ON %s', tbl);
  EXECUTE format('CREATE TRIGGER audit_changes AFTER INSERT OR UPDATE OR DELETE ON %s FOR EACH ROW EXECUTE FUNCTION audit.enqueue()', tbl);
END $$;

-- The queue's only reader. It can take messages off the queue and nothing else.
SELECT 'CREATE ROLE changes_reader LOGIN'
 WHERE :'reader_pw' <> '' AND NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'changes_reader') \gexec
SELECT format('ALTER ROLE changes_reader PASSWORD %L', :'reader_pw') WHERE :'reader_pw' <> '' \gexec
SELECT format('GRANT CONNECT ON DATABASE %I TO changes_reader', :'db') WHERE :'reader_pw' <> '' \gexec
SELECT g FROM unnest(ARRAY[
  'GRANT USAGE ON SCHEMA pgmq TO changes_reader',
  'GRANT SELECT, UPDATE, DELETE ON pgmq.q_changes TO changes_reader',
  'GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA pgmq TO changes_reader']) AS g
 WHERE :'reader_pw' <> '' \gexec
\endif
