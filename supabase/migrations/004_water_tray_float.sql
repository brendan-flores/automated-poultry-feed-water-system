-- Migration 004: Water tray float switch (P19) telemetry
--
-- The ESP32's water tray float (GPIO 19) drives automatic pump refill and is
-- now reported alongside the main reservoir float (P25). The legacy
-- trough_low / trough_status columns are repurposed for the tray; these new
-- columns carry the raw/debounced pin levels and pump operating mode.
-- All statements are idempotent (ADD COLUMN IF NOT EXISTS).

ALTER TABLE device_state
    ADD COLUMN IF NOT EXISTS tray_water_available BOOLEAN,
    ADD COLUMN IF NOT EXISTS tray_float_raw INTEGER,
    ADD COLUMN IF NOT EXISTS tray_float_debounced INTEGER,
    ADD COLUMN IF NOT EXISTS water_mode TEXT;
