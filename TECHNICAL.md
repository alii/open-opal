# Open Opal: technical notes

How Open Opal works, how to build and test it, and what we know about the
hardware. For signing and releases, see [docs/SIGNING.md](docs/SIGNING.md) and
[docs/RELEASING.md](docs/RELEASING.md).

## Building

Open Opal runs on Apple silicon Macs with macOS 14 (Sonoma) or later. Liquid
Glass appears on macOS 26 and later; older versions get the classic look.

Building needs macOS 27, Xcode 27, and `brew install cmake ninja xcodegen`.

```sh
./scripts/bootstrap.sh     # fetches and builds depthai-core
./scripts/fetch-models.sh  # downloads the Core ML depth model
xcodegen generate
open OpenOpal.xcodeproj    # then build & run from Xcode (⌘R)
```

To build from the command line and install to /Applications:

```sh
xcodebuild -project OpenOpal.xcodeproj -scheme OpenOpal \
  -configuration Release -derivedDataPath build/DerivedData build
cp -R build/DerivedData/Build/Products/Release/OpenOpal.app /Applications/
```

Use Release builds for day-to-day use — Debug builds noticeably stutter in UI
animations.

The virtual camera only installs from a signed build in /Applications; see
[docs/SIGNING.md](docs/SIGNING.md). The app itself runs fine unsigned.

Bootstrap disables network-camera discovery and connections inside DepthAI.
The C1 uses USB only. Rebuild the SDK and app to update existing copies.

Bootstrap pairs curl's TLS headers with Hunter's libraries, not Homebrew's.

### First-generation C1s

First-generation IMX378 C1s use a RAM-only bootloader handoff. The pinned
DepthAI SDK patch allows only `GetBootloaderVersion` and `UsbRomBoot` to bypass
the version check when the bootloader reports exactly `0.0.0`; unrelated
requests keep their version checks. Existing SDK libraries must be rebuilt
with `./scripts/bootstrap.sh` after updating this patch, then the app rebuilt.
Bootstrap refuses SDK source with the older unrestricted `OPAL_C1_PATCH`:
restore only its two request-version checks to upstream v2.30.0, preserving any
other SDK edits, before rerunning bootstrap.

## Tests

The camera-free safety regressions compile isolated C++ harnesses without
linking DepthAI or accessing USB:

```sh
python3 -m unittest discover -s scripts/tests -p 'test_boot_safety.py'
```

The native regressions inspect serialized autofocus commands and check USB-only
discovery. Discovery hides USB devices and blocks Internet socket calls. It
calibrates socket observation before checking for zero discovery attempts.
CI runs both regressions. Do not run `bridge_test` or `region_test` without a
camera: those are manual hardware probes.

```sh
cmake -S Sources/OpalBridge -B build/control-tests \
  -DOPAL_BRIDGE_TEST=ON
cmake --build build/control-tests --target control_delta_test usb_only_test
ctest --test-dir build/control-tests --output-on-failure
```

The production Metal renderer has a separate camera-free check on Apple silicon.
It checks completed GPU pixels shared by preview and sink, retained output,
bounded storage, analysis retention through GPU completion, exact-frame pairing,
stale capture/mode rejection, temporal history and its reset behavior, and
recovery after readers release their frames. It also runs an absolute neutral
video-range ramp, comparing GPU output with absolute display levels rather than
another processed frame:

```sh
./scripts/check-render.sh
```

## The hardware

Little of this is documented elsewhere, so for the record:

- The C1 is a Luxonis DepthAI device: an Intel Movidius **Myriad X** VPU
  (USB VID `0x03E7`) paired with a Sony **IMX582** 48MP sensor (module name
  `LCM48`) and a real autofocus lens. Early units use a Sony **IMX378**.
- The sensor has **no native 1080p mode**. Its readout modes are
  3840×2160 (2–42 fps), 4000×3000 (2–30 fps), and 5312×6000 (1–10 fps).
  That's also why the app caps out at 42 fps.
