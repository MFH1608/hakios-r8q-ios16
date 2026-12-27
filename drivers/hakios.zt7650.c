/* SPDX-License-Identifier: MIT */
/*
 * Standalone Zinitix ZT7650 I2C touchscreen driver for
 * Samsung Galaxy S20 FE 4G (r8q / SM8250) on HakiOS legacy-hackios (xnu-8796.121.2).
 *
 * Some r8q units carry an STM FTS5CU56A at 0x49; the unit this was written for
 * carries a Zinitix ZT7650 at 0x20 on the same bus.  Register addresses,
 * vendor power-on commands, the point-event layout and the 50 us read gap come
 * from Samsung's downstream zt7650 driver and the mainline ZT7650 patch.
 * Exposes hakios_goodix_init() so it drops straight into bsd/dev/hakios.goodix.c.
 */
#include <kern/clock.h>
#include <kern/thread.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <pexpert/pexpert.h>
#include <sys/hakios.input.h>
#include <sys/systm.h>

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);

/* SM8250 TLMM NORTH tile (GPIOs 12, 13, 15, 92) */
#define TLMM_PHYS               0x0f900000UL
#define TLMM_SIZE               0x100000UL
#define GPIO_CFG(n)             (tlmm + 0x1000UL * (n))
#define GPIO_IO(n)              (tlmm + 0x1000UL * (n) + 4)

#define PIN_SDA                 12
#define PIN_SCL                 13
#define PIN_INT                 15
#define PIN_AVDD                92
#define ZT_ADDR                 0x20
#define PANEL_X                 1080u
#define PANEL_Y                 2400u
#define CONTACTS                10u

/* ZT7650 register map (Samsung downstream zt7650/zinitix_ts.c) */
#define ZT_REG_SWRESET          0x0000
#define ZT_REG_CLEAR_INT        0x0003
#define ZT_REG_TOUCH_MODE       0x0010
#define ZT_REG_CHIP_REVISION    0x0011
#define ZT_REG_FIRMWARE_VER     0x0012
#define ZT_REG_INT_ENABLE       0x00f0
#define ZT_REG_OPTIONAL_SETTING 0x0116
#define ZT_REG_CHECKSUM         0x012c
#define ZT_REG_POINT_STATUS     0x0200
#define ZT_REG_POINT_STATUS1    0x0201
#define ZT_REG_COVER_CONTROL    0x023e

/* ZT-generation vendor commands */
#define ZT_VCMD_ENABLE          0x10f0
#define ZT_VCMD_NVM_PROG_START  0x11f0
#define ZT_VCMD_NVM_INIT        0x12f0
#define ZT_VCMD_INTN_CLR        0x14f0
#define ZT_VCMD_ID              0x17f0

#define ZT_CHECKSUM_OK          0x55aa
#define ZT_TOUCH_MODE_POINT     0x0000
#define ZT_COVER_OPEN           0x0200
/* BIT_PT_CNT_CHANGE | BIT_DOWN | BIT_MOVE | BIT_UP */
#define ZT_INT_FLAGS            0x000f

#define ZT_EVENT_SIZE           16
#define ZT_EID_COORD            0
#define ZT_STATUS_NONE          0
#define ZT_STATUS_PRESS         1
#define ZT_STATUS_MOVE          2
#define ZT_STATUS_RELEASE       3

static vm_offset_t tlmm;
static uint32_t flip;

static inline uint32_t rd(vm_offset_t a) { return *(volatile uint32_t *)a; }
static inline void wr(vm_offset_t a, uint32_t v) { *(volatile uint32_t *)a = v; }

static uint64_t
micros_now(void)
{
	uint64_t ns = 0;
	absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
	return ns / 1000;
}

static void
spin_us(uint32_t us)
{
	uint64_t until = micros_now() + us;
	while (micros_now() < until) {
		__asm__ volatile ("yield");
	}
}

static void
sleep_us(uint32_t us)
{
	delay_for_interval(us, 1000);
}

