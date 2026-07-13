// ESP32-C3 "band" peripheral. Same firmware runs on every board; identity is
// derived at boot from the chip's BLE MAC, so flashing any ESP32-C3 yields a
// unique device without per-board build flags.
//
// Two operating states:
//   STANDBY (initial) — LED off, low BLE TX power, slow advertising. The band
//                       can still be discovered, but everything that draws
//                       current is off or attenuated.
//   ACTIVE            — LED dim (LEDC PWM), max BLE TX power, fast advertising.
//                       Entered by writing CMD_WAKE to the command char.
//
// The app can also trigger a brief LED blink (CMD_BLINK) as a "find this
// specific band" affordance.

#include <stdio.h>
#include <string.h>

#include "esp_log.h"
#include "esp_bt.h"
#include "esp_mac.h"
#include "esp_pm.h"
#include "esp_timer.h"
#include "nvs.h"
#include "nvs_flash.h"

// Flip to 0 in platformio.ini (-DBAND_LIGHT_SLEEP=0) to build a debug variant
// with the always-on CPU baseline restored. Useful when chasing a bug that
// might be sleep-related — A/B against this build before suspecting deeper
// firmware issues.
#ifndef BAND_LIGHT_SLEEP
#define BAND_LIGHT_SLEEP 1
#endif

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "driver/gpio.h"
#include "driver/ledc.h"
#include "driver/i2c_master.h"

#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "host/ble_hs.h"
#include "host/util/util.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"

static const char *TAG = "band";

// Advertised name = "BAND-" + last 3 hex bytes of the BLE MAC, e.g.
// "BAND-A1B2C3". 11 chars → 13 bytes in the adv packet, well within the
// 31-byte budget (3 flags + 13 name + 13 mfr = 29).
#define DEVICE_NAME_MAX 16
static char device_name[DEVICE_NAME_MAX];

// On-board LED is GPIO 8, active-low. Driven by LEDC PWM (8-bit):
//   duty 0   = full on
//   duty 245 = dim (~4% on — visible in a dark room, easy on the battery)
//   duty 255 = off
#define LED_GPIO        GPIO_NUM_8
#define LED_DUTY_OFF    255
#define LED_DUTY_DIM    245
#define LED_DUTY_ON     0

#define BLINK_TOGGLE_MS 100
#define BLINK_TOTAL_MS  10000

// INJECT-mode "I'm awake, write to me!" indicator. Half the toggle period of
// the find-me blink so the two patterns are visually distinct — find-me reads
// as a steady pulse, INJECT reads as a strobe.
#define INJECT_BLINK_TOGGLE_MS 50

// Single-byte commands written to CMD_UUID.
#define CMD_WAKE        0x01
#define CMD_BLINK       0x02
#define CMD_STANDBY     0x03
#define CMD_INJECT      0x04   // enter INJECT — used by the InjectorApp to make
                               // identity writes responsive without lighting the
                               // LED or starting the HR sensor

#define TX_POWER_LOW    ESP_PWR_LVL_N12
#define TX_POWER_HIGH   ESP_PWR_LVL_P9

// INJECT is a setup-only "radio hot, everything else cold" state: same fast
// adv + high TX power as ACTIVE so the InjectorApp can connect and write the
// wearer's identity in well under a second, but the LED stays off and the HR
// sensor stays in shutdown (no medical purpose during setup, no battery cost).
// The band auto-returns to STANDBY on a successful identity write or after a
// no-activity timeout (see INJECT_TIMEOUT_MS).
typedef enum { BAND_STANDBY, BAND_ACTIVE, BAND_INJECT } band_state_t;
static volatile band_state_t band_state           = BAND_STANDBY;
static volatile bool         blink_running        = false;
static volatile bool         inject_blink_running = false;

// Safety net: if the InjectorApp wakes a band into INJECT and then crashes /
// goes out of range without ever writing, the band must not stay wide-awake
// forever. notify_task watches the clock and drops back to STANDBY after this
// window of no INJECT-related write. 5 min is roomy enough for a human to
// fill the form at a normal pace, but short enough that an abandoned band
// only burns a few minutes of high-power adv before falling asleep again.
#define INJECT_TIMEOUT_MS  (5 * 60 * 1000)   // 5 minutes
static int64_t inject_deadline_us = 0;

// Custom 128-bit Service UUID  12345678-1234-5678-1234-56789abcdef0
static const ble_uuid128_t SVC_UUID = BLE_UUID128_INIT(
    0xf0, 0xde, 0xbc, 0x9a, 0x78, 0x56, 0x34, 0x12,
    0x78, 0x56, 0x34, 0x12, 0x78, 0x56, 0x34, 0x12);

// Read+Notify characteristic UUID  12345678-1234-5678-1234-56789abcdef1
static const ble_uuid128_t CHR_UUID = BLE_UUID128_INIT(
    0xf1, 0xde, 0xbc, 0x9a, 0x78, 0x56, 0x34, 0x12,
    0x78, 0x56, 0x34, 0x12, 0x78, 0x56, 0x34, 0x12);

