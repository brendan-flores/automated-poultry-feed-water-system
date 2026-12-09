-- Stage 2: LAN auto-discovery endpoint sync & offline pairing
-- Stores the ESP32's local API token and last-known LAN endpoint so the
-- Flutter app can sync credentials via the cloud and use the last IP as a
-- fallback discovery candidate.

-- 1) New columns on public.devices
ALTER TABLE public.devices
    ADD COLUMN IF NOT EXISTS local_api_token TEXT,
    ADD COLUMN IF NOT EXISTS last_local_ip TEXT,
    ADD COLUMN IF NOT EXISTS last_local_port INTEGER DEFAULT 80;

-- 2) Table grants for signed-in app users (RLS still applies)
GRANT SELECT, UPDATE ON public.devices TO authenticated;

-- 3) Allow an authenticated user to claim an unclaimed device
--    (user_id IS NULL) by updating it. WITH CHECK forces the new owner to be
--    the caller, so a claim can never reassign a device to someone else.
CREATE POLICY "Users can claim unclaimed devices"
    ON devices FOR UPDATE
    USING (user_id IS NULL AND auth.uid() IS NOT NULL)
    WITH CHECK (user_id = auth.uid());

-- 4) Device-facing RPC: the ESP32 (anon key only, no user session) reports
--    its local endpoint + token after boot / pairing / reconnect.
--    SECURITY DEFINER so the anon role can write without table UPDATE rights.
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
    UPDATE devices
       SET local_api_token = p_local_api_token,
           last_local_ip   = p_last_local_ip,
           last_local_port = p_last_local_port,
           updated_at      = NOW()
     WHERE id = p_device_id;
    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.sync_device_endpoint(UUID, TEXT, TEXT, INTEGER) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.sync_device_endpoint(UUID, TEXT, TEXT, INTEGER) TO anon, authenticated;

-- NOTE: SELECT on public.devices is intentionally NOT granted to anon —
-- device credentials are readable only by authenticated users (and only for
-- devices they own or can claim via the policies above).
