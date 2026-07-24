// ============================================================================
//  ESP32-C3 "band" — MESH PORT (feature parity with ../01_Band_nRF52)
// ----------------------------------------------------------------------------
//  Back-port of the nRF52840 firmware (01_Band_nRF52/src/main.cpp, M1-M7) to
//  the ESP32-C3 / ESP-IDF / NimBLE stack, so the two retired ESP32 boards can
//  join the nRF52 boards as extra mesh test nodes. THIS IS A TEST-FLEET BUILD:
//  the project's future is the nRF52840; no further ESP32 development is
//  planned. The pre-mesh legacy firmware lives in Backups/.
//
//  Everything the nRF52 build does, this build does too:
//    - 19-byte mfr payload (legacy 12 vitals bytes + mesh header: originator
//      id, boot id, seq, hops). Name + service UUID move to the scan response.
//    - WAKE FLOOD: STANDBY bands run a low-duty wake sniff; hearing any
//      state==ACTIVE packet promotes them to ACTIVE, rippling the SOS outward.
//    - VITALS RELAY (ACTIVE): full-duty scan; foreign ACTIVE life packets are
//      deduped ((orig,boot,seq) cache, 30 s expiry), TTL-capped at 8 hops and
//      re-advertised with hops+1 after a 20-120 ms random backoff, as ~400 ms
//      adv trains through an 8-slot queue with a 2 s staleness drop. The own
//      hop-0 beacon gets one guaranteed slot per second (OWN_HOLD_MS).
//    - M6b IDENTITY OVER MESH: in ACTIVE, a stored identity is also broadcast
//      as "BNDI" fragment adverts (<=13-byte chunks) and relayed by neighbours.
//    - M7 MESH MAP: directly-heard bands are tracked (RSSI EMA, 10 s stale)
//      and broadcast as "BNDN" neighbour-table adverts every ~3 s.
//    - Serial test keys on the USB Serial/JTAG console:
//        w=wake(SOS)  s=standby  b=blink  i=inject  ?=status
//        o=hidden originator (emits only, no service UUID, no scan/relay)
//
//  Deliberate deviations from the old ESP32 build (nRF policy wins):
//    - TX power is +9 dBm in EVERY state (was -12 dBm in STANDBY). Same
//      rationale as the nRF52's +8-everywhere: a glass door killed the
//      -12 dBm beacon, and equal TX removes the wake-time current spike.
//    - The find-me blink / INJECT strobe run from a non-blocking led_update()
//      in the mesh task (replacing the old blink_task/inject_blink_task).
//    - notify_task is gone; its jobs (counter, beat age, INJECT timeout,
//      GATT notify) live in the mesh task's 1 s tick. In ACTIVE the adv
//      payload refresh rides the own-beacon slot (fresh seq every 1 s).
//
//  Threading model (mirrors the nRF loop() ownership rules):
//    - mesh_task is the SOLE writer of band_state and the sole scheduler of
//      advertising swaps. BLE callbacks (GATT writes, the wake-flood in the
//      scan handler) only set request flags.
//    - Scan ingest (disc events) runs in the NimBLE host task: it updates the
//      dedup cache + neighbour table and enqueues relays (single producer);
//      mesh_task consumes them (single consumer, `used` flag handshake).
// ============================================================================

#include <stdio.h>
#include <string.h>

#include "esp_log.h"
#include "esp_bt.h"
#include "esp_mac.h"
#include "esp_pm.h"
#include "esp_timer.h"
#include "esp_random.h"
#include "nvs.h"
#include "nvs_flash.h"

// Light sleep remains an opt-in experiment. Full-duty mesh relay scanning
// defeats most of its benefit, and a light-sleep build stopped advertising
// once the USB serial port closed (radio-verified 2026-07-13), so the release
// environment explicitly builds with =0.
#ifndef BAND_LIGHT_SLEEP
#define BAND_LIGHT_SLEEP 0
#endif

// Per-received-packet mesh logging (blocking console writes in the host task
// slow relaying in a dense fleet) — same compile flag as the nRF52 build.
#ifndef MESH_LOG
#define MESH_LOG 0
#endif

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "driver/gpio.h"
#include "driver/ledc.h"
#include "driver/i2c_master.h"
#include "hal/usb_serial_jtag_ll.h"   // serial test keys, no driver needed

#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "host/ble_hs.h"
#include "host/util/util.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"

static const char *TAG = "band";

#if MESH_LOG
#define MLOGF(fmt, ...) ESP_LOGI(TAG, fmt, ##__VA_ARGS__)
#else
#define MLOGF(fmt, ...) do {} while (0)
#endif

static inline uint32_t millis(void) { return (uint32_t)(esp_timer_get_time() / 1000); }

// Advertised name = "SOTE-" + last 3 hex bytes of the BLE MAC.
#define DEVICE_NAME_MAX 16
static char device_name[DEVICE_NAME_MAX];

// ---------------------------------------------------------------------------
//  LED — LEDC PWM on GPIO 8, ACTIVE-LOW (duty 255 = off, duty 0 = full on).
//  led_apply() takes an nRF-style INTENSITY (0 = off .. 255 = full on) and
//  inverts it, so the state machine below is line-for-line the nRF one.
// ---------------------------------------------------------------------------
#define LED_GPIO           GPIO_NUM_8
#define LED_DIM_LEVEL      10     // ACTIVE steady dim (~4% on)
#define LED_STROBE_HALF_MS 50     // INJECT strobe: 10 Hz
#define LED_BLINK_HALF_MS  150    // find-me pulse cadence
#define LED_BLINK_MS       10000  // find-me pulse duration

static int last_led = -1;

static void led_apply(uint8_t intensity)
{
    if ((int)intensity == last_led) return;
    last_led = intensity;
    ledc_set_duty(LEDC_LOW_SPEED_MODE, LEDC_CHANNEL_0, 255 - intensity);
    ledc_update_duty(LEDC_LOW_SPEED_MODE, LEDC_CHANNEL_0);
}

static void led_init(void)
{
    const ledc_timer_config_t timer = {
        .speed_mode      = LEDC_LOW_SPEED_MODE,
        .duty_resolution = LEDC_TIMER_8_BIT,
        .timer_num       = LEDC_TIMER_0,
        .freq_hz         = 5000,
        .clk_cfg         = LEDC_AUTO_CLK,
    };
    ESP_ERROR_CHECK(ledc_timer_config(&timer));

    const ledc_channel_config_t ch = {
        .gpio_num   = LED_GPIO,
        .speed_mode = LEDC_LOW_SPEED_MODE,
        .channel    = LEDC_CHANNEL_0,
        .timer_sel  = LEDC_TIMER_0,
        .duty       = 255,          // off (active-low)
        .hpoint     = 0,
    };
    ESP_ERROR_CHECK(ledc_channel_config(&ch));
}

// ---------------------------------------------------------------------------
//  Shared BLE contract
// ---------------------------------------------------------------------------
static const ble_uuid128_t SVC_UUID = BLE_UUID128_INIT(
    0xf0, 0xde, 0xbc, 0x9a, 0x78, 0x56, 0x34, 0x12,
    0x78, 0x56, 0x34, 0x12, 0x78, 0x56, 0x34, 0x12);
static const ble_uuid128_t CHR_UUID = BLE_UUID128_INIT(
    0xf1, 0xde, 0xbc, 0x9a, 0x78, 0x56, 0x34, 0x12,
    0x78, 0x56, 0x34, 0x12, 0x78, 0x56, 0x34, 0x12);
static const ble_uuid128_t CMD_UUID = BLE_UUID128_INIT(
    0xf2, 0xde, 0xbc, 0x9a, 0x78, 0x56, 0x34, 0x12,
    0x78, 0x56, 0x34, 0x12, 0x78, 0x56, 0x34, 0x12);
static const ble_uuid128_t ID_UUID = BLE_UUID128_INIT(
    0xf3, 0xde, 0xbc, 0x9a, 0x78, 0x56, 0x34, 0x12,
    0x78, 0x56, 0x34, 0x12, 0x78, 0x56, 0x34, 0x12);

#define CMD_WAKE        0x01
#define CMD_BLINK       0x02
#define CMD_STANDBY     0x03
#define CMD_INJECT      0x04

typedef enum { BAND_STANDBY = 0, BAND_ACTIVE = 1, BAND_INJECT = 2 } band_state_t;
static volatile band_state_t band_state    = BAND_STANDBY;
static band_state_t          applied_state = (band_state_t)0xFF;   // force first apply

#define INJECT_TIMEOUT_MS  (10UL * 60UL * 1000UL)
static uint32_t inject_entered_ms = 0;
static volatile uint32_t blink_until_ms = 0;   // set by GATT/serial, read by led_update

// State-change requests: band_state is written ONLY by mesh_task; BLE-side
// callbacks set these instead (same single-owner rule as the nRF loop()).
static volatile bool req_wake    = false;   // -> ACTIVE (SOS)
static volatile bool req_standby = false;   // -> STANDBY
static volatile bool req_inject  = false;   // -> INJECT (refused while ACTIVE)
static volatile bool id_written  = false;   // identity write landed (INJECT -> STANDBY)
static volatile bool adv_dirty   = false;

// Test-only "hidden originator" (serial 'o'): emits its ACTIVE life packet
// WITHOUT the service UUID (phone can't see it directly) and neither scans
// nor relays — a pure leaf victim for the multi-hop demo.
static bool g_hide_uuid = false;

