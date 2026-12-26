use std::io::Cursor;

use anyhow::{Context, Result, bail};
use base64::prelude::*;
use image::codecs::jpeg::JpegEncoder;
use image::imageops::{self, FilterType};
use image::{DynamicImage, ImageDecoder, ImageFormat, ImageReader, Rgba, RgbaImage};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

#[derive(Debug, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", default)]
pub struct Limits {
    max_width: u32,
    max_height: u32,
    max_bytes: usize,
    jpeg_quality: u8,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            max_width: 2000,
            max_height: 2000,
            max_bytes: 9 * 1024 * 1024 / 2,
            jpeg_quality: 80,
        }
    }
}

impl Limits {
    pub fn of(model: &Value) -> Result<Self> {
        if let Some(input) = model["input"].as_array()
            && !input.contains(&json!("image"))
        {
            bail!(
                "{} does not take images",
                model["id"].as_str().unwrap_or("the model")
            );
        }
        let resize = model["inputLimits"]["images"]["resize"].clone();
        Ok(serde_json::from_value::<Option<Self>>(resize)
            .context("reading the model's image limits")?
            .unwrap_or_default())
    }
}

pub fn fit(image: &str, limits: &Limits) -> Result<Value> {
    let data = BASE64_STANDARD
        .decode(image)
        .context("an image is not base64")?;
    let reader = ImageReader::new(Cursor::new(&data)).with_guessed_format()?;
    let mime = match reader.format() {
        Some(ImageFormat::Png) => "image/png",
        Some(ImageFormat::Jpeg) => "image/jpeg",
        _ => bail!("an image must be JPEG or PNG"),
    };
    let mut decoder = reader.into_decoder().context("reading an image")?;
    let (width, height) = decoder.dimensions();
    if width <= limits.max_width && height <= limits.max_height && image.len() <= limits.max_bytes {
        return Ok(content(mime, image.into()));
    }
    let orientation = decoder.orientation()?;
    let mut picture = DynamicImage::from_decoder(decoder).context("reading an image")?;
    picture.apply_orientation(orientation);
    if picture.color().has_alpha() {
        let pixels = picture.into_rgba8();
        let mut canvas = RgbaImage::from_pixel(pixels.width(), pixels.height(), Rgba([255; 4]));
        imageops::overlay(&mut canvas, &pixels, 0, 0);
        picture = DynamicImage::from(canvas).into_rgb8().into();
    }
    let mut bounds = (
        picture.width().min(limits.max_width),
        picture.height().min(limits.max_height),
    );
    loop {
        let resized = picture.resize(bounds.0, bounds.1, FilterType::Lanczos3);
        let mut jpeg = Vec::new();
        JpegEncoder::new_with_quality(&mut jpeg, limits.jpeg_quality)
            .encode_image(&resized.into_rgb8())?;
        let encoded = BASE64_STANDARD.encode(jpeg);
        if encoded.len() <= limits.max_bytes {
            return Ok(content("image/jpeg", encoded));
        }
        if bounds == (1, 1) {
            bail!("an image does not fit in {} bytes", limits.max_bytes);
        }
        bounds = ((bounds.0 * 3 / 4).max(1), (bounds.1 * 3 / 4).max(1));
    }
}

fn content(mime: &str, data: String) -> Value {
    json!({"type": "image", "data": data, "mimeType": mime})
}

pub fn refer(value: &mut Value) {
    match value {
        Value::Object(block) if let Some(data) = data(block) => {
            let reference = reference(data);
            block.remove("data");
            block.insert("image".into(), reference.into());
        }
        Value::Object(map) => map.values_mut().for_each(refer),
        Value::Array(items) => items.iter_mut().for_each(refer),
        _ => {}
    }
}

pub fn pick(value: &Value, wanted: &[String]) -> Map<String, Value> {
    let mut found = Map::new();
    gather(value, wanted, &mut found);
    found
}

