<img src="docs/banner.png" width="100%" alt="Better Note">

# Better Note

A Mac app that records a call from your own Mac, with no bot joining the meeting, then writes a transcript and a short summary.

It's for anyone who takes calls on a Mac and wants to keep plain files: the audio, a timestamped transcript, and a summary written by your own Claude subscription.

<img src="docs/demo.webp" width="100%" alt="A video call being recorded. The Copilot suggests questions, then the finished summary appears.">

## A closer look

The call, the company and the notes in these pictures are made up.

<table>
<tr>
<td width="50%" valign="top"><strong>The summary</strong><br><br><img src="docs/summary.png" width="100%" alt="A call summary with action items and open questions"><br><br>What was said, who owes what, and what is still open. Each line has the time it came up.</td>
<td width="50%" valign="top"><strong>The Copilot</strong><br><br><img src="docs/copilot.png" width="100%" alt="The Copilot panel with three suggestions"><br><br>Suggests a question to ask, and points out when two answers don&#39;t match.</td>
</tr>
</table>

<p align="center"><img src="docs/window.png" width="75%" alt="The Better Note window in light and dark"><br>One small window, in light or dark.</p>

## What it does

- Records two audio streams: your microphone and the sound your Mac plays (everyone else).
- Transcribes both on the Mac with Apple's speech engine and merges them into one timeline.
- Runs `claude -p` on the transcript to write a summary with a title, key points and action items.
- Optionally records the meeting window as a video, or keeps screenshots with a written log of what was on screen.
- Optionally shows a private Copilot panel during the call that suggests questions to ask.
- Follows your Mac's light or dark mode.

The app saves everything as ordinary files and uploads nothing itself. Summaries and the Copilot send text to Claude through the `claude` command, so you need a Claude account that includes Claude Code (Pro, Max, Team or similar). The free Claude plan doesn't.

## Install

You don't need to know how to code. It takes about fifteen minutes, most of it waiting on downloads.

1. Check your Mac's version: Apple menu, then About This Mac. You need macOS 26 or newer.
2. Open Terminal (in Applications, inside the Utilities folder).
3. Paste this line and press Return, then click Install on the box that comes up. It installs Apple's free developer tools, which is how Better Note gets built on your Mac. Wait for it to finish.

   ```
   xcode-select --install
   ```

4. Install Claude Code, which Better Note uses to write your summaries. Paste this line and press Return. It shows no progress while it downloads, so give it a minute.

   ```
   curl -fsSL https://claude.ai/install.sh | bash
   ```

5. Close Terminal and open it again, then type `claude` and press Return. Follow the prompts in your browser to sign in. Once you're signed in, close Terminal and open it once more.
6. Paste these lines into Terminal one at a time, pressing Return after each. The last one opens the app.

   ```
   git clone https://github.com/dobetterplus/better-note.git
   cd better-note
   ./build.sh --install
   open "/Applications/Better Note.app"
   ```

Better Note is now in your Applications folder.

## First run

macOS asks for each permission the first time it's needed. Allow them all.

1. Start a recording. macOS asks for Microphone, so it can record your side of the call. Allow it.
2. macOS also asks to let Better Note record your Mac's audio, so it can capture everyone else. Allow it. If you miss the box or say no, open System Settings, then Privacy & Security, then Screen & System Audio Recording, and turn Better Note on.
3. Screen recording uses that same Screen & System Audio Recording page. You only need it if you turn on video or screen capture. If Better Note says it can't record the screen, turn it on there.
4. macOS may ask to allow Notifications. Allow it, and Better Note tells you when a summary is ready.
5. The first time you transcribe, macOS may download Apple's speech language files. That happens once and needs an internet connection.
6. If you turn a permission on after Better Note is already open, quit the app and open it again.

If you said no to Microphone and macOS doesn't ask again, open System Settings, then Privacy & Security, then Microphone, and turn Better Note on.

Each meeting is saved in its own folder under `~/Documents/Better Note`.

## Update

To get the newest version, open Terminal and paste:

```
cd better-note && git pull && ./build.sh --install
```

If Terminal says it can't find the `better-note` folder, run `cd ~` first and try again. Then quit Better Note and open it again.

## Where files go

Each meeting gets its own folder named like `2026-09-10 1100`. If you type who the call is with, that goes on the end of the name.

Inside you will find `transcript.md`, `summary.md`, `summary.json`, `meeting.json`, `segments.json` and compressed audio (`mic.m4a`, `system.m4a`). Video and screen logs appear only when you asked for them.

The default location is `~/Documents/Better Note`.

## Settings

Four settings are plain preferences you set from Terminal. Quit and reopen the app after changing one. If you changed the bundle ID in `build.sh`, use yours in place of `com.chriscordon.notetaker`.

- `speakerName`: how your side of the call is labeled in transcripts and in what Claude is told. The default is the first word of your Mac account's full name, or "Me" if there is none.
- `meetingsFolder`: where meeting folders are saved.
- `playbookFile`: an optional file of your own questions for the Copilot. There is none unless you set one.
- `roadFootageFolder`: where video from the road-capture inbox is moved. The default is `~/Movies/Better Note Road Footage`.

For example:

    defaults write com.chriscordon.notetaker speakerName "Sam"
    defaults write com.chriscordon.notetaker meetingsFolder "$HOME/Documents/Calls"
    defaults write com.chriscordon.notetaker playbookFile "$HOME/Documents/my-questions.md"

## Copilot

The Copilot reads your playbook file, if you set one, and suggests which question to ask next. If there is no file, or no lookup tool is set up, it works without them.

## Known rough edges

- The other side of the call is always labeled "Others".
- The "road capture" feature, which processes voice memos from an iCloud folder, is built around the author's setup and is unlikely to be useful as is.

## For developers

Better Note needs macOS 26 or newer and a Swift 6 toolchain: Xcode 26, or the Xcode Command Line Tools. No Xcode project is needed.

`./build.sh --open` compiles the app, makes `build/Better Note.app` and opens it. `./build.sh --install` copies it to `/Applications` instead and removes the build copy. `swift build` makes a plain debug build.

Summaries and the Copilot need the `claude` command (Claude Code), installed and signed in. Better Note looks for it in `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`.

Optional: `ffmpeg` at `/opt/homebrew/bin/ffmpeg` is used as a fallback audio encoder if the built-in one fails.

`build.sh` signs the app with a local certificate named "Notetaker Local Signing" if you have one. To use your own certificate, set `NOTETAKER_SIGNING_IDENTITY`. Without a certificate the app is signed ad hoc, which works, but macOS asks for the permissions again after each rebuild. `./build.sh --reset-permissions` forgets the Microphone and Screen Recording grants for the app, if macOS ever gets stuck. `NOTETAKER_BUNDLE_ID` changes the app's bundle ID, which is `com.chriscordon.notetaker` by default. If you fork the app and publish it, change the bundle ID and use your own name and icon.

To check your build, run `.build/release/Notetaker --selftest` after a build. It records a real 20-second test meeting, so it uses your microphone and your Mac's audio and asks for the same permissions.

## License

The code is MIT licensed, see `LICENSE`. The Sora fonts in `Resources/Fonts` are under the SIL Open Font License, see `Resources/Fonts/OFL.txt`.

The DoBetter name, logo, colors and app icons are not covered by the license. If you fork this and publish your own build, use your own name and icon.