static inline int gpio_in(unsigned p) { return (int)(rd(GPIO_IO(p)) & 1u); }
static inline void gpio_as_in(unsigned p) { wr(GPIO_CFG(p), (rd(GPIO_CFG(p)) & ~(0x3fu | (1u << 9))) | 3u); }
static inline void gpio_as_out(unsigned p, int v) {
	wr(GPIO_IO(p), v ? 2u : 0u);
	wr(GPIO_CFG(p), (rd(GPIO_CFG(p)) & ~0x3fu) | (1u << 9) | (2u << 6));
}

/* Open-drain bit-banged I2C (~100 kHz) */
static inline void sda_hi(void) { gpio_as_in(PIN_SDA); }
static inline void sda_lo(void) { gpio_as_out(PIN_SDA, 0); }
static inline void scl_hi(void) {
	gpio_as_in(PIN_SCL);
	for (unsigned i = 0; i < 200 && !gpio_in(PIN_SCL); i++) spin_us(1);
}
static inline void scl_lo(void) { gpio_as_out(PIN_SCL, 0); }

static void i2c_start(void) { sda_hi(); scl_hi(); spin_us(4); sda_lo(); spin_us(4); scl_lo(); spin_us(2); }
static void i2c_stop(void)  { sda_lo(); spin_us(2); scl_hi(); spin_us(4); sda_hi(); spin_us(4); }

static bool
i2c_write_byte(uint8_t b)
{
	for (int i = 7; i >= 0; i--) {
		if (b & (1u << i)) sda_hi(); else sda_lo();
		spin_us(2);
		scl_hi(); spin_us(4);
		scl_lo(); spin_us(2);
	}
	sda_hi();
	spin_us(2);
	scl_hi(); spin_us(4);
	bool ack = (gpio_in(PIN_SDA) == 0);
	scl_lo(); spin_us(2);
	return ack;
}

static uint8_t
i2c_read_byte(bool ack)
{
	uint8_t b = 0;
	sda_hi();
	for (int i = 7; i >= 0; i--) {
		spin_us(2);
		scl_hi(); spin_us(4);
		if (gpio_in(PIN_SDA)) b |= (uint8_t)(1u << i);
		scl_lo(); spin_us(2);
	}
	if (ack) sda_lo(); else sda_hi();
	spin_us(2);
	scl_hi(); spin_us(4);
	scl_lo(); spin_us(2);
	sda_hi();
	return b;
}

static bool
i2c_write(const uint8_t *buf, unsigned len)
{
	bool ok = true;
	i2c_start();
	if (!i2c_write_byte((uint8_t)(ZT_ADDR << 1))) ok = false;
	for (unsigned i = 0; ok && i < len; i++) {
		if (!i2c_write_byte(buf[i])) ok = false;
	}
	i2c_stop();
	return ok;
}

static bool
i2c_read_buf(uint8_t *buf, unsigned len)
{
	bool ok = false;
	i2c_start();
	if (i2c_write_byte((uint8_t)((ZT_ADDR << 1) | 1))) {
		ok = true;
		for (unsigned i = 0; i < len; i++) {
			buf[i] = i2c_read_byte(i + 1 < len);
		}
	}
	i2c_stop();
	return ok;
}

/* Zinitix uses a 16-bit little-endian register pointer and two separate
 * transactions (the ZT generation needs a gap before the data phase). */
static bool
zt_write_cmd(uint16_t reg)
{
	uint8_t buf[2] = { (uint8_t)(reg & 0xff), (uint8_t)(reg >> 8) };
	return i2c_write(buf, sizeof(buf));
}

static bool
zt_write_u16(uint16_t reg, uint16_t val)
{
	uint8_t buf[4] = {
		(uint8_t)(reg & 0xff), (uint8_t)(reg >> 8),
		(uint8_t)(val & 0xff), (uint8_t)(val >> 8)
	};
	return i2c_write(buf, sizeof(buf));
}

static bool
zt_read_data(uint16_t reg, uint8_t *buf, unsigned len)
{
	uint8_t ptr[2] = { (uint8_t)(reg & 0xff), (uint8_t)(reg >> 8) };
	if (!i2c_write(ptr, sizeof(ptr))) return false;
	spin_us(50);
	return i2c_read_buf(buf, len);
}

