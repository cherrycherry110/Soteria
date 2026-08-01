// ============================================================================
//  band_nrf52 — Milestone 6: self-propagating SOS mesh
// ----------------------------------------------------------------------------
//  nRF52840 firmware using the Adafruit Bluefruit BLE stack, with a
//  bracelet-to-bracelet mesh that both SPREADS the SOS outward and RELAYS
//  vitals back.
//
//  THE BIG PICTURE (what this firmware does end-to-end):
//    1. STANDBY: ultra-low-power, high-TX beacon. The phone sees each band
//       only DIRECTLY. A band also does a tiny low-duty "wake sniff".
//    2. The rescuer hits SOS -> the phone wakes the bands in DIRECT range
//       (CMD_WAKE over GATT).
//    3. WAKE FLOOD: each woken band advertises state=ACTIVE; a sleeping
//       neighbour's wake-sniff hears that and wakes itself, then does the
//       same for ITS neighbours -> the SOS ripples across the whole building.
//    4. RELAY: every awake band floods every other band's life packet onward,
//       bumping a hop counter each hop, until it reaches the phone.
//    5. The phone shows the hop count per band -> roughly how far/buried the
//       wearer is.
//
//  Earlier milestones (all still present):
//    M1  BLE beacon — name + mfr payload + service UUID.
//    M2  GATT contract (3 chars) + STANDBY/ACTIVE/INJECT state machine +
//        per-state adv interval/TX/LED + 5-min INJECT timeout.
//    M3  MAX30102 heart-rate sensor — shared I²C @ 400 kHz, SpO2 mode
//        100 Hz/18-bit, FIFO drained from loop(). Beat detection = SparkFun MAX3010x "PBA"
//        (adaptive DC estimator + FIR low-pass + zero-crossing + amplitude
//        gate) with our median-of-5 interval smoothing on top. ACTIVE opens a
//        bounded window once per minute and shuts the sensor down between
//        readings; hot-pluggable, BPM byte 0xFF = malfunction.
//    M4  identity persistence (InternalFS/LittleFS) + per-state gating —
//        the Soteria Inject fully works (inject / clear / Open vs Injected).
//    M6b IDENTITY OVER MESH — in ACTIVE, a band with a stored identity also
//        broadcasts it as "BNDI" fragment adverts (13-byte header + ≤13-byte
//        chunk, ≤15 fragments for the 192-byte identity). ACTIVE neighbours
//        relay the fragments exactly like life packets (dedup + TTL + backoff),
//        and Soteria reassembles them — so the rescuer sees WHO is buried
//        even for bands reachable only through relays. Privacy: the identity
//        leaves the band ONLY in SOS, the same policy as the GATT read — but
//        note that unlike a GATT read, a broadcast is readable by ANY BLE
//        listener in range while the SOS is running.
//    M7  MESH NEIGHBOUR REPORTS — every ACTIVE band tracks which bands it hears DIRECTLY
//        (hop-0, smoothed RSSI) and broadcasts the table as "BNDN" adverts
//        (relayed like everything else). Soteria assembles the pairwise
//        link graph for reports and rough mesh-assisted survey placement.
//
//  MECHANISM DETAIL:
//    - The mfr payload is 23 bytes. Bytes 0..11 are the legacy layout (so the
//      iOS apps still parse vitals); bytes 12..18 are the mesh routing header:
//        [12..14] originator id  (3 bytes — last 3 BLE-MAC bytes, == name suffix)
//        [15]     boot id        (random per power-cycle; survives seq resets)
//        [16..17] sequence no.   (uint16 LE — bumped per fresh life packet)
//        [18]     hops           (0 = originator, +1 each relay)
//        [19..22] full seconds since the last completed HR measurement (uint32 LE)
//    - WAKE FLOOD: the wake spreads via the STATE byte itself — a STANDBY band
//      whose wake-sniff hears any packet with state==ACTIVE promotes itself to
//      ACTIVE. A woken band stays woken, so the flood can't loop or storm; no
//      separate wake packet or dedup is needed. ACTIVE is persisted across
//      reboot; Soteria Inject's confirmed RESET sends CMD_STANDBY to clear it.
//    - VITALS RELAY (ACTIVE only): a band floods every other band's life packet
//      onward — dropping its own (loop prevention), dropping already-seen
//      (orig,boot,seq) via a dedup cache (dedup + loop prevention), dropping at
//      TTL, else re-advertising with hops+1 after a short random backoff.
//    - Two scan duties: a low-duty WAKE SNIFF in STANDBY (just enough to catch
//      an SOS neighbour) and a full-duty relay scan in ACTIVE. TX is +8 dBm in
//      every state for range. True low-power standby needs M5 light-sleep.
//
//    SERIAL TEST KEYS (type into `pio device monitor`):
//        w = wake into SOS (ACTIVE) — same as the phone's SOS button; the woken
//            band then wake-floods its neighbours automatically.
//        s = standby   b = find-me blink   i = inject   ? = status
//        o = hidden originator (test: emits only, NO service UUID, no scan/relay
//            — the phone can't see it directly, so it forces a clean multi-hop
//            topology victim('o') -> awake neighbour -> phone for the hop demo).
//    To watch the flood: wake ONE band ('w' or the phone's SOS); nearby STANDBY
//    boards should light up (ACTIVE LED) within ~2 s as the wake ripples out.
//    Reset a band with the confirmed RESET action in Soteria Inject.
//
//  NOT yet ported:
//    M5  power: light sleep (the real standby-µA win) and measured duty tuning.
//        Note the Adafruit core's FreeRTOS tickless idle already gates the CPU
//        during delay() via sd_app_evt_wait(); the remaining M5 work is scan/
//        adv duty tuning and bench measurement, not a new sleep mechanism.
// ============================================================================

#include <Arduino.h>
#include <Wire.h>
#include <HardwarePWM.h>
#include <heartRate.h>   // SparkFun MAX3010x PBA beat detector (see hr_process_sample)
#include <bluefruit.h>
#include <Adafruit_LittleFS.h>
#include <InternalFileSystem.h>
#include "HRM-FindMeWindow.h"
#include "HRM-HeartMeasurementClock.h"
#include "HRM-HeartMeasurementSchedule.h"
#include "HRM-TestToneWindow.h"
#include "HRM-heart-sensor-health.h"
#include "HRM-LowBatteryWarning.h"
#include "HRM-max17048.h"
#include "HRM-twim-timeout.h"
using namespace Adafruit_LittleFS_Namespace;

// ---- Mesh logging ------------------------------------------------------------
// scan_cb runs in the BLE task at up to ~50% scan duty and would otherwise
// Serial.printf on EVERY received advert (the dup-drop path is the common case
// in a flood). Those are blocking USB-CDC writes: in a dense fleet they steal
// time from relaying, and if no monitor is draining the port the TX buffer fills
// and printf stalls the BLE task outright. So the per-received-packet chatter is
// gated behind this compile-time flag (default OFF). Low-rate TX/transition logs
// stay on. Build with `-D MESH_LOG=1` to get the per-RX logs back for bench
// debugging.
#ifndef MESH_LOG
#define MESH_LOG 0
#endif
#if MESH_LOG
#define MLOGF(...)  Serial.printf(__VA_ARGS__)
#define MLOGLN(s)   Serial.println(s)
#else
#define MLOGF(...)  do {} while (0)
#define MLOGLN(s)   do {} while (0)
#endif

// MAX30102 diagnostics can recur under contact/bus faults, and a connected USB
// host that stops draining CDC can leave Serial.write() yielding forever once
// its FIFO fills. Keep loop-path HR writes out of production; enable them only
// for an actively monitored bench session.
#ifndef HR_LOG
#define HR_LOG 0
#endif
#if HR_LOG
#define HLOGF(...)  Serial.printf(__VA_ARGS__)
#define HLOGLN(s)   Serial.println(s)
#else
#define HLOGF(...)  do {} while (0)
#define HLOGLN(s)   do {} while (0)
#endif

// MAX17048 failures can also recur indefinitely. Keep autonomous gauge logs
// out of production for the same USB-CDC backpressure reason; `?` status output
// remains available on demand. Enable only for an actively drained bench log.
#ifndef BATTERY_LOG
#define BATTERY_LOG 0
#endif
#if BATTERY_LOG
#define BLOGF(...)  Serial.printf(__VA_ARGS__)
#define BLOGLN(s)   Serial.println(s)
#else
#define BLOGF(...)  do {} while (0)
#define BLOGLN(s)   do {} while (0)
#endif

// ---- Feedback actuator -------------------------------------------------------
// Development board: onboard LED0 = nRF P0.15, Arduino D24, active-HIGH.
// Audible builds name the actuator mode separately from its framework pin.
// BOARD_SOTERIA_A maps the Rev-A passive BUZZ net (P0.13) to D25. The AYWHP
// active-buzzer prototype uses exposed pad 022 (P0.22), which maps to D30 under
// the Feather nRF52840 variant. Both modes drive only a transistor gate; the
// actuator has a separate load path.
#if defined(BOARD_SOTERIA_A) && !defined(BAND_PIEZO_PIN)
#define BAND_PIEZO_PIN 25
#endif

#if defined(BAND_PIEZO_PIN) && defined(BAND_ACTIVE_BUZZER_PIN)
#error "Select exactly one audible feedback mode"
#endif

#define LED_PIN            24    // nRF P0.15 on the development board
#define LED_DIM_LEVEL      10    // ACTIVE steady dim: ~4% on-intensity (of 255)
#define LED_STROBE_HALF_MS 50    // INJECT strobe/chirp: 10 Hz

#if defined(BAND_PIEZO_PIN)
#define FEEDBACK_PIN BAND_PIEZO_PIN
#define FEEDBACK_MODE "passive-piezo-pwm"
#ifndef BAND_PIEZO_CARRIER_HZ
#define BAND_PIEZO_CARRIER_HZ 4000
#endif
#if BAND_PIEZO_CARRIER_HZ < 500 || BAND_PIEZO_CARRIER_HZ > 20000
#error "BAND_PIEZO_CARRIER_HZ must be within the nRF PWM evaluation range"
#endif
static constexpr uint32_t FEEDBACK_PWM_TOKEN = 0x50454542u;  // "BEEP"
static constexpr uint32_t PIEZO_PWM_CLOCK_HZ = 16000000UL;
static constexpr uint16_t PIEZO_PWM_TOP = PIEZO_PWM_CLOCK_HZ / BAND_PIEZO_CARRIER_HZ;
static constexpr uint16_t PIEZO_PWM_HALF = PIEZO_PWM_TOP / 2;
#elif defined(BAND_ACTIVE_BUZZER_PIN)
#define FEEDBACK_PIN BAND_ACTIVE_BUZZER_PIN
#define FEEDBACK_MODE "active-buzzer-dc"
#else
#define FEEDBACK_PIN LED_PIN
#define FEEDBACK_MODE "development-led"
static constexpr uint32_t FEEDBACK_PWM_TOKEN = 0x44454C53u;  // "SLED"
#endif

static int last_feedback = -1;
#if !defined(BAND_ACTIVE_BUZZER_PIN)
static HardwarePWM *feedback_pwm = nullptr;

static void feedback_release_pwm() {
  if (feedback_pwm == nullptr) return;
  feedback_pwm->removePin(FEEDBACK_PIN);
  feedback_pwm->stop();
  (void)feedback_pwm->releaseOwnership(FEEDBACK_PWM_TOKEN);
  feedback_pwm = nullptr;
}

static bool feedback_acquire_pwm() {
  if (feedback_pwm != nullptr) return true;
  for (int i = 0; i < HWPWM_MODULE_NUM; ++i) {
    HardwarePWM *candidate = HwPWMx[i];
    if (!candidate->takeOwnership(FEEDBACK_PWM_TOKEN)) continue;
#if defined(BAND_PIEZO_PIN)
    candidate->setClockDiv(PWM_PRESCALER_PRESCALER_DIV_1);
    candidate->setMaxValue(PIEZO_PWM_TOP);
#else
    candidate->setResolution(8);
#endif
    if (!candidate->addPin(FEEDBACK_PIN)) {
      (void)candidate->releaseOwnership(FEEDBACK_PWM_TOKEN);
      continue;
    }
    candidate->begin();
    feedback_pwm = candidate;
    return true;
  }
  return false;
}
#endif

static void feedback_apply(int intensity) {
  intensity = constrain(intensity, 0, 255);
#if defined(BAND_PIEZO_PIN)
  // A passive piezo needs AC. Any non-zero logical intensity is therefore a
  // configured 50%-duty tone rather than a DC level. The reproducible baseline
  // remains 4 kHz; 1.25 kHz is evaluation-only until installed acoustic tests.
  intensity = intensity == 0 ? 0 : 255;
  if (intensity == last_feedback) return;
  if (intensity == 0) {
    feedback_release_pwm();
    pinMode(FEEDBACK_PIN, OUTPUT);
    digitalWrite(FEEDBACK_PIN, LOW);
  } else if (feedback_acquire_pwm()) {
    feedback_pwm->writePin(FEEDBACK_PIN, PIEZO_PWM_HALF);
  } else {
    // Silent is safer than holding a passive transducer at DC. The next on
    // phase retries acquisition after this burst's off phase.
    pinMode(FEEDBACK_PIN, OUTPUT);
    digitalWrite(FEEDBACK_PIN, LOW);
  }
#elif defined(BAND_ACTIVE_BUZZER_PIN)
  // The polarized active electromagnetic buzzer contains its oscillator. Its
  // low-side MOSFET gate therefore needs bounded DC ON/OFF, never audio PWM.
  intensity = intensity == 0 ? 0 : 255;
  if (intensity == last_feedback) return;
  pinMode(FEEDBACK_PIN, OUTPUT);
  digitalWrite(FEEDBACK_PIN, intensity == 0 ? LOW : HIGH);
#else
  if (intensity == last_feedback) return;
  if (intensity == 0 || intensity == 255) {
    feedback_release_pwm();
    pinMode(FEEDBACK_PIN, OUTPUT);
    digitalWrite(FEEDBACK_PIN, intensity == 0 ? LOW : HIGH);
  } else if (feedback_acquire_pwm()) {
    feedback_pwm->writePin(FEEDBACK_PIN, (uint16_t)intensity);
  } else {
    // No PWM block should be occupied in this firmware, but visibility is the
    // safe fallback if a future peripheral claims all of them.
    pinMode(FEEDBACK_PIN, OUTPUT);
    digitalWrite(FEEDBACK_PIN, HIGH);
  }
#endif
  last_feedback = intensity;
}

