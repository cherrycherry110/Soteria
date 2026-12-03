/*
 * TWI/I2C library for nRF5x
 * Copyright (c) 2015 Arduino LLC. All rights reserved.
 * Copyright (c) 2016 Sandeep Mistry All right reserved.
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA  02110-1301  USA
 */

#if defined(NRF52) || defined(NRF52_SERIES)

extern "C" {
#include <string.h>
}

#include <Arduino.h>
#include <wiring_private.h>

#include "Wire.h"
#include "HRM-twim-timeout.h"

#include <Adafruit_TinyUSB.h> // for Serial

// Soteria safety patch over Adafruit nRF52 Arduino core 1.7.0 Wire_nRF52.cpp
// (upstream SHA-256 0fd5c77eedb088f9603847db55e9e5a1ec675566e89a09696c135170af795f87).
// The upstream master implementation busy-waits forever on TWIM events. This
// vendored translation unit supplies the complete TwoWire implementation, so
// the archive copy is not linked, and gives every shared-bus client a finite
// event deadline plus STOP/disable/bus-clear/reinitialization recovery.
// Soteria calls Wire only from the Arduino loop task after the scheduler starts;
// no ISR/BLE callback enters these waits, so micros()' RTOS-tick fallback advances.
// These deadlines ASSUME that fallback: the core's micros() switches to the DWT
// cycle counter (DWT->CYCCNT / 64, wrapping every 67 s) once dwt_enable() has
// been called, and a wait straddling that wrap would read as an instant timeout.
// setup() therefore keeps the DWT disabled before Wire.begin(). With the 1024 Hz
// RTOS tick the waits are also tick-coarse: 1000 µs really expires after two
// ticks (≈ 1.95 ms) and 5000 µs after six (≈ 5.9 ms) — finite, just coarser.
static const uint32_t HRM_TWIM_EVENT_TIMEOUT_US = 5000UL;
static const uint32_t HRM_TWIM_STOP_TIMEOUT_US = 1000UL;
static const uint32_t HRM_TWIM_DIAG_TIMEOUT = 0x80000000UL;
static volatile bool hrm_twim_timeout_latched = false;
static volatile uint32_t hrm_twim_last_error_source = 0;

bool hrm_twim::takeTimeout()
{
  const bool timed_out = hrm_twim_timeout_latched;
  hrm_twim_timeout_latched = false;
  return timed_out;
}

uint32_t hrm_twim::lastErrorSource()
{
  return hrm_twim_last_error_source;
}

enum HrmTwimWaitResult {
  HRM_TWIM_WAIT_EVENT,
  HRM_TWIM_WAIT_ERROR,
  HRM_TWIM_WAIT_TIMEOUT
};

static volatile uint32_t* pincfg_reg(uint32_t pin)
{
  NRF_GPIO_Type * port = nrf_gpio_pin_port_decode(&pin);
  return &port->PIN_CNF[pin];
}

static HrmTwimWaitResult hrm_wait_event_or_error(NRF_TWIM_Type* p_twim,
                                                  volatile uint32_t* event)
{
  const uint32_t started_us = micros();
  for (;;)
  {
    if (*event) return HRM_TWIM_WAIT_EVENT;
    if (p_twim->EVENTS_ERROR) return HRM_TWIM_WAIT_ERROR;
    if (hrm_twim::deadlineExpired(started_us, micros(), HRM_TWIM_EVENT_TIMEOUT_US))
    {
      return HRM_TWIM_WAIT_TIMEOUT;
    }
    yield();
  }
}

static bool hrm_wait_event(volatile uint32_t* event, uint32_t timeout_us)
{
  const uint32_t started_us = micros();
  while (!*event)
  {
    if (hrm_twim::deadlineExpired(started_us, micros(), timeout_us)) return false;
    yield();
  }
  return true;
}

static bool hrm_wait_pin_high(uint32_t pin)
{
  const uint32_t started_us = micros();
  while (!nrf_gpio_pin_read(pin))
  {
    if (hrm_twim::deadlineExpired(started_us, micros(), HRM_TWIM_STOP_TIMEOUT_US))
    {
      return false;
    }
    yield();
  }
  return true;
}

