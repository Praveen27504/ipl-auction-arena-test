-- Remove only the clue word limit; retain 1–80 characters, reserved text, auth, turn and timer checks.
CREATE OR REPLACE FUNCTION public.impostor_submit_clue(p_room_id uuid, p_round_id uuid, p_expected_turn integer, p_clue text, p_pass boolean DEFAULT false)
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
    v_player_count integer;
    v_turn_order integer;
    v_clue_number integer;
    v_active_player uuid;
    v_clue text;
BEGIN

    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'Please sign in first';
    END IF;

    -- Lock the room before processing the request.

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
       OR v_round.phase <> 'clues' THEN
        RAISE EXCEPTION 'Clue phase is not active';
    END IF;

    -- Prevent delayed or duplicate requests
    -- from affecting a subsequent turn.

    IF p_expected_turn IS DISTINCT FROM
       v_round.current_turn THEN
        RAISE EXCEPTION 'This turn is no longer active';
    END IF;

    IF v_round.phase_ends_at IS NULL
       OR clock_timestamp() >= v_round.phase_ends_at THEN
        RAISE EXCEPTION 'Your time has expired';
    END IF;

    SELECT count(*)
    INTO v_player_count
    FROM public.impostor_roles
    WHERE round_id = p_round_id;

    IF v_player_count < 3 THEN
        RAISE EXCEPTION 'Invalid player count';
    END IF;

    -- Calculate whose turn it is.

    v_turn_order :=
        ((v_round.current_turn - 1) % v_player_count) + 1;

    v_clue_number :=
        ((v_round.current_turn - 1) / v_player_count) + 1;

    SELECT player_id
    INTO v_active_player
    FROM public.impostor_roles
    WHERE round_id = p_round_id
    AND turn_order = v_turn_order;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Active player not found';
    END IF;

    IF v_active_player <> v_player_id THEN
        RAISE EXCEPTION 'It is not your turn';
    END IF;

    -- Validate the clue.

    IF p_pass IS TRUE THEN

        v_clue := '[PASSED]';

    ELSE

        v_clue := trim(
            regexp_replace(
                coalesce(p_clue, ''),
                '[[:space:]]+',
                ' ',
                'g'
            )
        );

        IF char_length(v_clue) NOT BETWEEN 1 AND 80 THEN
            RAISE EXCEPTION 'Enter a valid clue';
        END IF;

        IF lower(v_clue) IN (
            '[passed]',
            '[time expired]'
        ) THEN
            RAISE EXCEPTION 'Reserved clue text';
        END IF;

    END IF;

    -- Save the clue.

    INSERT INTO public.impostor_clues (
        room_id,
        round_id,
        player_id,
        clue_number,
        clue
    )
    VALUES (
        p_room_id,
        p_round_id,
        v_player_id,
        v_clue_number,
        v_clue
    );

    -- Advance the turn in the same transaction.

    RETURN public.impostor_advance_clue_internal(
        p_room_id,
        p_round_id
    );

END;
$function$;
