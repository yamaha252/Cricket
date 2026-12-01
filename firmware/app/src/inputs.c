/* SPDX-License-Identifier: MIT */
/*
 * Button: short press, hold 3 s (pairing), hold 8 s (SHIP), held 3 s from
 * power-up (DFU window); concept.md, «Кнопка».
 * 5 V presence from VIN_SENSE and charging from CHRG_N (zephyr,user) when the
 * board has them. On the DK (CONFIG_CRICKET_DK_SIM) buttons 1-3 stand in for
 * 5 V presence, the MSP armed state and an accelerometer impact.
 */
#include "inputs.h"
#include "battery.h"
#include "modes.h"

#include <zephyr/drivers/gpio.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#ifdef CONFIG_CRICKET_DK_SHELL
#include <zephyr/shell/shell.h>
#include <stdlib.h>
#include <string.h>
#endif

LOG_MODULE_REGISTER(inputs, LOG_LEVEL_INF);

#define DEBOUNCE_MS 30
#define HOLD_PAIR_MS 3000
#define HOLD_SHIP_MS 8000
#define HOLD_DFU_MS 3000 /* held this long from power-up: open the DFU window */

struct button {
	struct gpio_dt_spec spec;
	struct gpio_callback cb;
	struct k_work_delayable debounce;
	bool pressed;
	bool boot_hold; /* held since power-up: its release is not a press */
	int64_t pressed_at;
	void (*changed)(struct button *b);
};

#define USER_NODE DT_PATH(zephyr_user)

static bool vin_present;

/* While the button is held, hint at 3 s and 8 s what releasing it now will do */
static uint8_t hint_s;

static void hold_hint_fn(struct k_work *w);
static K_WORK_DELAYABLE_DEFINE(hold_hint_work, hold_hint_fn);

static void hold_hint_fn(struct k_work *w)
{
	modes_post(EV_BTN_HELD, hint_s);
	if (hint_s == HOLD_PAIR_MS / 1000) {
		hint_s = HOLD_SHIP_MS / 1000;
		k_work_reschedule(&hold_hint_work, K_MSEC(HOLD_SHIP_MS - HOLD_PAIR_MS));
	}
}

static void user_changed(struct button *b)
{
	int64_t held;

	if (b->pressed) {
		b->pressed_at = k_uptime_get();
		hint_s = HOLD_PAIR_MS / 1000;
		k_work_reschedule(&hold_hint_work, K_MSEC(HOLD_PAIR_MS));
		return;
	}
	k_work_cancel_delayable(&hold_hint_work);
	if (b->boot_hold) {
		b->boot_hold = false;
		return;
	}
	held = k_uptime_get() - b->pressed_at;
	if (held >= HOLD_SHIP_MS) {
		modes_post(EV_BTN_HOLD8, 0);
	} else if (held >= HOLD_PAIR_MS) {
		modes_post(EV_BTN_HOLD3, 0);
	} else {
		modes_post(EV_BTN_SHORT, 0);
	}
}

static struct button user = {
	.spec = GPIO_DT_SPEC_GET(DT_ALIAS(user_button), gpios),
	.changed = user_changed,
};

static void boot_hold_fn(struct k_work *w)
{
	if (user.boot_hold && user.pressed) {
		LOG_INF("button held since power-up: DFU");
		modes_post(EV_DFU, 1);
	}
}

static K_WORK_DELAYABLE_DEFINE(boot_hold_work, boot_hold_fn);

#if DT_NODE_HAS_PROP(USER_NODE, vin_sense_gpios)
static void vin_changed(struct button *b)
{
	vin_present = b->pressed;
	LOG_INF("5 V %s", vin_present ? "on" : "off");
	modes_post(vin_present ? EV_VIN_ON : EV_VIN_OFF, 0);
}

static struct button vin = {
	.spec = GPIO_DT_SPEC_GET(USER_NODE, vin_sense_gpios),
	.changed = vin_changed,
};
#define HAS_VIN 1
#else
#define HAS_VIN 0
#endif

#if DT_NODE_HAS_PROP(USER_NODE, chrg_gpios)
static const struct gpio_dt_spec chrg = GPIO_DT_SPEC_GET(USER_NODE, chrg_gpios);
#define HAS_CHRG 1
#else
#define HAS_CHRG 0
#endif

#ifdef CONFIG_CRICKET_DK_SIM

