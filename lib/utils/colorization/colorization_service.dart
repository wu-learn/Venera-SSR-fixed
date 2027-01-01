import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as path;
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/network/images.dart';

import 'colorization_processor.dart';
import 'cover_palette.dart';

/// 图像上色服务
///
/// 基于 DeOldify ONNX 模型提供灰度图像上色功能，支持缓存机制以避免重复处理。
/// 采用单例模式，通过 [ColorizationService.instance] 访问。
///
/// 推理实现：原生（Kotlin + OpenCV + ONNX Runtime），通过 MethodChannel
/// [com.github.kiastr.venera_ssr/colorize] 调用。相比原纯 Dart `onnxruntime`
/// 实现，原生方案有会话缓存、正确的 OpenCV LAB 后处理（无 sRGB gamma 偏差）、
/// 正确的 NCHW 输出转置，且全程在原生后台线程执行，稳定性与速度都更优。
class ColorizationService {
  ColorizationService._internal();

  static final ColorizationService _instance = ColorizationService._internal();

  factory ColorizationService() => _instance;

  static ColorizationService get instance => _instance;

  /// 与原生端通信的 MethodChannel
  static const MethodChannel _channel =
      MethodChannel('com.github.kiastr.venera_ssr/colorize');

  /// 缓存目录路径
  String? _cacheDir;

  /// 模型文件路径（在应用首次启动时从 asset 拷贝到应用目录）
  String? _modelPath;

  /// 正在处理的图片 → 其 Future（single-flight：同一页的并发请求共享一次推理）
  final Map<String, Future<Uint8List?>> _inFlight = {};

  /// 最大并发处理数
  static const int _maxConcurrentTasks = 3;

  /// 缓存版本：改后处理算法（明暗修复/色度门控/tanh 限幅）时递增，
  /// 让旧缓存失效，否则用户升级后仍读到旧算法的图。
  static const String _cacheVersion = 'v7';

  /// 当前正在运行的任务数
  int _runningTasks = 0;

  /// 任务队列
  final List<Function> _taskQueue = [];

  /// 每部漫画的封面调色板（cid → CoverPalette），内存缓存，避免重复下载/解码封面
  final Map<String, CoverPalette?> _coverPalettes = {};

  /// 最近一次用于上色的封面调色板；null 表示未发现可用封面或该风格未启用
  CoverPalette? _activePalette;

  /// 是否有封面调色板生效（供设置页状态显示）
  bool get hasActivePalette => _activePalette != null;

  /// 设置下一轮上色要使用的封面调色板（null = 不使用封面引导）
  void setActivePalette(CoverPalette? palette) {
    _activePalette = palette;
  }

  /// 按漫画 id 获取（并缓存）封面调色板。
  /// 返回 null 表示封面是黑白/灰阶（或取不到封面）——此时不传调色板，
  /// 让模型自己按画面判断颜色（黑白封面不该被拿来当色偏参考）。
  /// 内部缓存也存 null（表示"本作不能用封面引导"），避免每次翻页重试下载。
  Future<CoverPalette?> paletteForComic(String cid, String sourceKey) async {
    final key = '$cid@$sourceKey';
    if (_coverPalettes.containsKey(key)) return _coverPalettes[key];
    CoverPalette? p;
    try {
      final cover = await _loadCoverBytes(cid, sourceKey);
      if (cover != null) {
        p = CoverPaletteExtractor.fromBytes(cover);
        // 黑白封面（无彩色像素 / 饱和度极低）→ 视为无可用调色板
        if (p != null && !p.isValid) {
          Log.info('Colorization',
              'cover of $key is monochrome (frac=${p.chromaFrac.toStringAsFixed(3)} sat=${p.sat.toStringAsFixed(1)}), skip cover guidance');
          p = null;
        }
      }
    } catch (e) {
      Log.warning('Colorization', 'cover palette load failed ($key): $e');
    }
    _coverPalettes[key] = p;
    return p;
  }

  /// 后台预热封面调色板（不阻塞当前页上色/显示）：进入阅读时调一次，
  /// 下一话页面到达时 palette 往往已经就绪，避免首屏等待封面下载。
  void prefetchPalette(String cid, String sourceKey) {
    final key = '$cid@$sourceKey';
    if (_coverPalettes.containsKey(key)) return;
    // 占位：业务上不需要等结果，只需触发一次异步加载并写入缓存
    paletteForComic(cid, sourceKey).then((_) {}, onError: (_) {});
  }

