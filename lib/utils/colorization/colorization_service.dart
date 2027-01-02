import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as path;
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/network/images.dart';

import 'colorization_processor.dart';
import 'cover_palette.dart';

/// 单本漫画的完整上色与调色参数快照（从 comicSpecificSettings 或全局设置读取）
class ColorizationParams {
  final double intensity;
  final int longSide;
  final String stylePreset;
  final String skinPreset;
  final double styleStrength;
  final double saturation;
  final double warmth;
  final double toneLift;
  final double inkMultiply;
  final String variantOverride;

  const ColorizationParams({
    this.intensity = 1.0,
    this.longSide = 512,
    this.stylePreset = 'cover',
    this.skinPreset = 'auto',
    this.styleStrength = 0.75,
    this.saturation = 0.94,
    this.warmth = 0.0,
    this.toneLift = 0.15,
    this.inkMultiply = 0.90,
    this.variantOverride = '',
  });

  /// 读取某本漫画当前生效的参数（若该书开了独立配置，自动读取单本覆盖值；否则继承全局）
  static ColorizationParams forComic(String cid, String sourceKey) {
    dynamic g(String k) => appdata.settings.getReaderSetting(cid, sourceKey, k);
    return ColorizationParams(
      intensity: (g('colorizationIntensity') as num?)?.toDouble() ?? 1.0,
      longSide: (g('colorizationLongSide') as num?)?.toInt() ?? 512,
      stylePreset: (g('colorizationStylePreset') as String?) ?? 'cover',
      skinPreset: (g('colorizationSkinPreset') as String?) ?? 'auto',
      styleStrength: (g('colorizationStyleStrength') as num?)?.toDouble() ?? 0.75,
      saturation: (g('colorizationSaturation') as num?)?.toDouble() ?? 0.94,
      warmth: (g('colorizationWarmth') as num?)?.toDouble() ?? 0.0,
      toneLift: (g('colorizationToneLift') as num?)?.toDouble() ?? 0.15,
      inkMultiply: (g('colorizationInkMultiply') as num?)?.toDouble() ?? 0.90,
      variantOverride: (g('colorizationVariantOverride') as String?) ?? '',
    );
  }

  /// 磁盘缓存指纹（任意滑块或模型/画风变更都会自然切到新缓存键，不串图）
  String get cacheFingerprint =>
      's${longSide}_${stylePreset}_${skinPreset}_st${(styleStrength * 100).round()}_sa${(saturation * 100).round()}_w${warmth.round()}_tl${(toneLift * 100).round()}_im${(inkMultiply * 100).round()}_in${(intensity * 100).round()}';
}

/// 图像上色服务（单例）
///
/// 推理通过 MethodChannel [com.github.kiastr.venera_ssr/colorize] 调用原生 Kotlin + OpenCV + ONNX Runtime。
/// v8 升级：
///  - 支持 2026 新模型 MLC-v6 (FastViT-SA36) 与 ColorUNet-Manga-61M；
///  - 封面三阶画风 DNA + 肤色三阶色卡对号入座 + 高频墨线正片叠底；
///  - 高/低优先级任务队列（当前可见页插队，竖屏后台预上色低优排队不卡屏）；
///  - 原生低分预测 LRU 缓存：单本滑块实时调色跳过 ONNX，~50ms 瞬时出图。
class ColorizationService {
  ColorizationService._internal();

  static final ColorizationService _instance = ColorizationService._internal();

  factory ColorizationService() => _instance;

  static ColorizationService get instance => _instance;

  static const MethodChannel _channel =
      MethodChannel('com.github.kiastr.venera_ssr/colorize');

  String? _cacheDir;
  String? _modelPath;

  /// single-flight：同一缓存键的并发请求共享一次推理
  final Map<String, Future<Uint8List?>> _inFlight = {};

  /// 高优/低优双并发槽：允许最多 3 个请求排队进入原生优先级队列
  static const int _maxConcurrentTasks = 3;

  /// 缓存版本号（v8：MLC-v6 / ColorUNet / 高频正片叠底 / 封面三阶画风）
  static const String _cacheVersion = 'v8';

  int _runningTasks = 0;
  final List<Function> _taskQueue = [];

  /// 每部漫画的封面三阶画风 DNA 缓存（cid@sourceKey → CoverPalette?）
  final Map<String, CoverPalette?> _coverPalettes = {};

