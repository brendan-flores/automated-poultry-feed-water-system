-- Migration 005: Physical-trigger device pairing & zero-trust account binding
--
-- Replaces the hardcoded prototype device row with self-registration driven by
-- the ESP32 firmware, and adds proof-of-proximity account binding/unbinding
-- RPCs gated on the 32-hex local API token issued by POST /v1/pair.

-- 1) Remove the hardcoded prototype seed row. All child tables FK to
--    devices(id) with ON DELETE CASCADE, so this cleans up device_state,
--    commands, schedules, and alerts rows for the prototype device.
DELETE FROM public.devices
WHERE device_key = '00000000-0000-0000-0000-000000000000'
   OR id         = '00000000-0000-0000-0000-000000000000';

-- 2) Tighten RLS on public.devices.
--    The "claim unclaimed devices" policy allowed any signed-in user to take
--    ownership of any user_id IS NULL row via a bare UPDATE. Pairing is now
--    mediated exclusively by the claim_paired_device RPC, which requires the
--    physical-pairing token.
DROP POLICY IF EXISTS "Users can claim unclaimed devices" ON public.devices;

--    Ensure the owner-update policy enforces the same identity on both sides
--    so users cannot reassign ownership or claim unclaimed rows via PostgREST.
DROP POLICY IF EXISTS "Users can update own devices" ON public.devices;
CREATE POLICY "Users can update own devices"
    ON devices FOR UPDATE
    USING (auth.uid() = user_id)
    WITH CHECK (auth.uid() = user_id);

-- 3) Device-facing RPC: self-registration + endpoint sync without ownership
--    mutation. The ESP32 (anon key, no user session) reports its endpoint and
--    freshly-issued pairing token after boot / pairing / reconnect. New rows
--    are created unclaimed (user_id NULL); existing rows keep their owner.
CREATE OR REPLACE FUNCTION public.sync_device_endpoint(
    p_device_id UUID,
    p_local_api_token TEXT,
    p_last_local_ip TEXT,
    p_last_local_port INTEGER
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF p_device_id IS NULL THEN
        RAISE EXCEPTION 'p_device_id is required' USING ERRCODE = '22023';
    END IF;
    IF p_local_api_token IS NULL
       OR p_local_api_token !~ '^[0-9a-fA-F]{32}$' THEN
        RAISE EXCEPTION 'p_local_api_token must be a 32-char hex token'
            USING ERRCODE = '22023';
    END IF;

    INSERT INTO public.devices (
        id, device_key, user_id, name,
        local_api_token, last_local_ip, last_local_port
    )
    VALUES (
        p_device_id,
        p_device_id::text,
        NULL,
        'CoopControl ESP32',
        p_local_api_token,
        p_last_local_ip,
        COALESCE(p_last_local_port, 80)
    )
    ON CONFLICT (id) DO UPDATE
       SET local_api_token = EXCLUDED.local_api_token,
           last_local_ip   = EXCLUDED.last_local_ip,
           last_local_port = EXCLUDED.last_local_port,
           updated_at      = NOW();
    -- user_id is intentionally NOT touched on conflict: only claim/unpair
    -- RPCs may change ownership.
    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.sync_device_endpoint(UUID, TEXT, TEXT, INTEGER) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.sync_device_endpoint(UUID, TEXT, TEXT, INTEGER) TO anon, authenticated;

-- 4) Proof-of-proximity account binding. The signed-in app calls this with the
--    token returned by POST /v1/pair, proving physical access to the controller.
--    Supports initial binding AND ownership transfer on physical re-pair.
CREATE OR REPLACE FUNCTION public.claim_paired_device(
    p_device_id UUID,
    p_local_api_token TEXT,
    p_last_local_ip TEXT,
    p_last_local_port INTEGER DEFAULT 80,
    p_name TEXT DEFAULT NULL
)
RETURNS SETOF public.devices
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'authentication required' USING ERRCODE = '42501';
    END IF;
    IF p_device_id IS NULL THEN
        RAISE EXCEPTION 'p_device_id is required' USING ERRCODE = '22023';
    END IF;
    IF p_local_api_token IS NULL
       OR p_local_api_token !~ '^[0-9a-fA-F]{32}$' THEN
        RAISE EXCEPTION 'invalid pairing token' USING ERRCODE = '22023';
    END IF;

    INSERT INTO public.devices (
        id, device_key, user_id, name,
        local_api_token, last_local_ip, last_local_port
    )
    VALUES (
        p_device_id,
        p_device_id::text,
        auth.uid(),
        COALESCE(NULLIF(BTRIM(p_name), ''), 'CoopControl ESP32'),
        p_local_api_token,
        NULLIF(BTRIM(p_last_local_ip), ''),
        COALESCE(p_last_local_port, 80)
    )
    ON CONFLICT (id) DO UPDATE
       SET user_id         = auth.uid(),
           local_api_token = EXCLUDED.local_api_token,
           last_local_ip   = COALESCE(EXCLUDED.last_local_ip, public.devices.last_local_ip),
           last_local_port = COALESCE(EXCLUDED.last_local_port, public.devices.last_local_port, 80),
           name            = COALESCE(NULLIF(BTRIM(p_name), ''), public.devices.name),
           updated_at      = NOW();

    -- Baseline telemetry row so dashboard reads have a row to subscribe to.
    -- Status columns are NOT NULL without defaults, so supply safe initial
    -- values; device_state.device_id has no unique constraint, hence the
    -- NOT EXISTS guard instead of ON CONFLICT.
    INSERT INTO public.device_state (
        device_id, hopper_status, reservoir_status, trough_status, system_state
    )
    SELECT p_device_id, 'error', 'ok', 'ok', 'idle'
    WHERE NOT EXISTS (
        SELECT 1 FROM public.device_state WHERE device_id = p_device_id
    );

    RETURN QUERY
        SELECT * FROM public.devices
        WHERE id = p_device_id AND user_id = auth.uid();
END;
$$;

REVOKE ALL ON FUNCTION public.claim_paired_device(UUID, TEXT, TEXT, INTEGER, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_paired_device(UUID, TEXT, TEXT, INTEGER, TEXT) TO authenticated;

-- 5) Unpair: release ownership and rotate the device out of the app's reach.
--    The controller keeps its endpoint/token columns cleared; a physical
--    re-pair re-registers it under a new owner.
CREATE OR REPLACE FUNCTION public.unpair_device(p_device_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'authentication required' USING ERRCODE = '42501';
    END IF;

    UPDATE public.devices
       SET user_id         = NULL,
           local_api_token = NULL,
           updated_at      = NOW()
     WHERE id = p_device_id
       AND user_id = auth.uid();
    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.unpair_device(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.unpair_device(UUID) TO authenticated;
