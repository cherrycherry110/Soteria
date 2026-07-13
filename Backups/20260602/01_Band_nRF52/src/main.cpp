// ============================================================================
//  band_nrf52 — Milestone 2: GATT + state machine (SOS / ping / inject)
// ----------------------------------------------------------------------------
//  Port of the ESP32-C3 band firmware (../01_Band/src/main.c) to the
//  nRF52840 using the Adafruit Bluefruit BLE stack.
//
//  M1 (done): BLE beacon — name + 12-byte mfr payload + service UUID.
//  M2 (this): the shared GATT contract + the 3-state machine, so the iOS apps
//             can actually drive the band:
//    - Service 12345678-…-def0 with 3 characteristics:
//        …def1  counter   read + notify   ("#N" liveness string)
//        …def2  command   write           (CMD_* single byte)
//        …def3  identity  read + write     (persistent in flash; per-state gated)
//    - States STANDBY / ACTIVE / INJECT, driven by CMD_* writes:
//        CMD_WAKE 0x01 → ACTIVE   (this is what the FindBand SOS button sends)
//        CMD_BLINK 0x02 → 10 s find-me LED pulse (any state)
//        CMD_STANDBY 0x03 → STANDBY
//        CMD_INJECT 0x04 → INJECT (ignored in ACTIVE — SOS lockout)
//    - Per-state advertising interval + TX power + LED behaviour, matching
//      the ESP32 build (STANDBY 3 s/−12 dBm, ACTIVE/INJECT 100–150 ms/+8 dBm).
//    - INJECT auto-returns to STANDBY after 5 min.
//
//  M4 (this): identity persistence (InternalFS/LittleFS) + per-state gating —
//             the InjectorApp now fully works (inject / clear / Open vs Injected).
//
//  NOT yet ported:
//    M3  MAX30102 heart-rate sensor (BPM stays 0 for now)
//    M5  power: light sleep, tiered SOS (beacon vs engaged), burst HR
// ============================================================================

#include <Arduino.h>
#include <bluefruit.h>
#include <Adafruit_LittleFS.h>
#include <InternalFileSystem.h>
using namespace Adafruit_LittleFS_Namespace;

// ---- LED ---------------------------------------------------------------------
// Pro Micro nRF52840 (nice!nano-class clone): onboard LED0 = nRF P0.15, which is
// Arduino pin 24 in the Feather board map (labeled "SPI MISO"). LED_BUILTIN
// (Arduino D3 = P1.15) has no LED on this board — that's why earlier patterns
// didn't show. NOTE: this clone wires the LED active-HIGH (HIGH = on), opposite
// the nice!nano reference. We drive P0.15 directly and disable Bluefruit's auto
// connection LED so the LED follows the band state.
#define LED_PIN            24    // nRF P0.15 on this board
#define LED_DIM_LEVEL      10    // ACTIVE steady dim: ~4% on-intensity (of 255)
#define LED_STROBE_HALF_MS 50    // INJECT strobe: 10 Hz (on 50 ms / off 50 ms)
#define LED_BLINK_HALF_MS  150   // find-me pulse cadence
#define LED_BLINK_MS       10000 // find-me pulse duration

// led_apply: intensity is ON-brightness 0..255 (0 = off, 255 = full). Converts
// to an active-low PWM duty.
static int last_led = -1;
static void led_apply(uint8_t intensity)
{
    if (intensity == last_led) return;
    last_led = intensity;
    analogWrite(LED_PIN, intensity);  // active-HIGH on this board (HIGH = on)
}

// ---- Shared BLE contract (must match ../01_Band/src/main.c) ------------------
// 128-bit UUIDs as little-endian byte arrays (LSB first). The four UUIDs share
// a common tail and differ only in the leading byte (def0/def1/def2/def3).
#define UUID_TAIL 0xde,0xbc,0x9a,0x78,0x56,0x34,0x12,0x78,0x56,0x34,0x12,0x78,0x56,0x34,0x12
static const uint8_t SVC_UUID128[16] = {0xf0, UUID_TAIL};
static const uint8_t CNT_UUID128[16] = {0xf1, UUID_TAIL};
static const uint8_t CMD_UUID128[16] = {0xf2, UUID_TAIL};
static const uint8_t ID_UUID128[16]  = {0xf3, UUID_TAIL};

