/*
 * =======================================================
 *  Traffic Light Controller — ESP32 + Supabase REST API
 *  Pins: RED=13, YELLOW=12, GREEN=14
 *  Modes: manual (follow DB) | auto (G→Y→R loop)
 * =======================================================
 */

#include <WiFi.h>
#include <HTTPClient.h>
#include <ArduinoJson.h>

// ── WiFi ──────────────────────────────────────────────
const char* WIFI_SSID     = "Joshua-2.4G";
const char* WIFI_PASSWORD = "joshua762002";

// ── Supabase ──────────────────────────────────────────
const char* SUPABASE_URL  = "https://xyihdtagtxfscdvoeczk.supabase.co";
const char* SUPABASE_KEY  = "sb_publishable_mONnPmhmEXRYASBUySpnLA_bMWBzDz3";

// ── LED Pins ──────────────────────────────────────────
#define RED_PIN    13
#define YELLOW_PIN 12
#define GREEN_PIN  14

// ── Timing ────────────────────────────────────────────
#define POLL_INTERVAL   2000   // ms between DB polls
#define AUTO_GREEN_MS   5000   // green phase duration
#define AUTO_YELLOW_MS  2000   // yellow phase duration
#define AUTO_RED_MS     5000   // red phase duration

// ── State ─────────────────────────────────────────────
bool        lastRed    = false;
bool        lastYellow = false;
bool        lastGreen  = false;
String      currentMode = "manual";

unsigned long lastPollTime = 0;
unsigned long autoPhaseStart = 0;
uint8_t      autoPhase = 0;   // 0=green, 1=yellow, 2=red

// ─────────────────────────────────────────────────────
void setLights(bool r, bool y, bool g) {
  digitalWrite(RED_PIN,    r ? HIGH : LOW);
  digitalWrite(YELLOW_PIN, y ? HIGH : LOW);
  digitalWrite(GREEN_PIN,  g ? HIGH : LOW);
}

// ─────────────────────────────────────────────────────
void connectToWiFi() {
  Serial.printf("\n[WiFi] Connecting to %s", WIFI_SSID);
  WiFi.disconnect(true);
  delay(500);
  WiFi.mode(WIFI_STA);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);

  int attempts = 0;
  while (WiFi.status() != WL_CONNECTED && attempts < 40) {
    delay(500);
    Serial.print(".");
    attempts++;
  }

  if (WiFi.status() == WL_CONNECTED) {
    Serial.printf("\n[WiFi] Connected! IP: %s\n", WiFi.localIP().toString().c_str());
  } else {
    Serial.println("\n[WiFi] Failed. Will retry in next loop.");
  }
}

// ─────────────────────────────────────────────────────
void ensureDefaultRow() {
  HTTPClient http;
  String url = String(SUPABASE_URL) + "/rest/v1/traffic_light_control";

  http.begin(url);
  http.addHeader("apikey",        SUPABASE_KEY);
  http.addHeader("Authorization", String("Bearer ") + SUPABASE_KEY);
  http.addHeader("Content-Type",  "application/json");
  http.addHeader("Prefer",        "resolution=ignore-duplicates,return=minimal");

  // UPSERT — inserts only if id=1 does not exist
  int code = http.POST("{\"id\":1,\"red\":false,\"yellow\":false,\"green\":false,\"mode\":\"manual\"}");

  if (code == 201 || code == 200) {
    Serial.println("[Supabase] Default row ensured.");
  } else {
    Serial.printf("[Supabase] ensureDefaultRow HTTP %d\n", code);
  }
  http.end();
}

