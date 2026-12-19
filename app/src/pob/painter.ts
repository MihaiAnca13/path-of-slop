// Paints a frame of PoB's own window (src/Ext/Engine/Screen.lua) with WebGL: every record becomes one or more
// textured quads, coloured as PoB coloured them, clipped to the viewport PoB drew it in, in the frame's order.
// Pictures come from PoB's files through the tree's texture loader; text is laid out glyph by glyph from PoB's
// bitmap fonts (fonts.ts), as PoB's own window does.

import { api, errorText } from "../api";
import { ArtTextures } from "../tree/art";
import { escapeColour, escapeLength, fontFile, glyphAt, lineWidth, parseFont, sizeFor, type Font } from "./fonts";
import { decodeTga } from "./tga";

export interface FrameImage {
  id: number;
  file: string;
  repeat: boolean;
}

/** What comes with a frame besides its records (Screen.Frame's answer). */
export interface FrameDetails {
  words: number;
  strings: string[];
  images: FrameImage[];
  /** x, y, width, height; clip 1 is the whole screen. */
  clips: [number, number, number, number][];
  busy: boolean;
  edited: boolean;
  copy?: string;
  urls: string[];
}

export interface Frame {
  details: FrameDetails;
  words: Uint32Array;
  floats: Float32Array;
}

/** The pob_frame command's bytes: the details' length, the details as JSON padded to 4 bytes, the records. */
export function decodeFrame<T extends FrameDetails>(bytes: ArrayBuffer): Frame & { details: T } {
  const length = new DataView(bytes).getUint32(0, true);
  const details = JSON.parse(new TextDecoder().decode(new Uint8Array(bytes, 4, length))) as T;
  const offset = 4 + Math.ceil(length / 4) * 4;
  const count = Math.floor((bytes.byteLength - offset) / 4);
  return { details, words: new Uint32Array(bytes, offset, count), floats: new Float32Array(bytes, offset, count) };
}

const KIND_IMAGE = 1;
const KIND_QUAD = 2;
const KIND_TEXT = 3;
const ALIGN_CENTER = 2;
const ALIGN_RIGHT = 3;
const ALIGN_CENTER_X = 4;
const ALIGN_RIGHT_X = 5;

/** Floats per vertex: x, y, s, t, layer, then the colour's four bytes. */
const STRIDE = 6;

const VERTEX = `#version 300 es
in vec2 a_pos;
in vec3 a_tex;
in vec4 a_colour;
uniform vec2 u_size;
out vec3 v_tex;
out vec4 v_colour;
void main() {
  v_tex = a_tex;
  v_colour = a_colour;
  gl_Position = vec4(a_pos.x / u_size.x * 2.0 - 1.0, 1.0 - a_pos.y / u_size.y * 2.0, 0.0, 1.0);
}`;

const FRAGMENT = `#version 300 es
precision mediump float;
precision mediump sampler2DArray;
uniform sampler2DArray u_texture;
in vec3 v_tex;
in vec4 v_colour;
out vec4 colour;
void main() {
  colour = texture(u_texture, v_tex) * v_colour;
}`;

interface Atlas {
  texture: WebGLTexture;
  width: number;
  height: number;
}

interface Batch {
  texture: WebGLTexture;
  clip: number;
  first: number;
  count: number;
}

function packColour(r: number, g: number, b: number, a: number): number {
  const byte = (value: number) => Math.max(0, Math.min(255, Math.round(value * 255)));
  return (byte(r) | (byte(g) << 8) | (byte(b) << 16) | (byte(a) << 24)) >>> 0;
}

export class Painter {
  private readonly gl: WebGL2RenderingContext;
  private readonly program: WebGLProgram;
  private readonly vao: WebGLVertexArrayObject;
  private readonly vertexBuffer: WebGLBuffer;
  private readonly indexBuffer: WebGLBuffer;
  private readonly sizeUniform: WebGLUniformLocation | null;
  private readonly white: WebGLTexture;
  private readonly pictures: ArtTextures;
  private readonly repeating = new Set<string>();
  private readonly fonts = new Map<number, Font | null>();
  private readonly atlases = new Map<string, Atlas | null>();
  private vertices = new Float32Array(STRIDE * 4 * 4096);
  private colours = new Uint32Array(this.vertices.buffer);
  private indexQuads = 0;
  private quads = 0;
  private batches: Batch[] = [];
  private last: Frame | null = null;
  private disposed = false;

