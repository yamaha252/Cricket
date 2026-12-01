/* SPDX-License-Identifier: MIT */
#include "gatt.h"
#include "config.h"
#include "modes.h"
#include "msp.h"
#include "pair.h"
#include "status.h"

#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/uuid.h>
#include <zephyr/logging/log.h>
#include <zephyr/sys/byteorder.h>

LOG_MODULE_REGISTER(gatt, LOG_LEVEL_INF);

#define CRICKET_UUID(last) \
	BT_UUID_128_ENCODE(0x2083eb8d, 0x7651, 0x438b, 0xb7fb, 0x75aff5da9c00 | (last))

static const struct bt_uuid_128 svc_uuid = BT_UUID_INIT_128(CRICKET_UUID(0x00));
static const struct bt_uuid_128 status_uuid = BT_UUID_INIT_128(CRICKET_UUID(0x01));
static const struct bt_uuid_128 control_uuid = BT_UUID_INIT_128(CRICKET_UUID(0x02));
static const struct bt_uuid_128 settings_uuid = BT_UUID_INIT_128(CRICKET_UUID(0x03));
static const struct bt_uuid_128 owner_uuid = BT_UUID_INIT_128(CRICKET_UUID(0x04));
static const struct bt_uuid_128 diag_uuid = BT_UUID_INIT_128(CRICKET_UUID(0x05));

/* Bits of the first byte of the diagnostics characteristic */
#define DIAG_ANSWERING BIT(0)
#define DIAG_SWAPPED   BIT(1)
#define DIAG_GPS_FIX   BIT(2)
#define DIAG_LEN       14

#define STATUS_OFFSET offsetof(struct cricket_payload, version) /* skip Company ID */

#define OPEN_FIND_MAX_S 60 /* FIND from an unbonded phone during an alarm */

static bool notify_enabled;

static bool alarming(void)
{
	enum cricket_mode m = status_mode();

	return m == MODE_ESCALATE || m == MODE_ALARM || m == MODE_BEACON;
}

static ssize_t read_status(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf,
			   uint16_t len, uint16_t offset)
{
	struct cricket_payload p;

	status_build(&p);
	return bt_gatt_attr_read(conn, attr, buf, len, offset, (uint8_t *)&p + STATUS_OFFSET,
				 sizeof(p) - STATUS_OFFSET);
}

static void status_ccc_changed(const struct bt_gatt_attr *attr, uint16_t value)
{
	notify_enabled = value == BT_GATT_CCC_NOTIFY;
}

static ssize_t write_control(struct bt_conn *conn, const struct bt_gatt_attr *attr,
			     const void *buf, uint16_t len, uint16_t offset, uint8_t flags)
{
	const uint8_t *cmd = buf;

	if (offset) {
		return BT_GATT_ERR(BT_ATT_ERR_INVALID_OFFSET);
	}
	if (len < 1) {
		return BT_GATT_ERR(BT_ATT_ERR_INVALID_ATTRIBUTE_LEN);
	}

	/*
	 * Commands need a bonded (encrypted) link, except FIND and SEARCH while the
	 * beacon is in ESCALATE, ALARM or BEACON: a helper's phone may make a
	 * crashed drone beep and advertise often. The error makes Android offer
	 * pairing, which pair.c accepts only inside the pairing window.
	 */
	if (bt_conn_get_security(conn) < BT_SECURITY_L2) {
		if (len != 2 || !alarming() ||
		    (cmd[0] != CRICKET_CMD_FIND && cmd[0] != CRICKET_CMD_SEARCH)) {
			LOG_INF("command 0x%02x refused: link not encrypted", cmd[0]);
			return BT_GATT_ERR(BT_ATT_ERR_INSUFFICIENT_ENCRYPTION);
		}
		if (cmd[0] == CRICKET_CMD_SEARCH) {
			LOG_INF("SEARCH %u min from an unbonded phone (alarm)", cmd[1]);
			modes_post(EV_CMD_SEARCH, cmd[1]);
		} else {
			LOG_INF("FIND %u s from an unbonded phone (alarm)",
				MIN(cmd[1], OPEN_FIND_MAX_S));
			modes_post(EV_CMD_FIND, MIN(cmd[1], OPEN_FIND_MAX_S));
		}
		return len;
	}

	LOG_INF("command 0x%02x from a bonded phone", cmd[0]);
	switch (cmd[0]) {
	case CRICKET_CMD_FIND:
		if (len != 2) {
			return BT_GATT_ERR(BT_ATT_ERR_INVALID_ATTRIBUTE_LEN);
		}
		modes_post(EV_CMD_FIND, cmd[1]);
		break;
	case CRICKET_CMD_SILENCE:
		modes_post(EV_CMD_SILENCE, 0);
		break;
	case CRICKET_CMD_SEARCH:
		if (len != 2) {
			return BT_GATT_ERR(BT_ATT_ERR_INVALID_ATTRIBUTE_LEN);
		}
		modes_post(EV_CMD_SEARCH, cmd[1]);
		break;
	case CRICKET_CMD_TEST:
		if (len != 2) {
			return BT_GATT_ERR(BT_ATT_ERR_INVALID_ATTRIBUTE_LEN);
		}
		modes_post(EV_CMD_TEST, cmd[1]);
		break;
	case CRICKET_CMD_DFU:
		modes_post(EV_DFU, 0);
		break;
	case CRICKET_CMD_FORGET:
		pair_forget_others(bt_conn_get_dst(conn));
		break;
	case CRICKET_CMD_DEFAULTS:
		config_reset();
		break;
	default:
		LOG_WRN("unknown command 0x%02x", cmd[0]);
		return BT_GATT_ERR(BT_ATT_ERR_NOT_SUPPORTED);
	}
	return len;
}