static uint16_t
zt_u16(const uint8_t *b)
{
	return (uint16_t)((uint16_t)b[0] | ((uint16_t)b[1] << 8));
}

static bool
zt_power_on(void)
{
	uint8_t csum[2] = { 0, 0 };
	uint16_t checksum;

	if (!zt_read_data(ZT_REG_CHECKSUM, csum, sizeof(csum))) {
		printf("zt7650: r8q touch I2C probe at 0x%x failed\n", ZT_ADDR);
		return false;
	}
	checksum = zt_u16(csum);
	printf("zt7650: r8q touch checksum %04x\n", checksum);

	if (checksum != ZT_CHECKSUM_OK) {
		uint8_t id[2] = { 0, 0 };

		if (!zt_write_u16(ZT_VCMD_ENABLE, 0x0001)) {
			printf("zt7650: vcmd enable failed\n");
			return false;
		}
		spin_us(10);

		if (zt_read_data(ZT_VCMD_ID, id, sizeof(id))) {
			printf("zt7650: chip code %04x\n", zt_u16(id));
		}
		spin_us(10);

		if (!zt_write_cmd(ZT_VCMD_INTN_CLR)) {
			printf("zt7650: intn clear failed\n");
			return false;
		}
		spin_us(10);

		if (!zt_write_u16(ZT_VCMD_NVM_INIT, 0x0001)) {
			printf("zt7650: nvm init failed\n");
			return false;
		}
		sleep_us(2000);

		if (!zt_write_u16(ZT_VCMD_NVM_PROG_START, 0x0001)) {
			printf("zt7650: nvm prog start failed\n");
			return false;
		}
		/* FIRMWARE_ON_DELAY = 150 ms in Samsung's downstream driver */
		sleep_us(150000);

		if (zt_read_data(ZT_REG_CHECKSUM, csum, sizeof(csum))) {
			printf("zt7650: checksum after power sequence %04x\n", zt_u16(csum));
		}
	}
	return true;
}

static bool
zt_init_touch(void)
{
	uint8_t ver[2], fw[2];

	if (!zt_write_cmd(ZT_REG_SWRESET)) {
		printf("zt7650: reset command failed\n");
		return false;
	}
	sleep_us(10000);

	if (zt_read_data(ZT_REG_CHIP_REVISION, ver, sizeof(ver)) &&
	    zt_read_data(ZT_REG_FIRMWARE_VER, fw, sizeof(fw))) {
		printf("zt7650: revision %04x firmware %04x\n", zt_u16(ver), zt_u16(fw));
	}

	/* Point mode is 0 on the ZT generation. */
	if (!zt_write_u16(ZT_REG_TOUCH_MODE, ZT_TOUCH_MODE_POINT)) {
		printf("zt7650: touch mode write failed\n");
		return false;
	}
	if (!zt_write_u16(ZT_REG_COVER_CONTROL, ZT_COVER_OPEN)) {
		printf("zt7650: cover control write failed\n");
		return false;
	}
	if (!zt_write_u16(ZT_REG_OPTIONAL_SETTING, 0x0000)) {
		printf("zt7650: optional setting write failed\n");
		return false;
	}
	if (!zt_write_u16(ZT_REG_INT_ENABLE, ZT_INT_FLAGS)) {
		printf("zt7650: interrupt enable write failed\n");
		return false;
	}

	/* Flush stale events / interrupt status. */
	for (unsigned i = 0; i < 10; i++) {
		zt_write_cmd(ZT_REG_CLEAR_INT);
		spin_us(10);
	}
	return true;
}

static struct { bool down; uint32_t x, y; } contact[CONTACTS];

