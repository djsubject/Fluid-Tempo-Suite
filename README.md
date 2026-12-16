# Fluid Tempo Suite v1.0

Automatic tempo mapping and audio tempo flattening for REAPER. Two independent Lua ReaScripts designed for live recordings, remixes, mashups and DJ edits.

![Fluid Tempo Mapper](Screenshots/Main%20GUI%20showing%20an%20analysed%20waveform.png)

## Fluid Tempo Mapper

- Fixed and variable tempo analysis with Full Mix, Drum Focus, HPSS and Hybrid modes.
- Interactive waveform, audition, manual downbeats and manual/Relax anchors.
- Create editable REAPER tempo maps or correct audio using native stretch markers.
- Batch stem processing and reusable stretch maps.

## Fluid Tempo Flattener

![Fluid Tempo Flattener](Screenshots/Main%20GUI%20with%20several%20selected%20stems.png)

Convert an existing project tempo map into native stretch markers across selected audio items, preserving pitch and relative stem timing at a suggested or custom target BPM.

## Installation

Download the two Lua scripts. In REAPER open Actions > Show action list > New action > Load ReaScript, select the scripts and run them from the action list. The scripts are independent. Tested on Windows; other platforms have not been verified. The optional js_ReaScriptAPI extension provides a native save dialog for stretch maps.

## Documentation

[Illustrated user manual (PDF)](Documentation/Fluid_Tempo_Suite_v1.0_User_Manual.pdf)

## Typical workflow

1. Select the original audio and analyse it in Mapper.
2. Apply the fluid tempo map and refine it in REAPER if needed.
3. Select the audio or stems and use Flattener to convert to a fixed BPM.

Alternatively use Mapper's Stretch to Fixed BPM function directly.

## Stretch Map Menu

This menu copies existing native stretch markers from a corrected audio item, saves or loads `.ftm` files and transfers corrections to compatible items. It does **not** save the current analysis, project tempo map or audio. Copy or load a map before saving. Save the REAPER project to preserve its tempo map.

## Limitations and safety

Use a saved project copy. Flattener removes all project tempo markers, which may affect unselected items and automation. Current fluid mapping and flattening workflows are intended for 4/4; Flattener does not support items with existing stretch markers or repeating/section sources. Automatic detection may need manual BPM or anchor correction. See the manual for details.

## Community

Developed with assistance from ChatGPT and tested in real-world DJ and remix workflows. Feedback and contributions are welcome. Licence to be confirmed by the maintainer before public release.
