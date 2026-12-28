-- Online, timed GATE CE duels. Run once in Supabase SQL Editor.
-- Room transitions and answer grading are performed by authenticated RPCs.

CREATE TABLE IF NOT EXISTS public.duel_rooms (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code TEXT NOT NULL UNIQUE CHECK (code ~ '^[A-F0-9]{8}$'),
  host_user UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  guest_user UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  host_name TEXT NOT NULL DEFAULT 'Candidate',
  guest_name TEXT,
  subjects TEXT[] NOT NULL,
  question_ids TEXT[] NOT NULL,
  question_count INTEGER NOT NULL CHECK (question_count BETWEEN 1 AND 50),
  seconds_per_question INTEGER NOT NULL CHECK (seconds_per_question BETWEEN 10 AND 300),
  status TEXT NOT NULL DEFAULT 'waiting' CHECK (status IN ('waiting','active','completed','cancelled')),
  round_status TEXT NOT NULL DEFAULT 'answering' CHECK (round_status IN ('answering','revealing')),
  host_ready BOOLEAN NOT NULL DEFAULT FALSE,
  guest_ready BOOLEAN NOT NULL DEFAULT FALSE,
  current_question_index INTEGER NOT NULL DEFAULT 0,
  started_at TIMESTAMPTZ,
  current_question_started_at TIMESTAMPTZ,
  reveal_started_at TIMESTAMPTZ,
  completed_at TIMESTAMPTZ,
  expires_at TIMESTAMPTZ NOT NULL DEFAULT (now() + interval '30 minutes'),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (cardinality(subjects) > 0),
  CHECK (cardinality(question_ids) = question_count),
  CHECK (guest_user IS NULL OR guest_user <> host_user)
);
ALTER TABLE public.duel_rooms ADD COLUMN IF NOT EXISTS round_status TEXT NOT NULL DEFAULT 'answering';
ALTER TABLE public.duel_rooms ADD COLUMN IF NOT EXISTS current_question_index INTEGER NOT NULL DEFAULT 0;
ALTER TABLE public.duel_rooms ADD COLUMN IF NOT EXISTS current_question_started_at TIMESTAMPTZ;
ALTER TABLE public.duel_rooms ADD COLUMN IF NOT EXISTS reveal_started_at TIMESTAMPTZ;
ALTER TABLE public.duel_rooms ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT now();
ALTER TABLE public.duel_rooms ADD COLUMN IF NOT EXISTS expires_at TIMESTAMPTZ NOT NULL DEFAULT (now() + interval '30 minutes');
ALTER TABLE public.duel_rooms DROP CONSTRAINT IF EXISTS duel_rooms_status_check;
ALTER TABLE public.duel_rooms ADD CONSTRAINT duel_rooms_status_check CHECK (status IN ('waiting','active','completed','cancelled'));
ALTER TABLE public.duel_rooms DROP CONSTRAINT IF EXISTS duel_rooms_code_check;
ALTER TABLE public.duel_rooms ADD CONSTRAINT duel_rooms_code_check CHECK (code ~ '^[A-F0-9]{8}$');
ALTER TABLE public.duel_rooms DROP CONSTRAINT IF EXISTS duel_rooms_round_status_check;
ALTER TABLE public.duel_rooms ADD CONSTRAINT duel_rooms_round_status_check CHECK (round_status IN ('answering','revealing'));

CREATE TABLE IF NOT EXISTS public.duel_question_keys (
  room_id UUID NOT NULL REFERENCES public.duel_rooms(id) ON DELETE CASCADE,
  question_index INTEGER NOT NULL,
  question_id TEXT NOT NULL,
  question_type TEXT NOT NULL CHECK (question_type IN ('MCQ','MSQ','NAT')),
  answer_key JSONB NOT NULL,
  marks NUMERIC(8,3) NOT NULL DEFAULT 1,
  negative_marks NUMERIC(8,3) NOT NULL DEFAULT 0,
  PRIMARY KEY (room_id, question_index)
);

