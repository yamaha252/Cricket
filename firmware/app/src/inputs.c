/* SPDX-License-Identifier: MIT */
/*
 * Button: short press, hold 3 s (pairing), hold 8 s (SHIP), held 3 s from
 * power-up (DFU window); concept.md, «Кнопка».
 * 5 V presence from VIN_SENSE and charging from CHRG_N (zephyr,user) when the
 * board has them. On the DK (CONFIG_CRICKET_DK_SIM) buttons 1-3 stand in for
 * 5 V presence, the MSP armed state and an accelerometer impact.
 */
#include "inputs.h"
#include "modes.h"

#include <zephyr/drivers/gpio.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>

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

static bool sim_armed;

#ifndef CONFIG_CRICKET_MSP
/* Repeat the simulated MSP state every second like msp.c, or modes.c takes it as stale */
static void sim_msp_fn(struct k_work *w);
static K_WORK_DELAYABLE_DEFINE(sim_msp_work, sim_msp_fn);

static void sim_msp_fn(struct k_work *w)
{
	if (vin_present) {
		modes_post(EV_MSP, sim_armed ? MSP_ARMED : 0);
	}
	k_work_reschedule(&sim_msp_work, K_SECONDS(1));
}
#endif

static void sim_vin_changed(struct button *b)
{
	if (b->pressed) {
		vin_present = !vin_present;
		LOG_INF("sim: 5 V %s", vin_present ? "on" : "off");
		modes_post(vin_present ? EV_VIN_ON : EV_VIN_OFF, 0);
	}
}

static void sim_armed_changed(struct button *b)
{
	if (b->pressed) {
		sim_armed = !sim_armed;
		LOG_INF("sim: MSP %s%s", sim_armed ? "armed" : "disarmed",
			vin_present ? "" : " (no 5 V: reported once 5 V is on)");
		/* A real FC answers MSP only with 5 V present (msp.c is suspended without it) */
		if (vin_present) {
			modes_post(EV_MSP, sim_armed ? MSP_ARMED : 0);
		}
#ifndef CONFIG_CRICKET_MSP
		k_work_reschedule(&sim_msp_work, K_SECONDS(1));
#endif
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

void inputs_prepare_wakeup(void)
{
	gpio_pin_interrupt_configure_dt(&user.spec, GPIO_INT_LEVEL_ACTIVE);
#if HAS_VIN
	/* 5 V coming back wakes the beacon into ON_DRONE */
	gpio_pin_interrupt_configure_dt(&vin.spec, GPIO_INT_LEVEL_ACTIVE);
#endif
}