/* Simulated MSP_STATUS bits (MSP_ARMED, MSP_BEEPER...), set by button 2 or the shell */
static uint8_t sim_msp;
static bool sim_msp_silent; /* the FC does not answer MSP (sim msp off) */

#ifndef CONFIG_CRICKET_MSP
/* Repeat the simulated MSP state every second like msp.c, or modes.c takes it as stale */
static void sim_msp_fn(struct k_work *w);
static K_WORK_DELAYABLE_DEFINE(sim_msp_work, sim_msp_fn);

static void sim_msp_fn(struct k_work *w)
{
	if (vin_present && !sim_msp_silent) {
		modes_post(EV_MSP, sim_msp);
	}
	k_work_reschedule(&sim_msp_work, K_SECONDS(1));
}
#endif

static void sim_set_vin(bool on)
{
	vin_present = on;
	LOG_INF("sim: 5 V %s", on ? "on" : "off");
	modes_post(on ? EV_VIN_ON : EV_VIN_OFF, 0);
}

static void sim_set_msp(uint8_t bits)
{
	sim_msp = bits;
	sim_msp_silent = false;
	LOG_INF("sim: MSP %s, bits 0x%02x%s", bits & MSP_ARMED ? "armed" : "disarmed", bits,
		vin_present ? "" : " (no 5 V: reported once 5 V is on)");
	/* A real FC answers MSP only with 5 V present (msp.c is suspended without it) */
	if (vin_present) {
		modes_post(EV_MSP, bits);
	}
#ifndef CONFIG_CRICKET_MSP
	k_work_reschedule(&sim_msp_work, K_SECONDS(1));
#endif
}

static void sim_vin_changed(struct button *b)
{
	if (b->pressed) {
		sim_set_vin(!vin_present);
	}
}

static void sim_armed_changed(struct button *b)
{
	if (b->pressed) {
		sim_set_msp(sim_msp ^ MSP_ARMED);
	}
}

static void sim_impact_changed(struct button *b)
{
	if (b->pressed) {
		LOG_INF("sim: impact");
		modes_post(EV_IMPACT, 0);
	}
}

static struct button sims[] = {
	{.spec = GPIO_DT_SPEC_GET(DT_ALIAS(sim_vin), gpios), .changed = sim_vin_changed},
	{.spec = GPIO_DT_SPEC_GET(DT_ALIAS(sim_armed), gpios), .changed = sim_armed_changed},
	{.spec = GPIO_DT_SPEC_GET(DT_ALIAS(sim_impact), gpios), .changed = sim_impact_changed},
};

#ifdef CONFIG_CRICKET_DK_SHELL
/*
 * The same simulation from the UART shell, so tests run without pressing the
 * DK buttons: sim vin on|off, sim armed on|off, sim msp <bits>|off, sim impact,
 * sim freefall, sim vibration on|off, sim btn short|hold <s>; and the app's
 * SEARCH and TEST commands: sim search <minutes>, sim test <seconds>.
 */
static void sim_release_fn(struct k_work *w)
{
	user.pressed = false;
	user_changed(&user);
}

static K_WORK_DELAYABLE_DEFINE(sim_release_work, sim_release_fn);

static int parse_on_off(const struct shell *sh, const char *arg, bool *on)
{
	if (!strcmp(arg, "on") || !strcmp(arg, "1")) {
		*on = true;
	} else if (!strcmp(arg, "off") || !strcmp(arg, "0")) {
		*on = false;
	} else {
		shell_error(sh, "expected on or off");
		return -EINVAL;
	}
	return 0;
}

static int cmd_vin(const struct shell *sh, size_t argc, char **argv)
{
	bool on;

	if (parse_on_off(sh, argv[1], &on)) {
		return -EINVAL;
	}
	sim_set_vin(on);
	return 0;
}

static int cmd_armed(const struct shell *sh, size_t argc, char **argv)
{
	bool on;

	if (parse_on_off(sh, argv[1], &on)) {
		return -EINVAL;
	}
	sim_set_msp(on ? (sim_msp | MSP_ARMED) : (sim_msp & ~MSP_ARMED));
	return 0;
}