// ---- Shared BLE contract (must match the app's BLEScanner + InjectScanner) ---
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
#define INJECT_TIMEOUT_MS (10UL * 60UL * 1000UL)
static uint32_t inject_entered_ms = 0;
// Command contexts only advance this generation. feedback_update() owns the
// active window and its expiration, so it never races a callback by clearing a
// shared deadline. Simultaneous requests may coalesce but cannot cancel one.
static volatile uint32_t find_me_request_generation = 0;
static hrm::FindMeWindow find_me_window;
// Bench-only serial command 't': one non-blocking, self-expiring 200 ms pulse.
static volatile uint32_t test_tone_request_generation = 0;
static hrm::TestToneWindow test_tone_window;

// State-change requests. band_state is written ONLY by loop(); the BLE-task
// callbacks (a GATT command write, the wake-flood in scan_cb) set one of these
// request flags instead, and loop() applies them. This makes loop() the single
// owner of band_state, so its own INJECT-timeout / identity-commit transitions
// can't clobber a CMD_WAKE (or wake-flood promotion) arriving from another
// context between loop()'s check and its store.
static volatile bool req_wake    = false;   // -> ACTIVE (SOS)
static volatile bool req_standby = false;   // -> STANDBY
static volatile bool req_inject  = false;   // -> INJECT (refused while ACTIVE)

// Test-only "hidden originator" role (serial key 'o'): the node still emits its
// life packet (with state ACTIVE) but advertises WITHOUT the service UUID, so
// the phone's filtered scan ignores it directly — only a relay can surface it.
// It also stops scanning/relaying (a pure leaf "victim"). This forces the
// bench topology  victim -> relay/bridge -> phone  for the Soteria relay demo.
static bool g_hide_uuid = false;

// ---- Manufacturer-data payload -----------------------------------------------
// Bytes 0..11 are the legacy layout; 12..18 are the M6 mesh header; 19..22
// carry the full seconds-since-last-HR-measurement clock added for long rescues.
#define MFR_OFFSET_STATE            6
#define MFR_OFFSET_BPM              7
#define MFR_OFFSET_BEAT_AGE         8
#define MFR_OFFSET_COUNTER          9
#define MFR_OFFSET_BATTERY          10
#define MFR_OFFSET_IDENTITY_PRESENT 11
#define MFR_OFFSET_ORIG             12   // 3 bytes
#define MFR_OFFSET_BOOT             15   // 1 byte
#define MFR_OFFSET_SEQ              16   // 2 bytes, little-endian
#define MFR_OFFSET_HOPS             18   // 1 byte
#define MFR_OFFSET_MEASUREMENT_AGE  19   // uint32 little-endian seconds
#define MFR_LEN_MESH                19   // pre-long-age mesh payload
#define MFR_LEN                     23
#define MFR_LEN_LEGACY              12   // pre-mesh payload: bytes 0..11 only
static uint8_t mfr_data[MFR_LEN] = {
    0xFF, 0xFF, 'B', 'A', 'N', 'D',
    0x00,              // [6]  state
    0x00,              // [7]  BPM (0 waiting / 1..254 reading / 0xFF malfunction)
    0xFF,              // [8]  beat age (none yet)
    0x00,              // [9]  counter
    0xFF,              // [10] battery % (MAX17048; 0xFF = unavailable)
    0x00,              // [11] identity present (M4)
    0x00, 0x00, 0x00,  // [12..14] originator id (set in setup from MAC)
    0x00,              // [15] boot id (random in setup)
    0x00, 0x00,        // [16..17] sequence number
    0x00,              // [18] hops (own beacon = 0)
    0xFF, 0xFF, 0xFF, 0xFF, // [19..22] no completed HR measurement yet
};

static char    band_name[16];
static uint8_t my_id[3]  = {0, 0, 0};   // this band's originator id
static uint8_t boot_id   = 0;           // random per power-cycle
static uint16_t own_seq  = 0;           // bumped per fresh own life packet

static void life_generation_advance()
{
    ++own_seq;  // uint16 rollover is intentional; the app uses half-range ordering
    mfr_data[MFR_OFFSET_SEQ]     = (uint8_t)(own_seq & 0xFFU);
    mfr_data[MFR_OFFSET_SEQ + 1] = (uint8_t)(own_seq >> 8U);
}

// ---- Mesh: dedup cache + relay queue -----------------------------------------
// TTL caps flood depth; the (orig,boot,seq) cache stops duplicates AND loops
// (a packet that circles back is, by definition, already in the cache).
// TTL 8: the wake-flood has no depth limit (it travels via the state byte),
// so the DATA path shouldn't be the bottleneck — 8 relay hops covers a large
// collapsed structure while the dedup cache still kills loops/storms.
#define MESH_TTL_MAX          8     // max hops a packet may travel
#define DEDUP_CACHE_N         32    // recently-seen (orig,boot,seq) tuples
#define RELAY_QUEUE_N         8     // pending relays awaiting their backoff slot
#define RELAY_TRAIN_MS        400   // how long we re-advertise a relayed packet
#define RELAY_BACKOFF_MIN_MS  20    // randomised pre-relay delay (anti-collision)
#define RELAY_BACKOFF_MAX_MS  120
#define OWN_SEQ_PERIOD_MS     1000  // emit a fresh own life packet this often
                                    // (== relayed-band update rate; 1 s for
                                    // real-time relay testing)
#define OWN_HOLD_MS           250   // minimum air time reserved for the own
                                    // beacon each time it is (re)started. The
                                    // relay branch reserves RELAY_TRAIN_MS for
                                    // itself; without a matching hold the own
                                    // advert gets replaced on the next loop()
                                    // pass (~5 ms) — before the SoftDevice airs
                                    // even one event at the 100-150 ms interval
                                    // — and a relay-busy band starves its own
                                    // hop-0 packet. 250 ms >= 2 adv events.
#define RELAY_STALE_MS        2000  // a queued relay that couldn't air within
                                    // this window is superseded (the victim
                                    // bumps seq every 1 s) — drop, don't air
                                    // stale vitals.

// Entries expire after this long. Life packets never repeat a seq (so expiry
// is a no-op for them), but identity fragments carry a STABLE key — without
// expiry a fragment would relay exactly once and a phone arriving minutes
// later would never receive it through the mesh. 30 s = how often the fleet
// re-floods the (unchanged) identities.
#define SEEN_TTL_MS           30000

// Dedup cache — written/read ONLY from the scan callback (single thread) so it
// needs no locking. Simple ring buffer with linear lookup (N is tiny).
struct SeenEntry { uint8_t orig[3]; uint8_t boot; uint16_t seq; uint32_t ms; bool used; };
static SeenEntry seen[DEDUP_CACHE_N];
static uint8_t   seen_head = 0;

static bool seen_contains(const uint8_t* orig, uint8_t boot, uint16_t seq)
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

static void seen_add(const uint8_t* orig, uint8_t boot, uint16_t seq)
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

// Relay queue — producer is the scan callback, consumer is loop(). Each entry
// holds a full ready-to-air mfr payload (hops already incremented BY THE
// CALLER — life packets and identity fragments keep their hop byte at
// different offsets) plus the earliest time it may be transmitted
// (post-backoff). Single-producer / single-consumer; `used` is written last
// by the producer and cleared by the consumer, which is race-safe enough for
// this prototype.
#define RELAY_MFR_MAX 26   // biggest relayable payload (identity fragment)
struct RelayItem { uint8_t mfr[RELAY_MFR_MAX]; uint8_t len; uint32_t ready_ms; volatile bool used; };
static RelayItem relayq[RELAY_QUEUE_N];

