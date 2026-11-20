-- ============================================================================
-- Rename "owner" to "administrator" (register item D-07, option b)
-- ============================================================================
-- DRAFT: not yet run against any database. Take a backup, run on staging first,
-- and deploy together with the matching web code change (same branch).
--
-- 1. trees.owner_id            -> trees.administrator_id
-- 2. tree_role value 'owner'   -> 'administrator'
-- 3. SQL/plpgsql functions keep their source as text, so a column rename does
--    not reach them. Every public function that reads trees.owner_id or compares
--    a tree role with 'owner' is re-created with the new names.
-- Policies, views, indexes and constraints follow a rename automatically.
-- Left unchanged on purpose: private_items.owner_id (a different table); the
-- audit label 'owner' written by the link RPCs; ownership_nature values.
-- The migration aborts (and rolls back) if any function cannot be re-created.
-- ============================================================================

ALTER TABLE public.trees RENAME COLUMN owner_id TO administrator_id;
ALTER TYPE public.tree_role RENAME VALUE 'owner' TO 'administrator';

DO $$
DECLARE
  r record;
  newdef text;
  n int := 0;
  failures text := '';
BEGIN
  FOR r IN
    SELECT p.oid, p.proname, pg_get_functiondef(p.oid) AS def
    FROM pg_proc p
    JOIN pg_namespace ns ON ns.oid = p.pronamespace
    WHERE ns.nspname = 'public'
      AND p.prokind = 'f'
      AND (p.prosrc ~ '\mowner_id\M' OR p.prosrc ~ '''owner''')
  LOOP
    IF r.def ~* 'private_items' THEN
      RAISE WARNING 'skipped (private_items): %', r.proname;
      CONTINUE;
    END IF;

    newdef := regexp_replace(r.def, '\mowner_id\M', 'administrator_id', 'g');
    -- only tree-role comparisons: role IN ('owner', ...), role = 'owner'
    newdef := regexp_replace(newdef, '''owner''(\s*,\s*''collaborator'')', '''administrator''\1', 'g');
    newdef := regexp_replace(newdef, '(role\s*=\s*)''owner''', '\1''administrator''', 'g');

    IF newdef <> r.def THEN
      BEGIN
        EXECUTE newdef;
        n := n + 1;
      EXCEPTION WHEN OTHERS THEN
        failures := failures || format(E'\n  %s: %s', r.proname, SQLERRM);
      END;
    ELSE
      RAISE WARNING 'mentions owner but unchanged, check by hand: %', r.proname;
    END IF;
  END LOOP;

  IF failures <> '' THEN
    RAISE EXCEPTION 'could not re-create these functions:%', failures;
  END IF;
  RAISE NOTICE 'functions re-created: %', n;
END
$$;
