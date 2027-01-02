import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';

/// 模型管理器：负责从网络下载上色模型到应用目录。
///
/// 不使用 Flutter assets 打包模型（模型文件 ~243MB 会导致 Android APK 构建失败），
/// 改为在设置页由用户手动触发下载，避免首次启动即下载大文件。
///
/// 实际的推理已移至原生端（Kotlin + OpenCV + ONNX Runtime），
/// 见 android/app/src/main/kotlin/com/github/kiastr/venera_ssr/colorize/，
/// 通过 MethodChannel 调用。本文件只负责模型的下载、变体路由与本地路径解析。
///
/// 多模型变体（已淘汰全部老旧 2019-2020 照片/低质模型，只保留经实测验证的 2 款 2026 漫画专用纯 FP32 模型）：
///  - mlc-v6        MLC-v6（2026 FastViT-SA36，182MB 纯 FP32，语义与光影最强，手机端约 0.7s/页）
///  - colorunet-61m ColorUNet-61M（2026 ConvNeXt-Tiny U-Net，126MB 纯 FP32，极速清透、密网点最稳，约 0.5s/页）
///
/// 每个变体落盘到自己的文件名，可共存；当前选中变体由 [_variantKey] 持久化。
/// 模型调用位置（Model Invocation Location）：
///   `[getApplicationSupportDirectory]/<variant.fileName>`
/// 自选外部模型落到独立文件 [customModelFileName]，优先级高于变体模型。
class ColorizationModelManager {
  /// 默认模型文件名（MLC-v6）。
  static const modelFileName = 'mlc_v6_generator.onnx';
  static const expectedFileSize = 182 * 1024 * 1024;

  /// 自选外部模型的落盘文件名（独立槽位，不覆盖变体模型）。
  static const customModelFileName = 'custom_model.onnx';

  /// SAM 2.1 语义增强编码器（MatMul INT8 逐通道量化，仅 29.1MB，供 MLC-v6 精准分离身体/裤子/腿）
  static const samModelFileName = 'v6_sam_encoder_int8.onnx';
  static const int samMinSize = 20 * 1024 * 1024;
  static const List<String> _samUrls = [
    'https://gh-proxy.com/https://github.com/wu-learn/Venera-SSR-fixed/releases/download/v2.1.5-fixed/v6_sam_encoder_int8.onnx',
    'https://ghfast.top/https://github.com/wu-learn/Venera-SSR-fixed/releases/download/v2.1.5-fixed/v6_sam_encoder_int8.onnx',
    'https://github.com/wu-learn/Venera-SSR-fixed/releases/download/v2.1.5-fixed/v6_sam_encoder_int8.onnx',
    'https://hf-mirror.com/sharky172/manga-light-colorizer/resolve/main/models/v6_sam_encoder.onnx',
  ];

  /// 已被淘汰的旧模型/坏算子 FP16 文件名（启动时自动清理释放手机空间）
  static const List<String> _legacyModelFiles = [
    'deoldify_artistic.onnx',
    'deoldify_int8.onnx',
    'ddcolor_tiny_int8.onnx',
    'manga_colorizer_int8.onnx',
    'manga_colorize_fp16.onnx',
    'manga_colorization_v2_fp32.onnx',
    'colorunet_manga_61m_fp16.onnx',
  ];

  /// 判定一个 onnx 是否为有效模型的最小体积（8MB）。
  static const int _validModelMinSize = 8 * 1024 * 1024;

  /// 默认镜像源（按变体分别持久化）
  static const String _modelUrlsKeyPrefix = 'colorization_model_urls_';

  /// 是否正在使用“自选外部模型”（覆盖当前变体模型）
  static const String _customModelActiveKey = 'colorization_custom_model_active';

  /// 自选外部模型的原始文件名（仅用于 UI 展示）
  static const String _customModelNameKey = 'colorization_custom_model_name';

  /// 自选外部模型的原生推理类型（探测得到）
  static const String _customModelTypeKey = 'colorization_custom_model_type';