  CoverPalette? _activePalette;

  bool get hasActivePalette => _activePalette != null;

  void setActivePalette(CoverPalette? palette) {
    _activePalette = palette;
  }

  /// 查询某部漫画内存中是否已经提取好封面画风（供阅读器调色面板实时展示状态）
  CoverPalette? getCachedPalette(String cid, String sourceKey) {
    return _coverPalettes['$cid@$sourceKey'];
  }

  /// 按漫画 id 获取（并缓存）封面三阶画风 DNA 与肤色色卡。
  Future<CoverPalette?> paletteForComic(String cid, String sourceKey) async {
    final key = '$cid@$sourceKey';
    if (_coverPalettes.containsKey(key)) return _coverPalettes[key];
    CoverPalette? p;
    try {
      final cover = await _loadCoverBytes(cid, sourceKey);
      if (cover != null) {
        p = CoverPaletteExtractor.fromBytes(cover);
        if (p != null && !p.isValid) {
          Log.info('Colorization',
              'cover of $key is monochrome (frac=${p.chromaFrac.toStringAsFixed(3)} sat=${p.sat.toStringAsFixed(1)}), skip cover style');
          p = null;
        }
      }
    } catch (e) {
      Log.warning('Colorization', 'cover palette load failed ($key): $e');
    }
    _coverPalettes[key] = p;
    return p;
  }

  /// 后台预热封面画风 DNA（进阅读器时立刻触发，避免首屏等待封面下载）
  void prefetchPalette(String cid, String sourceKey) {
    final key = '$cid@$sourceKey';
    if (_coverPalettes.containsKey(key)) return;
    paletteForComic(cid, sourceKey).then((_) {}, onError: (_) {});
  }

  Future<Uint8List?> _loadCoverBytes(String cid, String sourceKey) async {
    try {
      final type = sourceKey == 'local'
          ? ComicType.local
          : ComicType.fromKey(sourceKey);
      final history = HistoryManager().find(cid, type);
      if (history != null && history.cover.contains('/')) {
        await for (final p in ImageDownloader.loadThumbnail(
          history.cover,
          sourceKey,
          cid,
        )) {
          if (p.imageBytes != null) return p.imageBytes;
        }
      }
      if (sourceKey == 'local') {
        final local = LocalManager().find(cid, type);
        final f = local?.coverFile;
        if (f != null && await f.exists()) return f.readAsBytes();
        return null;
      }
      final src = ComicSource.find(sourceKey);
      if (src?.loadComicInfo != null) {
        final res = await src!.loadComicInfo!(cid);
        if (!res.error) {
          await for (final p in ImageDownloader.loadThumbnail(
            res.data.cover,
            sourceKey,
            cid,
          )) {
            if (p.imageBytes != null) return p.imageBytes;
          }
        }
      }
    } catch (e) {
      Log.warning('Colorization', 'loadCoverBytes failed: $e');
    }
    return null;
  }

  Future<void> init() async {
    try {
      final dir = await getTemporaryDirectory();
      _cacheDir = path.join(dir.path, 'colorization_cache');
      final cacheDirectory = Directory(_cacheDir!);
      if (!await cacheDirectory.exists()) {
        await cacheDirectory.create(recursive: true);
      }
      _modelPath = await ColorizationModelManager.ensureModelAvailable();
    } catch (e) {
      Log.error('Colorization', 'Colorization init error: $e');
    }
  }

  Future<bool> checkModelAvailable({String? variantOverride}) async {
    final resolved = await ColorizationModelManager.resolveActiveModel(
      variantOverride: variantOverride,
    );
    _modelPath = resolved?.$1;
    return _modelPath != null;
  }

  bool get isModelAvailable => _modelPath != null;

  String? _getCachePath(String key) {
    if (_cacheDir == null) return null;
    // 用确定性 63-bit FNV 散列代替易碰撞的 Dart String.hashCode，后缀改为真实的 .jpg
    var hash = 0x4bf29ce484222325;
    for (var i = 0; i < key.length; i++) {
      hash ^= key.codeUnitAt(i);
      hash = (hash * 0x100000001b3) & 0x7fffffffffffffff;
    }
    return path.join(_cacheDir!, '${hash.toRadixString(16)}.jpg');
  }