static void hrm_pin_i2c_input(uint32_t pin)
{
  *pincfg_reg(pin) = ((uint32_t)GPIO_PIN_CNF_DIR_Input       << GPIO_PIN_CNF_DIR_Pos)
                   | ((uint32_t)GPIO_PIN_CNF_INPUT_Connect  << GPIO_PIN_CNF_INPUT_Pos)
                   | ((uint32_t)GPIO_PIN_CNF_PULL_Pullup    << GPIO_PIN_CNF_PULL_Pos)
                   | ((uint32_t)GPIO_PIN_CNF_DRIVE_S0D1     << GPIO_PIN_CNF_DRIVE_Pos)
                   | ((uint32_t)GPIO_PIN_CNF_SENSE_Disabled << GPIO_PIN_CNF_SENSE_Pos);
}

static void hrm_pin_open_drain_output(uint32_t pin)
{
  *pincfg_reg(pin) = ((uint32_t)GPIO_PIN_CNF_DIR_Output      << GPIO_PIN_CNF_DIR_Pos)
                   | ((uint32_t)GPIO_PIN_CNF_INPUT_Connect  << GPIO_PIN_CNF_INPUT_Pos)
                   | ((uint32_t)GPIO_PIN_CNF_PULL_Pullup    << GPIO_PIN_CNF_PULL_Pos)
                   | ((uint32_t)GPIO_PIN_CNF_DRIVE_S0D1     << GPIO_PIN_CNF_DRIVE_Pos)
                   | ((uint32_t)GPIO_PIN_CNF_SENSE_Disabled << GPIO_PIN_CNF_SENSE_Pos);
}

static void hrm_twim_bus_clear(uint32_t pin_sda, uint32_t pin_scl)
{
  // Preload released levels before enabling output drive, avoiding a brief
  // low glitch from a stale GPIO OUT latch.
  nrf_gpio_pin_set(pin_sda);
  nrf_gpio_pin_set(pin_scl);
  hrm_pin_open_drain_output(pin_sda);
  hrm_pin_open_drain_output(pin_scl);
  delayMicroseconds(5);

  // Clock a slave out of a partial byte. A hard-low SCL cannot be repaired in
  // software; the finite pin wait simply lets the control loop continue.
  for (uint8_t pulse = 0; pulse < 9 && !nrf_gpio_pin_read(pin_sda); pulse++)
  {
    if (!hrm_wait_pin_high(pin_scl)) break;
    nrf_gpio_pin_clear(pin_scl);
    delayMicroseconds(5);
    nrf_gpio_pin_set(pin_scl);
    if (!hrm_wait_pin_high(pin_scl)) break;
    delayMicroseconds(5);
  }

  // Best-effort STOP: SDA low-to-released while SCL is released high.
  if (hrm_wait_pin_high(pin_scl))
  {
    nrf_gpio_pin_clear(pin_sda);
    delayMicroseconds(5);
    nrf_gpio_pin_set(pin_scl);
    if (hrm_wait_pin_high(pin_scl))
    {
      delayMicroseconds(5);
      nrf_gpio_pin_set(pin_sda);
      delayMicroseconds(5);
    }
  }

  hrm_pin_i2c_input(pin_scl);
  hrm_pin_i2c_input(pin_sda);
}

