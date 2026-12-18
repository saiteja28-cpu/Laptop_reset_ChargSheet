
-- ChargSheet Stage 4: Groups and expense splitting
-- Preserve existing Stage 3 repayment functions.
-- Run only after reviewing and validating this migration.

-- =====================================================
-- 1. Create a group; creator becomes its first member
-- =====================================================

CREATE OR REPLACE FUNCTION public.create_group(
  p_name text,
  p_description text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_group_id uuid;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'You must be signed in.';
  END IF;

  IF p_name IS NULL OR length(trim(p_name)) = 0 THEN
    RAISE EXCEPTION 'Group name is required.';
  END IF;

  INSERT INTO public.groups (name, description, created_by)
  VALUES (
    trim(p_name),
    nullif(trim(coalesce(p_description, '')), ''),
    v_user_id
  )
  RETURNING id INTO v_group_id;

  INSERT INTO public.group_members (group_id, user_id)
  VALUES (v_group_id, v_user_id);

  RETURN v_group_id;
END;
$$;


-- =====================================================
-- 2. Add a group member; creator or admin only
-- =====================================================

CREATE OR REPLACE FUNCTION public.add_group_member(
  p_group_id uuid,
  p_user_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'You must be signed in.';
  END IF;

  IF p_group_id IS NULL OR p_user_id IS NULL THEN
    RAISE EXCEPTION 'Group and user are required.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.groups g
    WHERE g.id = p_group_id
      AND (
        g.created_by = v_user_id
        OR EXISTS (
          SELECT 1
          FROM public.user_roles ur
          WHERE ur.user_id = v_user_id
            AND ur.role = 'admin'
        )
      )
  ) THEN
    RAISE EXCEPTION 'You are not authorized to manage this group.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.id = p_user_id
  ) THEN
    RAISE EXCEPTION 'Registered user not found.';
  END IF;

  INSERT INTO public.group_members (group_id, user_id)
  VALUES (p_group_id, p_user_id)
  ON CONFLICT (group_id, user_id) DO NOTHING;
END;
$$;


-- =====================================================
-- 3. Remove a group member; creator or admin only
-- =====================================================