- Full 4K NV12 at 30 fps is ~370 MB/s, which saturates USB 3 and costs
  ~300 ms of latency. So the app always captures 4K and downscales on the
  camera's ISP before the frame crosses the wire, which keeps
  glass-to-screen latency around 45 ms at 1080p30.
- The sensor is mounted upside down in the housing; the stock firmware
  compensates silently. A custom pipeline has to rotate on the ISP itself
  (`setImageOrientation`), or everything arrives inverted.
- Autofocus/auto-exposure regions are specified in **sensor** coordinates
  (3840×2160), not output coordinates — the depthai docs mention this, and
  getting it wrong pins every region into the top-left quadrant.
- The 3A loops (autofocus, auto-exposure, auto-white-balance) run on the
  camera, not the host.
- The front light is an RGB LED on Myriad X GPIOs, all active high: 58 is
  red, 37 is green, 34 is blue (Opal Composer's own LED script uses the
  same pins). All three make white. The default-on **Status light** stays
  off when neither the Open Opal preview nor another app watches the virtual
  camera, and shows the chosen color while either is in use. Yellow overrides
  it when a slow USB link degrades the stream, green pulses when the camera
  becomes ready, and red flashes before automatic recovery. A camera script
  switches a pin in about 25 µs; animation and software dimming run on the camera.

## How it works

The C1's flash holds firmware that presents it as a standard UVC webcam —
that's why it works in any app with nothing installed. Open Opal takes the
camera over instead: it resets the VPU into its ROM bootloader, uploads the
~26 MB DepthAI firmware into the camera's **RAM**, and sends over a small
pipeline graph that the firmware instantiates on the VPU. Quitting reboots
the camera back to its stock firmware within a few seconds. Nothing is ever
written to flash, so the takeover can't brick anything. The app narrates
each stage live while connecting, with real sizes and timings.

For first-generation IMX378 C1s, the stock camera must present both video and
audio interfaces before Open Opal attempts the handoff. Every reconnect must
report the selected camera's MxID. If that ID disappears or changes, Open Opal
fails safely without uploading the pipeline, even if only one unbooted device
is attached. A USB address change is allowed; an unidentified device is not.

Boots acknowledge captured settings only after success. Failed boots keep changes pending.
Frame width and height change together under one lock.

```
Myriad X (IMX582)
  ColorCamera ── ISP downscale ── NV12 ──► XLink/USB ──► OpalBridge (C shim over depthai-core)
  3A control  ◄─ XLinkIn ◄──────────────────────────────  CameraControl messages
                                                              │
                              IOSurface CVPixelBuffer ◄───────┘  (the only copy)
                                        │
              Metal: NV12 → linear RGB → mask → blur → composite
                                        │
                                 SwiftUI preview
```

