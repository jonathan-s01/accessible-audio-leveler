# Accessible Audio Leveler

A free vocal rider for Logic Pro. In Logic, the plug-in is called Level Rider. It turns quiet words up and loud words down to hold a vocal at a steady level, and it can write those moves into Logic as automation. It is an Audio Unit for macOS 12 or later, made to work fully with VoiceOver and the keyboard.

Level Rider is an independent project. It is not connected to Waves.

## Status

Version 0.3. It passes Apple's Audio Unit validation and its own tests. The tests use a small test host. It has not been tried in Logic Pro itself yet, or with VoiceOver speaking.

## Install

You need Apple's command line tools (`xcode-select --install`). Nothing else is downloaded.

1. In this folder, run `./build.sh install`
2. Restart Logic Pro.
3. On the vocal track, add the plug-in: Audio Units, Jonathan Sieswerda, Level Rider.

Put it after noise removal and before compression.

## Set the level

1. Press Learn Target.
2. Play a typical part of the vocal, then stop. Target is set to its average level.
3. Adjust Max Boost and Max Cut to limit how far it moves.

## Write automation into Logic

1. Set the track's automation mode to Touch.
2. In Level Rider, set Mode to Write automation.
3. Analyze the vocal's file, or play the song once, so Look Ahead knows it. Then play from the start. The moves are written to the Ride Level parameter.
4. Stop. Set Mode to Follow automation, and set the track to Read.

You can now edit Ride Level in the track's automation like any other. Do step 4 before you edit: in Write automation mode, playing again writes over your changes.

Play in real time to write. An offline bounce does not write automation, but it does play it back.

## Look ahead

Level Rider remembers how loud the vocal is at each moment as the song plays. The next time you play that part, it starts moving before a loud or quiet word arrives. This adds no delay. Status says "looking ahead" when it is working, and "audio does not match" when the vocal differs from what it remembers.

- Analyze File does this without playing. See the next section.
- If you edit or move the vocal, play it through again. Until then, it mostly goes by what it hears.
- The remembered levels are saved with the Logic project, up to four hours.

## Analyze a file

Use this for podcasts and other long recordings. It reads the whole file in seconds, so nothing has to be played first.

1. Get the vocal as one audio file. If the track is a single unedited recording, use the original file. Otherwise export the track from Logic, with Level Rider bypassed and starting at the start of the project.
2. Press Analyze File and choose it.
3. Under "File starts at", choose Start of project, or Playhead if the recording starts later. For Playhead, put the playhead at the start of the recording first.
4. Leave "Set Target to the file's average level" on, unless you have already set Target.

Then leave Mode on Ride live and play or bounce. You do not need to write automation unless you want to edit the moves by hand.

- Start of project replaces everything remembered. Playhead adds to it, so you can analyze several recordings one at a time.
- After cutting or moving audio, export and analyze again.
- The file should be as loud as the sound reaching Level Rider. If other plug-ins come before it, include them in the export.

## Go to the highest or lowest part

Analyze a file or play the track once first. Then:

- Go to Highest finds the loudest moment.
- Go to Lowest finds the quietest second of singing above Lowest Floor. Raise the floor to skip breaths and noise.

Both speak and show the level, bar, beat and time. The bar is right if the song keeps one time signature.

Logic does not let plug-ins move the playhead, so the buttons send it a MIDI "go to" message. To make Logic follow it, open the project's Synchronization settings, choose the MIDI tab, and turn on Listen to MIDI Machine Control (MMC) Input. This assumes the project starts at the usual SMPTE time of 1:00:00:00. If the playhead does not move, use the spoken bar number with Logic's Go to Position command.

## Controls

- Mode: Ride live changes the level without writing. Write automation does both. Follow automation plays back what was written.
- Target: the level the vocal is held to.
- Learn Target: sets Target from the vocal.
- Max Boost and Max Cut: the most it turns up or down.
- Attack: how quickly loud words are turned down. Lower is faster.
- Release: how quickly the level comes back up. Lower is faster.
- Look Ahead: how early the level starts to move. See below.
- Ignore Below: anything quieter counts as a pause, so breaths and noise are not turned up.
- In Pauses: hold the last level, or return to zero.
- Follow Music: lets the vocal rise and fall with the music. Choose the music as the plug-in's side chain in Logic first.
- Output: overall volume.
- Lowest Floor, Go to Highest and Go to Lowest: see below.

There are four presets: Lead Vocal, Gentle Vocal, Tight Vocal, and Speech or Podcast.

## Accessibility

- Every control has a spoken name, value and description. VoiceOver reads real values, such as "-20.0 dB".
- Status is one line with the mode, vocal level and current ride. It is only read when you go to it.
- VoiceOver announces when writing starts and stops, and the new Target after learning.
- On a slider, the arrow keys move one step, Page Up and Page Down move six, and Home and End go to the limits. Press Return, or use the VoiceOver action Type a value, to enter a number.
- Keys the plug-in does not use, such as Space, are passed on to Logic.
- Colors follow the system's light, dark and contrast settings.
- Everything is also in Logic's own Controls view.

## Tests

`./test.sh` builds the plug-in and tests the sound, automation, settings and VoiceOver labels. `auval -v aufx LvRd JSie` runs Apple's validation on the installed copy.

## License

GPL version 3. See LICENSE.
