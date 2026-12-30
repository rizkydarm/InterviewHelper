# Mac Verification Checklist — P0-06 (Native Overlay Panel)

Runtime verification checklist for **P0-06 (issue #6)** on the target Mac (**Apple M1, 8 GB RAM, macOS 26**) alongside **Zoom**.

- **Why this runs on Mac:** Development occurs on a Linux VPS with no macOS/Swift toolchain. This checklist establishes the runtime evidence required by `docs/CONTRACTS.md` §4.
- **In scope (Phase 0):** Native `NSPanel` launch, stacking over Zoom (windowed and full-screen), dragging, non-activating focus preservation, repeated hide/show, single-panel reuse, text-size legibility, position retention & screen-bounds clamping, and clean quit.
- **Out of scope (Phase 1 / deferred):** Global hotkeys, live system audio / Apple Speech STT, Markdown note import, agy matching, and `.app` bundle packaging / signing.

---

## 1. Environment & OS Version Record

Run these commands in Terminal from the repository clone and record the exact outputs before testing:

```bash
sw_vers
swift --version
git rev-parse --short HEAD
```

| Field | Recorded Value |
| --- | --- |
| Date | |
| Hardware (expected: Mac M1, 8 GB) | |
| macOS `ProductName` / `ProductVersion` / `BuildVersion` | |
| `swift --version` | |
| Zoom Workplace version | |
| Display setup (built-in only / external displays) | |
| Git commit SHA | |

---

## 2. Build & Launch from Clone (No `.app` Bundle Yet)

Because `.app` packaging is deferred, build and launch directly with Swift Package Manager from the repository root:

```bash
swift build --package-path InterviewHelperApp
swift run --package-path InterviewHelperApp
```

Notes:
- Keep the Terminal window open while `swift run` is running (use the menu bar **Quit InterviewNoteHelper** item in Step 9 to exit; `Ctrl+C` in Terminal is only a fallback if Quit fails).
- Before Step 2, start a solo Zoom meeting (**New Meeting**) and open Zoom's **Chat** pane so you can type into the Zoom chat box during focus tests.

---

## 3. Step-by-Step Verification Checklist

### Step 1 — Compile & Clean Launch (No Dock Icon, No Focus Steal)
- **Action:** Run `swift build --package-path InterviewHelperApp`, then `swift run --package-path InterviewHelperApp`. Observe the Dock, menu bar, active app name in the top-left macOS menu bar, and screen center-top.
- **Expected result:**
  - Build finishes with zero errors.
  - Overlay appears immediately near top-center below the menu bar showing fictional Japanese sample text (`砂漠天文台の夜間当番`) with 3 numbered rows and quiet `Sample` label.
  - Menu bar shows the quote icon (`text.quote`).
  - No Dock icon appears (app runs with `.accessory` activation policy).
  - Top-left macOS application menu stays on Terminal (or previously active app), not `InterviewNoteHelper`.
- **Result:** `[ ] PASS`  `[ ] FAIL`
- **Notes:**

### Step 2 — Stacking Above Zoom (Windowed)
- **Action:** Click into the windowed Zoom meeting so **Zoom** is the active frontmost app. Move Zoom's main window and any Zoom floating controls/video thumbnails underneath the overlay. Then click the `text.quote` menu bar icon.
- **Expected result:**
  - Overlay remains visible on top of Zoom's main window and Zoom's floating controls/thumbnails.
  - Clicking the `text.quote` menu bar icon opens the dropdown menu **on top of** the overlay (never hidden behind the overlay).
- **Result:** `[ ] PASS`  `[ ] FAIL`
- **Notes:**

### Step 3 — Stacking Above Zoom (Native Full-Screen)
- **Action:** Put Zoom into macOS native full-screen mode (green window button or `Control+Command+F`). Click inside the full-screen Zoom meeting. While Zoom remains full-screen, open the top menu bar (move pointer to top edge), click the `text.quote` icon, click **Hide Overlay**, then click **Show Overlay**.
- **Expected result:**
  - Overlay automatically appears in Zoom's full-screen Space above Zoom and stays visible when clicking Zoom.
  - Hiding and re-showing the overlay while Zoom is full-screen hides and restores it inside the same full-screen Space without switching Spaces or exiting full-screen.
- **Result:** `[ ] PASS`  `[ ] FAIL`
- **Notes:**

### Step 4 — Dragging Across the Whole Overlay Surface
- **Action:** Keep Zoom active (with cursor blinking in Zoom's chat box). Click and drag the overlay to a new spot **on the first mouse press** starting from three different areas: (a) the title text, (b) a numbered point row, and (c) empty padding near the card edge.
- **Expected result:**
  - Every region drags smoothly on the first mouse press without needing a prior click to wake the window.
  - Dragging does **not** activate `InterviewNoteHelper` (macOS top-left menu bar stays `zoom.us`).
- **Result:** `[ ] PASS`  `[ ] FAIL`
- **Notes:**

### Step 5 — Zoom Keyboard Focus Retained While Toggling & Adjusting
- **Action:** Click into Zoom's Meeting Chat input box and type `before `. Do **not** click Zoom again while performing the following sequence:
  1. Menu bar `text.quote` → **Hide Overlay** → immediately type `hidden ` on the keyboard.
  2. Menu bar `text.quote` → **Show Overlay** → immediately type `shown ` on the keyboard.
  3. Menu bar `text.quote` → **Hide Transcript Line** → immediately type `notranscript `.
  4. Menu bar `text.quote` → **Text Size → Larger Text** → immediately type `larger `.
  5. Drag the overlay slightly → immediately type `dragged`.
- **Expected result:**
  - All typed text (`before hidden shown notranscript larger dragged`) appears uninterrupted in Zoom's chat box without re-clicking Zoom.
  - `zoom.us` remains the active application throughout; the overlay never becomes key or main.
- **Result:** `[ ] PASS`  `[ ] FAIL`
- **Notes:**

### Step 6 — Repeated Hide/Show × 5 & Single-Panel Reuse
- **Action:** Toggle **Hide Overlay** → **Show Overlay** for **5 full cycles** via the menu bar. After cycle 5, drag the visible overlay aside to confirm no duplicate panel is stacked underneath, then click **Hide Overlay** (confirm zero overlays remain) and **Show Overlay** again; optionally check Mission Control (`Control+Up`) as a secondary check (floating `NSPanel`s may not appear in Mission Control).
- **Expected result:**
  - Menu label always stays in sync (`Hide Overlay` when visible, `Show Overlay` when hidden — never requires a double-click).
  - Dragging the overlay aside reveals no second/stacked panel underneath, and hiding removes the sole overlay completely.
  - Overlay stays visible and responsive after all 5 cycles.
- **Result:** `[ ] PASS`  `[ ] FAIL`
- **Notes:**

### Step 7 — Position Retention & Screen-Bounds Clamping
- **Action:**
  1. Drag the overlay to a custom non-default position (e.g. upper-right). Run **Hide Overlay** → **Show Overlay**.
  2. Drag the overlay flush against the bottom-right corner of the screen at **Extra Small (10 pt)**, then switch **Text Size** up to **Extra Large (18 pt)**.
  3. *(If an external display is available)* Drag the overlay onto the external display, disconnect or change display arrangement/resolution, then observe or toggle **Show Overlay**.
- **Expected result:**
  - Custom position is preserved identically across hide/show cycles.
  - When text size grows near the screen edge, top-left is anchored where space allows and the panel clamps inside the visible screen frame instead of overflowing off-screen.
  - After display removal or resolution change, the panel automatically clamps into a visible screen frame rather than getting stranded off-screen.
- **Result:** `[ ] PASS`  `[ ] FAIL`
- **Notes:**

### Step 8 — Text-Size Legibility & Transcript Toggle
- **Action:** Open **Text Size** in the menu bar and test **Extra Small (10 pt)**, **Small (12 pt)**, **Medium (14 pt)**, **Large (16 pt)**, **Extra Large (18 pt)**, **Smaller Text**, **Larger Text**, and **Reset Text Size** over Zoom. Toggle **Hide Transcript Line** and **Show Transcript Line**.
- **Expected result:**
  - All 5 sizes render Japanese characters (`砂漠天文台の夜間当番`, transcript, keywords, and starters) clearly with good contrast over both light and dark Zoom areas, without clipped text.
  - Smaller/Larger/Reset disable appropriately at their bounds (`Extra Small`, `Extra Large`, and `Small`).
  - Hiding the transcript line removes only the transcript row and shrinks height cleanly while keeping top-left position; showing it restores the transcript cleanly.
- **Result:** `[ ] PASS`  `[ ] FAIL`
- **Notes:**

### Step 9 — Clean Quit
- **Action:** Click menu bar `text.quote` → **Quit InterviewNoteHelper**.
- **Expected result:**
  - Overlay disappears immediately.
  - Menu bar `text.quote` icon disappears.
  - `swift run` in Terminal exits cleanly with exit status `0` (no hang, no crash report).
- **Result:** `[ ] PASS`  `[ ] FAIL`
- **Notes:**

---

## 4. Overall Sign-Off

- **Overall P0-06 Mac Verification:** `[ ] PASS`  `[ ] FAIL`
- **Summary of any defects or macOS 26 quirks observed:**
  -