fn gather(value: &Value, wanted: &[String], found: &mut Map<String, Value>) {
    match value {
        Value::Object(block) if let Some(data) = data(block) => {
            let reference = reference(data);
            if wanted.contains(&reference) {
                found.insert(
                    reference,
                    json!({"data": data, "mimeType": block.get("mimeType")}),
                );
            }
        }
        Value::Object(map) => map.values().for_each(|value| gather(value, wanted, found)),
        Value::Array(items) => items.iter().for_each(|value| gather(value, wanted, found)),
        _ => {}
    }
}

fn data(block: &Map<String, Value>) -> Option<&str> {
    if block.get("type")? != "image" {
        return None;
    }
    block.get("data")?.as_str()
}

pub fn reference(data: &str) -> String {
    BASE64_URL_SAFE_NO_PAD.encode(Sha256::digest(data))
}

#[cfg(test)]
pub(crate) mod tests {
    use image::{GenericImageView, ImageEncoder, Rgb, RgbImage};

    use super::*;

    const EXIF_ROTATED_CLOCKWISE: &[u8] =
        b"MM\0\x2a\0\0\0\x08\0\x01\x01\x12\0\x03\0\0\0\x01\0\x06\0\0\0\0\0\0";

    pub fn png(width: u32, height: u32) -> String {
        let mut png = Vec::new();
        DynamicImage::new_rgb8(width, height)
            .write_to(&mut Cursor::new(&mut png), ImageFormat::Png)
            .unwrap();
        BASE64_STANDARD.encode(png)
    }

    fn noise(width: u32, height: u32) -> String {
        let picture = RgbImage::from_fn(width, height, |x, y| {
            let n = x.wrapping_mul(2_654_435_761) ^ y.wrapping_mul(40_503);
            Rgb([n as u8, (n >> 8) as u8, (n >> 16) as u8])
        });
        let mut png = Vec::new();
        picture
            .write_to(&mut Cursor::new(&mut png), ImageFormat::Png)
            .unwrap();
        BASE64_STANDARD.encode(png)
    }

    fn decoded(content: &Value) -> DynamicImage {
        let data = BASE64_STANDARD
            .decode(content["data"].as_str().unwrap())
            .unwrap();
        image::load_from_memory(&data).unwrap()
    }

    #[test]
    fn an_image_within_the_limits_reaches_pi_unchanged() {
        let image = png(40, 20);

        let content = fit(&image, &Limits::default()).unwrap();

        assert_eq!(
            content,
            json!({"type": "image", "data": image, "mimeType": "image/png"})
        );
    }

    #[test]
    fn a_large_image_shrinks_to_the_models_dimensions() {
        let content = fit(&png(3000, 1500), &Limits::default()).unwrap();

        assert_eq!(content["mimeType"], "image/jpeg");
        assert_eq!(decoded(&content).dimensions(), (2000, 1000));
    }

    #[test]
    fn an_image_over_the_byte_limit_shrinks_until_it_fits() {
        let limits = Limits {
            max_bytes: 40_000,
            ..Limits::default()
        };

        let content = fit(&noise(800, 800), &limits).unwrap();

        assert!(content["data"].as_str().unwrap().len() <= 40_000);
        assert!(decoded(&content).width() < 800);
    }

    #[test]
    fn a_photo_is_turned_upright_by_its_exif_orientation_when_resized() {
        let mut jpeg = Vec::new();
        let mut encoder = JpegEncoder::new(&mut jpeg);
        encoder
            .set_exif_metadata(EXIF_ROTATED_CLOCKWISE.to_vec())
            .unwrap();
        encoder
            .write_image(
                DynamicImage::new_rgb8(3000, 1000).as_bytes(),
                3000,
                1000,
                image::ExtendedColorType::Rgb8,
            )
            .unwrap();

        let content = fit(&BASE64_STANDARD.encode(jpeg), &Limits::default()).unwrap();

        assert_eq!(decoded(&content).dimensions(), (667, 2000));
    }

