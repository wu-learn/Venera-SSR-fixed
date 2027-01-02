import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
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
  final bool enableSam;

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
    this.enableSam = true,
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
      enableSam: g('colorizationEnableSam') != false,
    );
  }

  /// 磁盘缓存指纹（任意滑块或模型/画风/语义模式变更都会自然切到新缓存键，不串图）
  String get cacheFingerprint =>
      's${longSide}_${stylePreset}_${skinPreset}_st${(styleStrength * 100).round()}_sa${(saturation * 100).round()}_w${warmth.round()}_tl${(toneLift * 100).round()}_im${(inkMultiply * 100).round()}_in${(intensity * 100).round()}_${enableSam ? 'sam1' : 'sam0'}';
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

  /// 单调递增调色/模型版本号：每次调色滑块或切换模型递增，通知阅读器强制重载当前页
  final ValueNotifier<int> revisionNotifier = ValueNotifier<int>(0);

  /// 单页漏色自动补色通知器（格式："$baseCacheKey#$rev"）：仅刷新补色完成的那一页，零闪烁
  final ValueNotifier<String> pageHealedNotifier = ValueNotifier<String>('');

  final Map<String, int> _pageHealRevisions = {};

  /// 记录因快速滑动淘汰或偶发异常而暂时显示为黑白原图的页面，空闲或滑近时自动补色自愈
  final Map<String, _PendingHealTarget> _pendingHeals = {};
  Timer? _autoHealTimer;

  int healRevisionFor(String baseCacheKey) =>
      _pageHealRevisions[baseCacheKey] ?? 0;

  int get revision => revisionNotifier.value;

  void bumpRevision() {
    _pendingHeals.clear();
    revisionNotifier.value = revisionNotifier.value + 1;
  }

  /// 登记一页暂时回退成黑白原图的页面，队列空闲或滑回附近时自动补色并无闪烁替换
  void registerUncoloredFallback({
    required String baseCacheKey,
    required String imageKey,
    required String? sourceKey,
    required String cid,
    required String eid,
    required int pageIndex,
  }) {
    final existing = _pendingHeals[baseCacheKey];
    if (existing != null) {
      if (existing.attempts >= 5) return;
      _scheduleAutoHeal(delayMs: 320);
      return;
    }
    _pendingHeals[baseCacheKey] = _PendingHealTarget(
      baseCacheKey: baseCacheKey,
      imageKey: imageKey,
      sourceKey: sourceKey,
      cid: cid,
      eid: eid,
      pageIndex: pageIndex,
      readingKey: '$cid@$eid',
    );
    _scheduleAutoHeal(delayMs: 280);
  }

  void _notifyPageHealed(String baseCacheKey) {
    final nextRev = (_pageHealRevisions[baseCacheKey] ?? 0) + 1;
    _pageHealRevisions[baseCacheKey] = nextRev;
    pageHealedNotifier.value = '$baseCacheKey#$nextRev';
  }

  void _scheduleAutoHeal({int delayMs = 260}) {
    if (_pendingHeals.isEmpty) return;
    _autoHealTimer?.cancel();
    _autoHealTimer = Timer(Duration(milliseconds: delayMs), () {
      _runNextAutoHeal();
    });
  }

  void _runNextAutoHeal() {
    if (_pendingHeals.isEmpty) return;
    if (_runningTasks >= _maxConcurrentTasks || _queue.isNotEmpty) {
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    _PendingHealTarget? best;
    int bestScore = 1 << 30;

    final expiredKeys = <String>[];
    for (final entry in _pendingHeals.entries) {
      final t = entry.value;
      if (_currentReadingKey.isNotEmpty && t.readingKey != _currentReadingKey) {
        expiredKeys.add(entry.key);
        continue;
      }
      if (t.attempts >= 5) {
        expiredKeys.add(entry.key);
        continue;
      }
      if (t.inProgress) continue;
      if (now - t.lastAttemptMs < 1100) continue;

      final delta = t.pageIndex - _currentPage;
      // 优先补当前正在看的页与紧邻前后 3 页（保证肉眼所见绝无黑白夹杂）
      final dist = delta.abs();
      if (dist > 8) continue;
      final score = delta >= 0 ? delta * 2 : dist * 2 + 1;
      if (score < bestScore) {
        bestScore = score;
        best = t;
      }
    }
    for (final k in expiredKeys) {
      _pendingHeals.remove(k);
    }
    if (best == null) {
      // 仍有在冷却中的待补页，稍后再试一次
      if (_pendingHeals.values.any((t) =>
          !t.inProgress &&
          t.attempts < 5 &&
          t.readingKey == _currentReadingKey &&
          (t.pageIndex - _currentPage).abs() <= 8)) {
        _scheduleAutoHeal(delayMs: 1200);
      }
      return;
    }

    final target = best;
    target.inProgress = true;
    target.lastAttemptMs = now;
    unawaited(_executeAutoHeal(target));
  }

  Future<void> _executeAutoHeal(_PendingHealTarget target) async {
    try {
      final isNear = (target.pageIndex - _currentPage).abs() <= 2;
      if (!isNear && _queue.where((q) => q.priority == 0).length >= 3) {
        // 仅因当前屏繁忙暂缓补色：不消耗重试配额，稍后自动再补
        return;
      }
      target.attempts++;
      final ok = await prefetchComicPage(
        imageKey: target.imageKey,
        sourceKey: target.sourceKey,
        cid: target.cid,
        eid: target.eid,
        pageIndex: target.pageIndex,
        forcePriority: isNear ? 0 : 1,
      );
      if (ok) {
        _pendingHeals.remove(target.baseCacheKey);
        _notifyPageHealed(target.baseCacheKey);
      }
    } finally {
      target.inProgress = false;
      if (_pendingHeals.isNotEmpty) {
        _scheduleAutoHeal(delayMs: 260);
      }
    }
  }

  /// 严格单并发进入原生 ORT，彻底避免多张大图 ByteArray 同时压垮内存
  static const int _maxConcurrentTasks = 1;

  /// 有界排队上限：最多缓存 12 个压缩 JPEG 排队任务（< 2MB 内存，避免竖屏预挂载 7-8 页时被误淘汰导致黑白漏页）
  static const int _maxQueuedTasks = 12;

  /// 当前阅读锚点（用于按阅读顺序 anchor → anchor+1 → anchor+2 严格排优先级）
  String _currentReadingKey = '';
  int _currentPage = 1;

  /// 缓存版本号（v12：对齐 MLC-v6 512×512 训练原尺寸 + SAM 2.1 29MB 语义分割增强 + 彻底防漏色）
  static const String _cacheVersion = 'v12';

  int _runningTasks = 0;
  final List<_QueuedColorTask> _queue = [];

  /// 更新当前阅读位置（切章/翻页/滚动时调用），立刻重排队列为严格顺序 anchor → anchor+1 → anchor+2
  void updateReadingPosition(String readingKey, int page) {
    final normalizedPage = page < 1 ? 1 : page;
    if (_currentReadingKey.isNotEmpty && _currentReadingKey != readingKey) {
      // 切换漫画或章节：立刻丢弃旧章节尚未执行的任务与旧章节补色记录
      for (int i = _queue.length - 1; i >= 0; i--) {
        if (_queue[i].readingKey != readingKey) {
          _queue.removeAt(i).drop();
        }
      }
      _pendingHeals.removeWhere((_, v) => v.readingKey != readingKey);
    }
    _currentReadingKey = readingKey;
    _currentPage = normalizedPage;
    // 滑回曾经漏色的页面附近时自动清零重试计数，确保肉眼回到该页必补成彩色
    for (final t in _pendingHeals.values) {
      if (t.readingKey == readingKey &&
          (t.pageIndex - normalizedPage).abs() <= 2 &&
          !t.inProgress) {
        t.attempts = 0;
      }
    }
    _sortQueue();
    if (_pendingHeals.isNotEmpty) {
      _scheduleAutoHeal(delayMs: 220);
    }
  }

  /// 取消所有尚未执行的后台低优先级预上色任务（滑动/调色/切章时调用，释放内存）
  void cancelLowPriorityPrefetches() {
    for (int i = _queue.length - 1; i >= 0; i--) {
      if (_queue[i].priority > 0) {
        _queue.removeAt(i).drop();
      }
    }
  }

  int _rankTuple(_QueuedColorTask t) {
    // 严格按阅读顺序打分（分越低越先执行）：
    //  0..99999       : 当前页及后续页（anchor, anchor+1, anchor+2...），严格递增不跳页！
    //                   同页内可见页(priority=0) 优先于后台预上色(priority=1)。
    //  100000..199999 : 紧邻上一页（anchor-1）及更早页（离 anchor 越近越靠前）。
    //  200000+        : 无页码信息或其它章节。
    if (t.pageIndex <= 0) return 200000 + t.priority * 1000;
    if (_currentReadingKey.isNotEmpty &&
        t.readingKey.isNotEmpty &&
        t.readingKey != _currentReadingKey) {
      return 300000 + t.pageIndex;
    }
    final delta = t.pageIndex - _currentPage;
    if (delta >= 0) {
      return delta * 4 + (t.priority > 0 ? 1 : 0);
    } else {
      return 100000 + (-delta) * 4 + (t.priority > 0 ? 1 : 0);
    }
  }

  void _sortQueue() {
    if (_queue.length <= 1) return;
    _queue.sort((a, b) {
      final c = _rankTuple(a).compareTo(_rankTuple(b));
      if (c != 0) return c;
      return a.seq.compareTo(b.seq);
    });
  }

  int _taskSeq = 0;

  /// 每部漫画的封面三阶画风 DNA 缓存（cid@sourceKey → CoverPalette?）
  final Map<String, CoverPalette?> _coverPalettes = {};

  /// single-flight：防止进阅读器首屏多页同时触发 3~4 次重复封面下载与重复解码
  final Map<String, Future<CoverPalette?>> _paletteInFlight = {};

  CoverPalette? _activePalette;

  bool get hasActivePalette => _activePalette != null;

  void setActivePalette(CoverPalette? palette) {
    _activePalette = palette;
  }

  /// 查询某部漫画内存中是否已经提取好封面画风（供阅读器调色面板实时展示状态）
  CoverPalette? getCachedPalette(String cid, String sourceKey) {
    return _coverPalettes['$cid@$sourceKey'];
  }

  /// 按漫画 id 获取（并缓存）封面三阶画风 DNA 与肤色色卡（后台 Isolate 解析 + single-flight 去重）。
  Future<CoverPalette?> paletteForComic(String cid, String sourceKey) {
    final key = '$cid@$sourceKey';
    if (_coverPalettes.containsKey(key)) {
      return Future.value(_coverPalettes[key]);
    }
    final existing = _paletteInFlight[key];
    if (existing != null) return existing;

    final fut = () async {
      CoverPalette? p;
      try {
        final cover = await _loadCoverBytes(cid, sourceKey);
        if (cover != null) {
          p = await CoverPaletteExtractor.fromBytesAsync(cover);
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
      _paletteInFlight.remove(key);
      return p;
    }();
    _paletteInFlight[key] = fut;
    return fut;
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
      unawaited(ColorizationModelManager.cleanupLegacyModels());
      unawaited(_trimDiskCacheIfNeeded());
    } catch (e) {
      Log.error('Colorization', 'Colorization init error: $e');
    }
  }

  /// 控制上色磁盘缓存体积（超过 220MB 时按最久未改淘汰到 ~140MB，避免长久使用占满存储）
  Future<void> _trimDiskCacheIfNeeded() async {
    if (_cacheDir == null) return;
    try {
      final dir = Directory(_cacheDir!);
      if (!await dir.exists()) return;
      final entries = <(File, int, DateTime)>[];
      int total = 0;
      await for (final entity in dir.list()) {
        if (entity is File) {
          final stat = await entity.stat();
          total += stat.size;
          entries.add((entity, stat.size, stat.modified));
        }
      }
      const maxBytes = 220 * 1024 * 1024;
      const targetBytes = 140 * 1024 * 1024;
      if (total <= maxBytes) return;
      entries.sort((a, b) => a.$3.compareTo(b.$3));
      for (final item in entries) {
        if (total <= targetBytes) break;
        try {
          await item.$1.delete();
          total -= item.$2;
        } catch (_) {}
      }
    } catch (_) {}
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
    String? samModelPath,
    int priority = 0,
    int pageIndex = 0,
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
        'pageIndex': pageIndex,
      };
      if (samModelPath != null && samModelPath.isNotEmpty) {
        args['samModelPath'] = samModelPath;
      }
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

  /// 磁盘缓存快路径：翻回已看页或翻到已预上色完成的下一页时，直接跳过原图读盘与推理队列（~3ms 秒显）
  Future<Uint8List?> getDiskCachedColorized({
    required String cacheKey,
    required ColorizationParams params,
    CoverPalette? palette,
  }) async {
    if (_cacheDir == null) return null;
    final resolved = await ColorizationModelManager.resolveActiveModel(
      variantOverride: params.variantOverride,
    );
    if (resolved == null) return null;
    final (_, modelType, variantId) = resolved;
    final samPath = (modelType == 'mlc_v6' && params.enableSam)
        ? await ColorizationModelManager.resolveSamModelPath()
        : null;
    final samTag = samPath != null ? '_samon' : '_samoff';
    final activePalette = palette ?? _activePalette;
    final palKey = (params.stylePreset == 'cover' &&
            activePalette != null &&
            activePalette.isValid)
        ? '_c${activePalette.fingerprint}'
        : '';
    final fullKey =
        '${_cacheVersion}_${variantId}_$modelType${samTag}_${cacheKey}_${params.cacheFingerprint}$palKey';
    return _getFromCache(fullKey);
  }

  /// 处理单页图片字节，返回上色后的 JPEG 字节（官彩页则零损原样返回原字节）
  Future<Uint8List?> processImage({
    required Uint8List imageBytes,
    required String cacheKey,
    double intensity = 1.0,
    CoverPalette? palette,
    ColorizationParams? params,
    int priority = 0,
    int pageIndex = 0,
    String readingKey = '',
    VoidCallback? onDropped,
    bool Function()? isCancelled,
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

    final samPath = (modelType == 'mlc_v6' && effParams.enableSam)
        ? await ColorizationModelManager.resolveSamModelPath()
        : null;
    final samTag = samPath != null ? '_samon' : '_samoff';

    final activePalette = palette ?? _activePalette;
    final palKey = (effParams.stylePreset == 'cover' &&
            activePalette != null &&
            activePalette.isValid)
        ? '_c${activePalette.fingerprint}'
        : '';

    final fullKey =
        '${_cacheVersion}_${variantId}_$modelType${samTag}_${cacheKey}_${effParams.cacheFingerprint}$palKey';

    final cached = await _getFromCache(fullKey);
    if (cached != null) {
      _pendingHeals.remove(cacheKey);
      return cached;
    }

    final inflight = _inFlight[fullKey];
    if (inflight != null) {
      // 如果原本是低优预上色任务正在排队，当前屏请求命中同一个 fullKey 时升级为高优并重排
      for (final q in _queue) {
        if (q.fullKey == fullKey) {
          q.waiters++;
          if (priority < q.priority) {
            q.priority = priority;
            _sortQueue();
          }
          break;
        }
      }
      return inflight;
    }

    final future = _enqueueTask(
      () async {
        try {
          final result = await _colorizeOnNative(
            imageBytes,
            modelPath,
            modelType,
            effParams,
            palette: activePalette,
            pageKey: cacheKey,
            samModelPath: samPath,
            priority: priority,
            pageIndex: pageIndex,
          );
          if (result != null) {
            await _saveToCache(fullKey, result);
            _pendingHeals.remove(cacheKey);
          }
          return result;
        } catch (e, s) {
          Log.error('Colorization', 'Colorization processing error: $e\n$s');
          return null;
        } finally {
          _inFlight.remove(fullKey);
        }
      },
      fullKey: fullKey,
      priority: priority,
      pageIndex: pageIndex,
      readingKey: readingKey,
      isCancelled: isCancelled,
      onDrop: () {
        _inFlight.remove(fullKey);
        onDropped?.call();
      },
    );
    _inFlight[fullKey] = future;
    return future;
  }

  /// 后台预上色或补色指定页（返回是否成功产出上色结果）
  Future<bool> prefetchComicPage({
    required String imageKey,
    required String? sourceKey,
    required String cid,
    required String eid,
    int pageIndex = 0,
    int forcePriority = 1,
  }) async {
    try {
      final readingKey = '$cid@$eid';
      if (forcePriority > 0) {
        final pendingHigh = _queue.where((q) => q.priority == 0).length;
        if (pendingHigh >= 3) return false;
      }
      final settingSk =
          (sourceKey == null || sourceKey.isEmpty) ? 'local' : sourceKey;
      if (appdata.settings.getReaderSetting(
              cid, settingSk, 'enableColorization') !=
          true) {
        return false;
      }
      final params = ColorizationParams.forComic(cid, settingSk);
      if (!await checkModelAvailable(variantOverride: params.variantOverride)) {
        return false;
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
            break;
          }
        }
      }
      if (rawBytes == null || rawBytes.isEmpty) return false;

      CoverPalette? palette = getCachedPalette(cid, settingSk);
      if (palette == null && params.stylePreset == 'cover') {
        palette = await paletteForComic(cid, settingSk);
      }

      final res = await processImage(
        imageBytes: rawBytes,
        cacheKey: pageKey,
        params: params,
        palette: palette,
        priority: forcePriority,
        pageIndex: pageIndex,
        readingKey: readingKey,
      );
      return res != null;
    } catch (_) {
      return false;
    }
  }

  Future<T?> _enqueueTask<T>(
    Future<T?> Function() task, {
    required String fullKey,
    required int priority,
    required int pageIndex,
    required String readingKey,
    VoidCallback? onDrop,
    bool Function()? isCancelled,
  }) {
    final completer = Completer<T?>();
    final item = _QueuedColorTask(
      fullKey: fullKey,
      priority: priority,
      pageIndex: pageIndex,
      readingKey: readingKey,
      seq: ++_taskSeq,
      isCancelled: isCancelled,
      run: () async {
        _runningTasks++;
        try {
          final result = await task();
          if (!completer.isCompleted) completer.complete(result);
        } catch (e, s) {
          if (!completer.isCompleted) completer.completeError(e, s);
        } finally {
          _runningTasks--;
          _nextTask();
        }
      },
      onDrop: () {
        onDrop?.call();
        if (!completer.isCompleted) completer.complete(null);
      },
    );

    _queue.add(item);
    _sortQueue();
    // 超出有界上限时，只淘汰队列末尾（离当前页最远/已滑过的页），绝不淘汰紧邻当前页！
    while (_queue.length > _maxQueuedTasks) {
      _queue.removeLast().drop();
    }
    _nextTask();
    return completer.future;
  }

  void _nextTask() {
    if (_runningTasks >= _maxConcurrentTasks) return;
    while (_queue.isNotEmpty) {
      _sortQueue();
      final next = _queue.removeAt(0);
      // 如果仅有一个发起者且该页已被快滑离屏取消，立刻跳过不浪费数秒原生推理算力
      if (next.waiters <= 1 && next.isCancelled?.call() == true) {
        next.drop();
        continue;
      }
      next.run();
      return;
    }
    // 队列空闲后立刻检查是否有漏色黑白页需要自动补色
    if (_pendingHeals.isNotEmpty) {
      _scheduleAutoHeal(delayMs: 180);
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

class _QueuedColorTask {
  final String fullKey;
  int priority;
  int waiters = 1;
  final int pageIndex;
  final String readingKey;
  final int seq;
  final bool Function()? isCancelled;
  final VoidCallback run;
  final VoidCallback onDrop;
  bool _dropped = false;

  _QueuedColorTask({
    required this.fullKey,
    required this.priority,
    required this.pageIndex,
    required this.readingKey,
    required this.seq,
    this.isCancelled,
    required this.run,
    required this.onDrop,
  });

  void drop() {
    if (_dropped) return;
    _dropped = true;
    onDrop();
  }
}

class _PendingHealTarget {
  final String baseCacheKey;
  final String imageKey;
  final String? sourceKey;
  final String cid;
  final String eid;
  final int pageIndex;
  final String readingKey;
  int attempts = 0;
  int lastAttemptMs = 0;
  bool inProgress = false;

  _PendingHealTarget({
    required this.baseCacheKey,
    required this.imageKey,
    required this.sourceKey,
    required this.cid,
    required this.eid,
    required this.pageIndex,
    required this.readingKey,
  });
}
