-- ChargSheet Stage 4 patch: allow the payer to be excluded from the split.
-- Participants represent only people sharing the cost. The payer is independent.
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
    RAISE EXCEPTION 'Enter a valid positive amount with at most two decimal places.';
  END IF;

  IF p_expense_type NOT IN ('individual', 'group') THEN
    RAISE EXCEPTION 'Invalid expense type.';
  END IF;

  IF p_split_type NOT IN ('equal', 'custom') THEN
    RAISE EXCEPTION 'Split type must be equal or custom.';
  END IF;

  IF p_participant_ids IS NULL
     OR cardinality(p_participant_ids) = 0
     OR array_position(p_participant_ids, NULL) IS NOT NULL THEN
    RAISE EXCEPTION 'Select at least one participant.';
  END IF;

  IF cardinality(p_participant_ids) <>
     (SELECT count(DISTINCT x)
      FROM unnest(p_participant_ids) AS t(x)) THEN
    RAISE EXCEPTION 'Duplicate participants are not allowed.';
  END IF;

  v_participant_count := cardinality(p_participant_ids);

  IF p_payer_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles p WHERE p.id = p_payer_id
  ) THEN
    RAISE EXCEPTION 'Select a registered user who paid the expense.';
  END IF;

  -- A group expense requires an existing group and the creator
  -- must belong to that group.
  IF p_expense_type = 'group' THEN
    IF p_group_id IS NULL THEN
      RAISE EXCEPTION 'Select a group.';
    END IF;

    IF NOT EXISTS (
      SELECT 1 FROM public.group_members gm
      WHERE gm.group_id = p_group_id
        AND gm.user_id = v_user_id
    ) THEN
      RAISE EXCEPTION 'You must belong to the selected group.';
    END IF;

    IF NOT EXISTS (
      SELECT 1 FROM public.group_members gm
      WHERE gm.group_id = p_group_id
        AND gm.user_id = p_payer_id
    ) THEN
      RAISE EXCEPTION 'The payer must belong to the selected group.';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM unnest(p_participant_ids) AS selected(user_id)
      WHERE NOT EXISTS (
        SELECT 1 FROM public.group_members gm
        WHERE gm.group_id = p_group_id
          AND gm.user_id = selected.user_id
      )
    ) THEN
      RAISE EXCEPTION 'Every group-expense participant must belong to the group.';
    END IF;
  ELSE
    IF p_group_id IS NOT NULL THEN
      RAISE EXCEPTION 'Individual expenses cannot have a group.';
    END IF;
  END IF;

  -- All selected participants and the payer must be registered.
  IF EXISTS (
    SELECT 1
    FROM unnest(p_participant_ids) AS selected(user_id)
    WHERE NOT EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id = selected.user_id
    )
  ) THEN
    RAISE EXCEPTION 'One or more selected users do not exist.';
  END IF;

  -- Custom amounts must contain exactly one entry per participant,
  -- with nonnegative amounts adding up to the expense total.
  IF p_split_type = 'custom' THEN
    IF p_custom_splits IS NULL
       OR jsonb_typeof(p_custom_splits) <> 'array'
       OR jsonb_array_length(p_custom_splits) <> v_participant_count THEN
      RAISE EXCEPTION 'Provide one custom amount for each participant.';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM jsonb_array_elements(p_custom_splits) AS j(item)
      WHERE jsonb_typeof(j.item) <> 'object'
         OR NOT (j.item ? 'user_id')
         OR NOT (j.item ? 'amount')
         OR jsonb_typeof(j.item->'amount') <> 'number'
    ) THEN
      RAISE EXCEPTION 'Each custom split needs a user_id and numeric amount.';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM jsonb_array_elements(p_custom_splits) AS j(item)
      WHERE (j.item->>'user_id')::uuid <> ALL(p_participant_ids)
    ) THEN
      RAISE EXCEPTION 'Custom splits contain an unselected participant.';
    END IF;

    SELECT count(DISTINCT (j.item->>'user_id')::uuid),
           coalesce(sum((j.item->>'amount')::numeric), 0)
    INTO v_custom_count, v_custom_sum
    FROM jsonb_array_elements(p_custom_splits) AS j(item);

    IF v_custom_count <> v_participant_count
       OR (SELECT count(*) FROM jsonb_array_elements(p_custom_splits))
          <> v_participant_count THEN
      RAISE EXCEPTION 'Each participant must appear exactly once in custom splits.';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM jsonb_array_elements(p_custom_splits) AS j(item)
      WHERE (j.item->>'amount')::numeric < 0
         OR (j.item->>'amount')::numeric <> round((j.item->>'amount')::numeric, 2)
    ) THEN
      RAISE EXCEPTION 'Custom amounts must be nonnegative with at most two decimal places.';
    END IF;

    IF v_custom_sum <> p_total_amount THEN
      RAISE EXCEPTION 'Custom split amounts must add up exactly to the total.';
    END IF;
  END IF;

  INSERT INTO public.expenses (
    title, description, total_amount, currency,
    expense_type, group_id, created_by, status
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

  -- Store the participants and their shares.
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

      v_amount := (
        v_base_cents +
        CASE WHEN v_index <= v_remainder THEN 1 ELSE 0 END
      ) / 100.0;

      INSERT INTO public.expense_participants (
        expense_id, user_id, included_in_split
      )
      VALUES (v_expense_id, v_participant_id, true);

      INSERT INTO public.expense_splits (
        expense_id, user_id, amount, split_type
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
        expense_id, user_id, included_in_split
      )
      VALUES (v_expense_id, v_participant_id, true);

      INSERT INTO public.expense_splits (
        expense_id, user_id, amount, split_type
      )
      VALUES (v_expense_id, v_participant_id, v_amount, 'custom');
    END LOOP;
  END IF;

  -- The payer is the receiver/creditor. Each other participant
  -- owes only their own share; the payer never owes themselves.
  INSERT INTO public.charge_sheets (
    expense_id, payer_id, receiver_id, original_amount, status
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


REVOKE ALL ON FUNCTION public.create_shared_expense(
  text, text, numeric, text, uuid, uuid, uuid[], text, jsonb
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_shared_expense(
  text, text, numeric, text, uuid, uuid, uuid[], text, jsonb
) TO authenticated;