static void hrm_twim_abort_and_recover(NRF_TWIM_Type* p_twim,
                                        uint32_t pin_sda,
                                        uint32_t pin_scl,
                                        bool latch_timeout = true)
{
  const uint32_t frequency = p_twim->FREQUENCY;

  p_twim->EVENTS_STOPPED = 0;
  // The timeout may have occurred after SUSPENDED was cleared by the caller.
  // RESUME normalizes a potentially suspended state before STOP; Nordic's
  // TWIM error path uses this same task ordering.
  p_twim->TASKS_RESUME = 1;
  p_twim->TASKS_STOP = 1;
  (void)hrm_wait_event(&p_twim->EVENTS_STOPPED, HRM_TWIM_STOP_TIMEOUT_US);

  p_twim->ENABLE = (TWIM_ENABLE_ENABLE_Disabled << TWIM_ENABLE_ENABLE_Pos);
  p_twim->PSEL.SCL = 0xFFFFFFFFUL;
  p_twim->PSEL.SDA = 0xFFFFFFFFUL;
  p_twim->SHORTS = 0;
  p_twim->TXD.PTR = 0;
  p_twim->TXD.MAXCNT = 0;
  p_twim->RXD.PTR = 0;
  p_twim->RXD.MAXCNT = 0;
  p_twim->EVENTS_STOPPED = 0;
  p_twim->EVENTS_RXSTARTED = 0;
  p_twim->EVENTS_TXSTARTED = 0;
  p_twim->EVENTS_LASTRX = 0;
  p_twim->EVENTS_LASTTX = 0;
  p_twim->EVENTS_SUSPENDED = 0;
  p_twim->EVENTS_ERROR = 0;
  p_twim->ERRORSRC = p_twim->ERRORSRC;

  hrm_twim_bus_clear(pin_sda, pin_scl);

  p_twim->FREQUENCY = frequency;
  p_twim->PSEL.SCL = pin_scl;
  p_twim->PSEL.SDA = pin_sda;
  // Reconnect pins while disabled, then enable last. This avoids relying on
  // live PSEL reconfiguration and prevents recovery-time pin glitches.
  p_twim->ENABLE = (TWIM_ENABLE_ENABLE_Enabled << TWIM_ENABLE_ENABLE_Pos);
  if (latch_timeout)
  {
    hrm_twim_last_error_source = HRM_TWIM_DIAG_TIMEOUT;
    hrm_twim_timeout_latched = true;
  }
}

void hrm_twim::recoverBus(uint8_t sda_pin, uint8_t scl_pin)
{
  if (sda_pin >= PINS_COUNT || scl_pin >= PINS_COUNT) return;
  hrm_twim_abort_and_recover(NRF_TWIM0,
                             g_ADigitalPinMap[sda_pin],
                             g_ADigitalPinMap[scl_pin],
                             false);
}

class HrmTwimTerminalOps
{
public:
  HrmTwimTerminalOps(NRF_TWIM_Type* p_twim, uint32_t pin_sda, uint32_t pin_scl)
      : _p_twim(p_twim), _pin_sda(pin_sda), _pin_scl(pin_scl)
  {
  }

  bool errorEvent() const
  {
    return _p_twim->EVENTS_ERROR != 0;
  }

  void clearStopped()
  {
    _p_twim->EVENTS_STOPPED = 0x0UL;
  }

  void issueResume()
  {
    _p_twim->TASKS_RESUME = 0x1UL;
  }

  void issueStop()
  {
    _p_twim->TASKS_STOP = 0x1UL;
  }

  bool waitStopped()
  {
    return hrm_wait_event(&_p_twim->EVENTS_STOPPED, HRM_TWIM_STOP_TIMEOUT_US);
  }

  void recover()
  {
    hrm_twim_abort_and_recover(_p_twim, _pin_sda, _pin_scl);
  }

  uint32_t consumeError()
  {
    _p_twim->EVENTS_ERROR = 0x0UL;
    const uint32_t error = _p_twim->ERRORSRC;
    _p_twim->ERRORSRC = error;
    return error;
  }

private:
  NRF_TWIM_Type* _p_twim;
  uint32_t _pin_sda;
  uint32_t _pin_scl;
};

TwoWire::TwoWire(NRF_TWIM_Type * p_twim, NRF_TWIS_Type * p_twis, IRQn_Type IRQn, uint8_t pinSDA, uint8_t pinSCL)
{
  this->_p_twim = p_twim;
  this->_p_twis = p_twis;
  this->_IRQn = IRQn;
  this->_uc_pinSDA = g_ADigitalPinMap[pinSDA];
  this->_uc_pinSCL = g_ADigitalPinMap[pinSCL];
  transmissionBegun = false;
}

