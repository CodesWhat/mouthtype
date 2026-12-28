// Draws the DMG window background: a lime field with the pixel lips and the title above a pixel arrow, dithered at the bottom.
// The pictures it writes are committed and scripts/build-dmg.py ships them as they are, so a release never depends on the fonts
// or the OS of the Mac that builds it. Run it from the repo root only to change the art:
//   osascript -l JavaScript scripts/dmg/background.js "$PWD"
// Writes background.png (660x400), background@2x.png (1320x800, 144 dpi) and background.tiff with both, beside this script.
ObjC.import('AppKit');
ObjC.import('CoreText');

// The picture's size and the arrow's height, shared with scripts/build-dmg.py.
const W = 660, H = 400, ICON_Y = 232;
const INK = '#1D1D1F', LIME = '#D3E58B', DITHER = '#BCD366';
const BAYER = [[0, 8, 2, 10], [12, 4, 14, 6], [3, 11, 1, 9], [15, 7, 13, 5]];
const UNIT = 6;
// The dither starts under the icon labels, which need plain ground.
const DITHER_TOP = 330;

function rgb(hex) {
  const n = parseInt(hex.slice(1), 16);
  return $.NSColor.colorWithSRGBRedGreenBlueAlpha((n >> 16) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255, 1);
}
// Coordinates are from the top left.
function box(x, y, w, h, color) {
  rgb(color).setFill;
  $.NSBezierPath.bezierPathWithRect($.NSMakeRect(x, H - y - h, w, h)).fill;
}
function title(s, cy, size) {
  const font = $.NSFont.fontWithNameSize('InstrumentSerif-Regular', size);
  if (font.isNil()) throw new Error('font missing: InstrumentSerif-Regular');
  const attributes = $.NSMutableDictionary.alloc.init;
  attributes.setObjectForKey(font, $.NSFontAttributeName);
  attributes.setObjectForKey(rgb(INK), $.NSForegroundColorAttributeName);
  const string = $.NSString.alloc.initWithUTF8String(s);
  const measured = string.sizeWithAttributes(attributes);
  string.drawAtPointWithAttributes($.NSMakePoint(W / 2 - measured.width / 2, H - cy - measured.height / 2), attributes);
}
// The opaque pixels of the app's own lips sprite, so they are drawn as hard squares at any scale.
function sprite(path) {
  const rep = $.NSBitmapImageRep.imageRepWithData($.NSData.dataWithContentsOfFile(path));
  const hex = (v) => Math.round(v * 255).toString(16).padStart(2, '0');
  const pixels = [];
  for (let y = 0; y < rep.pixelsHigh; y++) for (let x = 0; x < rep.pixelsWide; x++) {
    const c = rep.colorAtXY(x, y);
    if (c.alphaComponent >= 0.5) pixels.push([x, y, '#' + hex(c.redComponent) + hex(c.greenComponent) + hex(c.blueComponent)]);
  }
  return pixels;
}

function art(lips) {
  box(0, 0, W, H, LIME);
  for (let j = DITHER_TOP / UNIT; j < H / UNIT; j++) for (let i = 0; i < W / UNIT; i++) {
    const t = (j * UNIT - 318) / 80;
    if (BAYER[j % 4][i % 4] / 16 < t * 0.7) box(i * UNIT, j * UNIT, UNIT, UNIT, DITHER);
  }
  lips.forEach(([i, j, color]) => box(276 + i * 3, 30 + j * 3, 3, 3, color));
  title('Drag Mouthtype to Applications', 128, 42);
  // A dotted shaft and a stepped head.
  [0, 2, 4].forEach((c) => box(270 + c * 8, ICON_Y - 4, 8, 8, INK));
  box(318, ICON_Y - 4, 40, 8, INK);
  [40, 32, 24, 16, 8].forEach((h, i) => box(354 + i * 8, ICON_Y - h / 2, 8, h, INK));
}

function render(path, scale, lips) {
  const rep = $.NSBitmapImageRep.alloc.initWithBitmapDataPlanesPixelsWidePixelsHighBitsPerSampleSamplesPerPixelHasAlphaIsPlanarColorSpaceNameBytesPerRowBitsPerPixel(
    null, W * scale, H * scale, 8, 4, true, false, $.NSCalibratedRGBColorSpace, 0, 0);
  // The size in points sets the picture's resolution, 72 dpi at 1x and 144 at 2x.
  rep.size = $.NSMakeSize(W, H);
  $.NSGraphicsContext.saveGraphicsState;
  $.NSGraphicsContext.setCurrentContext($.NSGraphicsContext.graphicsContextWithBitmapImageRep(rep));
  art(lips);
  $.NSGraphicsContext.restoreGraphicsState;
  rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({})).writeToFileAtomically(path, true);
}

function run(argv) {
  const repo = argv[0];
  if (!repo) throw new Error('usage: osascript -l JavaScript scripts/dmg/background.js REPO_ROOT');
  const resources = repo + '/Sources/MouthtypeMac/Resources/';
  $.CTFontManagerRegisterFontsForURL($.NSURL.fileURLWithPath(resources + 'Fonts/InstrumentSerif-Regular.ttf'), 1, null);
  const lips = sprite(resources + 'Settings/lips-36x22.png');
  const one = repo + '/scripts/dmg/background.png', two = repo + '/scripts/dmg/background@2x.png';
  render(one, 1, lips);
  render(two, 2, lips);
  const task = $.NSTask.launchedTaskWithLaunchPathArguments(
    '/usr/bin/tiffutil', $(['-cathidpicheck', one, two, '-out', repo + '/scripts/dmg/background.tiff']));
  task.waitUntilExit;
  if (task.terminationStatus !== 0) throw new Error('tiffutil failed');
  return repo + '/scripts/dmg/background.tiff';
}