static int cmd_msp(const struct shell *sh, size_t argc, char **argv)
{
	char *end;
	unsigned long bits;

	if (!strcmp(argv[1], "off")) {
		/* The FC stops answering: a reboot in flight, or MSP not set up */
		sim_msp_silent = true;
		LOG_INF("sim: MSP silent");
		return 0;
	}
	bits = strtoul(argv[1], &end, 0);
	if (*end || bits > UINT8_MAX) {
		shell_error(sh, "off, or bits: armed 0x01, beeper 0x02, failsafe 0x04, "
				"rxloss 0x08, moving 0x10");
		return -EINVAL;
	}
	sim_set_msp(bits);
	return 0;
}

static int cmd_impact(const struct shell *sh, size_t argc, char **argv)
{
	LOG_INF("sim: impact");
	modes_post(EV_IMPACT, 0);
	return 0;
}

static int cmd_freefall(const struct shell *sh, size_t argc, char **argv)
{
	LOG_INF("sim: free fall");
	modes_post(EV_FREEFALL, 0);
	return 0;
}

static int cmd_vibration(const struct shell *sh, size_t argc, char **argv)
{
	bool on;

	if (parse_on_off(sh, argv[1], &on)) {
		return -EINVAL;
	}
	LOG_INF("sim: motor vibration %s", on ? "on" : "off");
	modes_post(EV_VIBRATION, on);
	return 0;
}

static int cmd_btn(const struct shell *sh, size_t argc, char **argv)
{
	uint32_t ms = 200;

	if (!strcmp(argv[1], "hold") && argc == 3) {
		char *end;
		unsigned long s = strtoul(argv[2], &end, 10);

		if (*end || s < 1 || s > 60) {
			shell_error(sh, "hold: 1...60 seconds");
			return -EINVAL;
		}
		ms = s * 1000;
	} else if (strcmp(argv[1], "short") || argc != 2) {
		shell_error(sh, "sim btn short | sim btn hold <seconds>");
		return -EINVAL;
	}
	if (user.pressed) {
		shell_error(sh, "button already down");
		return -EBUSY;
	}
	LOG_INF("sim: button down for %u ms", ms);
	user.pressed = true;
	user_changed(&user);
	k_work_reschedule(&sim_release_work, K_MSEC(ms));
	return 0;
}

static int cmd_search(const struct shell *sh, size_t argc, char **argv)
{
	char *end;
	unsigned long min = strtoul(argv[1], &end, 10);

	if (*end || end == argv[1] || min > 255) {
		shell_error(sh, "sim search <minutes>, 0 stops");
		return -EINVAL;
	}
	LOG_INF("sim: SEARCH %lu min", min);
	modes_post(EV_CMD_SEARCH, min);
	return 0;
}

static int cmd_test(const struct shell *sh, size_t argc, char **argv)
{
	char *end;
	unsigned long s = strtoul(argv[1], &end, 10);

	if (*end || end == argv[1] || s > 255) {
		shell_error(sh, "sim test <seconds>, 0 stops");
		return -EINVAL;
	}
	LOG_INF("sim: TEST %lu s", s);
	modes_post(EV_CMD_TEST, s);
	return 0;
}

static int cmd_batt(const struct shell *sh, size_t argc, char **argv)
{
	char *end;
	unsigned long mv = strtoul(argv[1], &end, 10);

	if (*end || end == argv[1] || mv > 5000) {
		shell_error(sh, "sim batt <mV>, 0: not measured");
		return -EINVAL;
	}
	LOG_INF("sim: battery %lu mV", mv);
	battery_sim(mv);
	return 0;
}

static int cmd_wake(const struct shell *sh, size_t argc, char **argv)
{
	LOG_INF("sim: woken from storage by the button");
	modes_post(EV_WAKE, 0);
	return 0;
}

SHELL_STATIC_SUBCMD_SET_CREATE(sim_cmds,
	SHELL_CMD_ARG(vin, NULL, "5 V from the flight controller: on|off", cmd_vin, 2, 0),
	SHELL_CMD_ARG(armed, NULL, "MSP armed: on|off", cmd_armed, 2, 0),
	SHELL_CMD_ARG(msp, NULL, "MSP state bits (0x05 = armed + failsafe), or off", cmd_msp, 2, 0),
	SHELL_CMD_ARG(impact, NULL, "accelerometer impact", cmd_impact, 1, 0),
	SHELL_CMD_ARG(freefall, NULL, "accelerometer free fall", cmd_freefall, 1, 0),
	SHELL_CMD_ARG(vibration, NULL, "motor vibration: on|off", cmd_vibration, 2, 0),
	SHELL_CMD_ARG(btn, NULL, "tag button: short | hold <seconds>", cmd_btn, 2, 1),
	SHELL_CMD_ARG(search, NULL, "SEARCH command from the app: minutes, 0 stops", cmd_search, 2,
		      0),
	SHELL_CMD_ARG(test, NULL, "TEST command from the app: trial alarm, seconds", cmd_test, 2, 0),
	SHELL_CMD_ARG(batt, NULL, "tag battery voltage, mV (0: not measured)", cmd_batt, 2, 0),
	SHELL_CMD_ARG(wake, NULL, "wake-up from storage by the button: hello and charge beeps", cmd_wake,
		      1, 0),
	SHELL_SUBCMD_SET_END);