  /** `onReady` is told when a picture or font that a frame waited for has arrived, so the frame can be painted again. */
  constructor(
    private readonly canvas: HTMLCanvasElement,
    private readonly onReady: () => void,
    private readonly onProblem: (text: string) => void,
  ) {
    const gl = canvas.getContext("webgl2", { alpha: false, antialias: false, premultipliedAlpha: false });
    if (!gl) throw new Error("this browser has no WebGL2");
    this.gl = gl;
    this.program = this.link();
    this.sizeUniform = gl.getUniformLocation(this.program, "u_size");
    this.vao = gl.createVertexArray()!;
    this.vertexBuffer = gl.createBuffer()!;
    this.indexBuffer = gl.createBuffer()!;
    gl.bindVertexArray(this.vao);
    gl.bindBuffer(gl.ARRAY_BUFFER, this.vertexBuffer);
    const attribute = (name: string, size: number, type: number, normalised: boolean, offset: number) => {
      const location = gl.getAttribLocation(this.program, name);
      gl.enableVertexAttribArray(location);
      gl.vertexAttribPointer(location, size, type, normalised, STRIDE * 4, offset);
    };
    attribute("a_pos", 2, gl.FLOAT, false, 0);
    attribute("a_tex", 3, gl.FLOAT, false, 8);
    attribute("a_colour", 4, gl.UNSIGNED_BYTE, true, 20);
    gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, this.indexBuffer);
    gl.bindVertexArray(null);

