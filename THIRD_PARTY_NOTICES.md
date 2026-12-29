# Third-Party Notices

FinalCam incorporates the following third-party open-source/source-available component in a separate, isolated framework target (`StylePortCore.framework`).

## 1. StylePortCore (from Shalielie / Palettify v0.7.5)

- **Upstream Repository:** `https://github.com/nathanatgit/Shalielie`
- **Release / Commit:** `v0.7.5` (HEAD `657e4ea`, MITNC-1.0)
- **Local Path:** `Vendor/StylePortCore/`
- **Bundled Components:** Pure-Swift `StylePortCore` HEIC ISO-BMFF item-graph interoperability code (with `MediaPipeFaces.swift` intentionally excluded so no MediaPipe dependency or external models are bundled) and donor/template profile data under `Resources/Profiles/{45-15,48-12,live-photo-video}`.
- **Modifications:**
  1. Removed `MediaPipeFaces.swift` (optional `#if canImport(MediaPipeTasksVision)` code path so no MediaPipe dependency or external models are bundled).
  2. In `Texture.swift` (`addTexture`) and `StylePorter.swift`, forwarded `options.detectPeople` into `softSkinPeople(..., detect: detect, skipped:)` so native iPhone 16/17 `add-texture` photos lacking Apple MWG face/matte data can also use on-device Vision Soft Skin estimation when explicitly opted in (and surface `skippedNote`). All other `StylePortCore` files remain unmodified.
- **License:** **MIT + NO CLAUDE License (`MITNC-1.0`, `SPDX-License-Identifier: LicenseRef-MITNC-1.0`)**
- **Full License Text:** Included verbatim at [`Vendor/StylePortCore/LICENSE`](Vendor/StylePortCore/LICENSE) and bundled inside `StylePortCore.framework/LICENSE`.

### Mandatory Notice & Flow-Down

Per Section 1 and Section 2 of `MITNC-1.0`, `Copyright (c) 2026 nathanatgit`, the permission notice, and **Section 2 (NO CLAUDE EXCLUSION AND RESERVATION OF RIGHTS)** apply to all copies and substantial portions of `Vendor/StylePortCore/` and remain included verbatim in `Vendor/StylePortCore/LICENSE`.

Note: FinalCam was engineered using Google Antigravity / Google Gemini models, not Anthropic/Claude. FinalCam's own first-party computational photography engines (`FinalCamCore`, `FinalCamApp`, Metal shaders, UI, tests, and documentation) are independently written and separate from `StylePortCore`.

---

## 2. Published Research References (No Code Copied)

FinalCam's independent computational photography algorithms are informed by published peer-reviewed research and standard optics principles:

- Samuel W. Hasinoff et al., *"Burst Photography for High Dynamic Range and Low-Light Imaging on Mobile Cameras"*, SIGGRAPH Asia 2016 (Google Research).
- Orly Liba et al., *"Handheld Mobile Photography in Very Low Light"*, SIGGRAPH Asia 2019 (Google Research).
- Kaiming He, Jian Sun, Xiaoou Tang, *"Guided Image Filtering"*, IEEE TPAMI 2013.
- Tom Mertens, Jan Kautz, Frank Van Reeth, *"Exposure Fusion"*, Pacific Graphics 2007.
- Classic thin-lens Circle-of-Confusion optics and aperture PSF geometry (no proprietary Vivo or ZEISS source code, trademarks, logos, or assets used).

## 3. Build-Time Tooling (Not Bundled in App)

- **XcodeGen** (`2.48.0`, MIT License) — project generation during CI.
- **owngoal-dev/xcodebuild-linux-action-arm64** (`v1.3.0`, `tiann/iDroid` + Apple `xcodebuild`) — CI build orchestration on `ubuntu-24.04-arm`.
