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

  Set<String> _downloadedIds = {};
  bool _hasAnyModel = false;
  CoverPalette? _coverPalette;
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
  }

  Future<void> _loadAsyncStatus() async {
    final downloaded = await ColorizationModelManager.getDownloadedVariants();
    final anyAvail = await ColorizationService.instance.checkModelAvailable(
      variantOverride: _variantOverride,
    );
    var pal = ColorizationService.instance.getCachedPalette(_cid, _src);
    pal ??= await ColorizationService.instance.paletteForComic(_cid, _src);
    if (mounted) {
      setState(() {
        _downloadedIds = downloaded.map((v) => v.id).toSet();
        _hasAnyModel = anyAvail;
        _coverPalette = pal;
      });
    }
  }

  void _triggerReload() {
    ColorizationService.instance.cancelLowPriorityPrefetches();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    ColorizationService.instance.bumpRevision();
    widget.onRefresh();
    _flashHint('已应用到本书 · 正在重绘');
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
    appdata.saveData();
    if (mounted) {
      context.showMessage(message: '已保存为所有漫画的默认调色参数');
    }
  }

  String get _coverStatusText {
    if (!_hasAnyModel) return '尚未下载上色模型，切到「画质与模型」下载';
    final pal = _coverPalette;
    if (pal == null || !pal.isValid) return '封面为黑白或暂未加载 · 可选预设画风';
    if (pal.hasSkinCard) {
      return '已提取封面画风与肤色色卡 (L=${pal.lP50.round()}, C=${pal.cP65.round()})';
    }
    return '已提取封面三阶画风 (L=${pal.lP50.round()}, C=${pal.cP65.round()})';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final maxH = MediaQuery.of(context).size.height * 0.44;

    Widget segTab(int idx, String label) {
      final on = _activeTab == idx;
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(9),
          onTap: () => setState(() => _activeTab = idx),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.symmetric(vertical: 6),
            decoration: BoxDecoration(
              color: on ? cs.surface : Colors.transparent,
              borderRadius: BorderRadius.circular(9),
              boxShadow: on
                  ? [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.08),
                        blurRadius: 4,
                        offset: const Offset(0, 1),
                      ),
                    ]
                  : null,
            ),
            child: Center(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                  color: on ? cs.primary : cs.onSurfaceVariant,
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
        color: cs.surface.withValues(alpha: 0.96),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        border: Border(
          top: BorderSide(
            color: cs.outlineVariant.withValues(alpha: 0.42),
            width: 0.7,
          ),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.18),
            blurRadius: 20,
            offset: const Offset(0, -4),
          ),
        ],
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: cs.onSurfaceVariant.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 12, 6),
              child: Row(
                children: [
                  Icon(Icons.palette_rounded, size: 20, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Text(
                              'AI 上色调色',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: cs.primaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                _liveHint ?? '跟随当前漫画',
                                style: TextStyle(
                                  fontSize: 10,
                                  color: cs.onPrimaryContainer,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _coverStatusText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: _enabled,
                    onChanged: (v) async {
                      if (v && !_hasAnyModel) {
                        context.showMessage(message: '请先在模型管理中下载上色模型');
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
              margin: const EdgeInsets.fromLTRB(16, 2, 16, 8),
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(11),
              ),
              child: Row(
                children: [
                  segTab(0, '画风与肤色'),
                  segTab(1, '精细调色'),
                  segTab(2, '画质与模型'),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_activeTab == 0) ...[
                      _sectionTitle('画风风格（自动适配封面或手动切换）'),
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
                      if (_stylePreset == 'cover' &&
                          (_coverPalette == null || !_coverPalette!.isValid)) ...[
                        const SizedBox(height: 4),
                        Text(
                          '当前漫画无彩色封面，建议直接点选「清透水彩 / 粉彩柔光 / 冷峻电影」立刻看效果',
                          style: TextStyle(
                            fontSize: 11,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                      const SizedBox(height: 10),
                      _sectionTitle('肤色三阶色卡（亮 / 灰 / 暗）'),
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
                                for (final hex in sk.previewColors)
                                  Container(
                                    width: 8,
                                    height: 8,
                                    margin: const EdgeInsets.only(right: 2),
                                    decoration: BoxDecoration(
                                      color: Color(hex),
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: Colors.black26,
                                        width: 0.5,
                                      ),
                                    ),
                                  ),
                                const SizedBox(width: 3),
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
                        const SizedBox(height: 6),
                        _sliderRow(
                          label: '画风强度',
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
                        label: '暗部变浅',
                        value: _toneLift,
                        min: -0.30,
                        max: 0.70,
                        display: '${(_toneLift * 100).round()}%',
                        onChanged: (v) => setState(() => _toneLift = v),
                        onChangeEnd: (v) =>
                            _applySetting('colorizationToneLift', v),
                      ),
                      _sliderRow(
                        label: '色温冷暖',
                        value: _warmth,
                        min: -25.0,
                        max: 25.0,
                        display: _warmth >= 0
                            ? '+${_warmth.round()} 暖'
                            : '${_warmth.round()} 冷',
                        onChanged: (v) => setState(() => _warmth = v),
                        onChangeEnd: (v) =>
                            _applySetting('colorizationWarmth', v),
                      ),
                      _sliderRow(
                        label: '墨线叠底',
                        value: _inkMultiply,
                        min: 0.0,
                        max: 1.0,
                        display: '${(_inkMultiply * 100).round()}%',
                        onChanged: (v) => setState(() => _inkMultiply = v),
                        onChangeEnd: (v) =>
                            _applySetting('colorizationInkMultiply', v),
                      ),
                    ] else ...[
                      _sectionTitle('推理清晰度与速度'),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        children: [
                          for (final item in const [
                            (384, '极速 384 (~0.5s)'),
                            (512, '均衡 512 (~0.8s)'),
                            (640, '精细 640 (~1.2s)'),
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
                      const SizedBox(height: 10),
                      _sectionTitle('本书专用模型（2026 精选两款）'),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          ChoiceChip(
                            label: const Text('跟随全局', style: TextStyle(fontSize: 12)),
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
                                '${v.id == 'mlc-v6' ? 'MLC-v6 (主力)' : 'ColorUNet-61M (极速/密网点)'}'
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
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          TextButton.icon(
                            onPressed: _resetComicColorSettings,
                            icon: const Icon(Icons.restart_alt_rounded, size: 16),
                            label: const Text('重置本书', style: TextStyle(fontSize: 12)),
                          ),
                          TextButton.icon(
                            onPressed: _saveAsGlobalDefault,
                            icon: const Icon(Icons.save_alt_rounded, size: 16),
                            label: const Text('设为全局默认', style: TextStyle(fontSize: 12)),
                          ),
                          const Spacer(),
                          TextButton.icon(
                            onPressed: () {
                              Navigator.of(context).pop();
                              context.to(() => const ColorizationSettings());
                            },
                            icon: const Icon(Icons.tune_rounded, size: 16),
                            label: const Text('模型管理', style: TextStyle(fontSize: 12)),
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