  /// 当前选中的模型变体
  static const String _variantKey = 'colorization_model_variant';

  /// 默认变体 id（2026 MLC-v6：FastViT 混合架构，速度比 2020 旧版快 2~3 倍且语义远超旧版）
  static const String defaultVariantId = 'mlc-v6';

  /// 2026 Manga Light Colorizer V6（sharky172，FastViT-SA36 + UNet V6，纯标准 FP32 算子）
  static const List<String> _mlcV6Urls = [
    'https://hf-mirror.com/sharky172/manga-light-colorizer/resolve/main/models/v6_generator.onnx',
    'https://huggingface.co/sharky172/manga-light-colorizer/resolve/main/models/v6_generator.onnx',
  ];

  /// 2026 ColorUNet-Manga-61M 纯 FP32 版（PianoNic，ConvNeXt-Tiny U-Net，126MB，0 个 FP16 算子，ARM64 100% 兼容且极速）
  static const List<String> _colorUnetUrls = [
    'https://hf-mirror.com/PianoNic/ColorUNet-Manga-61M/resolve/main/onnx/colorizer-fp32.onnx',
    'https://huggingface.co/PianoNic/ColorUNet-Manga-61M/resolve/main/onnx/colorizer-fp32.onnx',
  ];

  /// 精选 2 款 2026 漫画专用纯 FP32 模型（彻底移除所有老旧 DeOldify / DDColor / 2020 manga-v2）
  static const List<ColorizationModelVariant> modelVariants = [
    ColorizationModelVariant(
      id: 'mlc-v6',
      label: 'MLC-v6 (182MB · 主力推荐，画质/语义最强)',
      type: 'mlc_v6',
      fileName: 'mlc_v6_generator.onnx',
      urls: _mlcV6Urls,
      minSize: 120 * 1024 * 1024,
      sizeHintMB: 182,
    ),
    ColorizationModelVariant(
      id: 'colorunet-61m',
      label: 'ColorUNet-61M 纯FP32 (126MB · 极速/清透/密网点稳)',
      type: 'colorunet',
      fileName: 'colorunet_manga_61m_fp32.onnx',
      urls: _colorUnetUrls,
      minSize: 90 * 1024 * 1024,
      sizeHintMB: 126,
    ),
  ];

  /// 持久化的镜像 URL 列表缓存（按变体 id）
  static final Map<String, List<String>> _modelUrls = {};

  /// 模型调用位置的文件是否已因“自选外部模型”被覆盖
  static bool _customModelActive = false;

  /// 自选外部模型原始文件名
  static String? _customModelName;

  /// 自选外部模型的原生推理类型
  static String? _customModelType;

  /// 当前选中的变体
  static String _selectedVariant = defaultVariantId;

  static ColorizationModelVariant get _variant => variantById(_selectedVariant);

  /// 按 id 取变体定义（未知 id 回退到默认变体）
  static ColorizationModelVariant variantById(String id) {
    return modelVariants.firstWhere(
      (v) => v.id == id,
      orElse: () => modelVariants.firstWhere((v) => v.id == defaultVariantId),
    );
  }

  static String get _urlsKey => '$_modelUrlsKeyPrefix$_selectedVariant';

  /// 获取当前选中变体生效的镜像 URL 列表（懒加载 + 持久化；自动迁移旧版失效的 colorizer-fp16 镜像）
  static Future<List<String>> getModelUrls() async {
    await getSelectedVariant();
    final key = _urlsKey;
    if (!_modelUrls.containsKey(key)) {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(key);
      final hasBrokenFp16 = _selectedVariant == 'colorunet-61m' &&
          saved != null &&
          saved.any((u) => u.contains('colorizer-fp16.onnx'));
      if (saved != null && saved.isNotEmpty && !hasBrokenFp16) {
        _modelUrls[key] = List.from(saved);
      } else {
        _modelUrls[key] = List.from(_variant.urls);
        if (hasBrokenFp16) {
          await prefs.setStringList(key, _modelUrls[key]!);
        }
      }
    }
    return List.from(_modelUrls[key]!);
  }

