part of 'settings_page.dart';

/// 图像上色设置页
///
/// 参考 Anime4K 设置页的模式。提供开关、强度调节和模型管理。
class ColorizationSettings extends StatefulWidget {
  const ColorizationSettings({super.key});

  @override
  State<ColorizationSettings> createState() => _ColorizationSettingsState();
}

class _ColorizationSettingsState extends State<ColorizationSettings> {
  bool _isModelDownloaded = false;
  bool _isDownloading = false;
  double _downloadProgress = 0.0;
  String _status = '';
  String? _customModelName;
  List<String> _modelUrls = [];
  bool _usingCustom = false;
  String _selectedVariant = ColorizationModelManager.defaultVariantId;
  Map<String, bool> _variantDownloaded = {};
  bool _isSamDownloaded = false;
  bool _isSamDownloading = false;
  double _samDownloadProgress = 0.0;
  String _samStatus = '';
  int _cacheBytes = 0;

  @override
  void initState() {
    super.initState();
    _refreshModelStatus();
  }

  Future<void> _refreshModelStatus() async {
    final usingCustom = await ColorizationModelManager.isCustomModelActive();
    final customName = await ColorizationModelManager.getCustomModelName();
    final variant = await ColorizationModelManager.getSelectedVariant();
    final urls = await ColorizationModelManager.getModelUrls();
    final downloaded = await ColorizationModelManager.isModelDownloaded;
    final samDownloaded = await ColorizationModelManager.isSamModelDownloaded;
    final cacheBytes = await ColorizationService.instance.getCacheSize();
    final statusMap = <String, bool>{};
    for (final v in ColorizationModelManager.modelVariants) {
      statusMap[v.id] = await ColorizationModelManager.isVariantDownloaded(v.id);
    }
    if (mounted) {
      setState(() {
        _customModelName = customName;
        _modelUrls = urls;
        _isModelDownloaded = downloaded;
        _isSamDownloaded = samDownloaded;
        _usingCustom = usingCustom;
        _selectedVariant = variant;
        _variantDownloaded = statusMap;
        _cacheBytes = cacheBytes;
      });
    }
  }

  Future<void> _downloadSamModel() async {
    if (_isSamDownloading) return;
    setState(() {
      _isSamDownloading = true;
      _samDownloadProgress = 0.0;
      _samStatus = '准备下载...';
    });
    try {
      await ColorizationModelManager.downloadSamModel(
        onProgress: (p) {
          if (mounted) {
            setState(() {
              _samDownloadProgress = p;
              _samStatus = '下载中 ${(p * 100).toStringAsFixed(0)}%';
            });
          }
        },
        onStatus: (s) {
          if (mounted) setState(() => _samStatus = s);
        },
      );
      appdata.settings['colorizationEnableSam'] = true;
      appdata.saveData();
      await ColorizationService.instance.resetNativeSession();
      ColorizationService.instance.bumpRevision();
      ComicImage.clear();
      if (mounted) {
        context.showMessage(message: 'SAM 2.1 语义包已就绪');
      }
    } catch (e) {
      if (mounted) {
        context.showMessage(message: '语义包下载失败: $e');
      }
    } finally {
      _isSamDownloading = false;
      await _refreshModelStatus();
      if (mounted) {
        setState(() {
          _samStatus = _isSamDownloaded ? '' : _samStatus;
        });
      }
    }
  }

  Future<void> _deleteSamModel() async {
    await ColorizationModelManager.clearSamModel();
    await ColorizationService.instance.resetNativeSession();
    ColorizationService.instance.bumpRevision();
    ComicImage.clear();
    await _refreshModelStatus();
    if (mounted) {
      context.showMessage(message: '已删除 SAM 2.1 语义包');
    }
  }

  Future<void> _downloadModel() async {
    if (_isDownloading) return;
    setState(() {
      _isDownloading = true;
      _downloadProgress = 0.0;
      _status = 'Preparing...';
    });

    try {
      await ColorizationModelManager.downloadModel(
        variant: _selectedVariant,
        onProgress: (progress) {
          if (mounted) {
            setState(() {
              _downloadProgress = progress;
              _status = 'Downloading ${(progress * 100).toStringAsFixed(1)}%';
            });
          }
        },
        onStatus: (status) {
          if (mounted) {
            setState(() {
              _status = status;
            });
          }
        },
      );
      if (mounted) {
        context.showMessage(message: "Model downloaded".tl);
      }
    } catch (e) {
      if (mounted) {
        context.showMessage(message: "Download failed: @e".tlParams({'e': e.toString()}));
      }
    } finally {
      _isDownloading = false;
      // 模型文件已变更，失效原生会话缓存、递增版本号并刷新服务路径缓存
      await ColorizationService.instance.resetNativeSession();
      await ColorizationService.instance.checkModelAvailable();
      ColorizationService.instance.bumpRevision();
      await _refreshModelStatus();
      if (mounted) {
        setState(() {
          if (_isModelDownloaded) {
            _status = 'Ready';
          } else {
            _status = '';
          }
        });
      }
    }
  }

