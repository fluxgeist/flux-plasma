# Flux Plasma

A three-loop feedback mixer by Fluxgeist: three loops (A, B, C) that feed into each other,
each with its own filters, phase, makeup gain and an optional external effect.

This repository contains:

| Folder | What |
|---|---|
| `KleinBottle/`, `KleinBottleAU/`, `Shared/` | The iPad app and AUv3 plugin (Xcode project `KleinBottle.xcodeproj`) |
| `VCVRack/` | The **VCV Rack 2 module** |

---

## VCV Rack module: download and install

### 1. Download

Go to **[Releases](../../releases/latest)** and download the file for your computer:

| Your computer | File |
|---|---|
| Linux | `Fluxgeist-…-lin-x64.vcvplugin` |
| Windows | `Fluxgeist-…-win-x64.vcvplugin` |
| Mac with Apple silicon (M1 or newer) | `Fluxgeist-…-mac-arm64.vcvplugin` |
| Mac with Intel | `Fluxgeist-…-mac-x64.vcvplugin` |

### 2. Install

1. Open VCV Rack and choose **Help → Open user folder**.
2. Open the plugins folder for your system: `plugins-lin-x64`, `plugins-win-x64`,
   `plugins-mac-arm64` or `plugins-mac-x64`.
3. Put the `.vcvplugin` file in there.
4. Restart Rack. It unpacks the file by itself.
5. In the module browser, find **Fluxgeist → Flux Plasma**.

Where the user folder usually is:

- **Linux:** `~/.local/share/Rack2`
- **Windows:** `Documents\Rack2`
- **Mac:** `~/Library/Application Support/Rack2`

**Mac only:** if the module doesn't show up, macOS has probably blocked the downloaded file.
Run this in Terminal, then restart Rack:

```
xattr -dr com.apple.quarantine ~/Library/Application\ Support/Rack2/plugins-mac-*/Fluxgeist*
```

### 3. Try the demo patch

The release also has **`FluxPlasma-demo.vcv`**: a sequenced Braids voice into Flux Plasma, with Plateau reverb in
loop A, Warps in loop B, a delay in loop C, and an Atomic modulation rig.

1. Download it, then in Rack choose **File → Open** and pick it.
2. Besides Flux Plasma it uses modules from **Valley**, **Atomic**, **Audible Instruments** and
   **Fundamental**. If any are missing, Rack lists them when the patch opens. Add them from the
   [VCV Library](https://library.vcvrack.com) and open the patch again.
3. Click the **AUDIO** module and choose your own audio device. The patch was saved with a MacBook's speakers.

### 4. Patch it yourself

- **IN L/R → OUT L/R:** the main signal. A mono input feeds both sides.
- **Each loop (A, B, C)** has **SEND** and **RETURN** jacks. Patch SEND through any modules
  (delay, filter, reverb…) back into RETURN to put them inside that loop. With RETURN empty, the loop
  runs through its own short **LOOP ms** delay.
- **The deck (middle)** is laid out like the app's circle: **A** up-right, **B** at the bottom, **C** up-left.
  - **Outer ring:** each loop's two sends, labelled with where they go (→B, →C…). Each has a CV jack beside it
    (0–10 V adds the full range).
  - **Inner ring:** each loop's **SELF** feedback and **PRE** (input level), with a SELF CV jack between them.
  - **Centre:** the plasma display. Drag the glowing puck to choose how much of each loop you hear
    (or use PAD X / PAD Y and their CV).
- **PING** (button or trigger) kicks all loops with a short noise burst. Turn up SELF and sends, then ping.
- **SAFETY** on = soft clipping everywhere. **TRAILS** sets what keeps running when you switch a loop off.
- Right-click → **Panic** clears all loops.

Levels: 5 V = full scale.

### Building it yourself

See [`VCVRack/README.md`](VCVRack/README.md). Every push that changes `VCVRack/` builds all four
platforms on GitHub (**Actions → VCV Rack plugin**). To publish a new version: raise `version` in
`VCVRack/plugin.json`, then on GitHub choose **Releases → Draft a new release**, create a tag `v` + that
version (for example `v2.0.1`) and publish. The four files are attached a few minutes later.