static void
zt_handle_event(const uint8_t *ev, bool *seen)
{
	uint8_t b0 = ev[0];
	unsigned eid = b0 & 0x03;
	unsigned tid = (b0 >> 2) & 0x0f;
	unsigned status = (b0 >> 6) & 0x03;

	if (eid != ZT_EID_COORD || tid >= CONTACTS || status == ZT_STATUS_NONE) {
		return;
	}
	seen[tid] = true;

	if (status == ZT_STATUS_RELEASE) {
		if (contact[tid].down) {
			hakios_touch_post(HAKIOS_TOUCH_UP, tid, contact[tid].x, contact[tid].y);
			contact[tid].down = false;
		}
		return;
	}

	uint16_t rx = (uint16_t)(((uint16_t)ev[1] << 4) | (ev[3] >> 4));
	uint16_t ry = (uint16_t)(((uint16_t)ev[2] << 4) | (ev[3] & 0x0f));
	if (rx >= PANEL_X || ry >= PANEL_Y) return;

	uint32_t x = (uint32_t)rx * 65535u / (PANEL_X - 1);
	uint32_t y = (uint32_t)ry * 65535u / (PANEL_Y - 1);
	if (flip & 1) x = 65535u - x;
	if (flip & 2) y = 65535u - y;

	if (!contact[tid].down) {
		hakios_touch_post(HAKIOS_TOUCH_DOWN, tid, x, y);
	} else if (contact[tid].x != x || contact[tid].y != y) {
		hakios_touch_post(HAKIOS_TOUCH_MOVE, tid, x, y);
	}
	contact[tid].down = true;
	contact[tid].x = x;
	contact[tid].y = y;
}

static void
zt_read_burst(void)
{
	uint8_t ev[CONTACTS][ZT_EVENT_SIZE];
	bool seen[CONTACTS];
	unsigned left, i;

	for (i = 0; i < CONTACTS; i++) seen[i] = false;

	if (!zt_read_data(ZT_REG_POINT_STATUS, ev[0], ZT_EVENT_SIZE)) {
		zt_write_cmd(ZT_REG_CLEAR_INT);
		return;
	}

	/* Gesture and status events carry no coordinates. */
	if ((ev[0][0] & 0x03) != ZT_EID_COORD) {
		zt_write_cmd(ZT_REG_CLEAR_INT);
		return;
	}

	/* First event's byte 7 gives the number of events that follow it. */
	left = ev[0][7] & 0x0f;
	if (left > CONTACTS - 1) left = CONTACTS - 1;
	if (left > 0) {
		if (!zt_read_data(ZT_REG_POINT_STATUS1, ev[1], left * ZT_EVENT_SIZE)) {
			zt_write_cmd(ZT_REG_CLEAR_INT);
			return;
		}
	}

	for (i = 0; i <= left; i++) {
		zt_handle_event(ev[i], seen);
	}

	/* Every contact currently down appears in a coordinate burst, so any
	 * slot not present in this burst has lifted. */
	for (i = 0; i < CONTACTS; i++) {
		if (contact[i].down && !seen[i]) {
			hakios_touch_post(HAKIOS_TOUCH_UP, i, contact[i].x, contact[i].y);
			contact[i].down = false;
		}
	}

	zt_write_cmd(ZT_REG_CLEAR_INT);
}

static void
zt7650_thread(void *arg __unused, wait_result_t wr_res __unused)
{
	tlmm = ml_io_map(TLMM_PHYS, TLMM_SIZE);
	if (!tlmm) {
		printf("zt7650: failed to map TLMM\n");
		return;
	}
	gpio_as_out(PIN_AVDD, 1);
	gpio_as_in(PIN_INT);
	sda_hi();
	scl_hi();
	/* CHIP_ON_DELAY = 100 ms in the downstream driver */
	sleep_us(100000);

	if (!zt_power_on()) return;
	if (!zt_init_touch()) {
		printf("zt7650: r8q touch init failed\n");
		return;
	}
	printf("zt7650: r8q touch ready at 0x%x\n", ZT_ADDR);

	for (;;) {
		if (!gpio_in(PIN_INT)) {
			zt_read_burst();
		}
		sleep_us(2000);
	}
}

void
hakios_goodix_init(void)
{
	uint32_t enabled = 0;
	thread_t thread;

	if (!PE_parse_boot_argn("touchscreen", &enabled, sizeof(enabled)) || !enabled) {
		return;
	}
	PE_parse_boot_argn("touch_flip", &flip, sizeof(flip));
	if (kernel_thread_start(zt7650_thread, NULL, &thread) == KERN_SUCCESS) {
		thread_deallocate(thread);
	}
}