  Future<void> _deleteModel() async {
    await ColorizationModelManager.clearModel();
    await ColorizationService.instance.clearCache();
    // 让服务感知模型已删除（重置 _modelPath，校验文件不存在）
    await ColorizationService.instance.resetNativeSession();
    await ColorizationService.instance.checkModelAvailable();
    ColorizationService.instance.bumpRevision();
    await _refreshModelStatus();
    if (mounted) {
      context.showMessage(message: "Model deleted".tl);
      setState(() {
        _status = '';
        _downloadProgress = 0.0;
      });
    }
  }

  /// 选择本地 .onnx 模型文件（优先级高于内置下载模型）
  ///
  /// 自选模型落到独立槽位 custom_model.onnx（不覆盖变体模型），并自动探测推理类型：
  /// 5 通道 → manga，3 通道 + 2 输出通道 → ddcolor，3 通道 + 3 输出通道 → deoldify。
  Future<void> _pickLocalModel() async {
    try {
      final xFile = await file_selector.openFile(
        acceptedTypeGroups: <file_selector.XTypeGroup>[
          file_selector.XTypeGroup(
            label: 'ONNX Model',
            extensions: ['onnx'],
          ),
        ],
      );
      if (xFile == null) return;
      if (!xFile.name.toLowerCase().endsWith('.onnx')) {
        if (mounted) context.showMessage(message: "Please select a .onnx file".tl);
        return;
      }

      final uri = xFile.path; // Android: content URI；桌面: 真实文件路径
      final dir = await getApplicationSupportDirectory();
      final targetPath =
          path.join(dir.path, ColorizationModelManager.customModelFileName);
      final tempPath = '$targetPath.tmp';

      int written = 0;
      try {
        // Android 优先走原生 ContentResolver 64KB 分块拷贝（content URI 下 openRead 不可靠）；
        // 桌面端没有该通道（MissingPluginException），回退到 Dart 侧流式拷贝。
        written = await ColorizationService.instance.copyUriTo(uri, tempPath);
      } on MissingPluginException {
        written = await _copyFileDart(uri, tempPath);
      } catch (e) {
        if (mounted) {
          context.showMessage(
            message: "Failed to copy file: @e".tlParams({'e': e.toString()}),
          );
        }
        return;
      }

      if (written < ColorizationModelManager.validModelMinSize) {
        await File(tempPath).delete().catchError((_) => File(tempPath));
        if (mounted) context.showMessage(message: "File too small, invalid model".tl);
        return;
      }

      await File(tempPath).rename(targetPath);

      // 探测模型应使用的推理类型（失败则回退当前变体类型）
      final probedType = await ColorizationService.instance.probeModel(targetPath);
      final fallbackType =
          ColorizationModelManager.variantById(_selectedVariant).type;

      // 记账为自选模型 + 失效原生会话缓存 + 清空上色缓存 + 通知阅读器重绘
      await ColorizationModelManager.markCustomModelActive(
        xFile.name,
        type: probedType ?? fallbackType,
      );
      await ColorizationService.instance.resetNativeSession();
      await ColorizationService.instance.clearCache();
      await ColorizationService.instance.checkModelAvailable();
      ColorizationService.instance.bumpRevision();
      await _refreshModelStatus();
      if (mounted) {
        context.showMessage(
          message: "Custom model selected (@t)".tlParams({'t': probedType ?? fallbackType}),
        );
      }
    } catch (e) {
      if (mounted) {
        context.showMessage(
          message: "Failed to pick file: @e".tlParams({'e': e.toString()}),
        );
      }
    }
  }

  /// Dart 侧流式拷贝（桌面端回退路径）：64KB 分块，不把整个模型读进内存。
  Future<int> _copyFileDart(String srcPath, String destPath) async {
    final src = File(srcPath);
    if (!await src.exists()) {
      throw Exception('Source file not found: $srcPath');
    }
    final dest = File(destPath);
    await dest.parent.create(recursive: true);
    final sink = dest.openWrite();
    int total = 0;
    await for (final chunk in src.openRead()) {
      sink.add(chunk);
      total += chunk.length;
    }
    await sink.close();
    return total;
  }

