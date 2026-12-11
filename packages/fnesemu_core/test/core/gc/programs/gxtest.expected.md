# gxtest Expected Pixels

`gxtest.c` renders three scenes into three horizontal bands of a 640x480 EFB, copies the EFB to the XFB at physical `0x00300000`, waits for PE draw-done (`BP 0x45`) and token (`BP 0x48 = 0x1234`), and points VI at the XFB.

Background clear color: Black `RGB(0, 0, 0)` (YCbCr approx `Y=16, Cb=128, Cr=128`).

## Scene 1 — Vertex-Colored Triangle (Band 0, y = 0..159)

Vertices: `(320, 20, -0.5)`, `(480, 140, -0.5)`, `(160, 140, -0.5)`, color `RGBA(255, 0, 0, 255)`.

| Coordinate `(x, y)` | Region | Expected RGB | Expected YCbCr (approx) |
|---|---|---|---|
| `(320, 100)` | Inside triangle | `(255, 0, 0)` (Red) | `Y=81, Cb=90, Cr=240` |
| `(240, 120)` | Inside triangle | `(255, 0, 0)` (Red) | `Y=81, Cb=90, Cr=240` |
| `(400, 120)` | Inside triangle | `(255, 0, 0)` (Red) | `Y=81, Cb=90, Cr=240` |
| `(100, 80)` | Background | `(0, 0, 0)` (Black) | `Y=16, Cb=128, Cr=128` |
| `(540, 80)` | Background | `(0, 0, 0)` (Black) | `Y=16, Cb=128, Cr=128` |

## Scene 2 — Z-Buffer Depth Test (Band 1, y = 160..319)

`PE_ZMODE` enabled (`LEQUAL`, Z update on). Near green triangle (`z = -0.25`, drawn first): `(260, 180)`, `(380, 300)`, `(140, 300)`, `RGBA(0, 255, 0, 255)`. Far blue triangle (`z = -0.75`, drawn second): `(380, 180)`, `(500, 300)`, `(260, 300)`, `RGBA(0, 0, 255, 255)`.

| Coordinate `(x, y)` | Region | Expected RGB | Expected YCbCr (approx) |
|---|---|---|---|
| `(220, 260)` | Near green only | `(0, 255, 0)` (Green) | `Y=145, Cb=54, Cr=34` |
| `(320, 280)` | Overlap (near green wins) | `(0, 255, 0)` (Green) | `Y=145, Cb=54, Cr=34` |
| `(420, 260)` | Far blue only | `(0, 0, 255)` (Blue) | `Y=41, Cb=240, Cr=110` |
| `(80, 240)` | Background | `(0, 0, 0)` (Black) | `Y=16, Cb=128, Cr=128` |
| `(560, 240)` | Background | `(0, 0, 0)` (Black) | `Y=16, Cb=128, Cr=128` |

## Scene 3 — 16x16 RGB565 4x4-Tiled Checker Quad (Band 2, y = 320..479)

Quad `(240, 336)` .. `(400, 464)` (`160x128` pixels), UV `(0, 0)` .. `(1, 1)`. Texture at physical `0x00280000` is 16x16 RGB565 in 4x4 tile order: even 4x4 tiles are Yellow `0xFFE0` (`RGB(255, 255, 0)`), odd 4x4 tiles are Cyan `0x07FF` (`RGB(0, 255, 255)`). Each tile covers a `40x32` pixel cell.

| Coordinate `(x, y)` | Cell `(col, row)` | Expected RGB | Expected YCbCr (approx) |
|---|---|---|---|
| `(260, 352)` | `(0, 0)` | `(255, 255, 0)` (Yellow) | `Y=210, Cb=16, Cr=146` |
| `(300, 352)` | `(1, 0)` | `(0, 255, 255)` (Cyan) | `Y=170, Cb=166, Cr=16` |
| `(260, 384)` | `(0, 1)` | `(0, 255, 255)` (Cyan) | `Y=170, Cb=166, Cr=16` |
| `(300, 384)` | `(1, 1)` | `(255, 255, 0)` (Yellow) | `Y=210, Cb=16, Cr=146` |
| `(380, 448)` | `(3, 3)` | `(255, 255, 0)` (Yellow) | `Y=210, Cb=16, Cr=146` |
| `(100, 400)` | Background | `(0, 0, 0)` (Black) | `Y=16, Cb=128, Cr=128` |
| `(500, 400)` | Background | `(0, 0, 0)` (Black) | `Y=16, Cb=128, Cr=128` |