  /// 清理已淘汰的老旧模型与损坏的 FP16 模型文件，释放手机存储
  static Future<void> cleanupLegacyModels() async {
    try {
      final dir = await getApplicationSupportDirectory();
      for (final name in _legacyModelFiles) {
        for (final suffix in const ['', '.tmp', '.bak']) {
          final f = File(path.join(dir.path, '$name$suffix'));
          if (await f.exists()) {
            await f.delete();
          }
        }
      }
    } catch (_) {}
  }

  /// 添加一个自定义镜像 URL（去重）
  static Future<void> addModelUrl(String url) async {
    final key = _urlsKey;
    await getModelUrls();
    final trimmed = url.trim();
    if (trimmed.isEmpty || _modelUrls[key]!.contains(trimmed)) return;
    _modelUrls[key]!.add(trimmed);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(key, _modelUrls[key]!);
  }

  /// 删除指定下标的镜像 URL
  static Future<void> removeModelUrlAt(int index) async {
    final key = _urlsKey;
    await getModelUrls();
    if (index < 0 || index >= _modelUrls[key]!.length) return;
    _modelUrls[key]!.removeAt(index);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(key, _modelUrls[key]!);
  }

  /// 恢复当前变体的默认镜像列表
  static Future<void> resetModelUrls() async {
    final key = _urlsKey;
    _modelUrls[key] = List.from(_variant.urls);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(key, _modelUrls[key]!);
  }

  /// 是否正在使用自选外部模型
  static Future<bool> isCustomModelActive() async {
    if (_customModelActive) return true;
    final prefs = await SharedPreferences.getInstance();
    _customModelActive = prefs.getBool(_customModelActiveKey) ?? false;
    return _customModelActive;
  }

  /// 自选外部模型的原始文件名（无则返回 null）
  static Future<String?> getCustomModelName() async {
    if (_customModelName != null) return _customModelName;
    final prefs = await SharedPreferences.getInstance();
    _customModelName = prefs.getString(_customModelNameKey);
    return _customModelName;
  }

  /// 自选外部模型的原生推理类型（deoldify / ddcolor / manga）
  static Future<String?> getCustomModelType() async {
    if (_customModelType != null) return _customModelType;
    final prefs = await SharedPreferences.getInstance();
    _customModelType = prefs.getString(_customModelTypeKey);
    return _customModelType;
  }

  /// 当前生效的原生推理类型（支持按单本漫画覆盖变体）
  static Future<String> getSelectedType({String? variantOverride}) async {
    if (variantOverride != null && variantOverride.isNotEmpty) {
      final v = variantById(variantOverride);
      if (await isVariantDownloaded(v.id)) {
        return v.type;
      }
    }
    if (await isCustomModelActive()) {
      final t = await getCustomModelType();
      if (t != null && t.isNotEmpty) return t;
    }
    await getSelectedVariant();
    return _variant.type;
  }

  /// 检查指定变体 id 是否已下载且完整
  static Future<bool> isVariantDownloaded(String variantId) async {
    final dir = await getApplicationSupportDirectory();
    final v = variantById(variantId);
    final f = File(path.join(dir.path, v.fileName));
    return await f.exists() && await f.length() > _validModelMinSize;
  }

  /// 列出所有已下载的内置变体（供阅读器单本调色面板快速切换）
  static Future<List<ColorizationModelVariant>> getDownloadedVariants() async {
    final dir = await getApplicationSupportDirectory();
    final result = <ColorizationModelVariant>[];
    for (final v in modelVariants) {
      final f = File(path.join(dir.path, v.fileName));
      if (await f.exists() && await f.length() > _validModelMinSize) {
        result.add(v);
      }
    }
    return result;
  }

