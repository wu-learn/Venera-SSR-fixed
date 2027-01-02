part of 'reader.dart';

/// 阅读器底部悬浮菜单弹出的「单本漫画 AI 上色实时调色面板」（v11 紧凑三页签版）。
///
/// 特点：
///  1) 任何调整都自动绑定到当前漫画（comicSpecificSettings），之后翻到的所有页面及下次打开都自动沿用；
///  2) 紧凑三页签（画风与肤色 | 精细调色 | 画质与模型），最大高度仅占屏 44%，调色时上方留出近 60% 漫画画面实时对比；
///  3) 原生层缓存了当前页的 AI 低分预测图，拖动滑块或切换画风/肤色色卡时跳过 ONNX，~40ms 瞬时刷新预览。
class _ColorizationTuningSheet extends StatefulWidget {
  const _ColorizationTuningSheet({
    required this.comicId,
    required this.comicSource,
    required this.onRefresh,
  });

  final String comicId;
  final String comicSource;
  final VoidCallback onRefresh;

  @override
  State<_ColorizationTuningSheet> createState() =>
      _ColorizationTuningSheetState();
}

class _ColorizationTuningSheetState extends State<_ColorizationTuningSheet> {
  late bool _enabled;
  late String _stylePreset;
  late String _skinPreset;
  late double _styleStrength;
  late double _saturation;
  late double _warmth;
  late double _toneLift;
  late double _inkMultiply;
  late int _longSide;
  late String _variantOverride;
  late bool _enableSam;

  Set<String> _downloadedIds = {};
  bool _hasAnyModel = false;
  bool _samDownloaded = false;
  bool _samDownloading = false;
  double _samProgress = 0.0;
  String? _liveHint;
  Timer? _hintTimer;
  int _activeTab = 0;

  String get _cid => widget.comicId;
  String get _src => widget.comicSource;

  @override
  void initState() {
    super.initState();
    _loadFromSettings();
    _loadAsyncStatus();
  }

  @override
  void dispose() {
    _hintTimer?.cancel();
    super.dispose();
  }

  void _flashHint(String msg) {
    _hintTimer?.cancel();
    if (!mounted) return;
    setState(() => _liveHint = msg);
    _hintTimer = Timer(const Duration(milliseconds: 1100), () {
      if (mounted) setState(() => _liveHint = null);
    });
  }

  void _loadFromSettings() {
    dynamic g(String k) => appdata.settings.getReaderSetting(_cid, _src, k);
    _enabled = g('enableColorization') == true;
    _stylePreset = (g('colorizationStylePreset') as String?) ?? 'cover';
    _skinPreset = (g('colorizationSkinPreset') as String?) ?? 'auto';
    _styleStrength = (g('colorizationStyleStrength') as num?)?.toDouble() ?? 0.75;
    _saturation = (g('colorizationSaturation') as num?)?.toDouble() ?? 0.94;
    _warmth = (g('colorizationWarmth') as num?)?.toDouble() ?? 0.0;
    _toneLift = (g('colorizationToneLift') as num?)?.toDouble() ?? 0.15;
    _inkMultiply = (g('colorizationInkMultiply') as num?)?.toDouble() ?? 0.90;
    _longSide = (g('colorizationLongSide') as num?)?.toInt() ?? 512;
    _variantOverride = (g('colorizationVariantOverride') as String?) ?? '';
    _enableSam = g('colorizationEnableSam') != false;
  }

  Future<void> _loadAsyncStatus() async {
    final downloaded = await ColorizationModelManager.getDownloadedVariants();
    final anyAvail = await ColorizationService.instance.checkModelAvailable(
      variantOverride: _variantOverride,
    );
    final samReady = await ColorizationModelManager.isSamModelDownloaded;
    if (mounted) {
      setState(() {
        _downloadedIds = downloaded.map((v) => v.id).toSet();
        _hasAnyModel = anyAvail;
        _samDownloaded = samReady;
      });
    }
  }