CREATE OR REPLACE FUNCTION public.remove_group_member(
  p_group_id uuid,
  p_user_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_creator_id uuid;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'You must be signed in.';
  END IF;

  IF p_group_id IS NULL OR p_user_id IS NULL THEN
    RAISE EXCEPTION 'Group and user are required.';
  END IF;

  SELECT g.created_by
  INTO v_creator_id
  FROM public.groups g
  WHERE g.id = p_group_id
    AND (
      g.created_by = v_user_id
      OR EXISTS (
        SELECT 1
        FROM public.user_roles ur
        WHERE ur.user_id = v_user_id
          AND ur.role = 'admin'
      )
    );

  IF NOT FOUND THEN
    RAISE EXCEPTION 'You are not authorized to manage this group.';
  END IF;

  IF p_user_id = v_creator_id THEN
    RAISE EXCEPTION 'The group creator cannot be removed.';
  END IF;

  DELETE FROM public.group_members
  WHERE group_id = p_group_id
    AND user_id = p_user_id;
END;
$$;


-- =====================================================
-- 4. List groups the signed-in user belongs to
-- =====================================================

CREATE OR REPLACE FUNCTION public.get_my_groups()
RETURNS TABLE (
  group_id uuid,
  group_name text,
  description text,
  created_by uuid,
  is_creator boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'You must be signed in.';
  END IF;

  RETURN QUERY
  SELECT
    g.id,
    g.name,
    g.description,
    g.created_by,
    (g.created_by = v_user_id)
  FROM public.groups g
  WHERE EXISTS (
    SELECT 1
    FROM public.group_members gm
    WHERE gm.group_id = g.id
      AND gm.user_id = v_user_id
  )
  ORDER BY g.name;
END;
$$;


-- =====================================================
-- 5. List group members
-- Caller must belong to the group or be an admin.
-- Only basic profile information is returned.
-- =====================================================

CREATE OR REPLACE FUNCTION public.get_group_members(
  p_group_id uuid
)
RETURNS TABLE (
  user_id uuid,
  display_name text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'You must be signed in.';
  END IF;

  IF p_group_id IS NULL THEN
    RAISE EXCEPTION 'Select a group.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.groups g
    WHERE g.id = p_group_id
  ) THEN
    RAISE EXCEPTION 'Group not found.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.group_members gm
    WHERE gm.group_id = p_group_id
      AND gm.user_id = v_user_id
  )
  AND NOT EXISTS (
    SELECT 1
    FROM public.user_roles ur
    WHERE ur.user_id = v_user_id
      AND ur.role = 'admin'
  ) THEN
    RAISE EXCEPTION 'You are not authorized to view this group.';
  END IF;

  RETURN QUERY
  SELECT
    p.id,
    coalesce(
      to_jsonb(p)->>'display_name',
      to_jsonb(p)->>'full_name',
      to_jsonb(p)->>'name',
      'Member'
    )::text
  FROM public.group_members gm
  JOIN public.profiles p ON p.id = gm.user_id
  WHERE gm.group_id = p_group_id
  ORDER BY 2, p.id;
END;
$$;


-- =====================================================
-- 6. Create a shared expense and generate ChargeSheets
--
-- p_participant_ids includes everyone sharing the cost,
-- including the initial payer.
--
-- p_split_type: 'equal' or 'custom'
--
-- p_custom_splits example:
-- [
--   {"user_id":"UUID-1","amount":100.00},
--   {"user_id":"UUID-2","amount":50.00}
-- ]
--
-- The creator need not be a participant.
-- Individual expenses can include any registered users,
-- regardless of their group memberships.
-- =====================================================

CREATE OR REPLACE FUNCTION public.create_shared_expense(
  p_title text,
  p_description text,
  p_total_amount numeric,
  p_expense_type text,
  p_group_id uuid,
  p_payer_id uuid,
  p_participant_ids uuid[],
  p_split_type text,
  p_custom_splits jsonb DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_expense_id uuid;
  v_participant_count integer;
  v_custom_count integer;
  v_custom_sum numeric;
  v_total_cents bigint;
  v_base_cents bigint;
  v_remainder bigint;
  v_index bigint := 0;
  v_participant_id uuid;
  v_amount numeric(12,2);
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'You must be signed in.';
  END IF;

  IF p_title IS NULL OR length(trim(p_title)) = 0 THEN
    RAISE EXCEPTION 'Expense title is required.';
  END IF;

  IF p_total_amount IS NULL
     OR p_total_amount <= 0
     OR p_total_amount <> round(p_total_amount, 2)
     OR p_total_amount > 9999999999.99 THEN
    RAISE EXCEPTION
      'Enter a valid positive amount with at most two decimal places.';
  END IF;

  IF p_expense_type IS NULL
     OR p_expense_type NOT IN ('individual', 'group') THEN
    RAISE EXCEPTION 'Invalid expense type.';
  END IF;

  IF p_split_type IS NULL
     OR p_split_type NOT IN ('equal', 'custom') THEN
    RAISE EXCEPTION 'Split type must be equal or custom.';
  END IF;

  IF p_payer_id IS NULL THEN
    RAISE EXCEPTION 'Select the initial payer.';
  END IF;

  IF p_participant_ids IS NULL
     OR cardinality(p_participant_ids) = 0
     OR array_position(p_participant_ids, NULL) IS NOT NULL THEN
    RAISE EXCEPTION 'Select at least one participant.';
  END IF;

  IF cardinality(p_participant_ids) <>
     (
       SELECT count(DISTINCT selected.user_id)
       FROM unnest(p_participant_ids) AS selected(user_id)
     ) THEN
    RAISE EXCEPTION 'Duplicate participants are not allowed.';
  END IF;

  v_participant_count := cardinality(p_participant_ids);

  IF NOT (p_payer_id = ANY(p_participant_ids)) THEN
    RAISE EXCEPTION
      'The initial payer must be included among the participants.';
  END IF;

  -- Group expenses: creator and participants must be members.
  IF p_expense_type = 'group' THEN
    IF p_group_id IS NULL THEN
      RAISE EXCEPTION 'Select a group.';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.group_members gm
      WHERE gm.group_id = p_group_id
        AND gm.user_id = v_user_id
    ) THEN
      RAISE EXCEPTION 'You must belong to the selected group.';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM unnest(p_participant_ids) AS selected(user_id)
      WHERE NOT EXISTS (
        SELECT 1
        FROM public.group_members gm
        WHERE gm.group_id = p_group_id
          AND gm.user_id = selected.user_id
      )
    ) THEN
      RAISE EXCEPTION
        'Every group-expense participant must belong to the group.';
    END IF;
  ELSE
    IF p_group_id IS NOT NULL THEN
      RAISE EXCEPTION 'Individual expenses cannot have a group.';
    END IF;
  END IF;

  -- Every selected participant must be registered.
  IF EXISTS (
    SELECT 1
    FROM unnest(p_participant_ids) AS selected(user_id)
    WHERE NOT EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE p.id = selected.user_id
    )
  ) THEN
    RAISE EXCEPTION 'One or more selected users do not exist.';
  END IF;

  -- Validate custom split JSON before inserting anything.
  -- Check the JSON type BEFORE calling jsonb_array_length().
  IF p_split_type = 'custom' THEN
    IF p_custom_splits IS NULL
       OR jsonb_typeof(p_custom_splits) IS DISTINCT FROM 'array' THEN
      RAISE EXCEPTION
        'Custom splits must be a JSON array.';
    END IF;

    IF jsonb_array_length(p_custom_splits) <> v_participant_count THEN
      RAISE EXCEPTION
        'Provide one custom amount for each participant.';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM jsonb_array_elements(p_custom_splits) AS j(item)
      WHERE jsonb_typeof(j.item) <> 'object'
         OR NOT (j.item ? 'user_id')
         OR NOT (j.item ? 'amount')
         OR jsonb_typeof(j.item->'user_id') <> 'string'
         OR length(trim(j.item->>'user_id')) = 0
         OR jsonb_typeof(j.item->'amount') <> 'number'
    ) THEN
      RAISE EXCEPTION
        'Each custom split needs a valid user_id and numeric amount.';
    END IF;

    -- Validate UUID text before casting.
    IF EXISTS (
      SELECT 1
      FROM jsonb_array_elements(p_custom_splits) AS j(item)
      WHERE (j.item->>'user_id') !~
        '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    ) THEN
      RAISE EXCEPTION 'A custom split contains an invalid user ID.';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM jsonb_array_elements(p_custom_splits) AS j(item)
      WHERE NOT (
        (j.item->>'user_id')::uuid = ANY(p_participant_ids)
      )
    ) THEN
      RAISE EXCEPTION
        'Custom splits contain an unselected participant.';
    END IF;

    SELECT
      count(DISTINCT (j.item->>'user_id')::uuid),
      coalesce(sum((j.item->>'amount')::numeric), 0)
    INTO v_custom_count, v_custom_sum
    FROM jsonb_array_elements(p_custom_splits) AS j(item);

    IF v_custom_count <> v_participant_count
       OR (
         SELECT count(*)
         FROM jsonb_array_elements(p_custom_splits)
       ) <> v_participant_count THEN
      RAISE EXCEPTION
        'Each participant must appear exactly once in custom splits.';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM jsonb_array_elements(p_custom_splits) AS j(item)
      WHERE (j.item->>'amount')::numeric < 0
         OR (j.item->>'amount')::numeric
            <> round((j.item->>'amount')::numeric, 2)
         OR (j.item->>'amount')::numeric > 9999999999.99
    ) THEN
      RAISE EXCEPTION
        'Custom amounts must be nonnegative and have at most two decimal places.';
    END IF;

    IF v_custom_sum <> p_total_amount THEN
      RAISE EXCEPTION
        'Custom split amounts must add up exactly to the total.';
    END IF;
  END IF;

  -- Create the expense only after validation succeeds.
  INSERT INTO public.expenses (
    title,
    description,
    total_amount,
    currency,
    expense_type,
    group_id,
    created_by,
    status
  )
  VALUES (
    trim(p_title),
    nullif(trim(coalesce(p_description, '')), ''),
    p_total_amount,
    'INR',
    p_expense_type,
    p_group_id,
    v_user_id,
    'submitted'
  )
  RETURNING id INTO v_expense_id;

  -- Save participants and their individual shares.
  IF p_split_type = 'equal' THEN
    v_total_cents := (p_total_amount * 100)::bigint;
    v_base_cents := v_total_cents / v_participant_count;
    v_remainder := v_total_cents % v_participant_count;

    FOR v_participant_id IN
      SELECT selected.user_id
      FROM unnest(p_participant_ids) AS selected(user_id)
      ORDER BY selected.user_id
    LOOP
      v_index := v_index + 1;

      -- Distribute leftover cents deterministically.
      v_amount := (
        v_base_cents
        + CASE WHEN v_index <= v_remainder THEN 1 ELSE 0 END
      ) / 100.0;

      INSERT INTO public.expense_participants (
        expense_id,
        user_id,
        included_in_split
      )
      VALUES (v_expense_id, v_participant_id, true);

      INSERT INTO public.expense_splits (
        expense_id,
        user_id,
        amount,
        split_type
      )
      VALUES (v_expense_id, v_participant_id, v_amount, 'equal');
    END LOOP;
  ELSE
    FOR v_participant_id IN
      SELECT selected.user_id
      FROM unnest(p_participant_ids) AS selected(user_id)
      ORDER BY selected.user_id
    LOOP
      SELECT (j.item->>'amount')::numeric
      INTO v_amount
      FROM jsonb_array_elements(p_custom_splits) AS j(item)
      WHERE (j.item->>'user_id')::uuid = v_participant_id;

      INSERT INTO public.expense_participants (
        expense_id,
        user_id,
        included_in_split
      )
      VALUES (v_expense_id, v_participant_id, true);

      INSERT INTO public.expense_splits (
        expense_id,
        user_id,
        amount,
        split_type
      )
      VALUES (v_expense_id, v_participant_id, v_amount, 'custom');
    END LOOP;
  END IF;

  -- The initial payer is the creditor.
  -- Other participants owe their shares to the payer.
  -- Never create a ChargeSheet for the payer against themselves
  -- or for a zero-value share.
  INSERT INTO public.charge_sheets (
    expense_id,
    payer_id,
    receiver_id,
    original_amount,
    status
  )
  SELECT
    v_expense_id,
    es.user_id,
    p_payer_id,
    es.amount,
    'pending'
  FROM public.expense_splits es
  WHERE es.expense_id = v_expense_id
    AND es.user_id <> p_payer_id
    AND es.amount > 0;

  RETURN v_expense_id;
