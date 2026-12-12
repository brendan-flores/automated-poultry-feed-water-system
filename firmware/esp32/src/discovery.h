#pragma once
// ============================================================================
// LAN auto-discovery: mDNS TXT advertising + UDP broadcast probe/beacon.
// ============================================================================

#include <Arduino.h>

void startMdnsAdvertising();
void buildAnnouncePayload(char* buf, size_t len);
void broadcastDiscoveryAnnounce();
void replyDiscoveryAnnounce(IPAddress ip, uint16_t port);
void handleUdpDiscovery(unsigned long now);

// GOT_IP work deferred from the Wi-Fi event task onto loopTask.
void discoveryOnGotIp(unsigned long now);
