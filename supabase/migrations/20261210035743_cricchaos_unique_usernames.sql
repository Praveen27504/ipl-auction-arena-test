-- Account-owned handles; retain existing friend links and opt-in settings.
ALTER TABLE social_private.profiles
  ADD COLUMN username text COLLATE "C",
  ADD CONSTRAINT cc_social_username_format CHECK (username ~ '^[a-z0-9_]{3,20}$'),
  ADD CONSTRAINT cc_social_username_unique UNIQUE (username);

CREATE OR REPLACE FUNCTION public.cc_friends_home()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE caller uuid:=social_private.actor(); my social_private.profiles%ROWTYPE; result jsonb;
BEGIN
  SELECT * INTO my FROM social_private.profiles p WHERE p.owner_id=caller;
  WITH own_pairs AS (
    SELECT f.request_id,f.requested_by,f.status,f.requested_at,
      p.peer_id,CASE WHEN p.username IS NOT NULL THEN '@'||p.username ELSE p.display_name END AS display_name,p.enabled AS other_enabled
    FROM social_private.friend_pairs f
    JOIN social_private.profiles p ON p.owner_id=CASE WHEN f.user_low=caller THEN f.user_high ELSE f.user_low END
    WHERE (f.user_low=caller OR f.user_high=caller) AND f.status IN ('accepted','pending')
  )
  SELECT jsonb_build_object(
    'profile',jsonb_build_object('enabled',coalesce(my.enabled,false),'code',my.code,
      'username',my.username,'display_name',my.display_name),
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

CREATE OR REPLACE FUNCTION public.cc_friends_set_profile(p_enabled boolean,p_display_name text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE caller uuid:=social_private.actor(); my social_private.profiles%ROWTYPE;
  next_code text; others uuid[]; i integer;
BEGIN
  IF p_enabled IS NULL THEN RAISE EXCEPTION 'Choose whether friend sharing is enabled'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cc:friends:owner:'||caller::text,0));
  SELECT * INTO my FROM social_private.profiles p WHERE p.owner_id=caller;
  IF p_enabled AND my.username IS NULL THEN
    RAISE EXCEPTION 'Choose a unique username in My Profile before turning on Friends.';
  END IF;
  -- Keep the deprecated display-name argument for cached clients, but never use it.
  IF my.owner_id IS NULL OR my.enabled=p_enabled THEN RETURN public.cc_friends_home(); END IF;

  FOR i IN 1..4 LOOP
    -- Two random portions avoid the fixed version/variant bits of a UUID.
    next_code:=CASE WHEN p_enabled THEN coalesce(my.code,upper(
      substr(replace(gen_random_uuid()::text,'-',''),1,12)||substr(replace(gen_random_uuid()::text,'-',''),1,4)
    )) ELSE NULL END;
    BEGIN
      UPDATE social_private.profiles SET enabled=p_enabled,code=next_code,updated_at=clock_timestamp()
      WHERE owner_id=caller;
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

CREATE OR REPLACE FUNCTION social_private.game_invite_json(p_inv social_private.game_invites)
RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $function$
  SELECT jsonb_build_object(
    'id',p_inv.id,'kind',p_inv.kind,'room_code',p_inv.room_code,'room_name',p_inv.room_name,
    'sender_id',p.peer_id,'sender_name',CASE WHEN p.username IS NOT NULL THEN '@'||p.username ELSE p.display_name END,
    'created_at',p_inv.created_at,'expires_at',p_inv.expires_at,'seen_at',p_inv.seen_at,
    'status',CASE WHEN p_inv.expires_at<=statement_timestamp() THEN 'expired'
                  WHEN p_inv.seen_at IS NOT NULL THEN 'seen' ELSE 'pending' END
  )
  FROM social_private.profiles p
  WHERE p.owner_id=p_inv.sender_id AND p.enabled IS TRUE
$function$;

CREATE FUNCTION public.cc_profile_claim_username(p_username text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE
  caller uuid:=social_private.actor();
  wanted text;
  existing text;
  conflict_name text;
  others uuid[];
BEGIN
  IF p_username IS NULL OR octet_length(p_username)>100 THEN
    RAISE EXCEPTION 'Use 3–20 letters, numbers, or underscores.';
  END IF;
  wanted:=lower(regexp_replace(btrim(p_username),'^@','') COLLATE "C");
  IF wanted !~ '^[a-z0-9_]{3,20}$' THEN
    RAISE EXCEPTION 'Use 3–20 letters, numbers, or underscores.';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('cc:friends:owner:'||caller::text,0));
  SELECT p.username INTO existing FROM social_private.profiles p WHERE p.owner_id=caller;
  IF existing=wanted THEN RETURN public.cc_friends_home(); END IF;
  IF existing IS NOT NULL THEN RAISE EXCEPTION 'This account already has a username.'; END IF;

  BEGIN
    INSERT INTO social_private.profiles(owner_id,username,display_name)
    VALUES(caller,wanted,wanted)
    ON CONFLICT(owner_id) DO UPDATE
      SET username=excluded.username,display_name=excluded.display_name,updated_at=clock_timestamp();
  EXCEPTION WHEN unique_violation THEN
    GET STACKED DIAGNOSTICS conflict_name = CONSTRAINT_NAME;
    IF conflict_name='cc_social_username_unique' THEN
      RAISE EXCEPTION 'That username is already taken.';
    END IF;
    RAISE;
  END;

  SELECT array_agg(CASE WHEN f.user_low=caller THEN f.user_high ELSE f.user_low END) INTO others
  FROM social_private.friend_pairs f
  WHERE (f.user_low=caller OR f.user_high=caller) AND f.status IN ('pending','accepted');
  PERFORM social_private.bump(ARRAY[caller]||coalesce(others,ARRAY[]::uuid[]));
  RETURN public.cc_friends_home();
END
$function$;

REVOKE ALL ON FUNCTION public.cc_profile_claim_username(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.cc_profile_claim_username(text) TO authenticated;