BLEService        bandSvc(SVC_UUID128);
BLECharacteristic counterChr(CNT_UUID128);
BLECharacteristic cmdChr(CMD_UUID128);
BLECharacteristic idChr(ID_UUID128);

// Command bytes
#define CMD_WAKE    0x01
#define CMD_BLINK   0x02
#define CMD_STANDBY 0x03
#define CMD_INJECT  0x04

// State
typedef enum { BAND_STANDBY = 0, BAND_ACTIVE = 1, BAND_INJECT = 2 } band_state_t;
static volatile band_state_t band_state    = BAND_STANDBY;
static band_state_t          applied_state  = (band_state_t)0xFF;  // force first apply
#define INJECT_TIMEOUT_MS (5UL * 60UL * 1000UL)
static uint32_t inject_entered_ms = 0;
static uint32_t blink_until_ms    = 0;

// ---- Manufacturer-data payload (12 bytes) — identical offsets to ESP32 -------
#define MFR_OFFSET_STATE            6
#define MFR_OFFSET_BPM              7
#define MFR_OFFSET_BEAT_AGE         8
#define MFR_OFFSET_COUNTER          9
#define MFR_OFFSET_BATTERY          10
#define MFR_OFFSET_IDENTITY_PRESENT 11
#define MFR_BATTERY_TEST 54

static uint8_t mfr_data[12] = {
    0xFF, 0xFF, 'B', 'A', 'N', 'D',
    0x00,              // [6]  state
    0x00,              // [7]  BPM (0 until M3 wires the sensor)
    0xFF,              // [8]  beat age (none yet)
    0x00,              // [9]  counter
    MFR_BATTERY_TEST,  // [10] battery % (placeholder)
    0x00,              // [11] identity present (M4)
};

static char band_name[16];

// ---- Identity storage (InternalFS / LittleFS — the NVS equivalent) -----------
// Pipe-delimited UTF-8 string written by the InjectorApp, read by FindBand.
// Contract (matches ../01_Band):
//   - WRITE accepted in STANDBY or INJECT, REFUSED in ACTIVE (SOS lockout).
//     Zero-length write clears it. Max IDENTITY_MAX bytes. A successful write
//     while in INJECT drops the band back to STANDBY.
//   - READ permitted only in ACTIVE; sealed (READ_NOT_PERMITTED) otherwise.
//   - mfr_data[11] (id-present) mirrors whether anything is stored, so the
//     InjectorApp can categorise bands Open vs Injected from the advert alone.
#define IDENTITY_MAX 96
#define ID_FILE      "/identity"

static uint8_t  identity[IDENTITY_MAX];
static uint16_t identity_len = 0;

// Flash writes are deferred out of the BLE callback context into loop().
static volatile bool     id_write_pending = false;
static uint8_t           id_pending[IDENTITY_MAX];
static volatile uint16_t id_pending_len   = 0;

// Set when the advert payload must be rebuilt without a state change (e.g. the
// id-present byte changed). loop() reconciles it via apply_state().
static volatile bool adv_dirty = false;

static void identity_publish_attr()   // keep the GATT value in sync for reads
{
    idChr.write(identity, identity_len);
}

static void identity_load()
{
    identity_len = 0;
    if (InternalFS.exists(ID_FILE)) {
        File f = InternalFS.open(ID_FILE, FILE_O_READ);
        if (f) {
            int n = f.read(identity, IDENTITY_MAX);
            if (n > 0) identity_len = (uint16_t)n;
            f.close();
        }
    }
    mfr_data[MFR_OFFSET_IDENTITY_PRESENT] = identity_len ? 1 : 0;
}

static void identity_store(const uint8_t* data, uint16_t len)
{
    if (len > IDENTITY_MAX) len = IDENTITY_MAX;
    InternalFS.remove(ID_FILE);                 // FILE_O_WRITE doesn't truncate
    if (len > 0) {
        File f = InternalFS.open(ID_FILE, FILE_O_WRITE);
        if (f) { f.write(data, len); f.close(); }
        memcpy(identity, data, len);
        identity_len = len;
    } else {
        identity_len = 0;                       // cleared
    }
    mfr_data[MFR_OFFSET_IDENTITY_PRESENT] = identity_len ? 1 : 0;
}