// ---------------------------------------------------------------------------
//  Manufacturer payload — bytes 0..11 legacy vitals, 12..18 mesh header
// ---------------------------------------------------------------------------
#define MFR_OFFSET_STATE             6
#define MFR_OFFSET_BPM               7
#define MFR_OFFSET_BEAT_AGE          8
#define MFR_OFFSET_COUNTER           9
#define MFR_OFFSET_BATTERY          10
#define MFR_OFFSET_IDENTITY_PRESENT 11
#define MFR_OFFSET_ORIG             12   // 3 bytes
#define MFR_OFFSET_BOOT             15   // 1 byte
#define MFR_OFFSET_SEQ              16   // 2 bytes, little-endian
#define MFR_OFFSET_HOPS             18   // 1 byte
#define MFR_LEN                     19
#define MFR_LEN_LEGACY              12   // pre-mesh firmware payload

#define MFR_BPM_MALFUNCTION 0xFF
#define MFR_BEAT_AGE_NONE   0xFF
#define MFR_BATTERY_TEST    54     // compile-time default; randomized per boot
                                   // in app_main until an ADC divider is wired

static uint8_t mfr_data[MFR_LEN] = {
    0xFF, 0xFF, 'B', 'A', 'N', 'D',
    0x00,               // [6]  state
    0x00,               // [7]  BPM
    MFR_BEAT_AGE_NONE,  // [8]  beat age
    0x00,               // [9]  counter
    MFR_BATTERY_TEST,   // [10] battery %
    0x00,               // [11] identity present
    0x00, 0x00, 0x00,   // [12..14] originator id (set in app_main from MAC)
    0x00,               // [15] boot id (random per power-cycle)
    0x00, 0x00,         // [16..17] sequence number
    0x00,               // [18] hops (own beacon = 0)
};

static uint8_t  my_id[3] = {0, 0, 0};
static uint8_t  boot_id  = 0;
static uint16_t own_seq  = 0;

// ---------------------------------------------------------------------------
//  Mesh: dedup cache + relay queue (verbatim port of the nRF52 logic)
// ---------------------------------------------------------------------------
#define MESH_TTL_MAX          8
#define DEDUP_CACHE_N         32
#define RELAY_QUEUE_N         8
#define RELAY_TRAIN_MS        400
#define RELAY_BACKOFF_MIN_MS  20
#define RELAY_BACKOFF_MAX_MS  120
#define OWN_SEQ_PERIOD_MS     1000
#define OWN_HOLD_MS           250
#define RELAY_STALE_MS        2000
#define SEEN_TTL_MS           30000   // lets stable-keyed identity frags re-relay

struct seen_entry { uint8_t orig[3]; uint8_t boot; uint16_t seq; uint32_t ms; bool used; };
static struct seen_entry seen[DEDUP_CACHE_N];
static uint8_t seen_head = 0;

static bool seen_contains(const uint8_t *orig, uint8_t boot, uint16_t seq)
{
    uint32_t now = millis();
    for (int i = 0; i < DEDUP_CACHE_N; i++) {
        if (seen[i].used && seen[i].boot == boot && seen[i].seq == seq &&
            seen[i].orig[0] == orig[0] && seen[i].orig[1] == orig[1] &&
            seen[i].orig[2] == orig[2] &&
            (now - seen[i].ms) < SEEN_TTL_MS)
            return true;
    }
    return false;
}

static void seen_add(const uint8_t *orig, uint8_t boot, uint16_t seq)
{
    seen[seen_head].orig[0] = orig[0];
    seen[seen_head].orig[1] = orig[1];
    seen[seen_head].orig[2] = orig[2];
    seen[seen_head].boot    = boot;
    seen[seen_head].seq     = seq;
    seen[seen_head].ms      = millis();
    seen[seen_head].used    = true;
    seen_head = (seen_head + 1) % DEDUP_CACHE_N;
}

// Producer = NimBLE host task (scan ingest), consumer = mesh_task. `used` is
// the handshake flag, published after the payload (fence = the nRF __DMB()).
#define RELAY_MFR_MAX 26   // biggest relayable payload (identity fragment)
struct relay_item { uint8_t mfr[RELAY_MFR_MAX]; uint8_t len; uint32_t ready_ms; volatile bool used; };
static struct relay_item relayq[RELAY_QUEUE_N];

static void relay_enqueue(const uint8_t *mfr_in, uint8_t len)
{
    if (len > RELAY_MFR_MAX) return;
    for (int i = 0; i < RELAY_QUEUE_N; i++) {
        if (!relayq[i].used) {
            memcpy(relayq[i].mfr, mfr_in, len);
            relayq[i].len      = len;
            relayq[i].ready_ms = millis() + RELAY_BACKOFF_MIN_MS +
                (esp_random() % (RELAY_BACKOFF_MAX_MS - RELAY_BACKOFF_MIN_MS + 1));
            __atomic_thread_fence(__ATOMIC_SEQ_CST);
            relayq[i].used = true;
            return;
        }
    }
    MLOGF("[mesh] relay queue full -> dropped");
}

static int next_ready_relay(uint32_t now)
{
    int best = -1; uint32_t best_ready = 0;
    for (int i = 0; i < RELAY_QUEUE_N; i++) {
        if (!relayq[i].used) continue;
        if ((int32_t)(now - relayq[i].ready_ms) < 0) continue;   // backoff not elapsed
        if (now - relayq[i].ready_ms > RELAY_STALE_MS) {         // superseded — free it
            relayq[i].used = false;
            continue;
        }
        if (best < 0 || relayq[i].ready_ms < best_ready) {
            best = i; best_ready = relayq[i].ready_ms;
        }
    }
    return best;
}

// Relays from a previous ACTIVE period must not survive into the next one.
static void relayq_flush(void)
{
    for (int i = 0; i < RELAY_QUEUE_N; i++) relayq[i].used = false;
}

// ---------------------------------------------------------------------------
//  Identity — NVS-persisted (namespace "band", key "identity")
// ---------------------------------------------------------------------------
#define IDENTITY_MAX 96
// NVS strings include a trailing NUL in addition to the 96-byte wire payload.
static char     identity_buf[IDENTITY_MAX + 1] = "";
static uint16_t identity_len               = 0;

static const char IDENTITY_NVS_NS[]  = "band";
static const char IDENTITY_NVS_KEY[] = "identity";
static const char SOS_NVS_KEY[]      = "sos";
static const char SOS_BLOCK_NVS_KEY[] = "sos_block";
static bool sos_persisted = false;
static bool sos_block_persisted = false;
static volatile bool sos_reset_inhibit = false;
static volatile uint32_t last_active_neighbour_ms = 0;
#define SOS_REARM_QUIET_MS 60000UL
#define PERSIST_RETRY_MS   10000UL
static uint32_t last_persist_retry_ms = 0;

// Identity-over-mesh version bookkeeping (M6b).
static uint8_t identity_ver   = 1;   // never 0
static uint8_t ident_frag_idx = 0;

static void identity_load_from_nvs(void)
{
    nvs_handle_t h;
    if (nvs_open(IDENTITY_NVS_NS, NVS_READONLY, &h) != ESP_OK) return;
    size_t len = sizeof(identity_buf);
    esp_err_t err = nvs_get_str(h, IDENTITY_NVS_KEY, identity_buf, &len);
    if (err == ESP_OK && len > 0) {
        identity_len = (uint16_t)(len - 1);   // len includes the trailing NUL
        ESP_LOGI(TAG, "identity loaded from NVS (%u B): %s",
                 (unsigned)identity_len, identity_buf);
    }
    nvs_close(h);
    mfr_data[MFR_OFFSET_IDENTITY_PRESENT] = (identity_len > 0) ? 1 : 0;
}

static bool identity_save_to_nvs(const char *value)
{
    nvs_handle_t h;
    if (nvs_open(IDENTITY_NVS_NS, NVS_READWRITE, &h) != ESP_OK) {
        ESP_LOGW(TAG, "nvs_open failed; identity not persisted");
        return false;
    }
    esp_err_t err = nvs_set_str(h, IDENTITY_NVS_KEY, value);
    if (err == ESP_OK) err = nvs_commit(h);
    nvs_close(h);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "failed to persist identity: %s", esp_err_to_name(err));
        return false;
    }
    return true;
}

/// Restore the rescue state before BLE starts. A powered-down band therefore
/// resumes ACTIVE advertising after a battery replacement/reboot instead of
/// silently falling back to STANDBY during an ongoing rescue.
static void sos_load_from_nvs(void)
{
    nvs_handle_t h;
    if (nvs_open(IDENTITY_NVS_NS, NVS_READONLY, &h) != ESP_OK) return;
    uint8_t active = 0;
    if (nvs_get_u8(h, SOS_NVS_KEY, &active) == ESP_OK && active == 1) {
        sos_persisted = true;
        band_state = BAND_ACTIVE;
        ESP_LOGI(TAG, "persisted SOS restored from NVS");
    }
    uint8_t blocked = 0;
    if (nvs_get_u8(h, SOS_BLOCK_NVS_KEY, &blocked) == ESP_OK && blocked == 1) {
        sos_block_persisted = true;
    }
    if (!sos_persisted && sos_block_persisted) {
        sos_reset_inhibit = true;
        last_active_neighbour_ms = millis();
        ESP_LOGI(TAG, "persisted SOS-reset inhibit restored");
    }
    nvs_close(h);
}

