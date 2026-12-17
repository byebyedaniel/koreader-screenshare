# KOReader Screen Share

Mirror your KOReader screen live to any computer's web browser, and record it as a video. Works over **USB** or **Wi-Fi**, and you don't install anything on the computer.

![Handwriting on a Kindle Scribe, recorded with Screen Share](docs/demo.gif)

*Above: a recording made with the plugin while writing on a Kindle Scribe.*

## Features

- **Live mirror** of everything KOReader draws, including fast pen strokes from note-taking plugins.
- **Record** to MP4 (or WebM) at 30 fps, right from the browser.
- **Screenshots** saved as PNG.
- **USB or Wi-Fi.** USB mode switches the Kindle's port into network mode by itself, so you don't need USBNetLite.
- **Nothing to install on the computer.** The Kindle serves the viewer page itself, and any modern browser works.
- **OBS-ready:** add `?bare` to the address for a clean browser source.
- Sends only the parts of the screen that changed, compressed, so updates are quick.

## Requirements

- A jailbroken Kindle with [KOReader](https://github.com/koreader/koreader) installed. It was built and tested on a Kindle Scribe. Since it only uses KOReader's own drawing system, Wi-Fi mode should also work on other e-readers that run KOReader. USB mode is Kindle-only.
- Chrome, Edge, Safari or Firefox on the computer. Chrome or Edge is recommended for recording.

## Install

1. Download **`screenshare.koplugin.zip`** from the [latest release](https://github.com/byebyedaniel/koreader-screenshare/releases/latest) and unzip it. You can also use **Code → Download ZIP** on this page.
2. Plug the Kindle into your computer and copy the **`screenshare.koplugin`** folder into **`koreader/plugins/`**.
3. Restart KOReader.

## How to use

### 1. Open the menu

In KOReader, tap the top of the screen, open the **Tools** tab (🛠), go to **More tools**, then **Screen share**.

<img src="docs/koreader-menu.png" alt="KOReader More tools menu with Screen share" width="420">

### 2. Start sharing

Pick one of these:

| Option | When to use it |
|---|---|
| **Start screen share over USB** | The Kindle is plugged into the computer. The address is always `http://169.254.15.244:8765`, so you can bookmark it. |
| **Start screen share over Wi-Fi** | The Kindle and computer are on the same Wi-Fi. The Kindle shows its address, like `http://192.168.1.42:8765`. |

### 3. Open the address on your computer

The Kindle's screen appears live in your browser.

![The viewer in a browser, showing the Kindle home screen](docs/viewer.png)

| Button | What it does |
|---|---|
| **Full quality / Half size** | Half size sends 4× less data if updates feel slow. |
| **Invert** | Use it if KOReader is in night mode. |
| **Screenshot** | Saves a PNG of the current screen. |
| **● Record** | Records until you press **Stop**, then downloads the video. While recording, a red **REC** timer shows and the screen is outlined in red. |
| **⛶** | Fullscreen. |

### 4. Stop

Tap **Screen share → Stop screen share**. In USB mode this also switches the cable back to file transfer.

**Tip:** to start or stop without opening the menu, assign **Toggle screen share (USB)** or **(Wi-Fi)** to a gesture. Go to **Settings → Taps and gestures → Gesture manager**, pick a gesture, and look under **General**.

### Using it in OBS

Add a **Browser** source with `http://<address>:8765/?bare` to get just the screen with no toolbar.

## Troubleshooting

**Wi-Fi: the page never loads.** School, dorm and guest networks often block devices from talking to each other. Use USB mode. Or turn on your computer's mobile hotspot (Windows: *Settings → Network & internet → Mobile hotspot*) and connect the Kindle to it.

**USB: Windows shows the Kindle as a COM port** ("USB Serial Device" under *Ports* in Device Manager) instead of a network adapter. You only need to fix this once per PC. Right-click it, then go to **Update driver → Browse my computer → Let me pick from a list → Network adapters → Microsoft → Remote NDIS Compatible Device**.

**USB: the page takes a while.** Windows can take up to a minute to set up the connection the first time. The page connects by itself once it's ready.

**USB: the computer no longer sees the Kindle's files.** Tap **Screen share → Switch USB back to file transfer**, then unplug the cable and plug it back in. Restarting the Kindle also resets it.

**USB mode says it didn't come up.** Send `screenshare-usb.log` from the Kindle's main folder in a [new issue](https://github.com/byebyedaniel/koreader-screenshare/issues).

**Sharing stops when the Kindle sleeps.** Wake it up and the viewer reconnects on its own.

**The port is taken.** With KOReader closed, add `["screenshare_port"] = 9000,` to `koreader/settings.reader.lua`.

## How it works

```
KOReader ── draws ──▶ screen
   │  (plugin hooks every refresh and notes the rectangle that changed)
   ▼
tiny web server in the plugin ──USB or Wi-Fi──▶ browser (viewer.html, served by the Kindle)
```

- **Capture:** the plugin wraps KOReader's refresh calls, both the normal repaint path and the direct path drawing apps use for fast pen strokes. It always knows exactly which rectangle changed, without polling or comparing frames.
- **Streaming:** the browser keeps asking "anything new since version *N*?" and the Kindle answers as soon as something changes. It sends the current pixels of the changed rectangles as 8-bit grayscale, compressed with zlib. A pen stroke is a handful of tiny rectangles, so it arrives almost instantly.
- **USB mode:** Kindle firmware has a built-in USB networking mode, the same one USBNetLite uses. The plugin turns it on and gives the Kindle a link-local address (`169.254.15.244`). Computers give themselves an address on that same network when there's no router, so it connects with no setup.
- **Recording:** happens entirely in the browser. It redraws the live view onto a canvas 30 times a second and records it with the browser's built-in video recorder.

## License

[MIT](LICENSE)
