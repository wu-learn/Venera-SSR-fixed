import 'dart:async' show Future, scheduleMicrotask;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_qjs/flutter_qjs.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/network/images.dart';
import 'package:venera/utils/io.dart';
import 'package:venera/foundation/log.dart';
import 'base_image_provider.dart';
import 'reader_image.dart' as image_provider;
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/utils/anime4k/anime4k_service.dart';
import 'package:venera/utils/anime4k/anime4k_v4_service.dart';
import 'package:venera/utils/colorization/colorization_service.dart';
import 'package:venera/utils/colorization/cover_palette.dart';

class ReaderImageProvider
    extends BaseImageProvider<image_provider.ReaderImageProvider> {
  /// Image provider for normal image.
  const ReaderImageProvider(
    this.imageKey,
    this.sourceKey,
    this.cid,
    this.eid,
    this.page, {
    this.colorRevision = 0,
    this.pageRevision = 0,
  });

  final String imageKey;

  final String? sourceKey;

  final String cid;

  final String eid;

  final int page;

  /// 上色调色/模型版本号：每次调色或换模型递增，确保 Flutter ImageCache 与 PhotoView 强制重新渲染。
  final int colorRevision;

  /// 单页漏色自动补色版本号：仅当本页补色成功落盘后递增，实现无闪烁黑白→彩色秒切换。
  final int pageRevision;

  /// 稳定的原始页面缓存键（不含 colorRevision，用于命中原生低分预测缓存 ~40ms 瞬时调色）
  String get baseCacheKey => "$imageKey@$sourceKey@$cid@$eid";

  /// 与阅读器设置/调色面板一致的 sourceKey（本地漫画 ComicType.local.sourceKey 为 'local'，而 comicSource 为 null）
  String get _settingSourceKey =>
      (sourceKey == null || sourceKey!.isEmpty) ? 'local' : sourceKey!;

  @override
  Future<Uint8List> load(chunkEvents, checkStop) async {
    final settingSk = _settingSourceKey;
    final enableColorization = appdata.settings.getReaderSetting(
          cid, settingSk, 'enableColorization') ==
        true;
    final enableAnime4K = appdata.settings.getReaderSetting(
          cid, settingSk, 'enableAnime4K') ==
        true;
    final enableCustomJs =
        appdata.settings['enableCustomImageProcessing'] == true;

    // 极速快路径：翻回已看页或滑到已后台预上色完成的下一页时，直接命中磁盘上色缓存（~3ms 秒显），
    // 无需先走原图读盘/网络流，大幅减少滑动丢帧与内存拷贝。
    if (enableColorization && !enableAnime4K && !enableCustomJs) {
      checkStop();
      final fastParams = ColorizationParams.forComic(cid, settingSk);
      final cachedPal =
          ColorizationService.instance.getCachedPalette(cid, settingSk);
      final fastHit = await ColorizationService.instance.getDiskCachedColorized(
        cacheKey: baseCacheKey,
        params: fastParams,
        palette: cachedPal,
      );
      if (fastHit != null && fastHit.isNotEmpty) {
        return fastHit;
      }
    }

    Uint8List? imageBytes;
    if (imageKey.startsWith('file://')) {
      // Strip the "file://" prefix to get the actual file path.
      // LocalManager stores local image keys as "file://<absolutePath>",
      // so we must remove the scheme before constructing a [File].
      var file = File(imageKey.substring(7));
      if (await file.exists()) {
        imageBytes = await file.readAsBytes();
      } else {
        throw "Error: File not found.";
      }
    } else {
      await for (var event
        in ImageDownloader.loadComicImage(imageKey, sourceKey, cid, eid)) {
        checkStop();
        chunkEvents.add(ImageChunkEvent(
          cumulativeBytesLoaded: event.currentBytes,
          expectedTotalBytes: event.totalBytes,
        ));
        if (event.imageBytes != null) {
          imageBytes = event.imageBytes;
          break;
        }
      }
    }
    if (imageBytes == null) {
      throw "Error: Empty response body.";
    }
    // 自此 imageBytes 非 null，用 final 捕获以便下方闭包/赋值使用
    var bytes = imageBytes;
    if (appdata.settings['enableCustomImageProcessing']) {
      var script = appdata.settings['customImageProcessing'].toString();
      if (!script.contains('function processImage')) {
        return bytes;
      }
      var func = JsEngine().runCode('''
        (() => {
          $script
          return processImage;
        })()
      ''');
      if (func is JSInvokable) {
        var autoFreeFunc = JSAutoFreeFunction(func);
        var result = autoFreeFunc([bytes, cid, eid, page, sourceKey]);
        if (result is Uint8List) {
          bytes = result;
        } else if (result is Future) {
          var futureResult = await result;
          if (futureResult is Uint8List) {
            bytes = futureResult;
          }
        } else if (result is Map) {
          var image = result['image'];
          if (image is Uint8List) {
            bytes = image;
          } else if (image is Future) {
            JSAutoFreeFunction? onCancel;
            if (result['onCancel'] is JSInvokable) {
              onCancel = JSAutoFreeFunction(result['onCancel']);
            }
            if (onCancel == null) {
              var futureImage = await image;
              if (futureImage is Uint8List) {
                bytes = futureImage;
              }
            } else {
              dynamic futureImage;
              image.then((value) {
                futureImage = value;
                futureImage ??= Uint8List(0);
              });
              while (futureImage == null) {
                try {
                  checkStop();
                }
                catch(e) {
                  onCancel([]);
                  rethrow;
                }
                await Future.delayed(Duration(milliseconds: 50));
              }
              if (futureImage is Uint8List) {
                bytes = futureImage;
              }
            }
          }
        }
      }
    }
    // ===== Anime4K 超分处理 =====
    // 在 ImageProvider.load 阶段处理图片字节，与自定义图片处理相同位置，
    // 确保无论阅读器用什么 widget 渲染都会生效。
    // v1（纯 Dart CPU 算法）与 v4（ONNX Runtime + NNAPI GPU，AI 模型）并存，
    // 由 anime4KVersion 选择引擎；v4 仅 Android 生效，否则自动回退 v1。
    final anime4KVersion = appdata.settings.getReaderSetting(
          cid, settingSk, 'anime4KVersion') ??
        'v1';
    if (enableAnime4K) {
      if (anime4KVersion == 'v4' &&
          App.isAndroid &&
          Anime4KV4Service.instance.isAvailable) {
        try {
          final result = await Anime4KV4Service.instance.processImage(
            imageBytes: bytes,
            cacheKey: baseCacheKey,
            intensity: (appdata.settings.getReaderSetting(
                      cid, settingSk, 'anime4KV4Intensity') as num?)
                    ?.toDouble() ??
                1.0,
          );
          if (result != null) {
            bytes = result;
          }
        } catch (e, s) {
          Log.error('ReaderImage', 'Anime4K v4 processing error: $e', s);
        }
      } else {
        try {
          final result = await Anime4KService.instance.processImage(
            imageBytes: bytes,
            cacheKey: baseCacheKey,
            scaleFactor: (appdata.settings.getReaderSetting(
                      cid, settingSk, 'anime4KScaleFactor') as num?)
                  ?.toDouble() ??
              2.0,
            pushStrength: (appdata.settings.getReaderSetting(
                      cid, settingSk, 'anime4KPushStrength') as num?)
                  ?.toDouble() ??
              0.31,
            pushGradStrength: (appdata.settings.getReaderSetting(
                      cid, settingSk, 'anime4KPushGradStrength') as num?)
                  ?.toDouble() ??
              1.0,
          );
          if (result != null) {
            bytes = result;
          }
        } catch (e, s) {
          Log.error('ReaderImage', 'Anime4K processing error: $e', s);
        }
      }
    }

    // ===== AI 上色处理（唯一入口，避免与 ComicImage 重复触发二次上色） =====
    if (enableColorization) {
      // 如果用户已快速滑走该页，在进入 AI 推理队列前立刻中止，杜绝堆积卡死
      checkStop();
      final params = ColorizationParams.forComic(cid, settingSk);
      bool modelReady = false;
      try {
        modelReady = await ColorizationService.instance
            .checkModelAvailable(variantOverride: params.variantOverride);
      } catch (e, s) {
        Log.error('ReaderImage', 'checkModelAvailable error: $e', s);
      }
      if (modelReady) {
        checkStop();
        CoverPalette? palette;
        if (params.stylePreset == 'cover' || params.skinPreset == 'auto') {
          try {
            palette =
                ColorizationService.instance.getCachedPalette(cid, settingSk) ??
                    await ColorizationService.instance
                        .paletteForComic(cid, settingSk);
          } catch (e) {
            Log.warning('ReaderImage', 'cover palette failed: $e');
          }
        }
        checkStop();
        try {
          final result = await ColorizationService.instance.processImage(
            imageBytes: bytes,
            cacheKey: baseCacheKey,
            params: params,
            palette: palette,
            priority: 0,
            pageIndex: page,
            readingKey: '$cid@$eid',
          );
          if (result != null) {
            bytes = result;
          } else {
            // 无论因快滑淘汰、低内存回收还是单次推理异常返回 null：
            // 1) 立刻从 Flutter ImageCache 驱逐，绝不把黑白原图永久封死在内存缓存；
            // 2) 登记到自动补色列表，队列空闲或滑回附近时自动补色并无闪烁替换已挂载的黑白帧！
            scheduleMicrotask(() {
              PaintingBinding.instance.imageCache.evict(this);
            });
            ColorizationService.instance.registerUncoloredFallback(
              baseCacheKey: baseCacheKey,
              imageKey: imageKey,
              sourceKey: sourceKey,
              cid: cid,
              eid: eid,
              pageIndex: page,
            );
          }
        } catch (e, s) {
          Log.error('ReaderImage', 'Colorization processing error: $e', s);
          scheduleMicrotask(() {
            PaintingBinding.instance.imageCache.evict(this);
          });
          ColorizationService.instance.registerUncoloredFallback(
            baseCacheKey: baseCacheKey,
            imageKey: imageKey,
            sourceKey: sourceKey,
            cid: cid,
            eid: eid,
            pageIndex: page,
          );
        }
      }
    }

    return bytes;
  }

  @override
  Future<ReaderImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture(this);
  }

  @override
  String get key {
    if (colorRevision == 0 && pageRevision == 0) return baseCacheKey;
    return "$baseCacheKey@c$colorRevision@p$pageRevision";
  }

  @override
  bool get enableResize => false;
}