  /// 内存热缓存：避免每翻一页重复走 getApplicationSupportDirectory + SharedPreferences + File.stat
  static String? _cachedSupportDir;
  static final Map<String, (String, String, String)?> _resolvedCache = {};
  static bool _samPathResolved = false;
  static String? _cachedSamPath;
  static bool _isSamDownloading = false;
  static double _samDownloadProgress = 0.0;

  static Future<String> _getSupportDirPath() async {
    if (_cachedSupportDir != null) return _cachedSupportDir!;
    final dir = await getApplicationSupportDirectory();
    _cachedSupportDir = dir.path;
    return _cachedSupportDir!;
  }

  static void invalidateResolveCache() {
    _resolvedCache.clear();
    _samPathResolved = false;
    _cachedSamPath = null;
  }

  /// 解析本地 SAM 2.1 语义编码器路径（已下载则返回真实路径，否则返回 null；内存热缓存 <0.01ms）
  static Future<String?> resolveSamModelPath() async {
    if (_samPathResolved) return _cachedSamPath;
    final dirPath = await _getSupportDirPath();
    final f = File(path.join(dirPath, samModelFileName));
    if (await f.exists() && await f.length() > samMinSize) {
      _cachedSamPath = f.path;
    } else {
      _cachedSamPath = null;
    }
    _samPathResolved = true;
    return _cachedSamPath;
  }

  static Future<bool> get isSamModelDownloaded async =>
      (await resolveSamModelPath()) != null;

  static bool get isSamDownloading => _isSamDownloading;
  static double get samDownloadProgress => _samDownloadProgress;

  /// 下载 SAM 2.1 语义增强编码器（29.1MB INT8，含国内镜像 + HF 官方 FP32 兜底）
  static Future<void> downloadSamModel({
    void Function(double progress)? onProgress,
    void Function(String status)? onStatus,
  }) async {
    if (_isSamDownloading) {
      throw Exception('SAM 语义包正在下载中');
    }
    final dirPath = await _getSupportDirPath();
    final targetPath = path.join(dirPath, samModelFileName);
    final tempPath = '$targetPath.tmp';
    final tempFile = File(tempPath);

    _isSamDownloading = true;
    _samDownloadProgress = 0.0;
    try {
      if (await tempFile.exists()) {
        await tempFile.delete();
      }
      Exception? lastError;
      for (int i = 0; i < _samUrls.length; i++) {
        final url = _samUrls[i];
        onStatus?.call('尝试镜像 ${i + 1}/${_samUrls.length}...');
        try {
          await _downloadWithResume(url, tempPath, (received, total) {
            _samDownloadProgress = total > 0 ? received / total : 0.0;
            onProgress?.call(_samDownloadProgress);
          });
          final downloaded = await File(tempPath).length();
          if (downloaded > samMinSize) {
            await File(tempPath).rename(targetPath);
            _cachedSamPath = targetPath;
            _samPathResolved = true;
            _samDownloadProgress = 1.0;
            onStatus?.call('下载完成');
            return;
          }
          await File(tempPath).delete();
        } catch (e) {
          lastError = e is Exception ? e : Exception(e.toString());
          onStatus?.call('镜像 ${i + 1} 失败，切换下一个...');
          if (await tempFile.exists()) {
            await tempFile.delete();
          }
        }
      }
      throw lastError ?? Exception('所有 SAM 语义包镜像均下载失败');
    } finally {
      _isSamDownloading = false;
    }
  }

  /// 删除 SAM 2.1 语义增强编码器以释放空间
  static Future<void> clearSamModel() async {
    final dirPath = await _getSupportDirPath();
    for (final suffix in const ['', '.tmp', '.bak']) {
      final f = File(path.join(dirPath, '$samModelFileName$suffix'));
      if (await f.exists()) {
        await f.delete();
      }
    }
    _cachedSamPath = null;
    _samPathResolved = true;
  }

