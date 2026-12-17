# Screen share for KOReader

Mirror your KOReader screen live to a web browser on your computer, over USB or Wi-Fi, and record it as a video. Nothing to install on the computer.

## Install

1. Plug the Kindle into your computer.
2. Copy the `screenshare.koplugin` folder into `koreader/plugins/` on the Kindle.
3. Restart KOReader.

## Use over USB (no Wi-Fi needed)

1. Plug the Kindle into the computer.
2. In KOReader: **Tools (wrench) → More tools → Screen share → Start screen share over USB**.
3. After 10–20 seconds the Kindle shows the address. It's always `http://169.254.15.244:8765`, so you can bookmark it.
4. Open it in Chrome or Edge. Windows can take up to a minute to set up the connection the first time, and the page connects by itself when it's ready.
5. When you're done, tap **Stop screen share**. That switches the cable back to file transfer. If the computer still doesn't see the Kindle's files, unplug the cable and plug it back in.

While USB sharing is on, the computer can't see the Kindle's files.

**If Windows shows the Kindle as a COM port** ("USB Serial Device" under *Ports* in Device Manager) instead of a network adapter, do this once per PC: right-click it → **Update driver** → **Browse my computer** → **Let me pick from a list** → **Network adapters** → **Microsoft** → **Remote NDIS Compatible Device**.

**If it doesn't come up**, tap **Switch USB back to file transfer** and send `screenshare-usb.log` from the Kindle's main folder to whoever is helping you.

## Use over Wi-Fi

1. In KOReader: **Tools (wrench) → More tools → Screen share → Start screen share over Wi-Fi**.
2. KOReader turns on Wi-Fi if needed and shows an address like `http://192.168.1.42:8765`.
3. Open that address in Chrome or Edge on a computer on the **same Wi-Fi**.

In the viewer:

- **Full quality / Half size**: half size sends 4x less data if updates feel slow.
- **Invert**: use this if KOReader is in night mode and the picture looks reversed.
- **Screenshot**: saves a PNG.
- **Record**: records until you press Stop, then downloads an MP4 (WebM in browsers that can't make MP4).
- **⛶**: fullscreen.

Tip: to start and stop sharing without opening the menu, assign **Toggle screen share (USB)** or **(Wi-Fi)** to a gesture (Settings → Taps and gestures → Gesture manager → pick a gesture → General).

### OBS

Add a **Browser** source with the URL `http://<kindle-ip>:8765/?bare` to get just the screen with no toolbar.

## Troubleshooting

- **The page never loads.** Many school and dorm networks block devices from talking to each other. Turn on your computer's mobile hotspot (Windows: Settings → Network → Mobile hotspot) and connect the Kindle to it.
- **It stops when the Kindle sleeps.** Wi-Fi turns off when the Kindle sleeps. Wake it up and the viewer reconnects by itself.
- **The port is taken.** Set a different one by adding `["screenshare_port"] = 9000,` to `koreader/settings.reader.lua` while KOReader is closed.

## How it works

The plugin hooks KOReader's screen refreshes, so it knows exactly which rectangle changed every time. It does not poll or compare frames. The browser asks the Kindle for anything new since the last update. The Kindle answers right away with the current pixels of the changed areas, as 8-bit grayscale compressed with zlib. Pen strokes are tiny rectangles, so they show up almost instantly.
