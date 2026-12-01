# Flux Plasma for VCV Rack 2

Three-loop feedback mixer: a VCV port of the Flux Plasma engine (`MaxForLive/FluxPlasma.genexpr`,
which mirrors `Shared/KleinDSP.swift`). Same knob curves, filters, all-pass PHASE, DC blocker,
channel clipper, TRAILS, SAFETY, PING and mix pad.

## Build and install (Mac)

    bash build_mac.sh

Or by hand: `make RACK_DIR=<path to Rack-SDK> dist`.

Downloads the Rack SDK the first time, builds, and installs into
`~/Library/Application Support/Rack2/plugins-mac-arm64/Fluxgeist`. Restart Rack and look for
**Fluxgeist > Flux Plasma**.

## Builds for every platform (GitHub)

Every push that changes `VCVRack/` builds Linux, Windows, Mac (Apple silicon) and Mac (Intel) with
VCV's plugin toolchain (`.github/workflows/vcv-rack.yml`). You can also start it by hand under
**Actions > VCV Rack plugin > Run workflow**. Download the `.vcvplugin` files from the run's **Artifacts**.

Installing a `.vcvplugin`: in Rack, **Help > Open user folder**, put the file into the
`plugins-<platform>` folder there (e.g. `plugins-lin-x64`), restart Rack. Rack unpacks it itself.

## From Live to Rack

| Live / app | Rack |
|---|---|
| TRACK on + Flux Loop In / Out | Patch the loop's **SEND** into any modules and back into its **RETURN**. A patched RETURN = TRACK on. |
| TRACK off | Leave RETURN empty: the loop runs through its own **LOOP ms** delay. |
| The deck | Laid out like the app's circle: A up-right, B down, C up-left. Outer ring: each loop's sends (→ next loop on the clockwise side, → previous loop on the other). Inner ring: SELF and PRE. Every send, SELF and PRE has a CV input beside it (0-10 V adds the full range). |
| Mix pad | Drag the puck in the round display in the centre, or use PAD X / PAD Y (+ CV, V/10 added). |
| PING | Button or trigger input. |
| ID | Not needed: everything is cabled. |

Levels: 5 V = full scale (0 dBFS in Live). Mono input feeds both sides; a single RETURN cable feeds both
sides of that loop. With SAFETY off the send jacks are limited to +-12 V (inside the engine they may
reach +-16, as in Live). Right-click > "Panic" clears all loops.

## Files

- `src/FluxEngine.hpp`: the DSP, no Rack dependencies.
- `src/FluxPlasma.cpp`: the module, panel widgets and the plasma display.
- `tools/make_panel.py`: generates `res/FluxPlasma.svg` and `src/layout.hpp` from one layout
  (needs fontTools and the Inter font; edit the font path at the top on a Mac).
- `test/`: `compare.py` checks the C++ engine against a literal Python transcription of the gen~ code;
  `stress.cpp` runs max feedback at 44.1-192 kHz.
