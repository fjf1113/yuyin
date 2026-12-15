/*
 * Yuyin boot guard: the very first code the firmware runs.
 *
 * 1. Clean start. After a Bluetooth (OTA) update the bootloader (Seeed's build of
 *    the Adafruit nRF52 bootloader 0.6.1) does not reset the chip: it shuts its
 *    Bluetooth stack down and jumps straight into the new firmware. What we
 *    measured at that moment: the USB controller still enabled with its interrupt
 *    unmasked, the crystal oscillator and the RC low-frequency clock still
 *    running. Zephyr assumes a freshly reset chip, so the old firmware hung there
 *    (no USB, no Bluetooth, no crash to recover from) until someone power-cycled
 *    the pendant. So every boot is done twice: the first entry only records what
 *    it found and asks for a real reset; the second entry (marked in GPREGRET2,
 *    which survives a soft reset) is known to come from a freshly reset chip and
 *    continues. Cost: ~0.1 s per boot.
 *
 * 2. Rescue. An update replaces the only copy of the firmware. If a new build
 *    keeps crashing, CONFIG_RESET_ON_FATAL_ERROR would reboot it forever. After
 *    YB_MAX_QUICK_BOOTS boots that never stayed up for YB_HEALTHY_AFTER_S the
 *    guard hands the pendant to the bootloader's Bluetooth update mode, where
 *    the phone can flash a good build again.
 *
 * This runs before .data/.bss exist: only registers and the .noinit struct.
 */
#include <string.h>
#include <zephyr/kernel.h>
#include <zephyr/linker/section_tags.h>
#include <nrf.h>
#include "yuyin.h"

void SystemInit(void);

#define YB_MAGIC 0x59423031u /* "YB01" */
#define YB_CLEAN_MARK 0xC1
#define YB_DFU_MAGIC_OTA_RESET 0xA8 /* Adafruit/Seeed bootloader: start in Bluetooth DFU mode */
#define YB_MAX_QUICK_BOOTS 6
#define YB_HEALTHY_AFTER_S 60

enum {
    S_RESETREAS,
    S_GPREGRET,
    S_LFCLKSTAT,
    S_LFCLKSRCCOPY,
    S_HFCLKSTAT,
    S_CLOCK_INTEN,
    S_CLOCK_EVENTS,
    S_POWER_INTEN,
    S_NVIC_ISER0,
    S_NVIC_ISER1,
    S_NVIC_ISPR0,
    S_NVIC_ISPR1,
    S_SCB_ICSR,
    S_SCB_VTOR,
    S_CPU,
    S_RTC0_INTEN,
    S_RTC0_EVTEN,
    S_RTC1_INTEN,
    S_RTC1_EVTEN,
    S_PPI_CHEN,
    S_RADIO_INTEN,
    S_RADIO_STATE,
    S_TIMER0_INTEN,
    S_WDT_RUN,
    S_MWU_REGIONEN,
    S_MWU_INTEN,
    S_TEMP_INTEN,
    S_RNG_INTEN,
    S_ECB_CCM_AAR,
    S_EGU_INTEN,
    S_USB,
    S_SYSTICK,
    S_COUNT
};

struct yy_boot_state {
    uint32_t magic;
    uint32_t quick_boots; /* boots since the firmware last stayed up long enough */
    uint32_t rescues;     /* times the guard gave up and entered update mode */
    uint32_t passes;      /* first entries (each boot = one) since power-on */
    uint32_t snap[S_COUNT];
};

static __noinit struct yy_boot_state yb;