/// Commit only real ACTIVE<->STANDBY changes to avoid needless flash wear.
/// CMD_STANDBY is the explicit durable reset issued by Soteria Inject's RST.
static void sos_save_to_nvs(bool active)
{
    if (sos_persisted == active) return;
    nvs_handle_t h;
    if (nvs_open(IDENTITY_NVS_NS, NVS_READWRITE, &h) != ESP_OK) {
        ESP_LOGW(TAG, "nvs_open failed; SOS state not persisted");
        return;
    }
    esp_err_t err = nvs_set_u8(h, SOS_NVS_KEY, active ? 1 : 0);
    if (err == ESP_OK) err = nvs_commit(h);
    nvs_close(h);
    if (err == ESP_OK) {
        sos_persisted = active;
        ESP_LOGI(TAG, "persisted SOS state = %s", active ? "ACTIVE" : "STANDBY");
    } else {
        ESP_LOGW(TAG, "failed to persist SOS state: %s", esp_err_to_name(err));
    }
}

/// After an explicit RST, ignore the still-running wake flood until no ACTIVE
/// neighbour has been heard for a full minute. Otherwise the just-reset band
/// would immediately wake itself again. The inhibit survives reboot, then
/// self-clears after a quiet minute so a future independent rescue can flood.
static void sos_block_save_to_nvs(bool blocked)
{
    if (sos_block_persisted == blocked) return;
    nvs_handle_t h;
    if (nvs_open(IDENTITY_NVS_NS, NVS_READWRITE, &h) != ESP_OK) {
        ESP_LOGW(TAG, "nvs_open failed; SOS reset inhibit not persisted");
        return;
    }
    esp_err_t err = nvs_set_u8(h, SOS_BLOCK_NVS_KEY, blocked ? 1 : 0);
    if (err == ESP_OK) err = nvs_commit(h);
    nvs_close(h);
    if (err == ESP_OK) sos_block_persisted = blocked;
}

// ---------------------------------------------------------------------------
//  Identity over mesh (M6b): "BNDI" fragment adverts — same wire format as
//  the nRF52 build (see that file for the full layout comment).
// ---------------------------------------------------------------------------
#define IDF_HDR_LEN          13
#define IDF_CHUNK_MAX        13
#define IDF_MFR_MAX          (IDF_HDR_LEN + IDF_CHUNK_MAX)   // 26
#define IDF_OFFSET_ORIG      6
#define IDF_OFFSET_BOOT      9
#define IDF_OFFSET_VER       10
#define IDF_OFFSET_FRAG      11
#define IDF_OFFSET_HOPS      12
#define IDF_OFFSET_CHUNK     13
#define IDENT_FRAG_PERIOD_MS 1200
#define IDENT_TRAIN_MS       250
// Starvation guarantee (see the airtime scheduler): if a saturated relay queue
// has kept fragments off the air this long, the next fragment preempts relays.
#define IDENT_GUARANTEE_MS   5000

static uint32_t last_ident_ms = 0;

static uint8_t ident_total_frags(void)
{
    return identity_len ? (uint8_t)((identity_len + IDF_CHUNK_MAX - 1) / IDF_CHUNK_MAX) : 0;
}

static uint8_t ident_build_frag(uint8_t idx, uint8_t *out)
{
    uint8_t  total = ident_total_frags();
    uint16_t off   = (uint16_t)idx * IDF_CHUNK_MAX;
    uint8_t  chunk = (uint8_t)((identity_len - off) > IDF_CHUNK_MAX ? IDF_CHUNK_MAX
                                                                    : (identity_len - off));
    out[0] = 0xFF; out[1] = 0xFF;
    out[2] = 'B';  out[3] = 'N'; out[4] = 'D'; out[5] = 'I';
    out[IDF_OFFSET_ORIG + 0] = my_id[0];
    out[IDF_OFFSET_ORIG + 1] = my_id[1];
    out[IDF_OFFSET_ORIG + 2] = my_id[2];
    out[IDF_OFFSET_BOOT]     = boot_id;
    out[IDF_OFFSET_VER]      = identity_ver;
    out[IDF_OFFSET_FRAG]     = (uint8_t)((total << 4) | (idx & 0x0F));
    out[IDF_OFFSET_HOPS]     = 0;
    memcpy(out + IDF_OFFSET_CHUNK, identity_buf + off, chunk);
    return IDF_HDR_LEN + chunk;
}

// ---------------------------------------------------------------------------
//  Neighbour table + "BNDN" broadcast (M7 mesh map) — same wire format as nRF
// ---------------------------------------------------------------------------
#define NBR_TABLE_N        8
#define NBR_STALE_MS       10000
#define NBR_PER_PKT        3
#define NBR_PERIOD_MS      3000
#define NBR_TRAIN_MS       250
#define NBR_GUARANTEE_MS   5000   // preempt relays if starved this long (see scheduler)
#define NBN_HDR_LEN        13
#define NBN_OFFSET_ORIG    6
#define NBN_OFFSET_BOOT    9
#define NBN_OFFSET_SEQ     10
#define NBN_OFFSET_HOPS    11
#define NBN_OFFSET_COUNT   12
#define NBN_OFFSET_ENTRIES 13
#define NBN_MFR_MAX        (NBN_HDR_LEN + NBR_PER_PKT * 4)   // 25

struct neighbour { uint8_t id[3]; int8_t rssi_ema; uint32_t last_ms; bool used; };
static struct neighbour nbr[NBR_TABLE_N];
static uint8_t  nbr_seq     = 0;
static uint8_t  nbr_rr      = 0;
static uint32_t last_nbr_ms = 0;

static void nbr_clear(void)
{
    for (int i = 0; i < NBR_TABLE_N; i++) nbr[i].used = false;
}

static void nbr_note(const uint8_t *id, int rssi)
{
    if (rssi > 0)    rssi = 0;
    if (rssi < -127) rssi = -127;
    uint32_t now = millis();
    int free_i = -1, oldest_i = 0;
    uint32_t oldest_ms = 0xFFFFFFFF;
    for (int i = 0; i < NBR_TABLE_N; i++) {
        if (!nbr[i].used) { if (free_i < 0) free_i = i; continue; }
        if (memcmp(nbr[i].id, id, 3) == 0) {
            nbr[i].rssi_ema = (int8_t)(nbr[i].rssi_ema + ((int8_t)rssi - nbr[i].rssi_ema) / 4);
            nbr[i].last_ms  = now;
            return;
        }
        if (nbr[i].last_ms < oldest_ms) { oldest_ms = nbr[i].last_ms; oldest_i = i; }
    }
    int slot = (free_i >= 0) ? free_i : oldest_i;
    memcpy(nbr[slot].id, id, 3);
    nbr[slot].rssi_ema = (int8_t)rssi;
    nbr[slot].last_ms  = now;
    nbr[slot].used     = true;
}

static uint8_t nbr_build_pkt(uint8_t *out)
{
    uint32_t now = millis();
    uint8_t count = 0;
    for (int k = 0; k < NBR_TABLE_N && count < NBR_PER_PKT; k++) {
        int i = (nbr_rr + k) % NBR_TABLE_N;
        if (!nbr[i].used || (now - nbr[i].last_ms) > NBR_STALE_MS) continue;
        uint8_t *e = out + NBN_OFFSET_ENTRIES + count * 4;
        e[0] = nbr[i].id[0];
        e[1] = nbr[i].id[1];
        e[2] = nbr[i].id[2];
        e[3] = (uint8_t)(-nbr[i].rssi_ema);
        count++;
    }
    nbr_rr = (uint8_t)((nbr_rr + NBR_PER_PKT) % NBR_TABLE_N);
    if (count == 0) return 0;
    out[0] = 0xFF; out[1] = 0xFF;
    out[2] = 'B';  out[3] = 'N'; out[4] = 'D'; out[5] = 'N';
    out[NBN_OFFSET_ORIG + 0] = my_id[0];
    out[NBN_OFFSET_ORIG + 1] = my_id[1];
    out[NBN_OFFSET_ORIG + 2] = my_id[2];
    out[NBN_OFFSET_BOOT]     = boot_id;
    out[NBN_OFFSET_SEQ]      = ++nbr_seq;
    out[NBN_OFFSET_HOPS]     = 0;
    out[NBN_OFFSET_COUNT]    = count;
    return (uint8_t)(NBN_HDR_LEN + count * 4);
}

// ---------------------------------------------------------------------------
//  MAX30102 heart-rate sensor — unchanged ESP32 driver (I²C master, hr_task).
//  SDA -> GPIO 4, SCL -> GPIO 3, VIN -> 3V3. ACTIVE-only, hot-pluggable.
// ---------------------------------------------------------------------------
#define HR_I2C_PORT          I2C_NUM_0
#define HR_I2C_SDA           GPIO_NUM_4
#define HR_I2C_SCL           GPIO_NUM_3
#define HR_I2C_FREQ_HZ       400000

#define MAX30102_ADDR        0x57
#define MAX30102_PART_ID     0x15

#define MAX_REG_FIFO_WR_PTR  0x04
#define MAX_REG_OVF_COUNTER  0x05
#define MAX_REG_FIFO_RD_PTR  0x06
#define MAX_REG_FIFO_DATA    0x07
#define MAX_REG_FIFO_CONFIG  0x08
#define MAX_REG_MODE         0x09
#define MAX_REG_SPO2_CONFIG  0x0A
#define MAX_REG_LED1_PA      0x0C
#define MAX_REG_LED2_PA      0x0D
#define MAX_REG_PART_ID      0xFF