void TwoWire::begin(void) {
  //Main Mode
  master = true;

  *pincfg_reg(_uc_pinSCL) = ((uint32_t)GPIO_PIN_CNF_DIR_Input         << GPIO_PIN_CNF_DIR_Pos)
                           | ((uint32_t)GPIO_PIN_CNF_INPUT_Connect    << GPIO_PIN_CNF_INPUT_Pos)
                           | ((uint32_t)GPIO_PIN_CNF_PULL_Pullup      << GPIO_PIN_CNF_PULL_Pos)
                           | ((uint32_t)GPIO_PIN_CNF_DRIVE_S0D1       << GPIO_PIN_CNF_DRIVE_Pos)
                           | ((uint32_t)GPIO_PIN_CNF_SENSE_Disabled   << GPIO_PIN_CNF_SENSE_Pos);

  *pincfg_reg(_uc_pinSDA) = ((uint32_t)GPIO_PIN_CNF_DIR_Input         << GPIO_PIN_CNF_DIR_Pos)
                           | ((uint32_t)GPIO_PIN_CNF_INPUT_Connect    << GPIO_PIN_CNF_INPUT_Pos)
                           | ((uint32_t)GPIO_PIN_CNF_PULL_Pullup      << GPIO_PIN_CNF_PULL_Pos)
                           | ((uint32_t)GPIO_PIN_CNF_DRIVE_S0D1       << GPIO_PIN_CNF_DRIVE_Pos)
                           | ((uint32_t)GPIO_PIN_CNF_SENSE_Disabled   << GPIO_PIN_CNF_SENSE_Pos);

  _p_twim->FREQUENCY = TWIM_FREQUENCY_FREQUENCY_K100;
  _p_twim->PSEL.SCL = _uc_pinSCL;
  _p_twim->PSEL.SDA = _uc_pinSDA;
  _p_twim->ENABLE = (TWIM_ENABLE_ENABLE_Enabled << TWIM_ENABLE_ENABLE_Pos);

  NVIC_ClearPendingIRQ(_IRQn);
  NVIC_SetPriority(_IRQn, 3);
  NVIC_EnableIRQ(_IRQn);
}

void TwoWire::begin(uint8_t address) {
  //Secondary mode
  master = false;

  *pincfg_reg(_uc_pinSCL) = ((uint32_t)GPIO_PIN_CNF_DIR_Input        << GPIO_PIN_CNF_DIR_Pos)
                          | ((uint32_t)GPIO_PIN_CNF_INPUT_Disconnect << GPIO_PIN_CNF_INPUT_Pos)
                          | ((uint32_t)GPIO_PIN_CNF_PULL_Disabled    << GPIO_PIN_CNF_PULL_Pos)
                          | ((uint32_t)GPIO_PIN_CNF_DRIVE_S0S1       << GPIO_PIN_CNF_DRIVE_Pos)
                          | ((uint32_t)GPIO_PIN_CNF_SENSE_Disabled   << GPIO_PIN_CNF_SENSE_Pos);

  *pincfg_reg(_uc_pinSDA) = ((uint32_t)GPIO_PIN_CNF_DIR_Input        << GPIO_PIN_CNF_DIR_Pos)
                          | ((uint32_t)GPIO_PIN_CNF_INPUT_Disconnect << GPIO_PIN_CNF_INPUT_Pos)
                          | ((uint32_t)GPIO_PIN_CNF_PULL_Disabled    << GPIO_PIN_CNF_PULL_Pos)
                          | ((uint32_t)GPIO_PIN_CNF_DRIVE_S0S1       << GPIO_PIN_CNF_DRIVE_Pos)
                          | ((uint32_t)GPIO_PIN_CNF_SENSE_Disabled   << GPIO_PIN_CNF_SENSE_Pos);

  _p_twis->ADDRESS[0] = address;
  _p_twis->CONFIG = TWIS_CONFIG_ADDRESS0_Msk;
  _p_twis->PSEL.SCL = _uc_pinSCL;
  _p_twis->PSEL.SDA = _uc_pinSDA;

  _p_twis->ORC = 0xff;

  _p_twis->INTENSET = TWIS_INTEN_STOPPED_Msk | TWIS_INTEN_ERROR_Msk | TWIS_INTEN_WRITE_Msk | TWIS_INTEN_READ_Msk;

  NVIC_ClearPendingIRQ(_IRQn);
  NVIC_SetPriority(_IRQn, 3);
  NVIC_EnableIRQ(_IRQn);

  _p_twis->ENABLE = (TWIS_ENABLE_ENABLE_Enabled << TWIS_ENABLE_ENABLE_Pos);
}