  /// 解析实际生效的 (modelPath, modelType, variantId)（支持单本覆盖；内存热缓存命中 <0.01ms）
  static Future<(String, String, String)?> resolveActiveModel({
    String? variantOverride,
  }) async {
    final cacheKey = variantOverride ?? '';
    if (_resolvedCache.containsKey(cacheKey)) {
      return _resolvedCache[cacheKey];
    }
    final dirPath = await _getSupportDirPath();
    if (variantOverride != null && variantOverride.isNotEmpty) {
      final v = variantById(variantOverride);
      final f = File(path.join(dirPath, v.fileName));
      if (await f.exists() && await f.length() > _validModelMinSize) {
        final hit = (f.path, v.type, v.id);
        _resolvedCache[cacheKey] = hit;
        return hit;
      }
    }
    final p = await ensureModelAvailable();
    if (p == null) {
      _resolvedCache[cacheKey] = null;
      return null;
    }
    if (await isCustomModelActive()) {
      final t = await getCustomModelType();
      await getSelectedVariant();
      final hit = (p, (t != null && t.isNotEmpty) ? t : _variant.type, 'custom');
      _resolvedCache[cacheKey] = hit;
      return hit;
    }
    await getSelectedVariant();
    final hit = (p, _variant.type, _variant.id);
    _resolvedCache[cacheKey] = hit;
    return hit;
  }