static i2c_master_bus_handle_t hr_bus = NULL;
static i2c_master_dev_handle_t hr_dev = NULL;
static bool hr_present = false;

static void hr_reset_detect(void);

#define HR_PRESENCE_THRESHOLD    10000
#define HR_PEAK_MIN_AC           150
#define HR_PEAK_MIN_INTERVAL_MS  300
#define HR_PEAK_MAX_INTERVAL_MS  2000
#define HR_INTERVAL_HISTORY      5

static int32_t  hr_dc;
static int64_t  hr_last_beat_us;
static int64_t  hr_peak_time_us;
static int32_t  hr_peak_ac;
static bool     hr_above;
static uint32_t hr_intervals[HR_INTERVAL_HISTORY];
static uint32_t hr_intervals_count;
static uint32_t hr_intervals_idx;
static uint32_t hr_bpm;

static esp_err_t hr_read(uint8_t reg, uint8_t *buf, size_t len)
{
    return i2c_master_transmit_receive(hr_dev, &reg, 1, buf, len, 200);
}

static esp_err_t hr_write(uint8_t reg, uint8_t val)
{
    uint8_t buf[2] = {reg, val};
    return i2c_master_transmit(hr_dev, buf, sizeof(buf), 200);
}

static bool hr_init(void)
{
    i2c_master_bus_config_t bus_cfg = {
        .i2c_port          = HR_I2C_PORT,
        .sda_io_num        = HR_I2C_SDA,
        .scl_io_num        = HR_I2C_SCL,
        .clk_source        = I2C_CLK_SRC_DEFAULT,
        .glitch_ignore_cnt = 7,
    };
    if (i2c_new_master_bus(&bus_cfg, &hr_bus) != ESP_OK) {
        ESP_LOGE(TAG, "i2c bus init failed");
        return false;
    }
    i2c_device_config_t dev_cfg = {
        .dev_addr_length = I2C_ADDR_BIT_LEN_7,
        .device_address  = MAX30102_ADDR,
        .scl_speed_hz    = HR_I2C_FREQ_HZ,
    };
    if (i2c_master_bus_add_device(hr_bus, &dev_cfg, &hr_dev) != ESP_OK) {
        ESP_LOGE(TAG, "i2c device add failed");
        return false;
    }
    ESP_LOGI(TAG, "I2C bus ready (SDA=GPIO%d SCL=GPIO%d) — sensor probed on demand",
             HR_I2C_SDA, HR_I2C_SCL);
    return true;
}

static bool hr_probe(void)
{
    uint8_t part_id = 0;
    return hr_read(MAX_REG_PART_ID, &part_id, 1) == ESP_OK
        && part_id == MAX30102_PART_ID;
}

static bool hr_configure(void)
{
    if (hr_write(MAX_REG_MODE, 0x40) != ESP_OK) return false;    // soft reset
    for (int i = 0; i < 20; i++) {
        uint8_t v = 0;
        vTaskDelay(pdMS_TO_TICKS(5));
        if (hr_read(MAX_REG_MODE, &v, 1) == ESP_OK && (v & 0x40) == 0) break;
    }
    if (hr_write(MAX_REG_FIFO_CONFIG, 0x1F) != ESP_OK) return false;
    if (hr_write(MAX_REG_SPO2_CONFIG,
                 (0x02 << 5) | (0x01 << 2) | 0x03) != ESP_OK) return false;
    if (hr_write(MAX_REG_LED1_PA, 0x24) != ESP_OK) return false;
    if (hr_write(MAX_REG_LED2_PA, 0x24) != ESP_OK) return false;
    return hr_write(MAX_REG_MODE, 0x80) == ESP_OK;               // remain in SHDN
}

static bool hr_wake(void)
{
    hr_reset_detect();
    hr_last_beat_us = 0;
    if (hr_write(MAX_REG_FIFO_WR_PTR, 0) != ESP_OK) return false;
    if (hr_write(MAX_REG_OVF_COUNTER, 0) != ESP_OK) return false;
    if (hr_write(MAX_REG_FIFO_RD_PTR, 0) != ESP_OK) return false;
    return hr_write(MAX_REG_MODE, 0x03) == ESP_OK;   // SHDN=0, SpO2 mode
}

static void hr_sleep(void)
{
    hr_write(MAX_REG_MODE, 0x80);
    hr_reset_detect();
    hr_last_beat_us = 0;
}

static void hr_sort(uint32_t *a, uint32_t n)
{
    for (uint32_t i = 1; i < n; i++) {
        uint32_t v = a[i];
        int j = (int)i - 1;
        while (j >= 0 && a[j] > v) { a[j+1] = a[j]; j--; }
        a[j+1] = v;
    }
}

static void hr_reset_detect(void)
{
    // hr_last_beat_us intentionally NOT reset (survives finger-off glitches).
    hr_dc = 0;
    hr_peak_time_us = 0;
    hr_peak_ac = 0;
    hr_above = false;
    hr_intervals_count = 0;
    hr_intervals_idx = 0;
    hr_bpm = 0;
    mfr_data[MFR_OFFSET_BPM] = 0;
}

static void hr_process_sample(uint32_t ir)
{
    int64_t now_us = esp_timer_get_time();

    if (ir < HR_PRESENCE_THRESHOLD) {
        if (hr_bpm != 0 || hr_dc != 0) {
            ESP_LOGI(TAG, "no finger");
            hr_reset_detect();
        }
        return;
    }

    if (hr_dc == 0) {
        hr_dc = (int32_t)ir;
        return;
    }

    hr_dc += ((int32_t)ir - hr_dc) / 64;

    int32_t ac = (int32_t)ir - hr_dc;

    if (!hr_above) {
        if (ac > HR_PEAK_MIN_AC) {
            hr_above = true;
            hr_peak_ac = ac;
            hr_peak_time_us = now_us;
        }
        return;
    }

    if (ac > hr_peak_ac) {
        hr_peak_ac = ac;
        hr_peak_time_us = now_us;
        return;
    }
    if (ac >= hr_peak_ac / 2) return;

    hr_above = false;

    if (hr_last_beat_us != 0) {
        uint32_t interval_ms = (uint32_t)((hr_peak_time_us - hr_last_beat_us) / 1000);
        if (interval_ms >= HR_PEAK_MIN_INTERVAL_MS
            && interval_ms <= HR_PEAK_MAX_INTERVAL_MS) {

            hr_intervals[hr_intervals_idx] = interval_ms;
            hr_intervals_idx = (hr_intervals_idx + 1) % HR_INTERVAL_HISTORY;
            if (hr_intervals_count < HR_INTERVAL_HISTORY) hr_intervals_count++;

            uint32_t sorted[HR_INTERVAL_HISTORY];
            memcpy(sorted, hr_intervals, sizeof(uint32_t) * hr_intervals_count);
            hr_sort(sorted, hr_intervals_count);
            uint32_t median = sorted[hr_intervals_count / 2];
            hr_bpm = 60000u / median;
            mfr_data[MFR_OFFSET_BPM] = (uint8_t)(hr_bpm > 254 ? 254 : hr_bpm);

            ESP_LOGI(TAG, "beat: interval=%4lu ms  BPM=%3lu",
                     (unsigned long)interval_ms, (unsigned long)hr_bpm);
        }
    }
    hr_last_beat_us = hr_peak_time_us;
}

static void hr_task(void *arg)
{
    while (1) {
        if (band_state != BAND_ACTIVE) {
            if (hr_present) {
                hr_sleep();
                hr_present = false;
                ESP_LOGI(TAG, "HR sensor OFF");
            }
            vTaskDelay(pdMS_TO_TICKS(500));
            continue;
        }

        if (!hr_present) {
            if (hr_probe() && hr_configure() && hr_wake()) {
                hr_present = true;
                ESP_LOGI(TAG, "HR sensor ON");
            } else {
                if (mfr_data[MFR_OFFSET_BPM] != MFR_BPM_MALFUNCTION) {
                    ESP_LOGW(TAG, "HR sensor not responding — broadcasting MALFUNCTION");
                }
                mfr_data[MFR_OFFSET_BPM] = MFR_BPM_MALFUNCTION;
                vTaskDelay(pdMS_TO_TICKS(1000));
                continue;
            }
        }

        vTaskDelay(pdMS_TO_TICKS(20));   // poll FIFO at ~50 Hz

        uint8_t wr = 0, rd = 0;
        if (hr_read(MAX_REG_FIFO_WR_PTR, &wr, 1) != ESP_OK
            || hr_read(MAX_REG_FIFO_RD_PTR, &rd, 1) != ESP_OK) {
            ESP_LOGW(TAG, "HR sensor I/O failure — re-probing");
            hr_reset_detect();
            mfr_data[MFR_OFFSET_BPM] = MFR_BPM_MALFUNCTION;
            hr_present = false;
            continue;
        }

        int avail = (int)((uint8_t)(wr - rd) & 0x1F);
        if (avail == 0) continue;

        uint8_t buf[6 * 32];
        size_t bytes = (size_t)avail * 6;
        if (bytes > sizeof(buf)) bytes = sizeof(buf);
        if (hr_read(MAX_REG_FIFO_DATA, buf, bytes) != ESP_OK) {
            ESP_LOGW(TAG, "HR sensor I/O failure — re-probing");
            hr_reset_detect();
            mfr_data[MFR_OFFSET_BPM] = MFR_BPM_MALFUNCTION;
            hr_present = false;
            continue;
        }

        for (size_t i = 0; i + 6 <= bytes; i += 6) {
            uint32_t ir = ((uint32_t)(buf[i+3] & 0x03) << 16)
                        | ((uint32_t) buf[i+4]        <<  8)
                        |             buf[i+5];
            hr_process_sample(ir);
        }
    }
}