CREATE TABLE IF NOT EXISTS public.duel_join_limits (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  window_started_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  attempt_count INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS public.duel_answers (
  id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  room_id UUID NOT NULL REFERENCES public.duel_rooms(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  question_index INTEGER NOT NULL CHECK (question_index >= 0),
  selected_answer JSONB,
  answer_status TEXT NOT NULL DEFAULT 'answered' CHECK (answer_status IN ('answered','unanswered')),
  is_correct BOOLEAN NOT NULL DEFAULT FALSE,
  score NUMERIC(8,3) NOT NULL DEFAULT 0,
  time_ms INTEGER NOT NULL DEFAULT 0 CHECK (time_ms >= 0),
  submitted_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (room_id, user_id, question_index)
);
ALTER TABLE public.duel_answers ADD COLUMN IF NOT EXISTS answer_status TEXT NOT NULL DEFAULT 'answered';
ALTER TABLE public.duel_answers ADD COLUMN IF NOT EXISTS score NUMERIC(8,3) NOT NULL DEFAULT 0;
ALTER TABLE public.duel_answers DROP CONSTRAINT IF EXISTS duel_answers_answer_status_check;
ALTER TABLE public.duel_answers ADD CONSTRAINT duel_answers_answer_status_check CHECK (answer_status IN ('answered','unanswered'));

CREATE INDEX IF NOT EXISTS duel_rooms_host_idx ON public.duel_rooms (host_user, created_at DESC);
CREATE INDEX IF NOT EXISTS duel_rooms_guest_idx ON public.duel_rooms (guest_user, created_at DESC);
CREATE INDEX IF NOT EXISTS duel_answers_room_idx ON public.duel_answers (room_id, question_index);

ALTER TABLE public.duel_rooms ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.duel_question_keys ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.duel_join_limits ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.duel_answers ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "duel rooms: participants read" ON public.duel_rooms;
CREATE POLICY "duel rooms: participants read" ON public.duel_rooms
  FOR SELECT TO authenticated USING (auth.uid() = host_user OR auth.uid() = guest_user);

DROP POLICY IF EXISTS "duel keys: never direct read" ON public.duel_question_keys;
CREATE POLICY "duel keys: never direct read" ON public.duel_question_keys
  FOR SELECT TO authenticated USING (false);
DROP POLICY IF EXISTS "duel join limits: never direct access" ON public.duel_join_limits;
CREATE POLICY "duel join limits: never direct access" ON public.duel_join_limits
  FOR ALL TO authenticated USING (false) WITH CHECK (false);

DROP POLICY IF EXISTS "duel answers: own or revealed" ON public.duel_answers;
CREATE POLICY "duel answers: own or revealed" ON public.duel_answers
  FOR SELECT TO authenticated USING (
    user_id = auth.uid() OR EXISTS (
      SELECT 1 FROM public.duel_rooms r
      WHERE r.id = duel_answers.room_id
        AND (r.host_user = auth.uid() OR r.guest_user = auth.uid())
        AND (
          r.status = 'completed'
          OR (r.status = 'active' AND r.round_status = 'revealing'
              AND duel_answers.question_index = r.current_question_index)
        )
    )
  );

REVOKE ALL ON public.duel_rooms, public.duel_question_keys, public.duel_answers, public.duel_join_limits FROM anon, authenticated;
GRANT SELECT ON public.duel_rooms, public.duel_answers TO authenticated;
REVOKE ALL ON SEQUENCE public.duel_answers_id_seq FROM anon, authenticated;

DROP FUNCTION IF EXISTS public.create_duel(TEXT[], TEXT[], INTEGER, INTEGER);
CREATE OR REPLACE FUNCTION public.create_duel(
  p_subjects TEXT[], p_questions JSONB, p_seconds_per_question INTEGER
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_name TEXT;
  v_room public.duel_rooms;
  v_code TEXT;
  v_attempt INTEGER;
  v_count INTEGER;
  v_item JSONB;
  v_index INTEGER := 0;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Sign in to create a duel.'; END IF;
  IF jsonb_typeof(p_questions) <> 'array' THEN RAISE EXCEPTION 'The duel question set is invalid.'; END IF;
  v_count := coalesce(jsonb_array_length(p_questions), 0);
  IF coalesce(cardinality(p_subjects), 0) < 1 OR cardinality(p_subjects) > 15 THEN
    RAISE EXCEPTION 'Choose between one and fifteen subjects.';
  END IF;
  IF v_count < 1 OR v_count > 50 THEN RAISE EXCEPTION 'Choose between one and fifty questions.'; END IF;
  IF p_seconds_per_question IS NULL OR p_seconds_per_question < 10 OR p_seconds_per_question > 300 THEN
    RAISE EXCEPTION 'Choose a question timer between 10 and 300 seconds.';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_questions) AS item(value)
      WHERE value->>'id' IS NULL OR value->>'type' NOT IN ('MCQ','MSQ','NAT')
        OR value->'answer_key' IS NULL OR value->'answer_key' = 'null'::JSONB) THEN
    RAISE EXCEPTION 'The duel question set contains an invalid answer key.';
  END IF;
  IF (SELECT count(DISTINCT value->>'id') FROM jsonb_array_elements(p_questions) AS item(value)) <> v_count THEN
    RAISE EXCEPTION 'The duel question set contains duplicate questions.';
  END IF;
  SELECT CASE WHEN nullif(trim(display_name), '') IS NULL OR lower(trim(display_name)) = lower(coalesce(email, ''))
    THEN coalesce(nullif(split_part(coalesce(email, ''), '@', 1), ''), 'Candidate') ELSE trim(display_name) END INTO v_name
  FROM public.profiles WHERE id = v_uid;
  v_name := coalesce(v_name, 'Candidate');

  FOR v_attempt IN 1..10 LOOP
    v_code := upper(substr(md5(random()::TEXT || clock_timestamp()::TEXT), 1, 8));
    BEGIN
      INSERT INTO public.duel_rooms(code, host_user, host_name, subjects, question_ids, question_count, seconds_per_question)
      VALUES (v_code, v_uid, v_name, p_subjects,
      ARRAY(SELECT value->>'id' FROM jsonb_array_elements(p_questions) AS item(value)),
        v_count, p_seconds_per_question)
      RETURNING * INTO v_room;
      EXIT;
    EXCEPTION WHEN unique_violation THEN
      IF v_attempt = 10 THEN RAISE; END IF;
    END;
  END LOOP;
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_questions) LOOP
  INSERT INTO public.duel_question_keys(room_id, question_index, question_id, question_type, answer_key, marks, negative_marks)
    VALUES (v_room.id, v_index, v_item->>'id', v_item->>'type', v_item->'answer_key',
      coalesce((v_item->>'marks')::NUMERIC, 1), coalesce((v_item->>'negative_marks')::NUMERIC, 0));
    v_index := v_index + 1;
  END LOOP;
  RETURN to_jsonb(v_room);
