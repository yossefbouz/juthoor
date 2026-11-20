-- ============================================================================
-- Marriage limits at the database layer (register item D-18)
-- ============================================================================
-- DRAFT: not yet run against any database. Review and test on staging first.
--
-- The application already refuses these unions (apps/web/src/lib/tree/marriageRules.ts).
-- This trigger repeats the two count rules so that GEDCOM imports and direct API
-- writes cannot bypass them:
--   * a woman may have at most ONE concurrent husband
--   * a man may have at most FOUR concurrent wives
-- Same-sex unions are permitted and are not counted against either limit.
-- A union is not concurrent when it is dissolved (DIV event or notes = 'dissolved')
-- or when the other partner is no longer living. Historic unions of people who are
-- not living are never blocked, so importing old trees keeps working.
-- Existing rows are not re-checked; only inserts and partner changes are.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.enforce_marriage_limits()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  g1 public.gender_type;
  g2 public.gender_type;
  v_man uuid;
  v_woman uuid;
  n int;
BEGIN
  IF NEW.partner1_id IS NULL OR NEW.partner2_id IS NULL THEN
    RETURN NEW;
  END IF;
  IF NEW.notes IS NOT DISTINCT FROM 'dissolved' THEN
    RETURN NEW;
  END IF;

  SELECT gender INTO g1 FROM public.persons WHERE id = NEW.partner1_id;
  SELECT gender INTO g2 FROM public.persons WHERE id = NEW.partner2_id;

  IF g1 = 'M' AND g2 = 'F' THEN
    v_man := NEW.partner1_id; v_woman := NEW.partner2_id;
  ELSIF g1 = 'F' AND g2 = 'M' THEN
    v_man := NEW.partner2_id; v_woman := NEW.partner1_id;
  ELSE
    RETURN NEW;  -- same-sex or unknown gender: no count limits
  END IF;

  -- Historic union: if either partner is not living this is not a concurrent marriage.
  IF NOT public.is_person_living(v_man) OR NOT public.is_person_living(v_woman) THEN
    RETURN NEW;
  END IF;

  -- Woman: other living, undissolved husbands.
  SELECT count(*) INTO n
  FROM public.families f
  JOIN public.persons sp
    ON sp.id = CASE WHEN f.partner1_id = v_woman THEN f.partner2_id ELSE f.partner1_id END
  WHERE f.id <> NEW.id
    AND v_woman IN (f.partner1_id, f.partner2_id)
    AND sp.id <> v_man
    AND sp.gender = 'M'
    AND f.notes IS DISTINCT FROM 'dissolved'
    AND NOT EXISTS (SELECT 1 FROM public.events e WHERE e.family_id = f.id AND e.event_type = 'DIV')
    AND public.is_person_living(sp.id);
  IF n >= 1 THEN
    RAISE EXCEPTION 'woman_already_married: a woman cannot have more than one husband at the same time'
      USING ERRCODE = 'check_violation';
  END IF;

  -- Man: other living, undissolved wives (limit four including this one).
  SELECT count(*) INTO n
  FROM public.families f
  JOIN public.persons sp
    ON sp.id = CASE WHEN f.partner1_id = v_man THEN f.partner2_id ELSE f.partner1_id END
  WHERE f.id <> NEW.id
    AND v_man IN (f.partner1_id, f.partner2_id)
    AND sp.id <> v_woman
    AND sp.gender = 'F'
    AND f.notes IS DISTINCT FROM 'dissolved'
    AND NOT EXISTS (SELECT 1 FROM public.events e WHERE e.family_id = f.id AND e.event_type = 'DIV')
    AND public.is_person_living(sp.id);
  IF n >= 4 THEN
    RAISE EXCEPTION 'man_four_wives: a man cannot have more than four wives at the same time'
      USING ERRCODE = 'check_violation';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_enforce_marriage_limits ON public.families;
CREATE TRIGGER trg_enforce_marriage_limits
  BEFORE INSERT OR UPDATE OF partner1_id, partner2_id, notes ON public.families
  FOR EACH ROW EXECUTE FUNCTION public.enforce_marriage_limits();