The background blur uses Vision person segmentation. Synchronous bokeh waits
for the mask of the exact input frame, for up to 50 ms. A frame whose mask
misses that deadline goes out with the newest mask instead. Asynchronous mode
never waits and always uses the newest mask. Up to three frames are analysed
at once. Frames are blurred in linear light so highlights bloom instead of
greying out. An
optional depth-graded mode uses
[Depth Anything V2](https://huggingface.co/apple/coreml-depth-anything-v2-small)
for distance-based falloff.

[Depth Pro 2](https://github.com/apple-aiml-research/ml-depth-pro-2) can stand
in for it, so the two can be compared. It is experimental. Turn on
"Depth-graded blur" and press "Download model": the app fetches 52 MB from Apple's
Hugging Face repo into `~/Library/Application Support/OpenOpal/Models/`, and
"Delete model" removes it. It needs macOS 15. Its weights are under Apple's
research-only model licence, so the app never ships them.

Linear-light decoding and display encoding use matching sRGB transfer curves.
With bokeh off, the neutral video-range ramp must round-trip to its absolute
display levels within one 8-bit step; comparison only against another processed
frame would miss unwanted darkening.

Depth analysis runs one inference at a time, on every second frame, and no
frame ever waits for it. Both modes render with the newest depth map. Matte quality changes take effect when
an idle analysis lane starts its next frame, not during a running Vision request.

Preview and virtual-camera consumers retain the same completed render output.
Later frames, including a resolution change, cannot overwrite pixels still
owned by a reader. When all output slots are retained, rendering drops a frame
instead of recycling live storage.

Matte and depth results keep their storage until every analysis or GPU reader
finishes. Capture resets and sync-mode changes reject earlier results and
subject callbacks; they do not recycle a lane while Vision is still using it.
Synchronous rendering rejects analysis made for any other input buffer. Masks
that land late or out of order never replace a newer one.

Temporal smoothing reads the previous matte without changing it. A fresh
capture, resolution change, analysis-mode change, or interrupted bokeh path
starts from the current matte instead of blending with old or uninitialized
history. The check compares GPU history pixels and fresh-versus-warm rendering,
then checks that capture, mode, and resolution resets match a fresh renderer.

### Autofocus

“Limit range” restricts autofocus to the Far and Near lens positions you choose
(0–255). The limit is restored after switching from manual to automatic focus,
changing autofocus mode, or focusing on a region. Turning the limit off restores
the full 0–255 range. Exposure and other unrelated control changes do not restart
autofocus. Entering manual focus clears the tracking history immediately, so
returning to automatic focus can refocus even if the person's size has not changed.

Reconnects clear saved face-metering regions and tap holds. Reconnect and
cold-settings restarts are ignored while a camera open is in flight, so they
cannot replace its callback context. Pending cold settings remain available
for an explicit retry.

### Tuning files

Put one `.bin` ISP tuning file in `~/Library/Application Support/OpenOpal/tuning/`
to use it instead of DepthAI's defaults. It controls exposure, white balance,
colour and noise for one sensor and lens, so use one that matches your camera.
With several files, or none, the defaults are used.

### Virtual camera

Open Opal installs a CoreMediaIO system extension that publishes **"Open Opal
Camera"** to every app on the Mac. It carries the processed image, blur and all.
When the app isn't running it shows a camera-off symbol. The fallback contains
no text, so it stays understandable in mirrored self-views and in the normal
video other participants receive.

While the app is running but the camera has no picture yet, the app sends its
own card instead, drawn like an old tube TV: a spinner and the same boot steps
the preview shows. Each new step fades in. Everything sits in the middle, so
apps that crop the camera to a square or circle still show it. With no camera
plugged in, or after a failure, the card becomes a flickering "No signal"
screen with the camera-off symbol.
The preview in the app still says why. Turn off **Advanced → Show
startup screen** to keep the camera-off symbol instead. **Mirror startup
screen** follows **Mirror preview** until you change it: mirrored reads
correctly in your own self-view, unmirrored reads correctly for other
participants. Neither setting affects live video.

Virtual-camera output is always 1920×1080 BGRA, matching the extension's
advertised format. Other input sizes are scaled to fit with black bars rather
than stretched; native 1080p BGRA frames pass through without an extra copy.
The feeder uses the device's output scope and playback stream. The capture
stream serves camera clients and is not a queue for sending our frames.

Only the matching Apple-signed host and developer team may send frames. The
extension checks running code against host metadata sealed by `sign.sh`; it
does not need sandbox access to the host's files. Invalid timestamps are
dropped, stopped sessions discard pending callbacks, and failed feeder starts
release their queue.

An extension only trusts the exact app build it was signed with, so an old
extension turns away a newer app. The app replaces the installed extension at
launch when its version or build number differs. It stops feeding the old one
first, and starts itself again once the new one is in, because a process that
was running during the swap never sees the new camera. Every change to the app or the
extension must raise the app, extension and launcher build numbers together, or
the old extension stays and the picture never reaches other apps.

**Start OpenOpal automatically** registers a small login helper that listens
for capture requests on "Open Opal Camera" and opens OpenOpal without taking
focus. It does not open the camera or process video. If macOS asks, allow
OpenOpal Launcher in **System Settings → General → Login Items & Extensions**.
Deliberately quitting during a call will not immediately relaunch it: turn the
meeting's camera off and on, or reopen OpenOpal, to start again.