static void relay_enqueue(const uint8_t* mfr_in, uint8_t len)
{
    if (len > RELAY_MFR_MAX) return;
    for (int i = 0; i < RELAY_QUEUE_N; i++) {
        if (!relayq[i].used) {
            memcpy(relayq[i].mfr, mfr_in, len);
            relayq[i].len      = len;
            relayq[i].ready_ms = millis() + RELAY_BACKOFF_MIN_MS +
                                 random(RELAY_BACKOFF_MAX_MS - RELAY_BACKOFF_MIN_MS + 1);
            // Publish the payload + ready_ms BEFORE flagging the slot used, so
            // the consumer in loop() can never observe used==true over a
            // half-written slot (memory barrier: `used` is the handshake).
            __DMB();
            relayq[i].used = true;
            return;
        }
    }
    MLOGLN("[mesh] relay queue full -> dropped");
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

// Drop every pending relay. Called on state transitions: relays enqueued in a
// previous ACTIVE period must not survive into the next one — re-airing a
// minutes-old foreign life packet as fresh would resurrect an ended SOS as a
// phantom row on the phone.
static void relayq_flush()
{
    for (int i = 0; i < RELAY_QUEUE_N; i++) relayq[i].used = false;
}

// ---- Identity storage (InternalFS / LittleFS — the NVS equivalent) -----------
// 192 since v1.14 of the app (was 96) — room for the medical fields (blood
// type, predispositions, emergency contact). The ceiling is the BNDI fragment
// header: a 4-bit fragment-count field × 13-byte chunks = 195 B absolute max.
#define IDENTITY_MAX 192
#define ID_FILE      "/identity"
#define ID_TMP_FILE  "/identity.tmp"
#define SOS_FILE     "/sos"
#define SOS_BLOCK_FILE "/sos_block"

static uint8_t  identity[IDENTITY_MAX];
static uint16_t identity_len = 0;
static bool     sos_persisted = false;
static bool     sos_block_persisted = false;
static volatile bool sos_reset_inhibit = false;
static volatile uint32_t last_active_neighbour_ms = 0;
#define SOS_REARM_QUIET_MS 60000UL
#define PERSIST_RETRY_MS   10000UL
static uint32_t last_persist_retry_ms = 0;

// Identity-over-mesh version bookkeeping (see the M6b block below for the
// fragment format). Declared up here because identity_store() bumps them.
static uint8_t  identity_ver   = 1;   // never 0 (0 would look like "unset")
static uint8_t  ident_frag_idx = 0;

static volatile bool     id_write_pending = false;
static uint8_t           id_pending[IDENTITY_MAX];
static volatile uint16_t id_pending_len   = 0;

static volatile bool adv_dirty = false;
static bool battery_adv_refresh = false;

// ---- MAX17048 fuel gauge -----------------------------------------------------
// The gauge shares the MAX30102 I2C bus (P0.17 SDA / P0.20 SCL on the AYWHP
// board). It is read in loop() only, so no I2C operation runs from a BLE
// callback. Missing or invalid gauge data is non-fatal and advertises 0xFF.
#define MAX17048_POLL_MS                   60000UL
#define MAX17048_RETRY_MS                   5000UL
#define MAX17048_FAILURES_BEFORE_UNKNOWN       3U

static bool     max17048_detected          = false;
static bool     battery_has_sample         = false;
static bool     battery_advertising_live   = false;
static uint8_t  battery_read_failures      = 0;
static uint16_t max17048_version           = 0;
static uint16_t battery_raw_soc            = 0;
static uint32_t battery_microvolts          = 0;
static uint32_t battery_last_success_ms     = 0;
static uint32_t battery_last_attempt_ms     = 0;
static uint32_t battery_attempt_interval_ms = MAX17048_RETRY_MS;
static hrm::LowBatteryWarning low_battery_warning;

#define SHARED_I2C_BACKOFF_MS 1000UL
static bool     shared_i2c_backoff_active = false;
static bool     shared_i2c_fault_pending  = false;
static bool     shared_i2c_bus_clear_attempted = false;
static uint32_t shared_i2c_retry_at_ms    = 0;
static uint32_t shared_i2c_timeout_count  = 0;

static void shared_i2c_mark_fault(bool timed_out)
{
    const uint32_t now = millis();
    shared_i2c_backoff_active = true;
    shared_i2c_retry_at_ms = now + SHARED_I2C_BACKOFF_MS;
    shared_i2c_fault_pending = true;
    if (timed_out && shared_i2c_timeout_count != UINT32_MAX) shared_i2c_timeout_count++;
}

static bool shared_i2c_can_start()
{
    const uint32_t now = millis();
    if (shared_i2c_backoff_active) {
        if (!hrm_twim::deadlineReached(now, shared_i2c_retry_at_ms)) return false;
        shared_i2c_backoff_active = false;
    }

#if defined(HR_SDA_PIN) && defined(HR_SCL_PIN)
    // Refuse a new transaction while a peripheral is already holding the bus.
    // Try one bounded nine-clock recovery per continuously observed line-low
    // episode, then invalidate both clients and enter the common backoff. A hard
    // short remains offline without hammering the pins once per retry interval.
    if (digitalRead(HR_SDA_PIN) != HIGH || digitalRead(HR_SCL_PIN) != HIGH) {
        if (!shared_i2c_bus_clear_attempted) {
            shared_i2c_bus_clear_attempted = true;
            hrm_twim::recoverBus(HR_SDA_PIN, HR_SCL_PIN);
        }
        shared_i2c_mark_fault(false);
        return false;
    }
    shared_i2c_bus_clear_attempted = false;
#endif
    return true;
}

static void shared_i2c_consume_timeout()
{
    if (hrm_twim::takeTimeout()) shared_i2c_mark_fault(true);
}

static bool max17048_read16(uint8_t reg, uint16_t &value)
{
    if (!shared_i2c_can_start()) return false;

    Wire.beginTransmission(soteria::max17048::kAddress);
    if (Wire.write(reg) != 1) return false;
    const uint8_t tx_result = Wire.endTransmission(false);
    shared_i2c_consume_timeout();
    if (tx_result != 0) return false;

    const uint8_t rx_count = Wire.requestFrom(
        soteria::max17048::kAddress, (size_t)2, true);
    shared_i2c_consume_timeout();
    if (rx_count != 2 || Wire.available() < 2) return false;

    value = (uint16_t)((uint16_t)Wire.read() << 8U);
    value |= (uint16_t)Wire.read();
    return true;
}

static void battery_publish(uint8_t percent)
{
    if (mfr_data[MFR_OFFSET_BATTERY] == percent) return;
    mfr_data[MFR_OFFSET_BATTERY] = percent;

    // ACTIVE already rotates the band's own current mfr_data onto air every
    // second. STANDBY/INJECT adverts are otherwise static, so request an
    // advert-only refresh when the integer percentage changes. Do not use
    // adv_dirty/apply_state(): that would restart the INJECT timeout and scanner.
    if (battery_advertising_live && band_state != BAND_ACTIVE) battery_adv_refresh = true;
}

static void battery_note_failure(const char *reason)
{
#if !BATTERY_LOG
    (void)reason;
#endif
    max17048_detected = false; // require VERSION verification after recovery
    if (battery_read_failures < 0xFFU) battery_read_failures++;

    if (battery_read_failures == 1U) {
        BLOGF("[max17048] read unavailable (%s); emergency functions continue\n", reason);
    }
    if (battery_read_failures >= MAX17048_FAILURES_BEFORE_UNKNOWN) {
        if (battery_has_sample) {
            BLOGLN("[max17048] reading stale after 3 failures; advertising unknown");
        }
        battery_has_sample = false;
        battery_publish(0xFFU);
    }
    battery_attempt_interval_ms = MAX17048_RETRY_MS;
}

static void battery_update(bool force = false)
{
    const uint32_t now = millis();
    if (!force && (now - battery_last_attempt_ms) < battery_attempt_interval_ms) return;
    battery_last_attempt_ms = now;

    if (!max17048_detected) {
        uint16_t version = 0;
        if (!max17048_read16(soteria::max17048::kVersionRegister, version)) {
            battery_note_failure("no response at 0x36");
            return;
        }
        if (!soteria::max17048::versionSupported(version)) {
            max17048_version = version;
            battery_note_failure("unsupported VERSION");
            return;
        }
        max17048_version = version;
        max17048_detected = true;
        BLOGF("[max17048] detected at 0x36 VERSION=0x%04X\n", max17048_version);
    }

    uint16_t raw_vcell = 0;
    uint16_t raw_soc = 0;
    if (!max17048_read16(soteria::max17048::kVcellRegister, raw_vcell) ||
        !max17048_read16(soteria::max17048::kSocRegister, raw_soc)) {
        battery_note_failure("sample transaction failed");
        return;
    }

    const soteria::max17048::Sample sample =
        soteria::max17048::decodeSample(raw_vcell, raw_soc);
    if (!sample.valid) {
        battery_note_failure("implausible cell/SOC data");
        return;
    }

#if BATTERY_LOG
    const bool recovered = !battery_has_sample || battery_read_failures != 0U;
#endif
    battery_has_sample = true;
    battery_read_failures = 0;
    battery_raw_soc = sample.rawSoc;
    battery_microvolts = sample.microvolts;
    battery_last_success_ms = now;
    battery_attempt_interval_ms = MAX17048_POLL_MS;
    battery_publish(sample.percent);

#if BATTERY_LOG
    if (recovered) {
        const uint32_t millivolts = battery_microvolts / 1000UL;
        BLOGF("[max17048] battery=%u%% voltage=%lu.%03luV rawSOC=%u.%02u%%\n",
              sample.percent,
              (unsigned long)(millivolts / 1000UL),
              (unsigned long)(millivolts % 1000UL),
              (unsigned)(battery_raw_soc >> 8U),
              (unsigned)(((battery_raw_soc & 0xFFU) * 100U) / 256U));
    }
#endif
}

static void identity_publish_attr()
{
    idChr.write(identity, identity_len);
}

static void identity_load()
{
    identity_len = 0;
    const char* load_path = ID_FILE;
    // Recover a fully-written replacement if power was lost after the old
    // file was removed but before LittleFS renamed the temporary file.
    if (InternalFS.exists(ID_TMP_FILE)) {
        if (!InternalFS.exists(ID_FILE)) {
            if (!InternalFS.rename(ID_TMP_FILE, ID_FILE)) {
                Serial.println("[band_nrf52] WARNING: identity recovery rename failed");
                load_path = ID_TMP_FILE;   // verified candidate is still usable
            }
        } else {
            InternalFS.remove(ID_TMP_FILE);   // abandoned pre-commit candidate
        }
    }
    if (InternalFS.exists(load_path)) {
        File f = InternalFS.open(load_path, FILE_O_READ);
        if (f) {
            int n = f.read(identity, IDENTITY_MAX);
            if (n > 0) identity_len = (uint16_t)n;
            f.close();
        }
    }
    mfr_data[MFR_OFFSET_IDENTITY_PRESENT] = identity_len ? 1 : 0;
}

static bool identity_store(const uint8_t* data, uint16_t len)
{
    if (len > IDENTITY_MAX) len = IDENTITY_MAX;

    if (len > 0) {
        // Write and verify a separate file first. The currently committed
        // identity remains intact if allocation/programming fails.
        if (InternalFS.exists(ID_TMP_FILE) &&
            (!InternalFS.remove(ID_TMP_FILE) || InternalFS.exists(ID_TMP_FILE))) {
            Serial.println("[band_nrf52] WARNING: identity temp cleanup failed");
            return false;
        }
        File f = InternalFS.open(ID_TMP_FILE, FILE_O_WRITE);
        if (!f) {
            Serial.println("[band_nrf52] WARNING: identity temp open failed");
            return false;
        }
        bool ok = f.write(data, len) == len;
        f.close();

        uint8_t verify[IDENTITY_MAX];
        File check = InternalFS.open(ID_TMP_FILE, FILE_O_READ);
        int read_len = check ? check.read(verify, len) : -1;
        if (check) check.close();
        ok = ok && read_len == len && memcmp(verify, data, len) == 0;
        if (!ok) {
            InternalFS.remove(ID_TMP_FILE);
            Serial.println("[band_nrf52] WARNING: identity verification failed");
            return false;
        }

        if (InternalFS.exists(ID_FILE) &&
            (!InternalFS.remove(ID_FILE) || InternalFS.exists(ID_FILE))) {
            InternalFS.remove(ID_TMP_FILE);
            Serial.println("[band_nrf52] WARNING: old identity removal failed");
            return false;
        }
        if (!InternalFS.rename(ID_TMP_FILE, ID_FILE)) {
            // Leave the verified temp file for identity_load() to recover.
            Serial.println("[band_nrf52] WARNING: identity commit rename failed");
            return false;
        }
    } else {
        // Remove an abandoned candidate first or a later reboot could
        // resurrect it after a successful clear.
        if (InternalFS.exists(ID_TMP_FILE) &&
            (!InternalFS.remove(ID_TMP_FILE) || InternalFS.exists(ID_TMP_FILE))) {
            Serial.println("[band_nrf52] WARNING: identity temp cleanup failed");
            return false;
        }
        if (InternalFS.exists(ID_FILE) &&
            (!InternalFS.remove(ID_FILE) || InternalFS.exists(ID_FILE))) {
            Serial.println("[band_nrf52] WARNING: identity clear failed");
            return false;
        }
    }

    if (len > 0) memcpy(identity, data, len);
    identity_len = len;
    mfr_data[MFR_OFFSET_IDENTITY_PRESENT] = identity_len ? 1 : 0;
    // New identity content -> new mesh-fragment version, so a phone that has
    // half of the OLD identity assembled throws those chunks away instead of
    // splicing old and new data.
    identity_ver   = (uint8_t)(identity_ver == 255 ? 1 : identity_ver + 1);
    ident_frag_idx = 0;
    return true;
}

// A marker file is sufficient for the one-bit rescue latch. Restore it before
// the first apply_state() so power loss cannot silently clear an active SOS.
static void sos_load()
{
    sos_persisted = InternalFS.exists(SOS_FILE);
    if (sos_persisted) {
        band_state = BAND_ACTIVE;
        Serial.println("[band_nrf52] persisted SOS restored");
    }
    sos_block_persisted = InternalFS.exists(SOS_BLOCK_FILE);
    if (!sos_persisted && sos_block_persisted) {
        sos_reset_inhibit = true;
        last_active_neighbour_ms = millis();
        Serial.println("[band_nrf52] persisted SOS-reset inhibit restored");
    }
}

// Write only on a real ACTIVE<->STANDBY transition to protect flash. The
// Injector app's confirmed RESET sends CMD_STANDBY, which removes this marker.
static void sos_store(bool active)
{
    if (sos_persisted == active) return;
    bool ok = true;
    if (active) {
        File f = InternalFS.open(SOS_FILE, FILE_O_WRITE);
        if (f) {
            const uint8_t marker = 1;
            ok = f.write(&marker, 1) == 1;
            f.close();
        } else {
            ok = false;
        }
    } else if (InternalFS.exists(SOS_FILE)) {
        InternalFS.remove(SOS_FILE);
        ok = !InternalFS.exists(SOS_FILE);
    }
    if (ok) {
        sos_persisted = active;
        Serial.printf("[band_nrf52] persisted SOS state = %s\n",
                      active ? "ACTIVE" : "STANDBY");
    } else {
        Serial.println("[band_nrf52] WARNING: SOS state persistence failed");
    }
}

// Keep a just-reset band from immediately rejoining the still-running wake
// flood. The marker survives reboot and self-clears after one quiet minute,
// rearming mesh wake for the next independent rescue.
static void sos_block_store(bool blocked)
{
    if (sos_block_persisted == blocked) return;
    bool ok = true;
    if (blocked) {
        File f = InternalFS.open(SOS_BLOCK_FILE, FILE_O_WRITE);
        if (f) {
            const uint8_t marker = 1;
            ok = f.write(&marker, 1) == 1;
            f.close();
        } else {
            ok = false;
        }
    } else if (InternalFS.exists(SOS_BLOCK_FILE)) {
        InternalFS.remove(SOS_BLOCK_FILE);
        ok = !InternalFS.exists(SOS_BLOCK_FILE);
    }
    if (ok) sos_block_persisted = blocked;
    else Serial.println("[band_nrf52] WARNING: SOS reset inhibit persistence failed");
}

static void stage_identity(const uint8_t* data, uint16_t len)
{
    if (len > IDENTITY_MAX) len = IDENTITY_MAX;
    if (len) memcpy(id_pending, data, len);
    id_pending_len   = len;
    id_write_pending = true;
}

// ---- Identity over mesh (M6b): "BNDI" fragment adverts ------------------------
// The 192-byte identity cannot fit a 31-byte legacy advert, so in ACTIVE the
// band interleaves its life beacon with IDENTITY FRAGMENT adverts and the mesh
// relays them like life packets. Fragment mfr layout (own magic "BNDI" so the
// life-packet parsers — both iOS apps and scan_cb's wake path — skip it):
//   [0..1]  company id 0xFFFF
//   [2..5]  magic "BNDI"
//   [6..8]  originator id (3 B, == "SOTE-AABBCC" suffix)
//   [9]     boot id
//   [10]    identity version (bumped on every identity (re)write; lets the
//           phone discard half-assembled fragments of an OLD identity)
//   [11]    high nibble = total fragments, low nibble = fragment index
//   [12]    hops (0 = originator, +1 per relay — same TTL as life packets)
//   [13..]  chunk (≤13 bytes of the pipe-delimited identity string)
// 192 B / 13 = max 15 fragments — exactly fills the 4-bit total field, which
// is why IDENTITY_MAX cannot grow past 192 without a fragment-format change.
// PRIVACY: fragments are broadcast ONLY in ACTIVE — the same "sealed until a
// rescue" policy as the GATT read, but anyone with a BLE sniffer in range can
// read them while the SOS runs. That is the accepted cost of delivering the
// wearer's name through the rubble to a rescuer who can't reach them directly.
#define IDF_HDR_LEN          13
#define IDF_CHUNK_MAX        13
#define IDF_MFR_MAX          (IDF_HDR_LEN + IDF_CHUNK_MAX)   // 26 B — adv budget cap
#define IDF_OFFSET_ORIG      6
#define IDF_OFFSET_BOOT      9
#define IDF_OFFSET_VER       10
#define IDF_OFFSET_FRAG      11
#define IDF_OFFSET_HOPS      12
#define IDF_OFFSET_CHUNK     13
// One fragment airs per period (as a short train, then the advert returns to
// the life beacon). Full identity = up to 15 fragments ≈ 18 s per broadcast
// cycle — identity is static data, so latency is fine; vitals keep priority.
#define IDENT_FRAG_PERIOD_MS 1200
#define IDENT_TRAIN_MS       250
// Starvation guarantee (see the airtime scheduler): if a saturated relay queue
// has kept fragments off the air this long, the next fragment preempts relays.
#define IDENT_GUARANTEE_MS   5000

static uint32_t last_ident_ms = 0;

static uint8_t ident_total_frags()
{
    return identity_len ? (uint8_t)((identity_len + IDF_CHUNK_MAX - 1) / IDF_CHUNK_MAX) : 0;
}

// Build fragment `idx` into `out` (must hold IDF_MFR_MAX). Returns the mfr length.
static uint8_t ident_build_frag(uint8_t idx, uint8_t* out)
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
    memcpy(out + IDF_OFFSET_CHUNK, identity + off, chunk);
    return IDF_HDR_LEN + chunk;
}

