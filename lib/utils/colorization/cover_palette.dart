import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:venera/foundation/log.dart';

/// 从「封面/参考彩页」提取的调色板统计，用于把整部漫画的上色风格往封面靠。
///
/// 只取三个量，都是"非中性像素"上的统计：
///  - [a] / [b]：CIELAB 色度均值（去掉纸白/黑墨后的“主体色相倾向”）
///  - [sat]：平均饱和度（决定整体浓淡，避免一律重饱和或灰蒙蒙）
///  - [warmth]：a+b 的符号倾向（>0 偏暖，<0 偏冷）
///
/// 这是一个"风格先验"，不是逐像素的颜色映射：它只把模型输出的整体色偏/浓淡
/// 往封面方向拉一点，避免每部漫画都落在同一个黄/绿调上。
class CoverPalette {
  final double a;
  final double b;
  final double sat;
  final double chromaFrac;

  const CoverPalette({
    required this.a,
    required this.b,
    required this.sat,
    required this.chromaFrac,
  });

  /// 封面是否"有彩色"可用于引导。
  /// 黑白/灰阶封面（chromaFrac≈0 或 sat 很小）返回 false →
  /// 调用方不传 palette，让模型自己按画面判断各区域颜色（用户要求）。
  bool get isValid => chromaFrac > 0.05 && sat > 4.0;

  double get warmth => a + b;

  Map<String, dynamic> toJson() => {
        'a': a,
        'b': b,
        'sat': sat,
        'chromaFrac': chromaFrac,
      };

  static CoverPalette? fromJson(dynamic v) {
    if (v is Map && v['a'] is num && v['b'] is num && v['sat'] is num) {
      return CoverPalette(
        a: (v['a'] as num).toDouble(),
        b: (v['b'] as num).toDouble(),
        sat: (v['sat'] as num).toDouble(),
        chromaFrac: (v['chromaFrac'] as num?)?.toDouble() ?? 0.5,
      );
    }
    return null;
  }

  @override
  String toString() =>
      'CoverPalette(a=${a.toStringAsFixed(1)}, b=${b.toStringAsFixed(1)}, sat=${sat.toStringAsFixed(1)}, frac=${chromaFrac.toStringAsFixed(2)})';
}

/// 封面调色板提取器：解码图片字节，降采样后统计 Lab 色度分布。
class CoverPaletteExtractor {
  /// 采样上限（降采样后的长边），够代表主色且很快。
  static const int _maxSide = 128;

  /// 从图片字节提取调色板。解码失败或图片几乎无彩色时返回 null。
  static CoverPalette? fromBytes(Uint8List bytes) {
    try {
      final image = img.decodeImage(bytes);
      if (image == null || image.width < 8 || image.height < 8) {
        return null;
      }
      final scaled = image.width > _maxSide || image.height > _maxSide
          ? img.copyResize(
              image,
              width: image.width >= image.height ? _maxSide : null,
              height: image.width < image.height ? _maxSide : null,
              interpolation: img.Interpolation.average,
            )
          : image;

      var sumA = 0.0, sumB = 0.0, sumSat = 0.0, chromaCount = 0;
      var total = 0;
      final step = scaled.width * scaled.height > 8192 ? 2 : 1;
      for (var y = 0; y < scaled.height; y += step) {
        for (var x = 0; x < scaled.width; x += step) {
          final p = scaled.getPixel(x, y);
          final r = p.r / 255.0, g = p.g / 255.0, b = p.b / 255.0;
          // sRGB -> 线性
          final lr = _toLinear(r), lg = _toLinear(g), lb = _toLinear(b);
          // 线性 RGB -> XYZ(D65) -> Lab
          final xx = (0.4124564 * lr + 0.3575761 * lg + 0.1804375 * lb) / 0.95047;
          final yy = 0.2126729 * lr + 0.7151522 * lg + 0.0721750 * lb;
          final zz = (0.0193339 * lr + 0.1191920 * lg + 0.9503041 * lb) / 1.08883;
          final fx = _f(xx), fy = _f(yy), fz = _f(zz);
          final la = 500.0 * (fx - fy);
          final lb2 = 200.0 * (fy - fz);
          final chroma = math.sqrt(la * la + lb2 * lb2);
          total++;
          // 只看"有彩色"的像素（排除纸白/黑墨/灰底）
          if (chroma > 8.0) {
            chromaCount++;
            sumA += la;
            sumB += lb2;
            sumSat += chroma;
          }
        }
      }
      if (total == 0) return null;
      final frac = chromaCount / total;
      if (chromaCount == 0) {
        return CoverPalette(a: 0, b: 0, sat: 0, chromaFrac: 0);
      }
      return CoverPalette(
        a: sumA / chromaCount,
        b: sumB / chromaCount,
        sat: sumSat / chromaCount,
        chromaFrac: frac,
      );
    } catch (e) {
      Log.warning('CoverPalette', 'extract failed: $e');
      return null;
    }
  }

  static double _toLinear(double c) =>
      c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

  static double _f(double t) =>
      t > 0.008856 ? math.pow(t, 1 / 3).toDouble() : (7.787 * t + 16 / 116);
}

/// 验证/调试用：从本地文件读封面调色板。
Future<CoverPalette?> paletteFromFile(String path) async {
  try {
    final f = File(path);
    if (!await f.exists()) return null;
    return CoverPaletteExtractor.fromBytes(await f.readAsBytes());
  } catch (_) {
    return null;
  }
}
