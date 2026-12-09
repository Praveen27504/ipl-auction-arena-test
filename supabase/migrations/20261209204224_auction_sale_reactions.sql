-- Sale reactions. Apply after the auction-chat schema and state-signal functions.
-- Read authoritative immutable SOLD event data, not the mutable player owner/price.
CREATE TABLE auction_chat_private.sale_reactions (
  event_id bigint NOT NULL REFERENCES public.auction_events(id) ON DELETE CASCADE,
  franchise_id uuid NOT NULL REFERENCES public.teams(id) ON DELETE CASCADE,
  reaction text NOT NULL CHECK (reaction IN ('fire','surprised','respect','laugh')),
  PRIMARY KEY (event_id,franchise_id)
);
ALTER TABLE auction_chat_private.sale_reactions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON auction_chat_private.sale_reactions FROM PUBLIC, anon, authenticated, service_role;
CREATE INDEX auction_sale_reaction_franchise_idx ON auction_chat_private.sale_reactions(franchise_id);

CREATE FUNCTION auction_chat_private.active_franchise(p_room uuid)
RETURNS uuid LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT t.id FROM public.teams t
  WHERE t.room_id=p_room AND t.manager_id=auth.uid() AND t.retired_at IS NULL
$$;

CREATE FUNCTION auction_chat_private.verified_sales(p_room uuid,p_event bigint,p_limit integer)
RETURNS TABLE(event_id bigint,player_id uuid,player_name text,team_id uuid,team_name text,price numeric,created_at timestamptz)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT e.id,e.player_id,e.player_name,t.id,e.team_name,e.amount,e.created_at
  FROM public.auction_events e
  JOIN public.players p ON p.id=e.player_id AND p.room_id=e.room_id
  JOIN public.bids b ON b.id=e.last_bid_id AND b.room_id=e.room_id AND b.player_id=e.player_id AND b.amount=e.amount
  JOIN public.teams t ON t.id=b.team_id AND t.room_id=e.room_id
  WHERE e.room_id=p_room AND (p_event IS NULL OR e.id=p_event)
    AND e.outcome='sold' AND e.amount>0 AND e.amount<'Infinity'::numeric
    AND e.last_bid_id>e.first_bid_id AND btrim(e.player_name)<>'' AND btrim(e.team_name)<>''
  ORDER BY e.id DESC
  LIMIT least(50,greatest(1,coalesce(p_limit,20)))
$$;

CREATE FUNCTION auction_chat_private.sale_cards(p_room uuid,p_event bigint,p_limit integer,p_actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'event_id',s.event_id::text,'player_id',s.player_id,'player_name',s.player_name,
    'team_id',s.team_id,'team_name',s.team_name,'price',s.price,'created_at',s.created_at,
    'reactions',jsonb_build_object('fire',counts.fire,'surprised',counts.surprised,'respect',counts.respect,'laugh',counts.laugh),
    'own_reaction',counts.own_reaction,'can_react',p_actor IS NOT NULL AND p_actor<>s.team_id
  ) ORDER BY s.event_id DESC),'[]'::jsonb)
  FROM auction_chat_private.verified_sales(p_room,p_event,p_limit) s
  CROSS JOIN LATERAL (
    SELECT count(*) FILTER(WHERE r.reaction='fire') AS fire,
      count(*) FILTER(WHERE r.reaction='surprised') AS surprised,
      count(*) FILTER(WHERE r.reaction='respect') AS respect,
      count(*) FILTER(WHERE r.reaction='laugh') AS laugh,
      max(r.reaction) FILTER(WHERE r.franchise_id=p_actor) AS own_reaction
    FROM auction_chat_private.sale_reactions r
    JOIN public.teams a ON a.id=r.franchise_id AND a.room_id=p_room
      AND a.retired_at IS NULL AND a.manager_id IS NOT NULL
    WHERE r.event_id=s.event_id AND r.franchise_id<>s.team_id
  ) counts
$$;

REVOKE EXECUTE ON FUNCTION auction_chat_private.active_franchise(uuid),
  auction_chat_private.verified_sales(uuid,bigint,integer),
  auction_chat_private.sale_cards(uuid,bigint,integer,uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.auction_chat_sale_cards(p_room uuid,p_limit integer DEFAULT 20)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR (auth.jwt()->>'is_anonymous')='true'
     OR NOT auction_chat_private.is_member(p_room) THEN
    RAISE EXCEPTION 'Auction room membership required' USING ERRCODE='42501';
  END IF;
  RETURN auction_chat_private.sale_cards(p_room,NULL,p_limit,auction_chat_private.active_franchise(p_room));
END
$$;

CREATE FUNCTION public.auction_chat_toggle_sale_reaction(p_room uuid,p_event bigint,p_reaction text)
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

  -- Match the room-then-team ordering used by auction settlement.
  PERFORM 1 FROM public.rooms r WHERE r.id=p_room FOR KEY SHARE;
  SELECT t.id INTO actor FROM public.teams t
  WHERE t.room_id=p_room AND t.manager_id=auth.uid() AND t.retired_at IS NULL
  FOR SHARE;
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

REVOKE EXECUTE ON FUNCTION public.auction_chat_sale_cards(uuid,integer),
  public.auction_chat_toggle_sale_reaction(uuid,bigint,text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.auction_chat_sale_cards(uuid,integer),
  public.auction_chat_toggle_sale_reaction(uuid,bigint,text) TO authenticated;
