---
name: rebuild-object
description: Rebuild one scanned object from a Strata room kit (kit/objects/<id>/) into a clean, part-by-part model with ScanRuler, for the deterministic Blender room build. Use when asked to model, reverse-engineer or clean up an object, cabinet or piece of furniture from a Strata capture.
---

# Rebuild an object from a Strata room kit

Inputs in `kit/objects/<id>/`:
- `scan_mm.stl` / `scan_mm.ply`: LiDAR mesh cropped to the object
- `box.json`: the fitted box
- `photos/` + `photos.json`: posed photos
- `README.txt`: the object CAD frame and its extents

The frame is right-handed, Z up, in millimetres, with its origin at the centre of the box base.
**Never move, rotate or re-centre the model**: placement in the room comes from `box.json`.

## What the scan can and cannot tell you
The scan comes from iPhone LiDAR with about 10 mm noise (σ). In ScanRuler terms, nothing finer than
about 3σ ≈ 30 mm is real.

**Trust the scan for:**
- overall width, depth and height
- where the big masses are (carcass, plinth, top, legs)
- large setbacks

**Do NOT take from the scan:**
- board thickness
- reveals and gaps
- edge profiles
- handles and hinges
- anything under 30 mm

Get those from the photos (open them with Read and look) and from standard joinery:
- **Boards:** 18 mm sheet goods (16, 19 and 25 mm are also common), 6–8 mm backs, 3 mm hardboard.
- **Reveals:** about 2–3 mm between doors and drawer fronts and around inset doors; 1.5–2 mm on fine work.
- **Shadow gaps:** 10–20 mm where intended.
- **Plinths:** often recessed 40–60 mm.
- **Sizes:** round each dimension to the nearest plausible millimetre the maker would have used.
  If a measurement from the photos and the scan disagree by less than 3σ, prefer the round number.

## Procedure
1. **Open and check the scan.** Open `scan_mm.stl` in ScanRuler. When asked for units, answer
   **millimetres**. Run scan QA.
   - Do not align the scan to a datum.
   - If you must align it to model, put the model back with a final move so it is in the original
     frame. The CAD-STL skill's `frame.py` recipe covers this.
2. **Read the photos.** Read 3–6 of the photos. List the parts: carcass sides, top, bottom, shelves,
   back, doors, drawer fronts, plinth, legs, handles. Note how they meet (overlay or inset, butt or
   mitre) and where the reveals are.
3. **Fix the envelope.** Fit the overall planes in ScanRuler to fix the outer envelope:
   - width, depth and height;
   - the plane of the front face.

   Record these as parameters (`parameter.add`).
4. **Model each part as its own body.**
   - Name every body: `side_left`, `door_right`, `top`, and so on.
   - Use plate or extrude features with nominal thicknesses.
   - Leave the gaps open as real gaps. Never boolean-union parts that are physically separate.
5. **Check the model.**
   - Compare with the scan's deviation map at a coarse tolerance (≈ 30 mm). Only big misses matter.
   - Re-read a photo to confirm reveals, handle positions and counts.
6. **Export.** Export **3MF**, which keeps one object per body with its name, to
   `kit/objects/<id>/model.3mf`. STL would merge all the bodies.
7. **Optional `parts.json`.** Write it next to the model:
   ```json
   {"door_left": {"material": "oak veneer"}, "top": {"material": "oak veneer", "grain": "x"}}
   ```
   - `material` must be a material label from `kit.json` (`materials[].label`) or a material asset id.
   - `grain` (x, y or z in the CAD frame) defaults to each body's longest axis, which is right for
     almost all boards. Set it only for cross-grain parts, such as a top whose grain runs front to back.
8. **Rebuild the room.** Run:
   ```
   blender -b --factory-startup --python pipeline/blender_build.py -- <out>/kit <out>/room.blend --render-check
   ```
   Then compare the `*_check_*.png` renders with the matching reference photos.

## Library assets instead
For generic items (a stock chair, a lamp) a Poly Haven or Sketchfab asset is fine:
- export it as `model.glb` or `.obj`, scaled and positioned to the object CAD frame and the box in
  `box.json`;
- note in `parts.json` or `README.txt` that it is a library stand-in.
