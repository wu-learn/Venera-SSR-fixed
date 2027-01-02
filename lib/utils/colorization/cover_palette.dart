import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:image/image.dart' as img;
import 'package:venera/foundation/log.dart';

/// 从彩色封面提取的完整「三阶画风 DNA + 肤色三阶色卡」，用于让每本漫画自动跟随封面画风：
///  1) 整体明度分布（lP15 暗部 / lP50 灰部 / lP85 亮部）→ 决定清透水彩 vs 厚重暗调
///  2) 亮/灰/暗 三阶色相偏移与彩度（shd/mid/hi）→ 决定冷暖氛围（如冷紫暗部 vs 暖棕暗部）
///  3) 肤色三阶色卡（若封面含人物皮肤）→ 亮部/灰部/暗部三档肤色「对号入座」
///
/// 同时保留旧版简化字段（a / b / sat / chromaFrac）兼容旧 2020 模型。
class CoverPalette {
  final double a;
  final double b;
  final double sat;
  final double chromaFrac;

  // 三阶画风 DNA（13 元素）
  final double lP15;
  final double lP50;
  final double lP85;
  final double cP65;
  final double shdA, shdB, shdC;
  final double midA, midB, midC;
  final double hiA, hiB, hiC;

  // 肤色三阶色卡（9 元素，可选）
  final List<double>? skinCard;

  const CoverPalette({
    required this.a,
    required this.b,
    required this.sat,
    required this.chromaFrac,
    this.lP15 = 34.0,
    this.lP50 = 60.0,
    this.lP85 = 84.0,
    this.cP65 = 20.0,
    this.shdA = 0.0,
    this.shdB = 0.0,
    this.shdC = 14.0,
    this.midA = 0.0,
    this.midB = 0.0,
    this.midC = 18.0,
    this.hiA = 0.0,
    this.hiB = 0.0,
    this.hiC = 12.0,
    this.skinCard,
  });

  /// 封面是否"有彩色"可用于风格迁移。黑白/灰阶封面返回 false，回退默认。
  bool get isValid => chromaFrac > 0.08 && sat > 6.0;

  bool get hasSkinCard => skinCard != null && skinCard!.length == 9;

  double get warmth => a + b;

  /// 传给原生 ColorizeEngine.kt 的 13 浮点三阶画风 DNA
  List<double> toStyleArray() => [
        lP15,
        lP50,
        lP85,
        cP65,
        shdA,
        shdB,
        shdC,
        midA,
        midB,
        midC,
        hiA,
        hiB,
        hiC,
      ];

  /// 用于磁盘缓存键的稳定短指纹
  String get fingerprint =>
      '${lP50.round()}_${cP65.round()}_${midA.round()}_${midB.round()}_${hasSkinCard ? skinCard![3].round() : 0}';

  @override
  String toString() =>
      'CoverPalette(L=[${lP15.round()}/${lP50.round()}/${lP85.round()}], C=${cP65.toStringAsFixed(1)}, skin=$hasSkinCard, frac=${chromaFrac.toStringAsFixed(2)})';
}

/// 内置画风预设（与原生 13 元素三阶画风 DNA 及 9 元素肤色色卡一一对应）
class ColorizationPresets {
  /// 画风预设列表：(id, 中文名, 简介, styleArray, defaultSkinCard)
  static const List<StylePresetDef> styles = [
    StylePresetDef(
      id: 'cover',
      label: '跟随封面',
      desc: '根据当前封面自动匹配画风',
      styleArray: null,
      skinCard: null,
    ),
    StylePresetDef(
      id: 'airy',
      label: '清透',
      desc: '轻盈清透水彩感',
      styleArray: [
        48.0, 75.0, 91.0, 15.0,
        1.0, -9.0, 14.0,
        -1.5, -4.0, 15.0,
        0.5, 2.0, 10.0,
      ],
      skinCard: [
        68.0, 10.0, 6.0,
        82.0, 8.0, 9.0,
        91.0, 4.5, 6.5,
      ],
    ),
    StylePresetDef(
      id: 'pastel',
      label: '柔光',
      desc: '柔和粉彩奶油光',
      styleArray: [
        44.0, 72.0, 90.0, 18.0,
        8.0, -8.0, 17.0,
        7.0, 2.0, 18.0,
        5.0, 5.0, 13.0,
      ],
      skinCard: [
        65.0, 15.0, 8.0,
        80.0, 11.5, 10.5,
        90.0, 6.5, 7.5,
      ],
    ),
    StylePresetDef(
      id: 'original',
      label: '原彩',
      desc: '保持模型原色',
      styleArray: null,
      skinCard: null,
    ),
    StylePresetDef(
      id: 'cinema',
      label: '冷调',
      desc: '电影感冷峻阴影',
      styleArray: [
        24.0, 52.0, 82.0, 13.0,
        -2.0, -12.0, 15.0,
        -3.0, -5.0, 13.0,
        -1.0, 1.0, 9.0,
      ],
      skinCard: [
        52.0, 7.0, 7.0,
        71.0, 7.5, 11.0,
        84.0, 4.5, 9.0,
      ],
    ),
  ];