END;
$$;

CREATE OR REPLACE FUNCTION public.join_duel(p_code TEXT) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE v_uid UUID := auth.uid(); v_name TEXT; v_room public.duel_rooms; v_limit public.duel_join_limits;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Sign in to join a duel.'; END IF;
  INSERT INTO public.duel_join_limits(user_id, window_started_at, attempt_count) VALUES (v_uid, now(), 1)
  ON CONFLICT (user_id) DO UPDATE SET
    window_started_at = CASE WHEN now() - public.duel_join_limits.window_started_at >= interval '10 minutes' THEN now() ELSE public.duel_join_limits.window_started_at END,
    attempt_count = CASE WHEN now() - public.duel_join_limits.window_started_at >= interval '10 minutes' THEN 1 ELSE public.duel_join_limits.attempt_count + 1 END
  RETURNING * INTO v_limit;
  IF v_limit.attempt_count > 10 THEN RETURN jsonb_build_object('error', 'Too many invite attempts. Wait ten minutes and try again.'); END IF;
  SELECT * INTO v_room FROM public.duel_rooms
    WHERE code = upper(regexp_replace(trim(coalesce(p_code, '')), '\s', '', 'g')) FOR UPDATE;
  IF NOT FOUND OR v_room.expires_at < now() THEN RETURN jsonb_build_object('error', 'No active duel was found for that code.'); END IF;
  IF v_room.host_user = v_uid OR v_room.guest_user = v_uid THEN RETURN to_jsonb(v_room); END IF;
  IF v_room.status <> 'waiting' OR v_room.guest_user IS NOT NULL THEN RETURN jsonb_build_object('error', 'This duel already has two players or has started.'); END IF;
  SELECT CASE WHEN nullif(trim(display_name), '') IS NULL OR lower(trim(display_name)) = lower(coalesce(email, ''))
    THEN coalesce(nullif(split_part(coalesce(email, ''), '@', 1), ''), 'Candidate') ELSE trim(display_name) END INTO v_name
    FROM public.profiles WHERE id = v_uid;
  UPDATE public.duel_rooms SET guest_user = v_uid, guest_name = coalesce(v_name, 'Candidate'), guest_ready = FALSE, expires_at = now() + interval '30 minutes', updated_at = now()
    WHERE id = v_room.id RETURNING * INTO v_room;
  RETURN to_jsonb(v_room);
END;
$$;