void TwoWire::setClock(uint32_t baudrate) {
  if (master) {
    _p_twim->ENABLE = (TWIM_ENABLE_ENABLE_Disabled << TWIM_ENABLE_ENABLE_Pos);

    uint32_t frequency;

    if (baudrate <= 100000)
    {
      frequency = TWIM_FREQUENCY_FREQUENCY_K100;
    }
    else if (baudrate <= 250000)
    {
      frequency = TWIM_FREQUENCY_FREQUENCY_K250;
    }
    else
    {
      frequency = TWIM_FREQUENCY_FREQUENCY_K400;
    }

    _p_twim->FREQUENCY = frequency;
    _p_twim->ENABLE = (TWIM_ENABLE_ENABLE_Enabled << TWIM_ENABLE_ENABLE_Pos);
  }
}

void TwoWire::setPins(uint8_t pinSDA, uint8_t pinSCL)
{
    this->_uc_pinSDA = g_ADigitalPinMap[pinSDA];
    this->_uc_pinSCL = g_ADigitalPinMap[pinSCL];
}

void TwoWire::end() {
  if (master)
  {
    _p_twim->ENABLE = (TWIM_ENABLE_ENABLE_Disabled << TWIM_ENABLE_ENABLE_Pos);
  }
  else
  {
    _p_twis->ENABLE = (TWIS_ENABLE_ENABLE_Disabled << TWIS_ENABLE_ENABLE_Pos);
  }
}

