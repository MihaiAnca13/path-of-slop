// The tree's artwork on the graphics card.
//
// PoB ships it as DDS texture arrays in the card's own block compression (BC1, BC7), and as PNG and WebP pictures
// (the 1.0 tree has only those). A texture array goes to the card as it is, mip levels included; a picture becomes an
// array with one layer, so that one shader draws everything.

/** `file` is "<tree version>/<file name>", as in PoB's TreeData folder. */
export type ArtLoader = (file: string) => Promise<ArrayBuffer>;

const DDS_MAGIC = 0x20534444; // "DDS "
const DX10 = 0x30315844; // "DX10"
const DX10_DATA = 148; // 4 magic + 124 header + 20 DX10 header
const AT_ONCE = 6;
/** The pictures the browser decodes, by file extension. */
const PICTURES: Record<string, string> = { png: "image/png", webp: "image/webp" };

interface Format {
  internal: number;
  /** Bytes per 4x4 block; 0 for plain RGBA bytes. */
  block: number;
}

export class ArtTextures {
  private readonly textures = new Map<string, WebGLTexture | null>();
  private readonly waiting: string[] = [];
  private loading = 0;
  private disposed = false;
  private readonly formats = new Map<number, Format>();
  private readonly anisotropy: { ext: EXT_texture_filter_anisotropic; max: number } | null;

  constructor(
    private readonly gl: WebGL2RenderingContext,
    private readonly load: ArtLoader,
    private readonly onReady: () => void,
    private readonly onProblem: (text: string) => void,
  ) {
    const s3tc = gl.getExtension("WEBGL_compressed_texture_s3tc");
    const bptc = gl.getExtension("EXT_texture_compression_bptc");
    // DXGI format numbers, with their sRGB twins: PoB draws both the same way
    if (s3tc) {
      for (const dxgi of [71, 72]) this.formats.set(dxgi, { internal: s3tc.COMPRESSED_RGBA_S3TC_DXT1_EXT, block: 8 });
      for (const dxgi of [74, 75]) this.formats.set(dxgi, { internal: s3tc.COMPRESSED_RGBA_S3TC_DXT3_EXT, block: 16 });
      for (const dxgi of [77, 78]) this.formats.set(dxgi, { internal: s3tc.COMPRESSED_RGBA_S3TC_DXT5_EXT, block: 16 });
    }
    if (bptc) for (const dxgi of [98, 99]) this.formats.set(dxgi, { internal: bptc.COMPRESSED_RGBA_BPTC_UNORM_EXT, block: 16 });
    for (const dxgi of [28, 29]) this.formats.set(dxgi, { internal: gl.RGBA8, block: 0 });
    const ext = gl.getExtension("EXT_texture_filter_anisotropic");
    this.anisotropy = ext ? { ext, max: gl.getParameter(ext.MAX_TEXTURE_MAX_ANISOTROPY_EXT) as number } : null;
  }

  /** The file's texture once it is on the card. Asking for a file starts loading it. */
  get(file: string): WebGLTexture | null {
    const known = this.textures.get(file);
    if (known !== undefined) return known;
    this.textures.set(file, null);
    this.waiting.push(file);
    this.next();
    return null;
  }

  dispose(): void {
    this.disposed = true;
    for (const texture of this.textures.values()) if (texture) this.gl.deleteTexture(texture);
    this.textures.clear();
  }

  private next(): void {
    while (this.loading < AT_ONCE && this.waiting.length > 0) {
      const file = this.waiting.shift()!;
      this.loading += 1;
      this.load(file)
        .then(async (bytes) => {
          if (this.disposed) return;
          const picture = PICTURES[file.slice(file.lastIndexOf(".") + 1).toLowerCase()];
          const texture = picture ? await this.fromPicture(bytes, picture) : this.fromDds(bytes, file);
          if (this.disposed) {
            this.gl.deleteTexture(texture);
            return;
          }
          this.textures.set(file, texture);
          this.onReady();
        })
        .catch((error: unknown) => this.onProblem(`${file}: ${error instanceof Error ? error.message : String(error)}`))
        .finally(() => {
          this.loading -= 1;
          this.next();
        });
    }
  }

