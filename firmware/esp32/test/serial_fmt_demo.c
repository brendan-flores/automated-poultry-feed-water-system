// Demo renderer: drives the REAL serial_fmt.h formatters to show exact byte
// output for a simulated boot sequence in both time modes. This is FORMATTER
// output, not a device capture — no hardware was attached.
#include <stdio.h>
#include <string.h>
#include "serial_fmt.h"

static void line(const char* ts, const char* lvl, const char* tag,
                 const char* msg) {
  char prefix[LOG_PREFIX_LEN + 4];
  logLinePrefix(prefix, sizeof(prefix), ts, lvl, tag);
  printf("%s%s\n", prefix, msg);
}

static void table(const char* ts,
                  const char* wifi, const char* cloud, const char* scale,
                  const char* hopper) {
  char buf[128];
  tableHeaderLine(buf, sizeof(buf), ts); fputs(buf, stdout);
  tableRow(buf, sizeof(buf), "Wi-Fi", "OK", wifi); fputs(buf, stdout);
  tableRow(buf, sizeof(buf), "Cloud", "WAIT", cloud); fputs(buf, stdout);
  tableRow(buf, sizeof(buf), "Scale", "WAIT", scale); fputs(buf, stdout);
  tableRow(buf, sizeof(buf), "Hopper", "WAIT", hopper); fputs(buf, stdout);
  tableRow(buf, sizeof(buf), "Reservoir", "WATER", "float P25 HIGH"); fputs(buf, stdout);
  tableRow(buf, sizeof(buf), "Tray", "WATER", "float P19 HIGH"); fputs(buf, stdout);
  tableRow(buf, sizeof(buf), "Pump", "OFF", "water=IDLE mode=IDLE"); fputs(buf, stdout);
  tableRow(buf, sizeof(buf), "Auger", "OFF", "feed=IDLE"); fputs(buf, stdout);
  tableRow(buf, sizeof(buf), "Safety", "OK", "estop=no faults=none  Pairing: closed"); fputs(buf, stdout);
  tableFooterLine(buf, sizeof(buf)); fputs(buf, stdout);
}

int main(void) {
  printf("=== UPTIME MODE (pre-NTP) ===\n");
  line("+00:00:00", "INFO", "SYS", "CoopControl phase3-dual-float-cloud-pairing | HiLetgo ESP-32S V1.1");
  line("+00:00:01", "INFO", "SCHED", ">> loaded 1/1 feeding schedules from NVS");
  line("+00:00:04", "INFO", "WIFI", ">> Connected CasaFlores_2.4G 192.168.254.116 -54 dBm");
  line("+00:00:05", "INFO", "SYS", ">> Ready. Type ? for help.");
  line("+00:00:06", "WARN", "CLOUD", "GET commands -> HTTP 401 FAIL (first failure)");
  line("+00:00:06", "WARN", "CLOUD", ">> Cloud auth rejected: anon apikey only (no JWT). Local mode unaffected.");
  line("+00:00:10", "WARN", "HOPPER", "FAULT no echo, 0/3 pings (check TRIG=P27 ECHO=P26)");
  line("+00:00:14", "WARN", "SCALE", ">> FAULT no data (check DT=P16 SCK=P4, power)");
  table("+00:01:00", "192.168.254.116  -54 dBm  NTP: no",
        "no cloud request yet", "no sample yet", "no cycle yet");
  line("+00:01:30", "INFO", "SYS", ">> NTP synced");

  printf("\n=== WALL-CLOCK MODE (post-NTP) ===\n");
  line(" 02:49:32", "INFO", "SYS", ">> NTP synced");
  line(" 02:50:04", "INFO", "JOURNAL", "no stored journal - starting empty (healthy NVS)");
  line(" 02:50:10", "WARN ", "HOPPER", "FAULT no echo, 0/3 pings (check TRIG=P27 ECHO=P26)");
  table(" 02:50:32", "192.168.254.116  -54 dBm  NTP: yes",
        "GET HTTP 401 x4 (lastOK never) | ep:FAIL", "no data (DT=P16 SCK=P4) UNCAL",
        "0/3 pings (TRIG=P27 ECHO=P26)");
  printf("\n=== FLAP scenario ===\n");
  line("+00:02:00", "WARN", "HOPPER", ">> unstable (flapping x3 in 60 s)");
  line("+00:02:05", "WARN", "SCALE", ">> unstable (flapping x3 in 60 s)");
  return 0;
}
