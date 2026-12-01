/* SPDX-License-Identifier: MIT */
/* Button and flight-controller inputs, delivered as mode events. */
#pragma once

#include <stdbool.h>

int inputs_init(void);
bool inputs_vin_present(void);
/* TP4054 is charging the battery (CHRG_N low); false when the board has no such input. */
bool inputs_charging(void);
/* 5 V present and the charger reports the battery full; false on a board without charger status. */
bool inputs_charge_done(void);
/* Configure the user button to wake the chip from System OFF. */
void inputs_prepare_wakeup(void);
