-- CricChaos TEST: internal game invitations. Apply after the social/friends migration.
-- A room code is read from an authorized game row; this ledger never stores caller-supplied URLs.
CREATE TABLE social_private.game_invites (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sender_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  recipient_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  kind text NOT NULL CHECK (kind IN ('auction','impostor','duel','higher_lower')),
  room_id uuid NOT NULL,
  room_code text NOT NULL CHECK (room_code ~ '^[A-Z0-9]{6}$'),
  room_name text NOT NULL CHECK (char_length(room_name) BETWEEN 1 AND 100),
  created_at timestamptz NOT NULL,
  expires_at timestamptz NOT NULL,
  seen_at timestamptz,
  CHECK (sender_id <> recipient_id),
  CHECK (expires_at > created_at),
  CHECK (seen_at IS NULL OR seen_at >= created_at)
);
ALTER TABLE social_private.game_invites ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE social_private.game_invites FROM PUBLIC, anon, authenticated, service_role;
CREATE INDEX cc_game_invites_inbox_idx ON social_private.game_invites(recipient_id,created_at DESC,id DESC);
CREATE INDEX cc_game_invites_sender_idx ON social_private.game_invites(sender_id,created_at DESC);
CREATE INDEX cc_game_invites_duplicate_idx ON social_private.game_invites(sender_id,recipient_id,kind,room_id,expires_at DESC);

-- Filter by actor membership, actual join rule for a new player, and available capacity.
-- Use the code equality directly so send/inbox revalidation uses existing unique indexes.
CREATE FUNCTION social_private.invitable_rooms(p_sender uuid,p_kind text,p_code text)
RETURNS TABLE(kind text,room_id uuid,room_code text,room_name text,created_at timestamptz)
LANGUAGE sql STABLE SET search_path='' AS $function$
  SELECT 'auction'::text,r.id,r.code,left(coalesce(nullif(btrim(r.title),''),'IPL Auction'),100),r.created_at
  FROM public.rooms r
  WHERE (p_kind IS NULL OR p_kind='auction') AND (p_code IS NULL OR r.code=p_code)
    AND p_sender IS NOT NULL AND r.code ~ '^[A-Z0-9]{6}$'
    AND r.auction_ended IS FALSE AND r.phase IN ('lobby','auction')
    AND (r.host_id=p_sender OR EXISTS (
      SELECT 1 FROM public.teams t
      WHERE t.room_id=r.id AND t.manager_id=p_sender AND t.retired_at IS NULL))
    AND ((SELECT count(*) FROM public.teams t WHERE t.room_id=r.id AND t.retired_at IS NULL)<r.max_franchises
      OR (r.phase='lobby' AND EXISTS (
        SELECT 1 FROM public.teams t WHERE t.room_id=r.id AND t.manager_id IS NULL AND t.retired_at IS NULL)))
  UNION ALL
  SELECT 'impostor',r.id,r.code,'Cricket Impostor',r.created_at
  FROM public.impostor_rooms r
  WHERE (p_kind IS NULL OR p_kind='impostor') AND (p_code IS NULL OR r.code=p_code)
    AND p_sender IS NOT NULL AND r.code ~ '^[A-Z0-9]{6}$' AND r.status='lobby'
    AND (r.host_id=p_sender OR EXISTS (SELECT 1 FROM public.impostor_players p WHERE p.room_id=r.id AND p.user_id=p_sender))
    AND (SELECT count(*) FROM public.impostor_players p WHERE p.room_id=r.id)<r.max_players
  UNION ALL
  SELECT 'duel',r.id,r.code,'Cricket Duel',r.created_at
  FROM public.duel_rooms r
  WHERE (p_kind IS NULL OR p_kind='duel') AND (p_code IS NULL OR r.code=p_code)
    AND p_sender IS NOT NULL AND r.code ~ '^[A-Z0-9]{6}$' AND r.status='lobby'
    AND (r.host_id=p_sender OR EXISTS (SELECT 1 FROM public.duel_players p WHERE p.room_id=r.id AND p.user_id=p_sender))
    AND NOT EXISTS (SELECT 1 FROM public.duel_hidden_rooms h WHERE h.room_id=r.id AND h.user_id=p_sender)
    AND (SELECT count(*) FROM public.duel_players p WHERE p.room_id=r.id)<r.max_players
  UNION ALL
  SELECT 'higher_lower',r.id,r.code,'Higher or Lower',r.created_at
  FROM public.hol_rooms r
  WHERE (p_kind IS NULL OR p_kind='higher_lower') AND (p_code IS NULL OR r.code=p_code)
    AND p_sender IS NOT NULL AND r.code ~ '^[A-Z0-9]{6}$' AND r.status='lobby' AND r.mode<>'solo'
    AND (r.host_id=p_sender OR EXISTS (
      SELECT 1 FROM public.hol_room_players p WHERE p.room_id=r.id AND p.user_id=p_sender AND p.active IS TRUE))
    AND (SELECT count(*) FROM public.hol_room_players p WHERE p.room_id=r.id AND p.active IS TRUE)<r.max_players;