SHELL_CMD_REGISTER(sim, &sim_cmds, "Cricket DK input simulation", NULL);
#endif /* CONFIG_CRICKET_DK_SHELL */

#endif

static void debounce_fn(struct k_work *w)
{
	struct button *b = CONTAINER_OF(k_work_delayable_from_work(w), struct button, debounce);
	bool pressed = gpio_pin_get_dt(&b->spec) > 0;

	if (pressed != b->pressed) {
		b->pressed = pressed;
		b->changed(b);
	}
}

static void isr(const struct device *dev, struct gpio_callback *cb, uint32_t pins)
{
	struct button *b = CONTAINER_OF(cb, struct button, cb);

	k_work_reschedule(&b->debounce, K_MSEC(DEBOUNCE_MS));
}

static int button_setup(struct button *b)
{
	int err;

	if (!gpio_is_ready_dt(&b->spec)) {
		return -ENODEV;
	}
	err = gpio_pin_configure_dt(&b->spec, GPIO_INPUT);
	if (err) {
		return err;
	}
	b->pressed = gpio_pin_get_dt(&b->spec) > 0;
	k_work_init_delayable(&b->debounce, debounce_fn);
	gpio_init_callback(&b->cb, isr, BIT(b->spec.pin));
	err = gpio_add_callback_dt(&b->spec, &b->cb);
	if (err) {
		return err;
	}
	return gpio_pin_interrupt_configure_dt(&b->spec, GPIO_INT_EDGE_BOTH);
}

int inputs_init(void)
{
	int err = button_setup(&user);

	if (err) {
		LOG_ERR("user button setup failed (%d)", err);
		return err;
	}
	user.boot_hold = user.pressed;
	if (user.boot_hold) {
		k_work_reschedule(&boot_hold_work, K_MSEC(HOLD_DFU_MS));
	}
#if HAS_VIN
	err = button_setup(&vin);
	if (err) {
		LOG_ERR("VIN_SENSE setup failed (%d)", err);
		return err;
	}
	vin_present = vin.pressed;
#endif
#if HAS_CHRG
	err = gpio_is_ready_dt(&chrg) ? gpio_pin_configure_dt(&chrg, GPIO_INPUT) : -ENODEV;
	if (err) {
		LOG_ERR("CHRG_N setup failed (%d)", err);
		return err;
	}
#endif
#ifdef CONFIG_CRICKET_DK_SIM
	for (int i = 0; i < ARRAY_SIZE(sims); i++) {
		err = button_setup(&sims[i]);
		if (err) {
			LOG_ERR("sim button %d setup failed (%d)", i + 1, err);
			return err;
		}
	}
	LOG_INF("DK simulation: Button1 = 5 V, Button2 = armed, Button3 = impact");
#endif
	return 0;
}

bool inputs_vin_present(void)
{
	return vin_present;
}

bool inputs_charging(void)
{
#if HAS_CHRG
	return gpio_pin_get_dt(&chrg) > 0;
#else
	return false;
#endif
}

bool inputs_charge_done(void)
{
#if HAS_CHRG
	return vin_present && gpio_pin_get_dt(&chrg) == 0;
#else
	return false; /* no charger status on this board */
#endif
}

void inputs_prepare_wakeup(void)
{
	gpio_pin_interrupt_configure_dt(&user.spec, GPIO_INT_LEVEL_ACTIVE);
#if HAS_VIN
	/* 5 V coming back wakes the beacon into ON_DRONE */
	gpio_pin_interrupt_configure_dt(&vin.spec, GPIO_INT_LEVEL_ACTIVE);
#endif
}