  /// 肤色三阶色卡预设（对应画师的亮部/灰部/暗部三色对号入座）
  static const List<SkinPresetDef> skins = [
    SkinPresetDef(
      id: 'auto',
      label: '自动',
      previewColors: [0xFFF7DCD0, 0xFFE9B9A6, 0xFFC58A78],
      skinCard: null,
    ),
    SkinPresetDef(
      id: 'porcelain',
      label: '白皙',
      previewColors: [0xFFFCE7E0, 0xFFF2C9BC, 0xFFCFA09A],
      skinCard: [
        68.0, 10.0, 6.0,
        82.0, 8.0, 9.0,
        91.0, 4.5, 6.5,
      ],
    ),
    SkinPresetDef(
      id: 'peach',
      label: '暖桃',
      previewColors: [0xFFFDE2D3, 0xFFF0BCA4, 0xFFC78671],
      skinCard: [
        64.0, 15.0, 10.0,
        79.0, 12.0, 13.0,
        89.0, 7.0, 9.0,
      ],
    ),
    SkinPresetDef(
      id: 'sunny',
      label: '自然',
      previewColors: [0xFFF4D2B5, 0xFFDCAA82, 0xFFB07855],
      skinCard: [
        56.0, 14.0, 16.0,
        72.0, 11.0, 18.0,
        84.0, 7.0, 14.0,
      ],
    ),
    SkinPresetDef(
      id: 'cool',
      label: '清冷',
      previewColors: [0xFFF2E2DA, 0xFFD9C0B5, 0xFFA88E87],
      skinCard: [
        56.0, 7.0, 6.0,
        75.0, 6.5, 8.5,
        87.0, 4.5, 6.5,
      ],
    ),
    SkinPresetDef(
      id: 'none',
      label: '关闭',
      previewColors: [0xFFE0E0E0, 0xFFBDBDBD, 0xFF8A8A8A],
      skinCard: null,
    ),
  ];

  static StylePresetDef styleById(String id) =>
      styles.firstWhere((s) => s.id == id, orElse: () => styles.first);

  static SkinPresetDef skinById(String id) =>
      skins.firstWhere((s) => s.id == id, orElse: () => skins.first);

  /// 根据当前「画风预设 + 肤色色卡预设 + 封面提取结果」解析最终传给原生的 (coverStyle, skinCard)
  static (List<double>?, List<double>?) resolve({
    required String stylePresetId,
    required String skinPresetId,
    CoverPalette? coverPalette,
  }) {
    List<double>? styleArr;
    List<double>? styleSkin;

    if (stylePresetId == 'original') {
      styleArr = null;
      styleSkin = null;
    } else if (stylePresetId == 'cover') {
      if (coverPalette != null && coverPalette.isValid) {
        styleArr = coverPalette.toStyleArray();
        styleSkin = coverPalette.skinCard;
      } else {
        // 黑白封面或暂未拿到封面时，不强行偏色，保持自然柔和
        styleArr = null;
        styleSkin = null;
      }
    } else {
      final preset = styleById(stylePresetId);
      styleArr = preset.styleArray;
      styleSkin = preset.skinCard;
    }

    List<double>? finalSkin;
    if (skinPresetId == 'none') {
      finalSkin = null;
    } else if (skinPresetId == 'auto') {
      finalSkin = styleSkin ?? (coverPalette?.isValid == true ? coverPalette!.skinCard : null);
    } else {
      finalSkin = skinById(skinPresetId).skinCard;
    }
    return (styleArr, finalSkin);
  }
}

