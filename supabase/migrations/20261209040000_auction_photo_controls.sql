BEGIN;

CREATE FUNCTION public.set_player_photo(p_room uuid, p_player uuid, p_url text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_url text := nullif(btrim(p_url), '');
BEGIN
  PERFORM 1
  FROM public.rooms
  WHERE id = p_room AND host_id = auth.uid() AND NOT auction_ended
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Host only';
  END IF;

  IF v_url IS NOT NULL AND (
    length(v_url) > 2048 OR v_url !~* '^https://[^[:space:]/?#]+[^[:space:]]*$'
  ) THEN
    RAISE EXCEPTION 'Invalid photo URL';
  END IF;

  UPDATE public.players
  SET photo_url = v_url
  WHERE room_id = p_room AND id = p_player;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Player not found';
  END IF;
END;
$function$;

CREATE FUNCTION public.add_player_with_photo(
  p_room uuid, p_name text, p_role text, p_lot text, p_base numeric,
  p_nationality text, p_stats jsonb, p_photo_url text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $function$
DECLARE
  v_player uuid;
BEGIN
  v_player := public.add_player(p_room, p_name, p_role, p_lot, p_base, p_nationality);
  PERFORM public.set_player_stats(p_room, v_player, p_stats);
  PERFORM public.set_player_photo(p_room, v_player, p_photo_url);
  RETURN v_player;
END;
$function$;

REVOKE ALL ON FUNCTION public.set_player_photo(uuid, uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.add_player_with_photo(uuid, text, text, text, numeric, text, jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_player_photo(uuid, uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.add_player_with_photo(uuid, text, text, text, numeric, text, jsonb, text) TO authenticated;

COMMIT;
