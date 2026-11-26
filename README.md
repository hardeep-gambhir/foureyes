# Four Eyes

An iPhone camera for 3D wigglegrams in the style of a four-lens film camera (RETO, Nishika). Each picture plays as four views, each held 0.1 s and played forward and back (1-2-3-4-3-2-1), with hard cuts, so the subject stays put and everything else rocks around it. Switch to Tilt to move through it with the phone instead. It started from the wigglegrams on hudzah.com, shot on a four-lens Nishika N8000.

## Modes

**PHOTO** (the default). One photo from the dual camera, with its depth map and person matte. The app turns it into a 3D surface and orbits a virtual camera around the subject's depth as you tilt. It works on people who won't hold still, because it's a single instant.

**SWEEP.** Slide the phone sideways for about a second. The app finds the stillest stretch of the slide, picks 16 frames evenly spaced in parallax, and pins the subject on the same pixel in all of them. Tilting steps through those real views (never blending two, which would double every edge), so edges and occlusions are what the lens actually saw. It's best for things that hold still.

The library button opens any Portrait photo (it uses the saved depth), any plain photo (Vision's subject mask stands in for depth), or any video (treated as a sweep).

Every picture is kept in the in-app gallery (bottom-left thumbnail), so you can come back and tilt it again. The share button exports the wiggle in the reference camera's format: 20 fps, two frames per view, six seconds.

## How a PHOTO becomes 3D

`DepthModel.swift` and `DepthScene.swift`.

The target is the look of a multi-lens film camera (the RETO and Nishika wigglegrams on hudzah.com). Those are four real photos taken at the same instant, lined up on the subject. The subject's outline is perfectly clean because nothing is invented, and the background moves only 1–4% of the frame width from one end to the other. A single phone photo can't give real side views, so the app copies the parts that make them look right:

1. **The subject is a cut-out, not a fold in a mesh.** The camera's person matte gives hair-level edges but can leave out what the person wears or holds (headphones, a hat, a cup), so it is combined with Vision's subject lift mask, counted only near the person. The result is snapped to the photo's real edges with a guided filter at full output resolution, then given a crisp edge with about a pixel of antialiasing. The subject is drawn as a flat layer with that matte, so its outline is the photo's own pixels and never stretches or feathers.
2. **The background is the picture with the subject painted out.** The subject's area is grown a few pixels so no fringe of hair or skin stays behind. Near the outline, where a tilt uncovers a strip, the background is continued with its own texture: a thin slice from just beyond the edge (moved further out if it holds a hard edge like a window frame), reflected back and forth along each row. So the uncovered strip reads as more of the same wall or leaves, with no blur. Deeper inside, which is never seen, a smooth fill takes over. It sits on a smoothed depth surface from the disparity map, with no tears.
3. **The camera looks through a window.** Tilting slides the camera sideways with an off-axis projection locked to the picture frame at the subject's depth, so the subject stays exactly where it is, pixel for pixel, and the background slides behind it.
4. **The movement is small.** At the default depth the background moves about 3% of the width end to end, the same range as the reference camera. Only a thin strip behind the subject is ever uncovered.

Tilt comes from Core Motion gravity, smoothed. The neutral position drifts toward however you're holding the phone over a few seconds. Dragging on the picture works too, and is the only input in the simulator.

## How a SWEEP becomes 3D

`WiggleEngine.swift`.

1. Decode upright and in SDR. iPhone video is often HLG HDR. Read as SDR without tone mapping, it comes out flat and grey. The app now records 8-bit SDR, and an `AVVideoComposition` tone-maps any HDR clip that's imported.
2. Run optical flow between consecutive 480 px frames, in parallel. Track the subject; measure parallax, hand roll, and how much the subject itself moved.
3. Pick the stretch of the sweep that reaches the target parallax with the least subject movement.
4. Decode only those frames at full resolution, in one sequential pass. On a face, pin the point between the eyes (Vision landmarks). Refine the pin with a second flow pass on a patch around it, derotate, and crop to the largest 4:5 that every view covers.

## Look

`FilmLook.swift`. Every picture gets one look, with no switch for it: a scanned colour negative from a film camera, matched by measurement to six RETO clips. Exposure sits darker than a phone photo, blacks go deep with a slight blue lift, midtones lean a little green, highlights a little warm, and nothing blows out. On top: a soft lens, a red glow around bright lights, dark corners and grain.

The look follows the light the photo was taken in. The app reads the camera's brightness value from the photo's metadata (about −4 at night, 3 in an office, 9 in sun) and sets the film's behaviour from it:

- **Sun:** crisp contrast, cleaner colour, fine grain, cool shadows; the light's colour cast is mostly scanned out.
- **Indoors:** softer contrast, more grain, and more of the room's warmth kept, since film doesn't correct for a lamp the way a phone does.
- **Night:** film underexposes. The picture stays dark, blacks go flat and muddy, colour drains, grain gets heavy and coarse, and lights bloom with red halation.
- **Backlit subject:** when the subject is much darker than what's around it, exposure is metered on the subject (using the cut-out), so a face against a window isn't left in silhouette.

Sweeps carry no brightness value, so they get the indoor setting.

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
cd harness && swiftc -O -o harness main.swift ../FourEyes/WiggleEngine.swift ../FourEyes/FilmLook.swift ../FourEyes/Exporter.swift ../FourEyes/DepthModel.swift ../FourEyes/DepthScene.swift
./harness run <video> <outDir> [subjX subjY] [strength] [count]
./harness depth <photo> <outDir>                  # depth grid, subject depth, graded colour
./harness render <photo> <outDir> [strength]   # PHOTO 3D at five tilts, four views, front.png cut-out, wiggle
./harness stability <outDir> pivotX pivotY       # subject drift of every view against the middle one
./harness synth <bg.jpg> <fg.jpg> <out.mov>      # fake sweep with known parallax and roll
./harness calibrate <image>                      # flow sign and scale check
```

`FE_SKIP=hal,lut,grain` turns film-look stages off for debugging. `harness/make_icon.swift` draws the icon.
