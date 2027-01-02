-- Optional duo mode. Existing rooms default to single impostor.
ALTER TABLE public.impostor_rooms ADD COLUMN impostor_slots integer NOT NULL DEFAULT 1 CHECK (impostor_slots IN (1,2) AND (impostor_slots=1 OR max_players>=6));
ALTER TABLE public.impostor_roles ADD COLUMN impostor_slot integer NOT NULL DEFAULT 1 CHECK(impostor_slot IN (1,2)), ADD COLUMN final_guess_attempt text CHECK(char_length(final_guess_attempt)<=80);
DROP INDEX public.impostor_one_per_round;
CREATE UNIQUE INDEX impostor_one_per_slot ON public.impostor_roles(round_id,impostor_slot) WHERE role='impostor';
ALTER TABLE public.impostor_votes ADD COLUMN second_suspect_id uuid, ADD CONSTRAINT impostor_second_suspect_distinct CHECK(second_suspect_id IS NULL OR (second_suspect_id<>voter_id AND second_suspect_id<>suspect_id)), ADD CONSTRAINT impostor_second_suspect_fk FOREIGN KEY(room_id,second_suspect_id) REFERENCES public.impostor_players(room_id,id) ON DELETE CASCADE;

CREATE OR REPLACE FUNCTION public.impostor_create_room_v3(p_display_name text, p_max_players integer, p_total_rounds integer, p_difficulty text, p_clues_per_player integer, p_clue_seconds integer, p_discussion_seconds integer, p_voting_seconds integer, p_guess_seconds integer, p_decoy_mode boolean, p_blind_impostor boolean, p_impostor_slots integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_result jsonb;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Please sign in first';
    END IF;

    IF p_impostor_slots IS NULL OR p_impostor_slots NOT IN (1,2) THEN RAISE EXCEPTION 'Choose one or two impostors'; END IF;
    IF p_impostor_slots=2 AND p_max_players<6 THEN RAISE EXCEPTION 'Two impostors require at least six players'; END IF;
    IF p_blind_impostor IS NULL THEN
        RAISE EXCEPTION 'Choose an impostor mode';
    END IF;

    IF p_decoy_mode IS NULL THEN
        RAISE EXCEPTION 'Choose a game mode';
    END IF;

    IF p_blind_impostor AND NOT p_decoy_mode THEN
        RAISE EXCEPTION
            'Blind Impostor requires decoy mode';
    END IF;

    v_result := public.impostor_create_room_with_mode(
        p_display_name,
        p_max_players,
        p_total_rounds,
        p_difficulty,
        p_clues_per_player,
        p_clue_seconds,
        p_discussion_seconds,
        p_voting_seconds,
        p_guess_seconds,
        p_decoy_mode
    );

    UPDATE public.impostor_rooms
    SET blind_impostor = p_blind_impostor, impostor_slots = p_impostor_slots
    WHERE id = (v_result->>'room_id')::uuid;

    RETURN v_result || jsonb_build_object(
        'impostor_slots', p_impostor_slots, 'blind_impostor', p_blind_impostor,
        'decoy_mode', p_decoy_mode
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.impostor_create_round_internal(p_room_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_room public.impostor_rooms%ROWTYPE; v_round_id uuid; v_secret_id uuid; v_decoy_id uuid; v_impostor_ids uuid[]; v_round_number integer;
BEGIN
 SELECT * INTO v_room FROM public.impostor_rooms WHERE id=p_room_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Room not found'; END IF;
 IF v_room.status <> 'playing' OR v_room.current_round >= v_room.total_rounds THEN RAISE EXCEPTION 'Championship not active or completed'; END IF;
 IF v_room.current_round>0 AND NOT EXISTS(SELECT 1 FROM public.impostor_rounds WHERE room_id=p_room_id AND round_number=v_room.current_round AND phase='results' AND settled_at IS NOT NULL) THEN RAISE EXCEPTION 'Previous round incomplete'; END IF;
 v_round_number:=v_room.current_round+1;
 SELECT p.id INTO v_secret_id FROM public.impostor_player_pool p WHERE p.active AND p.difficulty=v_room.difficulty
 AND NOT EXISTS(SELECT 1 FROM public.impostor_rounds r WHERE r.room_id=p_room_id AND r.secret_player_id=p.id)
 AND (NOT v_room.decoy_mode OR EXISTS(SELECT 1 FROM public.impostor_decoy_pairs d JOIN public.impostor_player_pool b ON b.id=d.decoy_id AND b.active WHERE d.secret_id=p.id AND (v_room.difficulty='normal' OR d.balanced))) ORDER BY random() LIMIT 1;
 IF v_secret_id IS NULL THEN RAISE EXCEPTION 'No unused eligible cricketers'; END IF;
 IF v_room.decoy_mode THEN
 SELECT d.decoy_id INTO v_decoy_id FROM public.impostor_decoy_pairs d JOIN public.impostor_player_pool b ON b.id=d.decoy_id WHERE d.secret_id=v_secret_id AND b.active AND (v_room.difficulty='normal' OR d.balanced) ORDER BY random() LIMIT 1;
 IF v_decoy_id IS NULL THEN RAISE EXCEPTION 'No matching decoy'; END IF;
 END IF;
 IF (SELECT count(*) FROM public.impostor_players WHERE room_id=p_room_id) < (CASE WHEN v_room.impostor_slots=2 THEN 6 ELSE 3 END) THEN RAISE EXCEPTION 'Insufficient players for this mode'; END IF;
 SELECT array_agg(id) INTO v_impostor_ids FROM (SELECT id FROM public.impostor_players WHERE room_id=p_room_id ORDER BY random() LIMIT v_room.impostor_slots) chosen;
 IF cardinality(v_impostor_ids) IS DISTINCT FROM v_room.impostor_slots THEN RAISE EXCEPTION 'No players'; END IF;
 INSERT INTO public.impostor_rounds(room_id,round_number,phase,secret_player_id,decoy_player_id,current_turn,phase_started_at,phase_ends_at) VALUES(p_room_id,v_round_number,'roles',v_secret_id,v_decoy_id,1,clock_timestamp(),NULL) RETURNING id INTO v_round_id;
 INSERT INTO public.impostor_roles(room_id,round_id,player_id,role,turn_order,role_seen,impostor_slot)
 SELECT p_room_id,v_round_id,p.id,CASE WHEN p.id=ANY(v_impostor_ids) THEN 'impostor' ELSE 'innocent' END,row_number() OVER(ORDER BY random())::integer,false,coalesce(array_position(v_impostor_ids,p.id),1) FROM public.impostor_players p WHERE p.room_id=p_room_id;
 UPDATE public.impostor_players SET impostor_count=impostor_count+1 WHERE id=ANY(v_impostor_ids);
 UPDATE public.impostor_rooms SET current_round=v_round_number WHERE id=p_room_id;
 RETURN v_round_id;
END; $function$;

CREATE OR REPLACE FUNCTION public.impostor_start_game(p_room_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_user_id uuid := auth.uid();
    v_room public.impostor_rooms%ROWTYPE;
    v_player_count integer;
    v_pool_count integer;
    v_round_id uuid;
BEGIN

    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Please sign in first';
    END IF;

    SELECT *
    INTO v_room
    FROM public.impostor_rooms
    WHERE id = p_room_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    IF v_room.host_id <> v_user_id THEN
        RAISE EXCEPTION 'Only the host can start the game';
    END IF;

    IF v_room.status <> 'lobby' THEN
        RAISE EXCEPTION 'Championship already started';
    END IF;

    SELECT count(*)
    INTO v_player_count
    FROM public.impostor_players
    WHERE room_id = p_room_id;

    IF v_room.impostor_slots=2 AND v_player_count<6 THEN RAISE EXCEPTION 'At least six players are required for two impostors'; END IF;
    IF v_player_count < 3 THEN
        RAISE EXCEPTION 'At least 3 players are required';
    END IF;

    IF v_player_count > v_room.max_players THEN
        RAISE EXCEPTION 'Invalid player count';
    END IF;

    SELECT count(*)
    INTO v_pool_count
    FROM public.impostor_player_pool
    WHERE active = true
    AND difficulty = v_room.difficulty;

    IF v_pool_count < v_room.total_rounds THEN
        RAISE EXCEPTION 'Insufficient cricketers in player pool';
    END IF;

    UPDATE public.impostor_rooms
    SET
        status = 'playing',
        current_round = 0
    WHERE id = p_room_id;

    UPDATE public.impostor_players
    SET
        score = 0,
        impostor_count = 0,
        impostor_wins = 0,
        correct_votes = 0
    WHERE room_id = p_room_id;

    v_round_id :=
        public.impostor_create_round_internal(p_room_id);

    -- Never return the secret player or impostor ID.

    RETURN jsonb_build_object(
        'success', true,
        'room_id', p_room_id,
        'round_id', v_round_id,
        'round_number', 1,
        'phase', 'roles'
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.impostor_get_lobby(p_room_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_user_id uuid := auth.uid();
    v_room public.impostor_rooms%ROWTYPE;
    v_player_id uuid;
    v_players jsonb;
BEGIN

    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Please sign in first';
    END IF;

    SELECT id
    INTO v_player_id
    FROM public.impostor_players
    WHERE room_id = p_room_id
    AND user_id = v_user_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'You are not a member of this room';
    END IF;

    SELECT *
    INTO v_room
    FROM public.impostor_rooms
    WHERE id = p_room_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    SELECT coalesce(
        jsonb_agg(
            jsonb_build_object(
                'player_id', id,
                'display_name', display_name,
                'score', score,
                'is_host', user_id = v_room.host_id,
                'is_me', user_id = v_user_id,
                'joined_at', joined_at
            )
            ORDER BY joined_at, id
        ),
        '[]'::jsonb
    )
    INTO v_players
    FROM public.impostor_players
    WHERE room_id = p_room_id;

    RETURN jsonb_build_object(
        'impostor_slots', v_room.impostor_slots,
        'room_id', v_room.id,
        'room_code', v_room.code,
        'status', v_room.status,
        'max_players', v_room.max_players,
        'total_rounds', v_room.total_rounds,
        'current_round', v_room.current_round,
        'difficulty', v_room.difficulty,
        'clues_per_player', v_room.clues_per_player,
        'clue_seconds', v_room.clue_seconds,
        'discussion_seconds', v_room.discussion_seconds,
        'voting_seconds', v_room.voting_seconds,
        'guess_seconds', v_room.guess_seconds,
        'my_player_id', v_player_id,
        'is_host', v_room.host_id = v_user_id,
        'player_count', jsonb_array_length(v_players),
        'players', v_players
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.impostor_get_game_state(p_room_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_user_id uuid := auth.uid();
    v_my_player_id uuid;
    v_room public.impostor_rooms%ROWTYPE;
    v_round public.impostor_rounds%ROWTYPE;
    v_players jsonb;
    v_clues jsonb;
    v_player_count integer;
    v_ready_count integer;
    v_turn_order integer;
    v_clue_number integer;
    v_active_player_id uuid;
    v_active_player_name text;
BEGIN

    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Please sign in first';
    END IF;

    SELECT id
    INTO v_my_player_id
    FROM public.impostor_players
    WHERE room_id = p_room_id
    AND user_id = v_user_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'You are not a room member';
    END IF;

    -- Keep the state consistent while another
    -- transaction may be advancing the game.

    SELECT *
    INTO v_room
    FROM public.impostor_rooms
    WHERE id = p_room_id
    FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    IF v_room.current_round = 0 THEN

        RETURN public.impostor_get_lobby(p_room_id);

    END IF;

    SELECT *
    INTO v_round
    FROM public.impostor_rounds
    WHERE room_id = p_room_id
    AND round_number = v_room.current_round;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Current round not found';
    END IF;

    SELECT
        count(*),
        count(*) FILTER (WHERE role_seen)
    INTO
        v_player_count,
        v_ready_count
    FROM public.impostor_roles
    WHERE round_id = v_round.id;

    SELECT coalesce(
        jsonb_agg(
            jsonb_build_object(
                'player_id', p.id,
                'display_name', p.display_name,
                'score', p.score,
                'is_host', p.user_id = v_room.host_id,
                'is_me', p.id = v_my_player_id,
                'role_seen', r.role_seen,
                'turn_order', r.turn_order
            )
            ORDER BY r.turn_order
        ),
        '[]'::jsonb
    )
    INTO v_players
    FROM public.impostor_players p
    JOIN public.impostor_roles r
        ON r.player_id = p.id
    WHERE p.room_id = p_room_id
    AND r.round_id = v_round.id;

    IF v_round.phase = 'clues'
       AND v_player_count > 0 THEN

        v_turn_order :=
            ((v_round.current_turn - 1) % v_player_count) + 1;

        v_clue_number :=
            ((v_round.current_turn - 1) / v_player_count) + 1;

        SELECT p.id, p.display_name
        INTO v_active_player_id, v_active_player_name
        FROM public.impostor_roles r
        JOIN public.impostor_players p
            ON p.id = r.player_id
        WHERE r.round_id = v_round.id
        AND r.turn_order = v_turn_order;

    END IF;

    SELECT coalesce(
        jsonb_agg(
            jsonb_build_object(
                'clue_id', c.id,
                'player_id', p.id,
                'display_name', p.display_name,
                'clue_number', c.clue_number,
                'clue', c.clue,
                'created_at', c.created_at
            )
            ORDER BY c.clue_number, r.turn_order
        ),
        '[]'::jsonb
    )
    INTO v_clues
    FROM public.impostor_clues c
    JOIN public.impostor_players p
        ON p.id = c.player_id
    JOIN public.impostor_roles r
        ON r.player_id = c.player_id
        AND r.round_id = c.round_id
    WHERE c.round_id = v_round.id;

    -- Explicitly return only non-secret fields.

    RETURN jsonb_build_object(
        'impostor_slots', v_room.impostor_slots,
        'room_id', p_room_id,
        'room_code', v_room.code,
        'room_status', v_room.status,
        'round_id', v_round.id,
        'round_number', v_round.round_number,
        'total_rounds', v_room.total_rounds,
        'difficulty', v_room.difficulty,
        'phase', v_round.phase,
        'current_turn', v_round.current_turn,
        'clue_number', v_clue_number,
        'clues_per_player', v_room.clues_per_player,
        'total_clue_turns',
            v_player_count * v_room.clues_per_player,
        'phase_started_at', v_round.phase_started_at,
        'phase_ends_at', v_round.phase_ends_at,
        'server_time', clock_timestamp(),
        'my_player_id', v_my_player_id,
        'is_host', v_user_id = v_room.host_id,
        'is_my_turn', coalesce(
            v_active_player_id = v_my_player_id,
            false
        ),
        'active_player_id', v_active_player_id,
        'active_player_name', v_active_player_name,
        'ready_count', v_ready_count,
        'player_count', v_player_count,
        'players', v_players,
        'clues', v_clues
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.impostor_get_voting_status(p_room_id uuid, p_round_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_user_id uuid := auth.uid();
    v_player_id uuid;
    v_room public.impostor_rooms%ROWTYPE;
    v_round public.impostor_rounds%ROWTYPE;
    v_vote_count integer;
    v_player_count integer;
    v_has_voted boolean;
    v_my_vote uuid;
    v_candidates jsonb;
BEGIN

    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Please sign in first';
    END IF;

    SELECT id
    INTO v_player_id
    FROM public.impostor_players
    WHERE room_id = p_room_id
    AND user_id = v_user_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'You are not a room member';
    END IF;

    SELECT *
    INTO v_room
    FROM public.impostor_rooms
    WHERE id = p_room_id
    FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    SELECT *
    INTO v_round
    FROM public.impostor_rounds
    WHERE id = p_round_id
    AND room_id = p_room_id
    AND round_number = v_room.current_round;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invalid or outdated round';
    END IF;

    SELECT count(*)
    INTO v_vote_count
    FROM public.impostor_votes
    WHERE round_id = p_round_id;

    SELECT count(*)
    INTO v_player_count
    FROM public.impostor_roles
    WHERE round_id = p_round_id;

    -- A player can retrieve only their own vote.

    SELECT suspect_id
    INTO v_my_vote
    FROM public.impostor_votes
    WHERE round_id = p_round_id
    AND voter_id = v_player_id;

    v_has_voted := FOUND;

    -- Eligible voting candidates.

    SELECT coalesce(
        jsonb_agg(
            jsonb_build_object(
                'player_id', p.id,
                'display_name', p.display_name
            )
            ORDER BY p.display_name
        ),
        '[]'::jsonb
    )
    INTO v_candidates
    FROM public.impostor_players p
    JOIN public.impostor_roles r
        ON r.player_id = p.id
    WHERE r.round_id = p_round_id
    AND p.room_id = p_room_id
    AND p.id <> v_player_id;

    RETURN jsonb_build_object(
        'impostor_slots', v_room.impostor_slots,
        'room_id', p_room_id,
        'round_id', p_round_id,
        'phase', v_round.phase,
        'phase_ends_at', v_round.phase_ends_at,
        'server_time', clock_timestamp(),
        'votes_received', v_vote_count,
        'total_players', v_player_count,
        'has_voted', v_has_voted,
        'my_vote', v_my_vote,
        'candidates', v_candidates
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.impostor_get_my_role(p_room_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_user_id uuid := auth.uid();
    v_player_id uuid;
    v_room public.impostor_rooms%ROWTYPE;
    v_round public.impostor_rounds%ROWTYPE;
    v_role public.impostor_roles%ROWTYPE;
    v_secret_name text;
    v_decoy_name text;
    v_result jsonb;
BEGIN
    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Please sign in first';
    END IF;

    SELECT id INTO v_player_id
    FROM public.impostor_players
    WHERE room_id = p_room_id
    AND user_id = v_user_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'You are not a member of this room';
    END IF;

    SELECT * INTO v_room
    FROM public.impostor_rooms
    WHERE id = p_room_id
    FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    SELECT * INTO v_round
    FROM public.impostor_rounds
    WHERE room_id = p_room_id
    AND round_number = v_room.current_round;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Current round not found';
    END IF;

    SELECT * INTO v_role
    FROM public.impostor_roles
    WHERE round_id = v_round.id
    AND player_id = v_player_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Your role has not been assigned';
    END IF;

    IF v_role.role = 'innocent' THEN

        SELECT name INTO v_secret_name
        FROM public.impostor_player_pool
        WHERE id = v_round.secret_player_id;

    ELSE

        SELECT name INTO v_decoy_name
        FROM public.impostor_player_pool
        WHERE id = v_round.decoy_player_id;

    END IF;

    v_result := jsonb_build_object(
        'room_id', p_room_id,
        'round_id', v_round.id,
        'round_number', v_round.round_number,
        'player_id', v_player_id,
        'turn_order', v_role.turn_order,
        'role_seen', v_role.role_seen,
        'phase', v_round.phase
    );

    -- Decoy-based gameplay.

    IF v_room.decoy_mode THEN

        IF coalesce(
            v_secret_name, v_decoy_name
        ) IS NULL THEN
            RAISE EXCEPTION
                'Assigned cricketer unavailable';
        END IF;

        v_result := v_result || jsonb_build_object(
            'assigned_cricketer',
            coalesce(v_secret_name, v_decoy_name),
            'blind_impostor',
            v_room.blind_impostor
        );

        -- Aware mode reveals the player's own role.

        IF NOT v_room.blind_impostor THEN

            v_result := v_result ||
                jsonb_build_object(
                    'role', v_role.role
                );

        END IF;

        -- Final guess permission.

        IF v_round.phase = 'final_guess' THEN

            v_result := v_result ||
                jsonb_build_object(
                    'can_guess',
                    v_role.role = 'impostor' AND v_role.final_guess_attempt IS NULL,
                    'guess_submitted', v_role.final_guess_attempt IS NOT NULL
                );

        END IF;

        RETURN v_result;

    END IF;

    -- Preserve existing classic rooms.

    RETURN v_result || jsonb_build_object(
        'role', v_role.role,
        'secret_cricketer', v_secret_name,
        'decoy_cricketer', v_decoy_name,
        'blind_impostor', false,
        'can_guess', v_role.role='impostor' AND v_role.final_guess_attempt IS NULL,
        'guess_submitted', v_role.final_guess_attempt IS NOT NULL
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.impostor_submit_vote(p_room_id uuid, p_round_id uuid, p_suspect_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_user_id uuid := auth.uid();
    v_player_id uuid;
    v_room public.impostor_rooms%ROWTYPE;
    v_round public.impostor_rounds%ROWTYPE;
    v_vote_count integer;
    v_player_count integer;
BEGIN

    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Please sign in first';
    END IF;

    SELECT *
    INTO v_room
    FROM public.impostor_rooms
    WHERE id = p_room_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    SELECT id
    INTO v_player_id
    FROM public.impostor_players
    WHERE room_id = p_room_id
    AND user_id = v_user_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'You are not a room member';
    END IF;

    SELECT *
    INTO v_round
    FROM public.impostor_rounds
    WHERE id = p_round_id
    AND room_id = p_room_id
    AND round_number = v_room.current_round
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invalid or outdated round';
    END IF;

    IF v_room.status <> 'playing'
       OR v_round.phase <> 'voting' THEN
        RAISE EXCEPTION 'Voting is not active';
    END IF;

    IF v_round.phase_ends_at IS NULL
       OR clock_timestamp() >= v_round.phase_ends_at THEN
        RAISE EXCEPTION 'Voting time has expired';
    END IF;

    IF v_room.impostor_slots=2 THEN RAISE EXCEPTION 'Select two different suspects in the updated game'; END IF;
    -- Confirm that the voter belongs to the round.

    IF NOT EXISTS (
        SELECT 1
        FROM public.impostor_roles
        WHERE round_id = p_round_id
        AND player_id = v_player_id
    ) THEN
        RAISE EXCEPTION 'You are not part of this round';
    END IF;

    IF p_suspect_id IS NULL THEN
        RAISE EXCEPTION 'Select a player';
    END IF;

    -- Players cannot vote for themselves.

    IF p_suspect_id = v_player_id THEN
        RAISE EXCEPTION 'You cannot vote for yourself';
    END IF;

    -- Verify that the accused player
    -- belongs to the same round.

    IF NOT EXISTS (
        SELECT 1
        FROM public.impostor_roles
        WHERE round_id = p_round_id
        AND player_id = p_suspect_id
    ) THEN
        RAISE EXCEPTION 'Invalid voting target';
    END IF;

    -- Prevent duplicate votes.

    IF EXISTS (
        SELECT 1
        FROM public.impostor_votes
        WHERE round_id = p_round_id
        AND voter_id = v_player_id
    ) THEN
        RAISE EXCEPTION 'Your vote is already locked';
    END IF;

    INSERT INTO public.impostor_votes (
        room_id,
        round_id,
        voter_id,
        suspect_id,
        created_at
    )
    VALUES (
        p_room_id,
        p_round_id,
        v_player_id,
        p_suspect_id,
        clock_timestamp()
    );

    SELECT count(*)
    INTO v_vote_count
    FROM public.impostor_votes
    WHERE round_id = p_round_id;

    SELECT count(*)
    INTO v_player_count
    FROM public.impostor_roles
    WHERE round_id = p_round_id;

    -- Resolve immediately once everyone votes.

    IF v_vote_count = v_player_count THEN

        RETURN
            public.impostor_resolve_voting_internal(
                p_room_id,
                p_round_id
            )
            || jsonb_build_object(
                'vote_submitted', true
            );

    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'vote_submitted', true,
        'votes_received', v_vote_count,
        'total_players', v_player_count,
        'phase', 'voting',
        'phase_ends_at', v_round.phase_ends_at
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.impostor_submit_vote_v2(p_room_id uuid, p_round_id uuid, p_suspect_id uuid, p_suspect2_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_user_id uuid := auth.uid();
    v_player_id uuid;
    v_room public.impostor_rooms%ROWTYPE;
    v_round public.impostor_rounds%ROWTYPE;
    v_vote_count integer;
    v_player_count integer;
BEGIN

    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Please sign in first';
    END IF;

    SELECT *
    INTO v_room
    FROM public.impostor_rooms
    WHERE id = p_room_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    SELECT id
    INTO v_player_id
    FROM public.impostor_players
    WHERE room_id = p_room_id
    AND user_id = v_user_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'You are not a room member';
    END IF;

    SELECT *
    INTO v_round
    FROM public.impostor_rounds
    WHERE id = p_round_id
    AND room_id = p_room_id
    AND round_number = v_room.current_round
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invalid or outdated round';
    END IF;

    IF v_room.status <> 'playing'
       OR v_round.phase <> 'voting' THEN
        RAISE EXCEPTION 'Voting is not active';
    END IF;

    IF v_round.phase_ends_at IS NULL
       OR clock_timestamp() >= v_round.phase_ends_at THEN
        RAISE EXCEPTION 'Voting time has expired';
    END IF;

    -- Confirm that the voter belongs to the round.

    IF NOT EXISTS (
        SELECT 1
        FROM public.impostor_roles
        WHERE round_id = p_round_id
        AND player_id = v_player_id
    ) THEN
        RAISE EXCEPTION 'You are not part of this round';
    END IF;

    IF p_suspect_id IS NULL THEN
        RAISE EXCEPTION 'Select a player';
    END IF;

    -- Players cannot vote for themselves.

    IF p_suspect_id = v_player_id THEN
        RAISE EXCEPTION 'You cannot vote for yourself';
    END IF;

    -- Verify that the accused player
    -- belongs to the same round.

    IF NOT EXISTS (
        SELECT 1
        FROM public.impostor_roles
        WHERE round_id = p_round_id
        AND player_id = p_suspect_id
    ) THEN
        RAISE EXCEPTION 'Invalid voting target';
    END IF;

    IF v_room.impostor_slots=2 THEN
        IF p_suspect2_id IS NULL OR p_suspect2_id=p_suspect_id OR p_suspect2_id=v_player_id OR NOT EXISTS(SELECT 1 FROM public.impostor_roles WHERE round_id=p_round_id AND player_id=p_suspect2_id) THEN RAISE EXCEPTION 'Select two different players other than yourself'; END IF;
    ELSIF p_suspect2_id IS NOT NULL THEN RAISE EXCEPTION 'Select only one suspect'; END IF;
    -- Prevent duplicate votes.

    IF EXISTS (
        SELECT 1
        FROM public.impostor_votes
        WHERE round_id = p_round_id
        AND voter_id = v_player_id
    ) THEN
        RAISE EXCEPTION 'Your vote is already locked';
    END IF;

    INSERT INTO public.impostor_votes (
        room_id,
        round_id,
        voter_id,
        suspect_id,
        second_suspect_id,
        created_at
    )
    VALUES (
        p_room_id,
        p_round_id,
        v_player_id,
        p_suspect_id,
        p_suspect2_id,
        clock_timestamp()
    );

    SELECT count(*)
    INTO v_vote_count
    FROM public.impostor_votes
    WHERE round_id = p_round_id;

    SELECT count(*)
    INTO v_player_count
    FROM public.impostor_roles
    WHERE round_id = p_round_id;

    -- Resolve immediately once everyone votes.

    IF v_vote_count = v_player_count THEN

        RETURN
            public.impostor_resolve_voting_internal(
                p_room_id,
                p_round_id
            )
            || jsonb_build_object(
                'vote_submitted', true
            );

    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'vote_submitted', true,
        'votes_received', v_vote_count,
        'total_players', v_player_count,
        'phase', 'voting',
        'phase_ends_at', v_round.phase_ends_at
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.impostor_resolve_voting_internal(p_room_id uuid, p_round_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_room public.impostor_rooms%ROWTYPE;
    v_round public.impostor_rounds%ROWTYPE;
    v_impostor_id uuid;
    v_accused_id uuid;
    v_max_votes integer;
    v_tied_count integer;
    v_caught boolean;
    v_now timestamptz;
BEGIN

    SELECT *
    INTO v_room
    FROM public.impostor_rooms
    WHERE id = p_room_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    SELECT *
    INTO v_round
    FROM public.impostor_rounds
    WHERE id = p_round_id
    AND room_id = p_room_id
    AND round_number = v_room.current_round
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invalid round';
    END IF;

    -- Prevent duplicate voting resolution.

    IF v_room.status <> 'playing'
       OR v_round.phase <> 'voting' THEN

        RETURN jsonb_build_object(
            'success', true,
            'advanced', false,
            'phase', v_round.phase,
            'phase_ends_at', v_round.phase_ends_at
        );

    END IF;

    -- Retrieve the actual impostor privately.

    SELECT player_id
    INTO v_impostor_id
    FROM public.impostor_roles
    WHERE round_id = p_round_id
    AND role = 'impostor';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Impostor role not found';
    END IF;

    -- Calculate the highest number of votes.

    SELECT coalesce(max(vote_count), 0)
    INTO v_max_votes
    FROM (
        SELECT count(*) AS vote_count
        FROM public.impostor_votes
        WHERE round_id = p_round_id
        GROUP BY suspect_id
    ) AS vote_totals;

    v_caught := false;
    IF v_room.impostor_slots=2 THEN
        -- Both impostors must be the two highest vote recipients, with no tie for the second spot.
        WITH totals AS (SELECT suspect_id,count(*) AS votes FROM (SELECT suspect_id FROM public.impostor_votes WHERE round_id=p_round_id UNION ALL SELECT second_suspect_id FROM public.impostor_votes WHERE round_id=p_round_id AND second_suspect_id IS NOT NULL) ballot GROUP BY suspect_id), ranked AS (SELECT suspect_id,votes,row_number() OVER (ORDER BY votes DESC,suspect_id) AS rank FROM totals)
        SELECT coalesce((SELECT count(*)=2 AND bool_and(EXISTS(SELECT 1 FROM public.impostor_roles a WHERE a.round_id=p_round_id AND a.player_id=ranked.suspect_id AND a.role='impostor')) FROM ranked WHERE rank<=2) AND (SELECT votes FROM ranked WHERE rank=2)>coalesce((SELECT votes FROM ranked WHERE rank=3),0),false) INTO v_caught;
    ELSE

    IF v_max_votes > 0 THEN

        -- Determine whether the highest vote
        -- count is shared by multiple players.

        SELECT count(*)
        INTO v_tied_count
        FROM (
            SELECT suspect_id
            FROM public.impostor_votes
            WHERE round_id = p_round_id
            GROUP BY suspect_id
            HAVING count(*) = v_max_votes
        ) AS tied_players;

        IF v_tied_count = 1 THEN

            SELECT suspect_id
            INTO v_accused_id
            FROM public.impostor_votes
            WHERE round_id = p_round_id
            GROUP BY suspect_id
            HAVING count(*) = v_max_votes;

            v_caught :=
                v_accused_id = v_impostor_id;

        END IF;

    END IF;

    END IF;
    v_now := clock_timestamp();

    IF v_caught THEN

        -- Impostor receives one final chance.

        UPDATE public.impostor_rounds
        SET
            phase = 'final_guess',
            phase_started_at = v_now,
            phase_ends_at = v_now + make_interval(
                secs => v_room.guess_seconds
            ),
            impostor_won = NULL
        WHERE id = p_round_id
        RETURNING * INTO v_round;

    ELSE

        -- Incorrect accusation, tie or no votes.
        -- The impostor escapes.

        UPDATE public.impostor_rounds
        SET
            phase = 'results',
            phase_started_at = v_now,
            phase_ends_at = NULL,
            impostor_won = true
        WHERE id = p_round_id
        RETURNING * INTO v_round;

    END IF;

    -- Do not expose individual votes or
    -- the secret cricketer in this response.

    RETURN jsonb_build_object(
        'success', true,
        'advanced', true,
        'round_id', p_round_id,
        'phase', v_round.phase,
        'phase_started_at', v_round.phase_started_at,
        'phase_ends_at', v_round.phase_ends_at
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.impostor_settle_round_internal(p_room_id uuid, p_round_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_room public.impostor_rooms%ROWTYPE;
    v_round public.impostor_rounds%ROWTYPE;
    v_impostor_id uuid;
    v_player record;
    v_points integer;
    v_correct_vote boolean;
    v_correct_count integer;
    v_reason text;
    v_awards jsonb := '[]'::jsonb;
BEGIN

    SELECT *
    INTO v_room
    FROM public.impostor_rooms
    WHERE id = p_room_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    SELECT *
    INTO v_round
    FROM public.impostor_rounds
    WHERE id = p_round_id
    AND room_id = p_room_id
    AND round_number = v_room.current_round
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invalid round';
    END IF;

    -- Prevent duplicate scoring.

    IF v_round.settled_at IS NOT NULL THEN

        RETURN jsonb_build_object(
            'success', true,
            'already_settled', true
        );

    END IF;

    IF v_round.phase <> 'results'
       OR v_round.impostor_won IS NULL THEN
        RAISE EXCEPTION 'Round is not ready for settlement';
    END IF;

    SELECT player_id
    INTO v_impostor_id
    FROM public.impostor_roles
    WHERE round_id = p_round_id
    AND role = 'impostor';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Impostor not found';
    END IF;

    -- Determine the result reason.

    IF v_round.impostor_won = true THEN

        IF v_round.final_guess IS NULL THEN
            v_reason := 'impostor_escaped';
        ELSE
            v_reason := 'correct_final_guess';
        END IF;

    ELSE

        IF v_round.final_guess IS NULL THEN
            v_reason := 'guess_timeout';
        ELSE
            v_reason := 'incorrect_final_guess';
        END IF;

    END IF;

    -- Calculate each player's points.

    FOR v_player IN

        SELECT
            p.id,
            p.display_name,
            r.role
        FROM public.impostor_players p
        JOIN public.impostor_roles r
            ON r.player_id = p.id
        WHERE p.room_id = p_room_id
        AND r.round_id = p_round_id

    LOOP

        v_points := 0;
        v_correct_vote := false;

        IF v_player.role = 'impostor' THEN

            IF v_round.impostor_won THEN

                IF v_round.final_guess IS NULL THEN
                    v_points := 3;
                ELSE
                    v_points := 2;
                END IF;

            END IF;

        ELSE

            -- Innocent players receive two points
            -- when the impostor loses.

            IF v_round.impostor_won = false THEN
                v_points := 2;
            END IF;

            -- Award one extra point for a correct vote.

            SELECT count(*) INTO v_correct_count FROM public.impostor_votes v
            CROSS JOIN LATERAL (VALUES(v.suspect_id),(v.second_suspect_id)) targets(id)
            JOIN public.impostor_roles a ON a.round_id=p_round_id AND a.player_id=targets.id AND a.role='impostor'
            WHERE v.round_id=p_round_id AND v.voter_id=v_player.id;
            v_correct_vote:=v_correct_count>0;
            v_points:=v_points+v_correct_count;

        END IF;

        UPDATE public.impostor_players
        SET
            score = score + v_points,

            correct_votes = correct_votes +
                CASE
                    WHEN v_correct_vote THEN v_correct_count
                    ELSE 0
                END,

            impostor_wins = impostor_wins +
                CASE
                    WHEN v_player.role = 'impostor'
                         AND v_round.impostor_won
                    THEN 1
                    ELSE 0
                END

        WHERE id = v_player.id;

        v_awards := v_awards || jsonb_build_array(
            jsonb_build_object(
                'player_id', v_player.id,
                'display_name', v_player.display_name,
                'role', v_player.role,
                'points_earned', v_points,
                'correct_vote', v_correct_vote
            )
        );

    END LOOP;

    -- Mark the round as settled.

    UPDATE public.impostor_rounds
    SET
        settled_at = clock_timestamp(),
        result_reason = v_reason,
        round_points = v_awards
    WHERE id = p_round_id;

    -- Automatically finish the championship
    -- after the final round.

    IF v_room.current_round >= v_room.total_rounds THEN

        UPDATE public.impostor_rooms
        SET status = 'finished'
        WHERE id = p_room_id;

    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'settled', true,
        'round_id', p_round_id
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.impostor_submit_final_guess(p_room_id uuid, p_round_id uuid, p_guess text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_user_id uuid := auth.uid();
    v_player_id uuid;
    v_room public.impostor_rooms%ROWTYPE;
    v_round public.impostor_rounds%ROWTYPE;
    v_secret public.impostor_player_pool%ROWTYPE;
    v_guess text;
    v_normalized_guess text;
    v_correct boolean;
BEGIN

    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Please sign in first';
    END IF;

    SELECT *
    INTO v_room
    FROM public.impostor_rooms
    WHERE id = p_room_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    SELECT id
    INTO v_player_id
    FROM public.impostor_players
    WHERE room_id = p_room_id
    AND user_id = v_user_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'You are not a room member';
    END IF;

    SELECT *
    INTO v_round
    FROM public.impostor_rounds
    WHERE id = p_round_id
    AND room_id = p_room_id
    AND round_number = v_room.current_round
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invalid or outdated round';
    END IF;

    IF v_room.status <> 'playing'
       OR v_round.phase <> 'final_guess' THEN
        RAISE EXCEPTION 'Final guess phase is not active';
    END IF;

    -- Only the actual impostor may submit.

    IF NOT EXISTS (
        SELECT 1
        FROM public.impostor_roles
        WHERE round_id = p_round_id
        AND player_id = v_player_id
        AND role = 'impostor'
    ) THEN
        RAISE EXCEPTION
            'Only the impostor can submit the final guess';
    END IF;

    IF v_round.phase_ends_at IS NULL
       OR clock_timestamp() >= v_round.phase_ends_at THEN
        RAISE EXCEPTION 'Guess timer has expired';
    END IF;

    IF v_round.final_guess IS NOT NULL OR EXISTS(SELECT 1 FROM public.impostor_roles WHERE round_id=p_round_id AND player_id=v_player_id AND final_guess_attempt IS NOT NULL) THEN
        RAISE EXCEPTION 'Final guess already submitted';
    END IF;

    v_guess := trim(coalesce(p_guess, ''));

    IF char_length(v_guess) NOT BETWEEN 1 AND 80 THEN
        RAISE EXCEPTION 'Enter a valid cricketer name';
    END IF;

    v_normalized_guess :=
        public.impostor_normalize_name(v_guess);

    IF v_normalized_guess = '' THEN
        RAISE EXCEPTION 'Enter a valid cricketer name';
    END IF;

    SELECT *
    INTO v_secret
    FROM public.impostor_player_pool
    WHERE id = v_round.secret_player_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Secret cricketer not found';
    END IF;

    -- Compare against the full name
    -- and accepted aliases.

    v_correct := (
        v_normalized_guess =
        public.impostor_normalize_name(v_secret.name)
    );

    IF NOT v_correct THEN

        SELECT EXISTS (
            SELECT 1
            FROM unnest(v_secret.aliases) AS a(alias_name)
            WHERE public.impostor_normalize_name(a.alias_name)
                  = v_normalized_guess
        )
        INTO v_correct;

    END IF;

    IF v_room.impostor_slots=2 THEN
        UPDATE public.impostor_roles SET final_guess_attempt=v_guess WHERE round_id=p_round_id AND player_id=v_player_id;
        IF NOT v_correct AND EXISTS(SELECT 1 FROM public.impostor_roles WHERE round_id=p_round_id AND role='impostor' AND final_guess_attempt IS NULL) THEN
            PERFORM public.impostor_touch_sync_internal(p_room_id);
            RETURN jsonb_build_object('success',true,'guess_submitted',true,'phase','final_guess','round_id',p_round_id);
        END IF;
    END IF;
    -- Moving to results automatically
    -- triggers round settlement.

    UPDATE public.impostor_rounds
    SET
        final_guess = v_guess,
        impostor_won = v_correct,
        phase = 'results',
        phase_started_at = clock_timestamp(),
        phase_ends_at = NULL
    WHERE id = p_round_id;

    RETURN jsonb_build_object(
        'success', true,
        'correct', v_correct,
        'phase', 'results',
        'round_id', p_round_id
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.impostor_get_round_results(p_room_id uuid, p_round_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_user_id uuid := auth.uid();
    v_room public.impostor_rooms%ROWTYPE;
    v_round public.impostor_rounds%ROWTYPE;
    v_secret_name text;
    v_impostor_id uuid;
    v_impostor_name text;
    v_impostors jsonb;
    v_votes jsonb;
    v_vote_totals jsonb;
    v_leaderboard jsonb;
BEGIN

    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Please sign in first';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.impostor_players
        WHERE room_id = p_room_id
        AND user_id = v_user_id
    ) THEN
        RAISE EXCEPTION 'You are not a room member';
    END IF;

    SELECT *
    INTO v_room
    FROM public.impostor_rooms
    WHERE id = p_room_id
    FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room not found';
    END IF;

    SELECT *
    INTO v_round
    FROM public.impostor_rounds
    WHERE id = p_round_id
    AND room_id = p_room_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Round not found';
    END IF;

    -- Never reveal unfinished round information.

    IF v_round.phase <> 'results'
       OR v_round.settled_at IS NULL THEN
        RAISE EXCEPTION 'Round results are not available';
    END IF;

    SELECT name
    INTO v_secret_name
    FROM public.impostor_player_pool
    WHERE id = v_round.secret_player_id;

    SELECT p.id, p.display_name
    INTO v_impostor_id, v_impostor_name
    FROM public.impostor_roles r
    JOIN public.impostor_players p
        ON p.id = r.player_id
    WHERE r.round_id = p_round_id
    AND r.role = 'impostor';

    SELECT coalesce(jsonb_agg(jsonb_build_object('player_id',p.id,'display_name',p.display_name,'final_guess',r.final_guess_attempt) ORDER BY r.impostor_slot),'[]'::jsonb) INTO v_impostors
    FROM public.impostor_roles r JOIN public.impostor_players p ON p.id=r.player_id WHERE r.round_id=p_round_id AND r.role='impostor';
    -- Reveal all submitted votes.

    SELECT coalesce(
        jsonb_agg(
            jsonb_build_object(
                'voter_id', v.voter_id,
                'voter_name', voter.display_name,
                'suspect_id', v.suspect_id,
                'suspect_name', suspect.display_name,
                'second_suspect_id',v.second_suspect_id,
                'second_suspect_name',(SELECT display_name FROM public.impostor_players WHERE id=v.second_suspect_id),
                'correct', EXISTS(SELECT 1 FROM public.impostor_roles a WHERE a.round_id=p_round_id AND a.player_id=v.suspect_id AND a.role='impostor')
            )
            ORDER BY v.created_at
        ),
        '[]'::jsonb
    )
    INTO v_votes
    FROM public.impostor_votes v
    JOIN public.impostor_players voter
        ON voter.id = v.voter_id
    JOIN public.impostor_players suspect
        ON suspect.id = v.suspect_id
    WHERE v.round_id = p_round_id;

    -- Calculate vote totals, including zero votes.

    SELECT coalesce(
        jsonb_agg(
            jsonb_build_object(
                'player_id', p.id,
                'display_name', p.display_name,
                'votes_received', (
                    SELECT count(*)
                    FROM public.impostor_votes v
                    WHERE v.round_id = p_round_id
                    AND (v.suspect_id=p.id OR v.second_suspect_id=p.id)
                ),
                'is_impostor',r.role='impostor'
            )
            ORDER BY p.display_name
        ),
        '[]'::jsonb
    )
    INTO v_vote_totals
    FROM public.impostor_players p
    JOIN public.impostor_roles r
        ON r.player_id = p.id
    WHERE r.round_id = p_round_id;

    -- Retrieve the current championship leaderboard.

    SELECT coalesce(
        jsonb_agg(
            jsonb_build_object(
                'player_id', id,
                'display_name', display_name,
                'score', score,
                'correct_votes', correct_votes,
                'impostor_wins', impostor_wins
            )
            ORDER BY
                score DESC,
                correct_votes DESC,
                display_name
        ),
        '[]'::jsonb
    )
    INTO v_leaderboard
    FROM public.impostor_players
    WHERE room_id = p_room_id;

    RETURN jsonb_build_object(
        'room_id', p_room_id,
        'round_id', p_round_id,
        'round_number', v_round.round_number,
        'secret_cricketer', v_secret_name,
        'impostor_id', v_impostor_id,
        'impostor_name', v_impostor_name,
        'impostors',v_impostors,
        'impostor_won', v_round.impostor_won,
        'final_guess', v_round.final_guess,
        'result_reason', v_round.result_reason,
        'votes', v_votes,
        'vote_totals', v_vote_totals,
        'round_points', v_round.round_points,
        'leaderboard', v_leaderboard,
        'is_host', v_room.host_id = v_user_id,
        'championship_finished',
            v_room.status = 'finished',
        'total_rounds', v_room.total_rounds
    );

END;
$function$;

CREATE OR REPLACE FUNCTION impostor_private.remove_active_player(p_room_id uuid, p_player_id uuid, p_round_id uuid, p_allow_host boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  r public.impostor_rooms%ROWTYPE;
  q public.impostor_rounds%ROWTYPE;
  target public.impostor_players%ROWTYPE;
  new_round uuid;
  new_secret uuid;
  new_decoy uuid;
  new_host uuid;
  attempt integer;
BEGIN
  SELECT * INTO r FROM public.impostor_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Room not found'; END IF;
  IF r.status IS DISTINCT FROM 'playing' THEN RAISE EXCEPTION 'Championship is not active'; END IF;
  SELECT * INTO q FROM public.impostor_rounds
    WHERE id=p_round_id AND room_id=p_room_id AND round_number=r.current_round FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Round changed; refresh and retry'; END IF;
  IF q.phase='results' OR q.settled_at IS NOT NULL THEN RAISE EXCEPTION 'Round already completed; wait for the next round'; END IF;
  SELECT * INTO target FROM public.impostor_players WHERE id=p_player_id AND room_id=p_room_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Player not found'; END IF;
  IF (SELECT count(*) FROM public.impostor_players WHERE room_id=p_room_id)<=3 THEN RAISE EXCEPTION 'At least three players must remain'; END IF;
  IF target.user_id=r.host_id THEN
    IF NOT p_allow_host THEN RAISE EXCEPTION 'Cannot remove the host'; END IF;
    SELECT user_id INTO new_host FROM public.impostor_players
      WHERE room_id=p_room_id AND id<>p_player_id ORDER BY joined_at,id LIMIT 1;
    IF new_host IS NULL THEN RAISE EXCEPTION 'No replacement host'; END IF;
    UPDATE public.impostor_rooms SET host_id=new_host WHERE id=p_room_id;
  END IF;

  -- Same cleanup and same-round restart as the established host kick.
  -- The entire operation rolls back if a fresh assignment cannot be created.
  UPDATE public.impostor_players p SET impostor_count=greatest(0,p.impostor_count-1)
  WHERE p.room_id=p_room_id AND EXISTS(SELECT 1 FROM public.impostor_roles a
    WHERE a.round_id=q.id AND a.player_id=p.id AND a.role='impostor');
  DELETE FROM public.impostor_votes WHERE round_id IN (SELECT id FROM public.impostor_rounds WHERE room_id=p_room_id)
    AND (round_id=q.id OR voter_id=p_player_id OR suspect_id=p_player_id);
  DELETE FROM public.impostor_messages WHERE room_id=p_room_id AND (round_id=q.id OR player_id=p_player_id);
  DELETE FROM public.impostor_clues WHERE room_id=p_room_id AND (round_id=q.id OR player_id=p_player_id);
  DELETE FROM public.impostor_roles WHERE room_id=p_room_id AND (round_id=q.id OR player_id=p_player_id);
  DELETE FROM public.impostor_rounds WHERE id=q.id;
  DELETE FROM public.impostor_players WHERE id=p_player_id AND room_id=p_room_id;
  UPDATE public.impostor_rooms SET current_round=r.current_round-1,
    impostor_slots=CASE WHEN (SELECT count(*) FROM public.impostor_players WHERE room_id=p_room_id)<6 THEN 1 ELSE r.impostor_slots END
  WHERE id=p_room_id;

  -- Retry in a subtransaction so a repeated random secret cannot leave partial roles.
  FOR attempt IN 1..8 LOOP
    BEGIN
      new_round:=public.impostor_create_round_internal(p_room_id);
      SELECT secret_player_id,decoy_player_id INTO new_secret,new_decoy FROM public.impostor_rounds WHERE id=new_round;
      IF new_secret=q.secret_player_id OR new_secret=q.decoy_player_id
         OR (new_decoy IS NOT NULL AND (new_decoy=q.secret_player_id OR new_decoy=q.decoy_player_id)) THEN
        RAISE EXCEPTION USING ERRCODE='VK001', MESSAGE='Fresh assignment required';
      END IF;
      EXIT;
    EXCEPTION WHEN SQLSTATE 'VK001' THEN
      new_round:=NULL;
    END;
  END LOOP;
  IF new_round IS NULL THEN RAISE EXCEPTION 'Fresh cricketer required; retry removal'; END IF;
  PERFORM public.impostor_touch_sync_internal(p_room_id);
  RETURN jsonb_build_object('success',true,'round_id',new_round,'round_restarted',true);
END;
$function$;

REVOKE ALL ON FUNCTION public.impostor_create_room_v3(text,integer,integer,text,integer,integer,integer,integer,integer,boolean,boolean,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.impostor_create_room_v3(text,integer,integer,text,integer,integer,integer,integer,integer,boolean,boolean,integer) TO authenticated;
REVOKE ALL ON FUNCTION public.impostor_submit_vote_v2(uuid,uuid,uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.impostor_submit_vote_v2(uuid,uuid,uuid,uuid) TO authenticated;
