# Onboarding content

`releases.json`: every text of the release onboarding. Edit this file only; no code change needed.
`scripts/check.sh` fails on an invalid file.

## Schema

| Key | Type | Required | Meaning |
| --- | --- | --- | --- |
| `labels.offer` | string | yes | Chip text. `{version}`: release version. |
| `labels.takeTour` | string | yes | Chip button that starts the tour. |
| `labels.dismiss` | string | yes | Accessible name and tooltip of the chip's × button. |
| `labels.progress` | string | yes | Step counter. `{number}`: step from 1. `{count}`: steps in the tour. |
| `labels.skip` | string | yes | Button that ends the tour. |
| `labels.next` | string | yes | Button to the next step. |
| `labels.done` | string | yes | `next` on the last step. |
| `releases[]` | array | yes | Releases with a tour, any order. |
| `releases[].version` | string | yes | Numbers and dots, e.g. `0.3.11`. Unique. |
| `releases[].changelog` | string | no | URL of the release's changelog entry. Stored with the seen release; not shown. |
| `releases[].steps[]` | array | yes | Coach marks in tour order. At least 1. |
| `releases[].steps[].anchor` | string | yes | HUD element the arrow points at. One of the names below. |
| `releases[].steps[].title` | string | yes | Bold first line. |
| `releases[].steps[].text` | string | yes | Body. One sentence. |

No other keys. No ellipsis (`…` or `...`) in any text.

## Anchors

| Name | HUD element |
| --- | --- |
| `hud` | Whole pill; arrow at its centre. |
| `status` | Title at the pill's leading end, e.g. "Paused" or "Press ⌃⌃". |
| `modes` | Group of mode buttons: Annotate, Record, Draw, Wireframe. |

Defined in `HUDOnboarding.Anchor` (`Sources/TildeUI/HUD/HUDOnboarding.swift`). A new anchor needs a code change there.

## Rules

- Offered release: newest `version` not newer than the app's version, once per user.
- Add a release: append an object to `releases`.
- Release with an unknown anchor: never offered.
