/* SPDX-License-Identifier: MIT */
/*
 * Bonding with the owner's phone. New pairing is accepted only inside a
 * pairing window opened on the beacon (button hold 3 s, or the DFU hold at
 * power-up). A beacon with no bonded phone opens it by itself at power-up and
 * when 5 V comes, so the first phone needs no button. Bonds are stored in the settings partition and survive resets and
 * firmware updates. Control commands and SMP need an encrypted (bonded) link.
 */
#pragma once

#include <zephyr/bluetooth/addr.h>

int pair_init(void);
void pair_open(void);
/* No phone bonded yet: open a longer window (power-up, 5 V coming). */
void pair_open_if_unowned(void);
/* Remove every bond except this peer (owner lost or replaced a phone). */
void pair_forget_others(const bt_addr_le_t *keep);
