-- TEST: room-scoped auction chat. No triggers on auction or settlement tables.
CREATE SCHEMA IF NOT EXISTS auction_chat_private;
REVOKE ALL ON SCHEMA auction_chat_private FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA auction_chat_private TO authenticated;

CREATE TABLE auction_chat_private.messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  room_id uuid NOT NULL REFERENCES public.rooms(id) ON DELETE CASCADE,
  author_id uuid NOT NULL,
  display_name text NOT NULL CHECK (char_length(display_name) BETWEEN 1 AND 100),
  message text NOT NULL CHECK (char_length(message) BETWEEN 1 AND 300),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX auction_chat_recent_idx ON auction_chat_private.messages (room_id, created_at DESC, id DESC);
CREATE INDEX auction_chat_rate_idx ON auction_chat_private.messages (room_id, author_id, created_at DESC);
ALTER TABLE auction_chat_private.messages ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON auction_chat_private.messages FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION auction_chat_private.is_member(p_room uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $function$
  SELECT auth.uid() IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.rooms r WHERE r.id=p_room AND (
      r.host_id=auth.uid() OR EXISTS (
        SELECT 1 FROM public.teams t
        WHERE t.room_id=r.id AND t.manager_id=auth.uid() AND t.retired_at IS NULL
      )
    )
  );
$function$;
REVOKE ALL ON FUNCTION auction_chat_private.is_member(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION auction_chat_private.is_member(uuid) TO authenticated;

-- This stream contains no message text, author, display name, or bid.
CREATE TABLE public.auction_chat_sync (
  room_id uuid PRIMARY KEY REFERENCES public.rooms(id) ON DELETE CASCADE,
  revision bigint NOT NULL DEFAULT 1 CHECK (revision > 0),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.auction_chat_sync ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.auction_chat_sync FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.auction_chat_sync TO authenticated;
CREATE POLICY auction_chat_sync_member_read ON public.auction_chat_sync FOR SELECT TO authenticated
  USING (auction_chat_private.is_member(room_id));

CREATE FUNCTION public.auction_chat_bump(p_room uuid)
RETURNS void
LANGUAGE sql SET search_path = '' AS $function$
  INSERT INTO public.auction_chat_sync AS sig(room_id,revision)
  VALUES(p_room,1)
  ON CONFLICT (room_id) DO UPDATE
  SET revision=sig.revision+1,updated_at=clock_timestamp();
$function$;
REVOKE ALL ON FUNCTION public.auction_chat_bump(uuid) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.auction_chat_list(p_room uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE actor uuid:=auth.uid(); payload jsonb;
BEGIN
  IF NOT auction_chat_private.is_member(p_room) THEN
    RAISE EXCEPTION 'Room participant only';
  END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',m.id,'display_name',m.display_name,
    'message',m.message,'created_at',m.created_at,'mine',m.author_id=actor)
    ORDER BY m.created_at ASC,m.id ASC),'[]'::jsonb)
  INTO payload
  FROM (
    SELECT id,display_name,message,created_at,author_id FROM auction_chat_private.messages
    WHERE room_id=p_room ORDER BY created_at DESC,id DESC LIMIT 80
  ) m;
  RETURN payload;
END
$function$;

CREATE FUNCTION public.auction_chat_send(p_room uuid,p_message text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE actor uuid:=auth.uid(); display text; clean text; stamp timestamptz;
  r record; m auction_chat_private.messages%ROWTYPE;
BEGIN
  IF NOT auction_chat_private.is_member(p_room) THEN
    RAISE EXCEPTION 'Room participant only';
  END IF;
  -- Bound processing before collapsing pasted whitespace; the persisted limit is characters.
  IF p_message IS NULL OR octet_length(p_message)>4800 THEN RAISE EXCEPTION 'Enter a message of 1–300 characters'; END IF;
  clean:=btrim(regexp_replace(p_message,'[[:space:]]+',' ','g'));
  IF char_length(clean)<1 OR char_length(clean)>300 OR clean ~ '[[:cntrl:]]' THEN
    RAISE EXCEPTION 'Enter a message of 1–300 characters';
  END IF;

  -- Serialize this participant's sends, without locking any auction/roster rows.
  PERFORM pg_advisory_xact_lock(hashtextextended('cc:auction-chat:'||p_room::text||':'||actor::text,0));
  IF NOT auction_chat_private.is_member(p_room) THEN
    RAISE EXCEPTION 'Room participant only';
  END IF;
  SELECT x.host_id,x.phase,x.auction_ended INTO r FROM public.rooms x WHERE x.id=p_room;
  IF NOT FOUND OR r.phase IS NULL OR r.phase NOT IN ('lobby','auction') OR r.auction_ended IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Auction chat is read-only now';
  END IF;
  stamp:=clock_timestamp();
  IF EXISTS (SELECT 1 FROM auction_chat_private.messages c
    WHERE c.room_id=p_room AND c.author_id=actor AND c.created_at>stamp-interval '1500 milliseconds')
    OR (SELECT count(*) FROM auction_chat_private.messages c
    WHERE c.room_id=p_room AND c.author_id=actor AND c.created_at>stamp-interval '1 minute')>=12 THEN
    RAISE EXCEPTION 'Chat rate limit: wait a moment before sending again';
  END IF;

  SELECT btrim(t.name) INTO display FROM public.teams t
  WHERE t.room_id=p_room AND t.manager_id=actor AND t.retired_at IS NULL ORDER BY t.id LIMIT 1;
  display:=left(coalesce(nullif(display,''),CASE WHEN r.host_id=actor THEN 'Host' ELSE 'Franchise' END),100);
  INSERT INTO auction_chat_private.messages(room_id,author_id,display_name,message,created_at)
  VALUES(p_room,actor,display,clean,stamp) RETURNING * INTO m;
  PERFORM public.auction_chat_bump(p_room);
  RETURN jsonb_build_object('id',m.id,'display_name',m.display_name,'message',m.message,
    'created_at',m.created_at,'mine',true);
END
$function$;

REVOKE ALL ON FUNCTION public.auction_chat_list(uuid),public.auction_chat_send(uuid,text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.auction_chat_list(uuid),public.auction_chat_send(uuid,text) TO authenticated;

-- Supabase projects without that publication can use the regular poll fallback.
DO $publication$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication p WHERE p.pubname='supabase_realtime' AND p.puballtables) THEN
    RAISE EXCEPTION 'Auction chat requires a table-scoped Realtime publication';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_publication p WHERE p.pubname='supabase_realtime' AND NOT p.puballtables)
     AND NOT EXISTS (SELECT 1 FROM pg_publication_tables p
       WHERE p.pubname='supabase_realtime' AND p.schemaname='public' AND p.tablename='auction_chat_sync') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.auction_chat_sync;
  END IF;
END
$publication$;
