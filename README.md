# Zero Link

Puts the CardputerZero's screen on an R36S handheld and turns the R36S buttons into CPZ keys, over a
USB cable or Wi-Fi. This is the CPZ end: a small app that starts and stops the link, plus the host service that
does the work. The R36S end is [zero-link-r36s](https://github.com/zedward856-spec/zero-link-r36s).

## Use

1. Turn the R36S on first, then connect it to the CPZ's USB-C port with a cable. (Plugged in while
   off, the R36S starts in flashing mode.)
2. Open **Zero Link** on the CPZ and press OK. The status line walks through: waiting for the R36S,
   open Zero Link on the R36S, connected.
3. On the R36S, open **Ports → ZeroLink**.

**Over Wi-Fi** instead: put both on the same network, start the link here, then open Zero Link on the
R36S; it finds the CPZ by itself. The R36S needs a supported USB Wi-Fi dongle, see
[zero-link-r36s](https://github.com/zedward856-spec/zero-link-r36s#wi-fi).

Press OK again to stop the link. The service never starts on its own at boot.

R36S buttons: A = Enter, B = Esc, X = Tab, Y = Backspace, D-pad = F/Z/X/C, sticks = arrow keys
(Fn + F/Z/X/C), hold SELECT + START to quit.

## How it works

`zero-link-host` (Python, runs as root via `zero-link.service`):

- gives the CPZ end of the USB network link the address 10.42.0.1 and listens on TCP :7796;
- reads the panel picture straight from DRM (dumb buffers, or dma-buf for apps running under cage),
  falling back to `/dev/fb0`, and sends it as RGB565 frames (zlib-compressed over Wi-Fi);
- types the keys it gets back through a uinput keyboard named `zero-link-r36s`;
- drops DRM master and closes the card when idle, so other apps can take the panel;
- broadcasts a UDP beacon on :7797 so an R36S on the same Wi-Fi can find it.

## Install

Download the `.deb` from [Releases](https://github.com/zedward856-spec/zero-link/releases), copy it to
the CPZ, then:

    sudo apt install ./zero-link_<version>_arm64.deb

## Build

Desktop (SDL) build of the app for development:

    cmake --preset linux-x86-64 && cmake --build build/desktop

The device package (app, host service and unit) is built by `tools/build-deb.sh`.

## Credits and licence

Based on the [CardputerZero Template](https://github.com/CardputerZero/Template) (MIT). MIT licence,
see `LICENSE`. Fonts carry their own licences, see `assets/fonts/LICENSE.txt`.