// Stage an accepted payload for persistence in loop() (no flash in BLE context).
static void stage_identity(const uint8_t* data, uint16_t len)
{
    if (len > IDENTITY_MAX) len = IDENTITY_MAX;
    if (len) memcpy(id_pending, data, len);
    id_pending_len   = len;
    id_write_pending = true;
}

// ---- Identity GATT authorization callbacks -----------------------------------
// Registered with useAdaCallback=false so they run synchronously in the
// SoftDevice context and can reply to the authorize request immediately.
// Keep them short — no flash here.

// Short writes (Write Request <= MTU): we must send the authorize reply.
static void id_write_authorize_cb(uint16_t conn_hdl, BLECharacteristic*,
                                  ble_gatts_evt_write_t* req)
{
    ble_gatts_rw_authorize_reply_params_t reply;
    memset(&reply, 0, sizeof(reply));
    reply.type = BLE_GATTS_AUTHORIZE_TYPE_WRITE;

    if (band_state == BAND_ACTIVE) {            // SOS lockout — refuse the write
        reply.params.write.gatt_status = BLE_GATT_STATUS_ATTERR_WRITE_NOT_PERMITTED;
        sd_ble_gatts_rw_authorize_reply(conn_hdl, &reply);
        return;
    }

    reply.params.write.gatt_status = BLE_GATT_STATUS_SUCCESS;
    reply.params.write.update      = 1;          // commit the value to the attribute
    reply.params.write.offset      = req->offset;
    reply.params.write.len         = req->len;
    reply.params.write.p_data      = req->data;
    sd_ble_gatts_rw_authorize_reply(conn_hdl, &reply);

    stage_identity(req->data, req->len);
}

// Long writes (> MTU): Bluefruit buffers the prepared writes, auto-replies, then
// calls this on execute with the full value. The prepare phase can't be
// state-gated, so re-check here as a backstop (the InjectorApp never writes in
// ACTIVE anyway).
static void id_write_cb(uint16_t, BLECharacteristic*, uint8_t* data, uint16_t len)
{
    if (band_state == BAND_ACTIVE) return;
    stage_identity(data, len);
}

// Reads: permitted only in ACTIVE; sealed otherwise.
static void id_read_authorize_cb(uint16_t conn_hdl, BLECharacteristic*,
                                 ble_gatts_evt_read_t*)
{
    ble_gatts_rw_authorize_reply_params_t reply;
    memset(&reply, 0, sizeof(reply));
    reply.type = BLE_GATTS_AUTHORIZE_TYPE_READ;
    reply.params.read.gatt_status = (band_state == BAND_ACTIVE)
        ? BLE_GATT_STATUS_SUCCESS                       // update=0 → use stored value
        : BLE_GATT_STATUS_ATTERR_READ_NOT_PERMITTED;
    sd_ble_gatts_rw_authorize_reply(conn_hdl, &reply);
}

// ---- Advertising -------------------------------------------------------------
static void build_advertising()
{
    Bluefruit.Advertising.clearData();
    Bluefruit.ScanResponse.clearData();

    Bluefruit.Advertising.addFlags(BLE_GAP_ADV_FLAGS_LE_ONLY_GENERAL_DISC_MODE);
    Bluefruit.Advertising.addName();
    Bluefruit.Advertising.addManufacturerData(mfr_data, sizeof(mfr_data));

    BLEUuid svc(SVC_UUID128);
    Bluefruit.ScanResponse.addUuid(svc);
}

// Adv intervals in 0.625 ms units: STANDBY 3000–3200 ms, ACTIVE/INJECT 100–150 ms.
#define ADV_ITVL_STANDBY_MIN 4800
#define ADV_ITVL_STANDBY_MAX 5120
#define ADV_ITVL_FAST_MIN    160
#define ADV_ITVL_FAST_MAX    240