uint8_t TwoWire::requestFrom(uint8_t address, size_t quantity, bool stopBit)
{
  const size_t bounded_quantity = hrm_twim::boundedRxQuantity(
      quantity, sizeof(rxBuffer._aucBuffer));
  if(bounded_quantity == 0)
  {
    return 0;
  }

  rxBuffer.clear();
  hrm_twim_last_error_source = 0;

  // A prior client/error must not satisfy this transaction's terminal waits.
  _p_twim->EVENTS_STOPPED = 0x0UL;
  _p_twim->EVENTS_RXSTARTED = 0x0UL;
  _p_twim->EVENTS_LASTRX = 0x0UL;
  _p_twim->EVENTS_SUSPENDED = 0x0UL;
  _p_twim->EVENTS_ERROR = 0x0UL;
  const uint32_t stale_error = _p_twim->ERRORSRC;
  _p_twim->ERRORSRC = stale_error;

  _p_twim->ADDRESS = address;
  _p_twim->RXD.PTR = (uint32_t)rxBuffer._aucBuffer;
  _p_twim->RXD.MAXCNT = bounded_quantity;
  // LASTRX is only the boundary at which the final byte starts. Under BLE
  // preemption, issuing STOP or SUSPEND later in software lets another byte
  // arrive after EasyDMA is full and raises OVERRUN. Arm both clean terminal
  // actions in hardware before starting RX; error paths still force STOP.
  _p_twim->SHORTS = stopBit ? TWIM_SHORTS_LASTRX_STOP_Msk
                            : TWIM_SHORTS_LASTRX_SUSPEND_Msk;
  _p_twim->TASKS_RESUME = 0x1UL;
  _p_twim->TASKS_STARTRX = 0x1UL;

  if (hrm_wait_event_or_error(_p_twim, &_p_twim->EVENTS_RXSTARTED) ==
      HRM_TWIM_WAIT_TIMEOUT)
  {
    hrm_twim_abort_and_recover(_p_twim, _uc_pinSDA, _uc_pinSCL);
    return 0;
  }
  _p_twim->EVENTS_RXSTARTED = 0x0UL;

  if (hrm_wait_event_or_error(_p_twim, &_p_twim->EVENTS_LASTRX) ==
      HRM_TWIM_WAIT_TIMEOUT)
  {
    hrm_twim_abort_and_recover(_p_twim, _uc_pinSDA, _uc_pinSCL);
    return 0;
  }
  _p_twim->EVENTS_LASTRX = 0x0UL;

  const bool transfer_error = _p_twim->EVENTS_ERROR != 0;
  const bool stop_issued = hrm_twim::shouldIssueStop(stopBit, transfer_error);
  if (stop_issued)
  {
    if (transfer_error)
    {
      // Disable an as-yet-unfired LASTRX shortcut before forcing terminal
      // STOP. LASTRX_SUSPEND may already have fired before software observed
      // ERROR; STOP is invalid while suspended, so normalize through RESUME.
      _p_twim->SHORTS = 0;
      if (!_p_twim->EVENTS_STOPPED)
      {
        _p_twim->TASKS_RESUME = 0x1UL;
        _p_twim->TASKS_STOP = 0x1UL;
      }
    }
    if (!hrm_wait_event(&_p_twim->EVENTS_STOPPED, HRM_TWIM_STOP_TIMEOUT_US))
    {
      hrm_twim_abort_and_recover(_p_twim, _uc_pinSDA, _uc_pinSCL);
      return 0;
    }
    _p_twim->EVENTS_STOPPED = 0x0UL;
  }
  else
  {
    // LASTRX_SUSPEND was pre-armed before STARTRX, so the bus is already
    // contained at the final-byte boundary; only the bounded event wait remains.
    if (!hrm_wait_event(&_p_twim->EVENTS_SUSPENDED, HRM_TWIM_STOP_TIMEOUT_US))
    {
      hrm_twim_abort_and_recover(_p_twim, _uc_pinSDA, _uc_pinSCL);
      return 0;
    }
    _p_twim->EVENTS_SUSPENDED = 0x0UL;
  }

  HrmTwimTerminalOps terminal_ops(_p_twim, _uc_pinSDA, _uc_pinSCL);
  const hrm_twim::TerminalFinalizeResult terminal =
      hrm_twim::finalizeTerminal(terminal_ops, stop_issued, transfer_error);
  _p_twim->SHORTS = 0;
  if (!terminal.completed) return 0;
  if (terminal.transfer_error) {
    hrm_twim_last_error_source = terminal.error_source;
  }

  const size_t safe_amount = hrm_twim::validatedRxAmount(
      _p_twim->RXD.AMOUNT, bounded_quantity, terminal.transfer_error);
  rxBuffer._iHead = (int)safe_amount;

  return (uint8_t)safe_amount;
}

uint8_t TwoWire::requestFrom(uint8_t address, size_t quantity)
{
  return requestFrom(address, quantity, true);
}

void TwoWire::beginTransmission(uint8_t address) {
  // save address of target and clear buffer
  txAddress = address;
  txBuffer.clear();

  transmissionBegun = true;
}