// ---------------------------------------------------------------------------
//  GATT
// ---------------------------------------------------------------------------
static uint8_t  own_addr_type;
static uint16_t chr_val_handle;
static volatile uint16_t curr_conn_handle = BLE_HS_CONN_HANDLE_NONE;

static char     chr_value[20];
static uint16_t chr_value_len;

static int chr_access_cb(uint16_t conn_handle, uint16_t attr_handle,
                         struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    if (ctxt->op == BLE_GATT_ACCESS_OP_READ_CHR) {
        return os_mbuf_append(ctxt->om, chr_value, chr_value_len) == 0
               ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
    }
    return BLE_ATT_ERR_UNLIKELY;
}

static int cmd_access_cb(uint16_t conn_handle, uint16_t attr_handle,
                         struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    if (ctxt->op != BLE_GATT_ACCESS_OP_WRITE_CHR) {
        return BLE_ATT_ERR_UNLIKELY;
    }
    if (OS_MBUF_PKTLEN(ctxt->om) < 1) {
        return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
    }

    uint8_t cmd = 0;
    if (ble_hs_mbuf_to_flat(ctxt->om, &cmd, 1, NULL) != 0) {
        return BLE_ATT_ERR_UNLIKELY;
    }

    // mesh_task owns band_state — commands only raise request flags. The
    // CMD_INJECT SOS lockout is applied there too (quietly ignored in ACTIVE).
    switch (cmd) {
    case CMD_WAKE:    req_wake    = true; break;
    case CMD_STANDBY: req_standby = true; break;
    case CMD_INJECT:  req_inject  = true; break;
    case CMD_BLINK:   blink_until_ms = millis() + LED_BLINK_MS; break;
    default:
        ESP_LOGW(TAG, "unknown cmd 0x%02x", cmd);
        break;
    }
    return 0;
}

static int id_access_cb(uint16_t conn_handle, uint16_t attr_handle,
                        struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    if (ctxt->op == BLE_GATT_ACCESS_OP_READ_CHR) {
        // Identity is only released in ACTIVE — sealed otherwise.
        if (band_state != BAND_ACTIVE) {
            return BLE_ATT_ERR_READ_NOT_PERMITTED;
        }
        return os_mbuf_append(ctxt->om, identity_buf, identity_len) == 0
               ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
    }

    if (ctxt->op == BLE_GATT_ACCESS_OP_WRITE_CHR) {
        // SOS lockout: the wearer's data must not change underneath a rescue.
        if (band_state == BAND_ACTIVE || req_wake) {
            ESP_LOGW(TAG, "identity write refused: band is in SOS mode");
            return BLE_ATT_ERR_WRITE_NOT_PERMITTED;
        }

        uint16_t len = OS_MBUF_PKTLEN(ctxt->om);
        if (len > IDENTITY_MAX) {
            return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
        }
        char candidate[IDENTITY_MAX + 1];
        if (ble_hs_mbuf_to_flat(ctxt->om, candidate, len, NULL) != 0) {
            return BLE_ATT_ERR_UNLIKELY;
        }
        candidate[len] = '\0';
        // Do not acknowledge a volatile-only update: persistence is part of
        // the identity-write contract, and the old in-memory value must remain
        // authoritative if NVS fails.
        if (!identity_save_to_nvs(candidate)) {
            return BLE_ATT_ERR_INSUFFICIENT_RES;
        }
        memcpy(identity_buf, candidate, (size_t)len + 1);
        identity_len = len;
        mfr_data[MFR_OFFSET_IDENTITY_PRESENT] = (identity_len > 0) ? 1 : 0;
        // New identity content -> new mesh-fragment version (M6b), so a phone
        // holding half of the OLD identity discards those chunks.
        identity_ver   = (uint8_t)(identity_ver == 255 ? 1 : identity_ver + 1);
        ident_frag_idx = 0;
        if (identity_len == 0) {
            ESP_LOGI(TAG, "identity cleared");
        } else {
            ESP_LOGI(TAG, "identity written (%u B): %s",
                     (unsigned)identity_len, identity_buf);
        }

        // INJECT exists only to make this write fast — mesh_task drops the
        // band back to STANDBY (and republishes the id-present byte).
        id_written = true;
        return 0;
    }

    return BLE_ATT_ERR_UNLIKELY;
}

static const struct ble_gatt_svc_def gatt_svcs[] = {
    {
        .type = BLE_GATT_SVC_TYPE_PRIMARY,
        .uuid = &SVC_UUID.u,
        .characteristics = (struct ble_gatt_chr_def[]) {
            {
                .uuid       = &CHR_UUID.u,
                .access_cb  = chr_access_cb,
                .flags      = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY,
                .val_handle = &chr_val_handle,
            },
            {
                .uuid       = &CMD_UUID.u,
                .access_cb  = cmd_access_cb,
                .flags      = BLE_GATT_CHR_F_WRITE,
            },
            {
                .uuid       = &ID_UUID.u,
                .access_cb  = id_access_cb,
                .flags      = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_WRITE,
            },
            { 0 },
        },
    },
    { 0 },
};

// ---------------------------------------------------------------------------
//  GAP / advertising
//
//  The 19-byte mfr payload rides the PRIMARY advert (3 flags + 21 mfr = 24 B);
//  the 128-bit service UUID (Soteria's scan filter) + name move to the scan
//  response (18 + 13 = 31 B, zero headroom — the name must stay <= 11 chars).
// ---------------------------------------------------------------------------
#define ADV_ITVL_STANDBY_MIN 4800   // 3000 ms (0.625 ms units)
#define ADV_ITVL_STANDBY_MAX 5120   // 3200 ms
#define ADV_ITVL_FAST_MIN    160    // 100 ms
#define ADV_ITVL_FAST_MAX    240    // 150 ms

// TX power: +9 dBm in EVERY state (nRF52 policy back-port; was -12 dBm in
// STANDBY). Keeps a band discoverable through obstructions and removes the
// wake-time TX current spike. Battery cost is irrelevant on this test fleet.
#define TX_PWR_ALL ESP_PWR_LVL_P9

static int gap_event(struct ble_gap_event *event, void *arg);

// Build + (re)start advertising with an arbitrary mfr payload — the band's own
// beacon, a relayed packet, a BNDI fragment, or a BNDN table. No-op while a
// central is connected (the adv slot is consumed; gap_event restarts on
// disconnect).
static void start_adv_with(const uint8_t *mfr, uint8_t len)
{
    bool fast = (band_state != BAND_STANDBY);
    int rc;

    ble_gap_adv_stop();   // EALREADY when not advertising — fine

    struct ble_hs_adv_fields fields = {0};
    fields.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;
    fields.mfg_data = (uint8_t *)mfr;
    fields.mfg_data_len = len;
    rc = ble_gap_adv_set_fields(&fields);
    if (rc) { ESP_LOGE(TAG, "adv_set_fields rc=%d", rc); return; }

    struct ble_hs_adv_fields rsp = {0};
    if (!g_hide_uuid) {
        // Hidden-originator test mode omits the UUID so Soteria's filtered
        // scan can't see this node directly — only relayed copies reach it.
        rsp.uuids128 = (ble_uuid128_t *)&SVC_UUID;
        rsp.num_uuids128 = 1;
        rsp.uuids128_is_complete = 1;
    }
    rsp.name = (uint8_t *)device_name;
    rsp.name_len = strlen(device_name);
    rsp.name_is_complete = 1;
    rc = ble_gap_adv_rsp_set_fields(&rsp);
    if (rc) { ESP_LOGE(TAG, "adv_rsp_set_fields rc=%d", rc); return; }

    if (curr_conn_handle != BLE_HS_CONN_HANDLE_NONE) return;

    struct ble_gap_adv_params adv_params = {
        .conn_mode = BLE_GAP_CONN_MODE_UND,
        .disc_mode = BLE_GAP_DISC_MODE_GEN,
        .itvl_min  = fast ? ADV_ITVL_FAST_MIN : ADV_ITVL_STANDBY_MIN,
        .itvl_max  = fast ? ADV_ITVL_FAST_MAX : ADV_ITVL_STANDBY_MAX,
    };
    rc = ble_gap_adv_start(own_addr_type, NULL, BLE_HS_FOREVER,
                           &adv_params, gap_event, NULL);
    if (rc) ESP_LOGE(TAG, "adv_start rc=%d", rc);
}

static int gap_event(struct ble_gap_event *event, void *arg)
{
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (event->connect.status == 0) {
            curr_conn_handle = event->connect.conn_handle;
            ESP_LOGI(TAG, "central connected; conn_handle=%d", curr_conn_handle);
        } else {
            ESP_LOGW(TAG, "connect failed; status=%d", event->connect.status);
            start_adv_with(mfr_data, MFR_LEN);
        }
        return 0;

    case BLE_GAP_EVENT_DISCONNECT:
        ESP_LOGI(TAG, "central disconnected; reason=%d", event->disconnect.reason);
        curr_conn_handle = BLE_HS_CONN_HANDLE_NONE;
        start_adv_with(mfr_data, MFR_LEN);
        return 0;

    case BLE_GAP_EVENT_SUBSCRIBE:
        ESP_LOGI(TAG, "subscribe: handle=%d cur_notify=%d",
                 event->subscribe.attr_handle, event->subscribe.cur_notify);
        return 0;

    case BLE_GAP_EVENT_MTU:
        ESP_LOGI(TAG, "MTU update; conn=%d mtu=%d",
                 event->mtu.conn_handle, event->mtu.value);
        return 0;
    }
    return 0;
}