// TX power per state. +8 dBm is the nRF52840 max and is the high-current case.
// If the board is BUS-POWERED FROM A LAPTOP, the −12→+8 dBm jump on entering a
// fast state can spike current enough to glitch a marginal USB port. Prefer
// powering the board from a charger/battery while exercising the modes; if you
// must bench-test on USB and see instability, drop TX_DBM_FAST (e.g. to 0).
#define TX_DBM_STANDBY (-12)
#define TX_DBM_FAST      8

// Apply everything that changes on a state transition: state byte, TX power,
// adv interval, adv payload, LED is handled separately in led_update().
static void apply_state()
{
    applied_state = band_state;
    bool fast = (band_state != BAND_STANDBY);

    mfr_data[MFR_OFFSET_STATE] = (uint8_t)band_state;
    Bluefruit.setTxPower(fast ? TX_DBM_FAST : TX_DBM_STANDBY);
    if (band_state == BAND_INJECT) inject_entered_ms = millis();

    Bluefruit.Advertising.stop();
    build_advertising();
    Bluefruit.Advertising.setInterval(fast ? ADV_ITVL_FAST_MIN : ADV_ITVL_STANDBY_MIN,
                                      fast ? ADV_ITVL_FAST_MAX : ADV_ITVL_STANDBY_MAX);
    Bluefruit.Advertising.setFastTimeout(0);
    if (!Bluefruit.connected()) Bluefruit.Advertising.start(0);

    Serial.printf("[band_nrf52] state -> %s\n",
                  band_state == BAND_STANDBY ? "STANDBY" :
                  band_state == BAND_ACTIVE  ? "ACTIVE"  : "INJECT");
}

// ---- GATT callbacks ----------------------------------------------------------
// Command writes run in the SoftDevice event context — keep them trivial: just
// set the desired state / flags. loop() reconciles adv + LED.
static void cmd_write_cb(uint16_t, BLECharacteristic*, uint8_t* data, uint16_t len)
{
    if (len < 1) return;
    switch (data[0]) {
        case CMD_WAKE:    band_state = BAND_ACTIVE;  break;
        case CMD_STANDBY: band_state = BAND_STANDBY; break;
        case CMD_BLINK:   blink_until_ms = millis() + LED_BLINK_MS; break;
        case CMD_INJECT:
            if (band_state != BAND_ACTIVE) band_state = BAND_INJECT;  // SOS lockout
            break;
    }
}

static void connect_cb(uint16_t)             { Serial.println("[band_nrf52] central connected"); }
static void disconnect_cb(uint16_t, uint8_t) { Serial.println("[band_nrf52] central disconnected"); }

// ---- LED state machine (non-blocking) ----------------------------------------
static void led_update()
{
    uint32_t now = millis();

    // Find-me pulse overlays any state (CMD_BLINK is allowed everywhere).
    if (blink_until_ms && (int32_t)(blink_until_ms - now) > 0) {
        bool on = ((now / LED_BLINK_HALF_MS) & 1) == 0;
        led_apply(on ? 255 : 0);
        return;
    }
    blink_until_ms = 0;

    switch (band_state) {
        case BAND_STANDBY: led_apply(0); break;                 // off
        case BAND_ACTIVE:  led_apply(LED_DIM_LEVEL); break;     // steady dim
        case BAND_INJECT: {                                     // 10 Hz strobe
            bool on = ((now / LED_STROBE_HALF_MS) & 1) == 0;
            led_apply(on ? 255 : 0);
            break;
        }
    }
}

// ---- Periodic tick -----------------------------------------------------------
// ACTIVE/INJECT: 1 s — bump counter, notify, re-publish adv.
// STANDBY: 10 s — bump counter + notify only (no adv republish).
static uint32_t last_tick_ms = 0;
static uint32_t counter32     = 0;