// Write-only command characteristic UUID  12345678-1234-5678-1234-56789abcdef2
static const ble_uuid128_t CMD_UUID = BLE_UUID128_INIT(
    0xf2, 0xde, 0xbc, 0x9a, 0x78, 0x56, 0x34, 0x12,
    0x78, 0x56, 0x34, 0x12, 0x78, 0x56, 0x34, 0x12);

// Read+Write identity characteristic UUID  12345678-1234-5678-1234-56789abcdef3
// READ:  Returns the wearer's personal data, but only while the band is in
//        ACTIVE — in STANDBY the read is refused with READ_NOT_PERMITTED, so
//        the data stays on the device until a rescuer wakes it.
// WRITE: Accepted in any state. Used by the InjectorApp during band setup to
//        push the wearer's identity into NVS; the band remembers it across
//        reboots and power loss.
static const ble_uuid128_t ID_UUID = BLE_UUID128_INIT(
    0xf3, 0xde, 0xbc, 0x9a, 0x78, 0x56, 0x34, 0x12,
    0x78, 0x56, 0x34, 0x12, 0x78, 0x56, 0x34, 0x12);

// Pipe-delimited payload "name|age|gender[|birthday]". Loaded from NVS at boot
// (key "identity" in namespace "band"). Default is empty — the InjectorApp
// categorizes bands by whether they've been injected yet, and a hardcoded
// "Max Mustermann" fallback would have every fresh board self-report as
// already injected.
//
// 96 B is the negotiated MTU minus headers in the worst case — plenty of room
// for "Long First Name|123|feminine|YYYY-MM-DD" and then some.
#define IDENTITY_MAX 96
static char     identity_buf[IDENTITY_MAX] = "";
static uint16_t identity_len               = 0;

static const char IDENTITY_NVS_NS[]  = "band";
static const char IDENTITY_NVS_KEY[] = "identity";

static uint8_t  own_addr_type;
static uint16_t chr_val_handle;
static uint16_t curr_conn_handle = BLE_HS_CONN_HANDLE_NONE;

static char     chr_value[20];
static uint16_t chr_value_len;

// Manufacturer-specific "ping" payload (12 bytes). Adv packet uses
// 3 flags + 13 name + 14 mfr = 30 of the 31-byte legacy budget. The
// informational TX-power AD field was dropped earlier to make room for the
// battery byte — the radio's real TX power is still set per-state via
// esp_ble_tx_power_set(), so range is unaffected.
// Layout:
//   [0..1] company ID  = 0xFFFF (Bluetooth SIG "for testing / unassigned")
//   [2..5] magic       = "BAND" — fixed signature; iOS filters scans on this
//   [6]    state       = 0x00 STANDBY / 0x01 ACTIVE / 0x02 INJECT
//   [7]    BPM         = 0 (waiting/stale) | 1..254 (reading) | 0xFF (malfunction)
//   [8]    beat age    = seconds since last detected heartbeat (0..254),
//                        0xFF = no beat in this session yet
//   [9]    counter     = uint8_t — bumped each tick (rolls over), proves liveness
//   [10]   battery %   = 0..100 measured, 0xFF = unknown. TEMP: hardcoded to
//                        MFR_BATTERY_TEST until an ADC voltage divider is wired in.
//   [11]   id present  = 0 if NVS holds no identity (fresh / cleared), 1 if
//                        the band has been injected. Lets the InjectorApp
//                        categorize "Open" vs "Injected" bands passively
//                        without opening a connection per band.
//
// All "live" bytes are picked up by iOS via passive scan; no GATT connection
// is needed.
#define MFR_OFFSET_STATE             6
#define MFR_OFFSET_BPM               7
#define MFR_OFFSET_BEAT_AGE          8
#define MFR_OFFSET_COUNTER           9
#define MFR_OFFSET_BATTERY          10
#define MFR_OFFSET_IDENTITY_PRESENT 11
#define MFR_STATE_STANDBY    0x00
#define MFR_STATE_ACTIVE     0x01
#define MFR_STATE_INJECT     0x02

// Reserved BPM value meaning "sensor not responding". Real human heart rate
// never reaches 0xFF, so we can carve this out of the same byte without
// growing the adv payload. Anything 1..254 is a real reading; 0 = waiting.
#define MFR_BPM_MALFUNCTION 0xFF

// Sentinel for the beat-age byte: "no heartbeat detected in this session yet".
#define MFR_BEAT_AGE_NONE   0xFF

// TODO: replace with a real ADC reading off a voltage divider on the battery
// rail. 54 is a fixed placeholder so the iOS battery indicator has something
// visible to render during prototype testing. 0xFF is the "unknown" sentinel
// the iOS side already understands.
#define MFR_BATTERY_TEST    54

static uint8_t  mfr_data[12] = {
    0xFF, 0xFF, 'B', 'A', 'N', 'D',
    MFR_STATE_STANDBY,
    0,                   // BPM
    MFR_BEAT_AGE_NONE,   // beat age
    0,                   // counter
    MFR_BATTERY_TEST,    // battery % — HARDCODED until ADC is wired
    0,                   // identity present — 1 once identity_load_from_nvs
                         //                    or id_access_cb writes
};
static uint16_t ping_counter;

