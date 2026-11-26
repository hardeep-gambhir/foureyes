# Four Eyes

An iPhone camera for 3D pictures you hold in your hand. Take a picture, then tilt the phone: the subject stays where it is while the background slides behind it and anything in front slides the other way, like a hologram card. It started from the wigglegrams on hudzah.com, shot on a four-lens Nishika N8000.

## Modes

**PHOTO** (the default). One photo from the dual camera, with its depth map and person matte. The app turns it into a 3D surface and orbits a virtual camera around the subject's depth as you tilt. It works on people who won't hold still, because it's a single instant.

**SWEEP.** Slide the phone sideways for about a second. The app finds the stillest stretch of the slide, picks 16 frames evenly spaced in parallax, and pins the subject on the same pixel in all of them. Tilting moves through those real views, so edges and occlusions are what the lens actually saw. It's best for things that hold still.

The library button opens any Portrait photo (it uses the saved depth), any plain photo (Vision's subject mask stands in for depth), or any video (treated as a sweep).

Every picture is kept in the in-app gallery (bottom-left thumbnail), so you can come back and tilt it again. The share button makes a short swaying video for places that can't tilt.

## How a PHOTO becomes 3D

`DepthModel.swift` and `Parallax3D.swift`.

1. Crop to 4:5. Resample the disparity onto a 240×300 grid and normalize it. Where the photo has a person matte, snap the person's depth edges to it.
2. Grow near regions by one cell and soften, so the stretch at an edge falls on background pixels rather than on a face's outline.
3. Build two layers. The back layer flattens near things into whatever surrounds them, and its colour is filled in by extending the nearest background pixels sideways (reveals happen sideways). The front layer fades to transparent where it would stretch across a depth step.
4. SceneKit draws both as displaced meshes, with the subject's depth at z = 0. Tilt moves the camera on a small arc that keeps looking at that point. That's why the subject stays still.

Tilt comes from Core Motion gravity, smoothed. The neutral position drifts toward however you're holding the phone over a few seconds. Dragging on the picture works too, and is the only input in the simulator.

## How a SWEEP becomes 3D

`WiggleEngine.swift`.

1. Decode upright and in SDR. iPhone video is often HLG HDR. Read as SDR without tone mapping, it comes out flat and grey. The app now records 8-bit SDR, and an `AVVideoComposition` tone-maps any HDR clip that's imported.
2. Run optical flow between consecutive 480 px frames, in parallel. Track the subject; measure parallax, hand roll, and how much the subject itself moved.
3. Pick the stretch of the sweep that reaches the target parallax with the least subject movement.
4. Decode only those frames at full resolution, in one sequential pass. On a face, pin the point between the eyes (Vision landmarks). Refine the pin with a second flow pass on a patch around it, derotate, and crop to the largest 4:5 that every view covers.

## Look

`FilmLook.swift`. Both looks start by setting black and white points from the picture itself, because phone frames come out flat. **Film** adds a warm negative-scan grade, a creamy highlight roll-off, red halation, a soft lens, a vignette and grain. **Clean** adds a little vibrance and contrast, plus light sharpening.

## Measured

On the Mac harness, with a real 4K60 sweep from the iPhone 15 (a person turning their head mid-sweep):

- Load 0.3 s (was 1.1 s), analysis 1.4 s, align 16 views 1.1 s.
- Subject held within 4 px at 1080 wide across all views (was 13 px across 4 views).

## Build

```
xcodegen generate
xcodebuild -project FourEyes.xcodeproj -scheme FourEyes -configuration Release -destination 'id=00008120-000C28AC3C85A01E' -derivedDataPath build/dd -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
xcrun devicectl device install app --device 00008120-000C28AC3C85A01E build/dd/Build/Products/Release-iphoneos/FourEyes.app
```

Signed with the free team (WY97L9L9J4), so the install expires after 7 days. Rebuild to refresh.

In the simulator, launch with `-open <path>` (Debug builds) to open a photo or video directly. PHOTO and the viewer work there. SWEEP doesn't, because Vision's optical flow doesn't run in the simulator.

## Harness

```
cd harness && swiftc -O -o harness main.swift ../FourEyes/WiggleEngine.swift ../FourEyes/FilmLook.swift ../FourEyes/Exporter.swift ../FourEyes/DepthModel.swift
./harness run <video> <outDir> [subjX subjY] [strength] [count] [film|clean]
./harness depth <photo> <outDir>                  # depth grid, subject depth, graded colour
./harness stability <outDir> pivotX pivotY       # subject drift of every view against the middle one
./harness synth <bg.jpg> <fg.jpg> <out.mov>      # fake sweep with known parallax and roll
./harness calibrate <image>                      # flow sign and scale check
```

`FE_SKIP=hal,lut,grain` turns film-look stages off for debugging. `harness/make_icon.swift` draws the icon.