$function$;

CREATE FUNCTION social_private.game_invite_json(p_inv social_private.game_invites)
RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $function$
  SELECT jsonb_build_object(
    'id',p_inv.id,'kind',p_inv.kind,'room_code',p_inv.room_code,'room_name',p_inv.room_name,
    'sender_id',p.peer_id,'sender_name',p.display_name,
    'created_at',p_inv.created_at,'expires_at',p_inv.expires_at,'seen_at',p_inv.seen_at,
    'status',CASE WHEN p_inv.expires_at<=statement_timestamp() THEN 'expired'
                  WHEN p_inv.seen_at IS NOT NULL THEN 'seen' ELSE 'pending' END
  )
  FROM social_private.profiles p
  WHERE p.owner_id=p_inv.sender_id AND p.enabled IS TRUE
$function$;

REVOKE EXECUTE ON FUNCTION social_private.invitable_rooms(uuid,text,text),
  social_private.game_invite_json(social_private.game_invites)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.cc_game_invite_rooms()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE sender uuid:=social_private.actor();
BEGIN
  RETURN (
    SELECT coalesce(jsonb_agg(jsonb_build_object('kind',target.kind,'room_code',target.room_code,'room_name',target.room_name)
      ORDER BY target.created_at DESC NULLS LAST,target.kind,target.room_code),'[]'::jsonb)
    FROM (
      SELECT * FROM social_private.invitable_rooms(sender,NULL,NULL) c
      ORDER BY c.created_at DESC NULLS LAST,c.kind,c.room_code LIMIT 50
    ) target
  );
END
$function$;

