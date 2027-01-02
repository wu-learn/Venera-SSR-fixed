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
/// 多模型变体：
///  - deoldify      DeOldify Artistic（照片风格，243MB，fp32）
///  - deoldify-int8 DeOldify int8（轻量，61MB）
///  - ddcolor-int8  DDColor paper-tiny int8（通用/照片，57MB，Lab ab 预测，保留原图 L）
///  - manga-int8    漫画专用 manga-colorization-v2 int8（33MB，灰度+4 hint -> RGB）
///
/// 每个变体落盘到自己的文件名，可共存；当前选中变体由 [_variantKey] 持久化。
/// 模型调用位置（Model Invocation Location）：
///   [getApplicationSupportDirectory]/<variant.fileName>
/// 自选外部模型落到独立文件 [customModelFileName]，优先级高于变体模型。
class ColorizationModelManager {
  /// DeOldify 默认变体的文件名（兼容旧版本已下载的模型）。
  static const modelFileName = 'deoldify_artistic.onnx';
  static const expectedFileSize = 243 * 1024 * 1024; // ~243MB（DeOldify 完整版）

  /// 自选外部模型的落盘文件名（独立槽位，不覆盖变体模型）。
  static const customModelFileName = 'custom_model.onnx';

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

  /// 2026 ColorUNet-Manga-61M（PianoNic，ConvNeXt-Tiny U-Net，63MB 轻量 FP16，FLUX.2 蒸馏）
  static const List<String> _colorUnetUrls = [
    'https://hf-mirror.com/PianoNic/ColorUNet-Manga-61M/resolve/main/onnx/colorizer-fp16.onnx',
    'https://huggingface.co/PianoNic/ColorUNet-Manga-61M/resolve/main/onnx/colorizer-fp16.onnx',
  ];

  static const List<String> _defaultModelUrls = [
    'https://mirror.ghproxy.com/https://github.com/instant-high/deoldify-onnx/releases/download/deoldify-onnx/deoldify.onnx',
    'https://ghp.ci/https://github.com/instant-high/deoldify-onnx/releases/download/deoldify-onnx/deoldify.onnx',
    'https://ghproxy.net/https://github.com/instant-high/deoldify-onnx/releases/download/deoldify-onnx/deoldify.onnx',
    'https://github.com/instant-high/deoldify-onnx/releases/download/deoldify-onnx/deoldify.onnx',
  ];

  /// DeOldify int8 轻量版镜像
  static const List<String> _int8ModelUrls = [
    'https://ghproxy.net/https://github.com/Kiastr/AiColorize/releases/download/models/deoldify_int8.onnx',
    'https://github.com/Kiastr/AiColorize/releases/download/models/deoldify_int8.onnx',
  ];

  /// DDColor paper-tiny int8（momoapps/optimix-models，weight-only per-channel INT8，
  /// 算子为 DequantizeLinear/LayerNormalization/Einsum/Erf，不含 ConvInteger）
  static const List<String> _ddcolorUrls = [
    'https://hf-mirror.com/momoapps/optimix-models/resolve/main/ddcolor-paper-tiny-int8.onnx',
    'https://huggingface.co/momoapps/optimix-models/resolve/main/ddcolor-paper-tiny-int8.onnx',
  ];

  /// 漫画专用 manga-colorization-v2 int8（lookx2/manga-colorization）
  static const List<String> _mangaUrls = [
    'https://hf-mirror.com/lookx2/manga-colorization/resolve/main/manga-colorizer-int8.onnx',
    'https://huggingface.co/lookx2/manga-colorization/resolve/main/manga-colorizer-int8.onnx',
  ];

  /// 漫画 manga-colorization-v2 fp32（ifritraen/manga-colorization-v2-fp32，123MB）
  /// 输出值域 [0,1]（与 int8 版的 [-1,1] 不同，原生端按 min/max 自适应）。
  static const List<String> _mangaFp32Urls = [
    'https://hf-mirror.com/ifritraen/manga-colorization-v2-fp32/resolve/main/manga_colorization_v2_fp32.onnx',
    'https://huggingface.co/ifritraen/manga-colorization-v2-fp32/resolve/main/manga_colorization_v2_fp32.onnx',
  ];

  /// 漫画 manga-colorization-v2 fp16（Faridzar/manga-colorization-v2-onnx，61.6MB）
  /// 输出值域 [0,1]。
  static const List<String> _mangaFp16Urls = [
    'https://hf-mirror.com/Faridzar/manga-colorization-v2-onnx/resolve/main/manga-colorize-fp16.onnx',
    'https://huggingface.co/Faridzar/manga-colorization-v2-onnx/resolve/main/manga-colorize-fp16.onnx',
  ];