END;
$$;


-- =====================================================
-- 7. Retrieve expense details securely
-- Explicitly return only intended expense fields.
-- =====================================================

CREATE OR REPLACE FUNCTION public.get_expense_details(
  p_expense_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_result jsonb;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'You must be signed in.';
  END IF;

  IF p_expense_id IS NULL THEN
    RAISE EXCEPTION 'Expense ID is required.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.expenses e
    WHERE e.id = p_expense_id
      AND (
        e.created_by = v_user_id
        OR EXISTS (
          SELECT 1
          FROM public.expense_participants ep
          WHERE ep.expense_id = e.id
            AND ep.user_id = v_user_id
        )
      )
  ) THEN
    RAISE EXCEPTION
      'Expense not found or you are not authorized to view it.';
  END IF;

  SELECT
    jsonb_build_object(
      'id', e.id,
      'title', e.title,
      'description', e.description,
      'total_amount', e.total_amount,
      'currency', e.currency,
      'expense_type', e.expense_type,
      'group_id', e.group_id,
      'created_by', e.created_by,
      'status', e.status,
      'created_at', e.created_at
    )
    ||
    jsonb_build_object(
      'participants',
      coalesce(
        (
          SELECT jsonb_agg(
            jsonb_build_object(
              'user_id', ep.user_id,
              'included_in_split', ep.included_in_split,
              'display_name',
                coalesce(
                  to_jsonb(p)->>'display_name',
                  to_jsonb(p)->>'full_name',
                  to_jsonb(p)->>'name',
                  'Member'
                )
            )
            ORDER BY ep.user_id
          )
          FROM public.expense_participants ep
          JOIN public.profiles p ON p.id = ep.user_id
          WHERE ep.expense_id = e.id
        ),
        '[]'::jsonb
      ),
      'splits',
      coalesce(
        (
          SELECT jsonb_agg(
            jsonb_build_object(
              'user_id', es.user_id,
              'amount', es.amount,
              'split_type', es.split_type
            )
            ORDER BY es.user_id
          )
          FROM public.expense_splits es
          WHERE es.expense_id = e.id
        ),
        '[]'::jsonb
      )
    )
  INTO v_result
  FROM public.expenses e
  WHERE e.id = p_expense_id;

  RETURN v_result;
END;
$$;


-- =====================================================
-- 8. Restrict execution to authenticated users
-- =====================================================

REVOKE ALL ON FUNCTION public.create_group(text, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_group(text, text)
  TO authenticated;

REVOKE ALL ON FUNCTION public.add_group_member(uuid, uuid)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.add_group_member(uuid, uuid)
  TO authenticated;

REVOKE ALL ON FUNCTION public.remove_group_member(uuid, uuid)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.remove_group_member(uuid, uuid)
  TO authenticated;

REVOKE ALL ON FUNCTION public.get_my_groups()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_groups()
  TO authenticated;

REVOKE ALL ON FUNCTION public.get_group_members(uuid)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_group_members(uuid)
  TO authenticated;

REVOKE ALL ON FUNCTION public.create_shared_expense(
  text, text, numeric, text, uuid, uuid, uuid[], text, jsonb
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_shared_expense(
  text, text, numeric, text, uuid, uuid, uuid[], text, jsonb
) TO authenticated;

REVOKE ALL ON FUNCTION public.get_expense_details(uuid)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_expense_details(uuid)
  TO authenticated;