  Future<void> _downloadSamInReader() async {
    if (_samDownloading) return;
    setState(() {
      _samDownloading = true;
      _samProgress = 0.0;
    });
    try {
      await ColorizationModelManager.downloadSamModel(
        onProgress: (p) {
          if (mounted) setState(() => _samProgress = p);
        },
      );
      if (mounted) {
        setState(() {
          _samDownloaded = true;
          _enableSam = true;
        });
      }
      appdata.settings['colorizationEnableSam'] = true;
      _applySetting('colorizationEnableSam', true);
    } catch (e) {
      if (mounted) {
        context.showMessage(message: '语义包下载失败: $e');
      }
    } finally {
      if (mounted) setState(() => _samDownloading = false);
    }
  }

  void _triggerReload() {
    ColorizationService.instance.cancelLowPriorityPrefetches();
    // 不再全局清空 PaintingBinding.instance.imageCache（避免把首页/书架/详情页封面缓存全部打空），
    // 通过递增 colorRevision 精确触发当前阅读器页面的无闪烁热刷新（命中原生 6 页 rawPredCache ~30ms 秒刷）
    ColorizationService.instance.bumpRevision();
    widget.onRefresh();
    _flashHint('已应用到本书 · 瞬时重绘');
  }

  void _applySetting(String key, dynamic value, {bool triggerReload = true}) {
    appdata.settings.setEnabledComicSpecificSettings(_cid, _src, true);
    appdata.settings.setReaderSetting(_cid, _src, key, value);
    appdata.saveData();
    if (triggerReload) {
      _triggerReload();
    }
  }

  void _applyMultiple(Map<String, dynamic> updates) {
    appdata.settings.setEnabledComicSpecificSettings(_cid, _src, true);
    updates.forEach((k, v) {
      appdata.settings.setReaderSetting(_cid, _src, k, v);
    });
    appdata.saveData();
    _triggerReload();
  }

  void _resetComicColorSettings() {
    final defaults = <String, dynamic>{
      'colorizationStylePreset': 'cover',
      'colorizationSkinPreset': 'auto',
      'colorizationStyleStrength': 0.75,
      'colorizationSaturation': 0.94,
      'colorizationWarmth': 0.0,
      'colorizationToneLift': 0.15,
      'colorizationInkMultiply': 0.90,
      'colorizationLongSide': 512,
      'colorizationVariantOverride': '',
      'colorizationEnableSam': true,
    };
    setState(() {
      _stylePreset = 'cover';
      _skinPreset = 'auto';
      _styleStrength = 0.75;
      _saturation = 0.94;
      _warmth = 0.0;
      _toneLift = 0.15;
      _inkMultiply = 0.90;
      _longSide = 512;
      _variantOverride = '';
      _enableSam = true;
    });
    _applyMultiple(defaults);
  }