    #[test]
    fn a_transparent_image_is_laid_on_white_when_resized() {
        let picture = RgbaImage::from_fn(40, 20, |x, _| {
            if x < 20 {
                Rgba([0, 0, 0, 0])
            } else {
                Rgba([0, 0, 255, 255])
            }
        });
        let mut png = Vec::new();
        picture
            .write_to(&mut Cursor::new(&mut png), ImageFormat::Png)
            .unwrap();
        let limits = Limits {
            max_width: 20,
            ..Limits::default()
        };

        let resized = decoded(&fit(&BASE64_STANDARD.encode(png), &limits).unwrap()).to_rgb8();

        let white = resized.get_pixel(2, 5).0;
        assert!(white.iter().all(|&channel| channel > 240), "{white:?}");
        let blue = resized.get_pixel(17, 5).0;
        assert!(blue[0] < 30 && blue[1] < 30 && blue[2] > 220, "{blue:?}");
    }

    #[test]
    fn an_image_that_is_not_jpeg_or_png_is_refused() {
        let error = fit(&BASE64_STANDARD.encode(b"GIF89a"), &Limits::default()).unwrap_err();

        assert_eq!(error.to_string(), "an image must be JPEG or PNG");
    }

    #[test]
    fn an_image_that_is_not_base64_is_refused() {
        let error = fit("not base64!", &Limits::default()).unwrap_err();

        assert_eq!(error.to_string(), "an image is not base64");
    }

    #[test]
    fn an_image_that_cannot_shrink_into_the_byte_limit_is_refused() {
        let limits = Limits {
            max_bytes: 10,
            ..Limits::default()
        };

        let error = fit(&png(40, 20), &limits).unwrap_err();

        assert_eq!(error.to_string(), "an image does not fit in 10 bytes");
    }

    #[test]
    fn limits_come_from_the_model_with_defaults_for_what_it_leaves_out() {
        let model = json!({
            "id": "vision",
            "input": ["text", "image"],
            "inputLimits": {"images": {"resize": {"maxWidth": 1568, "maxBytes": 524288}}},
        });

        assert_eq!(
            Limits::of(&model).unwrap(),
            Limits {
                max_width: 1568,
                max_bytes: 524_288,
                ..Limits::default()
            }
        );
    }

    #[test]
    fn a_model_without_limits_gets_the_defaults() {
        let model = json!({"id": "vision", "input": ["text", "image"]});

        assert_eq!(Limits::of(&model).unwrap(), Limits::default());
    }

    #[test]
    fn images_anywhere_in_a_record_are_replaced_by_their_reference() {
        let image = png(40, 20);
        let mut record = json!({"type": "message_end", "message": {"role": "user", "content": [
            {"type": "text", "text": "look"},
            {"type": "image", "data": image, "mimeType": "image/png"},
        ]}});

        refer(&mut record);

        assert_eq!(
            record,
            json!({"type": "message_end", "message": {"role": "user", "content": [
                {"type": "text", "text": "look"},
                {"type": "image", "image": reference(&image), "mimeType": "image/png"},
            ]}})
        );
    }

    #[test]
    fn the_wanted_images_are_picked_by_their_reference() {
        let (first, second) = (png(40, 20), png(20, 40));
        let messages = json!([
            {"role": "user", "content": [{"type": "image", "data": first, "mimeType": "image/png"}]},
            {"role": "toolResult", "content": [{"type": "image", "data": second, "mimeType": "image/jpeg"}]},
        ]);
        let found = pick(&messages, &[reference(&second), "unknown".into()]);

        assert_eq!(
            Value::Object(found),
            json!({reference(&second): {"data": second, "mimeType": "image/jpeg"}})
        );
    }

    #[test]
    fn a_model_without_image_input_refuses_images() {
        let error = Limits::of(&json!({"id": "words", "input": ["text"]})).unwrap_err();

        assert_eq!(error.to_string(), "words does not take images");
    }
}
