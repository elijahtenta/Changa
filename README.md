# Changa

A menu-bar app for the Mac that listens to a song's stems and moves the faders in Logic Pro.
"Changa" is from the Swahili word for "to mix".

This is a first version. Read "What it does today" before trusting it with a session.

## What it does today

1. **Listens.** You give it your stems (and, if you like, a bounce of the full mix and
   reference tracks you own). On this Mac, with nothing sent anywhere, it measures:
   loudness (the broadcast standard, LUFS), tonal balance in six bands, how spiky the sound
   is, the song's key and tempo, and every held note in a vocal stem against the key.
2. **Plans.** It writes the moves out in plain words before anything is touched: a fader
   level for every stem, suggested pans, the vocal notes that sit off key (where, which
   note, how many cents, where it should go), EQ and compression suggestions, and mastering
   targets against your references.
3. **Moves the faders in Logic Pro** when you press Start. Changa appears to Logic as a
   mixing desk (the Mackie Control protocol) called "Changa". It finds each track by name,
   moves its fader, and logs every move. Stop halts after the current move. "Put everything
   back" returns each fader to where Changa found it.

There are two safe ways to try it first: **Dry run** (on by default) only lists the moves,
and **Practice mixer** makes them on a stand-in mixer inside Changa.

## What it does not do yet

- **Insert plugins, edit Flex Pitch, bounce.** Logic has no way for another app to do these
  except by clicking through its windows, which needs macOS Accessibility permission and
  breaks easily. Changa lists these moves for you; it does not make them.
- **Pan, EQ, compression and mastering moves.** Suggested in the plan, not applied.
- **Hear Logic directly.** It reads audio files you choose. It does not capture Logic's output.
- **Download songs.** Reference matching uses tracks you own and drop in yourself.

## What has and has not been checked

Checked by the tests in `Tests/` (run `swift test`) and by running the built app:

- Loudness matches the standard's own check signal (a 1 kHz tone at -23 dBFS reads -23.0 LUFS).
- Key, tempo and off-key notes are found correctly in generated audio with known answers.
- The desk logic finds tracks across pages of eight, moves faders to within 0.02 dB, skips
  tracks that are missing, stops when told and puts faders back, against a stand-in mixer
  that speaks the same protocol.
- The built app starts and its MIDI device passes messages both ways on this Mac
  (`open Changa.app --args -selfTest YES`, then `swift scripts/midi-check.swift`).

**Not checked: a real move in Logic Pro.** Logic was open with a live session while this was
built, so nothing was sent to it. The first real fader move will be yours; use a copy of a
project. Three things could differ from the stand-in: how Logic shortens track names on a
desk's seven-character display, the exact fader curve (Changa uses Logic's documented one,
0 dB at 90/127 of the travel and +6 dB at the top), and the setup steps below, which follow
Logic's documentation and were not clicked through.

The feel of the song ("Moody", "Upbeat, bright"…) is a rule of thumb from tempo, key,
loudness and brightness. It is not a trained emotion model. Starting levels and pans are
common starting points for a vocal-led mix, not measurements of any record.

## Install

Open `Changa.dmg` and drag Changa to Applications. The app is not signed with an Apple
Developer ID. On the Mac it was built on it opens normally. On another Mac, the first time,
right-click the app and choose Open (or allow it under System Settings > Privacy & Security).

Changa lives in the menu bar (a sliders icon); it has no Dock icon.

## One-time setup in Logic Pro

1. Switch Changa on (the switch at the top right of its panel).
2. Logic Pro > Settings > Advanced: turn on Enable Complete Features.
3. Logic Pro > Control Surfaces > Setup…
4. New > Install…, choose Mackie Control (Mackie Designs), click Add.
5. Select the new device. Set Output Port to Changa and Input Port to Changa.
6. Close the window. Changa's panel shows "Logic Pro is talking to Changa".

## Use

1. Export your stems from Logic, named after what they are and matching the track names
   (Lead Vocal, Adlibs, Kick, 808, Beat…).
2. In Changa: choose the stems, optionally a bounce and references, and press Listen.
3. Read the plan. Press Start with Dry run on to see the moves, then turn Dry run off.

Changa never saves, bounces or closes a project.

## Build

`./scripts/build.sh` (needs Xcode's command-line tools). Output: `dist/Changa.app`, `dist/Changa.dmg`.
`Changa --plan <stems folder> [--mix file] [--ref file]` prints a plan in Terminal.

## Working on the open project (version 0.2)

Changa no longer needs stems. With a project open in Logic:

- **Read the project** reads the track names, faders, mutes and solos through Logic's control
  surface, the project's name and plug-in slots through macOS Accessibility, and measures the
  audio files inside the project. Tracks with no audio file (software instruments, MIDI) are
  measured at Start from Logic's own level meters, played for a few seconds with the master
  fader down. That reading is rough: the meters have 13 steps.
- **Start** moves faders and pan, then puts Logic's Adaptive Limiter on the output strip.
- **Vocal: add Melodyne** puts Melodyne (ARA) on the selected track. Changa cannot press
  anything inside Melodyne's own window; it says what to set there.
- **Make a demo project** creates a new Logic project (three audio tracks and four
  software-instrument tracks from a MIDI file, all generated by Changa), saves it in
  `~/Music/Changa` (or the folder in `defaults write local.changa.app demoFolder`), then
  mixes and masters it. It refuses to start while another project is open, because Changa
  never closes a project.
- **Narration** speaks each step in the user's Personal Voice only, and stays silent when
  there is none.
- Every menu press, click and key is at least one second apart.

Permissions: Accessibility for Changa (System Settings > Privacy & Security > Accessibility),
switched off and on again after each new build, because the app is signed without a developer
identity; Personal Voice for narration. The screen must be unlocked: macOS lets no app press
another app's buttons while it is locked.

From Terminal, `Changa --task demo|read|mix|melodyne|access` runs the same work as the
buttons and prints each step.

As of this version the menu-driven steps (making the demo project, inserting plug-ins, saving)
have not been run to the end in Logic: the Mac's screen was locked while they were built.
The control-surface steps are covered by tests against the practice mixer, and fader moves were
proven in Logic earlier.
