// Draws the passive tree with PoB's own artwork and turns the pointer into node hovers and clicks.
// It knows nothing about React or the engines: TreeCanvas.tsx feeds it data and listens.
//
// What is drawn where follows PassiveTreeView:Draw: the art of the class in the middle and the ascendancy
// discs, the faint patterns inside groups, the connecting lines, then every node's icon and frame. The engine
// has already worked out which image goes where (src/Ext/Engine/Tree.lua); here it only becomes triangles.
// That picture is drawn with WebGL. What the fork adds on top (node power, search, labels) is drawn on a
// second, transparent canvas above it.

import type { Quad, TreeNode } from "../api";
import { ArtTextures, type ArtLoader } from "./art";
import { heat, INK, type Hue } from "./colors";
import type { Ranking, TreeModel, TreeView } from "./model";

/** Where a node is on screen, in CSS pixels from the canvas' top left. */
export interface Anchor {
  id: number;
  x: number;
  y: number;
  radius: number;
}

export interface Marks {
  /** The node under the pointer, here or in a list. */
  hover: number | null;
  /** The node the side panel has open. */
  focus: number | null;
  /** The nodes a click would allocate. */
  path: Set<number>;
  search: Set<number>;
  /** The best nodes, in order: they get a numbered label. */
  top: number[];
}

interface Callbacks {
  onHover(anchor: Anchor | null): void;
  onClick(id: number): void;
  onProblem(text: string): void;
}

const MAX_SCALE = 1.6;
/** Below this the build's path is stroked over the art, which is by then thinner than a pixel. */
const FAR_SCALE = 0.11;
/** Below this node power is a dot on the node instead of a ring around it. */
const DOT_SCALE = 0.085;
/** PoB's own tree background (main:DrawBackground). */
const BACKGROUND: [number, number, number] = [8 / 255, 12 / 255, 17 / 255];
const WHITE: Tint = [1, 1, 1, 1];
/** Unallocated icons, as PoB tints them. */
const HALF: Tint = [0.5, 0.5, 0.5, 1];
/** Lines in ascendancies that aren't the build's. */
const FADED: Tint = [0.75, 0.75, 0.75, 1];
/** What goes when the hovered node is deallocated. */
const RED: Tint = [1, 0.18, 0.14, 1];
const NORMAL = 0, INTERMEDIATE = 1, ACTIVE = 2;
/** x, y, u, v, layer, r, g, b, a */
const VERTEX_FLOATS = 9;

type Tint = [number, number, number, number];

const VERTEX_SHADER = `#version 300 es
layout(location = 0) in vec2 aPosition;
layout(location = 1) in vec3 aTexture;
layout(location = 2) in vec4 aTint;
uniform vec2 uCenter;
uniform float uScale;
uniform vec2 uSize;
out vec3 vTexture;
out vec4 vTint;
void main() {
  vec2 pixels = (aPosition - uCenter) * uScale;
  gl_Position = vec4(pixels.x * 2.0 / uSize.x, -pixels.y * 2.0 / uSize.y, 0.0, 1.0);
  vTexture = aTexture;
  vTint = aTint;
}`;

const FRAGMENT_SHADER = `#version 300 es
precision mediump float;
precision mediump sampler2DArray;
uniform sampler2DArray uImage;
in vec3 vTexture;
in vec4 vTint;
out vec4 colour;
void main() {
  colour = texture(uImage, vTexture) * vTint;
}`;

/** Triangles waiting to be drawn, kept apart by texture file. */
class Batches {
  private readonly byFile = new Map<string, { data: Float32Array; length: number }>();

  quad(file: string, layer: number, quad: Quad, texture: number[], tint: Tint): void {
    let batch = this.byFile.get(file);
    if (!batch) {
      batch = { data: new Float32Array(VERTEX_FLOATS * 6 * 64), length: 0 };
      this.byFile.set(file, batch);
    }
    if (batch.length + VERTEX_FLOATS * 6 > batch.data.length) {
      const grown = new Float32Array(batch.data.length * 2);
      grown.set(batch.data);
      batch.data = grown;
    }
    // The corners 1 2 3 and 1 3 4, the way PoB's DrawImageQuad splits a quad
    const data = batch.data;
    let at = batch.length;
    for (const corner of [0, 1, 2, 0, 2, 3]) {
      data[at++] = quad[corner * 2];
      data[at++] = quad[corner * 2 + 1];
      data[at++] = texture[corner * 2];
      data[at++] = texture[corner * 2 + 1];
      data[at++] = layer;
      data[at++] = tint[0];
      data[at++] = tint[1];
      data[at++] = tint[2];
      data[at++] = tint[3];
    }
    batch.length = at;
  }

  entries(): [string, Float32Array][] {
    return [...this.byFile].map(([file, batch]) => [file, batch.data.subarray(0, batch.length)]);
  }
}

/** Passes of triangles in drawing order, on the card. */
class Scene {
  private readonly buffer: WebGLBuffer;
  private ranges: { file: string; first: number; count: number }[] = [];