// ---------------------------------------------------------------------------
//  MAX30102 heart-rate sensor
//
//  Wiring on ESP32-C3 super mini:
//    SDA -> GPIO 4,  SCL -> GPIO 3,  VIN -> 3V3,  GND -> GND
//
//  Configured for SpO2 mode (RED + IR @ 100 Hz, 18-bit ADC). A FreeRTOS task
//  drains the on-chip FIFO and logs averaged raw samples for visual inspection
//  over USB serial. Peak detection / BPM extraction is a later step.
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
#define MAX_REG_LED1_PA      0x0C   // RED LED current
#define MAX_REG_LED2_PA      0x0D   // IR LED current
#define MAX_REG_PART_ID      0xFF

static i2c_master_bus_handle_t hr_bus = NULL;
static i2c_master_dev_handle_t hr_dev = NULL;

// True only while we have a verified, configured sensor on the bus. Any I²C
// failure clears it; the band leaving ACTIVE clears it too. hr_task watches
// the flag and re-probes + reconfigures on every ACTIVE entry, which is what
// makes the sensor hot-pluggable: unplug → silence → replug → readings
// resume within ~1 s with no user action.
static bool hr_present = false;

static void hr_reset_detect(void);

// Pulse-detection state. Reset whenever the finger leaves the sensor so a
// fresh contact doesn't carry stale intervals.
#define HR_PRESENCE_THRESHOLD    10000   // IR below this → no finger
#define HR_PEAK_MIN_AC           150     // min AC swing to count as a candidate
#define HR_PEAK_MIN_INTERVAL_MS  300     // > 200 BPM is physiologically implausible
#define HR_PEAK_MAX_INTERVAL_MS  2000    // < 30 BPM → likely a missed beat
#define HR_INTERVAL_HISTORY      5       // median over last N intervals

static int32_t  hr_dc;                          // DC baseline (EMA over IR)
static int64_t  hr_last_beat_us;
static int64_t  hr_peak_time_us;
static int32_t  hr_peak_ac;
static bool     hr_above;
static uint32_t hr_intervals[HR_INTERVAL_HISTORY];
static uint32_t hr_intervals_count;
static uint32_t hr_intervals_idx;
static uint32_t hr_bpm;                          // 0 when no contact / no lock

static esp_err_t
hr_read(uint8_t reg, uint8_t *buf, size_t len)
{
    return i2c_master_transmit_receive(hr_dev, &reg, 1, buf, len, 200);
}

static esp_err_t
hr_write(uint8_t reg, uint8_t val)
{
    uint8_t buf[2] = {reg, val};
    return i2c_master_transmit(hr_dev, buf, sizeof(buf), 200);
}

// Set up the I²C bus + device handle. Does not talk to the sensor — that's
// deferred to hr_probe() / hr_configure() inside the task, so a missing or
// disconnected sensor at boot doesn't permanently disable HR.
static bool
hr_init(void)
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

// Quick liveness check: does anything at MAX30102_ADDR respond with the
// expected PART_ID byte? Cheap enough to call once a second when retrying.
static bool
hr_probe(void)
{
    uint8_t part_id = 0;
    return hr_read(MAX_REG_PART_ID, &part_id, 1) == ESP_OK
        && part_id == MAX30102_PART_ID;
}

// Full register-level configure, leaving the chip in shutdown. Run on every
// fresh probe — a replugged sensor comes up with power-on defaults and needs
// the whole sequence again, not just a mode toggle.
static bool
hr_configure(void)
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

// Take the configured sensor out of shutdown and start sampling. Treated as a
// fresh session start: the "last beat" timestamp is wiped so the iOS-side
// timer starts at "no beat yet" rather than carrying state across sessions.
static bool
hr_wake(void)
{
    hr_reset_detect();
    hr_last_beat_us = 0;
    if (hr_write(MAX_REG_FIFO_WR_PTR, 0) != ESP_OK) return false;
    if (hr_write(MAX_REG_OVF_COUNTER, 0) != ESP_OK) return false;
    if (hr_write(MAX_REG_FIFO_RD_PTR, 0) != ESP_OK) return false;
    return hr_write(MAX_REG_MODE, 0x03) == ESP_OK;   // SHDN=0, SpO2 mode
}

// Best-effort: put the sensor back to sleep and wipe any leftover BPM.
// Failures are intentionally ignored — if the sensor was unplugged we still
// want to drop our local state.
static void
hr_sleep(void)
{
    hr_write(MAX_REG_MODE, 0x80);
    hr_reset_detect();
    hr_last_beat_us = 0;
}

// Insertion-sort small array in place. Used for median-of-N over the recent
// beat intervals — robust against the occasional missed/double beat.
static void
hr_sort(uint32_t *a, uint32_t n)
{
    for (uint32_t i = 1; i < n; i++) {
        uint32_t v = a[i];
        int j = (int)i - 1;
        while (j >= 0 && a[j] > v) { a[j+1] = a[j]; j--; }
        a[j+1] = v;
    }
}

static void
hr_reset_detect(void)
{
    // Note: hr_last_beat_us is intentionally NOT reset here. We want it to
    // survive transient "no finger" events and I²C glitches so the iOS-side
    // "seconds since last beat" timer keeps counting up across them. A full
    // wipe (new session) happens in hr_wake() / hr_sleep().
    hr_dc = 0;
    hr_peak_time_us = 0;
    hr_peak_ac = 0;
    hr_above = false;
    hr_intervals_count = 0;
    hr_intervals_idx = 0;
    hr_bpm = 0;
    mfr_data[MFR_OFFSET_BPM] = 0;
}