  /// 可选模型变体（设置页与阅读器调色面板切换；不同变体对应不同原生推理管线）
  static const List<ColorizationModelVariant> modelVariants = [
    ColorizationModelVariant(
      id: 'mlc-v6',
      label: 'MLC-v6 新模型 (182MB, 推荐·更快更准)',
      type: 'mlc_v6',
      fileName: 'mlc_v6_generator.onnx',
      urls: _mlcV6Urls,
      minSize: 120 * 1024 * 1024,
      sizeHintMB: 182,
    ),
    ColorizationModelVariant(
      id: 'colorunet-61m',
      label: 'ColorUNet-61M 轻量新模型 (63MB, 淡雅/密网点)',
      type: 'colorunet',
      fileName: 'colorunet_manga_61m_fp16.onnx',
      urls: _colorUnetUrls,
      minSize: 40 * 1024 * 1024,
      sizeHintMB: 63,
    ),
    ColorizationModelVariant(
      id: 'manga-int8',
      label: '漫画上色 v2 int8 (33MB, 旧版)',
      type: 'manga',
      fileName: 'manga_colorizer_int8.onnx',
      urls: _mangaUrls,
      minSize: 20 * 1024 * 1024,
      sizeHintMB: 33,
    ),
    ColorizationModelVariant(
      id: 'manga-fp16',
      label: '漫画上色 fp16 (62MB, 更细)',
      type: 'manga',
      fileName: 'manga_colorize_fp16.onnx',
      urls: _mangaFp16Urls,
      minSize: 40 * 1024 * 1024,
      sizeHintMB: 62,
    ),
    ColorizationModelVariant(
      id: 'manga-fp32',
      label: '漫画上色 fp32 (123MB, 最高精度)',
      type: 'manga',
      fileName: 'manga_colorization_v2_fp32.onnx',
      urls: _mangaFp32Urls,
      minSize: 80 * 1024 * 1024,
      sizeHintMB: 123,
    ),
    ColorizationModelVariant(
      id: 'ddcolor-int8',
      label: 'DDColor int8 (57MB, 通用)',
      type: 'ddcolor',
      fileName: 'ddcolor_tiny_int8.onnx',
      urls: _ddcolorUrls,
      minSize: 30 * 1024 * 1024,
      sizeHintMB: 57,
    ),
    ColorizationModelVariant(
      id: 'deoldify',
      label: 'DeOldify Artistic',
      type: 'deoldify',
      fileName: modelFileName,
      urls: _defaultModelUrls,
      minSize: expectedFileSize ~/ 2,
      sizeHintMB: 243,
    ),
    ColorizationModelVariant(
      id: 'deoldify-int8',
      label: 'DeOldify int8 (轻量, 实验性)',
      type: 'deoldify',
      fileName: 'deoldify_int8.onnx',
      urls: _int8ModelUrls,
      minSize: _validModelMinSize,
      sizeHintMB: 61,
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

  /// 获取当前选中变体生效的镜像 URL 列表（懒加载 + 持久化）
  static Future<List<String>> getModelUrls() async {
    final key = _urlsKey;
    if (!_modelUrls.containsKey(key)) {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(key);
      _modelUrls[key] = (saved != null && saved.isNotEmpty)
          ? List.from(saved)
          : List.from(_variant.urls);
    }
    return List.from(_modelUrls[key]!);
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

  /// 解析实际生效的 (modelPath, modelType, variantId)（支持单本覆盖；若覆盖变体未下载则回退全局）
  static Future<(String, String, String)?> resolveActiveModel({
    String? variantOverride,
  }) async {
    final dir = await getApplicationSupportDirectory();
    if (variantOverride != null && variantOverride.isNotEmpty) {
      final v = variantById(variantOverride);
      final f = File(path.join(dir.path, v.fileName));
      if (await f.exists() && await f.length() > _validModelMinSize) {
        return (f.path, v.type, v.id);
      }
    }
    final p = await ensureModelAvailable();
    if (p == null) return null;
    if (await isCustomModelActive()) {
      final t = await getCustomModelType();
      await getSelectedVariant();
      return (p, (t != null && t.isNotEmpty) ? t : _variant.type, 'custom');
    }
    await getSelectedVariant();
    return (p, _variant.type, _variant.id);
  }

  /// 回退到内置（下载）模型：删除自选模型文件，清空自选状态。
  static Future<void> clearCustomModelSelection() async {
    final dir = await getApplicationSupportDirectory();
    final targetFile = File(path.join(dir.path, customModelFileName));
    if (await targetFile.exists()) {
      await targetFile.delete();
    }
    _cachedModelPath = null;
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

  /// 当前选中的模型变体
  static Future<String> getSelectedVariant() async {
    final prefs = await SharedPreferences.getInstance();
    _selectedVariant = prefs.getString(_variantKey) ?? defaultVariantId;
    return _selectedVariant;
  }

  /// 设置选中的模型变体（切换后缓存路径失效，需重新解析）
  static Future<void> setSelectedVariant(String id) async {
    _selectedVariant = id;
    _cachedModelPath = null;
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
