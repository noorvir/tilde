# Onboarding content

`releases.json`: every text of the release onboarding. Edit this file only; no code change needed.
`scripts/check.sh` fails on an invalid file.

## Schema

| Key | Type | Required | Meaning |
| --- | --- | --- | --- |
| `labels.offer` | string | yes | Chip text. `{version}`: release version. |
| `labels.welcome` | string | yes | Chip text on a new install, for the walkthrough. |
| `labels.takeTour` | string | yes | Chip button that starts the tour. |
| `labels.dismiss` | string | yes | Accessible name and tooltip of the chip's × button. |
| `labels.progress` | string | yes | Step counter. `{number}`: step from 1. `{count}`: steps in the tour. |
| `labels.skip` | string | yes | Button that ends the tour. |
| `labels.back` | string | yes | Button to the step before. Not on the first step. |
| `labels.next` | string | yes | Button to the next step. |
| `labels.done` | string | yes | `next` on the last step. |
| `welcome.steps[]` | array | no | Walkthrough of a new install: coach marks as `releases[].steps[]`. Offered by the chip, one time. None: no walkthrough. |
| `releases[]` | array | yes | Releases with a tour, any order. |
| `releases[].version` | string | yes | Numbers and dots, e.g. `0.3.11`. Unique. |
| `releases[].date` | string | no | Release day, `YYYY-MM-DD`. Shown in the changelog. |
| `releases[].changelog` | string | no | URL of the release's page. Stored with the seen release; not shown. |
| `releases[].changes[]` | array | no | Main changes, in the changelog (Settings > Changelog). Each: `title`, `text`. |
| `releases[].improvements[]` | array | no | Short sentences under "Improvements" in the changelog. |
| `releases[].fixes[]` | array | no | Short sentences under "Fixes" in the changelog. |
| `releases[].steps[]` | array | no | Coach marks in tour order. None: the release has no tour and is not offered. |
| `releases[].steps[].anchor` | string | yes | Element the arrow points at. One of the names below. |
| `releases[].steps[].title` | string | yes | Bold first line. |
| `releases[].steps[].text` | string | no | Body. One short sentence. None: the coach mark has the title only. |
| `releases[].steps[].advance` | string | no | Action that takes the tour to the next step when the user does it. One of the names below. "Next" works too. |
| `releases[].steps[].end` | boolean | no | `true`: the tour's end. Shows `title` with a green check in a bar under the HUD for 3 s. No coach mark, text or button; the other steps do not count it. Last step only. |

No other keys. No ellipsis (`…` or `...`) in any text.

## Anchors

| Name | HUD element |
| --- | --- |
| `hud` | Whole pill; arrow at its centre. |
| `status` | Title at the pill's leading end, e.g. "Paused" or "Press ⌃⌃". |
| `modes` | Group of mode buttons: Annotate, Record, Draw, Wireframe. |
| `send` | Send button. |
| `annotate` | Annotate button. |
| `record` | Record button. |
| `draw` | Draw button. |
| `recordStart` | Button of Record's bar that starts and pauses a clip. |
| `screenArea` | Select screen area option in Record's source dropdown and picker. |
| `wireframeTool` | Wireframe tool button in Draw's accessory bar. |
| `drawDone` | Done button in Draw's accessory bar. |

Defined in `HUDOnboarding.Anchor` (`Sources/TildeUI/HUD/HUDOnboarding.swift`). A new anchor needs a code change there.

## Values

A step's `title` and `text` can name a value in braces. The app puts the user's current value there.

| Name | Value |
| --- | --- |
| `{startShortcut}` | Shortcut set for "Start, or switch active and inactive", as key caps, e.g. `⌃⌃`. Never write this shortcut as fixed text. |
| `{annotateShortcut}` | Shortcut of Annotate, as key caps. |
| `{recordShortcut}` | Shortcut of Record, as key caps. |
| `{drawShortcut}` | Shortcut of Draw, as key caps. |
| `{clipShortcut}` | Shortcut that starts and pauses a clip, as key caps. |
| `{returnKey}` | Return key (`↩`), as a key cap. |
| `{sendKey}` | Send/Copy shortcut (`⌘↩`), as a key cap. |
| `{sendAction}` | Primary send button label (`Copy` in local sessions, `Send` in agent sessions). |
| `{sendDetail}` | Sentence explaining how to copy or send notes for the current session kind. |

Defined in `HUDOnboarding.Value`. A new value needs a code change there.

## Actions

| Name | The user |
| --- | --- |
| `sessionInactive` | Makes the session inactive. |
| `sessionActive` | Makes the session active again. |
| `noteSaved` | Saves a comment as a note. |
| `clipSaved` | Stops and saves a recorded clip. |
| `reportSent` | Copies or sends the session report. |
| `screenAreaPicked` | Opens screen area selection in Record mode. |
| `wireframeToolPicked` | Selects the Wireframe tool in Draw mode. |

Defined in `HUDOnboarding.Action`. A new action needs a code change there.

## Rules

- A step on `record` pulses `recordStart` while ready; a step on `send` pulses `send` when the session has notes.
- Inactive session: the tour leaves the screen and waits. A step with `sessionActive` stays.
- Mode steps (`annotate`, `record`, `draw`): the tour activates the step's mode; `hud` steps close Record and Draw so the pill is clean.
- Pill anchor: the coach mark sits below any bar under the pill and hides while a note field is open.

- Walkthrough: new installs only. It is not in the changelog, and goes on through modes and comments. A new install gets no release tour.
- Offered release: newest `version` not newer than the app's version, once per user.
- Add a release: append an object to `releases`.
- Release with an unknown anchor: never offered.