    this.white = gl.createTexture()!;
    gl.bindTexture(gl.TEXTURE_2D_ARRAY, this.white);
    gl.texImage3D(gl.TEXTURE_2D_ARRAY, 0, gl.RGBA8, 1, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([255, 255, 255, 255]));
    gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
    gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MAG_FILTER, gl.NEAREST);

    this.pictures = new ArtTextures(gl, (file) => api.pobFile(file), () => this.ready(), (text) => this.onProblem(text));
  }

  dispose(): void {
    this.disposed = true;
    this.pictures.dispose();
    const gl = this.gl;
    for (const atlas of this.atlases.values()) if (atlas) gl.deleteTexture(atlas.texture);
    gl.deleteTexture(this.white);
    gl.deleteBuffer(this.vertexBuffer);
    gl.deleteBuffer(this.indexBuffer);
    gl.deleteVertexArray(this.vao);
    gl.deleteProgram(this.program);
  }

  /** Paints a frame; with none, paints the last one again (after a resize, or when a picture arrived). */
  paint(frame?: Frame): void {
    if (frame) this.last = frame;
    const shown = this.last;
    if (!shown || this.disposed) return;
    const gl = this.gl;
    const ratio = window.devicePixelRatio || 1;
    const cssWidth = this.canvas.clientWidth;
    const cssHeight = this.canvas.clientHeight;
    const width = Math.max(1, Math.round(cssWidth * ratio));
    const height = Math.max(1, Math.round(cssHeight * ratio));
    if (this.canvas.width !== width || this.canvas.height !== height) {
      this.canvas.width = width;
      this.canvas.height = height;
    }
    this.build(shown);
    gl.viewport(0, 0, width, height);
    gl.disable(gl.SCISSOR_TEST);
    gl.clearColor(0, 0, 0, 1);
    gl.clear(gl.COLOR_BUFFER_BIT);
    if (this.quads === 0) return;

    this.ensureIndices(this.quads);
    gl.useProgram(this.program);
    gl.uniform2f(this.sizeUniform, cssWidth || 1, cssHeight || 1);
    gl.bindVertexArray(this.vao);
    gl.bindBuffer(gl.ARRAY_BUFFER, this.vertexBuffer);
    gl.bufferData(gl.ARRAY_BUFFER, this.vertices.subarray(0, this.quads * 4 * STRIDE), gl.STREAM_DRAW);
    gl.enable(gl.BLEND);
    gl.blendFuncSeparate(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
    gl.enable(gl.SCISSOR_TEST);
    gl.activeTexture(gl.TEXTURE0);
    const clips = shown.details.clips;
    for (const batch of this.batches) {
      const [x, y, w, h] = clips[batch.clip - 1] ?? [0, 0, cssWidth, cssHeight];
      const left = Math.round(x * ratio);
      const top = Math.round(y * ratio);
      const right = Math.round((x + w) * ratio);
      const bottom = Math.round((y + h) * ratio);
      gl.scissor(left, height - bottom, Math.max(0, right - left), Math.max(0, bottom - top));
      gl.bindTexture(gl.TEXTURE_2D_ARRAY, batch.texture);
      gl.drawElements(gl.TRIANGLES, batch.count * 6, gl.UNSIGNED_INT, batch.first * 6 * 4);
    }
    gl.disable(gl.SCISSOR_TEST);
    gl.bindVertexArray(null);
  }

  /** A picture, font or atlas has arrived: the frame that waited for it can be painted again. */
  private ready(): void {
    if (!this.disposed) this.onReady();
  }

  private link(): WebGLProgram {
    const gl = this.gl;
    const shader = (type: number, source: string) => {
      const made = gl.createShader(type)!;
      gl.shaderSource(made, source);
      gl.compileShader(made);
      if (!gl.getShaderParameter(made, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(made) ?? "a shader didn't compile");
      return made;
    };
    const program = gl.createProgram()!;
    gl.attachShader(program, shader(gl.VERTEX_SHADER, VERTEX));
    gl.attachShader(program, shader(gl.FRAGMENT_SHADER, FRAGMENT));
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(program) ?? "the shaders didn't link");
    return program;
  }

  private ensureIndices(quads: number): void {
    if (quads <= this.indexQuads) return;
    let count = Math.max(4096, this.indexQuads);
    while (count < quads) count *= 2;
    const indices = new Uint32Array(count * 6);
    for (let quad = 0; quad < count; quad++) {
      const vertex = quad * 4;
      indices.set([vertex, vertex + 1, vertex + 2, vertex, vertex + 2, vertex + 3], quad * 6);
    }
    const gl = this.gl;
    gl.bindVertexArray(this.vao);
    gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, this.indexBuffer);
    gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, indices, gl.STATIC_DRAW);
    gl.bindVertexArray(null);
    this.indexQuads = count;
  }

  private room(quads: number): void {
    const needed = (this.quads + quads) * 4 * STRIDE;
    if (needed <= this.vertices.length) return;
    let length = this.vertices.length * 2;
    while (length < needed) length *= 2;
    const vertices = new Float32Array(length);
    vertices.set(this.vertices.subarray(0, this.quads * 4 * STRIDE));
    this.vertices = vertices;
    this.colours = new Uint32Array(vertices.buffer);
  }

  private batch(texture: WebGLTexture, clip: number): void {
    const open = this.batches[this.batches.length - 1];
    if (open && open.texture === texture && open.clip === clip && open.first + open.count === this.quads) {
      open.count += 1;
    } else {
      this.batches.push({ texture, clip, first: this.quads, count: 1 });
    }
  }

  /** One quad, corners clockwise from the top left. */
  private quad(
    texture: WebGLTexture,
    clip: number,
    colour: number,
    layer: number,
    x1: number, y1: number, x2: number, y2: number, x3: number, y3: number, x4: number, y4: number,
    s1: number, t1: number, s2: number, t2: number, s3: number, t3: number, s4: number, t4: number,
  ): void {
    this.room(1);
    this.batch(texture, clip);
    const v = this.vertices;
    const c = this.colours;
    let at = this.quads * 4 * STRIDE;
    const corner = (x: number, y: number, s: number, t: number) => {
      v[at] = x;
      v[at + 1] = y;
      v[at + 2] = s;
      v[at + 3] = t;
      v[at + 4] = layer;
      c[at + 5] = colour;
      at += STRIDE;
    };
    corner(x1, y1, s1, t1);
    corner(x2, y2, s2, t2);
    corner(x3, y3, s3, t3);
    corner(x4, y4, s4, t4);
    this.quads += 1;
  }

  private picture(image: FrameImage): WebGLTexture | null {
    const texture = this.pictures.get(image.file);
    if (texture && image.repeat && !this.repeating.has(image.file)) {
      const gl = this.gl;
      gl.bindTexture(gl.TEXTURE_2D_ARRAY, texture);
      gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_S, gl.REPEAT);
      gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_T, gl.REPEAT);
      this.repeating.add(image.file);
    }
    return texture;
  }

  private font(number: number): Font | null {
    const known = this.fonts.get(number);
    if (known !== undefined) return known;
    this.fonts.set(number, null);
    const file = fontFile(number);
    api
      .pobFile(`Fonts/${file}.tgf`)
      .then((bytes) => {
        this.fonts.set(number, parseFont(new TextDecoder().decode(bytes), file));
        this.ready();
      })
      .catch((error: unknown) => this.onProblem(`${file}: ${errorText(error)}`));
    return null;
  }

  private atlas(file: string): Atlas | null {
    const known = this.atlases.get(file);
    if (known !== undefined) return known;
    this.atlases.set(file, null);
    api
      .pobFile(file)
      .then((bytes) => {
        if (this.disposed) return;
        const pixels = decodeTga(bytes);
        const gl = this.gl;
        const texture = gl.createTexture()!;
        gl.bindTexture(gl.TEXTURE_2D_ARRAY, texture);
        gl.texImage3D(gl.TEXTURE_2D_ARRAY, 0, gl.RGBA8, pixels.width, pixels.height, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, pixels.data);
        gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        this.atlases.set(file, { texture, width: pixels.width, height: pixels.height });
        this.ready();
      })
      .catch((error: unknown) => this.onProblem(`${file}: ${errorText(error)}`));
    return null;
  }

  /** Turns the frame's records into quads and batches. */
  private build(frame: Frame): void {
    this.quads = 0;
    this.batches = [];
    const { words, floats, details } = frame;
    const images = new Map(details.images.map((image) => [image.id, image]));
    const clips = details.clips;
    let at = 0;
    while (at < words.length) {
      const head = words[at];
      const kind = head & 15;
      const clip = head >>> 4;
      const colour = words[at + 1];
      const [offsetX, offsetY] = clips[clip - 1] ?? [0, 0];
      if (kind === KIND_IMAGE) {
        const texture = this.textureOf(words[at + 2], images);
        if (texture) {
          const x = floats[at + 3] + offsetX;
          const y = floats[at + 4] + offsetY;
          const w = floats[at + 5];
          const h = floats[at + 6];
          const [s1, t1, s2, t2, layer] = [floats[at + 7], floats[at + 8], floats[at + 9], floats[at + 10], floats[at + 11]];
          this.quad(texture, clip, colour, layer, x, y, x + w, y, x + w, y + h, x, y + h, s1, t1, s2, t1, s2, t2, s1, t2);
        }
        at += 12;
      } else if (kind === KIND_QUAD) {
        const texture = this.textureOf(words[at + 2], images);
        if (texture) {
          const f = (index: number) => floats[at + index];
          this.quad(
            texture, clip, colour, f(19),
            f(3) + offsetX, f(4) + offsetY, f(5) + offsetX, f(6) + offsetY, f(7) + offsetX, f(8) + offsetY, f(9) + offsetX, f(10) + offsetY,
            f(11), f(12), f(13), f(14), f(15), f(16), f(17), f(18),
          );
        }
        at += 20;
      } else if (kind === KIND_TEXT) {
        const text = details.strings[words[at + 2] - 1] ?? "";
        this.text(text, clip, colour, floats[at + 3], floats[at + 4], floats[at + 5], floats[at + 6], floats[at + 7], clips);
        at += 8;
      } else {
        this.onProblem(`a PoB frame has a record of kind ${kind}`);
        break;
      }
    }
  }

  private textureOf(id: number, images: Map<number, FrameImage>): WebGLTexture | null {
    if (id === 0) return this.white;
    const image = images.get(id);
    return image ? this.picture(image) : null;
  }

  private text(text: string, clip: number, colour: number, left: number, top: number, height: number, align: number, fontNumber: number, clips: FrameDetails["clips"]): void {
    if (height <= 0) return;
    const font = this.font(fontNumber);
    if (!font) return;
    const size = sizeFor(font, height);
    const atlas = this.atlas(size.atlas);
    if (!atlas) return;
    const scale = height / size.height;
    const [offsetX, offsetY, clipWidth] = clips[clip - 1] ?? [0, 0, this.canvas.clientWidth];
    const alpha = (colour >>> 24) / 255;
    let current = colour;
    let y = top;
    let at = 0;
    while (at <= text.length) {
      let x = left;
      if (align >= ALIGN_CENTER) {
        const width = lineWidth(size, text, at) * scale;
        if (align === ALIGN_CENTER) x = Math.floor((clipWidth - width) / 2 + left);
        else if (align === ALIGN_RIGHT) x = Math.floor(clipWidth - width - left);
        else if (align === ALIGN_CENTER_X) x = Math.floor(left - width / 2);
        else if (align === ALIGN_RIGHT_X) x = Math.floor(left - width);
      }
      while (at < text.length && text.charCodeAt(at) !== 10) {
        const skip = escapeLength(text, at);
        if (skip > 0) {
          const [r, g, b] = escapeColour(text, at);
          current = packColour(r, g, b, alpha);
          at += skip;
          continue;
        }
        const { glyph, units, advance } = glyphAt(size, text, at);
        at += units;
        if (!glyph) {
          x += advance * scale;
          continue;
        }
        x += glyph.before * scale;
        if (glyph.width > 0) {
          const w = glyph.width * scale;
          const s1 = glyph.x / atlas.width;
          const s2 = (glyph.x + glyph.width) / atlas.width;
          const t1 = glyph.y / atlas.height;
          const t2 = (glyph.y + size.height) / atlas.height;
          const gx = x + offsetX;
          const gy = y + offsetY;
          this.quad(atlas.texture, clip, current, 0, gx, gy, gx + w, gy, gx + w, gy + height, gx, gy + height, s1, t1, s2, t1, s2, t2, s1, t2);
          x += w;
        }
        x += glyph.after * scale;
      }
      // Past the line break
      at += 1;
      y += height;
    }
  }
}