static void tick()
{
    uint32_t now = millis();
    uint32_t interval = (band_state == BAND_STANDBY) ? 10000 : 1000;
    if (now - last_tick_ms < interval) return;
    last_tick_ms = now;

    mfr_data[MFR_OFFSET_COUNTER]++;
    counter32++;

    char buf[16];
    int n = snprintf(buf, sizeof(buf), "#%lu", (unsigned long)counter32);
    if (n < 0) n = 0;
    if (n > (int)sizeof(buf)) n = (int)sizeof(buf);   // clamp (snprintf may report > size)
    counterChr.write((uint8_t*)buf, n);
    counterChr.notify((uint8_t*)buf, n);

    // No per-tick adv republish: in M2 the advertised bytes don't change between
    // ticks (the counter byte is cosmetic). The SoftDevice keeps advertising the
    // last payload at the configured interval, so reachability is unaffected and
    // liveness still flows via the GATT notify above. We only rebuild the advert
    // on a state transition (apply_state). M3 will republish when BPM changes,
    // at a measured cadence — not every tick.
}

// ---- Setup / loop ------------------------------------------------------------
void setup()
{
    Serial.begin(115200);

    pinMode(LED_PIN, OUTPUT);
    led_apply(0);

    InternalFS.begin();   // persistent identity store (NVS equivalent)

    Bluefruit.begin();
    Bluefruit.autoConnLed(false);          // we own the LED
    Bluefruit.Periph.setConnectCallback(connect_cb);
    Bluefruit.Periph.setDisconnectCallback(disconnect_cb);

    uint8_t mac[6];
    Bluefruit.getAddr(mac);
    snprintf(band_name, sizeof(band_name), "BAND-%02X%02X%02X", mac[2], mac[1], mac[0]);
    Bluefruit.setName(band_name);

    // GATT: service + 3 characteristics.
    bandSvc.begin();

    counterChr.setProperties(CHR_PROPS_READ | CHR_PROPS_NOTIFY);
    counterChr.setPermission(SECMODE_OPEN, SECMODE_NO_ACCESS);
    counterChr.setMaxLen(16);
    counterChr.begin();
    counterChr.write((uint8_t*)"#0", 2);

    cmdChr.setProperties(CHR_PROPS_WRITE | CHR_PROPS_WRITE_WO_RESP);
    cmdChr.setPermission(SECMODE_NO_ACCESS, SECMODE_OPEN);
    cmdChr.setMaxLen(1);
    cmdChr.setWriteCallback(cmd_write_cb);
    cmdChr.begin();

    // Identity: persistent, with per-state gating (write refused in ACTIVE,
    // read sealed outside ACTIVE). Authorize callbacks run synchronously
    // (useAdaCallback=false) so they can reply to the SoftDevice immediately.
    idChr.setProperties(CHR_PROPS_READ | CHR_PROPS_WRITE);
    idChr.setPermission(SECMODE_OPEN, SECMODE_OPEN);
    idChr.setMaxLen(IDENTITY_MAX);
    idChr.setReadAuthorizeCallback(id_read_authorize_cb, false);
    idChr.setWriteAuthorizeCallback(id_write_authorize_cb, false);
    idChr.setWriteCallback(id_write_cb);     // long-write (>MTU) completion path
    idChr.begin();
    identity_load();                         // restore identity from flash
    identity_publish_attr();                 // seed the GATT value for reads

    // Advertising: connectable so the apps can write commands. apply_state()
    // sets interval/TX/data; start happens there (or here via apply).
    Bluefruit.Advertising.restartOnDisconnect(true);
    apply_state();   // band_state is STANDBY → configures + starts advertising

    Serial.printf("[band_nrf52] M2+M4 up: %s (identity %s)\n",
                  band_name, identity_len ? "present" : "empty");
}

void loop()
{
    // Persist a staged identity write outside the BLE callback context.
    if (id_write_pending) {
        id_write_pending = false;
        identity_store(id_pending, id_pending_len);
        identity_publish_attr();
        if (band_state == BAND_INJECT) band_state = BAND_STANDBY;  // contract
        adv_dirty = true;                                          // id-present changed
    }

    if (band_state != applied_state || adv_dirty) {
        adv_dirty = false;
        apply_state();
    }

    if (band_state == BAND_INJECT &&
        (millis() - inject_entered_ms) > INJECT_TIMEOUT_MS) {
        band_state = BAND_STANDBY;   // safety auto-return; applied next loop
    }

    tick();
    led_update();
    delay(5);   // yield to the SoftDevice / FreeRTOS
}
