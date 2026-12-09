-- CricChaos TEST. Explicit code sharing; no directory, implicit requests or exposed account IDs.
CREATE SCHEMA IF NOT EXISTS social_private;
REVOKE ALL ON SCHEMA social_private FROM PUBLIC,anon,authenticated,service_role;
GRANT USAGE ON SCHEMA social_private TO authenticated;

CREATE TABLE social_private.profiles (
  owner_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  peer_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  enabled boolean NOT NULL DEFAULT false,
  code text UNIQUE,
  display_name text NOT NULL CHECK (char_length(display_name) BETWEEN 2 AND 40 AND strpos(display_name,'@')=0),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CHECK ((enabled AND code ~ '^[0-9A-F]{16}$') OR (NOT enabled AND code IS NULL)),
  CHECK (NOT enabled OR code IS NOT NULL)
);
CREATE TABLE social_private.friend_pairs (
  user_low uuid NOT NULL REFERENCES social_private.profiles(owner_id) ON DELETE CASCADE,
  user_high uuid NOT NULL REFERENCES social_private.profiles(owner_id) ON DELETE CASCADE,
  request_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  requested_by uuid NOT NULL CHECK (requested_by IN (user_low,user_high)),
  status text NOT NULL CHECK (status IN ('pending','accepted','declined','withdrawn','removed')),
  requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY(user_low,user_high),
  CHECK (user_low<user_high)
);
CREATE INDEX cc_friend_high_idx ON social_private.friend_pairs (user_high,status,requested_at DESC);
CREATE INDEX cc_friend_low_idx ON social_private.friend_pairs (user_low,status,requested_at DESC);
CREATE TABLE social_private.request_sends (
  owner_id uuid NOT NULL REFERENCES social_private.profiles(owner_id) ON DELETE CASCADE,
  sent_at timestamptz NOT NULL
);
CREATE INDEX cc_friend_rate_idx ON social_private.request_sends (owner_id,sent_at DESC);
ALTER TABLE social_private.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE social_private.friend_pairs ENABLE ROW LEVEL SECURITY;
ALTER TABLE social_private.request_sends ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON ALL TABLES IN SCHEMA social_private FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION social_private.is_signed_in()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $function$
 SELECT EXISTS (SELECT 1 FROM auth.users u WHERE u.id=auth.uid() AND u.is_anonymous IS FALSE);
$function$;
CREATE FUNCTION social_private.actor()
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
BEGIN
  IF NOT social_private.is_signed_in() THEN RAISE EXCEPTION 'Sign in with Google first'; END IF;
  RETURN auth.uid();