  void _saveAsGlobalDefault() {
    appdata.settings['colorizationStylePreset'] = _stylePreset;
    appdata.settings['colorizationSkinPreset'] = _skinPreset;
    appdata.settings['colorizationStyleStrength'] = _styleStrength;
    appdata.settings['colorizationSaturation'] = _saturation;
    appdata.settings['colorizationWarmth'] = _warmth;
    appdata.settings['colorizationToneLift'] = _toneLift;
    appdata.settings['colorizationInkMultiply'] = _inkMultiply;
    appdata.settings['colorizationLongSide'] = _longSide;
    appdata.settings['colorizationVariantOverride'] = _variantOverride;
    appdata.settings['colorizationEnableSam'] = _enableSam;
    appdata.saveData();
    if (mounted) {
      context.showMessage(message: '已保存为所有漫画的默认调色参数');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final maxH = MediaQuery.of(context).size.height * 0.40;

    Widget segTab(int idx, String label) {
      final on = _activeTab == idx;
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => setState(() => _activeTab = idx),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.symmetric(vertical: 6),
            decoration: BoxDecoration(
              color: on ? cs.surface : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Center(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                  color: on ? cs.onSurface : cs.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      constraints: BoxConstraints(maxHeight: maxH),
      decoration: BoxDecoration(
        color: cs.surface.withValues(alpha: 0.97),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            Container(
              width: 34,
              height: 4,
              decoration: BoxDecoration(
                color: cs.onSurfaceVariant.withValues(alpha: 0.25),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 6, 12, 4),
              child: Row(
                children: [
                  const Text(
                    'AI 上色',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (_liveHint != null) ...[
                    const SizedBox(width: 8),
                    Text(
                      '已应用',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                  const Spacer(),
                  Switch(
                    value: _enabled,
                    onChanged: (v) async {
                      if (v && !_hasAnyModel) {
                        context.showMessage(message: '请先下载上色模型');
                        return;
                      }
                      setState(() => _enabled = v);
                      if (v) {
                        ColorizationService.instance.prefetchPalette(_cid, _src);
                      }
                      _applySetting('enableColorization', v);
                    },
                  ),
                ],
              ),
            ),
            Container(
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: cs.surfaceContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  segTab(0, '画风'),
                  segTab(1, '调色'),
                  segTab(2, '模型'),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_activeTab == 0) ...[
                      _sectionTitle('画风'),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: ColorizationPresets.styles.map((s) {
                          final selected = _stylePreset == s.id;
                          return ChoiceChip(
                            label: Text(s.label, style: const TextStyle(fontSize: 12)),
                            selected: selected,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) {
                              setState(() => _stylePreset = s.id);
                              _applySetting('colorizationStylePreset', s.id);
                            },
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: 12),
                      _sectionTitle('肤色'),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: ColorizationPresets.skins.map((sk) {
                          final selected = _skinPreset == sk.id;
                          return ChoiceChip(
                            visualDensity: VisualDensity.compact,
                            selected: selected,
                            label: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 9,
                                  height: 9,
                                  decoration: BoxDecoration(
                                    color: Color(sk.previewColors[1]),
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Text(sk.label, style: const TextStyle(fontSize: 12)),
                              ],
                            ),
                            onSelected: (_) {
                              setState(() => _skinPreset = sk.id);
                              _applySetting('colorizationSkinPreset', sk.id);
                            },
                          );
                        }).toList(),
                      ),
                      if (_stylePreset != 'original') ...[
                        const SizedBox(height: 8),
                        _sliderRow(
                          label: '强度',
                          value: _styleStrength,
                          min: 0.0,
                          max: 1.0,
                          display: '${(_styleStrength * 100).round()}%',
                          onChanged: (v) => setState(() => _styleStrength = v),
                          onChangeEnd: (v) =>
                              _applySetting('colorizationStyleStrength', v),
                        ),
                      ],
                    ] else if (_activeTab == 1) ...[
                      _sliderRow(
                        label: '饱和度',
                        value: _saturation,
                        min: 0.20,
                        max: 1.60,
                        display: _saturation.toStringAsFixed(2),
                        onChanged: (v) => setState(() => _saturation = v),
                        onChangeEnd: (v) =>
                            _applySetting('colorizationSaturation', v),
                      ),
                      _sliderRow(
                        label: '亮度',
                        value: _toneLift,
                        min: -0.30,
                        max: 0.70,
                        display: '${(_toneLift * 100).round()}%',
                        onChanged: (v) => setState(() => _toneLift = v),
                        onChangeEnd: (v) =>
                            _applySetting('colorizationToneLift', v),
                      ),
                      _sliderRow(
                        label: '色温',
                        value: _warmth,
                        min: -25.0,
                        max: 25.0,
                        display: _warmth >= 0
                            ? '+${_warmth.round()}'
                            : '${_warmth.round()}',
                        onChanged: (v) => setState(() => _warmth = v),
                        onChangeEnd: (v) =>
                            _applySetting('colorizationWarmth', v),
                      ),
                      _sliderRow(
                        label: '墨线',
                        value: _inkMultiply,
                        min: 0.0,
                        max: 1.0,
                        display: '${(_inkMultiply * 100).round()}%',
                        onChanged: (v) => setState(() => _inkMultiply = v),
                        onChangeEnd: (v) =>
                            _applySetting('colorizationInkMultiply', v),
                      ),
                    ] else ...[
                      _sectionTitle('清晰度'),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        children: [
                          for (final item in const [
                            (384, '极速'),
                            (512, '均衡'),
                            (640, '精细'),
                          ])
                            ChoiceChip(
                              label: Text(item.$2, style: const TextStyle(fontSize: 12)),
                              selected: _longSide == item.$1,
                              visualDensity: VisualDensity.compact,
                              onSelected: (_) {
                                setState(() => _longSide = item.$1);
                                _applySetting('colorizationLongSide', item.$1);
                              },
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      _sectionTitle('语义增强'),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          ChoiceChip(
                            label: const Text('极速', style: TextStyle(fontSize: 12)),
                            selected: !_enableSam || !_samDownloaded,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) {
                              setState(() => _enableSam = false);
                              _applySetting('colorizationEnableSam', false);
                            },
                          ),
                          ChoiceChip(
                            label: Text(
                              _samDownloading
                                  ? '下载中 ${(_samProgress * 100).round()}%'
                                  : (_samDownloaded
                                      ? 'SAM 2.1'
                                      : 'SAM 2.1 · 下载 29MB'),
                              style: const TextStyle(fontSize: 12),
                            ),
                            selected: _enableSam && _samDownloaded,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) {
                              if (_samDownloading) return;
                              if (!_samDownloaded) {
                                _downloadSamInReader();
                                return;
                              }
                              setState(() => _enableSam = true);
                              _applySetting('colorizationEnableSam', true);
                            },
                          ),
                        ],
                      ),
                      if (_samDownloading) ...[
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(value: _samProgress),
                        ),
                      ],
                      const SizedBox(height: 12),
                      _sectionTitle('模型'),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          ChoiceChip(
                            label: const Text('默认', style: TextStyle(fontSize: 12)),
                            selected: _variantOverride.isEmpty,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) {
                              setState(() => _variantOverride = '');
                              _applySetting('colorizationVariantOverride', '');
                            },
                          ),
                          for (final v in ColorizationModelManager.modelVariants)
                            ChoiceChip(
                              label: Text(
                                '${v.id == 'mlc-v6' ? 'MLC-v6' : 'ColorUNet'}'
                                '${_downloadedIds.contains(v.id) ? '' : ' · 未下载'}',
                                style: const TextStyle(fontSize: 12),
                              ),
                              selected: _variantOverride == v.id,
                              visualDensity: VisualDensity.compact,
                              onSelected: (_) {
                                if (!_downloadedIds.contains(v.id)) {
                                  Navigator.of(context).pop();
                                  context.to(() => const ColorizationSettings());
                                  return;
                                }
                                setState(() => _variantOverride = v.id);
                                _applySetting('colorizationVariantOverride', v.id);
                              },
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          TextButton(
                            onPressed: _resetComicColorSettings,
                            child: const Text('重置', style: TextStyle(fontSize: 12.5)),
                          ),
                          TextButton(
                            onPressed: _saveAsGlobalDefault,
                            child: const Text('设为默认', style: TextStyle(fontSize: 12.5)),
                          ),
                          const Spacer(),
                          TextButton(
                            onPressed: () {
                              Navigator.of(context).pop();
                              context.to(() => const ColorizationSettings());
                            },
                            child: const Text('模型管理', style: TextStyle(fontSize: 12.5)),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionTitle(String text) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: Theme.of(context).colorScheme.primary,
      ),
    );
  }

  Widget _sliderRow({
    required String label,
    required double value,
    required double min,
    required double max,
    required String display,
    required ValueChanged<double> onChanged,
    required ValueChanged<double> onChangeEnd,
  }) {
    return SizedBox(
      height: 36,
      child: Row(
        children: [
          SizedBox(
            width: 60,
            child: Text(label, style: const TextStyle(fontSize: 12)),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2.5,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
              ),
              child: Slider(
                value: value.clamp(min, max),
                min: min,
                max: max,
                onChanged: onChanged,
                onChangeEnd: onChangeEnd,
              ),
            ),
          ),
          SizedBox(
            width: 50,
            child: Text(
              display,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
