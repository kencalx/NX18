# Testing on iPhone Duo

NX 18 System X3.0 supports the **iPhone Duo** foldable (inner screen, cover screen, and half-folded posture). Use this checklist on real hardware to verify layouts, hinge transitions, and Beam Console UI that the Simulator cannot fully reproduce.

## Before you start

- **Your own games only.** Never share game files, keys, firmware, saves, or signed apps.
- **Install NX 18 Beam for iOS** from the latest `x3-preview` build ([Getting started](getting-started.md)) on iOS 27.2 or later, with a `.nx` Virtual Cart loaded.

## Checklist

Run through the steps with touch controls first, then again with a connected controller.

**Closed (cover screen):**
1. Open **NX 18 Beam**: verify the top bar, connection status icon, Friends/Stream/`+` buttons, and hero art fit cleanly with no clipping.
2. Open **Settings** (unified 4-category layout), **Quick Hub**, **Mii Studio**, and **Help & Manual**.
3. Launch a game: verify the Gate sits cleanly side-by-side and touch controls clear the camera cutout.

**Half open (laptop posture):**
1. Open the Duo halfway mid-game: verify the picture moves to the upper half and controls to the lower half.
2. Open the in-game menu and verify readability and touch responsiveness.

**Fully open (inner screen, portrait & landscape):**
1. Verify Beam's Console Deck, All-Games Grid, and split-rail Settings adapt smoothly without status-bar cutoff.
2. Verify Mii Studio's 3D/2D preview and the Touch Layout Editor across both orientations.

**Folding mid-game:**
1. Open and close slowly and quickly several times (including once with the in-game menu or **Manual & documents** open). Confirm zero freezes, black screens, or stuck inputs.

## What to send

Open a [Duo report](https://github.com/kencalx/NX18/issues/new?template=duo_report.yml) with:
- `log.txt` and `log.prev.txt` (**in-game menu › Share log**)
- Screenshots or a short recording naming the posture
- iOS version, game title ID, and NX 18 commit
