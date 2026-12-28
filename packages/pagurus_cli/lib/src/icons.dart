import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'config.dart';

/// The app's icon as pixels, or null when it has none. [cropped]: the system
/// cuts it to a shape and wants it opaque (iOS), so the maskable one is best.
img.Image? iconImage(PagurusConfig cfg, {required bool cropped}) {
  final file = cropped ? cfg.maskableIcon ?? cfg.icon : cfg.icon ?? cfg.maskableIcon;
  if (file == null) return null;
  final decoded = img.decodePng(File(file).readAsBytesSync());
  if (decoded == null) throw ConfigError('the icon $file cannot be read as a PNG');
  final icon = decoded.convert(format: img.Format.uint8, numChannels: 4);
  if (!cropped) return icon;
  final back = img.Image(width: icon.width, height: icon.height, numChannels: 3);
  final c = int.parse((cfg.color ?? '#ffffff').substring(1), radix: 16);
  img.fill(back, color: img.ColorRgb8(c >> 16, c >> 8 & 255, c & 255));
  return img.compositeImage(back, icon);
}

Uint8List iconPng(img.Image icon, int size) => img.encodePng(img.copyResize(
      icon,
      width: size,
      height: size,
      interpolation: size < icon.width ? img.Interpolation.average : img.Interpolation.cubic,
    ));
