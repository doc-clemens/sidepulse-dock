<p align="center">
  <img src="assets/icon.png" width="128" alt="SidePulse Dock icon">
</p>

<h1 align="center">SidePulse Dock</h1>

<p align="center">
  A macOS companion for the <a href="https://sidepulse.io">SidePulse Pro</a> LED bar: an ambient status light for Claude and ChatGPT/Codex,<br>
  your voice, Siri, a music light show for Apple Music, Spotify and Philips Hue, a Keynote presenter timer and your battery,<br>
  mirrored as a glow under your Dock.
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
| **Charger and lid**: battery level flashes up when you plug in or unplug the charger or close the lid | <img src="assets/charger.gif" width="320"> |
| **Keynote**: presenter timer as a bar, green, then yellow, red when time is up | <img src="assets/keynote.gif" width="320"> |

## Music light show

Turn your desk into a little club: play your favourite music in Apple Music or Spotify and the bar runs a live light show. It detects genre and beat, fades to a new colour gradient between songs, sets accents on the beat and fires a short strobe when the drop hits.

Right-click the menu bar icon > *Music Light Show* to switch it off and get the classic equalizer in violet, magenta, pink and white.

### Sync with Philips Hue

<img src="assets/panel-hue.png" width="232" align="right" alt="Hue settings in the panel">

Take the show beyond your desk. Click the Hue button in the panel, press the button on your Hue Bridge and tick the lights that should join. SidePulse Dock streams to them over the Hue Entertainment API at 50 frames per second, so they follow the bar in real time:

- **Gradient light strips** play the bar in three zones: the outer LEDs on the left and right, the two middle LEDs in the centre.
- **Wall washers** stack it vertically: the base colour at the bottom, then two layers of LEDs that move further out from the centre of the bar towards the top.
- **Regular lights** hold the song's base colour, switch to the accent colour on the highlights and join the strobe on the drop.

While the Hue show is on, the bar shows only the music. Set the brightness of your Hue lights in the Hue view. When you stop the music or switch the light show off, your lights go back to the scene they had before.

<br clear="right">

### Simulator

Right-click the menu bar icon > *Open Simulator* to watch the show live on screen: the 8 LEDs of the bar and, if Hue is connected, a preview of your light strip, wall washer and lights. It works without a SidePulse, too. Just open SidePulse Dock from Applications.

<p align="center"><img src="assets/simulator.gif" width="518" alt="Simulator"></p>

## Keynote presenter timer

Present in Keynote and the bar becomes your timer. SidePulse Dock reads the countdown of the presenter display (or a rehearsal) and shows the remaining time as a bar that shrinks from 8 LEDs to none: green, yellow from 20 % of the time left, and all 8 LEDs pulsing red once you run over. While the presentation runs, the timer has top priority. Set a countdown in Keynote's presenter display; the timer needs accessibility access to read it.

Switch it on or off with right-click > *Keynote Timer*, or in Terminal:

```sh
B="$HOME/Applications/SidePulse Dock.app/Contents/MacOS/sidepulse-dock"
"$B" keynote status         # on/off and the current threshold
"$B" keynote yellow 20%     # yellow from 20 % of the total time left (or: 1m, 90s before the end)
"$B" keynote off
"$B" demo keynote           # 40 s countdown with over time
```

## Battery

When idle, the bar is a dim battery gauge. Plug in or unplug the charger, or close the lid, and the battery level flashes up for a moment on top of everything else, with a charging pulse on the top LED when the charger is on. When the battery is at 10 % or less, a warning pulse reminds you to plug in. Try it with `"$B" demo battery-flash` while SidePulse Dock is running.

## Menu bar

<p align="center">
  <img src="assets/panel.png" width="232" alt="Automatic">&nbsp;&nbsp;
  <img src="assets/panel-torch.png" width="232" alt="Flashlight">&nbsp;&nbsp;
  <img src="assets/panel-history.png" width="232" alt="History">
</p>

- **Automatic** (left): the bar follows Claude, ChatGPT, Siri and your music. Pick a colour on the wheel to override it.
- **Flashlight** (middle): all LEDs white, from warm to cool.
- **History** (right): click the status line to see what the bar showed and when.

The menu bar icon shows the 8 LEDs live as a glass ring. Right-click it for:

- **Run Demo**: a tour through every state, about 2 minutes, while normal operation pauses. Click again to stop it.
- **Music Light Show**: the light show or the classic equalizer.
- **Keynote Timer**: the presenter timer on or off.
- **SidePulse Icon in Menu Bar**: show the official SidePulse icon as well.
- **Open Simulator**: the bar and your Hue lights on screen.
- **Quit SidePulse Dock**.

The Dock glow is switched on and off in the panel. It hides itself while a Keynote presentation or rehearsal runs or another app covers the whole screen (full screen, slideshow), so it never shows up in your presentation.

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

macOS asks for the microphone (dictation meter), system audio (equalizer) and, optionally, accessibility (exact Dock width, Keynote timer).

## How it works

The SidePulse app's hooks detect when Claude or Codex is working, done or waiting. SidePulse Dock adds an animation profile for those states and drives everything else (meter, music light show, Siri, battery, split bar) through the SidePulse daemon. The Dock glow replays what is actually on the bar. The background service starts when the SidePulse is plugged in. Opened from Applications without one, SidePulse Dock still runs (Dock glow, Hue, simulator) and hands over to the background service as soon as you plug the SidePulse in.

```sh
B="$HOME/Applications/SidePulse Dock.app/Contents/MacOS/sidepulse-dock"
"$B" demo all      # tour through every state (also: right-click > Run Demo)
"$B" overlay off   # Dock glow off
"$B" keynote off   # Keynote timer off
```

Developing: `scripts/build-app.sh` builds the app, `scripts/package-release.sh` the release zip, `scripts/render-demos.sh` the GIFs and screenshots above.

## License

[MIT](LICENSE)
