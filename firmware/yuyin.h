#ifndef YUYIN_H
#define YUYIN_H

#include <stdbool.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/uuid.h>

/* Yuyin control service 5975796e-0000-4000-8000-000000000000 ("Yuyn") */
#define YY_SERVICE_UUID BT_UUID_128_ENCODE(0x5975796e, 0x0000, 0x4000, 0x8000, 0x000000000000ULL)
#define YY_CONTROL_UUID BT_UUID_128_ENCODE(0x5975796e, 0x0001, 0x4000, 0x8000, 0x000000000000ULL)

#define YY_CMD_UNBIND 0x01

int yuyin_after_bt_enable(void);       /* load bonds, set name, register pairing policy */
int yuyin_adv_start(void);             /* start advertising with name + owner flag */
bool yuyin_link_secure(struct bt_conn *conn);
void yuyin_boot_report(void);          /* yuyin_boot.c: one status line on the console */

#endif
