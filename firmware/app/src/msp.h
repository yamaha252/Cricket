/* SPDX-License-Identifier: MIT */
/*
 * MSP v1 client to the flight controller (Betaflight, INAV): armed, BEEPER and
 * FAILSAFE modes and link loss from MSP_STATUS, the GPS fix and ground speed
 * from MSP_RAW_GPS; posted to modes.c as EV_MSP. The FC must run MSP on the UART
 * wired to the tag, 115200 baud. Where the board allows it the tag finds by
 * itself which of the two wires is TX and which is RX.
 */
#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

/* What the link looks like from the tag, for the setup screen of the app */
struct msp_diag {
	bool swapped;      /* TX and RX exchanged: the wires are soldered the other way round */
	bool answering;    /* a valid frame in the last 2 s */
	uint8_t gps_fix;   /* 0: none; meaningful when gps_sats is not 0xFF */
	uint8_t gps_sats;  /* 0xFF: the FC has not answered MSP_RAW_GPS */
	char variant[4];   /* "BTFL", "INAV"; zeros: not known */
	uint32_t rx_bytes; /* since polling started (5 V came) */
	uint32_t frames;   /* valid MSP frames among them */
};

#ifdef CONFIG_CRICKET_MSP
int msp_init(void);
/* Power the UART and start polling; call while 5 V is present. */
void msp_start(void);
/* Stop polling and suspend the UART so TX does not feed an unpowered FC. */
void msp_stop(void);
void msp_diag(struct msp_diag *out);
#else
static inline int msp_init(void) { return 0; }
static inline void msp_start(void) {}
static inline void msp_stop(void) {}
static inline void msp_diag(struct msp_diag *out)
{
	memset(out, 0, sizeof(*out));
	out->gps_sats = UINT8_MAX;
}
#endif
