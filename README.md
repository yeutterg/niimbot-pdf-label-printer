# Bulk PDF Printing App for Niimbot Thermal Printers

Print a multi-page label PDF on a NIIMBOT M2_H, one label per page, over
Bluetooth or USB. The app works top to bottom in three steps.

Download the universal app for macOS 13 or newer, unzip it, and open
**Bulk PDF Printing App for Niimbot Thermal Printers.app**. [Latest release](https://github.com/yeutterg/niimbot-pdf-label-printer/releases/latest)

1. **Connect printer**.
   - **Bluetooth**: power on the printer, click **Scan**, select it, and click
     **Connect**. Grant Bluetooth access when macOS asks.
   - **USB**: plug in a USB data cable, choose **USB**, click **Refresh**, select
     the serial port, and click **Connect**.
2. **Open label PDF**. Click **Open PDF…** or drop a PDF on the window. Scroll
   the preview to see every page. The badge shows the page at the top and
   whether it is in the print range. Use the arrows or type a page number to
   jump, and **Start range here** / **End range here** to set the range.
3. **Print**. Check the page range, set **Darkness** (the gray level that
   prints black: default 150, higher prints darker), and click **Print N Labels**.

Messages appear as a banner at the top of the window. If a print stops, the
banner explains the printer error. Fix it, tear off any partly printed label,
and click **Resume from Page N** to reconnect and print the rest.

Make each PDF page the size of one label, such as 50 × 30 mm or 40 × 60 mm.
The page width runs across the printhead and its height runs along the feed.
Labels print at true size at 300 dpi, centered on the printhead. Labels up to
50 mm wide work; content wider than the 48.8 mm printable width is scaled down
slightly. A page wider than 50 mm that fits sideways is turned automatically.
Pages in one PDF can be different sizes. Use gap labels and their matching
ribbon, and start with one page to check alignment on your stock.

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