  constructor(private readonly gl: WebGL2RenderingContext, private readonly vao: WebGLVertexArrayObject) {
    this.buffer = gl.createBuffer()!;
    gl.bindVertexArray(vao);
    gl.bindBuffer(gl.ARRAY_BUFFER, this.buffer);
    const stride = VERTEX_FLOATS * 4;
    gl.enableVertexAttribArray(0);
    gl.vertexAttribPointer(0, 2, gl.FLOAT, false, stride, 0);
    gl.enableVertexAttribArray(1);
    gl.vertexAttribPointer(1, 3, gl.FLOAT, false, stride, 8);
    gl.enableVertexAttribArray(2);
    gl.vertexAttribPointer(2, 4, gl.FLOAT, false, stride, 20);
    gl.bindVertexArray(null);
  }

  set(passes: Batches[]): void {
    const parts = passes.flatMap((pass) => pass.entries());
    const total = parts.reduce((sum, [, data]) => sum + data.length, 0);
    const all = new Float32Array(total);
    this.ranges = [];
    let at = 0;
    for (const [file, data] of parts) {
      all.set(data, at);
      this.ranges.push({ file, first: at / VERTEX_FLOATS, count: data.length / VERTEX_FLOATS });
      at += data.length;
    }
    const gl = this.gl;
    gl.bindBuffer(gl.ARRAY_BUFFER, this.buffer);
    gl.bufferData(gl.ARRAY_BUFFER, all, gl.DYNAMIC_DRAW);
  }

  draw(textures: ArtTextures): void {
    const gl = this.gl;
    gl.bindVertexArray(this.vao);
    for (const range of this.ranges) {
      const texture = textures.get(range.file);
      if (!texture) continue;
      gl.bindTexture(gl.TEXTURE_2D_ARRAY, texture);
      gl.drawArrays(gl.TRIANGLES, range.first, range.count);
    }
    gl.bindVertexArray(null);
  }

  dispose(): void {
    this.gl.deleteBuffer(this.buffer);
    this.gl.deleteVertexArray(this.vao);
  }
}

export class TreeRenderer {
  private readonly gl: WebGL2RenderingContext | null;
  private readonly glCanvas: HTMLCanvasElement;
  private readonly baseCanvas: HTMLCanvasElement;
  private readonly ctx: CanvasRenderingContext2D;
  private readonly baseCtx: CanvasRenderingContext2D;
  private textures: ArtTextures | null = null;
  private program: WebGLProgram | null = null;
  private uniforms: { center: WebGLUniformLocation; scale: WebGLUniformLocation; size: WebGLUniformLocation } | null = null;
  private base: Scene | null = null;
  private lit: Scene | null = null;

  private model: TreeModel | null = null;
  private view: TreeView | null = null;
  private ranking: Ranking | null = null;
  private marks: Marks = { hover: null, focus: null, path: new Set(), search: new Set(), top: [] };
  private baseStale = true;
  private litStale = true;
  /** The base picture is drawn off screen only when the tree or the camera changes, not on hover. */
  private baseDirty = true;
  private drawnX = NaN;
  private drawnY = NaN;
  private drawnScale = NaN;

  // The tree point at the centre of the canvas, and CSS pixels per tree unit
  private centerX = 0;
  private centerY = 0;
  private scale = 0.05;
  private minScale = 0.01;
  private width = 1;
  private height = 1;

  private frame = 0;
  private glide = 0;
  private drag: { x: number; y: number; moved: boolean } | null = null;
  private hovered: number | null = null;
  /**
   * The window the canvases are in. The tree's pane can be moved to a pop-out window, and animation frames,
   * the pixel ratio and resize observers all belong to one window: those of the main window stop while it
   * is minimised and don't see what happens in another.
   */
  private home: Window & typeof globalThis;
  private observer: ResizeObserver;
  /** The pixel ratio the canvases were last sized for; 0 until they have had a size. */
  private ratio = 0;
  private fitLater: (() => void) | null = null;

  /** `base` gets the art, `overlay` (on top of it) the marks and the pointer; WebGL draws into a canvas of its own. */
  constructor(baseElement: HTMLCanvasElement, private readonly overlay: HTMLCanvasElement, private readonly loadArt: ArtLoader, private readonly callbacks: Callbacks) {
    this.ctx = overlay.getContext("2d")!;
    this.baseCanvas = baseElement;
    this.baseCtx = baseElement.getContext("2d")!;
    // Off screen: a hover redraws only the small lit scene, never the big picture the window shows.
    this.glCanvas = baseElement.ownerDocument.createElement("canvas");
    this.gl = this.glCanvas.getContext("webgl2", { alpha: true, antialias: false, depth: false, stencil: false, powerPreference: "high-performance" });
    if (this.gl) this.setUp(this.gl);
    else callbacks.onProblem("This computer's web view has no WebGL 2, which the tree's artwork needs.");
    this.glCanvas.addEventListener("webglcontextlost", this.onContextLost);
    this.glCanvas.addEventListener("webglcontextrestored", this.onContextRestored);

    this.home = overlay.ownerDocument.defaultView ?? window;
    this.observer = new this.home.ResizeObserver(() => this.resize());
    this.observer.observe(overlay);
    overlay.addEventListener("pointerdown", this.onPointerDown);
    overlay.addEventListener("pointermove", this.onPointerMove);
    overlay.addEventListener("pointerup", this.onPointerUp);
    overlay.addEventListener("pointercancel", this.onPointerUp);
    overlay.addEventListener("pointerleave", this.onPointerLeave);
    overlay.addEventListener("wheel", this.onWheel, { passive: false });
    this.resize();
  }