// Per-sample pulse detector. Tracks a slow EMA of the DC baseline, then looks
// for local maxima in (sample - DC). A beat is committed when AC falls past
// half the running peak — that hysteresis filters out small ripples without
// losing real peaks. Inter-beat intervals are filtered for plausibility and
// the median of the last few drives BPM.
static void
hr_process_sample(uint32_t ir)
{
    int64_t now_us = esp_timer_get_time();

    // Presence gate: on the raw sample, not the slow EMA, so a finger-off
    // event is detected immediately instead of after the EMA decays.
    if (ir < HR_PRESENCE_THRESHOLD) {
        if (hr_bpm != 0 || hr_dc != 0) {
            ESP_LOGI(TAG, "no finger");
            hr_reset_detect();
        }
        return;
    }

    // First sample after finger touch: seed EMA so we don't spend ~600 ms
    // catching up and trigger phantom beats during that window.
    if (hr_dc == 0) {
        hr_dc = (int32_t)ir;
        return;
    }

    // EMA: alpha = 1/64 → ~640 ms time constant at 100 Hz sample rate.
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
    if (ac >= hr_peak_ac / 2) return;   // still on the way down, not far enough

    // Commit the beat. We backdate it to when AC was at its local maximum.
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
            // Clamp at 254 — 255 is reserved for the malfunction sentinel.
            mfr_data[MFR_OFFSET_BPM] = (uint8_t)(hr_bpm > 254 ? 254 : hr_bpm);

            ESP_LOGI(TAG, "beat: interval=%4lu ms  peak_ac=%5ld  BPM=%3lu",
                     (unsigned long)interval_ms,
                     (long)hr_peak_ac,
                     (unsigned long)hr_bpm);
        }
    }
    hr_last_beat_us = hr_peak_time_us;
}

static void
hr_task(void *arg)
{
    uint64_t sum_ir = 0, sum_red = 0;
    uint32_t count = 0;
    while (1) {
        if (band_state != BAND_ACTIVE) {
            // STANDBY: shut the sensor down if we had it running, then idle.
            // We don't poll or probe in STANDBY — battery is the priority.
            if (hr_present) {
                hr_sleep();
                hr_present = false;
                ESP_LOGI(TAG, "HR sensor OFF");
            }
            sum_ir = sum_red = 0;
            count = 0;
            vTaskDelay(pdMS_TO_TICKS(500));
            continue;
        }

        // ACTIVE without a verified sensor: full probe + configure + wake.
        // Runs both on first ACTIVE entry and after a hot-plug recovery — a
        // replugged chip comes up at power-on defaults and needs reconfiguring.
        // Retry every second; signal the failure to iOS in the meantime.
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

        int avail = (int)((wr - rd) & 0x1F);
        if (avail == 0) continue;

        // SpO2 mode: each sample is 6 bytes (3 RED + 3 IR). FIFO depth is 32.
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
            uint32_t red = ((uint32_t)(buf[i]   & 0x03) << 16)
                         | ((uint32_t) buf[i+1]        <<  8)
                         |             buf[i+2];
            uint32_t ir  = ((uint32_t)(buf[i+3] & 0x03) << 16)
                         | ((uint32_t) buf[i+4]        <<  8)
                         |             buf[i+5];
            hr_process_sample(ir);
            sum_red += red;
            sum_ir  += ir;
            count++;
        }

        // Diagnostic dump at 10 Hz — enough to see a 1–2 Hz pulse oscillate
        // in the AC column. Drop the cadence way back once detection is solid.
        if (count >= 10) {
            uint32_t avg_ir = (uint32_t)(sum_ir / count);
            ESP_LOGI(TAG, "IR=%6lu  DC=%6ld  AC=%+5ld  BPM=%3lu",
                     (unsigned long)avg_ir,
                     (long)hr_dc,
                     (long)((int32_t)avg_ir - hr_dc),
                     (unsigned long)hr_bpm);
            sum_ir = sum_red = 0;
            count = 0;
        }
    }
}

// ---------------------------------------------------------------------------
//  Identity — derived from the BLE MAC so each board is unique with no build
//  flags. esp_read_mac() works as soon as efuse is readable, which is true
//  from the very start of app_main, so the name is known before NimBLE is up.
// ---------------------------------------------------------------------------

static void
init_device_name(void)
{
    uint8_t mac[6] = {0};
    esp_err_t err = esp_read_mac(mac, ESP_MAC_BT);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "esp_read_mac rc=%d, using fallback id", err);
    }
    snprintf(device_name, sizeof(device_name),
             "BAND-%02X%02X%02X", mac[3], mac[4], mac[5]);
    ESP_LOGI(TAG, "device name: %s", device_name);
}

// ---------------------------------------------------------------------------
//  LED — LEDC PWM, active-low
// ---------------------------------------------------------------------------

static void
led_set_duty(uint32_t duty)
{
    ledc_set_duty(LEDC_LOW_SPEED_MODE, LEDC_CHANNEL_0, duty);
    ledc_update_duty(LEDC_LOW_SPEED_MODE, LEDC_CHANNEL_0);
}