class StylePresetDef {
  final String id;
  final String label;
  final String desc;
  final List<double>? styleArray;
  final List<double>? skinCard;

  const StylePresetDef({
    required this.id,
    required this.label,
    required this.desc,
    required this.styleArray,
    required this.skinCard,
  });
}

class SkinPresetDef {
  final String id;
  final String label;
  /// 3 个预览色块 ARGB（亮/灰/暗）
  final List<int> previewColors;
  final List<double>? skinCard;

  const SkinPresetDef({
    required this.id,
    required this.label,
    required this.previewColors,
    required this.skinCard,
  });
}

/// 封面三阶画风与肤色色卡提取器：降采样到 160px 后在 CIELAB 统计三阶分布（后台 Isolate 异步执行，不卡 UI）。
class CoverPaletteExtractor {
  static const int _maxSide = 160;

  /// 在独立后台 Isolate 中解码封面并提取三阶画风 DNA（彻底消除进入阅读器时的 150~450ms 主线程卡顿）。
  static Future<CoverPalette?> fromBytesAsync(Uint8List bytes) {
    return compute(_extractPaletteInIsolate, bytes);
  }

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

      final vL = <double>[];
      final vA = <double>[];
      final vB = <double>[];
      final vC = <double>[];
      final shdA = <double>[], shdB = <double>[], shdC = <double>[];
      final midA = <double>[], midB = <double>[], midC = <double>[];
      final hiA = <double>[], hiB = <double>[], hiC = <double>[];
      final skinL = <double>[], skinA = <double>[], skinB = <double>[];

      var sumA = 0.0, sumB = 0.0, sumSat = 0.0;
      var chromaCount = 0;
      var validTotal = 0;

      final step = scaled.width * scaled.height > 16384 ? 2 : 1;
      for (var y = 0; y < scaled.height; y += step) {
        for (var x = 0; x < scaled.width; x += step) {
          final p = scaled.getPixel(x, y);
          final r = p.r / 255.0, g = p.g / 255.0, b = p.b / 255.0;
          final lr = _toLinear(r), lg = _toLinear(g), lb = _toLinear(b);
          final xx = (0.4124564 * lr + 0.3575761 * lg + 0.1804375 * lb) / 0.95047;
          final yy = 0.2126729 * lr + 0.7151522 * lg + 0.0721750 * lb;
          final zz = (0.0193339 * lr + 0.1191920 * lg + 0.9503041 * lb) / 1.08883;
          final fx = _f(xx), fy = _f(yy), fz = _f(zz);
          final lVal = 116.0 * fy - 16.0;
          final aVal = 500.0 * (fx - fy);
          final bVal = 200.0 * (fy - fz);
          final chroma = math.sqrt(aVal * aVal + bVal * bVal);

          // 排除纯白纸边与纯黑字/线
          if ((lVal > 96.0 && chroma < 5.0) || lVal < 8.0) continue;
          validTotal++;
          vL.add(lVal);
          vA.add(aVal);
          vB.add(bVal);
          vC.add(chroma);

          if (chroma > 10.0) {
            chromaCount++;
            sumA += aVal;
            sumB += bVal;
            sumSat += chroma;
          }

          if (lVal < 42.0) {
            shdA.add(aVal); shdB.add(bVal); shdC.add(chroma);
          } else if (lVal < 72.0) {
            midA.add(aVal); midB.add(bVal); midC.add(chroma);
          } else {
            hiA.add(aVal); hiB.add(bVal); hiC.add(chroma);
          }

          // 自动抓取封面里的皮肤像素，用于提取亮/灰/暗三阶肤色色卡
          if (aVal > 1.5 && bVal > 3.0 && lVal > 38.0 && lVal < 95.0 && chroma >= 5.0 && chroma <= 42.0) {
            final hue = math.atan2(bVal, aVal) * 57.2957795;
            if (hue >= 15.0 && hue <= 72.0) {
              skinL.add(lVal);
              skinA.add(aVal);
              skinB.add(bVal);
            }
          }
        }
      }

