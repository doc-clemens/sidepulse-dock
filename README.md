<p align="center">
  <img src="assets/icon.png" width="128" alt="SidePulse Dock icon">
</p>

<h1 align="center">SidePulse Dock</h1>

<p align="center">
  A macOS companion for the <a href="https://sidepulse.io">SidePulse Pro</a> LED bar: an ambient status light for Claude and ChatGPT/Codex,<br>
  your voice, Siri, a music light show for Apple Music and Spotify, and your battery, mirrored as a glow under your Dock.
</p>

<p align="center">
  <img src="assets/dock.gif" width="720" alt="The Siri demo glowing under the Dock">
</p>

> **Unofficial.** A community project, not made by or affiliated with the makers of SidePulse. It works alongside the official SidePulse app.

## What the bar shows

| State | |
|---|---|
| **Claude working**: orange scanner | <img src="assets/working.gif" width="320"> |
| **Claude done**: two flashes, then a green shimmer until you look | <img src="assets/done.gif" width="320"> |
| **Waiting for you**: double white blink | <img src="assets/attention.gif" width="320"> |
| **Dictation**: level meter while Claude uses the microphone | <img src="assets/voice.gif" width="320"> |
| **ChatGPT / Codex**: the same states in blue | <img src="assets/chatgpt.gif" width="320"> |
| **Both at once**: Claude left, ChatGPT right | <img src="assets/split.gif" width="320"> |
| **Music**: light show to the beat (Apple Music, Spotify) | <img src="assets/lightshow.gif" width="320"> |
| **Siri**: listening, thinking, answering | <img src="assets/siri.gif" width="320"> |
| **Idle**: dim battery gauge | <img src="assets/battery.gif" width="320"> |

## Music light show

Turn your desk into a little club: play your favourite music in Apple Music or Spotify and the bar runs a live light show. It detects genre and beat, fades to a new colour gradient between songs, sets accents on the beat and fires a short strobe when the drop hits.

Right-click the menu bar icon > *Music Light Show* to switch it off and get the classic equalizer in violet, magenta, pink and white.

## Menu bar

<p align="center">
  <img src="assets/panel.png" width="232" alt="Automatic">&nbsp;&nbsp;
  <img src="assets/panel-torch.png" width="232" alt="Flashlight">&nbsp;&nbsp;
  <img src="assets/panel-history.png" width="232" alt="History">
</p>

- **Automatic** (left): the bar follows Claude, ChatGPT, Siri and your music. Pick a colour on the wheel to override it.
- **Flashlight** (middle): all LEDs white, from warm to cool.
- **History** (right): click the status line to see what the bar showed and when.

The menu bar icon shows the 8 LEDs live as a glass ring. Right-click it to run the demo (a tour through every state, about 2 minutes, while normal operation pauses), switch the music light show, show the official SidePulse icon, or quit. The Dock glow is switched on and off in the panel.

## Mirror Mode: use it with the native SidePulse animations

<img src="assets/menubar.png" width="260" align="right" alt="Menu bar panel in Mirror Mode">

SidePulse Dock also works on its own, on top of whatever the SidePulse app shows. Turn on **Mirror Mode** with the button next to power (yellow when on):

- SidePulse Dock stops driving the bar. Its own animation profile is switched off, so the SidePulse app plays its native animations again. If you picked another profile in the SidePulse app, that choice is left alone.
- **Works with native or custom animations.** The Dock glow and the menu bar ring mirror exactly what the LEDs show: the SidePulse app's built-in animations, another profile, or your own LED code. Write your own `.LED` programs or animation profiles for the SidePulse and SidePulse Dock simply mirrors them.
- Flashlight and colour wheel still work and take over the bar while they are on.
- Turn Mirror Mode off and the SidePulse Dock profile comes back. The setting is remembered across restarts.

<br clear="right">

## Install

Requires an Apple silicon Mac with macOS 14.2+, a SidePulse Pro and the official [SidePulse app](https://sidepulse.io).

1. Download the zip from the [latest release](../../releases/latest) and unzip it.
2. In Terminal, in that folder, run `./install.sh`.
3. Restart the SidePulse app once.

From source: `git clone https://github.com/doc-clemens/sidepulse-dock.git && cd sidepulse-dock && ./install.sh` (needs `xcode-select --install`). To remove: `./uninstall.sh`.

macOS asks for the microphone (dictation meter), system audio (equalizer) and, optionally, accessibility (exact Dock width).

## How it works

The SidePulse app's hooks detect when Claude or Codex is working, done or waiting. SidePulse Dock adds an animation profile for those states and drives everything else (meter, music light show, Siri, battery, split bar) through the SidePulse daemon. The Dock glow replays what is actually on the bar. The background service starts when the SidePulse is plugged in. Opened from Applications without one, the panel stays greyed out with "No SidePulse connected" until you plug it in.

```sh
B="$HOME/Applications/SidePulse Dock.app/Contents/MacOS/sidepulse-dock"
"$B" demo all      # tour through every state (also: right-click > Run Demo)
"$B" overlay off   # Dock glow off
```

Developing: `scripts/build-app.sh` builds the app, `scripts/package-release.sh` the release zip, `scripts/render-demos.sh` the GIFs and screenshots above.

## License

[MIT](LICENSE)
