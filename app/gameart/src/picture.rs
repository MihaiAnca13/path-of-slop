//! Pictures as the window gets them: PNG, with the game's layered art put together first.

use crate::{Error, Result};

/// A decoded picture: `width` x `height` pixels of RGBA, row after row.
#[derive(Debug, Clone, PartialEq)]
pub struct Picture {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

impl Picture {
    /// The picture as a PNG file.
    pub fn png(&self) -> Result<Vec<u8>> {
        let mut bytes = Vec::new();
        let mut encoder = png::Encoder::new(&mut bytes, self.width, self.height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        encoder.set_compression(png::Compression::Fast);
        let mut writer = encoder.write_header().map_err(|e| Error::new(format!("can't write a PNG: {e}")))?;
        writer.write_image_data(&self.rgba).map_err(|e| Error::new(format!("can't write a PNG: {e}")))?;
        writer.finish().map_err(|e| Error::new(format!("can't write a PNG: {e}")))?;
        Ok(bytes)
    }
}

/// The class and ascendancy pictures (`Art/2DArt/BaseClassIllustrations/`) are discs 1500 pixels across, which the
/// build list shows a few dozen pixels wide: they are made smaller, so that a list of them doesn't hold 9 MB of
/// pixels for each.
const ILLUSTRATIONS: &str = "art/2dart/baseclassillustrations/";
const ILLUSTRATION_SIZE: u32 = 256;

/// The picture the window shows for the game's art at `path`: a flask's strip of layers becomes one full flask, a
/// class picture is made smaller, anything else stays as it is.
pub(crate) fn finish(path: &str, picture: Picture) -> Picture {
    let path = path.to_lowercase();
    // A flask's art is three pictures of it side by side; a flask on its own stands taller than it is wide
    if path.starts_with("art/2ditems/flasks/") && picture.width > picture.height && picture.width >= 3 {
        return full_flask(&picture);
    }
    if path.starts_with(ILLUSTRATIONS) {
        return shrink(&picture, ILLUSTRATION_SIZE);
    }
    picture
}

/// The picture at most `longest` pixels wide and high: each pixel the average of a square of the picture's, the
/// square's side the smallest whole number that makes it fit. Averaged with the colour multiplied by the alpha, so
/// that transparent pixels don't darken the edges.
fn shrink(picture: &Picture, longest: u32) -> Picture {
    let step = picture.width.max(picture.height).div_ceil(longest.max(1));
    if step <= 1 {
        return picture.clone();
    }
    let (width, height) = (picture.width.div_ceil(step), picture.height.div_ceil(step));
    let mut rgba = Vec::with_capacity(width as usize * height as usize * 4);
    for y in 0..height {
        for x in 0..width {
            let mut sum = [0.0f32; 4];
            let mut count = 0.0f32;
            for sy in y * step..((y + 1) * step).min(picture.height) {
                for sx in x * step..((x + 1) * step).min(picture.width) {
                    let at = (sy as usize * picture.width as usize + sx as usize) * 4;
                    let Some(&[r, g, b, a]) = picture.rgba.get(at..at + 4).and_then(|bytes| <&[u8; 4]>::try_from(bytes).ok()) else { continue };
                    let alpha = f32::from(a) / 255.0;
                    sum[0] += f32::from(r) * alpha;
                    sum[1] += f32::from(g) * alpha;
                    sum[2] += f32::from(b) * alpha;
                    sum[3] += alpha;
                    count += 1.0;
                }
            }
            let alpha = if count > 0.0 { sum[3] / count } else { 0.0 };
            let colour = |value: f32| if sum[3] > 0.0 { (value / sum[3]).round().clamp(0.0, 255.0) as u8 } else { 0 };
            rgba.extend_from_slice(&[colour(sum[0]), colour(sum[1]), colour(sum[2]), (alpha * 255.0).round().clamp(0.0, 255.0) as u8]);
        }
    }
    Picture { width, height, rgba }
}

/// Pixels with the colour multiplied by the alpha, as floats from 0 to 1: they blend and resample without
/// dark fringes.
type Premultiplied = Vec<[f32; 4]>;

/// One of the three layers of a flask's strip, `width` pixels wide. The strip is rarely a multiple of three wide
/// (316 for 105.33-pixel layers), so each layer is resampled from its exact third: the layers then line up.
fn strip_layer(strip: &Picture, layer: u32, width: u32) -> Premultiplied {
    let third = f64::from(strip.width) / 3.0;
    let first = (third * f64::from(layer)).floor() as i64;
    let last = ((third * f64::from(layer + 1)).ceil() as i64 - 1).min(i64::from(strip.width) - 1);
    let scale = third / f64::from(width);
    let pixel = |x: i64, y: u32| -> [f32; 4] {
        let at = (y as usize * strip.width as usize + x.clamp(first, last) as usize) * 4;
        let Some(&[r, g, b, a]) = strip.rgba.get(at..at + 4).and_then(|bytes| <&[u8; 4]>::try_from(bytes).ok()) else { return [0.0; 4] };
        let alpha = f32::from(a) / 255.0;
        [f32::from(r) / 255.0 * alpha, f32::from(g) / 255.0 * alpha, f32::from(b) / 255.0 * alpha, alpha]
    };
    let mut pixels = Vec::with_capacity(width as usize * strip.height as usize);
    for y in 0..strip.height {
        for x in 0..width {
            let source = third * f64::from(layer) + (f64::from(x) + 0.5) * scale - 0.5;
            let left = source.floor();
            let weight = (source - left) as f32;
            let (a, b) = (pixel(left as i64, y), pixel(left as i64 + 1, y));
            pixels.push([0, 1, 2, 3].map(|channel| a[channel] * (1.0 - weight) + b[channel] * weight));
        }
    }
    pixels
}

/// The strip holds the flask's front (its metal and the glass over the liquid), its inside when empty, and the
/// liquid. A full flask is the inside, the liquid over it, and the front over both, as the game shows it.
fn full_flask(strip: &Picture) -> Picture {
    let width = ((f64::from(strip.width) / 3.0).round() as u32).max(1);
    let front = strip_layer(strip, 0, width);
    let inside = strip_layer(strip, 1, width);
    let liquid = strip_layer(strip, 2, width);
    let mut rgba = Vec::with_capacity(front.len() * 4);
    for ((front, inside), liquid) in front.iter().zip(&inside).zip(&liquid) {
        let mut pixel = *inside;
        for layer in [liquid, front] {
            let cover = 1.0 - layer[3];
            pixel = [0, 1, 2, 3].map(|channel| layer[channel] + pixel[channel] * cover);
        }
        let alpha = pixel[3];
        let colour = |value: f32| if alpha > 0.0 { (value / alpha * 255.0).round().clamp(0.0, 255.0) as u8 } else { 0 };
        rgba.extend_from_slice(&[colour(pixel[0]), colour(pixel[1]), colour(pixel[2]), (alpha * 255.0).round().clamp(0.0, 255.0) as u8]);
    }
    Picture { width, height: strip.height, rgba }
}

/// Whether bytes look like a whole PNG file: its signature first and its end chunk last. A cached picture that
/// doesn't (the disk was cut off mid-write) is made again.
pub(crate) fn whole_png(bytes: &[u8]) -> bool {
    const SIGNATURE: &[u8] = b"\x89PNG\r\n\x1a\n";
    const END: &[u8] = b"IEND\xae\x42\x60\x82";
    bytes.starts_with(SIGNATURE) && bytes.ends_with(END)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writes_a_png() {
        let picture = Picture { width: 3, height: 2, rgba: (0..24).collect() };
        let bytes = picture.png().unwrap();
        assert!(whole_png(&bytes));
        assert!(!whole_png(&bytes[..bytes.len() - 1]));
        // Too few pixels for its size
        assert!(Picture { width: 3, height: 3, rgba: vec![0; 24] }.png().is_err());
    }

    fn strip(layers: [[u8; 4]; 3], layer_width: u32, height: u32) -> Picture {
        let mut rgba = Vec::new();
        for _ in 0..height {
            for layer in layers {
                for _ in 0..layer_width {
                    rgba.extend_from_slice(&layer);
                }
            }
        }
        Picture { width: layer_width * 3, height, rgba }
    }

    #[test]
    fn a_flask_is_put_together() {
        let front = [0, 0, 255, 128];
        let inside = [0, 255, 0, 255];
        let liquid = [255, 0, 0, 255];
        let picture = finish("Art/2DItems/Flasks/Basetypes/FlaskLife01.dds", strip([front, inside, liquid], 4, 8));
        assert_eq!((picture.width, picture.height), (4, 8));
        // Half-transparent blue over opaque red; the green inside is hidden by the liquid
        for pixel in picture.rgba.as_chunks::<4>().0 {
            assert_eq!(*pixel, [127, 0, 128, 255]);
        }
        // Where there's no liquid the inside shows through the front
        let picture = finish("art/2ditems/flasks/x.dds", strip([[0, 0, 0, 0], inside, [0, 0, 0, 0]], 4, 2));
        assert!(picture.rgba.as_chunks::<4>().0.iter().all(|pixel| *pixel == inside));
    }

    #[test]
    fn layers_of_a_strip_that_isnt_a_multiple_of_three() {
        // 316 wide as the game's flasks: three layers of 105.33 pixels, each a different colour
        let mut rgba = Vec::new();
        for _ in 0..2 {
            for x in 0..316u32 {
                let layer = x * 3 / 316;
                rgba.extend_from_slice(&[[0, 0, 255, 255], [0, 255, 0, 255], [255, 0, 0, 255]][layer as usize]);
            }
        }
        let picture = finish("art/2ditems/flasks/basetypes/flasklife07.dds", Picture { width: 316, height: 2, rgba });
        assert_eq!((picture.width, picture.height), (105, 2));
        // The front is opaque blue: nothing else shows anywhere
        assert!(picture.rgba.as_chunks::<4>().0.iter().all(|pixel| pixel[2] > 200 && pixel[3] == 255), "{:?}", &picture.rgba[..16]);
    }

    #[test]
    fn class_pictures_are_made_smaller() {
        // 1500 pixels as the game's: squares of 6 make 250. Left half opaque red, right half transparent
        let side = 1500u32;
        let mut rgba = Vec::with_capacity((side * side * 4) as usize);
        for _ in 0..side {
            for x in 0..side {
                rgba.extend_from_slice(if x < side / 2 { &[200, 0, 0, 255] } else { &[0, 255, 0, 0] });
            }
        }
        let picture = finish("Art/2DArt/BaseClassIllustrations/WitchBaseIllustration.dds", Picture { width: side, height: side, rgba });
        assert_eq!((picture.width, picture.height), (250, 250));
        let pixels = picture.rgba.as_chunks::<4>().0;
        assert_eq!(pixels[0], [200, 0, 0, 255]);
        assert_eq!(pixels[249][3], 0);
        // The edge square is all red: the transparent green beside it doesn't tint it
        assert_eq!(pixels[124], [200, 0, 0, 255]);
        // An odd size keeps its last row and column
        let odd = shrink(&Picture { width: 7, height: 3, rgba: vec![255; 84] }, 2);
        assert_eq!((odd.width, odd.height), (2, 1));
        assert!(odd.rgba.iter().all(|&value| value == 255));
        // A small one stays as it is
        let small = Picture { width: 60, height: 60, rgba: vec![7; 60 * 60 * 4] };
        assert_eq!(finish("art/2dart/baseclassillustrations/x.dds", small.clone()), small);
    }

    #[test]
    fn other_art_stays_as_it_is() {
        let wide = strip([[1, 2, 3, 4]; 3], 4, 2);
        assert_eq!(finish("art/2ditems/rings/ring1.dds", wide.clone()), wide);
        // A flask picture that isn't a strip
        let tall = Picture { width: 2, height: 4, rgba: vec![9; 32] };
        assert_eq!(finish("art/2ditems/flasks/x.dds", tall.clone()), tall);
    }
}