  /// 读取封面字节：优先走 History 里的 cover 字段，再用 ImageDownloader 取。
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
      // 本地漫画：直接读封面文件
      if (sourceKey == 'local') {
        final local = LocalManager().find(cid, type);
        final f = local?.coverFile;
        if (f != null && await f.exists()) return f.readAsBytes();
        return null;
      }
      // 有 source 的：尝试 loadComicInfo 拿 cover 再下载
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

  /// 初始化缓存目录，不自动下载模型
  Future<void> init() async {
    try {
      final dir = await getTemporaryDirectory();
      _cacheDir = path.join(dir.path, 'colorization_cache');
      final cacheDirectory = Directory(_cacheDir!);
      if (!await cacheDirectory.exists()) {
        await cacheDirectory.create(recursive: true);
      }
      // 检查模型是否已下载（不触发下载）
      _modelPath = await ColorizationModelManager.ensureModelAvailable();
    } catch (e) {
      Log.error('Colorization', 'Colorization init error: $e');
    }
  }

  /// 检查模型文件是否可用
  ///
  /// 不能沿用旧的 _modelPath：切换变体后旧路径指向的是别的模型文件，
  /// 而原生 type 取的是新变体的类型（如 type=manga 却喂 DeOldify 模型），
  /// 会 shape 不匹配抛 OrtException → 返回 null → 阅读器回退原图（表现为“完全黑白”）。
  /// 所以每次都按当前选中的变体重新解析路径。
  Future<bool> checkModelAvailable() async {
    _modelPath = await ColorizationModelManager.ensureModelAvailable();
    return _modelPath != null;
  }

  /// 模型是否可用（已下载到本地）
  bool get isModelAvailable => _modelPath != null;

  /// 获取缓存文件路径
  String? _getCachePath(String key) {
    if (_cacheDir == null) return null;
    return path.join(_cacheDir!, '${key.hashCode.abs()}.png');
  }

  /// 检查是否有缓存，有则返回缓存数据
  Future<Uint8List?> _getFromCache(String key) async {
    final cachePath = _getCachePath(key);
    if (cachePath == null) return null;

    final file = File(cachePath);
    if (await file.exists()) {
      try {
        return await file.readAsBytes();
      } catch (e) {
        return null;
      }
    }
    return null;
  }

  /// 保存处理结果到缓存
  Future<void> _saveToCache(String key, Uint8List data) async {
    final cachePath = _getCachePath(key);
    if (cachePath == null) return;

    try {
      final file = File(cachePath);
      await file.writeAsBytes(data);
    } catch (e) {
      Log.error('Colorization', 'Colorization cache save error: $e');
    }
  }

