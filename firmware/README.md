# Pendant firmware · 吊坠固件

Version **1.0.4-yy5** = Omi "Friend" firmware v1.0.4 (`BasedHardware/omi`, tag `Friend_v1.0.4`, `firmware/firmware_v1.0`) + `yuyin-on-friend-1.0.4.patch`. Main code in `yuyin.c` and `yuyin_boot.c`, config in `prj.conf`. Board: Seeed XIAO nRF52840 Sense (Omi DevKit 1).

## What it changes

- **Encryption required.** All Omi characteristics (audio, DFU) need an encrypted link. Pairing is LE Secure Connections "Just Works" (no screen/keys on the pendant, so no passkey).
- **One phone at a time** (since yy5; before that: one owner, forever). Only one connection is allowed, and while a phone is connected the pendant does not advertise. When nothing is connected, any phone can pair. It remembers 4 phones and replaces the least recently used. Unencrypted connections are dropped after 5 s (60 s for a phone that is pairing).
- **Forget all phones.** The app writes `0x01` to control characteristic `5975796E-0001-4000-8000-000000000000`.
- **Updates from the app** (since yy4). After a Bluetooth update the new firmware starts by itself: its first step is a real chip reset, because the bootloader jumps into it without one and leaves USB and clocks running. If a new firmware fails to stay up for 60 s six times in a row, the pendant goes back to the bootloader's Bluetooth update mode.
- **Distinct names.** Advertises as `Yuyin-XXXX` (last 4 hex digits of its Bluetooth address); manufacturer data `FF FF 59 [version<<4 | flags] [last 3 address bytes]` lets the app list nearby pendants without connecting (flag bit 0 was "owned" up to yy4, always 0 now).
- Bonding info lives in the storage partition (0xEC000), so re-flashing keeps the pairing. Auto-reboot on fatal errors. Bootloader untouched.

## Flash it (no toolchain needed)

| Pendant currently runs | How | Buttons? |
|---|---|---|
| Yuyin firmware yy5 or later | The iPhone app: Device → Firmware → Update (about 2 min, keep the phone close). The package is bundled with the app. | no |
| Yuyin firmware | USB: `stty -f /dev/cu.usbmodemXXXX 1200`, wait 3 s, then `adafruit-nrfutil dfu serial --package prebuilt/yuyin-1.0.4-yy5.zip -p /dev/cu.usbmodemXXXX -b 115200 --singlebank` | no |
| Stock Omi Friend 1.0.4 | Bluetooth: `python3 ../tools/ble_dfu.py prebuilt/yuyin-1.0.4-yy5.zip --name Friend` (2–3 min, needs `pip install bleak`). The new firmware starts by itself. | no |
| Anything / nothing boots | Double-tap the reset button → a `XIAO-SENSE` drive appears → drag `prebuilt/yuyin-1.0.4-yy5.uf2` onto it | yes (case open) |

`adafruit-nrfutil` comes from `pip install adafruit-nrfutil`. On Linux the port is `/dev/ttyACM0` and the first command is `stty -F`.

## Build from source (optional)

```sh
./build.sh          # first run installs Zephyr SDK 0.16.8 + nRF Connect SDK v2.7.0 into ~/yuyin-fw (~3 GB)
DEBUG=1 ./build.sh  # with pairing debug logs
```

Output: `out/yuyin.zip` and `out/yuyin.uf2`. The build is reproducible: it produces the same bytes as `prebuilt/`.

## Pitfalls we hit

1. Omi's `main`-branch devkit firmware crashes on DevKit 1 at boot — only use the 1.0.4 base.
2. Zephyr defaults to `BT_SMP_ENFORCE_MITM=y`, which rejects Just Works pairing — must be off.
3. If the pendant sends a Security Request right after connecting, iOS/macOS fail pairing. Instead it waits: the phone gets "insufficient encryption" when subscribing to audio and starts pairing itself.
4. Without `BT_PRIVACY`, Zephyr doesn't hand its identity key (IRK) to the phone and iOS refuses to bond. It's on, but advertising still uses the fixed identity address so unpaired phones don't see a "new device" every 15 minutes.
5. After many failed attempts iOS silently refuses: forget the device in iPhone Settings → Bluetooth, toggle Bluetooth, try again with the screen on.
6. Up to yy3, a Bluetooth (bootloader OTA) flash needed one power cycle before the new firmware would start. The bootloader (Adafruit UF2 0.6.1) does not reset the chip after a Bluetooth update; yy4 resets itself once at the very start of every boot.
7. Zephyr sends a Security Request by itself when a phone it remembers reconnects (`BT_GATT_AUTO_SEC_REQ`). An iPhone that has lost its key ("Forget This Device", restore) answers "Pairing Failed" and never pairs again, so the pendant and its own phone connect and drop every 5 s. Off since yy5, together with `BT_SMP_ALLOW_UNAUTH_OVERWRITE=y` so that phone can pair again.
8. The bootloader's receive queue overflows with the iOS DFU library's default of 12 packets per receipt ("Operation failed" on the first batch). The app and `tools/ble_dfu.py` use 8.

## For developers

- Open the USB serial port: the pendant prints one status line (version, boot counters, what the chip looked like at first entry).
- `stty -f /dev/cu.usbmodemXXXX 2400` reboots into the bootloader's Bluetooth update mode (name `AdaDFU`), to test an over-the-air update from a computer: `python3 ../tools/ble_dfu.py prebuilt/yuyin-1.0.4-yy5.zip --already-in-dfu`. 1200 baud is the USB serial update mode as before.

## Known limits

- While no phone is connected (phone out of range, Bluetooth off), anyone nearby can pair with the pendant and listen. The link is encrypted, but pairing is open. Switch the pendant off when you leave it somewhere.
- An update over Bluetooth that fails can leave no firmware on the pendant (the bootloader erases the old one first). If the connection just dropped, the pendant stays in Bluetooth update mode and the app can pick it up again (Firmware → find a pendant stuck in update mode). Seen once: after the bootloader rejected a transfer, the pendant only showed up over USB and had to be flashed with the USB command above. Update with a charged battery and the phone close.
- The bootloader's Bluetooth update mode accepts any firmware from anyone: no signature, no encryption.