  /// 清除自选模型，回退到内置（下载）模型
  Future<void> _clearCustomModel() async {
    await ColorizationModelManager.clearCustomModelSelection();
    await ColorizationService.instance.resetNativeSession();
    await ColorizationService.instance.checkModelAvailable();
    ColorizationService.instance.bumpRevision();
    await _refreshModelStatus();
    if (mounted) context.showMessage(message: "Reverted to built-in model".tl);
  }

  /// 添加一个自定义镜像 URL
  Future<void> _addMirrorUrl() async {
    await showInputDialog(
      context: context,
      title: "Add Mirror URL".tl,
      hintText: "https://.../model.onnx",
      confirmText: "Add".tl,
      onConfirm: (url) async {
        await ColorizationModelManager.addModelUrl(url);
        await _refreshModelStatus();
        return null as Object?;
      },
    );
  }

  /// 删除指定下标的镜像 URL
  Future<void> _removeMirrorUrl(int index) async {
    await ColorizationModelManager.removeModelUrlAt(index);
    await _refreshModelStatus();
  }

  @override
  Widget build(BuildContext context) {
    final cs = context.colorScheme;
    final cacheMB = (_cacheBytes / (1024 * 1024)).toStringAsFixed(1);

    return SmoothCustomScrollView(
      slivers: [
        SliverAppbar(title: Text("Colorization".tl)),
        _SwitchSetting(
          title: "Enable Image Colorization".tl,
          subtitle: _isModelDownloaded ? "已就绪" : "请先下载模型",
          settingKey: "enableColorization",
        ).toSliver(),
        _SliderSetting(
          title: "Colorization Intensity".tl,
          settingsIndex: "colorizationIntensity",
          min: 0.3,
          max: 1.2,
          interval: 0.05,
        ).toSliver(),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
            child: Text(
              "模型",
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Material(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final v in ColorizationModelManager.modelVariants) ...[
                      Builder(builder: (context) {
                        final selected = !_usingCustom && _selectedVariant == v.id;
                        final isDl = _variantDownloaded[v.id] == true;
                        final isMlc = v.id == 'mlc-v6';
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () async {
                              if (_isDownloading) return;
                              if (_usingCustom) {
                                await ColorizationModelManager
                                    .clearCustomModelSelection();
                              }
                              await ColorizationModelManager.setSelectedVariant(
                                v.id,
                              );
                              await ColorizationService.instance.resetNativeSession();
                              await ColorizationService.instance.clearCache();
                              await ColorizationService.instance.checkModelAvailable();
                              ColorizationService.instance.bumpRevision();
                              ComicImage.clear();
                              await _refreshModelStatus();
                            },
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 160),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 11,
                              ),
                              decoration: BoxDecoration(
                                color: selected
                                    ? cs.surfaceContainer
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: selected
                                      ? cs.onSurface.withValues(alpha: 0.25)
                                      : cs.outlineVariant.withValues(alpha: 0.25),
                                  width: selected ? 1.0 : 0.6,
                                ),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    selected
                                        ? Icons.radio_button_checked_rounded
                                        : Icons.radio_button_off_rounded,
                                    size: 19,
                                    color: selected
                                        ? cs.onSurface
                                        : cs.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 11),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          isMlc ? 'MLC-v6' : 'ColorUNet',
                                          style: const TextStyle(
                                            fontSize: 14.5,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          isMlc
                                              ? '高画质 · 182 MB'
                                              : '极速 · 126 MB',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: cs.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Text(
                                    isDl ? '已下载' : '未下载',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: isDl
                                          ? cs.primary
                                          : cs.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      }),
                    ],
                    if (_status.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        _status,
                        style: TextStyle(color: cs.primary, fontSize: 12),
                      ),
                    ],
                    if (_isDownloading) ...[
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(value: _downloadProgress),
                      ),
                    ],
                    const SizedBox(height: 6),
                    if (!_usingCustom)
                      Row(
                        children: [
                          if (!_isModelDownloaded)
                            Expanded(
                              child: FilledButton(
                                onPressed:
                                    _isDownloading ? null : _downloadModel,
                                child: Text(
                                  _isDownloading ? '下载中...' : '下载模型',
                                ),
                              ),
                            ),
                          if (_isModelDownloaded)
                            Expanded(
                              child: OutlinedButton(
                                onPressed: _deleteModel,
                                child: const Text('删除当前模型'),
                              ),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
            child: Material(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'SAM 2.1 语义增强',
                                style: TextStyle(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                _isSamDownloaded
                                    ? '29 MB · 精准区分身体与衣物'
                                    : '29 MB · 需配合 MLC-v6 使用',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (_isSamDownloaded) ...[
                          Switch(
                            value: appdata.settings['colorizationEnableSam'] != false,
                            onChanged: (v) async {
                              appdata.settings['colorizationEnableSam'] = v;
                              appdata.saveData();
                              if (!v) {
                                await ColorizationService.instance.resetNativeSession();
                              }
                              ColorizationService.instance.bumpRevision();
                              ComicImage.clear();
                              setState(() {});
                            },
                          ),
                          IconButton(
                            tooltip: '删除语义包',
                            icon: Icon(
                              Icons.delete_outline_rounded,
                              size: 20,
                              color: cs.onSurfaceVariant,
                            ),
                            onPressed: _deleteSamModel,
                          ),
                        ] else
                          FilledButton.tonal(
                            onPressed: _isSamDownloading ? null : _downloadSamModel,
                            child: Text(_isSamDownloading ? '下载中...' : '下载 29MB'),
                          ),
                      ],
                    ),
                    if (_samStatus.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        _samStatus,
                        style: TextStyle(color: cs.primary, fontSize: 12),
                      ),
                    ],
                    if (_isSamDownloading) ...[
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(value: _samDownloadProgress),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
            child: Material(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: ListTile(
                title: const Text(
                  '上色缓存',
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  '$cacheMB MB',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                trailing: TextButton(
                  onPressed: () async {
                    await ColorizationService.instance.clearCache();
                    ColorizationService.instance.bumpRevision();
                    await _refreshModelStatus();
                    if (mounted) {
                      context.showMessage(
                        message: "Colorization cache cleared".tl,
                      );
                    }
                  },
                  child: const Text('清理'),
                ),
              ),
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
            child: Material(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: ExpansionTile(
                shape: const Border(),
                collapsedShape: const Border(),
                title: const Text(
                  '高级选项',
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  _usingCustom
                      ? (_customModelName ?? '外部模型')
                      : '本地模型与镜像源',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                children: [
                  const Divider(height: 1),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Text(
                        "Custom Model File".tl,
                        style: const TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 13.5,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.orange.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          "实验性".tl,
                          style: TextStyle(
                            fontSize: 10,
                            color: Colors.orange.shade700,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      _usingCustom
                          ? "Using: ${_customModelName ?? 'custom model'}".tl
                          : "Select a local .onnx model to override the built-in one"
                              .tl,
                      style: TextStyle(
                        color: cs.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  if (!App.isAndroid) ...[
                    const SizedBox(height: 4),
                    Text(
                      "AI colorization / upscaling currently only runs on Android. On desktop the model file can be imported but inference is skipped."
                          .tl,
                      style: TextStyle(color: cs.error, fontSize: 12),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.tonalIcon(
                          onPressed: _pickLocalModel,
                          icon: const Icon(Icons.folder_open_rounded, size: 18),
                          label: Text("Select Model File".tl),
                        ),
                      ),
                      if (_usingCustom) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _clearCustomModel,
                            icon: const Icon(Icons.restore_rounded, size: 18),
                            label: Text("Use Built-in".tl),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 14),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      "Download Mirrors".tl,
                      style: TextStyle(
                        color: cs.primary,
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  for (final e in _modelUrls.asMap().entries)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Text(
                        '${e.key + 1}',
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      title: Text(
                        e.value,
                        style: const TextStyle(fontSize: 11.5),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline_rounded, size: 18),
                        onPressed: () => _removeMirrorUrl(e.key),
                      ),
                    ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _addMirrorUrl,
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: Text("Add Mirror URL".tl),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () async {
                            await ColorizationModelManager.resetModelUrls();
                            await _refreshModelStatus();
                          },
                          icon: const Icon(Icons.restart_alt_rounded, size: 18),
                          label: Text("Reset".tl),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 镜像 URL 列表项（与 anime4k.dart 共用）
class _MirrorUrlTile extends StatelessWidget {
  final int index;
  final String url;
  final void Function(int) onDelete;

  const _MirrorUrlTile({
    required this.index,
    required this.url,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    return SliverToBoxAdapter(
      child: ListTile(
        dense: true,
        leading: Text('${index + 1}'),
        title: Text(
          url,
          style: const TextStyle(fontSize: 12),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: IconButton(
          icon: const Icon(Icons.delete_outline, size: 20),
          onPressed: () => onDelete(index),
        ),
      ),
    );
  }
}
