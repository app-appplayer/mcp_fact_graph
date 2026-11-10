/// What can be read from an image's first bytes without decoding it (FR-1):
/// the format, the size, and whether it carries EXIF data.
library;

import 'dart:convert';
import 'dart:typed_data';

class ImageFacts {
  const ImageFacts(
      {required this.format, this.width, this.height, this.hasExif = false});
  final String format;
  final int? width, height;
  final bool hasExif;

  Map<String, dynamic> toJson() => {
        'format': format,
        if (width != null) 'width': width,
        if (height != null) 'height': height,
        'hasExif': hasExif,
      };
}

/// The info of an image given as base64 (or a `data:` URI), or null when it is
/// not a PNG, JPEG or GIF.
ImageFacts? imageFactsOf(String content) {
  Uint8List bytes;
  try {
    final raw = content.contains(',') && content.startsWith('data:')
        ? content.substring(content.indexOf(',') + 1)
        : content;
    bytes = base64.decode(base64.normalize(raw.trim()));
  } catch (_) {
    return null;
  }
  int be16(int i) => (bytes[i] << 8) | bytes[i + 1];
  int be32(int i) =>
      (bytes[i] << 24) |
      (bytes[i + 1] << 16) |
      (bytes[i + 2] << 8) |
      bytes[i + 3];
  if (bytes.length >= 24 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return ImageFacts(format: 'png', width: be32(16), height: be32(20));
  }
  if (bytes.length >= 10 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46) {
    return ImageFacts(
        format: 'gif',
        width: bytes[6] | (bytes[7] << 8),
        height: bytes[8] | (bytes[9] << 8));
  }
  if (bytes.length >= 4 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
    var i = 2;
    var exif = false;
    while (i + 9 < bytes.length) {
      if (bytes[i] != 0xFF) {
        i++;
        continue;
      }
      final marker = bytes[i + 1];
      if (marker == 0xE1 &&
          i + 9 < bytes.length &&
          bytes[i + 4] == 0x45 &&
          bytes[i + 5] == 0x78 &&
          bytes[i + 6] == 0x69 &&
          bytes[i + 7] == 0x66) {
        exif = true;
      }
      // Start of frame: the size follows.
      if ((marker >= 0xC0 && marker <= 0xCF) &&
          marker != 0xC4 &&
          marker != 0xC8 &&
          marker != 0xCC) {
        return ImageFacts(
            format: 'jpeg',
            height: be16(i + 5),
            width: be16(i + 7),
            hasExif: exif);
      }
      if (marker == 0xD8 ||
          (marker >= 0xD0 && marker <= 0xD7) ||
          marker == 0x01) {
        i += 2;
      } else {
        i += 2 + be16(i + 2);
      }
    }
    return ImageFacts(format: 'jpeg', hasExif: exif);
  }
  return null;
}
