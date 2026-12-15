# Soteria

**A low-cost, open-source wearable for locating survivors in collapsed buildings.**

Soteria is a bracelet that people wear in everyday life, plus an iPhone app for rescuers. If a
building collapses, rescue teams on site can use the app to wake the bands under the rubble. They
can then see who is trapped, whether each person still has a pulse, and roughly where they are.
It does not need cell networks, GPS or any pre-installed infrastructure.

Bachelor thesis project, BA Product Design, by Tom Pradella (2026), supervised by Nikolaos Koronis.

## How it works

- **The band** (nRF52840, Bluetooth Low Energy) sleeps almost all of its life and sends out a faint
  "I'm here" beacon every few seconds. A small solar cell tops up the battery during the day.
- **SOS:** a rescuer triggers SOS from the app. The band wakes up, and the alarm spreads from band
  to band through a mesh. Awake bands measure heart rate (MAX30102) every 10 minutes. They also
  relay each other's pulse, battery level and identity, so the phone can see bands that are out of
  its direct range.
- **Find mode** (rescuers) lists every band with signal strength, pulse, battery and who the
  wearer is. A band can be told to beep so rescuers can find it by sound. A localization map
  estimates each band's position while the rescuer walks the site. It combines the phone's
  movement (ARKit) with the changing Bluetooth signal strength and draws an honest uncertainty
  area around each estimate.
- **Inject mode** (setup) writes the wearer's details to the band: name, birthday, emergency
  contact and medical predispositions. The band only gives these out once it is in SOS, and it
  refuses any changes while an SOS is active.
- **Battery life comes first:** the design target is at least 96 hours in SOS on battery alone,
  since a person buried under rubble gets no sunlight.

## Repository layout

| Folder | Contents |
|---|---|
| `01_Band_nRF52/` | Band firmware (PlatformIO, Arduino / Adafruit Bluefruit), bench battery-life logs, and Python tools for sniffing the BLE mesh and plotting battery logs |
| `02_iOSApp/Soteria/` | The Soteria iOS app (SwiftUI, Find + Inject modes, Live Activity widget), plus an offline replay harness and the field-test logs used to validate the localization solver |
| `03_PrintFiles/` | STEP / 3MF files for the 3D-printed case and TPU gasket |
| `04_Electronics/` | KiCad schematic and design spec for the custom Ø 30 mm PCB (rev A), and the power roadmap |
| `05_CodeFlasher/` | A small macOS helper app for reading a band's status and flashing firmware over USB |

## Getting started

**Firmware:** install [PlatformIO](https://platformio.org), plug in the band over USB, then:

```sh
cd 01_Band_nRF52
pio run -e band_nrf52_active_buzzer -t upload
```

**iOS app:** open `02_iOSApp/Soteria/Soteria.xcodeproj` in Xcode and run it on a physical iPhone
(iOS 26.5+). Bluetooth and ARKit don't work in the simulator.

## Status

- Working prototype on an nRF52840 dev board with a MAX30102 sensor and a buzzer.
- The custom PCB schematic is finished; board layout has not started yet.
- Identity data is stored and sent unencrypted. Encryption is planned future work.

> **Disclaimer:** Soteria is a design research project with working prototypes. It is **not**
> certified rescue equipment or a medical device. All tests were done in normal, standing
> buildings, never under real rubble. It can only find people who wear a band, and a missing
> signal does not mean that nobody is inside.

## Further documentation

- [`AGENT.md`](AGENT.md): full technical reference (BLE protocol, state machine, mesh, app internals)
- [`CODEMAP.md`](CODEMAP.md): which file does what
- [`04_Electronics/SoteriaBand/DESIGN.md`](04_Electronics/SoteriaBand/DESIGN.md): PCB spec and bill of materials
- [`01_Band_nRF52/FieldLogs/POWER-CHANGELOG.md`](01_Band_nRF52/FieldLogs/POWER-CHANGELOG.md): each change and its measured effect on battery life

The code for the firmware and the app was written with the help of AI coding agents. The band's
design, the thesis book and the presentation were not.

## License

Released under the [MIT License](LICENSE). The one exception is
`01_Band_nRF52/src/HRM-Wire-timeout.cpp`, a modified copy of the Arduino / Adafruit nRF52 `Wire`
library. It stays under the GNU LGPL 2.1, as stated in its file header.
