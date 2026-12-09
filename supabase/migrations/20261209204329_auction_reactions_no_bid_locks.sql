CREATE OR REPLACE FUNCTION public.auction_chat_toggle_sale_reaction(p_room uuid,p_event bigint,p_reaction text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE actor uuid; buyer uuid; former text;
BEGIN
  IF auth.uid() IS NULL OR (auth.jwt()->>'is_anonymous')='true'
     OR NOT auction_chat_private.is_member(p_room) THEN
    RAISE EXCEPTION 'Auction room membership required' USING ERRCODE='42501';
  END IF;
  IF p_reaction IS NULL OR p_reaction NOT IN ('fire','surprised','respect','laugh') THEN
    RAISE EXCEPTION 'Unknown sale reaction' USING ERRCODE='22023';
  END IF;

  -- Reactions are out of band: do not lock rooms, franchises or auction rows.
  actor:=auction_chat_private.active_franchise(p_room);
  IF actor IS NULL THEN
    RAISE EXCEPTION 'Only an active franchise can react' USING ERRCODE='42501';
  END IF;

  IF p_event IS NOT NULL THEN
    SELECT s.team_id INTO buyer FROM auction_chat_private.verified_sales(p_room,p_event,1) s;
  END IF;
  IF buyer IS NULL THEN
    RAISE EXCEPTION 'Verified sale was not found in this room' USING ERRCODE='P0002';
  END IF;
  IF actor=buyer THEN
    RAISE EXCEPTION 'Franchises cannot react to their own purchase' USING ERRCODE='42501';
  END IF;

  -- Serialize toggles for this franchise/sale, including the absent-row case.
  PERFORM pg_advisory_xact_lock(hashtextextended('auction-sale-reaction:'||p_event::text||':'||actor::text,0));
  IF actor IS DISTINCT FROM auction_chat_private.active_franchise(p_room) THEN
    RAISE EXCEPTION 'Only an active franchise can react' USING ERRCODE='42501';
  END IF;

  SELECT r.reaction INTO former FROM auction_chat_private.sale_reactions r
  WHERE r.event_id=p_event AND r.franchise_id=actor;
  IF former=p_reaction THEN
    DELETE FROM auction_chat_private.sale_reactions r WHERE r.event_id=p_event AND r.franchise_id=actor;
  ELSE
    INSERT INTO auction_chat_private.sale_reactions (event_id,franchise_id,reaction)
    VALUES(p_event,actor,p_reaction)
    ON CONFLICT (event_id,franchise_id) DO UPDATE SET reaction=EXCLUDED.reaction;
  END IF;

  PERFORM public.auction_chat_bump(p_room);
  RETURN auction_chat_private.sale_cards(p_room,p_event,1,actor)->0;
END
$$;