CREATE FUNCTION public.cc_game_invite_send(p_kind text,p_room_code text,p_recipient uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $function$
DECLARE sender uuid:=social_private.actor(); recipient uuid; target record;
  k text; code text; at_time timestamptz; row_invite social_private.game_invites%ROWTYPE;
BEGIN
  IF p_kind IS NULL OR octet_length(p_kind)>24 OR p_room_code IS NULL OR octet_length(p_room_code)>32 THEN
    RAISE EXCEPTION 'Invalid game or room code' USING ERRCODE='22023';
  END IF;
  k:=lower(btrim(p_kind)); code:=upper(btrim(p_room_code));
  IF k NOT IN ('auction','impostor','duel','higher_lower') OR code !~ '^[A-Z0-9]{6}$' THEN
    RAISE EXCEPTION 'Invalid game or room code' USING ERRCODE='22023';
  END IF;
  recipient:=social_private.friend_recipient(p_recipient);
  IF recipient IS NULL OR recipient=sender THEN
    RAISE EXCEPTION 'Accepted friend required' USING ERRCODE='42501';
  END IF;

  -- Serialize new sends per account to make deduplication and rate limits race safe.
  PERFORM pg_advisory_xact_lock(hashtextextended('cc:game-invites:'||sender::text,0));
  SELECT * INTO target FROM social_private.invitable_rooms(sender,k,code);
  IF NOT FOUND THEN
    RAISE EXCEPTION 'You can only invite friends to your own joinable game rooms' USING ERRCODE='42501';
  END IF;
  at_time:=clock_timestamp();
  SELECT * INTO row_invite FROM social_private.game_invites i
  WHERE i.sender_id=sender AND i.recipient_id=recipient AND i.kind=k AND i.room_id=target.room_id
    AND i.expires_at>at_time
  ORDER BY i.expires_at DESC,i.id DESC LIMIT 1;
  IF FOUND THEN
    RETURN social_private.game_invite_json(row_invite);
  END IF;

  IF (SELECT count(*) FROM social_private.game_invites i
       WHERE i.sender_id=sender AND i.created_at>at_time-interval '1 minute')>=5
     OR (SELECT count(*) FROM social_private.game_invites i
       WHERE i.sender_id=sender AND i.created_at>at_time-interval '1 hour')>=25
     OR (SELECT count(*) FROM social_private.game_invites i
       WHERE i.sender_id=sender AND i.recipient_id=recipient
         AND i.created_at>at_time-interval '15 minutes')>=4 THEN
    RAISE EXCEPTION 'Invite rate limit reached. Try again in a few minutes.' USING ERRCODE='P0001';
  END IF;

  -- Retain recently expired rows for limits/idempotency. Cleanup never affects other senders.
  DELETE FROM social_private.game_invites i
  WHERE i.sender_id=sender AND i.expires_at<at_time-interval '7 days';
  INSERT INTO social_private.game_invites(sender_id,recipient_id,kind,room_id,room_code,room_name,created_at,expires_at)
  VALUES(sender,recipient,k,target.room_id,target.room_code,target.room_name,at_time,at_time+interval '1 hour')
  RETURNING * INTO row_invite;
  PERFORM social_private.bump(ARRAY[sender,recipient]);
  RETURN social_private.game_invite_json(row_invite);
END
$function$;

CREATE FUNCTION public.cc_game_invites()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE recipient uuid:=social_private.actor();
BEGIN
  RETURN (
    SELECT coalesce(jsonb_agg(social_private.game_invite_json(valid.i)
      ORDER BY valid.created_at DESC,valid.id DESC),'[]'::jsonb)
    FROM (
      SELECT i.invite AS i,i.created_at,i.id FROM (
        SELECT q AS invite,q.created_at,q.id,q.sender_id,q.kind,q.room_code,q.room_id FROM social_private.game_invites q
        WHERE q.recipient_id=recipient AND q.expires_at>statement_timestamp()
        ORDER BY q.created_at DESC,q.id DESC LIMIT 100
      ) i
      WHERE social_private.are_friends(i.sender_id,recipient)
        AND EXISTS (
          SELECT 1 FROM social_private.invitable_rooms(i.sender_id,i.kind,i.room_code) target
          WHERE target.room_id=i.room_id
        )
      ORDER BY i.created_at DESC,i.id DESC LIMIT 40
    ) valid
  );
END
$function$;

CREATE FUNCTION public.cc_game_invite_ack(p_invite uuid)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $function$
DECLARE recipient uuid:=social_private.actor();
BEGIN
  UPDATE social_private.game_invites i SET seen_at=clock_timestamp()
  WHERE i.id=p_invite AND i.recipient_id=recipient AND i.seen_at IS NULL AND i.expires_at>clock_timestamp();
  IF FOUND THEN
    PERFORM social_private.bump(ARRAY[recipient]);
    RETURN true;
  END IF;
  RETURN EXISTS(SELECT 1 FROM social_private.game_invites i
    WHERE i.id=p_invite AND i.recipient_id=recipient AND i.seen_at IS NOT NULL AND i.expires_at>clock_timestamp());
END
$function$;

REVOKE EXECUTE ON FUNCTION public.cc_game_invite_rooms(),public.cc_game_invite_send(text,text,uuid),
  public.cc_game_invites(),public.cc_game_invite_ack(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.cc_game_invite_rooms(),public.cc_game_invite_send(text,text,uuid),
  public.cc_game_invites(),public.cc_game_invite_ack(uuid) TO authenticated;