// ---------------------------------------------------------------------------
//  Mesh scan (observer role)
// ---------------------------------------------------------------------------
static bool scanning            = false;
static bool relaying            = false;
static uint32_t relay_until_ms    = 0;
static uint32_t last_seq_ms       = 0;
static uint32_t own_hold_until_ms = 0;

#define SCAN_RSSI_FLOOR   (-95)
#define SCAN_ITVL_STANDBY 3200   // 2000 ms between sniffs (0.625 ms units)
#define SCAN_WIN_STANDBY  256    // 160 ms window (~8% duty wake sniff)
#define SCAN_ITVL_ACTIVE  160    // 100 ms
#define SCAN_WIN_ACTIVE   80     // 50 ms (~50% duty relay scan)

// Extract the manufacturer-specific AD field (type 0xFF) from raw adv data.
static const uint8_t *adv_find_mfg(const uint8_t *d, uint8_t dlen, uint8_t *out_len)
{
    uint8_t i = 0;
    while (i + 1 < dlen) {
        uint8_t flen = d[i];
        if (flen == 0 || i + 1 + flen > dlen) break;
        if (d[i + 1] == 0xFF && flen >= 1) {
            *out_len = flen - 1;
            return &d[i + 2];
        }
        i += 1 + flen;
    }
    return NULL;
}

// Runs in the NimBLE host task. Keep it short: classify the packet, update
// the dedup cache / neighbour table, enqueue a relay. TX happens in mesh_task.
static void scan_ingest(const uint8_t *buf, uint8_t len, int rssi)
{
    // Life packet ("BAND"). The wake-flood only needs bytes 0..6, which a
    // legacy 12-byte pre-mesh payload also carries; the relay path needs 19.
    if (len >= MFR_LEN_LEGACY &&
        buf[0] == 0xFF && buf[1] == 0xFF &&
        buf[2] == 'B' && buf[3] == 'A' && buf[4] == 'N' && buf[5] == 'D') {

        uint8_t heard_state = buf[MFR_OFFSET_STATE];

        // WAKE FLOOD: a STANDBY band that hears ANY band in SOS joins the
        // rescue. A woken band stays woken -> no loop, no storm, no dedup.
        if (band_state == BAND_STANDBY) {
            if (heard_state == BAND_ACTIVE) {
                last_active_neighbour_ms = millis();
                if (!sos_reset_inhibit) {
                    ESP_LOGI(TAG, "[mesh] heard an SOS neighbour -> WAKING (wake-flood)");
                    req_wake = true;   // mesh_task owns band_state
                }
            }
            return;
        }

        if (band_state != BAND_ACTIVE) return;   // INJECT never relays

        // Only ACTIVE (SOS) packets are worth flooding.
        if (heard_state != BAND_ACTIVE) return;

        // Legacy pre-mesh ACTIVE packet: can wake us (above), nothing to relay.
        if (len < MFR_LEN) return;

        const uint8_t *orig = &buf[MFR_OFFSET_ORIG];
        uint8_t  boot = buf[MFR_OFFSET_BOOT];
        uint16_t seq  = (uint16_t)buf[MFR_OFFSET_SEQ] |
                        ((uint16_t)buf[MFR_OFFSET_SEQ + 1] << 8);
        uint8_t  hops = buf[MFR_OFFSET_HOPS];

        bool is_own = (orig[0] == my_id[0] && orig[1] == my_id[1] && orig[2] == my_id[2]);
        if (is_own) {
            if (hops > 0)
                MLOGF("[mesh] RX own relayed back seq=%u h=%u -> drop", seq, hops);
            return;
        }

        // Mesh map (M7): hop-0 = a direct radio link — feed the RSSI EMA.
        // Before the dedup check on purpose (every adv event is a sample).
        if (hops == 0) nbr_note(orig, rssi);

        if (seen_contains(orig, boot, seq)) return;
        seen_add(orig, boot, seq);
        MLOGF("[mesh] RX new %02X%02X%02X seq=%u h=%u rssi=%d",
              orig[0], orig[1], orig[2], seq, hops, rssi);

        if (hops < MESH_TTL_MAX) {
            uint8_t copy[MFR_LEN];
            memcpy(copy, buf, MFR_LEN);
            copy[MFR_OFFSET_HOPS] = hops + 1;
            relay_enqueue(copy, MFR_LEN);
        }
    }
    // IDENTITY FRAGMENT ("BNDI", M6b) — relayed like a life packet.
    else if (len >= IDF_HDR_LEN + 1 && len <= IDF_MFR_MAX &&
             buf[0] == 0xFF && buf[1] == 0xFF &&
             buf[2] == 'B' && buf[3] == 'N' && buf[4] == 'D' && buf[5] == 'I') {
        if (band_state == BAND_ACTIVE && !g_hide_uuid) {
            const uint8_t *orig = &buf[IDF_OFFSET_ORIG];
            bool is_own = (orig[0] == my_id[0] && orig[1] == my_id[1] &&
                           orig[2] == my_id[2]);
            if (!is_own) {
                // Dedup key: (ver,idx) behind marker nibble 0xF — the 30 s
                // expiry is what lets fragments re-relay for late arrivals.
                uint16_t key = 0xF000 | ((uint16_t)buf[IDF_OFFSET_VER] << 4)
                                      | (buf[IDF_OFFSET_FRAG] & 0x0F);
                uint8_t boot = buf[IDF_OFFSET_BOOT];
                uint8_t hops = buf[IDF_OFFSET_HOPS];
                if (!seen_contains(orig, boot, key)) {
                    seen_add(orig, boot, key);
                    if (hops < MESH_TTL_MAX) {
                        uint8_t copy[IDF_MFR_MAX];
                        memcpy(copy, buf, len);
                        copy[IDF_OFFSET_HOPS] = hops + 1;
                        relay_enqueue(copy, len);
                    }
                }
            }
        }
    }
    // NEIGHBOUR TABLE ("BNDN", M7) — relayed like everything else.
    else if (len >= NBN_HDR_LEN + 4 && len <= NBN_MFR_MAX &&
             buf[0] == 0xFF && buf[1] == 0xFF &&
             buf[2] == 'B' && buf[3] == 'N' && buf[4] == 'D' && buf[5] == 'N') {
        if (band_state == BAND_ACTIVE && !g_hide_uuid) {
            const uint8_t *orig = &buf[NBN_OFFSET_ORIG];
            bool is_own = (orig[0] == my_id[0] && orig[1] == my_id[1] &&
                           orig[2] == my_id[2]);
            if (!is_own) {
                uint16_t key  = 0xE000 | buf[NBN_OFFSET_SEQ];   // marker nibble 0xE
                uint8_t  boot = buf[NBN_OFFSET_BOOT];
                uint8_t  hops = buf[NBN_OFFSET_HOPS];
                if (!seen_contains(orig, boot, key)) {
                    seen_add(orig, boot, key);
                    if (hops < MESH_TTL_MAX) {
                        uint8_t copy[NBN_MFR_MAX];
                        memcpy(copy, buf, len);
                        copy[NBN_OFFSET_HOPS] = hops + 1;
                        relay_enqueue(copy, len);
                    }
                }
            }
        }
    }
}

static int disc_gap_event(struct ble_gap_event *event, void *arg)
{
    switch (event->type) {
    case BLE_GAP_EVENT_DISC: {
        if (event->disc.rssi < SCAN_RSSI_FLOOR) return 0;
        uint8_t mlen = 0;
        const uint8_t *mfg = adv_find_mfg(event->disc.data,
                                          event->disc.length_data, &mlen);
        if (mfg) scan_ingest(mfg, mlen, event->disc.rssi);
        return 0;
    }
    case BLE_GAP_EVENT_DISC_COMPLETE:
        // We scan with BLE_HS_FOREVER; if discovery ends anyway (host reset,
        // cancel race), mesh_task notices `scanning` is stale via adv_dirty
        // paths — just log it.
        ESP_LOGW(TAG, "discovery ended (reason=%d)", event->disc_complete.reason);
        scanning = false;
        return 0;
    }
    return 0;
}

// Stop + (re)start the scanner with the current state's duty. STANDBY = low
// -duty wake sniff, ACTIVE = full-duty relay scan, INJECT/hidden = no scan.
static void scan_apply(void)
{
    ble_gap_disc_cancel();   // EALREADY when not scanning — fine
    scanning = false;

    if (g_hide_uuid || band_state == BAND_INJECT) return;

    struct ble_gap_disc_params params = {0};
    params.passive           = 1;
    params.filter_duplicates = 0;   // payload bytes change; need every packet
    if (band_state == BAND_ACTIVE) {
        params.itvl   = SCAN_ITVL_ACTIVE;
        params.window = SCAN_WIN_ACTIVE;
    } else {
        params.itvl   = SCAN_ITVL_STANDBY;
        params.window = SCAN_WIN_STANDBY;
    }
    int rc = ble_gap_disc(own_addr_type, BLE_HS_FOREVER, &params,
                          disc_gap_event, NULL);
    if (rc == 0) scanning = true;
    else ESP_LOGE(TAG, "ble_gap_disc rc=%d", rc);
}

