# Four Eyes

An iPhone camera that makes 3D wigglegrams like the ones on hudzah.com. Those were shot on a Nishika N8000, a film camera with four lenses in a row. Each frame of film holds four views taken a few centimetres apart. Played back 1-2-3-4-3-2, the subject stays still while the background swings one way and the foreground the other.

An iPhone has one useful lens, so Four Eyes gets the four views by moving it.

## Modes

**SWEEP** (the default). Tap your subject, press the shutter, and slide the phone sideways about a hand's width over 1.4 seconds. The app records 4K at 60 fps with the shutter capped at 1/250 s, and focus, exposure and white balance locked. The parallax is real, so edges and occlusions look like the film camera's. Best for anything that holds still for a second.

**ONE-SHOT.** One photo from the dual camera with its depth map. The app shifts each pixel by how far its depth is from the subject's, which gives four synthetic views. Use it for people and pets who won't hold still. Edges are softer than a sweep's.

The library button also takes any video (it finds the sideways part) or any Portrait-mode photo (it uses the depth that's saved in it).

## How a sweep becomes four views

All in `FourEyes/WiggleEngine.swift`, using Vision and Core Image. Nothing leaves the phone.

1. Decode the clip upright, keeping a 480 px copy for analysis and a 2560 px JPEG per frame for the final render.
2. Optical flow between consecutive frames (`VNGenerateOpticalFlowRequest`). Vision's vectors come out scaled by about 0.5, so the engine measures the gain on each clip with a known synthetic shift.
3. Track the subject point forward and backward from an anchor frame. For each step, measure how far the rest of the scene moved relative to the subject (parallax) and how much the phone rolled (the slope of vertical motion across the frame).
4. Pick four frames evenly spaced in accumulated parallax, sized to the DEPTH slider. Prefer the shortest window, sharp frames, and frames that keep the subject in view.
5. Pin the subject: shift and derotate each view so the subject sits on the same pixel, then refine with a second flow pass on a 384 px patch around it. Crop to the largest 4:5 frame that all four views cover.
6. Film look (`FilmLook.swift`): soft plastic-lens blur, red halation, a negative-scan grade as a 3D LUT (lifted blacks, teal shadows, warm highlights), vignette, and grain that differs on every frame.
7. Export (`Exporter.swift`) with the same timing as the site's loops: 1080×1350, 20 fps, each view held 100 ms, 6 seconds. GIF is in the ••• menu.

On the result screen, tap the photo to pin a different point, drag DEPTH for more or less swing, and switch between FILM and CLEAN.

## Measured on the Mac harness

- Synthetic sweep with ±1° hand roll, shake and yaw: subject held within 0.5 px across the four views; roll recovered with the right sign and size.
- Real Nishika frames from hudzah.com, knocked out of line by up to 40 px and 2°: re-pinned to within 0.6 px, roll recovered to 0.05°.
- Analysis of a 60-frame clip: 1.9 s on an M-series Mac.

## Build

```
xcodegen generate
xcodebuild -project FourEyes.xcodeproj -scheme FourEyes -configuration Release -destination 'id=00008120-000C28AC3C85A01E' -derivedDataPath build/dd -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
xcrun devicectl device install app --device 00008120-000C28AC3C85A01E build/dd/Build/Products/Release-iphoneos/FourEyes.app
```

Signed with the free team (WY97L9L9J4), so the install expires after 7 days. Rebuild to refresh.

The simulator can test ONE-SHOT and the result screen, but not SWEEP: Vision's optical flow doesn't run there.

## Harness

```
cd harness && swiftc -O -o harness main.swift ../FourEyes/WiggleEngine.swift ../FourEyes/FilmLook.swift ../FourEyes/Exporter.swift ../FourEyes/DepthWiggle.swift
./harness run <video> <outDir> [subjX subjY] [strength] [start] [film|clean]
./harness depth <portrait.heic> <outDir> subjX subjY strength
./harness synth <bg.jpg> <fg.jpg> <out.mov>      # fake sweep with known parallax and roll
./harness stability <outDir> pivotX pivotY       # subject drift between the views
./harness calibrate <image>                      # flow sign and scale check
```

`FE_SKIP=hal,lut,grain` turns film-look stages off for debugging. `harness/make_icon.swift` draws the icon.
