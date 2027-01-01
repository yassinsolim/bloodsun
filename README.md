<img src="native/mac/app/icon.svg" width="128" alt="">

# Blood Sun

Stream your Mac's screen and sound to any device that runs [Moonlight](https://moonlight-stream.org), and use its mouse and keyboard from there. Blood Sun does the job of [Sunshine](https://github.com/LizardByte/Sunshine) and is written in [Blood](https://blood-lang.org).

> **Early version.** It works, but it's new, and Blood itself is pre-alpha. Use it on a network you trust, and don't open its ports to the internet.

## Install

You need a Mac with Apple silicon, macOS 15 or later (tested on macOS 26), [Homebrew](https://brew.sh) and [Blood 0.0.27](https://blood-lang.org).

```sh
brew install openssl@4 opus
git clone https://github.com/yassinsolim/bloodsun
cd bloodsun
./build-app.sh
```

Then move `build/Blood Sun.app` to your Applications folder and open it.

macOS ties the app's permissions to its signature, so a new build normally has to be allowed again. If you have a certificate from Xcode, build with `BLOODSUN_SIGN="Apple Development" ./build-app.sh` to keep them.

## Use

1. Open Blood Sun. Its window helps you allow what it needs: recording the screen and sound, and using the mouse and keyboard. macOS also asks about devices on your network.
2. Open Moonlight on the other device. Your Mac shows up by itself. Choose it, and Moonlight shows a PIN.
3. A window opens on the Mac. Type the PIN there, and give the device a name.
4. Choose what to stream in Moonlight:
   - **Desktop** gives your Mac's desktop the shape of the device, so the picture fills it. Everything goes back when you stop.
   - **Mirror** shows the Mac's screen as it is, for when someone is also working on it.

Blood Sun lives in the menu bar. There you can stop a stream, remove devices and turn on **Start at Login**. If its icon doesn't fit there, open the app again: **Options** in its window has the same menu.

On a phone, set the resolution in Moonlight's settings to **Full**, or to **Safe Area** to keep clear of the camera and the rounded corners. If the text is too small or too large, pick another size for the "Blood Sun" screen in System Settings, under Displays, while you stream. macOS remembers it for that device.

### In a terminal

Without the app, build with `blood build -o bloodsun` and run `./bloodsun`. Then it's your terminal that needs the permissions. Pair with `./bloodsun pin 1234 "Living room TV"` in a second terminal. `./bloodsun devices` lists the paired devices, and `./bloodsun forget NAME` removes one. Press Ctrl-C to stop.

| Setting | What it does | Normally |
|---|---|---|
| `BLOODSUN_PORT` | The first port. The others are at fixed distances from it. | 47989 |
| `BLOODSUN_NAME` | The name that Moonlight shows | the Mac's name |
| `BLOODSUN_HOME` | The folder with the pairings and the private key | `~/.config/bloodsun` |

These are environment variables. Sunshine uses the same ports, so quit it first or pick another port.

## What works

- A desktop in the device's shape, from phones to 4K and wide monitors
- HEVC and H.264 up to 4K, at up to 120 frames a second in our tests
- Stereo sound. Clients set to 5.1 also work, but only the front speakers play. 7.1 is untested
- Silent speakers on the Mac while you stream. To hear it there too, turn on "Play audio on PC" (or similar) in Moonlight
- Mouse, scrolling, keyboard and typed text
- Encryption: always for input, and for video and sound when Moonlight asks for it
- Repair of lost packets, tested with 5% loss
- Streams that go on when macOS interrupts the screen recording, or when you close the lid of a MacBook that is plugged in. On battery, a closed lid puts it to sleep

**Desktop** relies on a part of macOS that Apple doesn't document, so an update could break it. Blood Sun would then show the Mac's own screen.

## What's missing

- Controllers, touch and pens
- HDR and AV1
- Windows and Linux
- Starting apps and games by themselves
- More than one viewer: a new one replaces the last

## How it compares

Delay from drawing something on the screen to the encoded picture reaching the client, HEVC, median:

| Stream | Blood Sun | Sunshine pre-release (2026.1230) | Sunshine stable (2026.914) |
|---|---|---|---|
| 1080p at 60 fps | 19.1 ms | 21.3 ms | 62.9 ms |
| 1080p at 120 fps | 18.1 ms | 19.8 ms | 57.1 ms |
| 4K at 60 fps | 23.9 ms | 25.8 ms | 61.7 ms |
| 4K at 60 fps, heavy motion | 25.6 ms | 27.3 ms | 60.0 ms |

That's with **Mirror**, which shows what Sunshine shows. **Desktop** in an iPhone's shape (2796 by 1290 at 60 fps) took 16 to 17 ms.

Blood Sun used 6 to 9% of one CPU core and up to 47 MB of memory. The Sunshine pre-release used 9 to 13% and up to 93 MB. That was Blood Sun in a terminal. The app used up to 114 MB, because it also loads what macOS needs for windows.

The host and the client ran on the same Mac (M5, macOS 26), so this leaves out the network, decoding and the client's screen. Blood Sun and the pre-release took turns for three rounds of 8 seconds per stream; the stable version had one round. The gap to the pre-release is about 2 ms, and single rounds varied by up to 3 ms, so treat those two as close. Both set up Apple's encoder the same way, which Sunshine's developers worked out first. Sunshine also does far more than Blood Sun.

## How it works

`src/` is the program: pairing, the handshake, packets, error correction and sessions, all in Blood. `native/` is a thin layer of C and Objective-C for what the system only offers there: ScreenCaptureKit, VideoToolbox, virtual displays, input events, the menu bar and windows, OpenSSL, Opus and ENet.

`blood test` runs the unit tests. The end-to-end test streams to a client without a window, built on Moonlight's own core library:

```sh
git clone --recursive https://github.com/moonlight-stream/moonlight-common-c /tmp/moonlight-common-c
MOONLIGHT_COMMON=/tmp/moonlight-common-c tests/e2e/run.py
```

It checks pairing with a right and a wrong PIN, seven kinds of streams (one with 5% packet loss), an interrupted recording, a client that vanishes, one client taking over from another, and stopping in the middle of a stream. It also checks that **Desktop** fills the picture, and that your screens go back afterwards, even if Blood Sun is killed. With `--sound` it also plays a quiet tone, and checks that the speakers go silent and come back. It needs [uv](https://docs.astral.sh/uv/), CMake and FFmpeg, shows a small clock in the corner of your screen while it runs, restarts macOS's recording service once (which also interrupts other apps that record the screen), and changes the shape of your screen twice near the end.

## Credits

The protocol was worked out by the [Moonlight](https://github.com/moonlight-stream) and [Sunshine](https://github.com/LizardByte/Sunshine) developers. Blood Sun follows their source code closely, which is why it has the same license, [GPL-3.0](LICENSE). ENet, in `vendor/enet`, is [cgutman/enet](https://github.com/cgutman/enet) at `dc2b340` and is under the MIT license.