  private newArray(): WebGLTexture {
    const gl = this.gl;
    const texture = gl.createTexture()!;
    gl.bindTexture(gl.TEXTURE_2D_ARRAY, texture);
    gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
    gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    if (this.anisotropy) gl.texParameterf(gl.TEXTURE_2D_ARRAY, this.anisotropy.ext.TEXTURE_MAX_ANISOTROPY_EXT, Math.min(8, this.anisotropy.max));
    return texture;
  }

  /** A DX10 DDS file: every layer of the array with all its mip levels, one layer after the other. */
  private fromDds(bytes: ArrayBuffer, file: string): WebGLTexture {
    const gl = this.gl;
    const header = new DataView(bytes);
    if (bytes.byteLength < DX10_DATA || header.getUint32(0, true) !== DDS_MAGIC || header.getUint32(84, true) !== DX10) {
      throw new Error("not a DX10 DDS texture");
    }
    const height = header.getUint32(12, true);
    const width = header.getUint32(16, true);
    const mips = Math.max(1, header.getUint32(28, true));
    const dxgi = header.getUint32(128, true);
    const layers = Math.max(1, header.getUint32(140, true));
    const format = this.formats.get(dxgi);
    if (!format) throw new Error(`this graphics card or browser can't take texture format ${dxgi}`);

    const texture = this.newArray();
    gl.texStorage3D(gl.TEXTURE_2D_ARRAY, mips, format.internal, width, height, layers);
    let offset = DX10_DATA;
    for (let layer = 0; layer < layers; layer++) {
      for (let mip = 0; mip < mips; mip++) {
        const w = Math.max(1, width >> mip);
        const h = Math.max(1, height >> mip);
        const size = format.block > 0 ? Math.ceil(w / 4) * Math.ceil(h / 4) * format.block : w * h * 4;
        if (offset + size > bytes.byteLength) {
          gl.deleteTexture(texture);
          throw new Error(`${file} is shorter than its header says`);
        }
        const data = new Uint8Array(bytes, offset, size);
        if (format.block > 0) gl.compressedTexSubImage3D(gl.TEXTURE_2D_ARRAY, mip, 0, 0, layer, w, h, 1, format.internal, data);
        else gl.texSubImage3D(gl.TEXTURE_2D_ARRAY, mip, 0, 0, layer, w, h, 1, gl.RGBA, gl.UNSIGNED_BYTE, data);
        offset += size;
      }
    }
    return texture;
  }

  private async fromPicture(bytes: ArrayBuffer, type: string): Promise<WebGLTexture> {
    const blob = new Blob([bytes], { type });
    const options: ImageBitmapOptions = { premultiplyAlpha: "none", colorSpaceConversion: "none" };
    let bitmap = await createImageBitmap(blob, options);
    // As SimpleGraphic does, a picture whose sides aren't powers of two is stretched to the next ones up, so that each
    // mip level is the average of 2x2 pixels of the one above. The browser halves an odd size by leaving pixels out,
    // which turns a thin picture into its middle row from afar: PoB's gold links on the 0.5 tree came out white.
    const width = 2 ** Math.ceil(Math.log2(bitmap.width));
    const height = 2 ** Math.ceil(Math.log2(bitmap.height));
    if (width !== bitmap.width || height !== bitmap.height) {
      bitmap.close();
      bitmap = await createImageBitmap(blob, { ...options, resizeWidth: width, resizeHeight: height, resizeQuality: "high" });
    }
    const gl = this.gl;
    const texture = this.newArray();
    const mips = Math.floor(Math.log2(Math.max(bitmap.width, bitmap.height))) + 1;
    gl.texStorage3D(gl.TEXTURE_2D_ARRAY, mips, gl.RGBA8, bitmap.width, bitmap.height, 1);
    gl.texSubImage3D(gl.TEXTURE_2D_ARRAY, 0, 0, 0, 0, bitmap.width, bitmap.height, 1, gl.RGBA, gl.UNSIGNED_BYTE, bitmap);
    gl.generateMipmap(gl.TEXTURE_2D_ARRAY);
    bitmap.close();
    return texture;
  }
}