  Future<Uint8List?> _getFromCache(String key) async {
    final cachePath = _getCachePath(key);
    if (cachePath == null) return null;
    final file = File(cachePath);
    if (await file.exists()) {
      try {
        return await file.readAsBytes();
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  Future<void> _saveToCache(String key, Uint8List data) async {
    final cachePath = _getCachePath(key);
    if (cachePath == null) return;
    try {
      await File(cachePath).writeAsBytes(data);
    } catch (e) {
      Log.error('Colorization', 'Colorization cache save error: $e');
    }
  }

  Future<Uint8List?> _colorizeOnNative(
    Uint8List imageBytes,
    String modelPath,
    String type,
    ColorizationParams params, {
    CoverPalette? palette,
    required String pageKey,
    int priority = 0,
  }) async {
    try {
      final (coverStyleArr, skinCardArr) = ColorizationPresets.resolve(
        stylePresetId: params.stylePreset,
        skinPresetId: params.skinPreset,
        coverPalette: palette,
      );
      final args = <String, dynamic>{
        'imageBytes': imageBytes,
        'modelPath': modelPath,
        'type': type,
        'useNnapi': false,
        'intensity': params.intensity,
        'longSide': params.longSide,
        'saturation': params.saturation,
        'warmth': params.warmth,
        'toneLift': params.toneLift,
        'inkMultiply': params.inkMultiply,
        'styleStrength': params.styleStrength,
        'skipIfColored': true,
        'pageKey': pageKey,
        'priority': priority,
      };
      if (coverStyleArr != null) {
        args['coverStyle'] = coverStyleArr;
      }
      if (skinCardArr != null) {
        args['skinCard'] = skinCardArr;
      }
      if (palette != null && palette.isValid && params.stylePreset == 'cover') {
        args['paletteA'] = palette.a;
        args['paletteB'] = palette.b;
        args['paletteSat'] = palette.sat;
      }
      final result = await _channel.invokeMethod<Uint8List>('colorize', args);
      return result;
    } catch (e, s) {
      Log.error('Colorization', 'native colorize failed (type=$type): $e\n$s');
      return null;
    }
  }

  Future<String?> probeModel(String modelPath) async {
    try {
      final t = await _channel.invokeMethod<String>('probeModel', {
        'modelPath': modelPath,
      });
      return (t == null || t.isEmpty) ? null : t;
    } catch (e, s) {
      Log.error('Colorization', 'probeModel failed: $e\n$s');
      return null;
    }
  }

  Future<int> copyUriTo(String uri, String dest) async {
    final r = await _channel.invokeMethod<int>('copyUri', {
      'uri': uri,
      'destPath': dest,
    });
    return r ?? 0;
  }

  Future<void> resetNativeSession() async {
    try {
      await _channel.invokeMethod<void>('resetSession');
    } catch (e, s) {
      Log.error('Colorization', 'resetNativeSession failed: $e\n$s');
    }
  }

  /// 处理单页图片字节，返回上色后的 JPEG 字节（官彩页则零损原样返回原字节）
  Future<Uint8List?> processImage({
    required Uint8List imageBytes,
    required String cacheKey,
    double intensity = 1.0,
    CoverPalette? palette,
    ColorizationParams? params,
    int priority = 0,
  }) async {
    final effParams = params ?? ColorizationParams(intensity: intensity);
    final resolved = await ColorizationModelManager.resolveActiveModel(
      variantOverride: effParams.variantOverride,
    );
    if (resolved == null) {
      Log.warning('Colorization', 'Model not available, skipping colorization for $cacheKey');
      return null;
    }
    final (modelPath, modelType, variantId) = resolved;
    _modelPath = modelPath;

    final activePalette = palette ?? _activePalette;
    final palKey = (effParams.stylePreset == 'cover' &&
            activePalette != null &&
            activePalette.isValid)
        ? '_c${activePalette.fingerprint}'
        : '';

    final fullKey =
        '${_cacheVersion}_${variantId}_${modelType}_${cacheKey}_${effParams.cacheFingerprint}$palKey';

    final cached = await _getFromCache(fullKey);
    if (cached != null) {
      return cached;
    }

    final inflight = _inFlight[fullKey];
    if (inflight != null) {
      return inflight;
    }

    final future = _enqueueTask(() async {
      try {
        final result = await _colorizeOnNative(
          imageBytes,
          modelPath,
          modelType,
          effParams,
          palette: activePalette,
          pageKey: cacheKey,
          priority: priority,
        );
        if (result != null) {
          await _saveToCache(fullKey, result);
        }
        return result;
      } catch (e, s) {
        Log.error('Colorization', 'Colorization processing error: $e\n$s');
        return null;
      } finally {
        _inFlight.remove(fullKey);
      }
    }, highPriority: priority == 0);
    _inFlight[fullKey] = future;
    return future;
  }

  /// 后台低优先级预上色下一页（专治竖屏连续下拉滚动每页干等的问题）
  Future<void> prefetchComicPage({
    required String imageKey,
    required String? sourceKey,
    required String cid,
    required String eid,
  }) async {
    try {
      final sk = sourceKey ?? '';
      if (appdata.settings.getReaderSetting(cid, sk, 'enableColorization') != true) {
        return;
      }
      final params = ColorizationParams.forComic(cid, sk);
      if (!await checkModelAvailable(variantOverride: params.variantOverride)) {
        return;
      }
      final pageKey = '$imageKey@$sourceKey@$cid@$eid';
      Uint8List? rawBytes;
      if (imageKey.startsWith('file://')) {
        final f = File(imageKey.substring(7));
        if (await f.exists()) rawBytes = await f.readAsBytes();
      } else {
        await for (final p in ImageDownloader.loadComicImage(
          imageKey,
          sourceKey,
          cid,
          eid,
        )) {
          if (p.imageBytes != null) {
            rawBytes = p.imageBytes;
          }
        }
      }
      if (rawBytes == null || rawBytes.isEmpty) return;

      CoverPalette? palette = getCachedPalette(cid, sk);
      if (palette == null && params.stylePreset == 'cover') {
        palette = await paletteForComic(cid, sk);
      }

      await processImage(
        imageBytes: rawBytes,
        cacheKey: pageKey,
        params: params,
        palette: palette,
        priority: 1, // 低优先级，绝不抢占当前屏幕页
      );
    } catch (_) {
      // 后台预加载失败静默忽略
    }
  }

  Future<T?> _enqueueTask<T>(
    Future<T?> Function() task, {
    bool highPriority = true,
  }) async {
    final completer = Completer<T?>();
    void runner() async {
      _runningTasks++;
      try {
        final result = await task();
        completer.complete(result);
      } catch (e) {
        completer.completeError(e);
      } finally {
        _runningTasks--;
        _nextTask();
      }
    }

    if (highPriority) {
      // 高优任务插队到队列最前
      _taskQueue.insert(0, runner);
    } else {
      _taskQueue.add(runner);
    }
    _nextTask();
    return completer.future;
  }

  void _nextTask() {
    if (_runningTasks < _maxConcurrentTasks && _taskQueue.isNotEmpty) {
      final task = _taskQueue.removeAt(0);
      task();
    }
  }

  Future<Uint8List?> processFile({
    required String filePath,
    double intensity = 1.0,
  }) async {
    try {
      final file = File(filePath);
      if (!await file.exists()) return null;
      final imageBytes = await file.readAsBytes();
      return processImage(
        imageBytes: imageBytes,
        cacheKey: filePath,
        intensity: intensity,
      );
    } catch (e) {
      Log.error('Colorization', 'Colorization file processing error: $e');
      return null;
    }
  }

  Future<void> clearCache() async {
    if (_cacheDir == null) return;
    try {
      final dir = Directory(_cacheDir!);
      if (await dir.exists()) {
        await dir.delete(recursive: true);
        await dir.create(recursive: true);
      }
      Log.info('Colorization', 'Colorization: cache cleared');
    } catch (e) {
      Log.error('Colorization', 'Colorization cache clear error: $e');
    }
  }

  Future<int> getCacheSize() async {
    if (_cacheDir == null) return 0;
    try {
      final dir = Directory(_cacheDir!);
      if (!await dir.exists()) return 0;
      int totalSize = 0;
      await for (final entity in dir.list(recursive: true)) {
        if (entity is File) {
          totalSize += await entity.length();
        }
      }
      return totalSize;
    } catch (e) {
      return 0;
    }
  }
}