// ─────────────────────────────────────────────────────
void fetchAndApply() {
  HTTPClient http;
  String url = String(SUPABASE_URL) +
    "/rest/v1/traffic_light_control?id=eq.1&select=red,yellow,green,mode";

  http.begin(url);
  http.addHeader("apikey",        SUPABASE_KEY);
  http.addHeader("Authorization", String("Bearer ") + SUPABASE_KEY);

  int code = http.GET();

  if (code == HTTP_CODE_OK) {
    String payload = http.getString();

    if (payload == "[]") {
      Serial.println("[Supabase] Row missing — creating default.");
      http.end();
      ensureDefaultRow();
      return;
    }

    DynamicJsonDocument doc(512);
    if (deserializeJson(doc, payload) || doc.size() == 0) {
      Serial.println("[JSON] Parse error.");
      http.end();
      return;
    }

    bool   r    = doc[0]["red"]    | false;
    bool   y    = doc[0]["yellow"] | false;
    bool   g    = doc[0]["green"]  | false;
    String mode = doc[0]["mode"]   | "manual";

    // Mode change → reset auto-sequence
    if (mode != currentMode) {
      Serial.printf("[MODE] Changed: %s → %s\n", currentMode.c_str(), mode.c_str());
      currentMode = mode;
      if (mode == "auto") {
        // Start on Green immediately and sync dashboard
        autoPhase = 0;
        autoPhaseStart = millis();
        setLights(false, false, true);
        pushLightsToDb(false, false, true);
      }
    }

    if (currentMode == "manual") {
      // Only update hardware if something changed
      if (r != lastRed || y != lastYellow || g != lastGreen) {
        lastRed = r; lastYellow = y; lastGreen = g;
        setLights(r, y, g);
        Serial.printf("[MANUAL] R:%s Y:%s G:%s\n",
          r?"ON":"OFF", y?"ON":"OFF", g?"ON":"OFF");
      }
    }
    // auto mode is handled in runAutoSequence()

  } else {
    Serial.printf("[HTTP] GET failed: %d\n", code);
  }

  http.end();
}

// ─────────────────────────────────────────────────────
// Push current light state back to Supabase so dashboard stays in sync
void pushLightsToDb(bool r, bool y, bool g) {
  HTTPClient http;
  String url = String(SUPABASE_URL) +
    "/rest/v1/traffic_light_control?id=eq.1";

  http.begin(url);
  http.addHeader("apikey",        SUPABASE_KEY);
  http.addHeader("Authorization", String("Bearer ") + SUPABASE_KEY);
  http.addHeader("Content-Type",  "application/json");
  http.addHeader("Prefer",        "return=minimal");

  String body = String("{\"red\":") + (r ? "true" : "false") +
                ",\"yellow\":"      + (y ? "true" : "false") +
                ",\"green\":"       + (g ? "true" : "false") + "}";

  int code = http.PATCH(body);
  Serial.printf("[AUTO→DB] R:%s Y:%s G:%s → HTTP %d\n",
    r?"ON":"OFF", y?"ON":"OFF", g?"ON":"OFF", code);
  http.end();
}

// ─────────────────────────────────────────────────────
// Non-blocking auto traffic-light sequence.
// Writes back to DB only when the phase changes (not every loop tick).
void runAutoSequence() {
  if (currentMode != "auto") return;

  unsigned long elapsed = millis() - autoPhaseStart;

  switch (autoPhase) {
    case 0:  // Green phase
      setLights(false, false, true);
      if (elapsed >= AUTO_GREEN_MS) {
        autoPhase = 1;
        autoPhaseStart = millis();
        Serial.println("[AUTO] Green → Yellow");
        setLights(false, true, false);
        pushLightsToDb(false, true, false);   // ← sync dashboard
      }
      break;

    case 1:  // Yellow phase
      setLights(false, true, false);
      if (elapsed >= AUTO_YELLOW_MS) {
        autoPhase = 2;
        autoPhaseStart = millis();
        Serial.println("[AUTO] Yellow → Red");
        setLights(true, false, false);
        pushLightsToDb(true, false, false);   // ← sync dashboard
      }
      break;

    case 2:  // Red phase
      setLights(true, false, false);
      if (elapsed >= AUTO_RED_MS) {
        autoPhase = 0;
        autoPhaseStart = millis();
        Serial.println("[AUTO] Red → Green");
        setLights(false, false, true);
        pushLightsToDb(false, false, true);   // ← sync dashboard
      }
      break;
  }
}

// ─────────────────────────────────────────────────────
void setup() {
  Serial.begin(115200);
  delay(500);

  pinMode(RED_PIN,    OUTPUT);
  pinMode(YELLOW_PIN, OUTPUT);
  pinMode(GREEN_PIN,  OUTPUT);
  setLights(false, false, false);

  connectToWiFi();

  if (WiFi.status() == WL_CONNECTED) {
    ensureDefaultRow();
    fetchAndApply();   // immediate first fetch
  }

  autoPhaseStart = millis();
}

// ─────────────────────────────────────────────────────
void loop() {
  // Reconnect if needed
  if (WiFi.status() != WL_CONNECTED) {
    Serial.println("[WiFi] Reconnecting...");
    connectToWiFi();
    return;
  }

  // Poll Supabase every POLL_INTERVAL ms (non-blocking)
  unsigned long now = millis();
  if (now - lastPollTime >= POLL_INTERVAL) {
    lastPollTime = now;
    fetchAndApply();
  }

  // Run auto sequence every loop tick (non-blocking phase check)
  runAutoSequence();
}
