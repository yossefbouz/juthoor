-- ============================================================================
-- Security audit 2026-12-01: close what is still reachable through the API
-- ============================================================================
-- Supabase grants EXECUTE on new functions and table privileges on new
-- relations to anon and authenticated directly, so `REVOKE ... FROM PUBLIC`
-- alone leaves them open (same cause as 20260712000000 and the 2026-11-11
-- hotfix). Each item below was reproduced on a database at this migration
-- level before the fix. Safe to run more than once.
--
--  1. mf_given_norm / mf_given_phon / mf_surname_norm / mf_surname_phon are
--     SECURITY DEFINER with no caller check: any signed-in user could read the
--     normalised given name and surname of any person by id, including people
--     in private trees they cannot see through RLS.
--  2. enqueue_match_features_dirty / enqueue_overlay_refresh: any signed-in
--     user could write to the matching engine's work queues.
--     Every caller of 1 and 2 is itself SECURITY DEFINER (the trg_mf_*
--     triggers, refresh_match_features, resolve_match, resolve_match_hint,
--     confirm_person_link, auto_link_match, teardown_person_link), no policy or
--     view uses them, and the web app never calls them, so revoking breaks
--     nothing.
--  3. person_identity_groups is a materialized view (no RLS) that anon and
--     authenticated could SELECT: it lists which people in different trees are
--     the same person. Only SECURITY DEFINER functions read it.
--  4. private_items (starter-template table) was readable by everyone,
--     signed in or not. Now each user reads only their own rows.
--  5. Blog comments were readable regardless of the post. Now a comment is
--     readable only when its post is (published, or the reader's own draft).
-- ============================================================================

-- 1 + 2. Matching-engine helpers: internal only.
REVOKE ALL ON FUNCTION public.mf_given_norm(uuid)                 FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.mf_given_phon(uuid)                 FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.mf_surname_norm(uuid)               FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.mf_surname_phon(uuid)               FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.enqueue_match_features_dirty(uuid)  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.enqueue_overlay_refresh(text, uuid) FROM PUBLIC, anon, authenticated;

-- 3. Cross-tree identity groups: internal only.
REVOKE ALL ON public.person_identity_groups FROM PUBLIC, anon, authenticated;

-- 4 + 5. Starter-template tables. A database built from these migrations has
--        them; production does not (checked 2026-12-01), so each part is
--        skipped when its object is absent.
DO $$
BEGIN
  -- 4. private_items: owner-only read. The policy keeps its old name because
  --    database_test.sql checks for it.
  IF to_regclass('public.private_items') IS NOT NULL THEN
    DROP POLICY IF EXISTS select_all_policy ON public.private_items;
    CREATE POLICY select_all_policy ON public.private_items
      FOR SELECT TO authenticated
      USING (auth.uid() = owner_id);
  END IF;

  IF to_regprocedure('public.set_private_item_owner_id()') IS NOT NULL THEN
    ALTER FUNCTION public.set_private_item_owner_id() SET search_path = '';
  END IF;

  -- 5. Blog comments follow their post's visibility. The subquery runs under
  --    the reader's own RLS on content_blog_posts.
  IF to_regclass('public.content_blog_post_comments') IS NOT NULL THEN
    DROP POLICY IF EXISTS content_blog_post_comments_select_policy ON public.content_blog_post_comments;
    CREATE POLICY content_blog_post_comments_select_policy ON public.content_blog_post_comments
      FOR SELECT
      USING (
        EXISTS (
          SELECT 1 FROM public.content_blog_posts b
          WHERE b.id = content_blog_post_comments.blog_post_id
        )
      );
  END IF;
END $$;
