#include <Arduino.h>
#include <WiFi.h>
#include <WiFiUdp.h>
#include <ESPmDNS.h>
#include <string.h>

#include "discovery.h"
#include "app_types.h"
#include "logging.h"
#include "pairing.h"
#include "secrets.h"

static WiFiUDP       discoveryUdp;
static bool          discoveryUdpBound = false;
static unsigned long lastDiscoveryBeaconMs = 0;
static bool          mdnsStarted = false;
static String        lastMdnsIp;   // mDNS "advertising" logs once per address

// (Re)start mDNS advertising cleanly. Called from setup() and from loop()
// when the GOT_IP event fires so a DHCP IP change re-advertises instantly.
void startMdnsAdvertising() {
  if (mdnsStarted) {
    MDNS.end();
    mdnsStarted = false;
  }
  if (MDNS.begin("coopcontrol")) {
    MDNS.addService("http", "tcp", HTTP_SERVER_PORT);
    MDNS.addServiceTxt("http", "tcp", "device_id", DEVICE_ID);
    mdnsStarted = true;
    const String ip = WiFi.localIP().toString();
    if (ip != lastMdnsIp) {   // log once, or again only when the address changes
      lastMdnsIp = ip;
      logf(LOG_INFO, "NET", ">> mDNS advertising http://coopcontrol.local (%s)", ip.c_str());
    }
  } else {
    logf(LOG_WARN, "NET", "mDNS advertise coopcontrol.local FAILED");
  }
}

// Build the JSON announce payload shared by broadcast beacons and unicast
// replies to discovery probes.
void buildAnnouncePayload(char* buf, size_t len) {
  snprintf(buf, len,
           "{\"type\":\"coopcontrol_announce\",\"device_id\":\"%s\","
           "\"ip\":\"%s\",\"port\":%u,\"firmware\":\"%s\","
           "\"pairing_open\":%s}",
           DEVICE_ID, WiFi.localIP().toString().c_str(),
           (unsigned)HTTP_SERVER_PORT, FIRMWARE_VERSION,
           pairingIsActive() ? "true" : "false");
}

void broadcastDiscoveryAnnounce() {
  if (WiFi.status() != WL_CONNECTED || !discoveryUdpBound) return;
  char payload[256];
  buildAnnouncePayload(payload, sizeof(payload));
  discoveryUdp.beginPacket("255.255.255.255", UDP_DISCOVERY_PORT);
  discoveryUdp.write((const uint8_t*)payload, strlen(payload));
  discoveryUdp.endPacket();
}

void replyDiscoveryAnnounce(IPAddress ip, uint16_t port) {
  char payload[256];
  buildAnnouncePayload(payload, sizeof(payload));
  discoveryUdp.beginPacket(ip, port);
  discoveryUdp.write((const uint8_t*)payload, strlen(payload));
  discoveryUdp.endPacket();
}

// Non-blocking UDP discovery service. Listens for "COOPCONTROL_DISCOVER"
// probes (or any JSON payload containing "discover") and replies directly to
// the requester; also emits the announce beacon every UDP_BEACON_INTERVAL_MS
// so apps that missed the probe still learn the current DHCP address.
void handleUdpDiscovery(unsigned long now) {
  if (WiFi.status() != WL_CONNECTED) return;
  if (!discoveryUdpBound) {
    discoveryUdpBound = discoveryUdp.begin(UDP_DISCOVERY_PORT);
    if (!discoveryUdpBound) return;
  }

  int packetSize = discoveryUdp.parsePacket();
  if (packetSize > 0) {
    char buf[256];
    int n = packetSize < (int)sizeof(buf) - 1 ? packetSize : (int)sizeof(buf) - 1;
    discoveryUdp.read((uint8_t*)buf, n);
    buf[n] = '\0';
    IPAddress remoteIp = discoveryUdp.remoteIP();
    uint16_t remotePort = discoveryUdp.remotePort();

    if (strstr(buf, "COOPCONTROL_DISCOVER") != nullptr ||
        strstr(buf, "\"discover\"") != nullptr) {
      logf(LOG_DEBUG, "DISC", "probe from %s:%u",
           remoteIp.toString().c_str(), remotePort);
      replyDiscoveryAnnounce(remoteIp, remotePort);
    }
  }

  if (now - lastDiscoveryBeaconMs >= UDP_BEACON_INTERVAL_MS) {
    lastDiscoveryBeaconMs = now;
    broadcastDiscoveryAnnounce();
  }
}

void discoveryOnGotIp(unsigned long now) {
  if (WiFi.status() == WL_CONNECTED) {
    startMdnsAdvertising();
    if (!discoveryUdpBound) {
      discoveryUdpBound = discoveryUdp.begin(UDP_DISCOVERY_PORT);
    }
    lastDiscoveryBeaconMs = now;
    broadcastDiscoveryAnnounce();
    logf(LOG_DEBUG, "NET", "got IP %s - mDNS/UDP restarted",
         WiFi.localIP().toString().c_str());
  }
}