// ---- Neighbour table + "BNDN" broadcast (M7: mesh map) -------------------------
// Every ACTIVE band records which OTHER bands it hears DIRECTLY (hop-0 life
// packets only — a relayed packet says nothing about our own radio link to the
// originator) with a smoothed RSSI, and periodically broadcasts its table as a
// "BNDN" advert. Relayed like everything else, these give Soteria the
// pairwise band↔band link strengths — the raw material for the mesh map
// (force-directed relative layout; RSSI is NOT a distance, so the map is
// topological: who's near whom, who's deep).
//
// "BNDN" mfr layout:
//   [0..1]  company id 0xFFFF
//   [2..5]  magic "BNDN"
//   [6..8]  reporter id (whose neighbour table this is)
//   [9]     boot id
//   [10]    seq (uint8, bumped per emission — dedup key)
//   [11]    hops (0 = reporter, +1 per relay)
//   [12]    entry count (1..3)
//   [13..]  entries, 4 B each: neighbour id (3 B) + RSSI (1 B, stored as -dBm)
// Budget: 13 + 3*4 = 25 B payload → 30 of 31 adv bytes with flags. With more
// than 3 fresh neighbours the fill rotates round-robin across emissions, so
// the phone accumulates the full table over a few periods.
#define NBR_TABLE_N        8      // tracked neighbours
#define NBR_STALE_MS       10000  // drop neighbours not heard for this long
#define NBR_PER_PKT        3      // entries per advert (31-byte budget)
#define NBR_PERIOD_MS      3000   // one BNDN advert per period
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

// Written from scan_cb (BLE task), read from loop() when building the packet.
// Same prototype-grade discipline as the relay queue: single producer, and a
// torn read costs at worst one slightly-off RSSI byte in one advert.
struct Neighbour { uint8_t id[3]; int8_t rssi_ema; uint32_t last_ms; bool used; };
static Neighbour nbr[NBR_TABLE_N];
static uint8_t   nbr_seq     = 0;
static uint8_t   nbr_rr      = 0;   // round-robin fill cursor
static uint32_t  last_nbr_ms = 0;

static void nbr_clear()
{
    for (int i = 0; i < NBR_TABLE_N; i++) nbr[i].used = false;
}

