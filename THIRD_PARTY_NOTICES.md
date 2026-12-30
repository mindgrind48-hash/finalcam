# Third-Party Notices

FinalCam incorporates the following third-party open-source/source-available component in a separate, isolated framework target (`StylePortCore.framework`).

## 1. StylePortCore (from Shalielie / Palettify v0.7.5)

- **Upstream Repository:** `https://github.com/nathanatgit/Shalielie`
- **Release / Commit:** `v0.7.5` (HEAD `657e4ea`, MITNC-1.0)
- **Local Path:** `Vendor/StylePortCore/`
- **Bundled Components:** Pure-Swift `StylePortCore` HEIC ISO-BMFF item-graph interoperability code (including unmodified upstream `MediaPipeFaces.swift`), donor/template profile data under `Resources/Profiles/{45-15,48-12,live-photo-video}`, and the two pinned Find Faces models fetched at build time into `Resources/Models/`.
- **Modifications:**
  1. Restored upstream `MediaPipeFaces.swift` verbatim (SHA-256 matched to `v0.7.5-swift` commit `657e4ea`).
  2. In `Texture.swift` (`addTexture`) and `StylePorter.swift`, forwarded `options.detectPeople` into `softSkinPeople(..., detect: detect, skipped:)` so native iPhone 16/17 `add-texture` photos lacking Apple MWG face/matte data can also use on-device Find Faces Soft Skin estimation when explicitly opted in (and surface `skippedNote`).
  3. Added `TileSwap.swift` (and `StylePorter.replacePrimaryPixels(in:with:dropHDRGainMap:)` wrapper) to graft Anchor-aligned merged HDR+/Night tiles & thumbnail into a native Anchor HEIC container while preserving Depth, Portrait matte, Semantic mattes, XMP sidecars, Exif, and MakerNote face metadata (including `neutralizeTmapItems`, bounds guard, and `ipco` cache pre-seeding).
  4. Added a 1-line `CVPixelBufferLockBaseAddress(...) == kCVReturnSuccess` safety guard in `PeopleDetection.swift` (`grayPixels`) before `defer` unlocking. All other `StylePortCore` Swift files remain unmodified.
- **License:** **MIT + NO CLAUDE License (`MITNC-1.0`, `SPDX-License-Identifier: LicenseRef-MITNC-1.0`)**
- **Full License Text:** Included verbatim at [`Vendor/StylePortCore/LICENSE`](Vendor/StylePortCore/LICENSE) and bundled inside `StylePortCore.framework/LICENSE`.

### Mandatory Notice & Flow-Down

Per Section 1 and Section 2 of `MITNC-1.0`, `Copyright (c) 2026 nathanatgit`, the permission notice, and **Section 2 (NO CLAUDE EXCLUSION AND RESERVATION OF RIGHTS)** apply to all copies and substantial portions of `Vendor/StylePortCore/` and remain included verbatim in `Vendor/StylePortCore/LICENSE`.

Note: FinalCam was engineered using Google Antigravity / Google Gemini models, not Anthropic/Claude. FinalCam's own first-party computational photography engines (`FinalCamCore`, `FinalCamApp`, Metal shaders, UI, tests, and documentation) are independently written and separate from `StylePortCore`.

---

## 2. Google MediaPipe Tasks Vision & Find Faces Models (Fetched at CI Build Time)

- **Upstream Repository:** `https://github.com/google-ai-edge/mediapipe`
- **Pinned Revision:** `f329091f2f20a9143209897d7081e629421b9c9a` (referenced by `Shalielie/swiftPort/Package.swift`)
- **Prebuilt XCFrameworks (version `1.2.0`, SHA-256 verified during CI):**
  - `MediaPipeTasksCommon-1.2.0.xcframework.zip` (`4785f1fe4d4caa1abe393f32522984674c391fccbaf11a8508f62bf1e4cc4b25`)
  - `MediaPipeTaskGraphs-1.2.0.xcframework.zip` (`c8a63ec2f899dd90555558c02565440bb0001842f54038dcb8dc2868447c0ca5`)
  - `MediaPipeTasksVision-1.2.0.xcframework.zip` (`3e621f63ced11c18745182f1f2daf256529a27d484ec8ceea542bf8bb3c6a2c4`)
- **Bundled Find Faces Models (pinned in `Shalielie/tools/models.json`, SHA-256 verified during CI):**
  - `face_landmarker.task` (`3,758,596` bytes, SHA-256 `64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff`)
  - `selfie_multiclass_256x256.tflite` (`16,371,837` bytes, SHA-256 `c6748b1253a99067ef71f7e26ca71096cd449baefa8f101900ea23016507e0e0`)
- **License:** Apache License 2.0 (`https://www.apache.org/licenses/LICENSE-2.0`). All inference runs 100% locally on-device; nothing is downloaded at runtime and no photo leaves the device.

---

## 3. Apple Core ML Depth Anything V2 Small (Fetched at CI Build Time)

- **Upstream Repository:** `https://huggingface.co/apple/coreml-depth-anything-v2-small`
- **Model Package:** `DepthAnythingV2SmallF16.mlpackage` (24.8M params, Float16 weights, SHA-256 verified during CI):
  - `Manifest.json` (`617` bytes, `2883ae290c48fe916dc5ececac03a7d847fa277165a49ef5652fa1d2b9cb55f7`)
  - `Data/com.apple.CoreML/model.mlmodel` (`399,433` bytes, `44ac97a3efcfd52113183fb2862ff59cd0368e9ec2e30a90a54980dd11407042`)
  - `Data/com.apple.CoreML/weights/weight.bin` (`49,419,072` bytes, `fa60d9b6a155734f59029ebb882fd54e549bfaee3539c1a9cbd2cbbab64a0fed`)
- **License:** Apache License 2.0 (`https://www.apache.org/licenses/LICENSE-2.0`). Compiled once on-device via `MLModel.compileModel(at:)` and cached locally when native Apple depth is absent.

---

## 4. Published Research References (No Code Copied)

FinalCam's independent computational photography algorithms are informed by published peer-reviewed research and standard optics principles:

- Samuel W. Hasinoff et al., *"Burst Photography for High Dynamic Range and Low-Light Imaging on Mobile Cameras"*, SIGGRAPH Asia 2016 (Google Research).
- Orly Liba et al., *"Handheld Mobile Photography in Very Low Light"*, SIGGRAPH Asia 2019 (Google Research).
- Kaiming He, Jian Sun, Xiaoou Tang, *"Guided Image Filtering"*, IEEE TPAMI 2013.
- Tom Mertens, Jan Kautz, Frank Van Reeth, *"Exposure Fusion"*, Pacific Graphics 2007.
- Classic thin-lens Circle-of-Confusion optics and aperture PSF geometry (no proprietary Vivo or ZEISS source code, trademarks, logos, or assets used).

## 5. Build-Time Tooling (Not Bundled in App)

- **XcodeGen** (`2.48.0`, MIT License) — project generation during CI.
- **owngoal-dev/xcodebuild-linux-action-arm64** (`v1.3.0`, `tiann/iDroid` + Apple `xcodebuild`) — CI build orchestration on `ubuntu-24.04-arm`.