CREATE OR REPLACE FUNCTION public.set_duel_ready(p_room_id UUID, p_ready BOOLEAN) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE v_uid UUID := auth.uid(); v_room public.duel_rooms;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Sign in to ready up.'; END IF;
  SELECT * INTO v_room FROM public.duel_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND OR (v_room.host_user <> v_uid AND v_room.guest_user <> v_uid) THEN RAISE EXCEPTION 'Duel not found.'; END IF;
  IF v_room.status <> 'waiting' THEN RETURN to_jsonb(v_room); END IF;
  IF v_room.host_user = v_uid THEN UPDATE public.duel_rooms SET host_ready = p_ready, updated_at = now() WHERE id = p_room_id RETURNING * INTO v_room;
  ELSE UPDATE public.duel_rooms SET guest_ready = p_ready, updated_at = now() WHERE id = p_room_id RETURNING * INTO v_room; END IF;
  IF v_room.host_ready AND v_room.guest_ready THEN
    UPDATE public.duel_rooms SET status = 'active', started_at = now(), current_question_index = 0,
      current_question_started_at = now(), round_status = 'answering', updated_at = now()
      WHERE id = p_room_id RETURNING * INTO v_room;
  END IF;
  RETURN to_jsonb(v_room);
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_duel_answer(
  p_room_id UUID, p_question_index INTEGER, p_selected_answer JSONB
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_room public.duel_rooms;
  v_key public.duel_question_keys;
  v_answer public.duel_answers;
  v_correct BOOLEAN := FALSE;
  v_score NUMERIC(8,3) := 0;
  v_selected TEXT[];
  v_expected TEXT[];
  v_value NUMERIC;
  v_elapsed_ms INTEGER;
  v_submitted_count INTEGER;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Sign in to answer a duel.'; END IF;
  SELECT * INTO v_room FROM public.duel_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND OR (v_room.host_user <> v_uid AND v_room.guest_user <> v_uid) THEN RAISE EXCEPTION 'Duel not found.'; END IF;
  SELECT * INTO v_answer FROM public.duel_answers
    WHERE room_id = p_room_id AND user_id = v_uid AND question_index = p_question_index;
  IF FOUND THEN RETURN to_jsonb(v_answer); END IF;
  IF v_room.status <> 'active' OR v_room.round_status <> 'answering' THEN RAISE EXCEPTION 'This question is closed.'; END IF;
  IF p_question_index <> v_room.current_question_index THEN RAISE EXCEPTION 'That question is no longer active.'; END IF;
  IF now() >= v_room.current_question_started_at + make_interval(secs => v_room.seconds_per_question) THEN
    RAISE EXCEPTION 'That question timer has ended.';
  END IF;
  SELECT * INTO v_key FROM public.duel_question_keys WHERE room_id = p_room_id AND question_index = p_question_index;
  IF NOT FOUND THEN RAISE EXCEPTION 'Question answer key is unavailable.'; END IF;

  IF v_key.question_type = 'NAT' THEN
    BEGIN v_value := (p_selected_answer #>> '{}')::NUMERIC; EXCEPTION WHEN OTHERS THEN v_value := NULL; END;
    IF v_value IS NOT NULL THEN
      IF v_key.answer_key->>'all' = 'true' THEN v_correct := TRUE;
      ELSIF v_key.answer_key ? 'min' AND v_key.answer_key ? 'max' THEN
        v_correct := v_value BETWEEN (v_key.answer_key->>'min')::NUMERIC AND (v_key.answer_key->>'max')::NUMERIC;
      ELSIF v_key.answer_key ? 'value' THEN
        v_correct := abs(v_value - (v_key.answer_key->>'value')::NUMERIC) <= coalesce((v_key.answer_key->>'tolerance')::NUMERIC, 0);
      ELSE
        v_correct := abs(v_value - (v_key.answer_key #>> '{}')::NUMERIC) < 0.000000001;
      END IF;
    END IF;
  ELSE
    IF jsonb_typeof(p_selected_answer) = 'array' THEN
      SELECT array_agg(value ORDER BY value) INTO v_selected FROM jsonb_array_elements_text(p_selected_answer);
    ELSE v_selected := ARRAY[p_selected_answer #>> '{}']; END IF;
    SELECT array_agg(value ORDER BY value) INTO v_expected FROM jsonb_array_elements_text(v_key.answer_key);
    v_correct := coalesce(v_selected = v_expected, FALSE);
  END IF;
  IF v_correct THEN v_score := v_key.marks;
  ELSIF v_key.question_type = 'MCQ' THEN v_score := -v_key.negative_marks;
  END IF;
  v_elapsed_ms := greatest(0, least(v_room.seconds_per_question * 1000,
    (extract(epoch FROM (now() - v_room.current_question_started_at)) * 1000)::INTEGER));
  INSERT INTO public.duel_answers(room_id, user_id, question_index, selected_answer, answer_status, is_correct, score, time_ms)
    VALUES (p_room_id, v_uid, p_question_index, p_selected_answer, 'answered', v_correct, v_score, v_elapsed_ms)
    ON CONFLICT (room_id, user_id, question_index) DO NOTHING RETURNING * INTO v_answer;
  IF v_answer.id IS NULL THEN
    SELECT * INTO v_answer FROM public.duel_answers WHERE room_id = p_room_id AND user_id = v_uid AND question_index = p_question_index;
  END IF;
  SELECT count(*) INTO v_submitted_count FROM public.duel_answers
    WHERE room_id = p_room_id AND question_index = p_question_index AND answer_status = 'answered';
  IF v_submitted_count = 2 THEN
    UPDATE public.duel_rooms SET round_status = 'revealing', reveal_started_at = now(), updated_at = now()
      WHERE id = p_room_id;
  END IF;
  RETURN to_jsonb(v_answer);
END;
$$;

CREATE OR REPLACE FUNCTION public.advance_duel(p_room_id UUID) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_room public.duel_rooms;
  v_player UUID;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Sign in to continue a duel.'; END IF;
  SELECT * INTO v_room FROM public.duel_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND OR (v_room.host_user <> v_uid AND v_room.guest_user <> v_uid) THEN RAISE EXCEPTION 'Duel not found.'; END IF;
  IF v_room.status = 'waiting' AND now() >= v_room.expires_at THEN
    UPDATE public.duel_rooms SET status = 'cancelled', updated_at = now() WHERE id = p_room_id RETURNING * INTO v_room;
    RETURN to_jsonb(v_room);
  END IF;
  IF v_room.status <> 'active' THEN RETURN to_jsonb(v_room); END IF;

  IF v_room.round_status = 'answering'
     AND now() >= v_room.current_question_started_at + make_interval(secs => v_room.seconds_per_question) THEN
    FOREACH v_player IN ARRAY ARRAY[v_room.host_user, v_room.guest_user] LOOP
      INSERT INTO public.duel_answers(room_id, user_id, question_index, answer_status, is_correct, score, time_ms)
      VALUES (p_room_id, v_player, v_room.current_question_index, 'unanswered', FALSE, 0, v_room.seconds_per_question * 1000)
      ON CONFLICT (room_id, user_id, question_index) DO NOTHING;
    END LOOP;
    UPDATE public.duel_rooms SET round_status = 'revealing', reveal_started_at = now(), updated_at = now()
      WHERE id = p_room_id RETURNING * INTO v_room;
  END IF;

  IF v_room.round_status = 'revealing' AND now() >= v_room.reveal_started_at + interval '4 seconds' THEN
    IF v_room.current_question_index + 1 >= v_room.question_count THEN
      UPDATE public.duel_rooms SET status = 'completed', completed_at = now(), updated_at = now()
        WHERE id = p_room_id RETURNING * INTO v_room;
    ELSE
      UPDATE public.duel_rooms SET current_question_index = current_question_index + 1,
        current_question_started_at = now(), reveal_started_at = NULL, round_status = 'answering', updated_at = now()
        WHERE id = p_room_id RETURNING * INTO v_room;
    END IF;
  END IF;
  RETURN to_jsonb(v_room);
END;
$$;

REVOKE ALL ON FUNCTION public.create_duel(TEXT[], JSONB, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.join_duel(TEXT) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.set_duel_ready(UUID, BOOLEAN) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.submit_duel_answer(UUID, INTEGER, JSONB) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.advance_duel(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_duel(TEXT[], JSONB, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.join_duel(TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_duel_ready(UUID, BOOLEAN) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_duel_answer(UUID, INTEGER, JSONB) TO authenticated;
GRANT EXECUTE ON FUNCTION public.advance_duel(UUID) TO authenticated;

DROP FUNCTION IF EXISTS public.submit_duel_answer(UUID, INTEGER, JSONB, BOOLEAN);
DROP FUNCTION IF EXISTS public.complete_duel(UUID);

DO $$ BEGIN ALTER PUBLICATION supabase_realtime ADD TABLE public.duel_rooms;
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN ALTER PUBLICATION supabase_realtime ADD TABLE public.duel_answers;
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