// Errors:
//  0 : Success
//  1 : Data too long
//  2 : NACK on transmit of address
//  3 : NACK on transmit of data
//  4 : Other error
uint8_t TwoWire::endTransmission(bool stopBit)
{
  transmissionBegun = false;
  hrm_twim_last_error_source = 0;

  // Start I2C transmission
  _p_twim->ADDRESS = txAddress;

  // just in case twi is stopped by bus error such as secondary device reset/stalled without replying ACK/NACK
  // A prior client/error must not satisfy this transaction's terminal waits —
  // the same clearing requestFrom() does. It closes the one path that could
  // leave a stale event latched: a repeated-start read (stopBit=false) whose
  // LASTRX_SUSPEND short fired before the transfer errored.
  _p_twim->EVENTS_STOPPED = 0x0UL;
  _p_twim->EVENTS_TXSTARTED = 0x0UL;
  _p_twim->EVENTS_LASTTX = 0x0UL;
  _p_twim->EVENTS_SUSPENDED = 0x0UL;
  _p_twim->EVENTS_ERROR = 0x0UL;
  const uint32_t stale_error = _p_twim->ERRORSRC;
  _p_twim->ERRORSRC = stale_error;
  _p_twim->TASKS_RESUME = 0x1UL;

  _p_twim->TXD.PTR = (uint32_t)txBuffer._aucBuffer;
  _p_twim->TXD.MAXCNT = txBuffer.available();

  _p_twim->TASKS_STARTTX = 0x1UL;

  if (hrm_wait_event_or_error(_p_twim, &_p_twim->EVENTS_TXSTARTED) ==
      HRM_TWIM_WAIT_TIMEOUT)
  {
    hrm_twim_abort_and_recover(_p_twim, _uc_pinSDA, _uc_pinSCL);
    return 4;
  }
  _p_twim->EVENTS_TXSTARTED = 0x0UL;

  if (txBuffer.available()) {
    if (hrm_wait_event_or_error(_p_twim, &_p_twim->EVENTS_LASTTX) ==
        HRM_TWIM_WAIT_TIMEOUT)
    {
      hrm_twim_abort_and_recover(_p_twim, _uc_pinSDA, _uc_pinSCL);
      return 4;
    }
  }
  _p_twim->EVENTS_LASTTX = 0x0UL;

  const bool transfer_error = _p_twim->EVENTS_ERROR != 0;
  const bool stop_issued = hrm_twim::shouldIssueStop(stopBit, transfer_error);
  if (stop_issued)
  {
    _p_twim->TASKS_STOP = 0x1UL;
    if (!hrm_wait_event(&_p_twim->EVENTS_STOPPED, HRM_TWIM_STOP_TIMEOUT_US))
    {
      hrm_twim_abort_and_recover(_p_twim, _uc_pinSDA, _uc_pinSCL);
      return 4;
    }
    _p_twim->EVENTS_STOPPED = 0x0UL;
  }
  else
  {
    _p_twim->TASKS_SUSPEND = 0x1UL;
    if (!hrm_wait_event(&_p_twim->EVENTS_SUSPENDED, HRM_TWIM_STOP_TIMEOUT_US))
    {
      hrm_twim_abort_and_recover(_p_twim, _uc_pinSDA, _uc_pinSCL);
      return 4;
    }
    _p_twim->EVENTS_SUSPENDED = 0x0UL;
  }

  HrmTwimTerminalOps terminal_ops(_p_twim, _uc_pinSDA, _uc_pinSCL);
  const hrm_twim::TerminalFinalizeResult terminal =
      hrm_twim::finalizeTerminal(terminal_ops, stop_issued, transfer_error);
  if (!terminal.completed) return 4;

  if (terminal.transfer_error)
  {
    const uint32_t error = terminal.error_source;
    hrm_twim_last_error_source = error;

    if (error == TWIM_ERRORSRC_ANACK_Msk)
    {
      return 2;
    }
    else if (error == TWIM_ERRORSRC_DNACK_Msk)
    {
      return 3;
    }
    else
    {
      return 4;
    }
  }

  return 0;
}

uint8_t TwoWire::endTransmission()
{
  return endTransmission(true);
}

size_t TwoWire::write(uint8_t ucData)
{
  // No writing, without begun transmission or a full buffer
  if ( !transmissionBegun || txBuffer.isFull() )
  {
    return 0 ;
  }

  txBuffer.store_char( ucData ) ;

  return 1 ;
}

size_t TwoWire::write(const uint8_t *data, size_t quantity)
{
  //Try to store all data
  for(size_t i = 0; i < quantity; ++i)
  {
    //Return the number of data stored, when the buffer is full (if write return 0)
    if(!write(data[i]))
      return i;
  }

  //All data stored
  return quantity;
}

