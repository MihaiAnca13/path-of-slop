// TGA pictures, as PoB's font atlases come (runtime/SimpleGraphic/Fonts): true colour, 24 or 32 bits, plain or
// run-length encoded. The browser can't decode TGA, so this does.

export interface Pixels {
  width: number;
  height: number;
  /** RGBA, top row first. */
  data: Uint8Array;
}

export function decodeTga(bytes: ArrayBuffer): Pixels {
  const view = new DataView(bytes);
  if (bytes.byteLength < 18) throw new Error("not a TGA picture");
  const idLength = view.getUint8(0);
  const colourMapType = view.getUint8(1);
  const type = view.getUint8(2);
  const width = view.getUint16(12, true);
  const height = view.getUint16(14, true);
  const depth = view.getUint8(16);
  const descriptor = view.getUint8(17);
  if (colourMapType !== 0 || (type !== 2 && type !== 10) || (depth !== 24 && depth !== 32)) {
    throw new Error(`TGA type ${type} with ${depth} bits isn't one PoB's fonts use`);
  }
  const size = depth / 8;
  const source = new Uint8Array(bytes);
  const pixels = width * height;
  // BGRA in file order
  const raw = new Uint8Array(pixels * 4);
  let at = 18 + idLength;
  const take = (into: number) => {
    if (at + size > source.length) throw new Error("the TGA picture is shorter than its header says");
    raw[into] = source[at + 2];
    raw[into + 1] = source[at + 1];
    raw[into + 2] = source[at];
    raw[into + 3] = size === 4 ? source[at + 3] : 255;
    at += size;
  };
  if (type === 2) {
    for (let pixel = 0; pixel < pixels; pixel++) take(pixel * 4);
  } else {
    let pixel = 0;
    while (pixel < pixels) {
      if (at >= source.length) throw new Error("the TGA picture is shorter than its header says");
      const packet = source[at++];
      const count = (packet & 0x7f) + 1;
      if (packet & 0x80) {
        take(pixel * 4);
        for (let repeat = 1; repeat < count && pixel + repeat < pixels; repeat++) raw.copyWithin((pixel + repeat) * 4, pixel * 4, pixel * 4 + 4);
      } else {
        for (let each = 0; each < count && pixel + each < pixels; each++) take((pixel + each) * 4);
      }
      pixel += count;
    }
  }
  // Rows go bottom up unless the descriptor says otherwise
  if (descriptor & 0x20) return { width, height, data: raw };
  const data = new Uint8Array(pixels * 4);
  const row = width * 4;
  for (let y = 0; y < height; y++) data.set(raw.subarray((height - 1 - y) * row, (height - y) * row), y * row);
  return { width, height, data };
}