// Record/refresh a directly-heard band. EMA (alpha 1/4) smooths per-packet
// RSSI jitter; eviction replaces the longest-unheard entry.
static void nbr_note(const uint8_t* id, int rssi)
{
    if (rssi > 0)    rssi = 0;      // clamp into int8 (-127..0 dBm)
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

// Build one BNDN advert from the fresh table entries (round-robin window).
// Returns the payload length, or 0 when there's nothing fresh to report.
static uint8_t nbr_build_pkt(uint8_t* out)
{
    uint32_t now = millis();
    uint8_t count = 0;
    for (int k = 0; k < NBR_TABLE_N && count < NBR_PER_PKT; k++) {
        int i = (nbr_rr + k) % NBR_TABLE_N;
        if (!nbr[i].used || (now - nbr[i].last_ms) > NBR_STALE_MS) continue;
        uint8_t* e = out + NBN_OFFSET_ENTRIES + count * 4;
        e[0] = nbr[i].id[0];
        e[1] = nbr[i].id[1];
        e[2] = nbr[i].id[2];
        e[3] = (uint8_t)(-nbr[i].rssi_ema);   // -dBm, 0..127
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

// ---- MAX30102 heart-rate sensor (M3) ------------------------------------------
// Register-level driver using the bounded shared TwoWire override. Runs entirely
// from loop() (no task): a poll gate keeps the FIFO drain at ~50 Hz during one
// bounded measurement window per minute. The sensor is also shut down between
// ACTIVE windows and throughout STANDBY/INJECT.
// Hot-pluggable: transient I²C failures publish "connected, waiting" and are
// retried without a reset; only bounded repeated evidence publishes malfunction.
// A replugged sensor receives a full reconfigure from power-on defaults.
//
// Wiring (ProMicro board): SDA = P0.17 (pad "017"), SCL = P0.20 (pad "020").
// Power only from the breakout's verified regulated/logic-rated input; never
// raw LiPo/B+, BOOST, or an unverified harvester output. Build pin mapping:
// -D HR_SDA_PIN=29 -D HR_SCL_PIN=28 in platformio.ini.
// The flags take Feather-map Arduino numbers, NOT P0.xx; the ProMicro header
// doesn't break out the variant-default SDA P0.12 (which also has a
// pull-down/bootloader quirk on some clones). Without the flags the build
// falls back to the variant default SDA = P0.12 / SCL = P0.11
// (Wire.setPins runs before Wire.begin in setup()).
#define MAX30102_ADDR        0x57
#define MAX30102_PART_ID     0x15

#define MAX_REG_FIFO_WR_PTR  0x04
#define MAX_REG_OVF_COUNTER  0x05
#define MAX_REG_FIFO_RD_PTR  0x06
#define MAX_REG_FIFO_DATA    0x07
#define MAX_REG_FIFO_CONFIG  0x08
#define MAX_REG_MODE         0x09
#define MAX_REG_SPO2_CONFIG  0x0A
#define MAX_REG_LED1_PA      0x0C   // RED LED current
#define MAX_REG_LED2_PA      0x0D   // IR LED current
#define MAX_REG_PART_ID      0xFF

// Reserved BPM byte values (shared contract): 0 = waiting, 1..254 = reading,
// 0xFF = sensor malfunction. Legacy measurement-age byte: 0xFF = none yet.
#define MFR_BPM_MALFUNCTION  0xFF
#define MFR_BEAT_AGE_NONE    0xFF

// Pulse-detection tuning. Beat DETECTION is SparkFun's PBA (heartRate.h);
// the interval plausibility window + median-of-5 smoothing on top are ours.
#define HR_PRESENCE_THRESHOLD    10000   // IR below this -> no finger
#define HR_PEAK_MIN_INTERVAL_MS  300     // > 200 BPM is physiologically implausible
#define HR_PEAK_MAX_INTERVAL_MS  2000    // < 30 BPM -> likely a missed beat
#define HR_INTERVAL_HISTORY      5       // median over last N intervals
#define HR_POLL_MS               20      // FIFO drain cadence (~50 Hz)
#define HR_PROBE_RETRY_MS        1000    // re-probe cadence while absent
#define HR_MEASUREMENT_PERIOD_MS 60000   // one bounded attempt per minute
#define HR_MEASUREMENT_WINDOW_MS 10000   // stop sooner after first valid BPM

static hrm::HeartSensorHealth hr_health;
static hrm::HeartMeasurementSchedule hr_measurement_schedule(
    HR_MEASUREMENT_PERIOD_MS, HR_MEASUREMENT_WINDOW_MS);
// Set only when a shutdown write failed after the MAX30102 may have been
// awake. Outside ACTIVE we make one deferred retry; that contains a transient
// bus error without polling an unplugged sensor forever on band power.
static bool     hr_shutdown_pending = false;
static bool     hr_may_be_awake = false;         // physical power state may outlive health state
static bool     hr_in_contact = false;           // finger currently on the sensor
static hrm::HeartBeatTiming hr_beat_timing;       // presentation age != estimator continuity
static hrm::HeartMeasurementClock hr_measurement_clock;
static uint32_t hr_intervals[HR_INTERVAL_HISTORY];
static uint32_t hr_intervals_count, hr_intervals_idx;
static uint32_t hr_bpm;
static uint32_t hr_next_action_ms = 0;           // shared probe/poll gate
static bool     hr_measurement_captured = false;
// Compact, query-only evidence for live diagnosis. These never print from the
// 20 ms sampling path; '?' exposes the most recent MAX30102 transport failure.
static uint32_t hr_i2c_failure_count = 0;
static uint8_t  hr_last_failure_kind = 0;        // 'W', 'P'ointer TX, or 'R'X
static uint8_t  hr_last_failure_reg = 0;
static uint8_t  hr_last_failure_status = 0;      // TX result or received count
static uint8_t  hr_last_failure_expected = 0;
static uint32_t hr_last_failure_error_source = 0;

static void hr_note_i2c_failure(uint8_t kind, uint8_t reg,
                                uint8_t status, uint8_t expected)
{
    hr_i2c_failure_count++;
    hr_last_failure_kind = kind;
    hr_last_failure_reg = reg;
    hr_last_failure_status = status;
    hr_last_failure_expected = expected;
    hr_last_failure_error_source = hrm_twim::lastErrorSource();
}

static bool hr_read_reg(uint8_t reg, uint8_t* buf, uint8_t len)
{
    if (!shared_i2c_can_start()) return false;

    Wire.beginTransmission(MAX30102_ADDR);
    Wire.write(reg);
    const uint8_t tx_result = Wire.endTransmission(false);   // repeated start
    shared_i2c_consume_timeout();
    if (tx_result != 0) {
        hr_note_i2c_failure('P', reg, tx_result, 0);
        return false;
    }

    const uint8_t rx_count = Wire.requestFrom((uint8_t)MAX30102_ADDR, len);
    shared_i2c_consume_timeout();
    if (rx_count != len) {
        hr_note_i2c_failure('R', reg, rx_count, len);
        return false;
    }
    for (uint8_t i = 0; i < len; i++) buf[i] = (uint8_t)Wire.read();
    return true;
}

static bool hr_write_reg(uint8_t reg, uint8_t val)
{
    if (!shared_i2c_can_start()) return false;

    Wire.beginTransmission(MAX30102_ADDR);
    Wire.write(reg);
    Wire.write(val);
    const uint8_t result = Wire.endTransmission();
    shared_i2c_consume_timeout();
    if (result != 0) {
        hr_note_i2c_failure('W', reg, result, 0);
        return false;
    }
    return true;
}

static bool hr_enter_shutdown()
{
    return hr_write_reg(MAX_REG_MODE, 0x80);
}

// Quick liveness check: does anything at MAX30102_ADDR answer with the
// expected PART_ID byte? Cheap enough to retry once a second.
static bool hr_probe()
{
    uint8_t part_id = 0;
    return hr_read_reg(MAX_REG_PART_ID, &part_id, 1) && part_id == MAX30102_PART_ID;
}

static void hr_reset_detect(bool clear_published_bpm = true)
{
    // Preserve presentation age through finger-off / transport recovery, but
    // break estimator continuity so the gap cannot become the next BPM interval.
    // A full wipe happens only for a fresh or explicitly inactive session.
    hr_beat_timing.resetEstimator();
    // Note the PBA detector's internal state (DC estimator, FIR ring) has no
    // reset API and doesn't need one — it's designed to stream continuously
    // and re-adapts to a fresh contact on its own within ~1 s.
    hr_in_contact = false;
    hr_intervals_count = 0;
    hr_intervals_idx = 0;
    hr_bpm = 0;
    if (clear_published_bpm) mfr_data[MFR_OFFSET_BPM] = 0;
}

static void hr_publish_inactive()
{
    hr_reset_detect();
    hr_beat_timing.resetSession();
    hr_measurement_clock.reset();
    hr_measurement_schedule.reset();
    hr_measurement_captured = false;
    mfr_data[MFR_OFFSET_BPM] = 0;
    mfr_data[MFR_OFFSET_BEAT_AGE] = MFR_BEAT_AGE_NONE;
    for (uint8_t i = 0; i < 4; ++i) {
        mfr_data[MFR_OFFSET_MEASUREMENT_AGE + i] = 0xFFU;
    }
}

static void shared_i2c_apply_fault()
{
    if (!shared_i2c_fault_pending) return;
    shared_i2c_fault_pending = false;

    max17048_detected = false;
    battery_has_sample = false;
    battery_read_failures = MAX17048_FAILURES_BEFORE_UNKNOWN;
    battery_attempt_interval_ms = MAX17048_RETRY_MS;
    battery_publish(0xFFU);

    if (hr_may_be_awake) hr_shutdown_pending = true;
    hr_health.reset();
    if (band_state == BAND_ACTIVE) {
        hr_reset_detect();
        mfr_data[MFR_OFFSET_BPM] = MFR_BPM_MALFUNCTION;
    } else {
        hr_publish_inactive();
    }
    hr_next_action_ms = shared_i2c_retry_at_ms;
}

// Full register-level configure, leaving the chip in shutdown. Run on every
// fresh probe — a replugged sensor comes up with power-on defaults and needs
// the whole sequence again, not just a mode toggle.
static bool hr_configure()
{
    if (!hr_write_reg(MAX_REG_MODE, 0x40)) return false;         // soft reset
    bool reset_complete = false;
    for (int i = 0; i < 20; i++) {
        uint8_t v = 0;
        delay(5);
        if (hr_read_reg(MAX_REG_MODE, &v, 1) && (v & 0x40) == 0) {
            reset_complete = true;
            break;
        }
    }
    if (!reset_complete) return false;
    if (!hr_write_reg(MAX_REG_FIFO_CONFIG, 0x1F)) return false;
    if (!hr_write_reg(MAX_REG_SPO2_CONFIG,
                      (0x02 << 5) | (0x01 << 2) | 0x03)) return false;  // 100 Hz, 18-bit
    if (!hr_write_reg(MAX_REG_LED1_PA, 0x24)) return false;
    if (!hr_write_reg(MAX_REG_LED2_PA, 0x24)) return false;
    return hr_write_reg(MAX_REG_MODE, 0x80);                     // remain in SHDN
}

// Take the configured sensor out of shutdown and start sampling. A fresh
// session wipes measurement timing; transient transport recovery keeps the
// last completed reading so the phone timer remains truthful.
static bool hr_wake(bool fresh_session)
{
    // Preserve the last completed BPM during a later one-minute window. The
    // advancing measurement-age field tells the app exactly how old it is.
    hr_reset_detect(fresh_session);
    if (fresh_session) hr_beat_timing.resetSession();
    if (!hr_write_reg(MAX_REG_FIFO_WR_PTR, 0)) return false;
    if (!hr_write_reg(MAX_REG_OVF_COUNTER, 0)) return false;
    if (!hr_write_reg(MAX_REG_FIFO_RD_PTR, 0)) return false;
    return hr_write_reg(MAX_REG_MODE, 0x03);   // SHDN=0, SpO2 mode
}

// Best-effort: sensor back to sleep, local state dropped. If the write fails,
// retain a bounded retry request; an unplugged sensor still clears local state.
static void hr_sleep()
{
    const bool shutdown_ok = hr_enter_shutdown();
    hr_shutdown_pending = !shutdown_ok;
    // Logical ownership is dropped now; shutdown_pending represents the one
    // remaining physical-containment retry so STANDBY cannot write every loop.
    hr_may_be_awake = false;
    hr_health.reset();
    hr_publish_inactive();
    hr_next_action_ms = hr_shutdown_pending ? millis() + HR_PROBE_RETRY_MS : 0;
}

// End one ACTIVE measurement attempt without discarding the configured-device
// evidence or last completed reading. The MAX30102 remains in shutdown until
// the 60-second start-to-start scheduler opens the next bounded window.
static void hr_pause_sampling()
{
    const bool shutdown_ok = hr_enter_shutdown();
    hr_shutdown_pending = !shutdown_ok;
    hr_may_be_awake = false;
    hr_reset_detect(false);
    hr_next_action_ms = hr_shutdown_pending ? millis() + HR_PROBE_RETRY_MS : 0;
}

// Insertion-sort small array in place (median-of-N over recent intervals).
static void hr_sort(uint32_t* a, uint32_t n)
{
    for (uint32_t i = 1; i < n; i++) {
        uint32_t v = a[i];
        int j = (int)i - 1;
        while (j >= 0 && a[j] > v) { a[j + 1] = a[j]; j--; }
        a[j + 1] = v;
    }
}

// Per-sample pulse detector. Beat detection is SparkFun's PBA algorithm
// (heartRate.h — adaptive DC estimator, 12-tap FIR low-pass, zero-crossing
// trigger with an AC-amplitude plausibility window that rejects motion
// artifacts and noise beats). On top of it we keep our own layers: the
// presence gate, the 300–2000 ms inter-beat plausibility window, and the
// median-of-5 interval smoothing that drives the broadcast BPM byte.
static void hr_process_sample(uint32_t ir)
{
    uint32_t now = millis();

    // Presence gate on the raw sample so finger-off is detected immediately
    // and doesn't leave a stale BPM on air.
    if (ir < HR_PRESENCE_THRESHOLD) {
        if (hr_in_contact) {
            HLOGLN("[hr] no finger");
            hr_reset_detect();
        }
        return;
    }
    hr_in_contact = true;

    // checkForBeat()'s fixed-point DC estimator computes (sample << 15) in
    // 32-bit math, which overflows for samples >= 2^16 — and our 18-bit ADC
    // config can produce up to 2^18. >>2 caps the input at 2^16-1 (safe) and
    // only scales the waveform linearly; typical fingertip AC swings land
    // well inside the detector's 20..1000-count plausibility window after
    // the shift.
    if (!checkForBeat((int32_t)(ir >> 2))) return;

    // A beat. The PBA trigger fires at the zero-crossing shortly after the
    // true peak — a near-constant lag, so inter-beat INTERVALS are unbiased.
    uint32_t interval_ms = 0;
    if (hr_beat_timing.noteBeat(now, interval_ms)) {
        if (interval_ms >= HR_PEAK_MIN_INTERVAL_MS &&
            interval_ms <= HR_PEAK_MAX_INTERVAL_MS) {

            hr_intervals[hr_intervals_idx] = interval_ms;
            hr_intervals_idx = (hr_intervals_idx + 1) % HR_INTERVAL_HISTORY;
            if (hr_intervals_count < HR_INTERVAL_HISTORY) hr_intervals_count++;

            uint32_t sorted[HR_INTERVAL_HISTORY];
            memcpy(sorted, hr_intervals, sizeof(uint32_t) * hr_intervals_count);
            hr_sort(sorted, hr_intervals_count);
            uint32_t median = sorted[hr_intervals_count / 2];
            hr_bpm = 60000u / median;
            // Clamp at 254 — 255 is reserved for the malfunction sentinel.
            mfr_data[MFR_OFFSET_BPM] = (uint8_t)(hr_bpm > 254 ? 254 : hr_bpm);
            hr_measurement_clock.recordMeasurement(now);
            hr_measurement_captured = true;

            HLOGF("[hr] beat: interval=%4lu ms  BPM=%3lu\n",
                  (unsigned long)interval_ms, (unsigned long)hr_bpm);
        }
    }
}

// Called every loop() pass. State machine: OFF outside ACTIVE; bounded
// probe/recovery while unavailable; FIFO drain at ~50 Hz while configured.
// A transient sample error clears the reading to BPM=0 but does not redefine a
// physically confirmed sensor as missing. Only repeated, bounded fault evidence
// is allowed to publish the 0xFF malfunction sentinel.
static void hr_update()
{
    uint32_t now = millis();

    if (band_state != BAND_ACTIVE) {
        if (hr_may_be_awake || hr_health.sensorConfirmed() || hr_health.canSample()) {
            hr_sleep();
            HLOGLN("[hr] sensor OFF");
        } else if (hr_shutdown_pending &&
                   (int32_t)(now - hr_next_action_ms) >= 0) {
            // One delayed second chance catches a transient bus error. Clear
            // the request regardless so a physically unplugged module cannot
            // create a permanent 1 Hz I2C wake-up in STANDBY.
            hr_shutdown_pending = false;
            if (hr_enter_shutdown()) hr_may_be_awake = false;
            hr_next_action_ms = 0;
        }
        return;
    }

    // A completed/expired window leaves the MAX30102 in physical shutdown.
    // Make one delayed containment retry if that shutdown write failed, but do
    // not turn a missing module into a permanent I2C poll between windows.
    if (!hr_measurement_schedule.windowActive() && hr_shutdown_pending &&
        (int32_t)(now - hr_next_action_ms) >= 0) {
        hr_shutdown_pending = false;
        if (hr_enter_shutdown()) hr_may_be_awake = false;
        hr_next_action_ms = 0;
    }

    if (!hr_measurement_schedule.windowActive()) {
        if (!hr_measurement_schedule.startDue(now)) return;

        hr_measurement_schedule.beginWindow(now);
        hr_measurement_captured = false;

        // A previously configured sensor only needs FIFO reset + mode wake.
        // A missing/recovering one falls through to the bounded probe path.
        if (hr_health.canSample()) {
            if (hr_wake(false)) {
                hr_may_be_awake = true;
                hr_shutdown_pending = false;
                hr_next_action_ms = now;
                HLOGLN("[hr] one-minute measurement window started");
            } else {
                hr_health.noteConfigureFailure();
                hr_reset_detect(false);
                hr_next_action_ms = now + HR_PROBE_RETRY_MS;
            }
        }
    }

    if (hr_measurement_schedule.windowExpired(now)) {
        if (hr_may_be_awake) hr_pause_sampling();
        hr_measurement_schedule.finishWindow();
        HLOGLN("[hr] measurement window expired; sensor OFF until next minute");
        return;
    }

    if (!hr_health.canSample()) {
        if (!hrm_twim::deadlineReachedOrImmediate(now, hr_next_action_ms)) return;

        const bool was_confirmed = hr_health.sensorConfirmed();
        const bool probed = hr_probe();
        const bool configured = probed && hr_configure();
        const bool awake = configured && hr_wake(!was_confirmed);
        if (awake) {
            hr_health.noteConfigureSuccess();
            hr_may_be_awake = true;
            hr_shutdown_pending = false;
            // A new/reconnected device must prove several FIFO transactions
            // before withdrawing '!'; a transient recovery stays as '-'.
            mfr_data[MFR_OFFSET_BPM] = hr_health.sensorConfirmed()
                ? 0 : MFR_BPM_MALFUNCTION;
            hr_next_action_ms = now;   // start probation/polling immediately
            HLOGLN(was_confirmed ? "[hr] sensor recovered" : "[hr] sensor probation");
        } else {
            // Once probe() succeeded, a later configure/wake failure may have
            // occurred after RESET cleared SHDN. Contain it immediately; a
            // failed containment write remains armed for the non-ACTIVE path.
            if (probed) {
                const bool shutdown_ok = hr_enter_shutdown();
                hr_shutdown_pending = !shutdown_ok;
                hr_may_be_awake = !shutdown_ok;
            }
            hr_health.noteConfigureFailure();
            hr_reset_detect();
            mfr_data[MFR_OFFSET_BPM] = hr_health.sensorConfirmed()
                ? 0 : MFR_BPM_MALFUNCTION;
            hr_next_action_ms = now + HR_PROBE_RETRY_MS;
            HLOGLN(hr_health.sensorConfirmed()
                ? "[hr] recovery probe failed; retaining connected/waiting"
                : "[hr] sensor unavailable -> broadcasting MALFUNCTION");
        }
        return;
    }

    if ((int32_t)(now - hr_next_action_ms) < 0) return;
    hr_next_action_ms = now + HR_POLL_MS;

    bool io_ok = true;
    bool sampled_fifo_data = false;
    uint8_t wr = 0, rd = 0;
    if (!hr_read_reg(MAX_REG_FIFO_WR_PTR, &wr, 1) ||
        !hr_read_reg(MAX_REG_FIFO_RD_PTR, &rd, 1)) {
        io_ok = false;
    }

    int avail = io_ok ? (int)((uint8_t)(wr - rd) & 0x1F) : 0;
    // SpO2 mode: 6 bytes/sample (3 RED + 3 IR). The Wire RX buffer is small,
    // so drain in 5-sample (30-byte) transactions instead of one big read.
    while (io_ok && avail > 0) {
        int n = avail > 5 ? 5 : avail;
        uint8_t buf[5 * 6];
        if (!hr_read_reg(MAX_REG_FIFO_DATA, buf, (uint8_t)(n * 6))) {
            io_ok = false;
            break;
        }
        sampled_fifo_data = true;
        for (int i = 0; i + 6 <= n * 6; i += 6) {
            uint32_t ir = ((uint32_t)(buf[i + 3] & 0x03) << 16)
                        | ((uint32_t) buf[i + 4]         <<  8)
                        |              buf[i + 5];
            hr_process_sample(ir);
        }
        avail -= n;
    }

    if (!io_ok) {
        const bool recovery_needed = hr_health.noteSampleFailure();
        hr_reset_detect();
        mfr_data[MFR_OFFSET_BPM] = hr_health.sensorConfirmed()
            ? 0 : MFR_BPM_MALFUNCTION;
        if (recovery_needed) {
            // Do not issue another write on a bus that just failed and do not
            // reset/power-cycle on a single NACK. Back off, then reconfigure.
            hr_next_action_ms = now + HR_PROBE_RETRY_MS;
            HLOGLN("[hr] sustained I/O failure -> bounded recovery");
        } else {
            HLOGLN("[hr] transient I/O failure -> retaining connected/waiting");
        }
        return;
    }

    hr_health.noteSampleSuccess(sampled_fifo_data);
    if (!hr_health.sensorConfirmed()) {
        mfr_data[MFR_OFFSET_BPM] = MFR_BPM_MALFUNCTION;
    } else if (mfr_data[MFR_OFFSET_BPM] == MFR_BPM_MALFUNCTION) {
        // FIFO-data probation completed: connected, no valid reading yet.
        mfr_data[MFR_OFFSET_BPM] = 0;
        HLOGLN("[hr] sensor confirmed");
    }

    if (hr_measurement_captured) {
        hr_pause_sampling();
        hr_measurement_schedule.finishWindow();
        HLOGLN("[hr] measurement captured; sensor OFF until next minute");
    }
}

// ---- Identity GATT authorization callbacks -----------------------------------
static void id_write_authorize_cb(uint16_t conn_hdl, BLECharacteristic*,
                                  ble_gatts_evt_write_t* req)
{
    ble_gatts_rw_authorize_reply_params_t reply;
    memset(&reply, 0, sizeof(reply));
    reply.type = BLE_GATTS_AUTHORIZE_TYPE_WRITE;

    if (band_state == BAND_ACTIVE || req_wake) { // applied or pending SOS lockout
        reply.params.write.gatt_status = BLE_GATT_STATUS_ATTERR_WRITE_NOT_PERMITTED;
        sd_ble_gatts_rw_authorize_reply(conn_hdl, &reply);
        return;
    }

    reply.params.write.gatt_status = BLE_GATT_STATUS_SUCCESS;
    reply.params.write.update      = 1;
    reply.params.write.offset      = req->offset;
    reply.params.write.len         = req->len;
    reply.params.write.p_data      = req->data;
    sd_ble_gatts_rw_authorize_reply(conn_hdl, &reply);

    stage_identity(req->data, req->len);
}

static void id_write_cb(uint16_t, BLECharacteristic*, uint8_t* data, uint16_t len)
{
    if (band_state == BAND_ACTIVE || req_wake) return;
    stage_identity(data, len);
}

static void id_read_authorize_cb(uint16_t conn_hdl, BLECharacteristic*,
                                 ble_gatts_evt_read_t*)
{
    ble_gatts_rw_authorize_reply_params_t reply;
    memset(&reply, 0, sizeof(reply));
    reply.type = BLE_GATTS_AUTHORIZE_TYPE_READ;
    reply.params.read.gatt_status = (band_state == BAND_ACTIVE)
        ? BLE_GATT_STATUS_SUCCESS
        : BLE_GATT_STATUS_ATTERR_READ_NOT_PERMITTED;
    sd_ble_gatts_rw_authorize_reply(conn_hdl, &reply);
}

// ---- Advertising -------------------------------------------------------------
// Adv intervals in 0.625 ms units: STANDBY 3000–3200 ms, ACTIVE/INJECT 100–150 ms.
#define ADV_ITVL_STANDBY_MIN 4800
#define ADV_ITVL_STANDBY_MAX 5120
#define ADV_ITVL_FAST_MIN    160
#define ADV_ITVL_FAST_MAX    240

// TX power per state. +8 dBm is the nRF52840 hardware maximum.
// STANDBY was raised from -12 to +8 dBm so a band stays discoverable through
// obstructions: a plain glass door was enough to kill the -12 dBm beacon (and
// coated/Low-E glass can attenuate 20-40 dB). Tradeoffs / notes:
//   - Battery: more STANDBY radio energy, but negligible in this no-sleep build
//     (CPU idle dominates), and only ~4-5 µA on average once M5 light-sleep
//     lands (the 3 s adv interval keeps TX bursts rare). Dial back to 0 dBm to
//     reclaim standby battery if your range is comfortable.
//   - Bonus: STANDBY == ACTIVE TX removes the -12->+8 current spike on wake that
//     could glitch a marginal bus-powered USB port.
//   - For range beyond what +8 dBm buys, the real levers are Coded PHY (LE Long
//     Range) and the mesh relay, not more dBm (we're already at the ceiling).
#define TX_DBM_STANDBY   8
#define TX_DBM_FAST      8

// Build + (re)start advertising with an arbitrary mfr payload. Used both for the
// band's own beacon (mfr_data) and for relayed packets. The 23-byte mfr lives in
// the primary adv; the 128-bit service UUID + name move to the scan response
// (the UUID is what Soteria filters on, so it must stay discoverable).
static void start_adv_with(const uint8_t* mfr, uint8_t len)
{
    bool fast = (band_state != BAND_STANDBY);

    Bluefruit.Advertising.stop();
    Bluefruit.Advertising.clearData();
    Bluefruit.ScanResponse.clearData();

    Bluefruit.Advertising.addFlags(BLE_GAP_ADV_FLAGS_LE_ONLY_GENERAL_DISC_MODE);
    Bluefruit.Advertising.addManufacturerData(mfr, len);

    // Hidden-originator test mode omits the service UUID so Soteria's filtered
    // scan can't see this node directly — only relayed copies reach the phone.
    if (!g_hide_uuid) {
        BLEUuid svc(SVC_UUID128);
        Bluefruit.ScanResponse.addUuid(svc);   // Soteria filters on it
    }
    Bluefruit.ScanResponse.addName();          // best-effort; truncates if no room

    Bluefruit.Advertising.setInterval(fast ? ADV_ITVL_FAST_MIN : ADV_ITVL_STANDBY_MIN,
                                      fast ? ADV_ITVL_FAST_MAX : ADV_ITVL_STANDBY_MAX);
    Bluefruit.Advertising.setFastTimeout(0);
    if (!Bluefruit.connected()) Bluefruit.Advertising.start(0);
}

// ---- Mesh scan (observer) ----------------------------------------------------
static bool scanning      = false;   // scanner running
static bool relaying      = false;   // currently re-advertising a relayed packet
static uint32_t relay_until_ms   = 0;
static uint32_t last_seq_ms      = 0;
static uint32_t own_hold_until_ms = 0;  // own beacon owed airtime until here

// Scan duty per state. The scanner now runs in BOTH states:
//  - STANDBY: a low-duty "WAKE SNIFF" — long enough to catch a neighbour that's
//    already in SOS (an ACTIVE band advertises continuously at 100-150 ms, so a
//    160 ms window guarantees a hit each sniff). This is the minimum listening
//    cost that lets the SOS flood reach a SLEEPING band — the price of being
//    mesh-wakeable. The real power win comes with M5 light-sleep (the CPU sleeps
//    between sniffs); tune the duty there.
//  - ACTIVE: high duty for responsive relaying.
#define SCAN_ITVL_STANDBY 3200  // 2000 ms between sniffs (0.625 ms units)
#define SCAN_WIN_STANDBY  256   // 160 ms sniff window (~8% duty)
#define SCAN_ITVL_ACTIVE  160   // 100 ms
#define SCAN_WIN_ACTIVE   80    // 50 ms (~50% duty)

// Runs in the Bluefruit task context (not loop()). Keep it short: classify the
// packet, update the dedup cache, and enqueue a relay. The actual relay TX
// (advertising switch) happens in loop().
static void scan_cb(ble_gap_evt_adv_report_t* report)
{
    uint8_t buf[31];
    uint8_t len = Bluefruit.Scanner.parseReportByType(
        report, BLE_GAP_AD_TYPE_MANUFACTURER_SPECIFIC_DATA, buf, sizeof(buf));

    // The wake-flood only needs bytes 0..6 (magic + state), which the legacy
    // 12-byte pre-mesh payload also carries — so a legacy band in SOS can wake
    // nRF52 neighbours too. The mesh header (relay path) needs at least 19.
    if (len >= MFR_LEN_LEGACY &&
        buf[0] == 0xFF && buf[1] == 0xFF &&
        buf[2] == 'B' && buf[3] == 'A' && buf[4] == 'N' && buf[5] == 'D') {

        uint8_t heard_state = buf[MFR_OFFSET_STATE];

        // --- WAKE FLOOD -------------------------------------------------------
        // A STANDBY band that hears ANY band already in SOS (state == ACTIVE)
        // joins the rescue. Once ACTIVE it advertises its own ACTIVE beacon,
        // which the wake-sniff on ITS neighbours catches — so the SOS ripples
        // outward hop by hop until the whole reachable chain is woken. No extra
        // packet type or dedup is needed: a woken band simply stays woken, so
        // the flood can't loop or storm. We do NOT relay in STANDBY; the
        // low-duty sniff only listens for this wake.
        if (band_state == BAND_STANDBY) {
            if (heard_state == BAND_ACTIVE) {
                last_active_neighbour_ms = millis();
                if (!sos_reset_inhibit) {
                    Serial.println("[mesh] heard an SOS neighbour -> WAKING (wake-flood)");
                    req_wake = true;        // loop() owns band_state; it promotes us
                }
            }
            Bluefruit.Scanner.resume();
            return;
        }

        // Awake (ACTIVE): relay the packet onward. Only ACTIVE (SOS) packets are
        // worth flooding — the wake spreads via the state byte, and only SOS
        // vitals need to reach the phone. Relaying STANDBY/INJECT payloads would
        // spawn phantom relay-only rows, waste airtime, and (because those bands
        // never bump their seq) get re-flooded every time the dedup ring wraps.
        if (heard_state != BAND_ACTIVE) {
            Bluefruit.Scanner.resume();
            return;
        }

        // Legacy 12-byte ACTIVE packet: it can wake us (handled above)
        // but carries no mesh header, so there is nothing to relay.
        if (len < MFR_LEN_MESH) {
            Bluefruit.Scanner.resume();
            return;
        }

        const uint8_t* orig = &buf[MFR_OFFSET_ORIG];
        uint8_t  boot = buf[MFR_OFFSET_BOOT];
        uint16_t seq  = (uint16_t)buf[MFR_OFFSET_SEQ] |
                        ((uint16_t)buf[MFR_OFFSET_SEQ + 1] << 8);
        uint8_t  hops = buf[MFR_OFFSET_HOPS];
        int      rssi = report->rssi;

        bool is_own = (orig[0] == my_id[0] && orig[1] == my_id[1] && orig[2] == my_id[2]);
        if (is_own) {
            // Our own beacon echoing back is silent noise; but if it comes back
            // with hops>0 a neighbour relayed it to us — log the loop being cut.
            if (hops > 0)
                MLOGF("[mesh] RX own relayed back seq=%u h=%u rssi=%d -> drop (loop prevented)\n",
                      seq, hops, rssi);
            Bluefruit.Scanner.resume();
            return;
        }

        // Mesh map (M7): a hop-0 life packet is a DIRECT radio link to that
        // band — record/refresh it in the neighbour table (broadcast as BNDN).
        // Before the dedup check on purpose: repeated adv events of the same
        // seq are extra RSSI samples, and the EMA should see them all.
        if (hops == 0) nbr_note(orig, rssi);

        if (seen_contains(orig, boot, seq)) {
            MLOGF("[mesh] RX dup  %02X%02X%02X seq=%u h=%u rssi=%d -> drop (already seen)\n",
                  orig[0], orig[1], orig[2], seq, hops, rssi);
            Bluefruit.Scanner.resume();
            return;
        }

        seen_add(orig, boot, seq);
        MLOGF("[mesh] RX new  %02X%02X%02X seq=%u h=%u rssi=%d\n",
              orig[0], orig[1], orig[2], seq, hops, rssi);

        if (hops < MESH_TTL_MAX) {
            buf[MFR_OFFSET_HOPS] = hops + 1;
            relay_enqueue(buf, len);
            MLOGF("[mesh]   -> queued relay as h=%u\n", hops + 1);
        } else {
            MLOGF("[mesh]   -> TTL reached (h=%u) -> no relay\n", hops);
        }
    }
    // --- IDENTITY FRAGMENT ("BNDI", M6b) -----------------------------------
    // Relayed exactly like a life packet: own-drop, dedup, TTL, backoff. Only
    // ACTIVE bands relay (the STANDBY sniff ignores fragments — they carry no
    // wake information), and the hidden-originator test role never relays.
    else if (len >= IDF_HDR_LEN + 1 && len <= IDF_MFR_MAX &&
             buf[0] == 0xFF && buf[1] == 0xFF &&
             buf[2] == 'B' && buf[3] == 'N' && buf[4] == 'D' && buf[5] == 'I') {
        if (band_state == BAND_ACTIVE && !g_hide_uuid) {
            const uint8_t* orig = &buf[IDF_OFFSET_ORIG];
            bool is_own = (orig[0] == my_id[0] && orig[1] == my_id[1] &&
                           orig[2] == my_id[2]);
            if (!is_own) {
                // Dedup key: fold (version, index) into the seq field behind a
                // 0xF000 marker nibble so fragment keys can't collide with life
                // seqs (a life seq only reaches 0xF000 after ~17 h of SOS, and
                // the 30 s entry expiry clears any freak overlap anyway). The
                // expiry is also what makes fragments re-relay every 30 s, so a
                // phone arriving mid-rescue still receives them through relays.
                uint16_t key = 0xF000 | ((uint16_t)buf[IDF_OFFSET_VER] << 4)
                                      | (buf[IDF_OFFSET_FRAG] & 0x0F);
                uint8_t boot = buf[IDF_OFFSET_BOOT];
                uint8_t hops = buf[IDF_OFFSET_HOPS];
                if (!seen_contains(orig, boot, key)) {
                    seen_add(orig, boot, key);
                    if (hops < MESH_TTL_MAX) {
                        buf[IDF_OFFSET_HOPS] = hops + 1;
                        relay_enqueue(buf, len);
                        MLOGF("[mesh] RX idfrag %02X%02X%02X v=%u %u/%u h=%u -> queued\n",
                              orig[0], orig[1], orig[2], buf[IDF_OFFSET_VER],
                              (buf[IDF_OFFSET_FRAG] & 0x0F) + 1,
                              buf[IDF_OFFSET_FRAG] >> 4, hops + 1);
                    }
                }
            }
        }
    }
    // --- NEIGHBOUR TABLE ("BNDN", M7 mesh map) -------------------------------
    // Relayed like everything else: own-drop, dedup (seq bumps per emission,
    // so every report is fresh), TTL, backoff. ACTIVE-only, like BNDI.
    else if (len >= NBN_HDR_LEN + 4 && len <= NBN_MFR_MAX &&
             buf[0] == 0xFF && buf[1] == 0xFF &&
             buf[2] == 'B' && buf[3] == 'N' && buf[4] == 'D' && buf[5] == 'N') {
        if (band_state == BAND_ACTIVE && !g_hide_uuid) {
            const uint8_t* orig = &buf[NBN_OFFSET_ORIG];
            bool is_own = (orig[0] == my_id[0] && orig[1] == my_id[1] &&
                           orig[2] == my_id[2]);
            if (!is_own) {
                // Dedup key marker nibble 0xE (life seqs live below it for the
                // first ~16 h of an SOS; frags use 0xF; the 30 s expiry clears
                // any freak overlap).
                uint16_t key  = 0xE000 | buf[NBN_OFFSET_SEQ];
                uint8_t  boot = buf[NBN_OFFSET_BOOT];
                uint8_t  hops = buf[NBN_OFFSET_HOPS];
                if (!seen_contains(orig, boot, key)) {
                    seen_add(orig, boot, key);
                    if (hops < MESH_TTL_MAX) {
                        buf[NBN_OFFSET_HOPS] = hops + 1;
                        relay_enqueue(buf, len);
                        MLOGF("[mesh] RX nbr %02X%02X%02X n=%u h=%u -> queued\n",
                              orig[0], orig[1], orig[2], buf[NBN_OFFSET_COUNT], hops + 1);
                    }
                }
            }
        }
    }

    Bluefruit.Scanner.resume();
}

// ---- State application -------------------------------------------------------
static void apply_state()
{
    applied_state = band_state;
    bool fast = (band_state != BAND_STANDBY);

    if (band_state == BAND_ACTIVE) {
        sos_reset_inhibit = false;
        sos_block_store(false);
        sos_store(true);
    } else if (band_state == BAND_STANDBY) {
        sos_store(false);
    }

    // State/BPM changes are semantic packet changes, so advance the producer
    // generation before publishing. In particular, ACTIVE BPM N -> STANDBY
    // BPM 0 must not reuse a sequence the app correctly rejects as a duplicate.
    life_generation_advance();

    // The sensor is intentionally shut down outside ACTIVE. Publish waiting
    // before constructing the state advert; never leak stale BPM or 0xFF from
    // the prior ACTIVE session into STANDBY/INJECT.
    if (band_state != BAND_ACTIVE) hr_publish_inactive();

    mfr_data[MFR_OFFSET_STATE] = (uint8_t)band_state;
    mfr_data[MFR_OFFSET_HOPS]  = 0;            // own beacon is always hop 0
    Bluefruit.setTxPower(fast ? TX_DBM_FAST : TX_DBM_STANDBY);
    if (band_state == BAND_INJECT) inject_entered_ms = millis();

    relaying = false;
    relayq_flush();   // pending relays from a previous state are stale by definition
    nbr_clear();      // neighbour links from a previous ACTIVE period are stale too
    start_adv_with(mfr_data, MFR_LEN);
    battery_adv_refresh = false; // the full state advert already carries the latest value

    // Scanner duty per state: a low-duty WAKE SNIFF in STANDBY (so the SOS flood
    // can reach a sleeping band) and a full-duty relay scan in ACTIVE. A hidden
    // originator (test leaf) and INJECT don't scan.
    if (scanning) { Bluefruit.Scanner.stop(); scanning = false; }
    if (!g_hide_uuid && band_state != BAND_INJECT) {
        if (band_state == BAND_ACTIVE)
            Bluefruit.Scanner.setInterval(SCAN_ITVL_ACTIVE, SCAN_WIN_ACTIVE);
        else
            Bluefruit.Scanner.setInterval(SCAN_ITVL_STANDBY, SCAN_WIN_STANDBY);
        Bluefruit.Scanner.start(0);
        scanning = true;
    }

    Serial.printf("[band_nrf52] state -> %s\n",
                  band_state == BAND_STANDBY ? "STANDBY" :
                  band_state == BAND_ACTIVE  ? "ACTIVE"  : "INJECT");
}

// ---- GATT callbacks ----------------------------------------------------------
static void cmd_write_cb(uint16_t, BLECharacteristic*, uint8_t* data, uint16_t len)
{
    if (len < 1) return;
    switch (data[0]) {
        case CMD_WAKE:    req_wake    = true; break;
        case CMD_STANDBY: req_standby = true; break;
        case CMD_BLINK:   ++find_me_request_generation; break;
        case CMD_INJECT:  req_inject   = true; break;  // SOS lockout applied in loop()
    }
}

static void connect_cb(uint16_t)             { Serial.println("[band_nrf52] central connected"); }
static void disconnect_cb(uint16_t, uint8_t) { Serial.println("[band_nrf52] central disconnected"); }

// ---- Feedback state machine (non-blocking) -----------------------------------
static void feedback_update()
{
    const uint32_t now = millis();
    const band_state_t state = band_state;

    // Explicit user commands take priority over autonomous low-battery
    // feedback. Request generations are the only cross-context state; the
    // loop-owned windows cannot swallow a concurrent command while expiring.
    const uint32_t test_tone_generation = test_tone_request_generation;
    const bool test_tone_active = test_tone_window.update(now, test_tone_generation);
    const uint32_t find_me_generation = find_me_request_generation;
    const bool find_me_active = find_me_window.update(now, find_me_generation);

    const bool low_battery_on = low_battery_warning.update(
        now,
        battery_has_sample,
        mfr_data[MFR_OFFSET_BATTERY],
        state == BAND_ACTIVE,
        find_me_active || test_tone_active);

    if (test_tone_active) {
        feedback_apply(255);
        return;
    }

    if (find_me_active) {
        feedback_apply(find_me_window.outputOn(now) ? 255 : 0);
        return;
    }

    if (low_battery_warning.burstActive()) {
        // Claim both the on and off phases so the INJECT strobe/chirp cannot
        // fill the intended gaps and collapse three distinct beeps into noise.
        feedback_apply(low_battery_on ? 255 : 0);
        return;
    }

    switch (state) {
        case BAND_STANDBY:
            feedback_apply(0);
            break;
        case BAND_ACTIVE:
#if defined(BAND_PIEZO_PIN) || defined(BAND_ACTIVE_BUZZER_PIN)
            // SOS must not produce the autonomous battery warning or a steady
            // tone. The development LED retains its established dim SOS state.
            feedback_apply(0);
#else
            feedback_apply(LED_DIM_LEVEL);
#endif
            break;
        case BAND_INJECT: {
            const bool on = ((now / LED_STROBE_HALF_MS) & 1U) == 0U;
            feedback_apply(on ? 255 : 0);
            break;
        }
    }
}

// ---- Periodic tick (counter notify) ------------------------------------------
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

    // Keep the legacy one-byte age for older apps, and always carry the full
    // uint32 little-endian measurement age in bytes 19..22. The accumulator is
    // independent of millis() wrap and saturates rather than ever becoming a
    // dangerously false recent value. UINT32_MAX means no completed reading.
    hr_measurement_clock.observe(now);
    mfr_data[MFR_OFFSET_BEAT_AGE] = hr_measurement_clock.legacyAgeSeconds();
    const uint32_t measurement_age_s = hr_measurement_clock.ageSeconds();
    for (uint8_t i = 0; i < 4; ++i) {
        mfr_data[MFR_OFFSET_MEASUREMENT_AGE + i] =
            (uint8_t)((measurement_age_s >> (8U * i)) & 0xFFU);
    }

    // STANDBY and INJECT intentionally publish a static BPM 0. Refresh their
    // existing liveness counter on the low-rate tick (10 s in STANDBY, 1 s in
    // INJECT) so the app can confirm that a newer state-transition generation is
    // live after relaunch/stale gaps. Keep the generation itself stable here so
    // peers' sequence-based dedup does not create a new relay flood every tick.
    // ACTIVE rebuilds from its one-second heart scheduler.
    if (band_state != BAND_ACTIVE) {
        if (!Bluefruit.connected() && !relaying) start_adv_with(mfr_data, MFR_LEN);
    }

    char buf[16];
    int n = snprintf(buf, sizeof(buf), "#%lu", (unsigned long)counter32);
    if (n < 0) n = 0;
    if (n > (int)sizeof(buf)) n = (int)sizeof(buf);
    counterChr.write((uint8_t*)buf, n);
    counterChr.notify((uint8_t*)buf, n);
}

// ---- Serial control / status -------------------------------------------------
static void print_status()
{
    const char* hr_mode = band_state != BAND_ACTIVE ? "inactive" :
        !hr_measurement_schedule.windowActive() ? "resting" :
        hr_health.canSample()
            ? (hr_health.sensorConfirmed() ? "sampling" : "probation")
            : (hr_health.sensorConfirmed() ? "recovering" : "fault");
    Serial.printf("[status] %s state=%s%s id=%02X%02X%02X boot=%u seq=%u identity=%s(v%u) hr=%s bpm=%u hr_mode=%s scanning=%d hr_age_s=%lu",
                  band_name,
                  band_state == BAND_STANDBY ? "STANDBY" :
                  band_state == BAND_ACTIVE  ? "ACTIVE"  : "INJECT",
                  g_hide_uuid ? " (HIDDEN ORIGINATOR)" : "",
                  my_id[0], my_id[1], my_id[2], boot_id, own_seq,
                  identity_len ? "present" : "empty", identity_ver,
                  hr_health.sensorConfirmed() ? "on" : "off",
                  mfr_data[MFR_OFFSET_BPM], hr_mode, scanning,
                  (unsigned long)hr_measurement_clock.ageSeconds());
    if (battery_has_sample) {
        const uint32_t millivolts = battery_microvolts / 1000UL;
        const uint16_t raw_soc_hundredths =
            soteria::max17048::socHundredthsFromRaw(battery_raw_soc);
        Serial.printf(
                      " battery=%u%% voltage=%lu.%03luV "
                      "raw_soc=%u.%02u%% "
                      "raw_soc_hex=0x%04X max17048=0x%04X "
                      "battery_age_ms=%lu battery_failures=%u",
                      mfr_data[MFR_OFFSET_BATTERY],
                      (unsigned long)(millivolts / 1000UL),
                      (unsigned long)(millivolts % 1000UL),
                      (unsigned)(raw_soc_hundredths / 100U),
                      (unsigned)(raw_soc_hundredths % 100U),
                      (unsigned)battery_raw_soc,
                      max17048_version,
                      (unsigned long)(millis() - battery_last_success_ms),
                      (unsigned)battery_read_failures);
    } else {
        Serial.printf(" battery=unknown max17048=%s failures=%u",
                      max17048_detected ? "detected" : "unavailable",
                      battery_read_failures);
    }
    Serial.printf(" hr_i2c_failures=%lu hr_last=%c@%02X:%u/%u/e%lX hr_strikes=%u hr_sample_failures=%u i2c_timeouts=%lu",
                  (unsigned long)hr_i2c_failure_count,
                  hr_last_failure_kind ? (char)hr_last_failure_kind : '-',
                  hr_last_failure_reg,
                  hr_last_failure_status,
                  hr_last_failure_expected,
                  (unsigned long)hr_last_failure_error_source,
                  hr_health.faultStrikes(),
                  hr_health.consecutiveSampleFailures(),
                  (unsigned long)shared_i2c_timeout_count);
    Serial.printf(" feedback=%s pin=D%u output=%s test_tone=%s",
                  FEEDBACK_MODE,
                  (unsigned)FEEDBACK_PIN,
                  last_feedback > 0 ? "on" : "off",
                  test_tone_window.active() ? "active" : "idle");
    Serial.println();
}

static void handle_serial()
{
    while (Serial.available()) {
        int c = Serial.read();
        switch (c) {
            case 'w': g_hide_uuid = false; req_wake = true; break;
            case 'o': g_hide_uuid = true;  req_wake = true; break; // hidden originator
            case 's': g_hide_uuid = false; req_standby = true; break;
            case 'b': ++find_me_request_generation; break;
            case 't': ++test_tone_request_generation; break;
            case 'i': if (band_state != BAND_ACTIVE) { band_state = BAND_INJECT; g_hide_uuid = false; adv_dirty = true; } break;
            case '?': print_status(); break;
            default:  break;   // ignore newlines etc.
        }
    }
}

// ---- Setup / loop ------------------------------------------------------------
void setup()
{
    Serial.begin(115200);

    // Preload the output latch LOW before enabling the MOSFET-gate pin so an
    // active-buzzer build cannot chirp during GPIO direction setup.
    digitalWrite(FEEDBACK_PIN, LOW);
    pinMode(FEEDBACK_PIN, OUTPUT);
    feedback_apply(0);

    // I²C for the MAX30102 (M3). Bus-only init — the sensor itself is probed
    // on demand from hr_update(), so a missing/unplugged sensor at boot
    // doesn't disable HR (it hot-plugs). Pins come from -D HR_SDA_PIN /
    // -D HR_SCL_PIN (Feather-map Arduino numbers; platformio.ini sets 29/28 =
    // P0.17/P0.20 for the ProMicro header); without the flags the Feather
    // variant default SDA = P0.12 / SCL = P0.11 applies.
#if defined(HR_SDA_PIN) && defined(HR_SCL_PIN)
    Wire.setPins(HR_SDA_PIN, HR_SCL_PIN);
#endif
    Wire.begin();
    Wire.setClock(400000);

    InternalFS.begin();
    sos_load();

    // Enable BOTH peripheral (GATT for the apps) and central (scanner for the
    // mesh relay): begin(prph_count, central_count).
    Bluefruit.begin(1, 1);
    Bluefruit.autoConnLed(false);
    Bluefruit.Periph.setConnectCallback(connect_cb);
    Bluefruit.Periph.setDisconnectCallback(disconnect_cb);

    uint8_t mac[6];
    Bluefruit.getAddr(mac);
    my_id[0] = mac[2]; my_id[1] = mac[1]; my_id[2] = mac[0];   // matches name suffix
    snprintf(band_name, sizeof(band_name), "SOTE-%02X%02X%02X", mac[2], mac[1], mac[0]);
    Bluefruit.setName(band_name);

    randomSeed(micros() ^ ((uint32_t)mac[0] << 16 | mac[1] << 8 | mac[2]));
    boot_id = (uint8_t)random(1, 256);    // 1..255 (avoid 0 as a sentinel)

    mfr_data[MFR_OFFSET_ORIG + 0] = my_id[0];
    mfr_data[MFR_OFFSET_ORIG + 1] = my_id[1];
    mfr_data[MFR_OFFSET_ORIG + 2] = my_id[2];
    mfr_data[MFR_OFFSET_BOOT]     = boot_id;

    // GATT: service + 3 characteristics.
    bandSvc.begin();

    counterChr.setProperties(CHR_PROPS_READ | CHR_PROPS_NOTIFY);
    counterChr.setPermission(SECMODE_OPEN, SECMODE_NO_ACCESS);
    counterChr.setMaxLen(16);
    counterChr.begin();
    counterChr.write((uint8_t*)"#0", 2);

    // Write-with-response ONLY — the shared contract exposes plain "write";
    // don't widen it here without updating all consumers.
    cmdChr.setProperties(CHR_PROPS_WRITE);
    cmdChr.setPermission(SECMODE_NO_ACCESS, SECMODE_OPEN);
    cmdChr.setMaxLen(1);
    cmdChr.setWriteCallback(cmd_write_cb);
    cmdChr.begin();

    idChr.setProperties(CHR_PROPS_READ | CHR_PROPS_WRITE);
    idChr.setPermission(SECMODE_OPEN, SECMODE_OPEN);
    idChr.setMaxLen(IDENTITY_MAX);
    idChr.setReadAuthorizeCallback(id_read_authorize_cb, false);
    idChr.setWriteAuthorizeCallback(id_write_authorize_cb, false);
    idChr.setWriteCallback(id_write_cb);
    idChr.begin();
    identity_load();
    identity_publish_attr();

    // Scanner (observer). Passive scan — we only need the primary advert's mfr
    // (which carries the state byte the wake-flood keys on + the relay payload).
    // Interval/window are set per-state by apply_state(), which also starts it:
    // a low-duty wake sniff in STANDBY, full-duty relay scan in ACTIVE.
    Bluefruit.Scanner.setRxCallback(scan_cb);
    Bluefruit.Scanner.restartOnDisconnect(true);
    Bluefruit.Scanner.useActiveScan(false);
    Bluefruit.Scanner.filterRssi(-95);

    Bluefruit.Advertising.restartOnDisconnect(true);
    apply_state();   // persisted state → advertising + matching scanner duty
    battery_advertising_live = true;

    // Leave optional battery telemetry unknown during setup. loop() performs the
    // first probe after the 5 s retry gate, comfortably beyond the MAX17048's
    // first-SOC-after-POR interval, without delaying persisted state or BLE.

    Serial.printf("[band_nrf52] M6 wake-flood mesh up: %s (identity %s)\n",
                  band_name, identity_len ? "present" : "empty");
    Serial.println("[band_nrf52] SOS spreads automatically: wake one band (SOS/'w') and it wakes its");
    Serial.println("[band_nrf52]   neighbours hop-by-hop. keys: w=wake(SOS) s=standby b=blink i=inject");
    Serial.println("[band_nrf52]   o=hidden-originator(test) ?=status   Reset SOS with Soteria Inject RESET.");
}

void loop()
{
    handle_serial();

    // Apply pending state-change requests. loop() is the SOLE writer of
    // band_state, so no BLE-task callback can race the transitions below.
    // Order matters: process standby first, then wake, so an SOS (CMD_WAKE or a
    // wake-flood promotion) wins over a stale standby request; inject last, and
    // only when not ACTIVE (the SOS lockout).
    if (req_standby) {
        req_standby = false;
        if (band_state == BAND_ACTIVE) {
            sos_reset_inhibit = true;
            last_active_neighbour_ms = millis();
            sos_block_store(true);
        }
        band_state = BAND_STANDBY;
    }
    if (req_wake) {
        // Publish the in-RAM lock before filesystem work so a concurrent GATT
        // callback cannot authorize identity mutation during the transition.
        band_state = BAND_ACTIVE;
        req_wake = false;
        sos_reset_inhibit = false;
        sos_block_store(false);
    }
    if (req_inject)  { req_inject  = false; if (band_state != BAND_ACTIVE) band_state = BAND_INJECT; }

    if (band_state == BAND_STANDBY && sos_reset_inhibit &&
        (millis() - last_active_neighbour_ms) >= SOS_REARM_QUIET_MS) {
        sos_reset_inhibit = false;
        sos_block_store(false);
        Serial.println("[band_nrf52] SOS reset inhibit cleared after a quiet minute");
    }

    // Retry only a RAM↔LittleFS mismatch. Successful steady state returns
    // immediately, so this protects rescue durability without extra writes.
    uint32_t persist_now = millis();
    if ((persist_now - last_persist_retry_ms) >= PERSIST_RETRY_MS) {
        last_persist_retry_ms = persist_now;
        sos_store(band_state == BAND_ACTIVE);
        sos_block_store(sos_reset_inhibit);
    }

    // Persist a staged identity write outside the BLE callback context.
    if (id_write_pending) {
        id_write_pending = false;
        if (band_state == BAND_ACTIVE) {
            // SOS may have arrived after GATT authorization but before this
            // deferred flash transaction. The rescue lockout wins.
            Serial.println("[band_nrf52] identity write discarded: SOS became active");
        } else if (identity_store(id_pending, id_pending_len)) {
            identity_publish_attr();
            if (band_state == BAND_INJECT) band_state = BAND_STANDBY;
            adv_dirty = true;
        } else {
            // The authorize callback has already completed, so keep INJECT
            // visibly active and let the user retry rather than advertising a
            // successful volatile-only update.
            Serial.println("[band_nrf52] identity write not committed; retry injection");
        }
    }

    if (band_state != applied_state || adv_dirty) {
        adv_dirty = false;
        apply_state();
    }

    // Refresh a static STANDBY/INJECT payload without reapplying the whole
    // state machine (which would reset INJECT's ten-minute timeout and scanner).
    if (battery_adv_refresh) {
        if (band_state == BAND_ACTIVE) {
            battery_adv_refresh = false; // ACTIVE's own-beacon scheduler uses live mfr_data
        } else if (!Bluefruit.connected()) {
            battery_adv_refresh = false;
            hr_publish_inactive();
            start_adv_with(mfr_data, MFR_LEN);
        }
    }

    if (band_state == BAND_INJECT &&
        (millis() - inject_entered_ms) > INJECT_TIMEOUT_MS) {
        band_state = BAND_STANDBY;
    }

    // Mesh relay scheduling (ACTIVE only, and never while a phone is connected —
    // we don't want to swap the advert out from under a GATT session).
    if (band_state == BAND_ACTIVE && !Bluefruit.connected()) {
        uint32_t now = millis();
        bool relay_role = !g_hide_uuid;   // hidden originator only emits, never relays

        // End an in-flight train (relay or identity fragment) -> restore our own
        // beacon, and hold it on air for OWN_HOLD_MS (like the train held its
        // own window) so it actually transmits before the next train takes over.
        // NOT gated on relay_role: the hidden-originator role never relays but
        // DOES air identity-fragment trains, and must restore its beacon too.
        if (relaying && (int32_t)(now - relay_until_ms) >= 0) {
            relaying = false;
            own_hold_until_ms = now + OWN_HOLD_MS;
            start_adv_with(mfr_data, MFR_LEN);
        }

        if (!relaying) {
            // Own-beacon fairness: when this band's own life packet is due, it
            // takes priority over relays. Otherwise a band surrounded by several
            // ACTIVE neighbours would spend ~100% of airtime on 400 ms relay
            // trains and NEVER air its own hop-0 packet — so the phone (and
            // neighbours that would relay ITS vitals) would mark a live victim
            // unreachable. Reserving one own-beacon slot per OWN_SEQ_PERIOD_MS
            // caps relay airtime and guarantees the band stays visible.
            // own_hold enforces the slot's AIR TIME: without it the freshly
            // (re)started own advert would be replaced by the next ready relay
            // one loop pass (~5 ms) later — before a single adv event aired.
            bool own_due  = (now - last_seq_ms) >= OWN_SEQ_PERIOD_MS;
            bool own_hold = (int32_t)(now - own_hold_until_ms) < 0;
            // Starvation guarantee for the two lowest-priority emissions: a
            // well-connected mid-mesh band receives relayable packets faster
            // (~1/s per ACTIVE neighbour) than 400 ms trains drain them, so
            // its relay queue never empties — and the "queue empty" gaps that
            // BNDI/BNDN normally ride never happen. Radio-verified 2026-07-13:
            // in a 4-band SOS both mid-mesh bands aired ZERO BNDN/BNDI for a
            // full minute (the mesh map degraded to a star; identity stopped
            // travelling). Past these deadlines BNDI/BNDN preempt the relay
            // pick, exactly like own_due does for the life beacon; worst-case
            // cost under saturation is 2×250 ms of relay airtime per 5 s.
            bool ident_due = identity_len &&
                             (now - last_ident_ms) >= IDENT_GUARANTEE_MS;
            bool nbr_due   = (now - last_nbr_ms) >= NBR_GUARANTEE_MS;
            int  idx       = (relay_role && !own_due && !own_hold &&
                              !ident_due && !nbr_due) ? next_ready_relay(now) : -1;
            if (idx >= 0) {
                __DMB();   // pair with relay_enqueue: read slot after `used`
                relaying       = true;
                relay_until_ms = now + RELAY_TRAIN_MS;
#if MESH_LOG
                if (relayq[idx].mfr[3] == 'A')   // "BAND" life packet
                    MLOGF("[mesh] TX relay orig=%02X%02X%02X seq=%u h=%u (train %dms)\n",
                          relayq[idx].mfr[MFR_OFFSET_ORIG + 0],
                          relayq[idx].mfr[MFR_OFFSET_ORIG + 1],
                          relayq[idx].mfr[MFR_OFFSET_ORIG + 2],
                          (uint16_t)(relayq[idx].mfr[MFR_OFFSET_SEQ] |
                                     (relayq[idx].mfr[MFR_OFFSET_SEQ + 1] << 8)),
                          relayq[idx].mfr[MFR_OFFSET_HOPS], RELAY_TRAIN_MS);
                else                             // "BNDI" identity fragment
                    MLOGF("[mesh] TX relay idfrag orig=%02X%02X%02X %u/%u h=%u\n",
                          relayq[idx].mfr[IDF_OFFSET_ORIG + 0],
                          relayq[idx].mfr[IDF_OFFSET_ORIG + 1],
                          relayq[idx].mfr[IDF_OFFSET_ORIG + 2],
                          (relayq[idx].mfr[IDF_OFFSET_FRAG] & 0x0F) + 1,
                          relayq[idx].mfr[IDF_OFFSET_FRAG] >> 4,
                          relayq[idx].mfr[IDF_OFFSET_HOPS]);
#endif
                start_adv_with(relayq[idx].mfr, relayq[idx].len);
                relayq[idx].used = false;
            } else if (own_due) {
                // Emit a fresh own life packet (new seq) so neighbours always
                // have something new to flood, and the phone keeps seeing us.
                last_seq_ms = now;
                own_hold_until_ms = now + OWN_HOLD_MS;   // guarantee it airs
                life_generation_advance();
                mfr_data[MFR_OFFSET_HOPS] = 0;
                start_adv_with(mfr_data, MFR_LEN);
                MLOGF("[mesh] TX own beacon seq=%u\n", own_seq);
            } else if (!own_hold && identity_len &&
                       (now - last_ident_ms) >= IDENT_FRAG_PERIOD_MS) {
                // IDENTITY OVER MESH (M6b): air the next identity fragment as a
                // short train, then fall back to the life beacon. Low priority
                // — vitals relaying and the own beacon win the slot until the
                // IDENT_GUARANTEE_MS deadline (ident_due above) forces a turn;
                // identity is static data and can take its time. Note the
                // hidden-originator test role emits fragments too (it's the
                // "victim" in the relay demo — its identity travelling hop by
                // hop is exactly what we want to show).
                last_ident_ms = now;
                uint8_t total = ident_total_frags();
                if (ident_frag_idx >= total) ident_frag_idx = 0;
                uint8_t frag[IDF_MFR_MAX];
                uint8_t flen = ident_build_frag(ident_frag_idx, frag);
                ident_frag_idx = (uint8_t)((ident_frag_idx + 1) % total);
                relaying       = true;   // reuse the train mechanism: air the
                relay_until_ms = now + IDENT_TRAIN_MS;   // frag, then restore
                start_adv_with(frag, flen);
                MLOGF("[mesh] TX own idfrag v=%u %u/%u\n",
                      identity_ver, (frag[IDF_OFFSET_FRAG] & 0x0F) + 1, total);
            } else if (!own_hold && (now - last_nbr_ms) >= NBR_PERIOD_MS) {
                // MESH MAP (M7): air this band's neighbour table as a short
                // train. Lowest priority of all — it's meta-data about links,
                // not life data — but NBR_GUARANTEE_MS (nbr_due above) caps how
                // long relays can starve it. Skipped automatically when the
                // table is empty (e.g. hidden originator: no scan -> no nbrs);
                // the timer still resets then, so an empty table can't wedge
                // nbr_due permanently true and block relaying.
                last_nbr_ms = now;
                uint8_t pkt[NBN_MFR_MAX];
                uint8_t plen = nbr_build_pkt(pkt);
                if (plen) {
                    relaying       = true;
                    relay_until_ms = now + NBR_TRAIN_MS;
                    start_adv_with(pkt, plen);
                    MLOGF("[mesh] TX own nbr table n=%u seq=%u\n",
                          pkt[NBN_OFFSET_COUNT], pkt[NBN_OFFSET_SEQ]);
                }
            }
        }
    }

    battery_update(false);
    shared_i2c_apply_fault();
    hr_update();
    shared_i2c_apply_fault();
    tick();
    feedback_update();

    // Poll fast (5 ms) only where latency matters: ACTIVE/INJECT (relay backoff
    // timing, 10 Hz feedback) or an in-flight explicit feedback command. Idle
    // STANDBY relaxes to 50 ms; that still resolves each 100 ms battery phase.
    const bool feedback_busy = find_me_window.active() || test_tone_window.active();
    delay((band_state == BAND_STANDBY && !feedback_busy) ? 50 : 5);
}
