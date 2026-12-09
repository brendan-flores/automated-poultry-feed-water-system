#ifndef SECRETS_EXAMPLE_H
#define SECRETS_EXAMPLE_H

// Copy this file to secrets.h and fill in your credentials.
// Never commit secrets.h to version control.

// Wi-Fi credentials (2.4 GHz only)
#define WIFI_SSID "YOUR_2_4GHZ_WIFI_SSID"
#define WIFI_PASSWORD "YOUR_WIFI_PASSWORD"

// Supabase credentials
#define SUPABASE_URL "https://your-project-ref.supabase.co"
#define SUPABASE_ANON_KEY "sb_publishable_your_anon_key_here"

// Unique device identifier (UUID, must match the devices table row)
#define DEVICE_ID "00000000-0000-0000-0000-000000000000"

// Device-scoped bearer token for local Wi-Fi command endpoints.
#define LOCAL_API_TOKEN "change-me-local-device-token"

#endif // SECRETS_EXAMPLE_H