      if (validTotal < 120) return null;
      final frac = chromaCount / validTotal;
      if (chromaCount == 0) {
        return const CoverPalette(a: 0, b: 0, sat: 0, chromaFrac: 0);
      }

      final vLSorted = List<double>.from(vL)..sort();
      final vCSorted = List<double>.from(vC)..sort();
      final lP15 = _pct(vLSorted, 0.15);
      final lP50 = _pct(vLSorted, 0.50);
      final lP85 = _pct(vLSorted, 0.85);
      final cP65 = _pct(vCSorted, 0.65);

      final allMedA = _median(vA, 0.0);
      final allMedB = _median(vB, 0.0);

      (double, double, double) zoneStats(List<double> za, List<double> zb, List<double> zc) {
        if (za.length < 25) return (allMedA, allMedB, cP65);
        final zcS = List<double>.from(zc)..sort();
        return (_median(za, allMedA), _median(zb, allMedB), _pct(zcS, 0.65));
      }

      final (sA, sB, sC) = zoneStats(shdA, shdB, shdC);
      final (mA, mB, mC) = zoneStats(midA, midB, midC);
      final (hA, hB, hC) = zoneStats(hiA, hiB, hiC);

      List<double>? skinCard;
      if (skinL.length >= 45) {
        final sLSorted = List<double>.from(skinL)..sort();
        final p20 = _pct(sLSorted, 0.20);
        final p85 = _pct(sLSorted, 0.85);
        final medL = _median(skinL, 78.0);
        final medA = _median(skinA, 9.0);
        final medB = _median(skinB, 11.0);

        (double, double, double) skinZone(bool Function(double l) test) {
          final zl = <double>[], za = <double>[], zb = <double>[];
          for (var i = 0; i < skinL.length; i++) {
            if (test(skinL[i])) {
              zl.add(skinL[i]); za.add(skinA[i]); zb.add(skinB[i]);
            }
          }
          if (zl.length < 8) return (medL, medA, medB);
          return (_median(zl, medL), _median(za, medA), _median(zb, medB));
        }

        final (skSL, skSA, skSB) = skinZone((l) => l <= p20 + 6.0);
        final (skML, skMA, skMB) = skinZone((l) => l > p20 && l < p85);
        final (skHL, skHA, skHB) = skinZone((l) => l >= p85 - 6.0);
        skinCard = [skSL, skSA, skSB, skML, skMA, skMB, skHL, skHA, skHB];
      }

      return CoverPalette(
        a: sumA / chromaCount,
        b: sumB / chromaCount,
        sat: sumSat / chromaCount,
        chromaFrac: frac,
        lP15: lP15,
        lP50: lP50,
        lP85: lP85,
        cP65: cP65,
        shdA: sA,
        shdB: sB,
        shdC: sC,
        midA: mA,
        midB: mB,
        midC: mC,
        hiA: hA,
        hiB: hB,
        hiC: hC,
        skinCard: skinCard,
      );
    } catch (e) {
      Log.warning('CoverPalette', 'extract failed: $e');
      return null;
    }
  }

  static double _pct(List<double> sorted, double q) {
    if (sorted.isEmpty) return 0.0;
    final idx = (q * (sorted.length - 1)).round().clamp(0, sorted.length - 1);
    return sorted[idx];
  }

  static double _median(List<double> vals, double fallback) {
    if (vals.isEmpty) return fallback;
    final s = List<double>.from(vals)..sort();
    return s[s.length ~/ 2];
  }

  static double _toLinear(double c) =>
      c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

  static double _f(double t) =>
      t > 0.008856 ? math.pow(t, 1 / 3).toDouble() : (7.787 * t + 16 / 116);
}

/// 后台 Isolate 顶层入口（供 `compute` 调用，不占用 UI 线程）
CoverPalette? _extractPaletteInIsolate(Uint8List bytes) =>
    CoverPaletteExtractor.fromBytes(bytes);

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
