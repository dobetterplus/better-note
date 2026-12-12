# Better Note

A Mac app that records a call from your own Mac, with no bot joining the meeting, then writes a transcript and a short summary.

![Better Note](docs/screenshot.png)

It's for anyone who takes calls on a Mac and wants to keep plain files: the audio, a timestamped transcript, and a summary written by your own Claude subscription.

## What it does

- Records two audio streams: your microphone and the sound your Mac plays (everyone else).
- Transcribes both on the Mac with Apple's speech engine and merges them into one timeline.
- Runs `claude -p` on the transcript to write a summary with a title, key points and action items.
- Optionally records the meeting window as a video, or keeps screenshots with a written log of what was on screen.
- Optionally shows a private Copilot panel during the call that suggests questions to ask.
- Follows your Mac's light or dark mode.

The app saves everything as ordinary files and uploads nothing itself. Summaries and the Copilot send text to Claude through the `claude` command.

## Requirements

- macOS 26 or newer.
- A Swift 6 toolchain: Xcode 26, or the Xcode Command Line Tools. No Xcode project is needed.
- The `claude` command (Claude Code), installed and signed in. Better Note looks for it in `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`.
- Optional: `ffmpeg` at `/opt/homebrew/bin/ffmpeg`, used as a fallback audio encoder.

macOS will ask for these permissions the first time they are needed:

- Microphone, to record your side.
- System audio recording, to record the other side.
- Screen recording, only if you turn on video or screen capture.
- Notifications, to tell you when a summary is ready.

## Build

    ./build.sh --open

That compiles the app, makes `build/Better Note.app` and opens it. Use `./build.sh --install` to copy it to `/Applications` instead.

To sign the app with your own certificate, set `NOTETAKER_SIGNING_IDENTITY`. Without one the app is signed ad hoc, which works, but macOS asks for the permissions again after each rebuild. `NOTETAKER_BUNDLE_ID` changes the app's bundle ID.

Run `swift build` for a plain debug build.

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

## License

The code is MIT licensed, see `LICENSE`. The Sora fonts in `Resources/Fonts` are under the SIL Open Font License, see `Resources/Fonts/OFL.txt`.

The DoBetter name, logo, colors and app icons are not covered by the license. If you fork this and publish your own build, use your own name and icon.
