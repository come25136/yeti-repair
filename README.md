# yeti-repair

Repair a Blue Yeti with a corrupted EEPROM from macOS, without Windows.

The Yeti's C-Media CM6400 codec stores its USB descriptor configuration in
a 24C02 I2C EEPROM (256 bytes). When that data is corrupted, the microphone
enumerates as a generic "USB Advanced Audio Device" instead of a Blue Yeti:

| State | Enumerates as | VID:PID |
|---|---|---|
| Healthy | Yeti Stereo Microphone | `B58E:9E84` |
| Corrupted EEPROM | USB Advanced Audio Device | `0D8C:016C` (C-Media default) |

The known fix is C-Media's Windows-only `Config6400.exe`, which rewrites the
EEPROM through the codec's I2C master over USB HID vendor reports. This tool
reimplements that protocol natively on macOS using IOKit.

## Build

```sh
swiftc -O -o yeti-repair yeti-repair.swift
```

## Usage

```sh
./yeti-repair list
./yeti-repair repair firmware.bin --serial 1234AB567C89
```

After a successful repair, unplug and replug the microphone. It should
enumerate as "Yeti Stereo Microphone" (`B58E:9E84`).

| Command | Description |
|---|---|
| `list` | List matching devices (`0D8C:016C` / `B58E:9E84`) |
| `dump <file>` | Read the 256-byte EEPROM to a file, with hexdump |
| `verify <file>` | Check the EEPROM matches a file byte for byte |
| `write <file> --serial 1234AB567C89` | Write an arbitrary 256-byte image with serial `1234AB567C89` applied (backs up current contents first) |
| `repair <image> --serial 1234AB567C89 [--force]` | Dump, back up, write the known-good image `<image>` with serial `1234AB567C89` (max 22 chars, from the label on the microphone), verify |

Options: `--force` (repair only: write even when the EEPROM already looks
healthy),
`--vid HEX --pid HEX` (target a specific device), `--verbose` (log HID
reports).

Repair policy:

- Always saves the current EEPROM to `yeti-repair-backup-<timestamp>.bin`
  before writing.
- If corruption is confined to the header area and the strings are intact,
  restores only the first 16 bytes, preserving the unit's own configuration
  and serial.
- Otherwise writes the known-good image. The serial string written is
  always the one given with `--serial`.
- Reads the EEPROM back after writing and verifies it byte for byte.

## Protocol

Reverse-engineered from `CM_HID7.dll` (`rmBurnEEPROM` /
`rmReadDataFromI2C` / `rmWriteDataIntoI2C`). All transfers are HID output
reports (ID 1, 16 bytes) driving the CM6400's I2C master; the EEPROM is at
I2C address `0xA0`.

| Purpose | Report |
|---|---|
| I2C setup (write) | `01 00 00 00 00 80 09 A0 <addr> 00 <data...>` |
| I2C setup (read) | `01 00 00 00 00 80 09 A1 <addr> 00` |
| Trigger | `01 00 00 00 00 93 03 <len> <80=write/82=read> 01` |
| Read request | `01 00 00 00 00 96 01 01` |
| Clear interrupt | `01 00 00 00 00 FF 01 <cmd>` |
| Read response (input) | `01 xx xx xx xx 83 <flags&0x10> <data...>` |

Notes:

- The trigger byte 8 must be `0x80` (write) / `0x82` (read). With `0` there,
  the codec ACKs but never touches the EEPROM: reads return zeros and
  writes silently do nothing.
- The original tool transfers 1 byte at a time with 10 ms sleeps; writes
  here do the same. Reads use 8 bytes per transaction.
- The serial length byte at offset `0x76` is the USB string descriptor
  length (`2 + 2 * characters`), not the character count.
- `IOHIDDeviceSetReport` occasionally fails with `0xe00002bc` mid-transfer;
  sends are retried with a short pause.
- If opening the device fails with a not-privileged error, grant Input
  Monitoring to your terminal in System Settings > Privacy & Security.

## Known-good image

`firmware.bin` is a 256-byte Yeti EEPROM dump circulated with the
Config6400 repair procedure; its serial field is a placeholder. Pass it
(or any other 256-byte known-good dump) to `repair` as the image argument. EEPROM
images are not interchangeable across board revisions: a dump from a
different revision may carry a different register map and even the generic
`0D8C:016C` IDs. Prefer `repair`, which preserves your unit's own data
where possible, over writing a foreign dump with `write`.

## Disclaimer

This writes to your microphone's EEPROM. It backs up the current contents
first and verifies after writing, but use it at your own risk.

## License

MIT
