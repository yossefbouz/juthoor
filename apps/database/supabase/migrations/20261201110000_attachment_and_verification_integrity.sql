-- ============================================================================
-- Security audit 2026-12-01, part 2: integrity of attachments, identity
-- verification, relationship flags, and anonymous search
-- ============================================================================
-- Each item was reproduced on a database at this migration level before the
-- fix (see the audit report). Safe to run more than once.
--
--  1. person_attachments.storage_path was not tied to the row. A signed-in
--     user could record an attachment on a person in their own tree with the
--     path of another family's file; can_delete_attachment_object and
--     pa_storage_read then treated them as its uploader, so they could delete
--     it (and read an identity scan whose path they knew). pa_update also let
--     an uploader move a row to any person, or change its path or uploader.
--     Now, for API callers: the path's person folder must be the row's person
--     ({tree}/{person}/{file}, the convention the app already uses), and
--     person_id, storage_path and uploaded_by cannot change after insert.
--     SECURITY DEFINER functions and the service role are not restricted.
--  2. pa_storage_insert compared the tree id with storage.foldername(t.name),
--     the TREE's name, not the object's. The owner/collaborator branch never
--     matched for a normally named tree, and a user who renamed their tree to
--     "<its id>/x" could upload into any folder of the bucket.
--  3. identity_verifications: a user could insert their own row already
--     marked approved, or pointing at another user's document. A new request
--     must now be pending, unreviewed, and use a document in the user's folder.
--  4. relationship_disputes: any viewer of a tree could insert a row directly
--     with status 'validated' or 'resolved'. The app only writes through
--     raise_relationship_dispute / validate_relationship (SECURITY DEFINER),
--     so the direct insert rule is removed.
--  5. search_master_tree was callable without signing in and returned people
--     in private trees (person id, tree id, per-field match breakdown). Both
--     callers in the app are behind sign-in, so anon loses EXECUTE.
-- ============================================================================

-- 1. Attachments ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.person_attachments_path_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  -- Only direct API writes. Inside a SECURITY DEFINER function current_user
  -- is the function owner, so internal maintenance is unaffected.
  IF current_user NOT IN ('anon', 'authenticated') THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF split_part(NEW.storage_path, '/', 2) IS DISTINCT FROM NEW.person_id::text THEN
      RAISE EXCEPTION 'storage_path must be {tree}/{person}/{file} for this person'
        USING ERRCODE = '42501';
    END IF;
  ELSIF NEW.person_id IS DISTINCT FROM OLD.person_id
     OR NEW.storage_path IS DISTINCT FROM OLD.storage_path
     OR NEW.uploaded_by IS DISTINCT FROM OLD.uploaded_by THEN
    RAISE EXCEPTION 'person_id, storage_path and uploaded_by of an attachment cannot be changed'
      USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_person_attachments_path_guard ON public.person_attachments;
CREATE TRIGGER trg_person_attachments_path_guard
  BEFORE INSERT OR UPDATE ON public.person_attachments
  FOR EACH ROW EXECUTE FUNCTION public.person_attachments_path_guard();

-- 2. Storage upload rule: same rule as 20261107175000, with the object's own
--    name spelled out so it cannot resolve to trees.name.
DROP POLICY IF EXISTS "pa_storage_insert" ON storage.objects;
CREATE POLICY "pa_storage_insert" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'person-attachments'
    AND (
      public.is_admin()
      OR public.is_record_owner(((storage.foldername(storage.objects.name))[2])::uuid)
      OR public.can_edit_optional_person_fields(((storage.foldername(storage.objects.name))[2])::uuid)
      OR EXISTS (
        SELECT 1 FROM public.trees t
        WHERE t.id::text = (storage.foldername(storage.objects.name))[1]
          AND (
            t.owner_id = auth.uid()
            OR EXISTS (
              SELECT 1 FROM public.tree_members tm
              WHERE tm.tree_id = t.id
                AND tm.user_id = auth.uid()
                AND tm.status = 'approved'
                AND tm.role IN ('owner','collaborator')
            )
          )
      )
    )
  );

-- 3. Identity verification requests start pending and unreviewed.
DROP POLICY IF EXISTS idv_insert_own ON public.identity_verifications;
CREATE POLICY idv_insert_own ON public.identity_verifications
  FOR INSERT TO authenticated
  WITH CHECK (
    user_id = auth.uid()
    AND status = 'pending'
    AND reviewed_by IS NULL
    AND reviewed_at IS NULL
    AND reviewer_note IS NULL
    AND id_document_path LIKE auth.uid()::text || '/%'
  );

-- 4. Relationship flags are written only through the RPCs.
DROP POLICY IF EXISTS relationship_disputes_insert ON public.relationship_disputes;

-- 5. Search needs a signed-in caller.
DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'search_master_tree'
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', r.sig);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', r.sig);
  END LOOP;
END $$;