static void
led_init(void)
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
        .duty       = LED_DUTY_OFF,
        .hpoint     = 0,
    };
    ESP_ERROR_CHECK(ledc_channel_config(&ch));
}

static uint32_t
led_idle_duty(void)
{
    return band_state == BAND_ACTIVE ? LED_DUTY_DIM : LED_DUTY_OFF;
}

static void
blink_task(void *arg)
{
    const int toggles = BLINK_TOTAL_MS / BLINK_TOGGLE_MS;
    for (int i = 0; i < toggles; i++) {
        led_set_duty((i & 1) ? LED_DUTY_OFF : LED_DUTY_ON);
        vTaskDelay(pdMS_TO_TICKS(BLINK_TOGGLE_MS));
    }
    led_set_duty(led_idle_duty());
    blink_running = false;
    vTaskDelete(NULL);
}

static void
trigger_blink(void)
{
    // Allowed in every state. The "STANDBY must stay dark" rule applies to
    // *autonomous* behavior; a user-triggered locate-this-band blink lasting
    // ~10 s at ~50 % duty cycle costs well under 1 mAh and is the whole
    // point of the InjectorApp's ping button.
    if (blink_running) return;
    blink_running = true;
    ESP_LOGI(TAG, "blink");
    xTaskCreate(blink_task, "blink", 2048, NULL, 5, NULL);
}

// Strobe the LED while the band sits in INJECT, so the wearer/operator can
// tell at a glance that the band is awake and ready for an identity write.
// The find-me blink (blink_task) and this task can briefly coexist if the
// user wakes a band that's mid-find-me; we yield to it via the blink_running
// gate so they don't fight over the LED.
static void
inject_blink_task(void *arg)
{
    bool on = false;
    while (band_state == BAND_INJECT) {
        if (!blink_running) {
            on = !on;
            led_set_duty(on ? LED_DUTY_ON : LED_DUTY_OFF);
        }
        vTaskDelay(pdMS_TO_TICKS(INJECT_BLINK_TOGGLE_MS));
    }
    inject_blink_running = false;
    if (!blink_running) led_set_duty(led_idle_duty());
    vTaskDelete(NULL);
}

// ---------------------------------------------------------------------------
//  State transitions
// ---------------------------------------------------------------------------

static void
set_tx_power(esp_power_level_t lvl)
{
    esp_ble_tx_power_set(ESP_BLE_PWR_TYPE_DEFAULT, lvl);
    esp_ble_tx_power_set(ESP_BLE_PWR_TYPE_ADV, lvl);
}

// Re-arm advertising with the current mfr_data + adv interval. Safe to call
// only while no central is connected (NimBLE pauses peripheral advertising
// during a connection by default).
static void start_advertising(void);

static void
republish_adv(void)
{
    if (curr_conn_handle != BLE_HS_CONN_HANDLE_NONE) return;
    ble_gap_adv_stop();
    start_advertising();
}

static void
enter_standby(void)
{
    band_state = BAND_STANDBY;
    mfr_data[MFR_OFFSET_STATE] = MFR_STATE_STANDBY;
    mfr_data[MFR_OFFSET_BPM] = 0;
    mfr_data[MFR_OFFSET_BEAT_AGE] = MFR_BEAT_AGE_NONE;
    if (!blink_running) led_set_duty(LED_DUTY_OFF);
    set_tx_power(TX_POWER_LOW);
    // hr_task drives the sensor based on band_state. It'll see STANDBY on its
    // next iteration (<= 500 ms) and call hr_sleep() itself.
    republish_adv();
    ESP_LOGI(TAG, "-> STANDBY");
}

static void
enter_active(void)
{
    band_state = BAND_ACTIVE;
    mfr_data[MFR_OFFSET_STATE] = MFR_STATE_ACTIVE;
    mfr_data[MFR_OFFSET_BPM] = 0;     // clear stale reading; wait for a real one
    mfr_data[MFR_OFFSET_BEAT_AGE] = MFR_BEAT_AGE_NONE;
    if (!blink_running) led_set_duty(LED_DUTY_DIM);
    set_tx_power(TX_POWER_HIGH);
    republish_adv();
    ESP_LOGI(TAG, "-> ACTIVE");
}

// Radio-hot setup state. LED strobes fast (inject_blink_task) so it's visually
// distinct from STANDBY (off) and ACTIVE (steady dim). HR sensor stays asleep
// since hr_task gates its work on band_state == BAND_ACTIVE — INJECT is
// naturally quiet on that front. The 60 s deadline starts ticking here.
static void
enter_inject(void)
{
    band_state = BAND_INJECT;
    mfr_data[MFR_OFFSET_STATE] = MFR_STATE_INJECT;
    mfr_data[MFR_OFFSET_BPM] = 0;
    mfr_data[MFR_OFFSET_BEAT_AGE] = MFR_BEAT_AGE_NONE;
    set_tx_power(TX_POWER_HIGH);
    inject_deadline_us = esp_timer_get_time() + (int64_t)INJECT_TIMEOUT_MS * 1000;
    if (!inject_blink_running) {
        inject_blink_running = true;
        xTaskCreate(inject_blink_task, "inj_blink", 2048, NULL, 5, NULL);
    }
    republish_adv();
    ESP_LOGI(TAG, "-> INJECT");
}