static void snapshot(uint32_t *s)
{
    s[S_RESETREAS] = NRF_POWER->RESETREAS;
    s[S_GPREGRET] = NRF_POWER->GPREGRET;
    s[S_LFCLKSTAT] = NRF_CLOCK->LFCLKSTAT;
    s[S_LFCLKSRCCOPY] = NRF_CLOCK->LFCLKSRCCOPY;
    s[S_HFCLKSTAT] = NRF_CLOCK->HFCLKSTAT;
    s[S_CLOCK_INTEN] = NRF_CLOCK->INTENSET;
    s[S_CLOCK_EVENTS] = (NRF_CLOCK->EVENTS_HFCLKSTARTED ? 1 : 0) | (NRF_CLOCK->EVENTS_LFCLKSTARTED ? 2 : 0) |
                        (NRF_CLOCK->EVENTS_DONE ? 8 : 0) | (NRF_CLOCK->EVENTS_CTTO ? 16 : 0);
    s[S_POWER_INTEN] = NRF_POWER->INTENSET;
    s[S_NVIC_ISER0] = NVIC->ISER[0];
    s[S_NVIC_ISER1] = NVIC->ISER[1];
    s[S_NVIC_ISPR0] = NVIC->ISPR[0];
    s[S_NVIC_ISPR1] = NVIC->ISPR[1];
    s[S_SCB_ICSR] = SCB->ICSR;
    s[S_SCB_VTOR] = SCB->VTOR;
    s[S_CPU] = (__get_CONTROL() & 0xFF) | ((__get_PRIMASK() & 0xFF) << 8) | ((__get_BASEPRI() & 0xFF) << 16) |
               ((__get_FAULTMASK() & 0xFF) << 24);
    s[S_RTC0_INTEN] = NRF_RTC0->INTENSET;
    s[S_RTC0_EVTEN] = NRF_RTC0->EVTEN;
    s[S_RTC1_INTEN] = NRF_RTC1->INTENSET;
    s[S_RTC1_EVTEN] = NRF_RTC1->EVTEN;
    s[S_PPI_CHEN] = NRF_PPI->CHEN;
    s[S_RADIO_INTEN] = NRF_RADIO->INTENSET;
    s[S_RADIO_STATE] = NRF_RADIO->STATE | (NRF_RADIO->POWER << 8);
    s[S_TIMER0_INTEN] = NRF_TIMER0->INTENSET;
    s[S_WDT_RUN] = NRF_WDT->RUNSTATUS;
    s[S_MWU_REGIONEN] = NRF_MWU->REGIONEN;
    s[S_MWU_INTEN] = NRF_MWU->INTEN | NRF_MWU->NMIEN;
    s[S_TEMP_INTEN] = NRF_TEMP->INTENSET;
    s[S_RNG_INTEN] = NRF_RNG->INTENSET;
    s[S_ECB_CCM_AAR] = (NRF_ECB->INTENSET & 0xFF) | ((NRF_CCM->INTENSET & 0xFF) << 8) | ((NRF_AAR->INTENSET & 0xFF) << 16);
    s[S_EGU_INTEN] = NRF_EGU0->INTENSET | NRF_EGU1->INTENSET | NRF_EGU2->INTENSET | NRF_EGU3->INTENSET |
                     NRF_EGU4->INTENSET | NRF_EGU5->INTENSET;
    s[S_USB] = (NRF_USBD->ENABLE & 0xFF) | ((NRF_POWER->USBREGSTATUS & 0xFF) << 8);
    s[S_SYSTICK] = SysTick->CTRL;
}

/* Replaces the SoC default (the linker script only PROVIDEs z_arm_platform_init = SystemInit). */
void z_arm_platform_init(void)
{
    if (yb.magic != YB_MAGIC) { /* power-on: RAM is random */
        memset(&yb, 0, sizeof(yb));
        yb.magic = YB_MAGIC;
    }

    if ((NRF_POWER->GPREGRET2 & 0xFF) != YB_CLEAN_MARK) {
        /* First entry: we do not know what ran before us. Note it, then really reset. */
        snapshot(yb.snap);
        yb.passes++;
        NRF_POWER->RESETREAS = yb.snap[S_RESETREAS]; /* write-1-to-clear; the bootloader leaves this to us */
        NRF_POWER->GPREGRET = 0; /* a request the bootloader has already served must not be served again */
        NRF_POWER->GPREGRET2 = YB_CLEAN_MARK;
        NVIC_SystemReset();
    }
    NRF_POWER->GPREGRET2 = 0;

    if (++yb.quick_boots > YB_MAX_QUICK_BOOTS) {
        yb.quick_boots = 0;
        yb.rescues++;
        NRF_POWER->GPREGRET = YB_DFU_MAGIC_OTA_RESET;
        NVIC_SystemReset();
    }

    SystemInit();
}

/* ---------- after the kernel is up ---------- */

static void healthy(struct k_work *w)
{
    yb.quick_boots = 0;
}
static K_WORK_DELAYABLE_DEFINE(healthy_work, healthy);

static int boot_guard_init(void)
{
    k_work_schedule(&healthy_work, K_SECONDS(YB_HEALTHY_AFTER_S));
    return 0;
}
SYS_INIT(boot_guard_init, APPLICATION, 98);

/* One line of facts for whoever opens the USB serial port. */
void yuyin_boot_report(void)
{
    printk("[yuyin] fw %s, boot: passes=%u quick=%u rescues=%u, found at first entry:", CONFIG_BT_DIS_FW_REV_STR,
           (unsigned) yb.passes, (unsigned) yb.quick_boots, (unsigned) yb.rescues);
    for (int i = 0; i < S_COUNT; i++) {
        printk(" %x", (unsigned) yb.snap[i]);
    }
    printk("\n");
}

#ifdef YY_TEST_CRASH_LOOP
/* Test build only: a firmware that dies 5 s after every boot, to prove the rescue path. */
static void crash(struct k_work *w)
{
    k_panic();
}
static K_WORK_DELAYABLE_DEFINE(crash_work, crash);
static int crash_init(void)
{
    k_work_schedule(&crash_work, K_SECONDS(5));
    return 0;
}
SYS_INIT(crash_init, APPLICATION, 99);
#endif
