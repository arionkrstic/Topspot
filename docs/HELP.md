# Topspot help (draft)

*Draft of 19 December 2026. Written from the current source code. Topspot has not yet been built or tried on devices, so wording, speeds and behaviour may change before release. Privacy: [PRIVACY-TOPSPOT.md](PRIVACY-TOPSPOT.md).*

Topspot lets your Mac use your iPhone's cellular data. Your Mac finds and controls the iPhone over Bluetooth, and the data goes over a direct peer-to-peer Wi-Fi link, over Bluetooth, or over a USB cable if you choose it. Personal Hotspot stays off.

## What you need

- A Mac with macOS 14.5 or later and an iPhone with iOS 17.5 or later and cellular data.
- Topspot on both, with Bluetooth on and allowed for Topspot on both devices. Without Bluetooth, nothing works: it carries the control link in every mode.
- Local network access allowed for Topspot on both devices, for peer-to-peer Wi-Fi. If you decline, Bluetooth and USB still work.
- Cellular data turned on for Topspot on the iPhone (Settings › Cellular). Topspot never falls back to the iPhone's Wi-Fi for your Mac's traffic.

## Pair your iPhone and Mac

You pair once. Only a Mac you paired can use your iPhone.

1. On the iPhone, open Topspot and tap **Pair a Mac**. Pairing stays open for two minutes.
2. On the Mac, open Topspot from the menu bar and choose **Pair an iPhone…** (or **Pair another…**).
3. Both devices show a six-digit code. Check that the codes are the same.
4. If they match, tap **Codes match** on the iPhone and click **Codes match** on the Mac. If they differ, choose **Don't match** on either device: nothing is saved. Then try again.

The Mac shows "Paired." when both sides have confirmed. Each pairing window allows three attempts. After five failed attempts within ten minutes the iPhone refuses pairing for ten minutes, and each further lockout doubles, up to a day. The iPhone tells you how long to wait.

Only confirm when both screens show the same code. A code that differs means your Mac is talking to some other device.

## Connect

1. On the iPhone, open Topspot and tap **Start**. Keep the app open on screen (see "When the iPhone is locked").
2. On the Mac, open Topspot from the menu bar, pick your iPhone and a data mode, and click **Connect**.
3. When the menu says **Connected**, set the apps you want, or the Mac's network settings, to use the SOCKS proxy **127.0.0.1**, port **17890**. On the Mac this is under System Settings › Network › your network › Details › Proxies › SOCKS proxy.

Topspot does not change your Mac's network settings itself yet. While Topspot is not connected, apps set to use the proxy have no Internet, so turn the proxy setting off when you finish.

The menu shows rates up and down, the bytes used this session and how long you have been connected. The iPhone shows which Mac is connected, the link in use, Bluetooth and cellular state, traffic, and warnings when it is hot or its battery is low.

**Stop** on the iPhone disconnects every Mac and ends the Lock Screen status. **Disconnect** on the Mac ends its session; **Quit Topspot** disconnects first.

## Data modes

Choose the mode in the Mac menu under **Data**. Bluetooth always carries control, whatever the mode.

| Mode | What it does |
|---|---|
| **Auto** (default) | Starts on peer-to-peer Wi-Fi. While traffic is light it may move to Bluetooth, and back to Wi-Fi when you need more speed. Never uses USB. When it switches, open connections carry on where possible. The switching thresholds are not yet tuned. |
| **Peer-to-peer Wi-Fi only** | A direct Wi-Fi link between the two devices, without a router or Personal Hotspot. If it fails, Topspot retries it and does not switch to another link. Wi-Fi must be turned on on both devices; whether it works when neither is joined to a network is still to be checked on devices. |
| **Bluetooth only** | Data goes over Bluetooth. Much slower than Wi-Fi; suited to light use such as messages and email. Speeds have not been measured yet. |
| **USB only** | Data goes over a USB cable, used only when you choose this mode. Plugging in a cable to charge never switches to it. Connect only the iPhone running Topspot; with more than one iPhone attached, USB only won't start. The iPhone may ask you to trust the Mac first. In a sandboxed build, macOS may not let Topspot reach the USB service, and the menu then says USB only is unavailable. |

If a mode can't run, the menu says why (for example "Connect a USB cable to use USB only") instead of quietly using another link.

## Why Personal Hotspot stays off

Topspot never turns on, joins or uses Personal Hotspot, and you don't need to enable it. Its peer-to-peer Wi-Fi link checks the path it actually runs on and refuses a link that goes through Personal Hotspot or a shared Wi-Fi network. Topspot makes no promise about how your carrier counts this traffic; it uses your plan's cellular data like the iPhone's own.

## When the iPhone is locked

Whether sharing continues while the iPhone is locked or Topspot is in the background is still being measured, and Topspot makes no claim that it does. For now:

- Keep Topspot open on the iPhone's screen while you share, or use Pocket Mode.
- If your Mac loses the connection, open Topspot on the iPhone. The Mac menu shows **Reconnecting Bluetooth** and tries again for a short time before it reports that it lost the connection.

## Pocket Mode

Pocket Mode keeps Topspot on screen with the display black and as dim as possible, so you can put the iPhone away while it shares.

- **Your iPhone stays unlocked.** Anyone holding it can use it. Topspot warns you every time before it starts.
- The screen goes black at the lowest brightness and auto-lock is paused. The display still uses some power.
- To leave, hold the screen for about a second and a half. With VoiceOver, activate the screen.
- It ends by itself if you leave the app, if the iPhone gets hot, or if the battery drops below 10% while unplugged. Brightness and auto-lock are restored when it ends. If the app is closed abruptly, brightness may stay low; raise it in Control Center.

## Keep the Mac awake

**Keep Mac awake while connected** in the Mac menu stops the Mac sleeping when idle, only while it is connected with Internet. It is off each time Topspot opens. It pauses when the Mac is hot or on battery below 20%, and it ends when you disconnect or quit.

It does not keep the Mac running with the lid closed. Never run a Mac in a closed bag: it can overheat.

## Remove a paired device

- **On the iPhone:** under **Paired Macs**, swipe a Mac and tap **Remove**, then confirm. It is disconnected at once and must pair again before it can use the iPhone.
- **On the Mac:** under the iPhone picker, click **Remove…** next to the iPhone, then confirm. A session with it ends at once, and you must pair the two again before the Mac can use it. Removing the Mac on the iPhone also stops it using that iPhone.

## Share diagnostics

If something goes wrong, a timeline of connection events helps find out why. It holds event types, link names and times in seconds since the app started, and no sites, addresses, device names, identifiers, keys or traffic. It lives in memory and is lost when the app quits.

- **iPhone:** **Diagnostics** › **Share diagnostics** opens the share sheet.
- **Mac:** **Copy diagnostics** copies it to the clipboard, ready to paste. Universal Clipboard may pass it to your other Apple devices.

It leaves your device only when you send it. Details are in the [privacy policy](PRIVACY-TOPSPOT.md#diagnostics-you-choose-to-share). To report a problem: [maintainer contact].