// ---------------------------------------------------------------------------
//  GATT
// ---------------------------------------------------------------------------

static int
chr_access_cb(uint16_t conn_handle, uint16_t attr_handle,
              struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    if (ctxt->op == BLE_GATT_ACCESS_OP_READ_CHR) {
        return os_mbuf_append(ctxt->om, chr_value, chr_value_len) == 0
               ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
    }
    return BLE_ATT_ERR_UNLIKELY;
}

static int
cmd_access_cb(uint16_t conn_handle, uint16_t attr_handle,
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

    switch (cmd) {
    case CMD_WAKE:    enter_active();  break;
    case CMD_INJECT:
        // Same SOS lockout as the identity write: refuse to drop ACTIVE into
        // INJECT mid-rescue, since the only purpose of INJECT is to enable an
        // identity write. Quietly ignore from ACTIVE so a buggy app doesn't
        // get a write error and start retrying.
        if (band_state == BAND_ACTIVE) {
            ESP_LOGW(TAG, "CMD_INJECT ignored: band is in SOS mode");
            break;
        }
        enter_inject();
        break;
    case CMD_BLINK:   trigger_blink(); break;
    case CMD_STANDBY: enter_standby(); break;
    default:
        ESP_LOGW(TAG, "unknown cmd 0x%02x", cmd);
        break;
    }
    return 0;
}

// Pull the saved identity out of NVS into identity_buf, if one is present.
// Quietly leaves the compiled-in default in place if the key is missing
// (fresh board, NVS partition erased, etc.).
static void
identity_load_from_nvs(void)
{
    nvs_handle_t h;
    if (nvs_open(IDENTITY_NVS_NS, NVS_READONLY, &h) != ESP_OK) return;
    size_t len = sizeof(identity_buf);
    esp_err_t err = nvs_get_str(h, IDENTITY_NVS_KEY, identity_buf, &len);
    if (err == ESP_OK && len > 0) {
        // nvs_get_str's `len` includes the trailing NUL.
        identity_len = (uint16_t)(len - 1);
        ESP_LOGI(TAG, "identity loaded from NVS (%u B): %s",
                 (unsigned)identity_len, identity_buf);
    }
    nvs_close(h);
    mfr_data[MFR_OFFSET_IDENTITY_PRESENT] = (identity_len > 0) ? 1 : 0;
}

static void
identity_save_to_nvs(void)
{
    nvs_handle_t h;
    if (nvs_open(IDENTITY_NVS_NS, NVS_READWRITE, &h) != ESP_OK) {
        ESP_LOGW(TAG, "nvs_open failed; identity not persisted");
        return;
    }
    if (nvs_set_str(h, IDENTITY_NVS_KEY, identity_buf) == ESP_OK) {
        nvs_commit(h);
    }
    nvs_close(h);
}

