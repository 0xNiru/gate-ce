-- Invite codes expire three minutes after a duel is created. Once a guest
-- joins, join_duel extends the room lifetime so both players can ready up.
ALTER TABLE public.duel_rooms
  ALTER COLUMN expires_at SET DEFAULT (now() + interval '3 minutes');

-- Apply the shorter invite window to waiting rooms that already exist.
UPDATE public.duel_rooms
SET expires_at = LEAST(expires_at, created_at + interval '3 minutes'),
    updated_at = now()
WHERE status = 'waiting'
  AND guest_user IS NULL;
