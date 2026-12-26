# Pill art

Source for the hi-fi dictation pill: a pixel-art slab with a TALK button, REC lamp, amber VFD meter and timer window,
and cancel and stop caps. One art pixel is one point, and Small (146 x 32), Standard (219 x 48) and Large (292 x 64)
are each drawn separately. The art is original to this project.

`export.py` draws the Mac art and writes it to `Sources/MouthtypeMac/Resources/Pill/hifi/` (Standard), `hifi/small/`
and `hifi/large/`: `chassis.png`, the state sprites, the font atlases and `layout.json` (positions, meter geometry,
text slots, colours). Each folder's `card/` holds that size's delivery card sprites (a 9-slice brushed-metal frame,
the close button, a button cap and the VFD bezel) with their metrics. `faces.py` has the readout and mixed-case faces.

`export_linux.py` draws the Linux art, 146 x 32 with the 5x7 and 3x5 faces in `font.py`, into
`tools/omarchy-plugin/assets/hifi/`.

The generated files are checked in, so the app builds without Python. Regenerate after changing the art (Python 3,
standard library only; output is deterministic):

    python3 -I design/pill/export.py
    python3 -I design/pill/export_linux.py

`canvas.py` is the pixel canvas and PNG writer, `palette.py` the colours.