  /** Follows the canvases to the window they are in now. To be called when their pane has moved. */
  rehome(): void {
    const home = this.overlay.ownerDocument.defaultView ?? window;
    if (home === this.home) return;
    this.home.cancelAnimationFrame(this.frame);
    this.home.cancelAnimationFrame(this.glide);
    this.frame = this.glide = 0;
    this.observer.disconnect();
    this.home = home;
    this.observer = new home.ResizeObserver(() => this.resize());
    this.observer.observe(this.overlay);
    this.drag = null;
    this.setHovered(null);
    this.resize();
    this.invalidate();
  }

  /** The graphics card took everything back (a driver restart, a remote session, sleep): nothing of ours is left on it. */
  private readonly onContextLost = (event: Event): void => {
    // Without this the browser never gives the context back
    event.preventDefault();
    this.textures?.dispose();
    this.textures = null;
    this.program = null;
    this.uniforms = null;
    this.base = this.lit = null;
  };

  private readonly onContextRestored = (): void => {
    if (!this.gl) return;
    this.setUp(this.gl);
    this.baseStale = this.litStale = true;
    this.baseDirty = true;
    this.invalidate();
  };

  private setUp(gl: WebGL2RenderingContext): void {
    const compile = (type: number, source: string): WebGLShader => {
      const shader = gl.createShader(type)!;
      gl.shaderSource(shader, source);
      gl.compileShader(shader);
      if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(shader) ?? "shader failed to compile");
      return shader;
    };
    const program = gl.createProgram()!;
    gl.attachShader(program, compile(gl.VERTEX_SHADER, VERTEX_SHADER));
    gl.attachShader(program, compile(gl.FRAGMENT_SHADER, FRAGMENT_SHADER));
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(program) ?? "shaders failed to link");
    this.program = program;
    this.uniforms = {
      center: gl.getUniformLocation(program, "uCenter")!,
      scale: gl.getUniformLocation(program, "uScale")!,
      size: gl.getUniformLocation(program, "uSize")!,
    };
    this.base = new Scene(gl, gl.createVertexArray()!);
    this.lit = new Scene(gl, gl.createVertexArray()!);
    this.textures = new ArtTextures(gl, this.loadArt, () => {
      this.baseDirty = true;
      this.invalidate();
    }, (text) => this.callbacks.onProblem(text));
    gl.enable(gl.BLEND);
    gl.blendFuncSeparate(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
  }

  destroy(): void {
    this.observer.disconnect();
    this.home.cancelAnimationFrame(this.frame);
    this.home.cancelAnimationFrame(this.glide);
    this.glCanvas.removeEventListener("webglcontextlost", this.onContextLost);
    this.glCanvas.removeEventListener("webglcontextrestored", this.onContextRestored);
    const overlay = this.overlay;
    overlay.removeEventListener("pointerdown", this.onPointerDown);
    overlay.removeEventListener("pointermove", this.onPointerMove);
    overlay.removeEventListener("pointerup", this.onPointerUp);
    overlay.removeEventListener("pointercancel", this.onPointerUp);
    overlay.removeEventListener("pointerleave", this.onPointerLeave);
    overlay.removeEventListener("wheel", this.onWheel);
    this.textures?.dispose();
    this.base?.dispose();
    this.lit?.dispose();
    if (this.program) this.gl?.deleteProgram(this.program);
  }

  setTree(model: TreeModel | null, view: TreeView | null): void {
    this.model = model;
    this.view = view;
    this.baseStale = true;
    this.litStale = true;
    this.baseDirty = true;
    this.invalidate();
  }

  setRanking(ranking: Ranking | null): void {
    this.ranking = ranking;
    this.invalidate();
  }

  setMarks(marks: Marks): void {
    this.marks = marks;
    this.litStale = true;
    this.invalidate();
  }

  /** Shows these nodes, or the whole drawn tree, with some room around them. */
  fit(ids?: Iterable<number>, animate = false): void {
    if (!this.model || !this.view) return;
    if (this.ratio === 0) {
      // The canvases have had no size yet (the pane is behind another tab): fitted when they get one
      const kept = ids ? [...ids] : undefined;
      this.fitLater = () => this.fit(kept);
      return;
    }
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
    const include = (node: TreeNode | undefined) => {
      if (!node || !this.view!.visible.has(node.id)) return;
      minX = Math.min(minX, node.x);
      maxX = Math.max(maxX, node.x);
      minY = Math.min(minY, node.y);
      maxY = Math.max(maxY, node.y);
    };
    if (ids) for (const id of ids) include(this.model.byId.get(id));
    else for (const node of this.model.nodes) include(node);
    if (minX === Infinity) return;
    const margin = ids ? 1400 : 700;
    const scale = Math.min(this.width / (maxX - minX + margin * 2), this.height / (maxY - minY + margin * 2));
    if (!ids) this.minScale = scale * 0.7;
    this.moveTo((minX + maxX) / 2, (minY + maxY) / 2, Math.min(MAX_SCALE, Math.max(this.minScale, scale)), animate);
  }

  /** Brings a node to the middle, zooming in if it would be too small to read. */
  centerOn(id: number): void {
    const node = this.model?.byId.get(id);
    if (node) this.moveTo(node.x, node.y, Math.max(this.scale, 0.3), true);
  }

  zoomBy(factor: number): void {
    this.moveTo(this.centerX, this.centerY, Math.min(MAX_SCALE, Math.max(this.minScale, this.scale * factor)), true);
  }

  anchorOf(id: number): Anchor | null {
    const node = this.model?.byId.get(id);
    if (!node) return null;
    return { id, x: this.toScreenX(node.x), y: this.toScreenY(node.y), radius: this.radiusOf(node) };
  }

  private toScreenX(x: number): number {
    return (x - this.centerX) * this.scale + this.width / 2;
  }

  private toScreenY(y: number): number {
    return (y - this.centerY) * this.scale + this.height / 2;
  }

  /** The node's radius on screen. */
  private radiusOf(node: TreeNode): number {
    return (node.size ?? 40) * this.scale;
  }

  private moveTo(x: number, y: number, scale: number, animate: boolean): void {
    this.home.cancelAnimationFrame(this.glide);
    if (!animate) {
      this.centerX = x;
      this.centerY = y;
      this.scale = scale;
      this.invalidate();
      return;
    }
    // The node under a still pointer is no longer under it
    this.setHovered(null);
    const fromX = this.centerX, fromY = this.centerY, fromScale = this.scale;
    const started = performance.now();
    const step = (now: number) => {
      const t = Math.min(1, (now - started) / 260);
      const eased = 1 - (1 - t) ** 3;
      this.centerX = fromX + (x - fromX) * eased;
      this.centerY = fromY + (y - fromY) * eased;
      this.scale = fromScale * (scale / fromScale) ** eased;
      this.invalidate();
      if (t < 1) this.glide = this.home.requestAnimationFrame(step);
    };
    this.glide = this.home.requestAnimationFrame(step);
  }

  private resize(): void {
    const box = this.overlay.getBoundingClientRect();
    // Behind another tab the canvases have no size: the picture keeps the one it had
    if (box.width < 1 || box.height < 1) return;
    const ratio = this.home.devicePixelRatio || 1;
    // Giving a canvas a size clears it and makes the card allocate anew, so only when something changed
    if (box.width === this.width && box.height === this.height && ratio === this.ratio) return;
    this.width = box.width;
    this.height = box.height;
    this.ratio = ratio;
    for (const canvas of [this.baseCanvas, this.overlay, this.glCanvas]) {
      canvas.width = Math.round(this.width * ratio);
      canvas.height = Math.round(this.height * ratio);
    }
    this.ctx.setTransform(ratio, 0, 0, ratio, 0, 0);
    this.baseDirty = true;
    const fit = this.fitLater;
    this.fitLater = null;
    fit?.();
    // Drawn at once and not in the next frame: a cleared canvas would flicker while a border is dragged
    this.home.cancelAnimationFrame(this.frame);
    this.frame = 0;
    this.draw();
    // Once more on the next frame: WebKitGTK can drop the picture drawn synchronously in the resize callback
    // when compositing is off or GL is software, leaving the canvas blank until something else draws it.
    this.invalidate();
  }

  private invalidate(): void {
    if (this.frame) return;
    this.frame = this.home.requestAnimationFrame(() => {
      this.frame = 0;
      this.draw();
    });
  }

  // Pointer ---------------------------------------------------------------------------------------------------

  private pointerAt(event: PointerEvent | WheelEvent): [number, number] {
    const box = this.overlay.getBoundingClientRect();
    return [event.clientX - box.left, event.clientY - box.top];
  }

  private nodeAt(x: number, y: number): number | null {
    if (!this.model || !this.view) return null;
    const treeX = (x - this.width / 2) / this.scale + this.centerX;
    const treeY = (y - this.height / 2) / this.scale + this.centerY;
    // Small nodes stay easy to hit when zoomed out
    const least = 7 / this.scale;
    let best: number | null = null;
    let bestDistance = Infinity;
    for (const node of this.model.nodes) {
      if (!this.view.visible.has(node.id) || node.type === "ClassStart") continue;
      const dx = node.x - treeX, dy = node.y - treeY;
      const reach = Math.max(node.size ?? 40, least);
      const distance = dx * dx + dy * dy;
      if (distance <= reach * reach && distance < bestDistance) {
        best = node.id;
        bestDistance = distance;
      }
    }
    return best;
  }

  private setHovered(id: number | null): void {
    if (id === this.hovered) return;
    this.hovered = id;
    this.overlay.style.cursor = id === null ? "grab" : "pointer";
    this.callbacks.onHover(id === null ? null : this.anchorOf(id));
  }

  private readonly onPointerDown = (event: PointerEvent): void => {
    if (event.button !== 0) return;
    this.home.cancelAnimationFrame(this.glide);
    this.overlay.setPointerCapture(event.pointerId);
    this.drag = { x: event.clientX, y: event.clientY, moved: false };
  };

  private readonly onPointerMove = (event: PointerEvent): void => {
    // In case nobody said the pane went to another window
    if (this.overlay.ownerDocument.defaultView !== this.home) this.rehome();
    if (this.drag) {
      const dx = event.clientX - this.drag.x, dy = event.clientY - this.drag.y;
      if (!this.drag.moved && Math.hypot(dx, dy) < 4) return;
      this.drag = { x: event.clientX, y: event.clientY, moved: true };
      this.overlay.style.cursor = "grabbing";
      this.centerX -= dx / this.scale;
      this.centerY -= dy / this.scale;
      this.setHovered(null);
      this.invalidate();
      return;
    }
    const [x, y] = this.pointerAt(event);
    this.setHovered(this.nodeAt(x, y));
  };

  private readonly onPointerUp = (event: PointerEvent): void => {
    const drag = this.drag;
    this.drag = null;
    if (this.overlay.hasPointerCapture(event.pointerId)) this.overlay.releasePointerCapture(event.pointerId);
    const [x, y] = this.pointerAt(event);
    const id = this.nodeAt(x, y);
    if (drag && !drag.moved && event.type === "pointerup" && id !== null) this.callbacks.onClick(id);
    this.overlay.style.cursor = id === null ? "grab" : "pointer";
    if (drag?.moved) this.setHovered(id);
  };

  private readonly onPointerLeave = (): void => {
    if (!this.drag) this.setHovered(null);
  };

  private readonly onWheel = (event: WheelEvent): void => {
    event.preventDefault();
    this.home.cancelAnimationFrame(this.glide);
    const [x, y] = this.pointerAt(event);
    const before = this.scale;
    const scale = Math.min(MAX_SCALE, Math.max(this.minScale, before * Math.exp(-event.deltaY * 0.0015)));
    if (scale === before) return;
    // The tree point under the pointer stays under it
    const treeX = (x - this.width / 2) / before + this.centerX;
    const treeY = (y - this.height / 2) / before + this.centerY;
    this.centerX = treeX - (x - this.width / 2) / scale;
    this.centerY = treeY - (y - this.height / 2) / scale;
    this.scale = scale;
    this.setHovered(this.nodeAt(x, y));
    this.invalidate();
  };

  // The picture -----------------------------------------------------------------------------------------------

  /** An image of the tree by name: its file, layer and texture corners (1 2 3 4 clockwise from the top left). */
  private image(name: string | false | undefined): { file: string; layer: number; texture: number[] } | null {
    const entry = name ? this.model?.art.images[name] : undefined;
    if (!entry) return null;
    // Tree versions have files of the same name
    const file = `${this.model!.version}/${this.model!.art.files[entry[0] - 1]}`;
    const [u0, v0, u1, v1] = entry.length >= 6 ? entry.slice(2, 6) : [0, 0, 1, 1];
    return { file, layer: Math.max(0, entry[1] - 1), texture: [u0, v0, u1, v0, u1, v1, u0, v1] };
  }

  /** An image centred on a point, as PassiveTreeView:DrawAsset and DrawQuadAndRotate place it. */
  private sprite(pass: Batches, name: string | false | undefined, x: number, y: number, halfWidth: number, halfHeight: number, tint: Tint, angle = 0): void {
    const image = this.image(name);
    if (!image) return;
    const cos = Math.cos(angle), sin = Math.sin(angle);
    const quad: number[] = [];
    for (const [dx, dy] of [[-halfWidth, -halfHeight], [halfWidth, -halfHeight], [halfWidth, halfHeight], [-halfWidth, halfHeight]]) {
      quad.push(x + dx * cos - dy * sin, y + dx * sin + dy * cos);
    }
    pass.quad(image.file, image.layer, quad, image.texture, tint);
  }

  private connector(pass: Batches, connector: TreeModel["art"]["connectors"][number], state: number, tint: Tint): void {
    const image = this.image(connector[3][state]);
    if (!image) return;
    const quads = connector[4];
    const quad = (typeof quads[0] === "number" ? quads : quads[state]) as Quad;
    pass.quad(image.file, image.layer, quad, connector[5], tint);
  }

  /** Everything that only changes with the build: backdrop, patterns, lines, icons, frames. */
  private buildBase(model: TreeModel, view: TreeView): Batches[] {
    const backdrop = new Batches(), patterns = new Batches(), lines = new Batches(), icons = new Batches(), frames = new Batches();
    const { visible, alloc } = view;

    for (const [name, x, y, halfWidth, halfHeight, angle, brightness] of view.backdrop) {
      this.sprite(backdrop, name, x, y, halfWidth, halfHeight, [brightness, brightness, brightness, 1], angle);
    }
    for (const [x, y, name, halfWidth, halfHeight, isHalf] of model.art.groups) {
      const image = this.image(name);
      if (!image) continue;
      if (isHalf) {
        // The image is the top half; the bottom half is the same image upside down
        backdrop.quad(image.file, image.layer, [x - halfWidth, y - halfHeight * 2, x + halfWidth, y - halfHeight * 2, x + halfWidth, y, x - halfWidth, y], [0, 0, 1, 0, 1, 1, 0, 1], WHITE);
        backdrop.quad(image.file, image.layer, [x - halfWidth, y, x + halfWidth, y, x + halfWidth, y + halfHeight * 2, x - halfWidth, y + halfHeight * 2], [0, 1, 1, 1, 1, 0, 0, 0], WHITE);
      } else {
        this.sprite(backdrop, name, x, y, halfWidth, halfHeight, WHITE);
      }
    }
    const faint: Tint = [1, 1, 1, 0.15];
    for (const [x, y, name, halfWidth, halfHeight, id] of model.art.decor) {
      if (!view.locked.has(id)) this.sprite(patterns, name, x, y, halfWidth, halfHeight, faint);
    }

    for (const connector of model.art.connectors) {
      const [a, b, ascendancy] = connector;
      if (!visible.has(a) || !visible.has(b)) continue;
      const tint = ascendancy && !view.ownAscendancies.has(ascendancy) ? FADED : WHITE;
      this.connector(lines, connector, alloc.has(a) && alloc.has(b) ? ACTIVE : NORMAL, tint);
    }

    for (const node of model.nodes) {
      if (!visible.has(node.id)) continue;
      const allocated = alloc.has(node.id);
      if (node.effect && node.effectSize) this.sprite(patterns, node.effect, node.x, node.y, node.effectSize[0], node.effectSize[1], allocated ? WHITE : faint);
      if (node.icon && node.iconSize) this.sprite(icons, node.icon, node.x, node.y, node.iconSize[0], node.iconSize[1], allocated ? WHITE : HALF);
      if (node.frame && node.frameSize) {
        const dim = node.type === "AscendClassStart" && !allocated;
        this.sprite(frames, node.frame[allocated ? 0 : 2], node.x, node.y, node.frameSize[0], node.frameSize[1], dim ? HALF : WHITE);
        const jewel = view.jewels.get(node.id);
        if (jewel) this.sprite(frames, jewel, node.x, node.y, node.frameSize[0], node.frameSize[1], WHITE);
      }
    }
    return [backdrop, patterns, lines, icons, frames];
  }

  /** What the pointer lights up, drawn over the rest: the path a click would allocate, or what would go with a node. */
  private buildLit(model: TreeModel, view: TreeView): Batches[] {
    const lines = new Batches(), icons = new Batches(), frames = new Batches();
    const { visible, alloc } = view;
    const path = this.marks.path;
    const hover = this.marks.hover;
    const going = new Set<number>(hover !== null && alloc.has(hover) ? [hover, ...(view.depends.get(hover) ?? [])] : []);
    // The nodes to draw again over the lit lines. A line runs from the middle of one node to the middle of the
    // next, so each node it touches has to cover its end, as the nodes of the base layer cover the other lines.
    const again = new Set<number>(path);
    for (const id of going) if (id !== hover) again.add(id);
    if (hover !== null && !alloc.has(hover)) again.add(hover);

    if (path.size > 0 || going.size > 1) {
      for (const connector of model.art.connectors) {
        const [a, b] = connector;
        if (!visible.has(a) || !visible.has(b)) continue;
        if (going.has(a) && going.has(b)) this.connector(lines, connector, ACTIVE, RED);
        else if ((path.has(a) || path.has(b)) && (path.has(a) || alloc.has(a)) && (path.has(b) || alloc.has(b))) this.connector(lines, connector, INTERMEDIATE, WHITE);
        else continue;
        again.add(a);
        again.add(b);
      }
    }

    for (const id of again) {
      const node = model.byId.get(id);
      if (!node || !visible.has(id)) continue;
      const allocated = alloc.has(id);
      if (node.icon && node.iconSize) this.sprite(icons, node.icon, node.x, node.y, node.iconSize[0], node.iconSize[1], allocated ? WHITE : HALF);
      if (!node.frame || !node.frameSize) continue;
      // As in the base layer, unless the pointer changes how the node shows
      let state = allocated ? 0 : 2;
      let tint = node.type === "AscendClassStart" && !allocated ? HALF : WHITE;
      if (id === hover) {
        // PoB shows the node under the pointer as if it were allocated
        state = 0;
      } else if (going.has(id)) {
        tint = RED;
      } else if (path.has(id)) {
        state = 1;
        tint = WHITE;
      }
      this.sprite(frames, node.frame[state], node.x, node.y, node.frameSize[0], node.frameSize[1], tint);
      const jewel = view.jewels.get(id);
      if (jewel) this.sprite(frames, jewel, node.x, node.y, node.frameSize[0], node.frameSize[1], WHITE);
    }
    return [lines, icons, frames];
  }

  private clearGl(colour: [number, number, number], alpha: number): void {
    const gl = this.gl!;
    gl.viewport(0, 0, this.glCanvas.width, this.glCanvas.height);
    gl.clearColor(colour[0], colour[1], colour[2], alpha);
    gl.clear(gl.COLOR_BUFFER_BIT);
  }

  private drawScene(scene: Scene | null): void {
    if (!scene) return;
    const gl = this.gl!;
    gl.useProgram(this.program!);
    gl.uniform2f(this.uniforms!.center, this.centerX, this.centerY);
    gl.uniform1f(this.uniforms!.scale, this.scale);
    gl.uniform2f(this.uniforms!.size, this.width, this.height);
    gl.activeTexture(gl.TEXTURE0);
    scene.draw(this.textures!);
  }

  private draw(): void {
    if (this.centerX !== this.drawnX || this.centerY !== this.drawnY || this.scale !== this.drawnScale) {
      this.drawnX = this.centerX;
      this.drawnY = this.centerY;
      this.drawnScale = this.scale;
      this.baseDirty = true;
    }
    const gl = this.gl;
    const glReady = !!(gl && this.program && this.uniforms && this.base && this.lit && this.textures);
    if (glReady) {
      if (this.model && this.view) {
        if (this.baseStale) this.base?.set(this.buildBase(this.model, this.view));
        if (this.litStale) this.lit?.set(this.buildLit(this.model, this.view));
        this.baseStale = this.litStale = false;
      }
      if (this.baseDirty) {
        this.clearGl(BACKGROUND, 1);
        if (this.model && this.view) this.drawScene(this.base);
        this.baseCtx.drawImage(this.glCanvas, 0, 0);
        this.baseDirty = false;
      }
    } else if (this.baseDirty) {
      this.baseCtx.fillStyle = "#080c11";
      this.baseCtx.fillRect(0, 0, this.baseCanvas.width, this.baseCanvas.height);
      this.baseDirty = false;
    }
    this.drawOverlay(glReady);
  }

  // What the fork adds on top ---------------------------------------------------------------------------------

  private onScreen(node: TreeNode, margin: number): boolean {
    const x = this.toScreenX(node.x), y = this.toScreenY(node.y);
    return x > -margin && y > -margin && x < this.width + margin && y < this.height + margin;
  }

  private ringAround(node: TreeNode, gap: number, width: number, colour: string): void {
    const ctx = this.ctx;
    ctx.beginPath();
    ctx.arc(this.toScreenX(node.x), this.toScreenY(node.y), Math.max(this.radiusOf(node), 2.5) + gap + width / 2, 0, Math.PI * 2);
    ctx.lineWidth = width;
    ctx.strokeStyle = colour;
    ctx.stroke();
  }

  /** The allocated path as plain strokes of constant width. */
  private drawPath(model: TreeModel, view: TreeView, alpha: number): void {
    const ctx = this.ctx;
    ctx.beginPath();
    for (const link of model.links) {
      const from = model.byId.get(link[0]), to = model.byId.get(link[1]);
      if (!from || !to || !view.alloc.has(from.id) || !view.alloc.has(to.id)) continue;
      const x1 = this.toScreenX(from.x), y1 = this.toScreenY(from.y), x2 = this.toScreenX(to.x), y2 = this.toScreenY(to.y);
      ctx.moveTo(x1, y1);
      if (link.length === 5) {
        const cx = this.toScreenX(link[2]), cy = this.toScreenY(link[3]);
        const start = Math.atan2(y1 - cy, x1 - cx), end = Math.atan2(y2 - cy, x2 - cx);
        // The shorter way round
        const sweep = ((end - start) % (Math.PI * 2) + Math.PI * 3) % (Math.PI * 2) - Math.PI;
        ctx.arc(cx, cy, link[4] * this.scale, start, end, sweep < 0);
      } else {
        ctx.lineTo(x2, y2);
      }
    }
    ctx.globalAlpha = alpha;
    ctx.lineCap = "round";
    ctx.lineWidth = 3.5;
    ctx.strokeStyle = "rgba(5, 7, 10, 0.85)";
    ctx.stroke();
    ctx.lineWidth = 1.75;
    ctx.strokeStyle = INK.allocated;
    ctx.stroke();
    ctx.globalAlpha = 1;
  }

  private drawOverlay(glReady: boolean): void {
    const ctx = this.ctx;
    ctx.clearRect(0, 0, this.width, this.height);
    const model = this.model, view = this.view;
    if (!model || !view) return;
    if (glReady) {
      this.clearGl([0, 0, 0], 0);
      this.drawScene(this.lit);
      ctx.drawImage(this.glCanvas, 0, 0, this.width, this.height);
    }

    // Seen from far away the art of the lines is thinner than a pixel, so the build's path is drawn over it
    const far = Math.min(1, Math.max(0, (FAR_SCALE - this.scale) / (FAR_SCALE * 0.3)));
    if (far > 0) this.drawPath(model, view, far);

    // Node power: a ring in the colour of the gain; in the combined view the other side is a thinner ring outside
    const ranking = this.ranking;
    if (ranking && this.scale < DOT_SCALE) {
      // Too small for rings: one dot a node, for the side it does most for
      const dots = new Map<number, [share: number, hue: Hue]>();
      for (const [id, share] of ranking.fill) dots.set(id, [share, ranking.fillHue]);
      if (ranking.ring && ranking.ringHue) {
        for (const [id, share] of ranking.ring) if (share > (dots.get(id)?.[0] ?? 0)) dots.set(id, [share, ranking.ringHue]);
      }
      for (const [id, [share, hue]] of [...dots].sort((a, b) => a[1][0] - b[1][0])) {
        const node = model.byId.get(id);
        if (!node || share < 0.04 || !view.visible.has(id) || !this.onScreen(node, 20)) continue;
        ctx.globalAlpha = 0.5 + 0.5 * Math.sqrt(share);
        ctx.beginPath();
        ctx.arc(this.toScreenX(node.x), this.toScreenY(node.y), 1.6 + 3.2 * Math.sqrt(share), 0, Math.PI * 2);
        ctx.fillStyle = heat(hue, share);
        ctx.fill();
      }
      ctx.globalAlpha = 1;
    } else if (ranking) {
      const width = Math.min(5, Math.max(2, 34 * this.scale));
      const ranked = [...ranking.fill].sort((a, b) => a[1] - b[1]);
      for (const [id, share] of ranked) {
        const node = model.byId.get(id);
        if (!node || !view.visible.has(id) || !this.onScreen(node, 60)) continue;
        ctx.globalAlpha = 0.45 + 0.55 * Math.sqrt(share);
        this.ringAround(node, 1, width, heat(ranking.fillHue, share));
      }
      if (ranking.ring && ranking.ringHue) {
        for (const [id, share] of ranking.ring) {
          const node = model.byId.get(id);
          if (!node || !view.visible.has(id) || share < 0.08 || !this.onScreen(node, 60)) continue;
          ctx.globalAlpha = 0.45 + 0.55 * Math.sqrt(share);
          this.ringAround(node, 1 + width + 1.5, Math.max(1.5, width * 0.45), heat(ranking.ringHue, share));
        }
      }
      ctx.globalAlpha = 1;
    }

    for (const id of this.marks.search) {
      const node = model.byId.get(id);
      if (node && this.onScreen(node, 60)) this.ringAround(node, 5, 2.5, INK.search);
    }
    const focus = this.marks.focus !== null ? model.byId.get(this.marks.focus) : undefined;
    if (focus) this.ringAround(focus, 8, 2, INK.path);
    const hover = this.marks.hover !== null && this.marks.hover !== this.hovered ? model.byId.get(this.marks.hover) : undefined;
    if (hover) this.ringAround(hover, 8, 1.5, INK.path);

    this.drawRanks(model, view);
  }

  /** The best nodes carry their rank. */
  private drawRanks(model: TreeModel, view: TreeView): void {
    const ctx = this.ctx;
    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    ctx.font = `600 11px "Segoe UI", system-ui, sans-serif`;
    this.marks.top.forEach((id, index) => {
      const node = model.byId.get(id);
      if (!node || !view.visible.has(id) || !this.onScreen(node, 30)) return;
      const radius = Math.max(this.radiusOf(node), 2.5);
      const x = this.toScreenX(node.x) + radius * 0.75 + 9, y = this.toScreenY(node.y) - radius * 0.75 - 9;
      ctx.beginPath();
      ctx.arc(x, y, 8.5, 0, Math.PI * 2);
      ctx.fillStyle = "#f1e6cc";
      ctx.fill();
      ctx.lineWidth = 1.5;
      ctx.strokeStyle = "rgba(5, 7, 10, 0.9)";
      ctx.stroke();
      ctx.fillStyle = "#14110b";
      ctx.fillText(String(index + 1), x, y + 0.5);
    });
  }
}
