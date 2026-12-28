CREATE OR REPLACE FUNCTION public.cancel_duel(p_room_id UUID) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE v_uid UUID := auth.uid(); v_room public.duel_rooms;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Sign in to cancel this duel.'; END IF;
  SELECT * INTO v_room FROM public.duel_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND OR (v_room.host_user <> v_uid AND v_room.guest_user <> v_uid) THEN
    RAISE EXCEPTION 'Duel not found.';
  END IF;
  IF v_room.status <> 'waiting' THEN
    RETURN jsonb_build_object('error', 'Only a duel that has not started can be cancelled.');
  END IF;
  UPDATE public.duel_rooms
  SET status = 'cancelled', updated_at = now()
  WHERE id = p_room_id
  RETURNING * INTO v_room;
  RETURN to_jsonb(v_room);
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_duel(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_duel(UUID) TO authenticated;
