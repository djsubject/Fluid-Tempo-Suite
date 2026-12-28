# Fluid Tempo Suite

Tempo mapping and audio flattening for REAPER. Two separate Lua scripts for live recordings, remixes, mashups and DJ edits.

**[Download the latest release](https://github.com/djsubject/Fluid-Tempo-Suite/releases/latest)** · **[Read the illustrated manual (PDF)](Documentation/Fluid_Tempo_Suite_v1.1_User_Manual.pdf)**

![Fluid Tempo Mapper](Screenshots/Main%20GUI%20showing%20an%20analysed%20waveform.png)

## Which files do I need?

| File | What it does |
|---|---|
| `Fluid_Tempo_Mapper_v1.1.lua` | Finds the tempo, follows live playing, makes REAPER tempo maps and stretches audio or stems to a fixed BPM. |
| `Fluid_Tempo_Flattener_v1.0.lua` | Turns a tempo map already in your project into fixed-tempo audio. |

`Fluid_Tempo_Mapper_v1.0.lua` is the older version, kept in case you need it.

## What's new in Mapper 1.1

- **Whole-song beat tracking.** Mapper weighs up the complete song, so it can find its way back after fills, pushes and drum breaks.
- **HPSS in the background.** Much faster, with a progress bar and cancel button. REAPER stays usable.
- **Drum stem guide.** Take the timing from an isolated drum stem while mapping the full mix.
- **Dotted rhythms.** Dancehall and other 3-3-2 rhythms are less likely to be read about a third too fast.
- **Easier stem stretching.** Stems can have loop source on, or be a little longer or shorter than the original. If one is skipped, Mapper tells you why.

![Analysis mode menu](Screenshots/Analysis%20mode%20selection%20menu.png)

## Install

1. Download the two `.lua` files and keep them in a permanent folder.
2. In REAPER, open **Actions > Show action list**.
3. Choose **New action > Load ReaScript** and select a script. Repeat for the other one.
4. Search the action list for "Fluid Tempo" and run it.

Tested in REAPER on Windows 11. Other systems have not been checked. The optional js_ReaScriptAPI extension adds a normal Save window for stretch maps.

## Quick start

1. Select one audio item and run Mapper.
2. Choose **HPSS** from the analysis mode menu.
3. Check the BPM. Use **Half** or **Double** if needed.
4. Click on beat one of a clear bar and press **Set Downbeat**.
5. Press **Analyse Fluid Tempo**, then listen to the start, middle and end with the click.
6. Press **Apply Fluid Map** to make REAPER follow the recording, or use a **Stretch** button to correct the audio to a fixed BPM.

If the click stays tight all the way through on **Fixed Grid**, the song has a fixed tempo and does not need Fluid.

## Flattener

![Fluid Tempo Flattener](Screenshots/Main%20GUI%20with%20several%20selected%20stems.png)

Use Flattener when the project already has a tempo map. It stretches the selected items to one BPM and keeps their pitch.

## Before you start

- Work in a saved copy of your project.
- Fluid mapping, stretching and flattening are for 4/4 only.
- Flattener removes every tempo marker in the project, which can affect other items and automation.
- Sudden tempo jumps and sections without drums may need an anchor.

The manual has the full list of limits and a troubleshooting page.

## Licence and credits

Released under the [BSD Zero Clause License](LICENSE). Made by djsubject for real DJ and remix work, with help from ChatGPT and Claude. Problems and ideas are welcome in Issues.