  /// 回退到内置（下载）模型：删除自选模型文件，清空自选状态。
  static Future<void> clearCustomModelSelection() async {
    final dir = await getApplicationSupportDirectory();
    final targetFile = File(path.join(dir.path, customModelFileName));
    if (await targetFile.exists()) {
      await targetFile.delete();
    }
    _cachedModelPath = null;
    invalidateResolveCache();
    _customModelActive = false;
    _customModelName = null;
    _customModelType = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_customModelActiveKey, false);
    await prefs.remove(_customModelNameKey);
    await prefs.remove(_customModelTypeKey);
  }

  /// 标记“自选外部模型”生效（写 prefs + 刷新缓存路径）。
  /// 实际文件拷贝由调用方经原生 [ColorizationService.copyUriTo] 通道完成。
  static Future<void> markCustomModelActive(
    String displayName, {
    String? type,
  }) async {
    final dir = await getApplicationSupportDirectory();
    _cachedModelPath = path.join(dir.path, customModelFileName);
    invalidateResolveCache();
    _customModelActive = true;
    _customModelName = displayName;
    _customModelType = type;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_customModelActiveKey, true);
    await prefs.setString(_customModelNameKey, displayName);
    if (type != null) {
      await prefs.setString(_customModelTypeKey, type);
    }
  }

  /// 有效模型的最小体积（字节），供 UI 侧拷贝后做体积校验
  static int get validModelMinSize => _validModelMinSize;

  static String? _cachedModelPath;
  static bool _isDownloading = false;
  static double _downloadProgress = 0.0;
  static String? _currentStatus;

  /// 获取模型文件路径（即模型调用位置）。
  /// 自选模型优先；其次当前变体文件。不自动下载；不存在或无效返回 null。
  static Future<String?> ensureModelAvailable() async {
    // 进程重启后内存里的 _selectedVariant 会回到默认值，先从 prefs 载入持久化选择，
    // 否则用户切到漫画/DDColor 模型后重启会去找 deoldify 文件而判定“模型不可用”。
    await getSelectedVariant();
    if (_cachedModelPath != null) {
      final f = File(_cachedModelPath!);
      if (await f.exists() && await f.length() > _validModelMinSize) {
        return _cachedModelPath!;
      }
      _cachedModelPath = null;
    }

    final dir = await getApplicationSupportDirectory();

    // 1. 自选外部模型（最高优先）
    if (await isCustomModelActive()) {
      final customPath = path.join(dir.path, customModelFileName);
      final customFile = File(customPath);
      if (await customFile.exists() &&
          await customFile.length() > _validModelMinSize) {
        _cachedModelPath = customPath;
        return customPath;
      }
      // 自选文件丢失：清除自选状态，回退变体模型
      await clearCustomModelSelection();
    }

    // 2. 当前变体模型
    final targetPath = path.join(dir.path, _variant.fileName);
    final targetFile = File(targetPath);
    if (await targetFile.exists()) {
      final size = await targetFile.length();
      if (size > _validModelMinSize) {
        _cachedModelPath = targetPath;
        return targetPath;
      }
      // 文件不完整，删除
      await targetFile.delete();
    }

    return null;
  }

  /// 当前选中的模型变体（若持久化值为已淘汰的旧模型 id，自动迁移回默认 MLC-v6）
  static Future<String> getSelectedVariant() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_variantKey) ?? defaultVariantId;
    final valid = modelVariants.any((v) => v.id == saved);
    _selectedVariant = valid ? saved : defaultVariantId;
    if (!valid) {
      await prefs.setString(_variantKey, _selectedVariant);
    }
    return _selectedVariant;
  }

  /// 设置选中的模型变体（切换后缓存路径失效，需重新解析）
  static Future<void> setSelectedVariant(String id) async {
    _selectedVariant = id;
    _cachedModelPath = null;
    invalidateResolveCache();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_variantKey, id);
  }

  /// 手动触发模型下载，支持进度回调和断点续传。
  /// [variant] 指定下载哪个变体（默认当前选中变体）。
  static Future<void> downloadModel({
    String? variant,
    void Function(double progress)? onProgress,
    void Function(String status)? onStatus,
  }) async {
    if (_isDownloading) {
      throw Exception('Model is already downloading');
    }

    final def = variantById(variant ?? _selectedVariant);
    final dir = await getApplicationSupportDirectory();
    final targetPath = path.join(dir.path, def.fileName);
    final tempPath = '$targetPath.tmp';
    final tempFile = File(tempPath);

    _isDownloading = true;
    _downloadProgress = 0.0;

    void reportStatus(String status) {
      _currentStatus = status;
      onStatus?.call(status);
    }

    try {
      // 删除旧的临时文件
      if (await tempFile.exists()) {
        await tempFile.delete();
      }

      Exception? lastError;
      // 变体自带默认镜像；用户在设置页编辑过则用编辑后的列表
      List<String> urls;
      if (def.id == _selectedVariant) {
        urls = await getModelUrls();
      } else {
        urls = List.from(def.urls);
      }
      final minSize = def.minSize;

      for (int i = 0; i < urls.length; i++) {
        final url = urls[i];
        reportStatus('Trying mirror ${i + 1}/${urls.length}...');
        try {
          await _downloadWithResume(url, tempPath, (received, total) {
            _downloadProgress = total > 0 ? received / total : 0;
            onProgress?.call(_downloadProgress);
          });
          final downloaded = await File(tempPath).length();
          if (downloaded > minSize) {
            await File(tempPath).rename(targetPath);
            _cachedModelPath = targetPath;
            invalidateResolveCache();
            _downloadProgress = 1.0;
            reportStatus('Download complete');
            return;
          }
          await File(tempPath).delete();
        } catch (e) {
          lastError = e is Exception ? e : Exception(e.toString());
          reportStatus('Mirror ${i + 1} failed: $e');
          // 清理临时文件
          if (await tempFile.exists()) {
            await tempFile.delete();
          }
        }
      }
      throw lastError ?? Exception('All model download URLs failed');
    } finally {
      _isDownloading = false;
    }
  }

  /// 使用 HttpClient 下载，支持 Range 断点续传和实时进度
  static Future<void> _downloadWithResume(
    String url,
    String targetPath,
    void Function(int received, int total) onProgress,
  ) async {
    final client = HttpClient();
    final file = File(targetPath);
    int startByte = 0;
    if (await file.exists()) {
      startByte = await file.length();
    }

    IOSink? sink;
    try {
      final uri = Uri.parse(url);
      final request = await client.getUrl(uri);
      request.followRedirects = true;
      request.headers.set('User-Agent', 'Venera/1.0');
      request.headers.set('Accept', '*/*');
      request.headers.set('Connection', 'keep-alive');
      if (startByte > 0) {
        request.headers.set('Range', 'bytes=$startByte-');
      }

      final response = await request.close();
      if (response.statusCode != HttpStatus.ok &&
          response.statusCode != HttpStatus.partialContent) {
        throw Exception('HTTP ${response.statusCode}');
      }
      final ct = response.headers.contentType?.mimeType.toLowerCase() ?? '';
      if (ct.contains('text/html')) {
        throw Exception('Mirror returned HTML instead of ONNX');
      }

      final contentLength = response.contentLength;
      int received = startByte;
      final total = contentLength > 0 ? contentLength + startByte : 0;

      sink = file.openWrite(
        mode: startByte > 0 ? FileMode.append : FileMode.write,
      );

      await for (final chunk in response) {
        sink.add(chunk);
        received += chunk.length;
        onProgress(received, total);
      }
      await sink.close();
    } catch (e) {
      sink?.close();
      rethrow;
    } finally {
      client.close();
    }
  }

  /// 当前变体（或自选模型）是否已下载且完整
  static Future<bool> get isModelDownloaded async {
    await getSelectedVariant();
    final dir = await getApplicationSupportDirectory();

    if (await isCustomModelActive()) {
      final customFile = File(path.join(dir.path, customModelFileName));
      if (await customFile.exists() &&
          await customFile.length() > _validModelMinSize) {
        return true;
      }
    }

    final targetPath = path.join(dir.path, _variant.fileName);
    final targetFile = File(targetPath);
    if (await targetFile.exists()) {
      final size = await targetFile.length();
      if (size > _validModelMinSize) return true;
    }
    if (_cachedModelPath != null) return true;
    return false;
  }

  /// 获取当前变体已下载模型大小（字节）
  static Future<int> getDownloadedSize() async {
    await getSelectedVariant();
    final dir = await getApplicationSupportDirectory();
    final targetPath = path.join(dir.path, _variant.fileName);
    final targetFile = File(targetPath);
    if (!await targetFile.exists()) return 0;
    return await targetFile.length();
  }

  /// 获取下载进度（0.0 - 1.0）
  static double get downloadProgress => _downloadProgress;

  /// 是否正在下载
  static bool get isDownloading => _isDownloading;

  /// 当前状态文本
  static String? get currentStatus => _currentStatus;

  /// 清除当前变体的模型文件
  static Future<void> clearModel() async {
    await getSelectedVariant();
    final dir = await getApplicationSupportDirectory();
    final targetPath = path.join(dir.path, _variant.fileName);
    final tempPath = '$targetPath.tmp';
    final bakPath = '$targetPath.bak';
    final targetFile = File(targetPath);
    final tempFile = File(tempPath);
    final bakFile = File(bakPath);
    if (await targetFile.exists()) {
      await targetFile.delete();
    }
    if (await tempFile.exists()) {
      await tempFile.delete();
    }
    if (await bakFile.exists()) {
      await bakFile.delete();
    }
    _cachedModelPath = null;
    invalidateResolveCache();
  }
}

/// 模型变体描述（设置页用于切换；不同变体对应不同原生推理管线）
class ColorizationModelVariant {
  final String id;
  final String label;

  /// 原生 ColorizeEngine 的 type 字段：deoldify | ddcolor | manga
  final String type;

  /// 落盘文件名（应用支持目录下）
  final String fileName;

  /// 默认下载镜像列表
  final List<String> urls;

  /// 有效模型最小字节数（下载校验）
  final int minSize;

  /// UI 展示用的体积提示
  final int sizeHintMB;

  const ColorizationModelVariant({
    required this.id,
    required this.label,
    required this.type,
    required this.fileName,
    required this.urls,
    required this.minSize,
    required this.sizeHintMB,
  });
}
