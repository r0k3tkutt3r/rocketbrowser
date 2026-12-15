# Rocket — site concept and beat sheet

**Premise.** Rocket is a browser where every part has to earn its weight: measured, local and small.
**Hero object.** The rocket from the app icon, made physical: ceramic body, violet nose and fins, a flame that is the only thing on the page that glows.
**Tone.** Dry, precise, warm.

Every number on the page comes from this repo: 49 Swift files, 17,532 lines, a 32.8 s `./build.sh` on an M2 Air (measured 2026-11-19), a 3.4 MB app bundle, 169 ms to first Read Aloud audio (CLAUDE.md), PBKDF2 at 1,000,000 rounds.

## Palette (from the icon, `Tools/AppIcon.swift`)

Grounds tinted to the icon's hue (h 295). Brand violet `#4729A6` floods one beat; orchid `#A145E6` is the support colour on the rocket's nose. The accent is the exhaust orange, at 115° of hue from the ground, used only for the flame and one mark per screen.

## Type

Unbounded (voice: wide and engineered, strong and energetic), Newsreader (counterpoint italic + reading), Martian Mono (utility labels).

## Beats

| # | Beat | Copy (display) | Words | Artifact | Composition | Rocket staging | Ground | Enter transition | Interaction |
|---|---|---|---|---|---|---|---|---|---|
| 1 | hero | Nothing on board that doesn't *fly.* | 6 | The rocket crossing the headline | Object sandwich | Upright, centred, ¾ view, engine warm | dark | Loader countdown T–10 → liftoff | Rocket leans to pointer |
| 2 | module | 49 files. One module. No packages. | 6 | Terminal running `./build.sh`, stopwatch to 32.8 s | Asymmetric split | Parked top-right, tilted, half off frame, full thrust | dark | Object parking | — |
| 3 | address | The address bar shortens. It never lies. | 7 | Rocket's URL field stepping through three states | Pinned sequence | Exits out the top | light | Clip reveal from the URL bar | — |
| 4 | hash | The hash leaves. The file *stays.* | 6 | A file chip that stays while its SHA-256 flies off | Object sandwich, horizontal | Horizontal, nose left, between the two lines | dark | Palette flood | — |
| 5 | vault | Touch ID opens the vault. Nothing else does. | 8 | Ruled datasheet of the vault's crypto | Datasheet | Exits left, the way it points | light | Palette flood | — |
| 6 | voice | 169 ms | 2 | The number at 22vw and a waveform starting under it | Single number | Small, crossing low behind the number | violet | Blinds | — |
| 7 | dark | Dark mode that rewrites, never inverts. | 6 | A mock page split by a draggable divider; its photo untouched | Interactive specimen | Gone (canvas idle) | dark | Blinds open | **Drag the divider** |
| 8 | manifest | Also on board. | 3 | Index rows, each revealing its own artifact | Index list | Blueprint wireframe, large, behind the rows | light | Palette flood + material swap | Hover/scroll rows |
| 9 | launch | Clone. Build. *Fly.* | 3 | The two commands, copyable | Asymmetric split | At rest on a pad, engine idling | dark | Palette flood | Copy button |
