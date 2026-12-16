# Bulk PDF Printing App for Niimbot Thermal Printers

Open a 50 × 30 mm label PDF, choose the inclusive page range, connect
your NIIMBOT M2_H over Bluetooth or USB, and click **Print Range**. One PDF
page prints as one label. The same print action sends every selected page.

Download the universal app for macOS 13 or newer, unzip it, and open
**Bulk PDF Printing App for Niimbot Thermal Printers.app**. [Latest release](https://github.com/yeutterg/niimbot-pdf-label-printer/releases/latest)

- **Bluetooth**. Power on the printer, click **Scan**, select the printer, and
  click **Connect**. Grant Bluetooth access when macOS asks.
- **USB**. Plug in a USB data cable, choose **USB**, click **Refresh**, then
  select the macOS USB serial port and click **Connect**.
- Use 50 × 30 mm gap-label stock and its matching ribbon. The app targets the
  M2_H's 300 dpi printhead and slightly insets the PDF to fit the printable area.
- **Darkness** sets the gray level that prints black (default 150; higher
  prints darker). Raise it if thin lines or light gray print faintly.
- If a job stops, the status explains the printer error. Fix it, tear off any
  partly printed label, and click **Resume from Page N** to reconnect and print
  the rest of the same range. Start with one page to check alignment on your stock.

## Build

Run `./build.sh` on macOS with Xcode or Command Line Tools. The script writes
`build/Bulk PDF Printing App for Niimbot Thermal Printers.zip`, which contains an ad-hoc-signed universal app
for macOS 13 or newer. Unzip it and open **Bulk PDF Printing App for Niimbot Thermal Printers.app**.

Run the printer simulation on macOS with:

```sh
xcrun swiftc -swift-version 5 PrinterJob.swift Tests/Smoke.swift -o /tmp/pdf-label-printer-smoke
/tmp/pdf-label-printer-smoke
```

The app uses the M2_H's B1 print commands over its Bluetooth data channel or
115200-baud USB serial port. [M2_H model and printhead](https://printers.niim.blue/hardware/niimbot-m2h/),
[M2_H print commands](https://github.com/iscarelli/niimbot-web-bluetooth/blob/main/docs/protocol-v4.md),
[USB serial transport](https://github.com/MultiMote/niimbluelib/blob/main/src/client/serial_impl.ts).