  /// 调用原生端完成上色推理
  ///
  /// [type] 由当前模型变体决定：'deoldify' | 'ddcolor' | 'manga'。
  /// 返回上色后的 PNG 字节；失败返回 null（不抛异常，保持与上层调用契约一致）。
  Future<Uint8List?> _colorizeOnNative(
    Uint8List imageBytes,
    String modelPath,
    double intensity,
    String type, {
    CoverPalette? palette,
  }) async {
    try {
      final args = <String, dynamic>{
        'imageBytes': imageBytes,
        'modelPath': modelPath,
        'type': type,
        'useNnapi': false,
        'intensity': intensity,
      };
      // 封面调色板（可选）：原生端在 manga 后处理里用它把整体色偏/浓淡往封面方向拉。
      if (palette != null && palette.isValid) {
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

  /// 探测外部模型应使用的原生推理类型。
  ///
  /// 原生侧用 ONNX Runtime 读取模型输入签名：
  ///  - 输入通道 1 或 5（灰度/Y）→ 'manga'（5 通道漫画模型；1 通道不属于上色，返回 null）
  ///  - 输入通道 3 且输出通道 2 → 'ddcolor'（Lab ab）
  ///  - 输入通道 3 且输出通道 3 → 'deoldify'
  /// 读取失败时返回 null（调用方回退到当前变体类型）。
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

  /// 通过原生 ContentResolver 把 content URI / 文件路径以有界分块（64KB）方式拷贝到 dest。
  ///
  /// 用于导入外部模型文件：避免把 ~243MB 模型一次性读入内存触发 OOM，
  /// 也避免 `XFile.openRead()` 在 content URI 下不可靠的流式实现把文件拷坏
  /// （这正是“选择外部模型崩溃”的根因——拷贝过程把整文件读入内存或产出损坏文件）。
  /// 返回写入的字节数。
  Future<int> copyUriTo(String uri, String dest) async {
    final r = await _channel.invokeMethod<int>('copyUri', {
      'uri': uri,
      'destPath': dest,
    });
    return r ?? 0;
  }

  /// 丢弃原生端已缓存的 ONNX 会话，使下次推理按当前模型路径重新加载。
  /// 导入/下载/删除模型后必须调用，否则 ModelManager 按路径缓存会沿用旧会话。
  Future<void> resetNativeSession() async {
    try {
      await _channel.invokeMethod<void>('resetSession');
    } catch (e, s) {
      Log.error('Colorization', 'resetNativeSession failed: $e\n$s');
    }
  }

  /// 处理图片字节数据，返回上色后的 PNG 字节数据
  ///
  /// [imageBytes] 原始图片字节数据
  /// [cacheKey] 缓存键，用于避免重复处理（通常使用图片 URL 或文件路径）
  /// [intensity] 上色强度（0.3 - 1.2，默认 1.0）
  Future<Uint8List?> processImage({
    required Uint8List imageBytes,
    required String cacheKey,
    double intensity = 1.0,
    CoverPalette? palette,
  }) async {
    // 每次都按当前选中的变体重新解析模型路径：
    // 切换变体后旧路径仍指向旧模型文件（文件存在），若只在 null 时检测会一直用错文件，
    // 与原生 type 不匹配 → OrtException → 回退原图（表现为“完全黑白”）。
    if (!await checkModelAvailable()) {
      Log.warning('Colorization', 'Model not available, skipping colorization for $cacheKey');
      return null;
    }
    // 用 final 捕获，确保在下方 _enqueueTask 闭包内能被提升为非空
    final modelPath = _modelPath;
    if (modelPath == null) {
      // 双保险：checkModelAvailable 返回 true 但 _modelPath 仍为 null（理论不应发生）
      return null;
    }

    // 当前生效的原生推理类型（自选模型优先，其次变体类型）
    final modelType = await ColorizationModelManager.getSelectedType();

    // 生效的封面调色板：显式传入优先，否则用最近一次协调好的 _activePalette
    final activePalette = palette ?? _activePalette;
    final palKey = (activePalette != null && activePalette.isValid)
        ? '_p${activePalette.a.toStringAsFixed(0)}_${activePalette.b.toStringAsFixed(0)}'
        : '';

    // 生成唯一缓存键（包含模型类型 + 参数信息 + 调色板指纹，切换后缓存不串图）
    final fullKey =
        '${_cacheVersion}_${modelType}_${cacheKey}_${intensity.toStringAsFixed(2)}$palKey';

    // 优先从缓存读取
    final cached = await _getFromCache(fullKey);
    if (cached != null) {
      Log.info('Colorization', 'cache hit for $cacheKey');
      return cached;
    }

    // 防止重复处理同一图片（single-flight）：同一张图已有任务在跑时，
    // 后来者直接 await 同一 Future，拿同一份结果，而不是返回 null 或再跑一遍推理。
    final inflight = _inFlight[fullKey];
    if (inflight != null) {
      Log.info('Colorization', 'already processing $cacheKey, joining');
      return inflight;
    }

    final future = _enqueueTask(() async {
      try {
        Log.info(
            'Colorization', 'processing image $cacheKey, intensity: $intensity, type: $modelType${palKey.isNotEmpty ? ', palette=$palKey' : ''}');

        final result = await _colorizeOnNative(
          imageBytes,
          modelPath,
          intensity,
          modelType,
          palette: activePalette,
        );

        if (result != null) {
          // 保存到缓存
          await _saveToCache(fullKey, result);
          Log.info('Colorization', 'processing complete for $cacheKey');
        }

        return result;
      } catch (e, s) {
        Log.error('Colorization', 'Colorization processing error: $e\n$s');
        return null;
      } finally {
        _inFlight.remove(fullKey);
      }
    });
    _inFlight[fullKey] = future;
    return future;
  }

  /// 将任务加入队列并按序执行
  Future<T?> _enqueueTask<T>(Future<T?> Function() task) async {
    final completer = Completer<T?>();

    _taskQueue.add(() async {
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
    });

    _nextTask();
    return completer.future;
  }

  /// 执行下一个任务
  void _nextTask() {
    if (_runningTasks < _maxConcurrentTasks && _taskQueue.isNotEmpty) {
      final task = _taskQueue.removeAt(0);
      task();
    }
  }

  /// 处理本地图片文件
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

  /// 清除所有上色缓存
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

  /// 获取缓存占用的磁盘大小（字节）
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
