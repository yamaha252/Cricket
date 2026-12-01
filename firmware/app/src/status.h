/* SPDX-License-Identifier: MIT */
/* Beacon state shared by the advertising sets and the GATT service (docs/protocol.md). */
#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <zephyr/sys/util.h>
#include <zephyr/toolchain.h>

#define CRICKET_COMPANY_ID  0xFFFF /* Bluetooth SIG value reserved for tests */
#define CRICKET_PROTO_VER   0x02

enum cricket_mode {
	MODE_ON_DRONE = 0,
	MODE_ESCALATE = 1,
	MODE_ALARM = 2,
	MODE_BEACON = 3,
	MODE_STANDBY = 4,
	MODE_LOW_BAT = 5,
	MODE_SHIP = 6,
};

#define FLAG_VIN       BIT(0) /* 5 V from the flight controller present */
#define FLAG_CHARGING  BIT(1)
#define FLAG_POS_VALID BIT(2) /* latitude/longitude hold a GPS fix */
#define FLAG_BUZZING   BIT(3)
#define FLAG_WAS_ARMED BIT(4) /* armed when 5 V was lost */
#define FLAG_IMPACT    BIT(5) /* impact shortly before 5 V was lost */
#define FLAG_DFU       BIT(6) /* DFU window open: SMP accepts firmware */
#define FLAG_PAIRING   BIT(7) /* pairing window open: a new phone may bond */

/* Second flag byte */
#define FLAG2_MSP       BIT(0) /* the flight controller answers MSP */
#define FLAG2_FLYING    BIT(1) /* armed by MSP, or motors running: radio quiet unless the RC link is lost */
#define FLAG2_UNOWNED   BIT(2) /* no phone bonded yet: pairing needs no button */
#define FLAG2_SEARCH    BIT(3) /* search mode: advertising every 100 ms */
#define FLAG2_TEST      BIT(4) /* trial alarm running */
#define FLAG2_LINK_WARN BIT(5) /* ESCALATE only for the missing RC link: unplugging the battery ends it */
#define FLAG2_PRE_LOW   BIT(6) /* the tag battery was low when 5 V came, and has not charged up since */

struct cricket_payload {
	uint16_t company;
	uint8_t version;
	uint32_t id;
	uint8_t mode;
	uint8_t flags;
	uint16_t battery_mv;
	int8_t rssi_1m;
	uint16_t mode_minutes;
	int32_t lat_e7;
	int32_t lon_e7;
	uint16_t pos_age_s; /* seconds since the fix, 0xFFFF: none or older than 18 h */
	uint8_t flags2;
} __packed;

/* Flags 3 + manufacturer data 2 + 25 = 30 of 31 bytes of legacy advertising */
BUILD_ASSERT(sizeof(struct cricket_payload) == 25, "payload must fit legacy advertising");

void status_init(void);
uint32_t status_id(void);
enum cricket_mode status_mode(void);
void status_set_mode(enum cricket_mode mode);
void status_update_flags(uint8_t set, uint8_t clear);
/* Returns true if the second flag byte changed. */
bool status_update_flags2(uint8_t set, uint8_t clear);
uint8_t status_flags2(void);
void status_set_battery(uint16_t mv);
void status_set_position(int32_t lat_e7, int32_t lon_e7);
void status_build(struct cricket_payload *out);
const char *status_mode_name(enum cricket_mode mode);