int TwoWire::available(void)
{
  return rxBuffer.available();
}

int TwoWire::read(void)
{
  return rxBuffer.read_char();
}

int TwoWire::peek(void)
{
  return rxBuffer.peek();
}

void TwoWire::flush(void)
{
  // Do nothing, use endTransmission(..) to force
  // data transfer.
}

void TwoWire::onReceive(void(*function)(int))
{
  onReceiveCallback = function;
}

void TwoWire::onRequest(void(*function)(void))
{
  onRequestCallback = function;
}

void TwoWire::onService(void)
{
  if (_p_twis->EVENTS_WRITE)
  {
    _p_twis->EVENTS_WRITE = 0x0UL;

    receiving = true;

    rxBuffer.clear();

    _p_twis->RXD.PTR = (uint32_t)rxBuffer._aucBuffer;
    _p_twis->RXD.MAXCNT = hrm_twim::boundedRxQuantity(
        sizeof(rxBuffer._aucBuffer), sizeof(rxBuffer._aucBuffer));

    _p_twis->TASKS_PREPARERX = 0x1UL;
  }

  if (_p_twis->EVENTS_READ)
  {
    _p_twis->EVENTS_READ = 0x0UL;

    receiving = false;
    transmissionBegun = true;

    txBuffer.clear();

    if (onRequestCallback)
    {
      onRequestCallback();
    }

    transmissionBegun = false;

    _p_twis->TXD.PTR = (uint32_t)txBuffer._aucBuffer;
    _p_twis->TXD.MAXCNT = txBuffer.available();

    _p_twis->TASKS_PREPARETX = 0x1UL;
  }

  if (_p_twis->EVENTS_STOPPED)
  {
    _p_twis->EVENTS_STOPPED = 0x0UL;

    if (receiving)
    {
      const size_t safe_rx_amount = hrm_twim::boundedRxQuantity(
          _p_twis->RXD.AMOUNT, sizeof(rxBuffer._aucBuffer));

      rxBuffer._iHead = (int)safe_rx_amount;

      if (onReceiveCallback)
      {
        onReceiveCallback((int)safe_rx_amount);
      }
    }
  }

  if (_p_twis->EVENTS_ERROR)
  {
    _p_twis->EVENTS_ERROR = 0x0UL;

    uint32_t error = _p_twis->ERRORSRC;
    _p_twis->ERRORSRC = error;

    _p_twis->TASKS_STOP = 0x1UL;
  }
}

#if WIRE_INTERFACES_COUNT > 0
TwoWire Wire(NRF_TWIM0, NRF_TWIS0, SPIM0_SPIS0_TWIM0_TWIS0_SPI0_TWI0_IRQn, PIN_WIRE_SDA, PIN_WIRE_SCL);

extern "C"
{
  void SPIM0_SPIS0_TWIM0_TWIS0_SPI0_TWI0_IRQHandler(void)
  {
    #if CFG_SYSVIEW
    SEGGER_SYSVIEW_RecordEnterISR();
    #endif

    Wire.onService();

    #if CFG_SYSVIEW
    SEGGER_SYSVIEW_RecordExitISR();
    #endif
  }
}
#endif

#if WIRE_INTERFACES_COUNT > 1
TwoWire Wire1(NRF_TWIM1, NRF_TWIS1, SPIM1_SPIS1_TWIM1_TWIS1_SPI1_TWI1_IRQn, PIN_WIRE1_SDA, PIN_WIRE1_SCL);

extern "C"
{
  void SPIM1_SPIS1_TWIM1_TWIS1_SPI1_TWI1_IRQHandler(void)
  {
    #if CFG_SYSVIEW
    SEGGER_SYSVIEW_RecordEnterISR();
    #endif

    Wire1.onService();

    #if CFG_SYSVIEW
    SEGGER_SYSVIEW_RecordExitISR();
    #endif
  }
}
#endif

#endif // NRF52_SERIES