// ---------------------------------------------------------------------------
//  State application (mesh_task context only)
// ---------------------------------------------------------------------------
static void apply_state(void)
{
    applied_state = band_state;

    if (band_state == BAND_ACTIVE) {
        sos_reset_inhibit = false;
        sos_block_save_to_nvs(false);
        sos_save_to_nvs(true);
    } else if (band_state == BAND_STANDBY) {
        sos_save_to_nvs(false);
    }

    mfr_data[MFR_OFFSET_STATE] = (uint8_t)band_state;
    mfr_data[MFR_OFFSET_HOPS]  = 0;               // own beacon is always hop 0
    if (band_state != BAND_ACTIVE) {
        mfr_data[MFR_OFFSET_BPM]      = 0;
        mfr_data[MFR_OFFSET_BEAT_AGE] = MFR_BEAT_AGE_NONE;
    }
    esp_ble_tx_power_set(ESP_BLE_PWR_TYPE_DEFAULT, TX_PWR_ALL);
    esp_ble_tx_power_set(ESP_BLE_PWR_TYPE_ADV, TX_PWR_ALL);
    if (band_state == BAND_INJECT) inject_entered_ms = millis();

    relaying = false;
    relayq_flush();   // relays from a previous state are stale by definition
    nbr_clear();      // neighbour links from a previous ACTIVE period too
    start_adv_with(mfr_data, MFR_LEN);
    scan_apply();

    ESP_LOGI(TAG, "-> %s%s",
             band_state == BAND_STANDBY ? "STANDBY" :
             band_state == BAND_ACTIVE  ? "ACTIVE"  : "INJECT",
             g_hide_uuid ? " (HIDDEN ORIGINATOR)" : "");
}

// ---------------------------------------------------------------------------
//  LED state machine (non-blocking, mesh_task context)
// ---------------------------------------------------------------------------
static void led_update(void)
{
    uint32_t now = millis();

    // Find-me blink window. Never cleared here (racing a fresh CMD_BLINK
    // would swallow the ping) — a past deadline just falls through.
    uint32_t blink_deadline = blink_until_ms;   // single volatile read
    if (blink_deadline && (int32_t)(blink_deadline - now) > 0) {
        bool on = ((now / LED_BLINK_HALF_MS) & 1) == 0;
        led_apply(on ? 255 : 0);
        return;
    }

    switch (band_state) {
        case BAND_STANDBY: led_apply(0); break;
        case BAND_ACTIVE:  led_apply(LED_DIM_LEVEL); break;
        case BAND_INJECT: {
            bool on = ((now / LED_STROBE_HALF_MS) & 1) == 0;
            led_apply(on ? 255 : 0);
            break;
        }
    }
}

// ---------------------------------------------------------------------------
//  Periodic tick — counter + beat age + GATT notify (1 s / 10 s in STANDBY)
// ---------------------------------------------------------------------------
static uint32_t last_tick_ms = 0;
static uint32_t counter32    = 0;

static void tick(void)
{
    uint32_t now = millis();
    uint32_t interval = (band_state == BAND_STANDBY) ? 10000 : 1000;
    if (now - last_tick_ms < interval) return;
    last_tick_ms = now;

    mfr_data[MFR_OFFSET_COUNTER]++;
    counter32++;

    // Seconds since the last detected heartbeat; 0xFF = none this session.
    if (hr_last_beat_us == 0) {
        mfr_data[MFR_OFFSET_BEAT_AGE] = MFR_BEAT_AGE_NONE;
    } else {
        int64_t age_us = esp_timer_get_time() - hr_last_beat_us;
        uint64_t age_s = age_us > 0 ? (uint64_t)age_us / 1000000ULL : 0;
        mfr_data[MFR_OFFSET_BEAT_AGE] = (age_s > 254) ? 254 : (uint8_t)age_s;
    }
    // The updated bytes reach the air via the own-beacon slot (ACTIVE) or the
    // next state republish — never by restarting adv here (see the STANDBY
    // adv-race note in CLAUDE.md).

    chr_value_len = (uint16_t)snprintf(chr_value, sizeof(chr_value),
                                       "#%lu", (unsigned long)counter32);

    if (curr_conn_handle != BLE_HS_CONN_HANDLE_NONE) {
        struct os_mbuf *om = ble_hs_mbuf_from_flat(chr_value, chr_value_len);
        if (om) {
            int rc = ble_gatts_notify_custom(curr_conn_handle, chr_val_handle, om);
            if (rc) ESP_LOGW(TAG, "notify rc=%d", rc);
        }
    }
}

// ---------------------------------------------------------------------------
//  Serial control / status (USB Serial/JTAG RX FIFO, no driver)
// ---------------------------------------------------------------------------
static void print_status(void)
{
    printf("[status] %s state=%s%s id=%02X%02X%02X boot=%u seq=%u identity=%s(v%u) hr=%s bpm=%u scanning=%d\n",
           device_name,
           band_state == BAND_STANDBY ? "STANDBY" :
           band_state == BAND_ACTIVE  ? "ACTIVE"  : "INJECT",
           g_hide_uuid ? " (HIDDEN ORIGINATOR)" : "",
           my_id[0], my_id[1], my_id[2], boot_id, own_seq,
           identity_len ? "present" : "empty", identity_ver,
           hr_present ? "on" : "off", mfr_data[MFR_OFFSET_BPM], scanning);
}

static void handle_serial(void)
{
    while (usb_serial_jtag_ll_rxfifo_data_available()) {
        uint8_t c = 0;
        if (usb_serial_jtag_ll_read_rxfifo(&c, 1) != 1) break;
        switch (c) {
            case 'w': g_hide_uuid = false; req_wake = true; break;
            case 'o': g_hide_uuid = true;  req_wake = true; break;
            case 's': g_hide_uuid = false; req_standby = true; break;
            case 'b': blink_until_ms = millis() + LED_BLINK_MS; break;
            case 'i': if (band_state != BAND_ACTIVE) { band_state = BAND_INJECT; g_hide_uuid = false; adv_dirty = true; } break;
            case '?': print_status(); break;
            default:  break;   // ignore newlines etc.
        }
    }
}

