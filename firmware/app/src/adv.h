/* SPDX-License-Identifier: MIT */
/* Cricket advertising sets: Coded S8 (extended) and 1M (legacy), both connectable. */
#pragma once

#include <stdbool.h>
#include "status.h"

int adv_init(void);
/*
 * Set intervals for the mode; quiet on the drone (flying) silences the radio
 * (ELRS coexistence): advertising stops and connected phones are dropped.
 */
void adv_apply(enum cricket_mode mode, bool quiet);
/* Push current status into both sets' advertising data. */
void adv_refresh(void);
/* Re-read config.c settings (TX power, name, intervals) and restart the sets. */
void adv_reload(void);
void adv_stop_all(void);
/*
 * Search mode: someone is walking towards the beacon with a phone. Every set
 * that is on advertises every ADV_SEARCH_INTERVAL_MS for the given time
 * (at most ADV_SEARCH_MAX_S; 0 ends it), so the phone's signal reading follows
 * its movement. Ends when the radio goes quiet for a flight.
 */
#define ADV_SEARCH_INTERVAL_MS 100
#define ADV_SEARCH_MAX_S       (10 * 60)
void adv_search(uint16_t seconds);
/*
 * Pairing window open: every set that is on advertises at least every
 * ADV_PAIR_INTERVAL_MS, or a phone needs several of the slow standby
 * intervals to connect (17 s seen with 5 s on the DK, 2026-12-01).
 */
#define ADV_PAIR_INTERVAL_MS 250
void adv_pairing(bool open);