static ssize_t read_settings(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf,
			     uint16_t len, uint16_t offset)
{
	uint8_t v[160];
	size_t n = config_encode(v, sizeof(v));

	return bt_gatt_attr_read(conn, attr, buf, len, offset, v, n);
}

static ssize_t write_settings(struct bt_conn *conn, const struct bt_gatt_attr *attr,
			      const void *buf, uint16_t len, uint16_t offset, uint8_t flags)
{
	uint8_t err;

	if (offset) {
		return BT_GATT_ERR(BT_ATT_ERR_INVALID_OFFSET);
	}
	err = config_write(buf, len);
	if (err) {
		LOG_WRN("settings rejected (0x%02x)", err);
		return BT_GATT_ERR(err);
	}
	return len;
}

/*
 * Owner contact for whoever finds the drone: open while the beacon is lost
 * (ESCALATE, ALARM, BEACON), otherwise only over a bonded link; empty outside.
 */
static ssize_t read_owner(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf,
			  uint16_t len, uint16_t offset)
{
	char v[CFG_OWNER_MAX];
	size_t n = 0;

	if (alarming() || bt_conn_get_security(conn) >= BT_SECURITY_L2) {
		n = config_owner(v, sizeof(v));
	}
	return bt_gatt_attr_read(conn, attr, buf, len, offset, v, n);
}

/*
 * Link to the flight controller as the tag sees it, for the setup screen:
 * flags, GPS satellites (0xFF: no answer), FC type, bytes received and valid
 * MSP frames since 5 V came. "Bytes but no frames" is a wrong port speed or
 * function, "no bytes" a wiring or port problem.
 */
static ssize_t read_diag(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf,
			 uint16_t len, uint16_t offset)
{
	struct msp_diag d;
	uint8_t v[DIAG_LEN];

	msp_diag(&d);
	if (!IS_ENABLED(CONFIG_CRICKET_MSP)) {
		/* DK simulation: the answers come from the buttons or the shell */
		d.answering = status_flags2() & FLAG2_MSP;
		memcpy(d.variant, "SIM", 4);
	}
	v[0] = (d.answering ? DIAG_ANSWERING : 0) | (d.swapped ? DIAG_SWAPPED : 0) |
	       (d.gps_sats != UINT8_MAX && d.gps_fix >= 2 && d.gps_sats >= 4 ? DIAG_GPS_FIX : 0);
	v[1] = d.gps_sats;
	memcpy(&v[2], d.variant, 4);
	sys_put_le32(d.rx_bytes, &v[6]);
	sys_put_le32(d.frames, &v[10]);
	return bt_gatt_attr_read(conn, attr, buf, len, offset, v, sizeof(v));
}

BT_GATT_SERVICE_DEFINE(cricket_svc,
	BT_GATT_PRIMARY_SERVICE(&svc_uuid),
	BT_GATT_CHARACTERISTIC(&status_uuid.uuid, BT_GATT_CHRC_READ | BT_GATT_CHRC_NOTIFY,
			       BT_GATT_PERM_READ, read_status, NULL, NULL),
	BT_GATT_CCC(status_ccc_changed, BT_GATT_PERM_READ | BT_GATT_PERM_WRITE),
	/* Encryption is checked per command in write_control */
	BT_GATT_CHARACTERISTIC(&control_uuid.uuid, BT_GATT_CHRC_WRITE,
			       BT_GATT_PERM_WRITE, NULL, write_control, NULL),
	/* Bluetooth settings (config.c): only over a bonded link */
	BT_GATT_CHARACTERISTIC(&settings_uuid.uuid, BT_GATT_CHRC_READ | BT_GATT_CHRC_WRITE,
			       BT_GATT_PERM_READ_ENCRYPT | BT_GATT_PERM_WRITE_ENCRYPT,
			       read_settings, write_settings, NULL),
	BT_GATT_CHARACTERISTIC(&owner_uuid.uuid, BT_GATT_CHRC_READ, BT_GATT_PERM_READ,
			       read_owner, NULL, NULL),
	BT_GATT_CHARACTERISTIC(&diag_uuid.uuid, BT_GATT_CHRC_READ, BT_GATT_PERM_READ_ENCRYPT,
			       read_diag, NULL, NULL),
);

void gatt_notify_status(void)
{
	struct cricket_payload p;

	if (!notify_enabled) {
		return;
	}
	status_build(&p);
	bt_gatt_notify(NULL, &cricket_svc.attrs[2], (uint8_t *)&p + STATUS_OFFSET,
		       sizeof(p) - STATUS_OFFSET);
}