static int
id_access_cb(uint16_t conn_handle, uint16_t attr_handle,
             struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    if (ctxt->op == BLE_GATT_ACCESS_OP_READ_CHR) {
        // Identity is only released in ACTIVE — STANDBY locks personal data on
        // the device. iOS surfaces the resulting error as "locked".
        if (band_state != BAND_ACTIVE) {
            return BLE_ATT_ERR_READ_NOT_PERMITTED;
        }
        return os_mbuf_append(ctxt->om, identity_buf, identity_len) == 0
               ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
    }

    if (ctxt->op == BLE_GATT_ACCESS_OP_WRITE_CHR) {
        // SOS lockout: while the band is in ACTIVE, refuse identity writes
        // outright. The wearer's data must not change underneath a rescue —
        // a stale-but-correct identity is far better for first responders
        // than a half-written or hostile new one. The InjectorApp's UI also
        // hides the Inject button in this state; this is the firmware-side
        // backstop for that promise.
        if (band_state == BAND_ACTIVE) {
            ESP_LOGW(TAG, "identity write refused: band is in SOS mode");
            return BLE_ATT_ERR_WRITE_NOT_PERMITTED;
        }

        uint16_t len = OS_MBUF_PKTLEN(ctxt->om);
        // Accept empty writes too — that's how the InjectorApp could
        // theoretically clear an identity. Reject only oversize payloads.
        if (len >= IDENTITY_MAX) {
            return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
        }
        if (ble_hs_mbuf_to_flat(ctxt->om, identity_buf, len, NULL) != 0) {
            return BLE_ATT_ERR_UNLIKELY;
        }
        identity_buf[len] = '\0';
        identity_len = len;
        mfr_data[MFR_OFFSET_IDENTITY_PRESENT] = (identity_len > 0) ? 1 : 0;
        identity_save_to_nvs();
        if (identity_len == 0) {
            ESP_LOGI(TAG, "identity cleared");
        } else {
            ESP_LOGI(TAG, "identity written (%u B): %s",
                     (unsigned)identity_len, identity_buf);
        }

        // INJECT exists only to make this write fast — same for clears.
        // Once NVS is updated, fall back to low-power adv. We can't trust
        // the InjectorApp to always send a follow-up CMD_STANDBY.
        if (band_state == BAND_INJECT) {
            enter_standby();
        }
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
// ---------------------------------------------------------------------------

static int gap_event(struct ble_gap_event *event, void *arg);

static void
start_advertising(void)
{
    // Primary adv: flags + complete name + tx power + ping payload.
    struct ble_hs_adv_fields fields = {0};
    fields.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;
    fields.name = (uint8_t *)device_name;
    fields.name_len = strlen(device_name);
    fields.name_is_complete = 1;
    fields.mfg_data = mfr_data;
    fields.mfg_data_len = sizeof(mfr_data);

    int rc = ble_gap_adv_set_fields(&fields);
    if (rc) { ESP_LOGE(TAG, "adv_set_fields rc=%d", rc); return; }

    struct ble_hs_adv_fields rsp = {0};
    rsp.uuids128 = (ble_uuid128_t *)&SVC_UUID;
    rsp.num_uuids128 = 1;
    rsp.uuids128_is_complete = 1;
    rc = ble_gap_adv_rsp_set_fields(&rsp);
    if (rc) { ESP_LOGE(TAG, "adv_rsp_set_fields rc=%d", rc); return; }

    struct ble_gap_adv_params adv_params = {
        .conn_mode = BLE_GAP_CONN_MODE_UND,
        .disc_mode = BLE_GAP_DISC_MODE_GEN,
    };
    // Units of 0.625 ms. ACTIVE and INJECT share the fast cadence — the
    // InjectorApp's identity write needs the same packet rate the rescuer's
    // app needs to track an SOS.
    //
    // STANDBY was originally 10 s, which left iOS only ~3 chances inside its
    // 30 s "unreachable" window — easy to blow through on inherent BLE adv
    // lossiness (channel collisions, central scan duty cycle, brief RF
    // interference) and the band would flicker in and out of the reachable
    // list. 3 s gives iOS ~10 chances per window without meaningfully moving
    // the battery needle (each adv event at -12 dBm is well under 1 µJ; the
    // CPU's idle current dwarfs the radio in this build).
    if (band_state == BAND_STANDBY) {
        adv_params.itvl_min = 4800;   // 3000 ms
        adv_params.itvl_max = 5120;   // 3200 ms
    } else {
        adv_params.itvl_min = 160;    // 100 ms — responsive while active/inject
        adv_params.itvl_max = 240;    // 150 ms
    }

    rc = ble_gap_adv_start(own_addr_type, NULL, BLE_HS_FOREVER,
                           &adv_params, gap_event, NULL);
    if (rc) ESP_LOGE(TAG, "adv_start rc=%d", rc);
}

static int
gap_event(struct ble_gap_event *event, void *arg)
{
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (event->connect.status == 0) {
            curr_conn_handle = event->connect.conn_handle;
            ESP_LOGI(TAG, "client connected; conn_handle=%d", curr_conn_handle);
        } else {
            ESP_LOGW(TAG, "connect failed; status=%d", event->connect.status);
            start_advertising();
        }
        return 0;

    case BLE_GAP_EVENT_DISCONNECT:
        ESP_LOGI(TAG, "client disconnected; reason=%d", event->disconnect.reason);
        curr_conn_handle = BLE_HS_CONN_HANDLE_NONE;
        start_advertising();
        return 0;

    case BLE_GAP_EVENT_SUBSCRIBE:
        ESP_LOGI(TAG, "subscribe: handle=%d cur_notify=%d",
                 event->subscribe.attr_handle,
                 event->subscribe.cur_notify);
        return 0;

    case BLE_GAP_EVENT_MTU:
        ESP_LOGI(TAG, "MTU update; conn=%d mtu=%d",
                 event->mtu.conn_handle, event->mtu.value);
        return 0;
    }
    return 0;
}

// ---------------------------------------------------------------------------
//  Tick task: bump counter, refresh ping payload, notify
// ---------------------------------------------------------------------------

static void
notify_task(void *arg)
{
    uint32_t counter = 0;
    while (1) {
        // STANDBY: 10 s — we don't do anything per tick, just yield CPU. The
        //          adv keeps running autonomously on the controller.
        // ACTIVE / INJECT: 1 s so BPM/state changes (and the INJECT timeout
        //                  check below) reach the air promptly.
        TickType_t period = (band_state == BAND_STANDBY)
                            ? pdMS_TO_TICKS(10000)
                            : pdMS_TO_TICKS(1000);
        vTaskDelay(period);

        // Safety net: if the InjectorApp left a band in INJECT and never
        // followed up, drop back to STANDBY before the radio drains the cell.
        if (band_state == BAND_INJECT
            && esp_timer_get_time() > inject_deadline_us) {
            ESP_LOGI(TAG, "INJECT idle timeout — returning to STANDBY");
            enter_standby();
            continue;
        }

        // STANDBY: nothing in mfr_data needs to change between ticks (HR
        // sensor is shut down, BPM=0, beat-age=0xFF, counter is cosmetic),
        // and no central reads the test chr while we're asleep. The
        // controller autonomously advertises at the 10 s interval set by
        // enter_standby(). Re-stopping and restarting adv on every host
        // tick like we do in ACTIVE/INJECT races with the controller's
        // pending adv event — packets about to ship get cancelled by the
        // stop, starving iOS of broadcasts and tripping its 30 s
        // unreachable threshold even when the band is sitting close by.
        if (band_state == BAND_STANDBY) {
            continue;
        }

        counter++;
        ping_counter = (uint16_t)counter;

        chr_value_len = snprintf(chr_value, sizeof(chr_value),
                                  "#%lu",
                                  (unsigned long)counter);

        mfr_data[MFR_OFFSET_COUNTER] = (uint8_t)ping_counter;

        // Seconds since the last detected heartbeat. 0xFF means "no beat in
        // this session yet". Capped at 254 to leave 0xFF free as a sentinel.
        if (hr_last_beat_us == 0) {
            mfr_data[MFR_OFFSET_BEAT_AGE] = MFR_BEAT_AGE_NONE;
        } else {
            int64_t age_us = esp_timer_get_time() - hr_last_beat_us;
            uint64_t age_s = age_us > 0 ? (uint64_t)age_us / 1000000ULL : 0;
            mfr_data[MFR_OFFSET_BEAT_AGE] =
                (age_s > 254) ? 254 : (uint8_t)age_s;
        }

        if (curr_conn_handle == BLE_HS_CONN_HANDLE_NONE) {
            // Re-arm advertising so the updated mfr payload (and the current
            // state's adv interval / tx power) are picked up.
            ble_gap_adv_stop();
            start_advertising();
            continue;
        }

        struct os_mbuf *om = ble_hs_mbuf_from_flat(chr_value, chr_value_len);
        if (om) {
            int rc = ble_gatts_notify_custom(curr_conn_handle,
                                             chr_val_handle, om);
            if (rc) ESP_LOGW(TAG, "notify rc=%d", rc);
        }
    }
}

// ---------------------------------------------------------------------------
//  Host wiring
// ---------------------------------------------------------------------------

static void
on_sync(void)
{
    int rc = ble_hs_id_infer_auto(0, &own_addr_type);
    if (rc) { ESP_LOGE(TAG, "infer_auto rc=%d", rc); return; }

    uint8_t addr[6];
    ble_hs_id_copy_addr(own_addr_type, addr, NULL);
    ESP_LOGI(TAG, "device address %02x:%02x:%02x:%02x:%02x:%02x",
             addr[5], addr[4], addr[3], addr[2], addr[1], addr[0]);

    // Boot into STANDBY: low TX power, LED off, slow advertising. enter_standby
    // already starts advertising via republish_adv(), so we don't call
    // start_advertising() a second time — that path would fail with
    // BLE_HS_EALREADY (rc=2) and just clutter the boot log.
    enter_standby();
    xTaskCreate(notify_task, "notify", 4096, NULL, 5, NULL);
}

static void
on_reset(int reason)
{
    ESP_LOGE(TAG, "BLE host reset; reason=%d", reason);
}

static void
host_task(void *param)
{
    ESP_LOGI(TAG, "BLE Host Task Started");
    nimble_port_run();
    nimble_port_freertos_deinit();
}

void
app_main(void)
{
    // ESP32-C3 USB Serial/JTAG re-enumerates after every reset, so any log
    // written in the first ~2 s is lost before the host monitor reattaches.
    // 3 s is the safe minimum we've seen reliably catch boot output.
    vTaskDelay(pdMS_TO_TICKS(3000));

    init_device_name();

#if BAND_LIGHT_SLEEP
    // Light-sleep config. Between FreeRTOS ticks (every task in this firmware
    // is vTaskDelay-driven, no busy loops) the scheduler can now clock-gate
    // the CPU; the BLE controller keeps advertising autonomously thanks to
    // CONFIG_BT_CTRL_MODEM_SLEEP. An incoming GATT write (CMD_WAKE, etc.) is
    // a wake source — latency is ~1 ms, well under any human-perceptible
    // delay. min_freq_mhz at 10 lets the chip drop to the slowest DFS step
    // when idle; max stays at the default 160 so ACTIVE-mode work is fast.
    const esp_pm_config_t pm_cfg = {
        .max_freq_mhz       = 160,
        .min_freq_mhz       = 10,
        .light_sleep_enable = true,
    };
    esp_err_t pm_rc = esp_pm_configure(&pm_cfg);
    if (pm_rc != ESP_OK) {
        ESP_LOGW(TAG, "esp_pm_configure rc=%d — running without light sleep",
                 pm_rc);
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

    // NVS is up — read any previously-injected identity into RAM. Must happen
    // before NimBLE registers the GATT services so the first read after a
    // reboot returns the persisted value, not the compiled-in default.
    identity_load_from_nvs();

    chr_value_len = snprintf(chr_value, sizeof(chr_value), "#0");

    ESP_ERROR_CHECK(nimble_port_init());

    ble_hs_cfg.reset_cb = on_reset;
    ble_hs_cfg.sync_cb  = on_sync;
    ble_hs_cfg.store_status_cb = ble_store_util_status_rr;

    // Register the standard GAP + GATT services. The latter publishes the
    // Service-Changed characteristic, which is how iOS finds out it needs to
    // refresh a cached GATT layout after the firmware adds/changes flags
    // (e.g. read-only → read+write on the identity char). Without this, iOS
    // can keep rejecting writes for hours with "Writing is not permitted"
    // even though the band now accepts them.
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