// ---------------------------------------------------------------------------
//  Mesh task — the nRF52 loop(), verbatim in structure
// ---------------------------------------------------------------------------
static void mesh_task(void *arg)
{
    while (1) {
        handle_serial();

        // Apply pending requests. mesh_task is the SOLE writer of band_state.
        // Order: standby first, then wake (an SOS wins over a stale standby),
        // inject last and only when not ACTIVE (SOS lockout).
        if (req_standby) {
            req_standby = false;
            if (band_state == BAND_ACTIVE) {
                sos_reset_inhibit = true;
                last_active_neighbour_ms = millis();
                sos_block_save_to_nvs(true);
            }
            band_state = BAND_STANDBY;
        }
        if (req_wake) {
            // Publish the in-RAM lock first: a concurrent GATT identity write
            // must observe ACTIVE before any slower persistence work begins.
            band_state = BAND_ACTIVE;
            req_wake = false;
            sos_reset_inhibit = false;
            sos_block_save_to_nvs(false);
        }
        if (req_inject)  { req_inject  = false; if (band_state != BAND_ACTIVE) band_state = BAND_INJECT; }

        if (band_state == BAND_STANDBY && sos_reset_inhibit &&
            (millis() - last_active_neighbour_ms) >= SOS_REARM_QUIET_MS) {
            sos_reset_inhibit = false;
            sos_block_save_to_nvs(false);
            ESP_LOGI(TAG, "SOS reset inhibit cleared after a quiet minute");
        }

        // A transient flash failure must not silently make SOS volatile.
        // These helpers write only while RAM and NVS disagree, so the retry
        // adds no steady-state wear.
        uint32_t persist_now = millis();
        if ((persist_now - last_persist_retry_ms) >= PERSIST_RETRY_MS) {
            last_persist_retry_ms = persist_now;
            sos_save_to_nvs(band_state == BAND_ACTIVE);
            sos_block_save_to_nvs(sos_reset_inhibit);
        }

        // Identity write landed (GATT callback already persisted it): finish
        // the INJECT -> STANDBY transition + republish the id-present byte.
        if (id_written) {
            id_written = false;
            if (band_state == BAND_INJECT) band_state = BAND_STANDBY;
            adv_dirty = true;
        }

        if (band_state != applied_state || adv_dirty) {
            adv_dirty = false;
            apply_state();
        }

        if (band_state == BAND_INJECT &&
            (millis() - inject_entered_ms) > INJECT_TIMEOUT_MS) {
            ESP_LOGI(TAG, "INJECT idle timeout — returning to STANDBY");
            band_state = BAND_STANDBY;
        }

        // Mesh airtime scheduling (ACTIVE only; never while a phone is
        // connected — don't swap the advert under a GATT session).
        if (band_state == BAND_ACTIVE && curr_conn_handle == BLE_HS_CONN_HANDLE_NONE) {
            uint32_t now = millis();
            bool relay_role = !g_hide_uuid;

            // End an in-flight train -> restore the own beacon with a hold.
            if (relaying && (int32_t)(now - relay_until_ms) >= 0) {
                relaying = false;
                own_hold_until_ms = now + OWN_HOLD_MS;
                start_adv_with(mfr_data, MFR_LEN);
            }

            if (!relaying) {
                // Own-beacon fairness: one guaranteed hop-0 slot per second,
                // else a relay-busy band starves its own visibility.
                bool own_due  = (now - last_seq_ms) >= OWN_SEQ_PERIOD_MS;
                bool own_hold = (int32_t)(now - own_hold_until_ms) < 0;
                // Starvation guarantee for the two lowest-priority emissions:
                // a well-connected mid-mesh band receives relayable packets
                // faster (~1/s per ACTIVE neighbour) than 400 ms trains drain
                // them, so its relay queue never empties — and the "queue
                // empty" gaps that BNDI/BNDN normally ride never happen.
                // Radio-verified 2026-07-13: in a 4-band SOS both mid-mesh
                // bands aired ZERO BNDN/BNDI for a full minute (the mesh map
                // degraded to a star; identity stopped travelling). Past these
                // deadlines BNDI/BNDN preempt the relay pick, exactly like
                // own_due does for the life beacon; worst-case cost under
                // saturation is 2×250 ms of relay airtime per 5 s.
                bool ident_due = identity_len &&
                                 (now - last_ident_ms) >= IDENT_GUARANTEE_MS;
                bool nbr_due   = (now - last_nbr_ms) >= NBR_GUARANTEE_MS;
                int  idx       = (relay_role && !own_due && !own_hold &&
                                  !ident_due && !nbr_due) ? next_ready_relay(now) : -1;
                if (idx >= 0) {
                    __atomic_thread_fence(__ATOMIC_SEQ_CST);   // pair with relay_enqueue
                    relaying       = true;
                    relay_until_ms = now + RELAY_TRAIN_MS;
                    start_adv_with(relayq[idx].mfr, relayq[idx].len);
                    relayq[idx].used = false;
                } else if (own_due) {
                    // Fresh own life packet (new seq) — neighbours always have
                    // something new to flood; the phone keeps seeing us.
                    last_seq_ms = now;
                    own_hold_until_ms = now + OWN_HOLD_MS;
                    own_seq++;
                    mfr_data[MFR_OFFSET_SEQ]     = own_seq & 0xFF;
                    mfr_data[MFR_OFFSET_SEQ + 1] = (own_seq >> 8) & 0xFF;
                    mfr_data[MFR_OFFSET_HOPS]    = 0;
                    start_adv_with(mfr_data, MFR_LEN);
                } else if (!own_hold && identity_len &&
                           (now - last_ident_ms) >= IDENT_FRAG_PERIOD_MS) {
                    // M6b: air the next identity fragment as a short train.
                    // Low priority — relays win the slot until the
                    // IDENT_GUARANTEE_MS deadline (ident_due above) forces a
                    // turn; static data can wait, but not forever.
                    last_ident_ms = now;
                    uint8_t total = ident_total_frags();
                    if (ident_frag_idx >= total) ident_frag_idx = 0;
                    uint8_t frag[IDF_MFR_MAX];
                    uint8_t flen = ident_build_frag(ident_frag_idx, frag);
                    ident_frag_idx = (uint8_t)((ident_frag_idx + 1) % total);
                    relaying       = true;
                    relay_until_ms = now + IDENT_TRAIN_MS;
                    start_adv_with(frag, flen);
                } else if (!own_hold && (now - last_nbr_ms) >= NBR_PERIOD_MS) {
                    // M7: air the neighbour table. Lowest priority of all,
                    // but NBR_GUARANTEE_MS (nbr_due above) caps how long
                    // relays can starve it. The timer resets even when the
                    // table is empty (plen==0), so an empty table can't wedge
                    // nbr_due permanently true and block relaying.
                    last_nbr_ms = now;
                    uint8_t pkt[NBN_MFR_MAX];
                    uint8_t plen = nbr_build_pkt(pkt);
                    if (plen) {
                        relaying       = true;
                        relay_until_ms = now + NBR_TRAIN_MS;
                        start_adv_with(pkt, plen);
                    }
                }
            }
        }

        tick();
        led_update();

        // 5 ms where latency matters (ACTIVE/INJECT trains, strobe, blink);
        // relaxed 50 ms in idle STANDBY (wake-flood req_wake is caught on the
        // next pass — noise against the ~2 s sniff cadence).
        bool blinking = blink_until_ms && (int32_t)(blink_until_ms - millis()) > 0;
        vTaskDelay(pdMS_TO_TICKS((band_state == BAND_STANDBY && !blinking) ? 50 : 5));
    }
}

// ---------------------------------------------------------------------------
//  Host wiring
// ---------------------------------------------------------------------------
static void on_sync(void)
{
    int rc = ble_hs_id_infer_auto(0, &own_addr_type);
    if (rc) { ESP_LOGE(TAG, "infer_auto rc=%d", rc); return; }

    uint8_t addr[6];
    ble_hs_id_copy_addr(own_addr_type, addr, NULL);
    ESP_LOGI(TAG, "device address %02x:%02x:%02x:%02x:%02x:%02x",
             addr[5], addr[4], addr[3], addr[2], addr[1], addr[0]);

    // Boot into the persisted state via mesh_task's forced first apply_state()
    // (applied_state starts at 0xFF). A saved SOS therefore survives reboot.
    xTaskCreate(mesh_task, "mesh", 4096, NULL, 5, NULL);

    ESP_LOGI(TAG, "mesh port up: %s (identity %s)", device_name,
             identity_len ? "present" : "empty");
    ESP_LOGI(TAG, "keys: w=wake(SOS) s=standby b=blink i=inject o=hidden-originator ?=status");
}

static void on_reset(int reason)
{
    ESP_LOGE(TAG, "BLE host reset; reason=%d", reason);
}

static void host_task(void *param)
{
    ESP_LOGI(TAG, "BLE Host Task Started");
    nimble_port_run();
    nimble_port_freertos_deinit();
}

void app_main(void)
{
    // ESP32-C3 USB Serial/JTAG re-enumerates after every reset; logs written
    // in the first ~2 s are lost before the host monitor reattaches.
    vTaskDelay(pdMS_TO_TICKS(3000));

    uint8_t mac[6] = {0};
    esp_err_t err = esp_read_mac(mac, ESP_MAC_BT);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "esp_read_mac rc=%d, using fallback id", err);
    }
    snprintf(device_name, sizeof(device_name),
             "SOTE-%02X%02X%02X", mac[3], mac[4], mac[5]);
    ESP_LOGI(TAG, "device name: %s", device_name);

    my_id[0] = mac[3]; my_id[1] = mac[4]; my_id[2] = mac[5];   // == name suffix
    boot_id  = (uint8_t)(esp_random() % 255) + 1;              // 1..255
    // Battery placeholder (no ADC divider yet): a per-boot random 20..100 so a
    // test fleet doesn't show a wall of identical 54s; exercises the app's
    // green/yellow thresholds without ever faking the <20 % red alarm.
    mfr_data[MFR_OFFSET_BATTERY]  = (uint8_t)(20 + (esp_random() % 81));
    mfr_data[MFR_OFFSET_ORIG + 0] = my_id[0];
    mfr_data[MFR_OFFSET_ORIG + 1] = my_id[1];
    mfr_data[MFR_OFFSET_ORIG + 2] = my_id[2];
    mfr_data[MFR_OFFSET_BOOT]     = boot_id;

#if BAND_LIGHT_SLEEP
    // Light-sleep config (see the pre-mesh build for the full rationale).
    // NOTE: with the mesh's continuous scan duty this saves little, and the
    // light-sleep build stopped advertising when the USB port closed — the
    // test fleet flashes with BAND_LIGHT_SLEEP=0.
    const esp_pm_config_t pm_cfg = {
        .max_freq_mhz       = 160,
        .min_freq_mhz       = 10,
        .light_sleep_enable = true,
    };
    esp_err_t pm_rc = esp_pm_configure(&pm_cfg);
    if (pm_rc != ESP_OK) {
        ESP_LOGW(TAG, "esp_pm_configure rc=%d — running without light sleep", pm_rc);
    } else {
        ESP_LOGI(TAG, "light sleep enabled (10..160 MHz DFS)");
    }
#else
    ESP_LOGI(TAG, "light sleep DISABLED at build time (BAND_LIGHT_SLEEP=0)");
#endif

    led_init();
    if (hr_init()) {
        xTaskCreate(hr_task, "hr", 4096, NULL, 4, NULL);
    }

    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES || ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_ERROR_CHECK(nvs_flash_erase());
        ret = nvs_flash_init();
    }
    ESP_ERROR_CHECK(ret);

    // Load any injected identity before GATT registration, so the first read
    // after reboot returns the persisted value.
    identity_load_from_nvs();
    sos_load_from_nvs();

    chr_value_len = (uint16_t)snprintf(chr_value, sizeof(chr_value), "#0");

    ESP_ERROR_CHECK(nimble_port_init());

    ble_hs_cfg.reset_cb = on_reset;
    ble_hs_cfg.sync_cb  = on_sync;
    ble_hs_cfg.store_status_cb = ble_store_util_status_rr;

    // Standard GAP + GATT services; the latter publishes Service-Changed,
    // which nudges iOS to refresh a stale GATT cache (see CLAUDE.md gotcha).
    ble_svc_gap_init();
    ble_svc_gatt_init();

    int rc = ble_gatts_count_cfg(gatt_svcs);
    if (rc) { ESP_LOGE(TAG, "gatts_count_cfg rc=%d", rc); return; }
    rc = ble_gatts_add_svcs(gatt_svcs);
    if (rc) { ESP_LOGE(TAG, "gatts_add_svcs rc=%d", rc); return; }
    rc = ble_svc_gap_device_name_set(device_name);
    if (rc) { ESP_LOGE(TAG, "device_name_set rc=%d", rc); return; }

    nimble_port_freertos_init(host_task);
}