END
$function$;
CREATE FUNCTION social_private.are_friends(p_left uuid,p_right uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $function$
 SELECT EXISTS (
   SELECT 1 FROM social_private.friend_pairs f
   JOIN social_private.profiles l ON l.owner_id=f.user_low AND l.enabled
   JOIN social_private.profiles h ON h.owner_id=f.user_high AND h.enabled
   WHERE p_left IS NOT NULL AND p_right IS NOT NULL AND p_left<>p_right
     AND f.user_low=least(p_left,p_right) AND f.user_high=greatest(p_left,p_right) AND f.status='accepted'
 );
$function$;
CREATE FUNCTION social_private.friend_recipient(p_peer uuid)
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE requester uuid:=social_private.actor(); recipient uuid;
BEGIN
  SELECT p.owner_id INTO recipient FROM social_private.profiles p WHERE p.peer_id=p_peer AND p.enabled;
  IF NOT social_private.are_friends(requester,recipient) THEN RAISE EXCEPTION 'Available friend not found'; END IF;
  RETURN recipient;
END
$function$;

-- Public Realtime view of one heartbeat, visible only to the signed-in recipient.
CREATE TABLE public.cc_social_sync (
  owner_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  revision bigint NOT NULL DEFAULT 1 CHECK (revision>0),
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.cc_social_sync ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.cc_social_sync FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.cc_social_sync TO authenticated;
CREATE POLICY cc_social_sync_own_read ON public.cc_social_sync FOR SELECT TO authenticated
  USING (owner_id=(SELECT auth.uid()) AND (SELECT social_private.is_signed_in()));

CREATE FUNCTION social_private.bump(p_owners uuid[])
RETURNS void LANGUAGE sql SET search_path='' AS $function$
  INSERT INTO public.cc_social_sync AS sync(owner_id)
  SELECT DISTINCT target FROM unnest(p_owners) t(target)
  WHERE target IS NOT NULL ORDER BY target
  ON CONFLICT(owner_id) DO UPDATE SET revision=sync.revision+1,updated_at=clock_timestamp();
$function$;

CREATE FUNCTION social_private.default_name(p_owner uuid)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $function$
  SELECT coalesce((
    SELECT n.clean FROM auth.users u
    CROSS JOIN LATERAL (VALUES(u.raw_user_meta_data->>'full_name',1),(u.raw_user_meta_data->>'name',2)) AS v(value,priority)
    CROSS JOIN LATERAL (SELECT left(btrim(regexp_replace(v.value,'[[:space:]]+',' ','g')),40) AS clean) n
    WHERE u.id=p_owner AND char_length(n.clean)>=2 AND strpos(v.value,'@')=0 AND n.clean !~ '[[:cntrl:]]'
    ORDER BY v.priority LIMIT 1
  ),'CricChaos Player');
$function$;

CREATE FUNCTION public.cc_friends_home()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE caller uuid:=social_private.actor(); my social_private.profiles%ROWTYPE; result jsonb;
BEGIN
  SELECT * INTO my FROM social_private.profiles p WHERE p.owner_id=caller;
  WITH own_pairs AS (
    SELECT f.request_id,f.requested_by,f.status,f.requested_at,
      p.peer_id,p.display_name,p.enabled AS other_enabled
    FROM social_private.friend_pairs f
    JOIN social_private.profiles p ON p.owner_id=CASE WHEN f.user_low=caller THEN f.user_high ELSE f.user_low END
    WHERE (f.user_low=caller OR f.user_high=caller) AND f.status IN ('accepted','pending')
  )
  SELECT jsonb_build_object(
    'profile',jsonb_build_object('enabled',coalesce(my.enabled,false),'code',my.code,
      'display_name',coalesce(my.display_name,social_private.default_name(caller))),
    'friends',coalesce((SELECT jsonb_agg(jsonb_build_object('peer_id',p.peer_id,'display_name',p.display_name,
      'can_invite',coalesce(my.enabled,false) AND p.other_enabled) ORDER BY lower(p.display_name),p.peer_id)
      FROM own_pairs p WHERE p.status='accepted'),'[]'::jsonb),
    'incoming',coalesce((SELECT jsonb_agg(jsonb_build_object('request_id',p.request_id,'display_name',p.display_name,
      'created_at',p.requested_at) ORDER BY p.requested_at DESC,p.request_id)
      FROM own_pairs p WHERE p.status='pending' AND p.requested_by<>caller),'[]'::jsonb),
    'outgoing',coalesce((SELECT jsonb_agg(jsonb_build_object('request_id',p.request_id,'display_name',p.display_name,
      'created_at',p.requested_at) ORDER BY p.requested_at DESC,p.request_id)
      FROM own_pairs p WHERE p.status='pending' AND p.requested_by=caller),'[]'::jsonb)
  ) INTO result;
  RETURN result;
END
$function$;

CREATE FUNCTION public.cc_friends_set_profile(p_enabled boolean,p_display_name text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE caller uuid:=social_private.actor(); my social_private.profiles%ROWTYPE;
  label text; next_code text; others uuid[]; i integer;
BEGIN
  IF p_enabled IS NULL THEN RAISE EXCEPTION 'Choose whether friend sharing is enabled'; END IF;
  IF p_display_name IS NOT NULL THEN
    IF octet_length(p_display_name)>400 THEN RAISE EXCEPTION 'Use a display name of 2–40 characters, not an email address'; END IF;
    label:=btrim(regexp_replace(p_display_name,'[[:space:]]+',' ','g'));
    IF char_length(label) NOT BETWEEN 2 AND 40 OR strpos(label,'@')>0 OR label~'[[:cntrl:]]' THEN
      RAISE EXCEPTION 'Use a display name of 2–40 characters, not an email address';
    END IF;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('cc:friends:owner:'||caller::text,0));
  SELECT * INTO my FROM social_private.profiles p WHERE p.owner_id=caller;
  label:=coalesce(label,my.display_name,social_private.default_name(caller));
  IF my.owner_id IS NOT NULL AND my.enabled=p_enabled AND my.display_name=label THEN RETURN public.cc_friends_home(); END IF;
  IF my.owner_id IS NULL AND NOT p_enabled THEN RETURN public.cc_friends_home(); END IF;

  FOR i IN 1..4 LOOP
    -- Two random portions avoid the fixed version/variant bits of a UUID.
    next_code:=CASE WHEN p_enabled THEN coalesce(my.code,upper(
      substr(replace(gen_random_uuid()::text,'-',''),1,12)||substr(replace(gen_random_uuid()::text,'-',''),1,4)
    )) ELSE NULL END;
    BEGIN
      INSERT INTO social_private.profiles(owner_id,enabled,code,display_name)
      VALUES(caller,p_enabled,next_code,label)
      ON CONFLICT(owner_id) DO UPDATE SET enabled=excluded.enabled,code=excluded.code,
        display_name=excluded.display_name,updated_at=clock_timestamp();
      EXIT;
    EXCEPTION WHEN unique_violation THEN
      IF i=4 THEN RAISE EXCEPTION 'Could not assign a friend code; try again'; END IF;
    END;
  END LOOP;

  SELECT array_agg(CASE WHEN f.user_low=caller THEN f.user_high ELSE f.user_low END) INTO others
  FROM social_private.friend_pairs f
  WHERE (f.user_low=caller OR f.user_high=caller) AND f.status IN ('pending','accepted');
  PERFORM social_private.bump(ARRAY[caller]||coalesce(others,ARRAY[]::uuid[]));
  RETURN public.cc_friends_home();
END
$function$;

CREATE FUNCTION public.cc_friends_send(p_code text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE caller uuid:=social_private.actor(); recipient uuid; clean text;
  first_id uuid; second_id uuid; opened boolean;
  pair social_private.friend_pairs%ROWTYPE; stamp timestamptz;
BEGIN
  IF p_code IS NULL OR octet_length(p_code)>100 THEN
    RAISE EXCEPTION 'Friend code not found or no longer active';
  END IF;
  clean:=upper(regexp_replace(p_code,'[[:space:]-]+','','g'));
  IF clean !~ '^[0-9A-F]{16}$' THEN RAISE EXCEPTION 'Friend code not found or no longer active'; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('cc:friends:owner:'||caller::text,0));
  IF NOT EXISTS(SELECT 1 FROM social_private.profiles p WHERE p.owner_id=caller AND p.enabled) THEN
    RAISE EXCEPTION 'Enable friend sharing first';
  END IF;
  SELECT p.owner_id INTO recipient FROM social_private.profiles p WHERE p.code=clean AND p.enabled;
  IF recipient IS NULL THEN RAISE EXCEPTION 'Friend code not found or no longer active'; END IF;
  IF recipient=caller THEN RAISE EXCEPTION 'That is your own friend code'; END IF;
  first_id:=least(caller,recipient); second_id:=greatest(caller,recipient);

  -- Separately serialize the symmetric pair. Opposite-direction requests never
  -- implicitly accept each other, including concurrent sends.
  PERFORM pg_advisory_xact_lock(hashtextextended('cc:friends:pair:'||first_id::text||':'||second_id::text,0));
  SELECT * INTO pair FROM social_private.friend_pairs f WHERE f.user_low=first_id AND f.user_high=second_id FOR UPDATE;
  IF pair.status='accepted' OR (pair.status='pending' AND pair.requested_by=caller) THEN
    RETURN public.cc_friends_home();
  END IF;
  IF pair.status='pending' THEN RAISE EXCEPTION 'They already sent you a request. Review Incoming'; END IF;
  IF NOT EXISTS (SELECT 1 FROM social_private.profiles p WHERE p.owner_id=recipient AND p.enabled AND p.code=clean) THEN
    RAISE EXCEPTION 'Friend code not found or no longer active';
  END IF;
  stamp:=clock_timestamp();
  IF (pair.status='declined' AND pair.updated_at>stamp-interval '24 hours') OR
     (pair.status='removed' AND pair.updated_at>stamp-interval '1 hour') THEN
    RAISE EXCEPTION 'Please wait before sending another request to this friend';
  END IF;
  DELETE FROM social_private.request_sends r WHERE r.owner_id=caller AND r.sent_at<=stamp-interval '24 hours';
  SELECT count(*) FILTER(WHERE r.sent_at>stamp-interval '1 hour')<8 AND count(*)<25
  INTO opened FROM social_private.request_sends r WHERE r.owner_id=caller;
  IF NOT opened OR (SELECT count(*) FROM social_private.friend_pairs f
    WHERE (f.user_low=caller OR f.user_high=caller) AND f.status='pending' AND f.requested_by=caller)>=20 THEN
    RAISE EXCEPTION 'Friend request limit reached; try again later';
  END IF;

  INSERT INTO social_private.friend_pairs AS f(user_low,user_high,requested_by,status,requested_at,updated_at)
  VALUES(first_id,second_id,caller,'pending',stamp,stamp)
  ON CONFLICT(user_low,user_high) DO UPDATE SET request_id=gen_random_uuid(),requested_by=excluded.requested_by,
    status='pending',requested_at=excluded.requested_at,updated_at=excluded.updated_at;
  INSERT INTO social_private.request_sends(owner_id,sent_at) VALUES(caller,stamp);
  PERFORM social_private.bump(ARRAY[caller,recipient]);
  RETURN public.cc_friends_home();
END
$function$;

CREATE FUNCTION public.cc_friends_respond(p_request uuid,p_action text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE caller uuid:=social_private.actor(); pair social_private.friend_pairs%ROWTYPE; next_status text;
BEGIN
  IF p_action IS NULL OR p_action NOT IN ('accept','decline','withdraw') THEN
    RAISE EXCEPTION 'Unknown friend request action';
  END IF;
  SELECT * INTO pair FROM social_private.friend_pairs f
  WHERE f.request_id=p_request AND (f.user_low=caller OR f.user_high=caller) AND f.status='pending'
  FOR UPDATE;
  IF NOT FOUND OR (p_action='withdraw') IS DISTINCT FROM (pair.requested_by=caller) THEN
    RAISE EXCEPTION 'Pending friend request not found';
  END IF;
  IF p_action='accept' AND (SELECT count(*) FROM social_private.profiles p
    WHERE p.owner_id IN (pair.user_low,pair.user_high) AND p.enabled)<>2 THEN
    RAISE EXCEPTION 'Both players must enable friend sharing before accepting';
  END IF;
  next_status:=CASE p_action WHEN 'accept' THEN 'accepted' WHEN 'decline' THEN 'declined' ELSE 'withdrawn' END;
  UPDATE social_private.friend_pairs SET status=next_status,updated_at=clock_timestamp()
  WHERE user_low=pair.user_low AND user_high=pair.user_high;
  PERFORM social_private.bump(ARRAY[pair.user_low,pair.user_high]);
  RETURN public.cc_friends_home();
END
$function$;

CREATE FUNCTION public.cc_friends_remove(p_peer uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE caller uuid:=social_private.actor(); other_id uuid; pair social_private.friend_pairs%ROWTYPE;
BEGIN
  SELECT p.owner_id INTO other_id FROM social_private.profiles p WHERE p.peer_id=p_peer;
  SELECT * INTO pair FROM social_private.friend_pairs f
  WHERE f.user_low=least(caller,other_id) AND f.user_high=greatest(caller,other_id)
    AND f.status='accepted' AND other_id IS NOT NULL AND other_id<>caller
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Friend not found'; END IF;
  UPDATE social_private.friend_pairs SET status='removed',updated_at=clock_timestamp()
  WHERE user_low=pair.user_low AND user_high=pair.user_high;
  PERFORM social_private.bump(ARRAY[caller,other_id]);
  RETURN public.cc_friends_home();
END
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA social_private FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION social_private.is_signed_in() TO authenticated;
REVOKE ALL ON FUNCTION public.cc_friends_home(),public.cc_friends_set_profile(boolean,text),
  public.cc_friends_send(text),public.cc_friends_respond(uuid,text),public.cc_friends_remove(uuid)
  FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.cc_friends_home(),public.cc_friends_set_profile(boolean,text),
  public.cc_friends_send(text),public.cc_friends_respond(uuid,text),public.cc_friends_remove(uuid)
  TO authenticated;

DO $publication$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication p WHERE p.pubname='supabase_realtime' AND p.puballtables) THEN
    RAISE EXCEPTION 'Friends requires a table-scoped Realtime publication';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_publication p WHERE p.pubname='supabase_realtime' AND NOT p.puballtables)
    AND NOT EXISTS (SELECT 1 FROM pg_publication_tables p WHERE p.pubname='supabase_realtime'
       AND p.schemaname='public' AND p.tablename='cc_social_sync') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.cc_social_sync;
  END IF;
END
$publication$;
