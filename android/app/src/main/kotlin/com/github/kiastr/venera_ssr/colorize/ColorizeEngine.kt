package com.github.kiastr.venera_ssr.colorize

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import android.graphics.Bitmap
import java.io.File
import org.opencv.core.Core
import org.opencv.core.CvType
import org.opencv.core.Mat
import org.opencv.core.MatOfDouble
import org.opencv.core.Rect
import org.opencv.core.Scalar
import org.opencv.core.Size
import org.opencv.imgproc.Imgproc
import java.nio.FloatBuffer
import java.util.Arrays
import java.util.Collections
import java.util.LinkedHashMap
import kotlin.math.atan2
import kotlin.math.exp
import kotlin.math.roundToInt
import kotlin.math.roundToLong
import kotlin.math.sqrt

/**
 * 上色/超分计算核心。三个函数严格对齐参考实现：
 *  - DeOldify 输入值域 0–255（不归一化），输出完整 BGR
 *  - DDColor  输入值域 0–1（/255），输出仅 ab 两通道，需与原图 L 拼接
 *  - ESRGAN   输入值域 0–1（/255），输出完整 RGB [1,3,scale·H,scale·W]；scale 由模型实际维度推导（见 getModelInfo）
 *  - ACNet    官方 Anime4K v4：1 通道 Y 亮度 [1,1,H,W] -> [1,1,2H,2W]，走 YCrCb 管线（见 colorizeAcnet）
 *             两者均模型无关（按输入通道数自动路由），换权重无需改原生
 *  - OpenCV float-LAB 真实范围 L∈[0,100]、a,b∈[−128,127]，必须用 OpenCV 转换
 *
 * 移植自 AiColorize（com.kiastr.aicolorize.ColorizeEngine），经真机模型端到端验证。
 */
class ColorizeEngine {

    companion object {
        // NNAPI 输出与 CPU 参考逐通道 MAE 阈值（[0,1] 空间）；超过即判定偏色，整图回退 CPU。
        // NNAPI 在部分设备上仅做 fp16 近似，正常数值误差远小于此；真偏色（通道错位/染色）通常在 0.1+。
        private const val NNAPI_COLOR_TOL = 0.04
        // 整图通道均值偏色阈值（uint8 空间 [0,255]）。仅 NNAPI 路径、全图推理完成后做一次：
        // 真偏色表现为 R 通道独高、G≈B，R-G 均值远超正常图（正常动漫各色平均后 R≈G≈B，典型 < 20）；
        // 实测染红设备 R-G 均值常 > 60，留足余量取 30。首 tile 的 MAE 检查会被顶部黑边蒙混
        // （NNAPI 对全黑输入也输出近乎全黑，MAE≈0），故以全图均值作兜底。
        private const val NNAPI_COLOR_TOL_RGB = 30.0
    }

    private val env: OrtEnvironment = OrtEnvironment.getEnvironment()
    private val modelManager = ModelManager(env)

    /** 原始低分 AI 预测结果 LRU 缓存（最多 4 页 ≈ 2MB）：单本实时调色命中跳过 ONNX，同时保持内存精简。 */
    private class RawPred(val rgbU8: ByteArray, val w: Int, val h: Int)
    private val rawPredCache = object : LinkedHashMap<String, RawPred>(6, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, RawPred>?): Boolean {
            return size > 4
        }
    }

    /** 256 级高斯灰度差查找表（替代 490 万次/页 kotlin.math.exp 浮点超越函数，提速 4~6 倍，像素误差 < 0.002） */
    private val bilateralRangeLut = FloatArray(256) { d ->
        val dg = d / 255.0f
        exp(-0.5f * dg * dg / (0.14f * 0.14f))
    }

    /** 256 级字节归一化查找表（消除高频正片叠底循环内千万次除法） */
    private val u8ToFloatLut = FloatArray(256) { it / 255.0f }

    // 复用 MLC-v6 零值辅助张量（约 5MB），避免每页推理反复分配与 GC 抖动
    private var mlcZeroSam0: OnnxTensor? = null
    private var mlcZeroSam1: OnnxTensor? = null
    private var mlcZeroWd14: OnnxTensor? = null

    private fun ensureMlcZeroTensors() {
        if (mlcZeroSam0 == null) {
            mlcZeroSam0 = OnnxTensor.createTensor(
                env, FloatBuffer.allocate(256 * 64 * 64), longArrayOf(1L, 256L, 64L, 64L)
            )
        }
        if (mlcZeroSam1 == null) {
            mlcZeroSam1 = OnnxTensor.createTensor(
                env, FloatBuffer.allocate(256 * 32 * 32), longArrayOf(1L, 256L, 32L, 32L)
            )
        }
        if (mlcZeroWd14 == null) {
            mlcZeroWd14 = OnnxTensor.createTensor(
                env, FloatBuffer.allocate(1024), longArrayOf(1L, 1024L)
            )
        }
    }

    private fun releaseMlcZeroTensors() {
        try { mlcZeroSam0?.close() } catch (_: Throwable) {}
        try { mlcZeroSam1?.close() } catch (_: Throwable) {}
        try { mlcZeroWd14?.close() } catch (_: Throwable) {}
        mlcZeroSam0 = null; mlcZeroSam1 = null; mlcZeroWd14 = null
    }

    fun clearRawCache() {
        synchronized(rawPredCache) {
            rawPredCache.clear()
        }
    }

    /** 封面提取的旧版简化调色板（兼容旧漫画模型）。 */
    data class CoverPalette(val a: Float, val b: Float, val sat: Float)

    /** 全套上色与画风调色参数（支持按单本漫画独立配置并实时生效）。 */
    data class ColorizeParams(
        val intensity: Float = 1.0f,
        val longSide: Int = 512,
        val saturation: Float = 0.94f,
        val warmth: Float = 0.0f,
        val toneLift: Float = 0.15f,
        val inkMultiply: Float = 0.90f,
        val styleStrength: Float = 0.75f,
        /**
         * 13 元素三阶画风 DNA：
         * [0..3]  L_p15, L_p50, L_p85, C_p65
         * [4..6]  shdA, shdB, shdC
         * [7..9]  midA, midB, midC
         * [10..12] hiA, hiB, hiC
         */
        val coverStyle: FloatArray? = null,
        /**
         * 9 元素肤色三阶色卡（亮/灰/暗对号入座）：
         * [0..2] shdL, shdA, shdB
         * [3..5] midL, midA, midB
         * [6..8] hiL,  hiA,  hiB
         */
        val skinCard: FloatArray? = null,
        val palette: CoverPalette? = null,
        val pageKey: String? = null,
        /** 可选 SAM 2.1 语义编码器 .onnx 路径（非空且文件存在时启用真实语义分割，精准分离身体/裤子/腿） */
        val samModelPath: String? = null,
    )

    /**
     * 判断原图是否已经是彩色页面（官方彩页/全彩条漫）。
     * 先计算全页平均纸底色偏 (meanA, meanB)，再统计扣除整体色偏后的相对彩度与鲜艳像素占比：
     *  - 偏黄/发旧/带蓝冷偏色的黑白扫图：像素整体同方向平移，相对彩度极低 → 绝不误跳过！
     *  - 带彩色汉化组 Logo 的黑白页：彩色面积仅 ~2% → 绝不误跳过！
     *  - 真正官彩页 / 全彩条漫：人物肤色/头发/衣服/背景色相丰富 → 相对彩度占比 > 14% 且鲜艳占比 > 4%。
     */
    fun isAlreadyColored(inputBitmap: Bitmap): Boolean {
        if (inputBitmap.width <= 0 || inputBitmap.height <= 0) return false
        var thumb: Bitmap? = null
        try {
            thumb = Bitmap.createScaledBitmap(inputBitmap, 128, 128, false)
            val workingThumb = if (thumb.config == Bitmap.Config.ARGB_8888) {
                thumb
            } else {
                val c = thumb.copy(Bitmap.Config.ARGB_8888, false)
                thumb.recycle()
                thumb = c
                c
            }
            val small = ImageUtils.bitmapToBgrMat(workingThumb)
            val f = Mat()
            small.convertTo(f, CvType.CV_32FC3, 1.0 / 255.0)
            small.release()
            val lab = Mat()
            Imgproc.cvtColor(f, lab, Imgproc.COLOR_BGR2Lab)
            f.release()
            val n = 128 * 128
            val buf = FloatArray(n * 3)
            lab.get(0, 0, buf)
            lab.release()

            var sumA = 0.0f
            var sumB = 0.0f
            for (i in 0 until n) {
                sumA += buf[i * 3 + 1]
                sumB += buf[i * 3 + 2]
            }
            val meanA = sumA / n
            val meanB = sumB / n

            var relColored = 0
            var vivid = 0
            var innerTotal = 0
            var innerRelColored = 0
            var innerVivid = 0
            for (y in 0 until 128) {
                val inY = y in 19..108
                for (x in 0 until 128) {
                    val i = y * 128 + x
                    val a = buf[i * 3 + 1]
                    val b = buf[i * 3 + 2]
                    val absC2 = a * a + b * b
                    val da = a - meanA
                    val db = b - meanB
                    val relC2 = da * da + db * db
                    val isInner = inY && (x in 19..108)
                    if (isInner) innerTotal++
                    if (absC2 > 196.0f && relC2 > 196.0f) { // 绝对与相对彩度均 > 14
                        relColored++
                        if (isInner) innerRelColored++
                        if (relC2 > 484.0f) { // 相对彩度 > 22
                            vivid++
                            if (isInner) innerVivid++
                        }
                    }
                }
            }
            val relFrac = relColored.toDouble() / n.toDouble()
            val vividFrac = vivid.toDouble() / n.toDouble()
            val innerRelFrac = innerRelColored.toDouble() / maxOf(1, innerTotal).toDouble()
            val innerVividFrac = innerVivid.toDouble() / maxOf(1, innerTotal).toDouble()
            // 同时校验全图与画面核心 70% 区域：彻底防止边角彩色汉化组 Logo/广告横幅把黑白页误判成彩页跳过
            return relFrac > 0.16 && vividFrac > 0.05 && innerRelFrac > 0.12 && innerVividFrac > 0.03
        } catch (_: Throwable) {
            return false
        } finally {
            if (thumb != null && thumb !== inputBitmap) {
                try { thumb.recycle() } catch (_: Throwable) {}
            }
        }
    }

    /**
     * 单次处理：输入已解码的 Bitmap，返回处理后的 Bitmap。
     */
    fun colorize(
        inputBitmap: Bitmap,
        modelPath: String,
        type: String,
        useNnapi: Boolean,
        params: ColorizeParams,
    ): Bitmap {
        val (working, needsRecycle) = if (inputBitmap.config == Bitmap.Config.ARGB_8888) {
            Pair(inputBitmap, false)
        } else {
            Pair(inputBitmap.copy(Bitmap.Config.ARGB_8888, false), true)
        }
        if (working.width <= 0 || working.height <= 0) {
            if (needsRecycle) working.recycle()
            throw IllegalArgumentException("图片尺寸无效: ${working.width}x${working.height}")
        }
        // 手机端统一走纯 CPU EP（关闭 memory pattern + 固定桶尺寸，避免动态 shape 导致的 OOM/卡死）
        val session = modelManager.getSession(modelPath, useNnapi, preferXnnpack = false)
        val out = when (type) {
            "mlc_v6" -> colorizeMlcV6(working, session, modelPath, params)
            "colorunet" -> colorizeColorUnet(working, session, modelPath, params)
            "ddcolor" -> colorizeDdcolor(working, session, params.intensity)
            "manga" -> colorizeManga(working, session, params.intensity, params.palette)
            "esrgan" -> colorizeEsrgan(working, session, modelPath, useNnapi, params.intensity)
            else -> colorizeDeoldify(working, session, params.intensity)
        }
        if (needsRecycle) working.recycle()
        return out
    }

    /** 旧签名兼容重载（供内部/历史调用点兼容）。 */
    fun colorize(
        inputBitmap: Bitmap,
        modelPath: String,
        type: String,
        useNnapi: Boolean,
        intensity: Float,
        paletteA: Float? = null,
        paletteB: Float? = null,
        paletteSat: Float? = null,
    ): Bitmap = colorize(
        inputBitmap,
        modelPath,
        type,
        useNnapi,
        ColorizeParams(
            intensity = intensity,
            palette = if (paletteA != null && paletteB != null && paletteSat != null)
                CoverPalette(paletteA, paletteB, paletteSat) else null,
        ),
    )

    // ----------------------------------------------------------------
    // DeOldify：输入 0–255，输出完整 BGR，再与原图 L 通道在 LAB 合并
    // 对应 colorize_deoldify（py_ref_impl.colorize_deoldify）
    // ----------------------------------------------------------------
    private fun colorizeDeoldify(inputBitmap: Bitmap, session: OrtSession, intensity: Float): Bitmap {
        val originalBgr = ImageUtils.bitmapToBgrMat(inputBitmap) // (H,W,3) BGR uint8
        val h = originalBgr.height()
        val w = originalBgr.width()

        // target_l = 原图 BGR 的 B 通道（cv2.split 第一个）
        val targetL = Mat()
        Core.extractChannel(originalBgr, targetL, 0)

        // gray = BGR2GRAY
        val gray = Mat()
        Imgproc.cvtColor(originalBgr, gray, Imgproc.COLOR_BGR2GRAY)
        // gray_rgb = GRAY2RGB
        val grayRgb = Mat()
        Imgproc.cvtColor(gray, grayRgb, Imgproc.COLOR_GRAY2RGB)
        // resize(256,256)
        val input256 = Mat()
        Imgproc.resize(grayRgb, input256, Size(256.0, 256.0))
        // -> float32 0–255（不 /255！）
        val inputF = Mat()
        input256.convertTo(inputF, CvType.CV_32F)

        // NCHW [1,3,256,256] 0–255
        val buf = ImageUtils.hwcToNchwFloatBuffer(inputF)
        val inputName = session.inputNames.iterator().next()
        val tensor = OnnxTensor.createTensor(env, buf, longArrayOf(1, 3, 256, 256))
        val results = session.run(Collections.singletonMap(inputName, tensor))
        // Result.get(String) 返回 Optional<OnnxValue>（直接转型 OnnxTensor 会 ClassCastException），
        // 改用 get(int) 直接取 OnnxValue
        val outBuf = (results.get(0) as OnnxTensor).floatBuffer // (1,3,256,256) NCHW BGR 0–255
        val colorized256 = ImageUtils.nchwToHwcMat(outBuf, 3, 256, 256) // (256,256,3) BGR
        tensor.close()
        results.close()

        // BGR2RGB -> uint8
        val colorizedRgb = Mat()
        Imgproc.cvtColor(colorized256, colorizedRgb, Imgproc.COLOR_BGR2RGB)
        colorized256.release()
        val colorizedUint8 = Mat()
        colorizedRgb.convertTo(colorizedUint8, CvType.CV_8U) // 饱和截断
        colorizedRgb.release()

        // resize 回原尺寸
        val colorizedFull = Mat()
        Imgproc.resize(colorizedUint8, colorizedFull, Size(w.toDouble(), h.toDouble()))
        colorizedUint8.release()

        // GaussianBlur(13,13)
        val blurred = Mat()
        Imgproc.GaussianBlur(colorizedFull, blurred, Size(13.0, 13.0), 0.0)
        colorizedFull.release()

        // ★ 刻意对齐原版：colorized 此时是 RGB，但原代码用 COLOR_BGR2LAB 处理（即把 RGB 当 BGR）
        val lab = Mat()
        Imgproc.cvtColor(blurred, lab, Imgproc.COLOR_BGR2Lab)
        blurred.release()

        val channels = ArrayList<Mat>()
        Core.split(lab, channels)
        var a = channels[1]
        var b = channels[2]

        // intensity：在 A/B 通道上围绕中性灰 128 做缩放（默认 1.0 = 不变），保留 L 不变。
        // 在 float 空间计算后截断回 uint8，避免 uint8 直接运算的饱和误差。
        if (intensity != 1.0f) {
            val aF = Mat()
            val bF = Mat()
            a.convertTo(aF, CvType.CV_32F)
            b.convertTo(bF, CvType.CV_32F)
            Core.subtract(aF, Scalar(128.0), aF)
            Core.multiply(aF, Scalar(intensity.toDouble()), aF)
            Core.add(aF, Scalar(128.0), aF)
            aF.convertTo(a, CvType.CV_8U) // 写回 a（即 channels[1]）
            Core.subtract(bF, Scalar(128.0), bF)
            Core.multiply(bF, Scalar(intensity.toDouble()), bF)
            Core.add(bF, Scalar(128.0), bF)
            bF.convertTo(b, CvType.CV_8U) // 写回 b（即 channels[2]）
            aF.release()
            bF.release()
        }

        val merged = ArrayList<Mat>()
        merged.add(targetL)
        merged.add(a)
        merged.add(b)
        val resultLab = Mat()
        Core.merge(merged, resultLab)
        lab.release()
        channels[0].release()
        a.release()
        b.release()

        // LAB2BGR
        val resultBgr = Mat()
        Imgproc.cvtColor(resultLab, resultBgr, Imgproc.COLOR_Lab2BGR)
        resultLab.release()
        targetL.release()

        val outBitmap = ImageUtils.bgrMatToBitmap(resultBgr) // 内部 BGR2RGBA
        resultBgr.release()
        originalBgr.release()
        gray.release()
        grayRgb.release()
        input256.release()
        inputF.release()
        return outBitmap
    }

    // ----------------------------------------------------------------
    // DDColor：输入 0–1，输出仅 ab 两通道，需与原图 L 拼接
    // 对应 colorize_ddcolor_tiny（py_ref_impl.colorize_ddcolor）
    // ----------------------------------------------------------------
    private fun colorizeDdcolor(inputBitmap: Bitmap, session: OrtSession, intensity: Float): Bitmap {
        val bgr = ImageUtils.bitmapToBgrMat(inputBitmap) // BGR uint8
        val h = bgr.height()
        val w = bgr.width()

        // 输入边长从模型实际维度推导：paper-tiny 是 512，旧 int8/fp32 导出是 256。
        // 写死 256 会在 512 模型上因 shape 不匹配直接抛 OrtException。
        val side = getColorizerSide(session, 3, 256)

        // img_norm = bgr / 255
        val imgNorm = Mat()
        bgr.convertTo(imgNorm, CvType.CV_32F, 1.0 / 255.0)

        // orig_l = BGR2Lab[:,:,:1]（float LAB, L∈[0,100]）
        val labFull = Mat()
        Imgproc.cvtColor(imgNorm, labFull, Imgproc.COLOR_BGR2Lab)
        val origL = Mat()
        Core.extractChannel(labFull, origL, 0)
        labFull.release()

        // img_resized side x side（修复：必须在 resize 之后再 release imgNorm，避免空 Mat 崩溃）
        val imgResized = Mat()
        Imgproc.resize(imgNorm, imgResized, Size(side.toDouble(), side.toDouble()))
        imgNorm.release()
        // img_l from resized
        val labResized = Mat()
        Imgproc.cvtColor(imgResized, labResized, Imgproc.COLOR_BGR2Lab)
        val imgL = Mat()
        Core.extractChannel(labResized, imgL, 0)
        labResized.release()
        imgResized.release()

        // gray_lab = concat(img_l, 0, 0)
        val zeros = Mat(imgL.size(), imgL.type(), Scalar(0.0))
        val grayLabList = ArrayList<Mat>()
        grayLabList.add(imgL)
        grayLabList.add(zeros)
        grayLabList.add(zeros)
        val grayLab = Mat()
        Core.merge(grayLabList, grayLab)
        // gray_rgb = LAB2RGB（0–1）
        val grayRgb = Mat()
        Imgproc.cvtColor(grayLab, grayRgb, Imgproc.COLOR_Lab2RGB)
        zeros.release()

        // NCHW [1,3,side,side] 0–1
        val buf = ImageUtils.hwcToNchwFloatBuffer(grayRgb)
        val inputName = session.inputNames.iterator().next()
        val tensor = OnnxTensor.createTensor(env, buf, longArrayOf(1, 3, side.toLong(), side.toLong()))
        val results = session.run(Collections.singletonMap(inputName, tensor))
        // Result.get(String) 返回 Optional<OnnxValue>；改用 get(int)
        val outBuf = (results.get(0) as OnnxTensor).floatBuffer // (1,2,side,side) NCHW ab
        val ab256 = ImageUtils.nchwToHwcMat(outBuf, 2, side, side) // (side,side,2) ab
        tensor.close()
        results.close()

        // resize ab 回原尺寸
        val abFull = Mat()
        Imgproc.resize(ab256, abFull, Size(w.toDouble(), h.toDouble()))
        ab256.release()

        // intensity：在 ab 通道上围绕 0 做缩放（默认 1.0 = 不变）
        // abFull 是 2 通道 Mat，单值 Scalar 只会缩放 a 通道、把 b 乘成 0 -> 必须两通道都给值。
        if (intensity != 1.0f) {
            Core.multiply(abFull, Scalar(intensity.toDouble(), intensity.toDouble()), abFull)
        }

        // output_lab = concat(orig_l, abFull)
        val outLabList = ArrayList<Mat>()
        outLabList.add(origL)
        outLabList.add(abFull)
        val outLab = Mat()
        Core.merge(outLabList, outLab)
        origL.release()
        abFull.release()

        // output_bgr = LAB2BGR（float 0–1）
        val outBgr = Mat()
        Imgproc.cvtColor(outLab, outBgr, Imgproc.COLOR_Lab2BGR)
        outLab.release()

        // (outBgr * 255).round().clip(0,255).astype(uint8)
        // OpenCV convertTo(CV_8U) 内部用 cvRound 四舍五入 + 饱和截断（已实证），
        // 因此只需 *255 后直接 convertTo，切勿再 +0.5（会变成双重舍入、整体偏亮 ~1）
        val scaled = Mat()
        // 多通道 Mat 必须每通道都给值：Scalar(255.0) 会把 G/B 通道乘成 0（整页只剩蓝通道）。
        Core.multiply(outBgr, Scalar(255.0, 255.0, 255.0), scaled)
        val outUint8 = Mat()
        scaled.convertTo(outUint8, CvType.CV_8U) // cvRound + 饱和截断 = clip[0,255]
        scaled.release()
        outBgr.release()

        val outBitmap = ImageUtils.bgrMatToBitmap(outUint8) // 内部 BGR2RGBA
        outUint8.release()
        bgr.release()
        grayLab.release()
        grayRgb.release()
        imgL.release()
        return outBitmap
    }

    // ----------------------------------------------------------------
    // Manga colorizer（lookx2/manga-colorization-v2 INT8 转换版）：
    //   input  [1,5,H,W] float32：通道 0 = 灰度 [0,1]，通道 1–4 = 0（自动上色 hint）
    //   output [1,3,H,W] float32：RGB ∈ [-1,1]（*0.5+0.5 还原）
    // H/W 必须是 32 的倍数（模型下采样/上采样 32x）；参考实现固定长边 384（或 576）。
    // 推理后按官方 retain_ink 还原原始墨线：低分辨率预测与原始高分辨率灰度做比值校正，
    // 纯黑区域直接回填原灰度，避免线条被模型抹糊。对应 reference_colorize.py。
    // ----------------------------------------------------------------
    private fun colorizeManga(
        inputBitmap: Bitmap,
        session: OrtSession,
        intensity: Float,
        palette: CoverPalette? = null,
    ): Bitmap {
        val originalBgr = ImageUtils.bitmapToBgrMat(inputBitmap) // BGR uint8
        val h = originalBgr.height()
        val w = originalBgr.width()

        val grayU8 = Mat()
        Imgproc.cvtColor(originalBgr, grayU8, Imgproc.COLOR_BGR2GRAY)

        // 参考实现：长边缩到 longSide，INTER_AREA，右侧/下侧补白到 32 的倍数。
        // 384→576 细节更连贯但慢一倍（576 约 3.3s/页，512 约 2.8s，448 约 2.0s）。
        // 取 512：观感与 576 几乎无差（对比图看字/脸都够），比 576 快约 15%。
        val longSide = 512
        val scale = longSide.toDouble() / maxOf(w, h).toDouble()
        val contentW = maxOf(1, Math.round(w * scale).toInt())
        val contentH = maxOf(1, Math.round(h * scale).toInt())
        val resized = Mat()
        Imgproc.resize(grayU8, resized, Size(contentW.toDouble(), contentH.toDouble()), 0.0, 0.0, Imgproc.INTER_AREA)

        val padRight = (32 - contentW % 32) % 32
        val padBottom = (32 - contentH % 32) % 32
        val padded = Mat()
        Core.copyMakeBorder(resized, padded, 0, padBottom, 0, padRight, Core.BORDER_CONSTANT, Scalar(255.0))
        resized.release()
        val inH = padded.height()
        val inW = padded.width()

        // 通道 0 = 灰度/255；通道 1–4 = 0
        val grayF = Mat()
        padded.convertTo(grayF, CvType.CV_32F, 1.0 / 255.0)
        padded.release()
        val zeros = Mat.zeros(inH, inW, CvType.CV_32FC1)
        val planes = ArrayList<Mat>()
        planes.add(grayF)
        planes.add(zeros)
        planes.add(zeros)
        planes.add(zeros)
        planes.add(zeros)
        val five = Mat()
        Core.merge(planes, five) // (inH,inW,5) float32
        grayF.release()
        zeros.release()

        val buf = ImageUtils.hwcToNchwFloatBuffer(five)
        five.release()
        val inputName = session.inputNames.iterator().next()
        val tensor = OnnxTensor.createTensor(env, buf, longArrayOf(1, 5, inH.toLong(), inW.toLong()))
        val results = session.run(Collections.singletonMap(inputName, tensor))
        val outBuf = (results.get(0) as OnnxTensor).floatBuffer // (1,3,inH,inW) RGB ∈ [-1,1]
        val rgbPadded = ImageUtils.nchwToHwcMat(outBuf, 3, inH, inW)
        tensor.close()
        results.close()

        // 裁掉 padding -> 内容区
        val rgbContent = Mat(rgbPadded, Rect(0, 0, contentW, contentH))
        rgbPadded.release()
        // 模型输出值域自适应：lookx2 int8 版输出 ∈[-1,1]；fp16/fp32 导出输出 ∈[0,1]。
        // 按实际 min/max 判断，避免换权重后整页发灰或过曝。
        // 注意 Core.minMaxLoc 只接受单通道 Mat，需先 split 再逐通道取极值。
        val mmSplit = ArrayList<Mat>()
        Core.split(rgbContent, mmSplit)
        var outMin = Double.MAX_VALUE
        var outMax = -Double.MAX_VALUE
        for (chMat in mmSplit) {
            val mm = Core.minMaxLoc(chMat)
            if (mm.minVal < outMin) outMin = mm.minVal
            if (mm.maxVal > outMax) outMax = mm.maxVal
        }
        mmSplit.forEach { it.release() }
        val isM11 = outMin < -0.05 || outMax > 1.05
        val rgb01 = Mat()
        if (isM11) {
            Core.add(rgbContent, Scalar(1.0, 1.0, 1.0), rgb01)
            rgbContent.release()
            // 注意：多通道 Mat 必须用「每通道都给值」的 Scalar。OpenCV 的 Scalar(0.5) 只有第 0 通道是 0.5，
            // 其余通道是 0，Core.multiply 会把 G/B 直接乘成 0（表现为整页只剩蓝色通道）。
            Core.multiply(rgb01, Scalar(0.5, 0.5, 0.5), rgb01)
        } else {
            rgbContent.copyTo(rgb01)
            rgbContent.release()
            Core.min(rgb01, Scalar(1.0, 1.0, 1.0), rgb01)
            Core.max(rgb01, Scalar(0.0, 0.0, 0.0), rgb01)
        }
        val predLowU8 = Mat()
        rgb01.convertTo(predLowU8, CvType.CV_8UC3, 255.0)
        rgb01.release()

        // retain_ink：
        //   gray = 原图灰度 / 255（float）
        //   low  = gray 缩到 content 尺寸（INTER_AREA）再缩回原尺寸（INTER_LINEAR）
        //   pred = 预测缩到原尺寸（BICUBIC）/255
        //   ratio = clip((gray+0.02)/(low+0.02), 0, 2)；result = clip(pred*ratio, 0, 1)
        //   gray < 0.07 的暗部直接回填 gray（保住墨线）
        val grayFOrig = Mat()
        grayU8.convertTo(grayFOrig, CvType.CV_32F, 1.0 / 255.0)
        val low = Mat()
        Imgproc.resize(grayFOrig, low, Size(contentW.toDouble(), contentH.toDouble()), 0.0, 0.0, Imgproc.INTER_AREA)
        val lowUp = Mat()
        Imgproc.resize(low, lowUp, Size(w.toDouble(), h.toDouble()), 0.0, 0.0, Imgproc.INTER_LINEAR)
        low.release()

        val predUp = Mat()
        Imgproc.resize(predLowU8, predUp, Size(w.toDouble(), h.toDouble()), 0.0, 0.0, Imgproc.INTER_CUBIC)
        predLowU8.release()
        val predF = Mat()
        predUp.convertTo(predF, CvType.CV_32FC3, 1.0 / 255.0)
        predUp.release()

        val gray3 = Mat()
        Imgproc.cvtColor(grayFOrig, gray3, Imgproc.COLOR_GRAY2BGR) // 3 通道 float，仅用于逐像素比值
        val low3 = Mat()
        Imgproc.cvtColor(lowUp, low3, Imgproc.COLOR_GRAY2BGR)
        lowUp.release()
        val num = Mat()
        val den = Mat()
        Core.add(gray3, Scalar(0.02, 0.02, 0.02), num)
        Core.add(low3, Scalar(0.02, 0.02, 0.02), den)
        gray3.release()
        low3.release()
        val ratio = Mat()
        Core.divide(num, den, ratio)
        num.release()
        den.release()
        Core.min(ratio, Scalar(2.0, 2.0, 2.0), ratio)

        var resultF = Mat()
        Core.multiply(predF, ratio, resultF)
        predF.release()
        ratio.release()
        Core.min(resultF, Scalar(1.0, 1.0, 1.0), resultF)
        Core.max(resultF, Scalar(0.0, 0.0, 0.0), resultF)

        // 暗部（gray < 0.07）回填原灰度：用 mask 把 gray3 写回 resultF
        val darkMask = Mat()
        Core.compare(grayFOrig, Scalar(0.07), darkMask, Core.CMP_LT)
        val gray3b = Mat()
        Imgproc.cvtColor(grayFOrig, gray3b, Imgproc.COLOR_GRAY2BGR)
        gray3b.copyTo(resultF, darkMask)
        gray3b.release()
        darkMask.release()
        grayFOrig.release()

        // intensity：在结果上围绕原灰度做线性混合（默认 1.0 = 不变）
        if (intensity != 1.0f) {
            val gray3c = Mat()
            Imgproc.cvtColor(grayU8, gray3c, Imgproc.COLOR_GRAY2BGR)
            val gray3f = Mat()
            gray3c.convertTo(gray3f, CvType.CV_32FC3, 1.0 / 255.0)
            gray3c.release()
            val blended = Mat()
            Core.addWeighted(resultF, intensity.toDouble(), gray3f, 1.0 - intensity.toDouble(), 0.0, blended)
            gray3f.release()
            resultF.release()
            resultF = blended
        }

        // ---- 后处理：压制模型固有的整页偏黄/过饱和 ----
        // 经实测（官方 6 张示例页 + 用户实拍页的语义探针评测）选定：
        // 1) 纸白中性化：在“纸张白”像素上取 Lab a*/b* 中位偏移并全量减掉
        //    （漫画模型给整页偏暖，纸白应是中性，否则观感发黄）；
        // 2) tanh 软限幅压缩色度：a,b = lim * tanh(a,b * sat / lim)，lim=18, sat=0.9。
        //    这一步把高饱和脏色（绿皮/荧光发/染绿的瓷砖）拉回来，同时保留低饱和的正常肤色；
        //    只用线性缩放不够——探针误差从 28.5 降到 12.5 主要靠这一条。
        // 注意：必须用 float 版 Lab（L∈[0,100], a/b∈[-127,127]），与 uint8 版 Lab 的 128 偏移不同。
        // 拐点式彩度压缩参数：t=22（以下原样保留），lim=40（上限压缩）
        // 之前全局 tanh(18) 把所有颜色压扁：中调 C 35→15，观感发灰发浅。
        val POST_CHROMA_T = 22.0f
        val POST_CHROMA_LIMIT = 40.0f
        val postLab = Mat()
        Imgproc.cvtColor(resultF, postLab, Imgproc.COLOR_RGB2Lab) // float RGB -> float Lab
        val planesLab = ArrayList<Mat>()
        Core.split(postLab, planesLab)
        postLab.release()
        val lCh = planesLab[0]
        val aCh = planesLab[1]
        val bCh = planesLab[2]

        // ---- 明暗修复（摸高不摸暗）----
        // 模型预测的 L 整体比原图暗：纸白 97→91、中间调 60→48，暗部（黑发/墨线）倒是基本准确。
        // 所以只对"亮部"做平滑提升（按原图 L* 建权重：L0<=30 不动，L0>=55 完全用原图 L），
        // 暗部保持模型自己的 L 不动，避免把黑发/墨线提亮成灰红。
        // 同时暗部色度按 L0 做门控：L0<=10 去色、>=30 全保留——黑发/黑线保持中性黑。
        val gray3AsBgr = Mat()
        Imgproc.cvtColor(grayU8, gray3AsBgr, Imgproc.COLOR_GRAY2BGR)
        val grayAsFloat = Mat()
        gray3AsBgr.convertTo(grayAsFloat, CvType.CV_32FC3, 1.0 / 255.0)
        gray3AsBgr.release()
        val origLab = Mat()
        Imgproc.cvtColor(grayAsFloat, origLab, Imgproc.COLOR_RGB2Lab)
        grayAsFloat.release()
        val origL = Mat()
        Core.extractChannel(origLab, origL, 0)
        origLab.release()
        // w: L0<=30 → 0（完全保留模型 L）；L0>=55 → 1（完全用原图 L）；中间 smoothstep
        val weightL = Mat()
        Core.subtract(origL, Scalar(30.0), weightL)
        Core.multiply(weightL, Scalar(1.0 / 25.0), weightL)
        Core.min(weightL, Scalar(1.0), weightL)
        Core.max(weightL, Scalar(0.0), weightL)
        // smoothstep: w = w*w*(3-2w)
        val w2 = Mat()
        Core.multiply(weightL, weightL, w2)
        val t1 = Mat()
        Core.multiply(weightL, Scalar(-2.0), t1)
        Core.add(t1, Scalar(3.0), t1)   // 3 - 2w
        Core.multiply(w2, t1, w2)       // w^2*(3-2w)
        t1.release(); weightL.release()
        // lCh = lCh + (origL - lCh) * w2
        val lDiff = Mat()
        Core.subtract(origL, lCh, lDiff)
        val lFix = Mat()
        Core.multiply(lDiff, w2, lFix)
        Core.add(lCh, lFix, lCh)
        lFix.release(); lDiff.release()
        // 暗部色度门控掩码：k = smoothstep((L0-10)/20)，留到封面引导与纸白中和之后再最后乘，
        // 避免纸白减偏或封面偏移把纯黑发/黑墨重新染偏。
        val kCh = Mat()
        Core.subtract(origL, Scalar(10.0), kCh)
        Core.multiply(kCh, Scalar(1.0 / 20.0), kCh)
        Core.min(kCh, Scalar(1.0), kCh)
        Core.max(kCh, Scalar(0.0), kCh)
        val k2 = Mat()
        Core.multiply(kCh, kCh, k2)
        val t2 = Mat()
        Core.multiply(kCh, Scalar(-2.0), t2)
        Core.add(t2, Scalar(3.0), t2)
        Core.multiply(k2, t2, kCh)      // k = smoothstep
        t2.release(); k2.release()
        // 白纸色度门控掩码：wPaper = 1 - smoothstep((L0-93)/4)，保证纸边和对话框纯白不被封面偏移染黄
        val wPaper = Mat()
        Core.subtract(origL, Scalar(93.0), wPaper)
        Core.multiply(wPaper, Scalar(1.0 / 4.0), wPaper)
        Core.min(wPaper, Scalar(1.0), wPaper)
        Core.max(wPaper, Scalar(0.0), wPaper)
        val wp2 = Mat()
        Core.multiply(wPaper, wPaper, wp2)
        val tp = Mat()
        Core.multiply(wPaper, Scalar(-2.0), tp)
        Core.add(tp, Scalar(3.0), tp)
        Core.multiply(wp2, tp, wPaper)
        tp.release(); wp2.release()
        val onesPaper = Mat.ones(wPaper.size(), wPaper.type())
        val keepPaper = Mat()
        Core.subtract(onesPaper, wPaper, keepPaper)
        onesPaper.release(); wPaper.release(); w2.release(); origL.release()

        // 纸白判定：原图灰度 > 0.93 的像素；减偏量钳位在 [-8, 8]，避免夜景高光误把整页拉向补色
        val paperMask = Mat()
        val grayFPost = Mat()
        grayU8.convertTo(grayFPost, CvType.CV_32F, 1.0 / 255.0)
        Core.compare(grayFPost, Scalar(0.93), paperMask, Core.CMP_GT)
        grayFPost.release()
        val paperCount = Core.countNonZero(paperMask)
        if (paperCount > 100) {
            val meanA = Core.mean(aCh, paperMask).`val`[0].coerceIn(-8.0, 8.0)
            val meanB = Core.mean(bCh, paperMask).`val`[0].coerceIn(-8.0, 8.0)
            Core.subtract(aCh, Scalar(meanA), aCh)
            Core.subtract(bCh, Scalar(meanB), bCh)
        }
        paperMask.release()
        // 拐点式彩度压缩：C<=POST_CHROMA_T 不动，C>t 才压到 lim（t=22, lim=40）
        kneeCompressChroma(aCh, bCh, POST_CHROMA_T, POST_CHROMA_LIMIT)

        // ---- 封面轻引导（可选，修复统计口径：仅在有色像素上算均值，且放在暗部/白纸门控之前）----
        if (palette != null) {
            val a2 = Mat(); val b2 = Mat(); val c2 = Mat(); val chromaMask = Mat()
            Core.multiply(aCh, aCh, a2)
            Core.multiply(bCh, bCh, b2)
            Core.add(a2, b2, c2)
            Core.compare(c2, Scalar(64.0), chromaMask, Core.CMP_GT) // C > 8
            a2.release(); b2.release(); c2.release()
            val cCount = Core.countNonZero(chromaMask)
            val aMean = if (cCount > 100) Core.mean(aCh, chromaMask).`val`[0] else Core.mean(aCh).`val`[0]
            val bMean = if (cCount > 100) Core.mean(bCh, chromaMask).`val`[0] else Core.mean(bCh).`val`[0]
            chromaMask.release()
            val da = (palette.a - aMean).coerceIn(-12.0, 12.0)
            val db = (palette.b - bMean).coerceIn(-12.0, 12.0)
            val pull = 0.15
            Core.add(aCh, Scalar(da * pull), aCh)
            Core.add(bCh, Scalar(db * pull), bCh)
            val satFactor = (palette.sat / 24.0).coerceIn(0.92, 1.08)
            Core.multiply(aCh, Scalar(satFactor), aCh)
            Core.multiply(bCh, Scalar(satFactor), bCh)
        }
        // 最后执行暗部 + 白纸双门控：确保黑发/黑墨中性黑、白纸/对话框 100% 纯白
        val finalGate = Mat()
        Core.multiply(kCh, keepPaper, finalGate)
        Core.multiply(aCh, finalGate, aCh)
        Core.multiply(bCh, finalGate, bCh)
        finalGate.release(); kCh.release(); keepPaper.release()
        val postLabOut = Mat()
        Core.merge(planesLab, postLabOut)
        lCh.release(); aCh.release(); bCh.release()
        val postRgb = Mat()
        Imgproc.cvtColor(postLabOut, postRgb, Imgproc.COLOR_Lab2RGB)
        postLabOut.release()
        Core.min(postRgb, Scalar(1.0, 1.0, 1.0), postRgb)
        Core.max(postRgb, Scalar(0.0, 0.0, 0.0), postRgb)

        // float RGB [0,1] (模型输出就是 RGB 顺序) -> BGR 再交给 bgrMatToBitmap（其内部做 BGR2RGBA）。
        // 不做这一步会红蓝互换：整页偏青蓝。
        val outU8 = Mat()
        postRgb.convertTo(outU8, CvType.CV_8UC3, 255.0)
        postRgb.release()
        grayU8.release()
        originalBgr.release()
        val outBgrU8 = Mat()
        Imgproc.cvtColor(outU8, outBgrU8, Imgproc.COLOR_RGB2BGR)
        outU8.release()

        val outBitmap = ImageUtils.bgrMatToBitmap(outBgrU8)
        outBgrU8.release()
        return outBitmap
    }

    // ----------------------------------------------------------------
    // MLC-v6（sharky172/manga-light-colorizer 2026，FastViT-SA36 + UNet V6）
    //   input:
    //     L_bw           [1, 1, H, W]    float32 in [-1, 1]（保持原宽高比，长边 384/512/640，32 倍数）
    //     sam_level0     [1, 256, 64, 64] float32 zeros
    //     sam_level1     [1, 256, 32, 32] float32 zeros
    //     wd14_embedding [1, 1024]        float32 zeros
    //   output:
    //     rgb_pred       [1, 3, H, W]    float32 in [-1, 1] -> (x+1)*0.5
    //
    // 合成策略（v8 高频墨线正片叠底 + 封面三阶画风 DNA + 肤色三阶色卡对号入座）：
    //   - 彻底不拿原图黑白 L 覆盖低频彩图（防止漂白裸腿/裸手、把蓝天砸黑、把客厅漂白刺眼）
    //   - 先在低分预测图上做三阶封面画风 + 肤色三阶色卡 + 用户滑块调色（~15ms，且命中缓存跳过 ONNX）
    //   - 再全分辨率做高频墨线正片叠底，100% 保持高清锐利墨线、台词汉字与纯白对话框
    // ----------------------------------------------------------------
    /**
     * 固定桶尺寸（按 384/512/640 挡位与横竖方向收敛到恒定 2 种 shape）：
     * 避免不同页比例微调导致 ONNX Runtime 反复分配新 shape 的中间工作区内存（多图滑动闪退主因）。
     */
    private fun fixedBucket(w: Int, h: Int, longSide: Int): Pair<Int, Int> {
        val (shortB, longB) = when {
            longSide <= 416 -> Pair(288, 384)
            longSide <= 576 -> Pair(384, 512)
            else -> Pair(448, 640)
        }
        return if (w > h) Pair(longB, shortB) else Pair(shortB, longB)
    }

    private fun colorizeMlcV6(
        inputBitmap: Bitmap,
        session: OrtSession,
        modelPath: String,
        params: ColorizeParams,
    ): Bitmap {
        val grayU8 = ImageUtils.bitmapToGrayMat(inputBitmap)
        var rgbLowF: Mat? = null
        var grayLowU8: Mat? = null
        var outBgrU8: Mat? = null
        try {
            val h = grayU8.height()
            val w = grayU8.width()
            val longSide = params.longSide.coerceIn(320, 768)
            val samPath = params.samModelPath?.takeIf { it.isNotEmpty() && File(it).exists() }
            val samSession: OrtSession? = if (samPath != null) {
                try {
                    modelManager.getAuxSession(samPath)
                } catch (_: Throwable) {
                    null
                }
            } else {
                // 关闭 SAM 时释放闲置的辅助编码器会话，回收内存
                modelManager.releaseAux()
                null
            }
            val useSam = samSession != null
            val samTag = if (useSam) "sam1" else "sam0"
            val effSide = if (useSam) 512 else longSide
            val cacheKey = params.pageKey?.let { "$it|$modelPath|mlc_v6|$samTag|$effSide" }

            val rawPred: RawPred = (if (cacheKey != null) synchronized(rawPredCache) { rawPredCache[cacheKey] } else null)
                ?: run {
                    // 抬高长条漫阈值到 2.6（覆盖 920×2000 等双格竖图单次直出，仅真正超长韩漫才分块）
                    val predMat = if (h > w * 2.6) {
                        inferMlcV6TallStrip(grayU8, session, samSession, effSide)
                    } else if (useSam || effSide >= 512) {
                        // 对齐 MLC-v6 官方训练原尺寸（512×512 无白边正方形，640 挡走 640×640）：
                        // 与 SAM 2.1 的 1024×1024 特征逐像素对齐，彻底解决补白边导致的裸腿/短裤混淆！
                        val sq = if (useSam) 512 else if (effSide > 576) 640 else 512
                        val resized = Mat()
                        Imgproc.resize(grayU8, resized, Size(sq.toDouble(), sq.toDouble()), 0.0, 0.0, Imgproc.INTER_AREA)
                        try {
                            inferMlcV6Single(resized, session, samSession)
                        } finally {
                            resized.release()
                        }
                    } else {
                        // 极速 384 挡（无 SAM）：走 288×384 固定桶追求最快出图
                        val (bw, bh) = fixedBucket(w, h, effSide)
                        val scale = minOf(bw.toDouble() / w.toDouble(), bh.toDouble() / h.toDouble())
                        val cw = maxOf(1, (w * scale).roundToInt()).coerceAtMost(bw)
                        val ch = maxOf(1, (h * scale).roundToInt()).coerceAtMost(bh)
                        val resized = Mat()
                        Imgproc.resize(grayU8, resized, Size(cw.toDouble(), ch.toDouble()), 0.0, 0.0, Imgproc.INTER_AREA)
                        val padded = Mat()
                        Core.copyMakeBorder(resized, padded, 0, bh - ch, 0, bw - cw, Core.BORDER_CONSTANT, Scalar(255.0))
                        resized.release()
                        val outPad = try {
                            inferMlcV6Single(padded, session, null)
                        } finally {
                            padded.release()
                        }
                        val cropped = Mat(outPad, Rect(0, 0, cw, ch)).clone()
                        outPad.release()
                        cropped
                    }
                    val pred = try {
                        floatMatToRawPred(predMat)
                    } finally {
                        predMat.release()
                    }
                    if (cacheKey != null) {
                        synchronized(rawPredCache) { rawPredCache[cacheKey] = pred }
                    }
                    pred
                }

            rgbLowF = rawPredToFloatMat(rawPred)
            grayLowU8 = Mat()
            Imgproc.resize(grayU8, grayLowU8, Size(rawPred.w.toDouble(), rawPred.h.toDouble()), 0.0, 0.0, Imgproc.INTER_AREA)

            applyThreeToneStyleLowRes(rgbLowF, grayLowU8, params, modelType = "mlc_v6")
            grayLowU8.release(); grayLowU8 = null

            outBgrU8 = compositeHfMultiply(grayU8, rgbLowF, params)
            rgbLowF.release(); rgbLowF = null

            return ImageUtils.bgrMatToBitmap(outBgrU8)
        } finally {
            try { grayLowU8?.release() } catch (_: Throwable) {}
            try { rgbLowF?.release() } catch (_: Throwable) {}
            try { outBgrU8?.release() } catch (_: Throwable) {}
            try { grayU8.release() } catch (_: Throwable) {}
        }
    }

    private fun inferMlcV6Single(
        grayResizedU8: Mat,
        session: OrtSession,
        samSession: OrtSession?,
    ): Mat {
        ensureMlcZeroTensors()
        val ch = grayResizedU8.height()
        val cw = grayResizedU8.width()
        val n = ch * cw
        val u8 = ByteArray(n)
        grayResizedU8.get(0, 0, u8)
        val lBuf = FloatBuffer.allocate(n)
        for (i in 0 until n) {
            val v = (u8[i].toInt() and 0xFF) / 127.5f - 1.0f
            lBuf.put(v)
        }
        lBuf.rewind()

        var samResults: OrtSession.Result? = null
        var tSamIn: OnnxTensor? = null
        var tL: OnnxTensor? = null
        var genResults: OrtSession.Result? = null
        try {
            val sam0Tensor: OnnxTensor
            val sam1Tensor: OnnxTensor
            if (samSession != null) {
                // 提取 SAM 2.1 语义特征：将当前灰度图放大到 1024×1024 三通道 [0,1] 喂给 29MB INT8 编码器
                val samGray = Mat()
                Imgproc.resize(grayResizedU8, samGray, Size(1024.0, 1024.0), 0.0, 0.0, Imgproc.INTER_LINEAR)
                val samPixels = 1024 * 1024
                val samBytes = ByteArray(samPixels)
                samGray.get(0, 0, samBytes)
                samGray.release()

                val lut = u8ToFloatLut
                val samBuf = FloatBuffer.allocate(3 * samPixels)
                val plane = FloatArray(samPixels)
                for (i in 0 until samPixels) {
                    plane[i] = lut[samBytes[i].toInt() and 0xFF]
                }
                samBuf.put(plane)
                samBuf.put(plane)
                samBuf.put(plane)
                samBuf.rewind()

                tSamIn = OnnxTensor.createTensor(env, samBuf, longArrayOf(1L, 3L, 1024L, 1024L))
                val samInputName = samSession.inputNames.iterator().next()
                samResults = samSession.run(Collections.singletonMap(samInputName, tSamIn))
                tSamIn.close(); tSamIn = null
                sam0Tensor = samResults.get(0) as OnnxTensor
                sam1Tensor = samResults.get(1) as OnnxTensor
            } else {
                sam0Tensor = mlcZeroSam0!!
                sam1Tensor = mlcZeroSam1!!
            }

            tL = OnnxTensor.createTensor(env, lBuf, longArrayOf(1L, 1L, ch.toLong(), cw.toLong()))
            val inputs = HashMap<String, OnnxTensor>(4)
            inputs["L_bw"] = tL
            inputs["sam_level0"] = sam0Tensor
            inputs["sam_level1"] = sam1Tensor
            inputs["wd14_embedding"] = mlcZeroWd14!!

            genResults = session.run(inputs)
            val outBuf = (genResults.get(0) as OnnxTensor).floatBuffer
            val outRgb = ImageUtils.nchwToHwcMat(outBuf, 3, ch, cw) // [-1, 1]

            Core.add(outRgb, Scalar(1.0, 1.0, 1.0), outRgb)
            Core.multiply(outRgb, Scalar(0.5, 0.5, 0.5), outRgb)
            Core.min(outRgb, Scalar(1.0, 1.0, 1.0), outRgb)
            Core.max(outRgb, Scalar(0.0, 0.0, 0.0), outRgb)
            return outRgb
        } finally {
            try { genResults?.close() } catch (_: Throwable) {}
            try { tL?.close() } catch (_: Throwable) {}
            try { samResults?.close() } catch (_: Throwable) {}
            try { tSamIn?.close() } catch (_: Throwable) {}
        }
    }

    private fun inferMlcV6TallStrip(
        grayU8: Mat,
        session: OrtSession,
        samSession: OrtSession?,
        longSide: Int,
    ): Mat {
        val h = grayU8.height()
        val w = grayU8.width()
        val useSq = samSession != null || longSide >= 512
        val sq = if (samSession != null) 512 else if (longSide > 576) 640 else 512
        val (bw, bh) = if (useSq) Pair(sq, sq) else fixedBucket(w, w * 2, longSide)
        // 长条漫低分高度封顶 1280，且单页最多分 6 块，彻底杜绝超长条漫拆出 20+ 块堵死上色队列！
        val chTotal = minOf(1280, maxOf(bh, (h.toDouble() * bw / w).roundToInt()))
        val accum = FloatArray(chTotal * bw * 3)
        val weight = FloatArray(chTotal)

        val maxTiles = 6
        val baseTileH = maxOf(w, (w * 1.45).roundToInt())
        val minStepForCap = (h + maxTiles - 1) / maxTiles
        val tileHOrig = maxOf(baseTileH, (minStepForCap * 1.18).roundToInt()).coerceAtMost(h)
        val overlapOrig = maxOf(32, (tileHOrig * 0.16).roundToInt())
        val stepOrig = maxOf(64, tileHOrig - overlapOrig)
        var y0 = 0
        while (y0 < h) {
            val y1 = minOf(h, y0 + tileHOrig)
            val subH = y1 - y0
            val roi = Mat(grayU8, Rect(0, y0, w, subH))
            val tileRgb: Mat = if (useSq) {
                val resized = Mat()
                Imgproc.resize(roi, resized, Size(sq.toDouble(), sq.toDouble()), 0.0, 0.0, Imgproc.INTER_AREA)
                roi.release()
                try {
                    inferMlcV6Single(resized, session, samSession)
                } finally {
                    resized.release()
                }
            } else {
                val scale = minOf(bw.toDouble() / w.toDouble(), bh.toDouble() / subH.toDouble())
                val cw = maxOf(1, (w * scale).roundToInt()).coerceAtMost(bw)
                val ch = maxOf(1, (subH * scale).roundToInt()).coerceAtMost(bh)
                val resized = Mat()
                Imgproc.resize(roi, resized, Size(cw.toDouble(), ch.toDouble()), 0.0, 0.0, Imgproc.INTER_AREA)
                roi.release()
                val padded = Mat()
                Core.copyMakeBorder(resized, padded, 0, bh - ch, 0, bw - cw, Core.BORDER_CONSTANT, Scalar(255.0))
                resized.release()
                val outPad = try {
                    inferMlcV6Single(padded, session, null)
                } finally {
                    padded.release()
                }
                val cropped = Mat(outPad, Rect(0, 0, cw, ch)).clone()
                outPad.release()
                cropped
            }

            val dstY0 = (y0.toDouble() * chTotal / h).roundToInt().coerceIn(0, chTotal - 1)
            val dstY1 = (y1.toDouble() * chTotal / h).roundToInt().coerceIn(dstY0 + 1, chTotal)
            val dstH = dstY1 - dstY0
            val tileScaled = Mat()
            Imgproc.resize(tileRgb, tileScaled, Size(bw.toDouble(), dstH.toDouble()), 0.0, 0.0, Imgproc.INTER_LINEAR)
            tileRgb.release()

            val buf = FloatArray(dstH * bw * 3)
            tileScaled.get(0, 0, buf)
            tileScaled.release()

            val fadeRows = maxOf(1, (overlapOrig.toDouble() * chTotal / h).roundToInt())
            for (r in 0 until dstH) {
                var wRow = 1.0f
                if (y0 > 0 && r < fadeRows) wRow = minOf(wRow, (r + 1).toFloat() / fadeRows)
                if (y1 < h && r >= dstH - fadeRows) wRow = minOf(wRow, (dstH - r).toFloat() / fadeRows)
                val gy = dstY0 + r
                weight[gy] += wRow
                val srcBase = r * bw * 3
                val dstBase = gy * bw * 3
                for (k in 0 until bw * 3) {
                    accum[dstBase + k] += buf[srcBase + k] * wRow
                }
            }
            if (y1 >= h) break
            y0 += stepOrig
        }
        for (gy in 0 until chTotal) {
            val inv = if (weight[gy] > 1e-5f) 1.0f / weight[gy] else 1.0f
            val base = gy * bw * 3
            for (k in 0 until bw * 3) {
                accum[base + k] = (accum[base + k] * inv).coerceIn(0.0f, 1.0f)
            }
        }
        val out = Mat(chTotal, bw, CvType.CV_32FC3)
        out.put(0, 0, accum)
        return out
    }

    // ----------------------------------------------------------------
    // ColorUNet-Manga-61M（PianoNic 2026，ConvNeXt-Tiny U-Net，纯 FP32 126MB）
    //   使用固定桶尺寸（gray == small == 384×512 等），ONNX 图内仅占 ~15MB 且仅 ~0.77s/页，
    //   高分辨率锐利墨线由外部 HF-Multiply 无损还原，彻底告别 FP16 算子不兼容与 1280px OOM！
    // ----------------------------------------------------------------
    private fun colorizeColorUnet(
        inputBitmap: Bitmap,
        session: OrtSession,
        modelPath: String,
        params: ColorizeParams,
    ): Bitmap {
        val grayU8 = ImageUtils.bitmapToGrayMat(inputBitmap)
        var rgbLowF: Mat? = null
        var grayLowU8: Mat? = null
        var outBgrU8: Mat? = null
        try {
            val h = grayU8.height()
            val w = grayU8.width()
            val longSide = params.longSide.coerceIn(320, 768)
            val cacheKey = params.pageKey?.let { "$it|$modelPath|colorunet|$longSide" }
            val cached = if (cacheKey != null) synchronized(rawPredCache) { rawPredCache[cacheKey] } else null

            val rawPred: RawPred = cached ?: run {
                val (bw, bh) = fixedBucket(w, h, longSide)
                val scale = minOf(bw.toDouble() / w.toDouble(), bh.toDouble() / h.toDouble())
                val cw = maxOf(1, (w * scale).roundToInt()).coerceAtMost(bw)
                val ch = maxOf(1, (h * scale).roundToInt()).coerceAtMost(bh)
                val resized = Mat()
                Imgproc.resize(grayU8, resized, Size(cw.toDouble(), ch.toDouble()), 0.0, 0.0, Imgproc.INTER_AREA)
                val padded = Mat()
                Core.copyMakeBorder(resized, padded, 0, bh - ch, 0, bw - cw, Core.BORDER_CONSTANT, Scalar(255.0))
                resized.release()

                val n = bw * bh
                val bytes = ByteArray(n)
                padded.get(0, 0, bytes)
                padded.release()
                val buf1 = FloatBuffer.allocate(n)
                val buf2 = FloatBuffer.allocate(n)
                val lut = u8ToFloatLut
                for (i in 0 until n) {
                    val v = lut[bytes[i].toInt() and 0xFF]
                    buf1.put(v)
                    buf2.put(v)
                }
                buf1.rewind(); buf2.rewind()

                val shape = longArrayOf(1L, 1L, bh.toLong(), bw.toLong())
                val tGray = OnnxTensor.createTensor(env, buf1, shape)
                val tSmall = OnnxTensor.createTensor(env, buf2, shape)
                val outPad = try {
                    val inputs = HashMap<String, OnnxTensor>(2)
                    inputs["gray"] = tGray
                    inputs["small"] = tSmall
                    val results = session.run(inputs)
                    try {
                        val outBuf = (results.get(0) as OnnxTensor).floatBuffer
                        ImageUtils.nchwToHwcMat(outBuf, 3, bh, bw)
                    } finally {
                        results.close()
                    }
                } finally {
                    tGray.close(); tSmall.close()
                }
                Core.min(outPad, Scalar(1.0, 1.0, 1.0), outPad)
                Core.max(outPad, Scalar(0.0, 0.0, 0.0), outPad)

                val cropped = Mat(outPad, Rect(0, 0, cw, ch)).clone()
                outPad.release()
                val pred = try {
                    floatMatToRawPred(cropped)
                } finally {
                    cropped.release()
                }
                if (cacheKey != null) {
                    synchronized(rawPredCache) { rawPredCache[cacheKey] = pred }
                }
                pred
            }

            rgbLowF = rawPredToFloatMat(rawPred)
            grayLowU8 = Mat()
            Imgproc.resize(grayU8, grayLowU8, Size(rawPred.w.toDouble(), rawPred.h.toDouble()), 0.0, 0.0, Imgproc.INTER_AREA)

            applyThreeToneStyleLowRes(rgbLowF, grayLowU8, params, modelType = "colorunet")
            grayLowU8.release(); grayLowU8 = null

            outBgrU8 = compositeHfMultiply(grayU8, rgbLowF, params)
            rgbLowF.release(); rgbLowF = null

            return ImageUtils.bgrMatToBitmap(outBgrU8)
        } finally {
            try { grayLowU8?.release() } catch (_: Throwable) {}
            try { rgbLowF?.release() } catch (_: Throwable) {}
            try { outBgrU8?.release() } catch (_: Throwable) {}
            try { grayU8.release() } catch (_: Throwable) {}
        }
    }

    private fun floatMatToRawPred(rgbF: Mat): RawPred {
        val u8Mat = Mat()
        rgbF.convertTo(u8Mat, CvType.CV_8UC3, 255.0)
        val h = u8Mat.height()
        val w = u8Mat.width()
        val bytes = ByteArray(h * w * 3)
        u8Mat.get(0, 0, bytes)
        u8Mat.release()
        return RawPred(bytes, w, h)
    }

    private fun rawPredToFloatMat(pred: RawPred): Mat {
        val u8Mat = Mat(pred.h, pred.w, CvType.CV_8UC3)
        u8Mat.put(0, 0, pred.rgbU8)
        val f = Mat()
        u8Mat.convertTo(f, CvType.CV_32FC3, 1.0 / 255.0)
        u8Mat.release()
        return f
    }

    /** 边缘连通纯白分镜缝/页边距掩码（低分 BFS <1ms）：只清真白边，绝不误伤格内裸肤或蓝天。 */
    private fun computeBorderWhiteMask(gBytes: ByteArray, w: Int, h: Int, thresh: Int = 248): FloatArray {
        val n = w * h
        val mask = ByteArray(n)
        val queue = IntArray(n)
        var head = 0
        var tail = 0
        fun pushIfWhite(idx: Int) {
            if (mask[idx].toInt() == 0 && (gBytes[idx].toInt() and 0xFF) >= thresh) {
                mask[idx] = 1
                queue[tail++] = idx
            }
        }
        for (x in 0 until w) {
            pushIfWhite(x)
            pushIfWhite((h - 1) * w + x)
        }
        for (y in 1 until h - 1) {
            pushIfWhite(y * w)
            pushIfWhite(y * w + (w - 1))
        }
        while (head < tail) {
            val idx = queue[head++]
            val y = idx / w
            val x = idx - y * w
            if (y > 0) pushIfWhite(idx - w)
            if (y + 1 < h) pushIfWhite(idx + w)
            if (x > 0) pushIfWhite(idx - 1)
            if (x + 1 < w) pushIfWhite(idx + 1)
        }
        // 1px 柔和过渡，避免白边与画面交界硬切
        val out = FloatArray(n)
        for (y in 0 until h) {
            val row = y * w
            for (x in 0 until w) {
                val i = row + x
                if (mask[i].toInt() != 0) {
                    out[i] = 1.0f
                } else {
                    val nb = (y > 0 && mask[i - w].toInt() != 0) ||
                        (y + 1 < h && mask[i + w].toInt() != 0) ||
                        (x > 0 && mask[i - 1].toInt() != 0) ||
                        (x + 1 < w && mask[i + 1].toInt() != 0)
                    if (nb) out[i] = 0.30f
                }
            }
        }
        return out
    }

    /** 边缘引导低分色度去噪（5×5 Joint Bilateral on a,b guided by gBytes，LUT 查表版 ~8ms）：
     *  消除密网点彩色噪点（蓝/粉斑），并阻断颜色越过黑色轮廓线渗色。 */
    private fun jointBilateralChroma(
        aArr: FloatArray,
        bArr: FloatArray,
        gBytes: ByteArray,
        w: Int,
        h: Int,
    ) {
        val n = w * h
        val outA = FloatArray(n)
        val outB = FloatArray(n)
        val rLut = bilateralRangeLut
        val sw = FloatArray(25)
        for (dy in -2..2) {
            for (dx in -2..2) {
                sw[(dy + 2) * 5 + (dx + 2)] = exp(-0.5f * (dx * dx + dy * dy) / (1.4f * 1.4f))
            }
        }
        for (y in 0 until h) {
            val row = y * w
            for (x in 0 until w) {
                val i = row + x
                val gc = gBytes[i].toInt() and 0xFF
                var accA = 0.0f
                var accB = 0.0f
                var accW = 0.0f
                for (dy in -2..2) {
                    val ny = (y + dy).coerceIn(0, h - 1)
                    val nRow = ny * w
                    val kRow = (dy + 2) * 5
                    for (dx in -2..2) {
                        val nx = (x + dx).coerceIn(0, w - 1)
                        val ni = nRow + nx
                        val diff = (gBytes[ni].toInt() and 0xFF) - gc
                        val ad = if (diff < 0) -diff else diff
                        val wt = sw[kRow + (dx + 2)] * rLut[ad]
                        accA += aArr[ni] * wt
                        accB += bArr[ni] * wt
                        accW += wt
                    }
                }
                val inv = if (accW > 1e-5f) 1.0f / accW else 1.0f
                outA[i] = accA * inv
                outB[i] = accB * inv
            }
        }
        System.arraycopy(outA, 0, aArr, 0, n)
        System.arraycopy(outB, 0, bArr, 0, n)
    }

    /**
     * 在低分预测图（~180k 像素，耗时仅 ~18ms）上执行 v10b 全画风自适应后处理：
     *   0) 边缘引导 Joint-Bilateral 色度去噪 + 边缘连通白边/对话框护纸白
     *   1) 封面/预设三阶画风 DNA（明度 P15/P50/P85 曲线 + 亮/灰/暗三阶色相与彩度迁移）
     *   2) 肤色三阶色卡「对号入座」（亮/灰/暗三档肤色平滑重映射，不误伤衣服与背景）
     *   3) ColorUNet 淡色自适应彩度恢复 + 天鹅绒黑锚（保黑发/黑衣/暗背景，绝不伤蓝天）
     *   4) 用户单本微调滑块（中调网点变浅 toneLift / 饱和度 saturation + 软拐点 / 色温 warmth）
     */
    private fun applyThreeToneStyleLowRes(
        rgbLowF: Mat,
        grayLowU8: Mat,
        params: ColorizeParams,
        modelType: String = "mlc_v6",
    ) {
        val h = rgbLowF.height()
        val w = rgbLowF.width()
        val n = h * w

        val labMat = Mat()
        Imgproc.cvtColor(rgbLowF, labMat, Imgproc.COLOR_RGB2Lab)
        val lab = FloatArray(n * 3)
        labMat.get(0, 0, lab)
        val gBytes = ByteArray(n)
        grayLowU8.get(0, 0, gBytes)

        val lArr = FloatArray(n)
        val aArr = FloatArray(n)
        val bArr = FloatArray(n)
        val cArr = FloatArray(n)
        val gArr = FloatArray(n)
        val wPaperArr = FloatArray(n)
        val wActive = FloatArray(n)

        for (i in 0 until n) {
            lArr[i] = lab[i * 3]
            aArr[i] = lab[i * 3 + 1]
            bArr[i] = lab[i * 3 + 2]
            gArr[i] = (gBytes[i].toInt() and 0xFF) / 255.0f
        }

        // ---- 0a) 边缘引导色度去噪（清网点彩斑 + 止边缘渗色，256 级 LUT 查表提速 4~6x） ----
        jointBilateralChroma(aArr, bArr, gBytes, w, h)

        // ---- 0b) 边缘连通白分镜缝 + 对话框纯白保护（绝不误伤强彩蓝天或裸肤） ----
        val gutter = computeBorderWhiteMask(gBytes, w, h, thresh = 248)
        var validCount = 0
        for (i in 0 until n) {
            var l = lArr[i]
            var a = aArr[i]
            var b = bArr[i]
            val c = sqrt(a * a + b * b)
            val g = gArr[i]

            val wGutter = gutter[i] *
                clamp01((g - 0.94f) / 0.04f) *
                clamp01((l - 74.0f) / 12.0f) *
                clamp01((22.0f - c) / 10.0f)
            val wBubble = clamp01((g - 0.95f) / 0.04f) *
                clamp01((l - 80.0f) / 9.0f) *
                clamp01((14.0f - c) / 6.0f)
            val wp = maxOf(wGutter, wBubble)
            wPaperArr[i] = wp
            if (wp > 1e-4f) {
                val inv = 1.0f - wp
                l = l * inv + 100.0f * wp
                a *= inv
                b *= inv
            }
            lArr[i] = l; aArr[i] = a; bArr[i] = b
            val cClean = sqrt(a * a + b * b)
            cArr[i] = cClean
            lab[i * 3] = l; lab[i * 3 + 1] = a; lab[i * 3 + 2] = b

            val wInk = clamp01((l - 6.0f) / 14.0f)
            val wa = (1.0f - wp) * wInk
            wActive[i] = wa
            if (wa > 0.5f && l > 10.0f) validCount++
        }

        val strength = params.styleStrength.coerceIn(0.0f, 1.0f)
        val style = params.coverStyle
        val skin = params.skinCard

        // ---- 1) 封面/预设三阶画风迁移（全原生 FloatArray 零装箱，彻底消除千万级 java.lang.Float GC 抖动） ----
        if (style != null && style.size >= 13 && strength > 0.01f && validCount > 150) {
            val vL = FloatArray(validCount)
            val vC = FloatArray(validCount)
            val halfCap = validCount / 2 + 4
            val shdA = FloatArray(halfCap); val shdB = FloatArray(halfCap); var shdN = 0
            val midA = FloatArray(halfCap); val midB = FloatArray(halfCap); var midN = 0
            val hiA = FloatArray(halfCap); val hiB = FloatArray(halfCap); var hiN = 0
            var idx = 0
            for (i in 0 until n) {
                if (wActive[i] > 0.5f && lArr[i] > 10.0f) {
                    val l = lArr[i]
                    vL[idx] = l
                    vC[idx] = cArr[i]
                    idx++
                    if ((idx and 1) == 0) {
                        when {
                            l < 42.0f -> { shdA[shdN] = aArr[i]; shdB[shdN] = bArr[i]; shdN++ }
                            l < 72.0f -> { midA[midN] = aArr[i]; midB[midN] = bArr[i]; midN++ }
                            else -> { hiA[hiN] = aArr[i]; hiB[hiN] = bArr[i]; hiN++ }
                        }
                    }
                }
            }
            vL.sort()
            vC.sort()
            val srcP15 = sortedPercentile(vL, 0.15f)
            val srcP50 = sortedPercentile(vL, 0.50f)
            val srcP85 = sortedPercentile(vL, 0.85f)
            val srcC65 = maxOf(8.0f, sortedPercentile(vC, 0.65f))

            val tgtP15 = (srcP15 + strength * (style[0] - srcP15).coerceIn(-18.0f, 22.0f)).coerceIn(4.0f, 60.0f)
            val tgtP50 = maxOf(tgtP15 + 4.0f, (srcP50 + strength * (style[1] - srcP50).coerceIn(-16.0f, 20.0f)).coerceIn(25.0f, 82.0f))
            val tgtP85 = maxOf(tgtP50 + 4.0f, (srcP85 + strength * (style[2] - srcP85).coerceIn(-12.0f, 14.0f)).coerceIn(55.0f, 95.0f))
            val x1 = maxOf(5.0f, srcP15)
            val x2 = maxOf(x1 + 5.0f, srcP50)
            val x3 = maxOf(x2 + 5.0f, srcP85)

            val allA = arrayMedian(midA, midN, 0.0f)
            val allB = arrayMedian(midB, midN, 0.0f)
            val szShdA = arrayMedian(shdA, shdN, allA); val szShdB = arrayMedian(shdB, shdN, allB)
            val szMidA = allA; val szMidB = allB
            val szHiA = arrayMedian(hiA, hiN, allA); val szHiB = arrayMedian(hiB, hiN, allB)

            val dShdA = (style[4] - szShdA).coerceIn(-14.0f, 14.0f)
            val dShdB = (style[5] - szShdB).coerceIn(-18.0f, 18.0f)
            val dMidA = (style[7] - szMidA).coerceIn(-10.0f, 10.0f)
            val dMidB = (style[8] - szMidB).coerceIn(-12.0f, 12.0f)
            val dHiA = (style[10] - szHiA).coerceIn(-10.0f, 10.0f)
            val dHiB = (style[11] - szHiB).coerceIn(-12.0f, 12.0f)

            val satRatio = (style[3] / srcC65).coerceIn(0.50f, 1.35f)
            val satScale = 1.0f + strength * (satRatio - 1.0f)
            val shiftK = strength * 0.72f

            for (i in 0 until n) {
                val wa = wActive[i]
                if (wa <= 1e-4f) continue
                val l = lArr[i]
                val lMap = interp5(l, x1, x2, x3, tgtP15, tgtP50, tgtP85)
                val wShd = clamp01((52.0f - l) / 22.0f)
                val wHi = clamp01((l - 62.0f) / 22.0f)
                val wMid = clamp01(1.0f - wShd - wHi)
                val da = (wShd * dShdA + wMid * dMidA + wHi * dHiA) * shiftK
                val db = (wShd * dShdB + wMid * dMidB + wHi * dHiB) * shiftK

                lArr[i] = l + (lMap - l) * wa
                val sEff = 1.0f + (satScale - 1.0f) * wa
                aArr[i] = aArr[i] * sEff + da * wa
                bArr[i] = bArr[i] * sEff + db * wa
            }
        }

        // ---- 2) 肤色三阶色卡「对号入座」（原始 FloatArray 零装箱） ----
        if (skin != null && skin.size >= 9 && strength > 0.01f) {
            val wSkin = FloatArray(n)
            val skinLs = FloatArray(n)
            var skinN = 0
            for (i in 0 until n) {
                val a0 = lab[i * 3 + 1]
                val b0 = lab[i * 3 + 2]
                if (a0 <= 1.0f || b0 <= 2.5f) continue
                val l0 = lab[i * 3]
                val c0 = cArr[i]
                val hue = (atan2(b0.toDouble(), a0.toDouble()) * 57.2957795).toFloat()
                val dh = (hue - 46.0f) / 18.0f
                val wHue = exp(-0.5f * dh * dh)
                val wC = clamp01((c0 - 5.0f) / 6.0f) * clamp01((45.0f - c0) / 10.0f)
                val wLs = clamp01((l0 - 35.0f) / 12.0f) * clamp01((94.0f - l0) / 6.0f)
                val ws = wHue * wC * wLs * wActive[i]
                wSkin[i] = ws
                if (ws > 0.35f) skinLs[skinN++] = l0
            }
            if (skinN > 60) {
                Arrays.sort(skinLs, 0, skinN)
                val p20 = skinLs[(skinN * 0.20f).toInt().coerceIn(0, skinN - 1)]
                val p85 = skinLs[(skinN * 0.85f).toInt().coerceIn(0, skinN - 1)]
                val span = maxOf(8.0f, p85 - p20)
                val skinStrength = strength * 0.80f
                for (i in 0 until n) {
                    val ws = wSkin[i]
                    if (ws <= 0.01f) continue
                    val t = clamp01((lab[i * 3] - p20) / span)
                    val w0 = clamp01(1.0f - 2.0f * t)
                    val w2 = clamp01(2.0f * t - 1.0f)
                    val w1 = 1.0f - w0 - w2
                    val tgtL = w0 * skin[0] + w1 * skin[3] + w2 * skin[6]
                    val tgtA = w0 * skin[1] + w1 * skin[4] + w2 * skin[7]
                    val tgtB = w0 * skin[2] + w1 * skin[5] + w2 * skin[8]
                    val k = ws * skinStrength
                    lArr[i] = lArr[i] * (1.0f - k * 0.45f) + tgtL * (k * 0.45f)
                    aArr[i] = aArr[i] * (1.0f - k) + tgtA * k
                    bArr[i] = bArr[i] * (1.0f - k) + tgtB * k
                }
            }
        }

        // ---- 3) ColorUNet 淡页自适应彩度恢复 + 天鹅绒黑锚 + 用户单本微调滑块 ----
        var autoSat = 1.0f
        if (modelType == "colorunet") {
            val paintedCs = FloatArray(n)
            var paintedN = 0
            for (i in 0 until n) {
                if (wActive[i] > 0.5f && gArr[i] > 0.14f && gArr[i] < 0.92f) {
                    paintedCs[paintedN++] = sqrt(aArr[i] * aArr[i] + bArr[i] * bArr[i])
                }
            }
            if (paintedN > 150) {
                Arrays.sort(paintedCs, 0, paintedN)
                val c65 = paintedCs[(paintedN * 0.65f).toInt().coerceIn(0, paintedN - 1)]
                if (c65 < 16.5f) {
                    autoSat = (16.5f / maxOf(c65, 6.5f)).coerceIn(1.0f, 1.48f)
                }
            }
        }

        val toneLift = params.toneLift.coerceIn(-0.35f, 0.75f)
        val sat = (params.saturation * params.intensity * autoSat).coerceIn(0.15f, 2.20f)
        val warmth = params.warmth.coerceIn(-28.0f, 28.0f)
        for (i in 0 until n) {
            var l = lArr[i]
            var a = aArr[i]
            var b = bArr[i]
            val g = gArr[i]
            val wa = wActive[i]
            val wp = wPaperArr[i]

            // 中调网点/排线变浅：以原图灰度 g > 0.12 为门禁，绝不把纯黑头发/黑衣洗灰！
            if (kotlin.math.abs(toneLift) > 0.005f) {
                val wToneBand = clamp01((g - 0.12f) / 0.16f) * clamp01((0.82f - g) / 0.22f)
                val wDarkL = clamp01((l - 12.0f) / 14.0f) * clamp01((76.0f - l) / 22.0f)
                l = (l + toneLift * 24.0f * wToneBand * wDarkL * wa).coerceIn(0.0f, 100.0f)
            }

            // 天鹅绒黑锚：原图纯黑实色 (g < 0.09) 且模型未判成高亮蓝天 (L>36 && C>16) 时，
            // 恢复深邃墨黑质感（治佐助黑发/黑衣、暗背景发灰发蓝，同时 100% 保住黑底画成的夏日蓝天）
            val cPre = sqrt(a * a + b * b)
            val notBrightSky = 1.0f - clamp01((l - 36.0f) / 12.0f) * clamp01((cPre - 16.0f) / 8.0f)
            val wSolidBlack = clamp01((0.09f - g) / 0.07f) * notBrightSky * (1.0f - wp)
            if (wSolidBlack > 1e-4f) {
                l *= (1.0f - 0.58f * wSolidBlack)
                a *= (1.0f - 0.40f * wSolidBlack)
                b *= (1.0f - 0.40f * wSolidBlack)
            }

            if (kotlin.math.abs(sat - 1.0f) > 0.005f) {
                val sEff = 1.0f + (sat - 1.0f) * wa
                a *= sEff
                b *= sEff
            }
            if (kotlin.math.abs(warmth) > 0.01f) {
                val cNow = sqrt(a * a + b * b)
                val cwMask = (0.35f + 0.65f * clamp01((cNow - 1.5f) / 6.0f)) * wa
                b += warmth * cwMask
                a += (warmth * 0.25f) * cwMask
            }

            // 软拐点色度限幅（C > 38 渐进压缩，避免提饱和后出现荧光溢出）
            val c2 = sqrt(a * a + b * b)
            if (c2 > 38.0f) {
                val cComp = 38.0f + 18.0f * kotlin.math.tanh(((c2 - 38.0f) / 18.0f).toDouble()).toFloat()
                val k = cComp / c2
                a *= k
                b *= k
            }

            lab[i * 3] = l.coerceIn(0.0f, 100.0f)
            lab[i * 3 + 1] = a
            lab[i * 3 + 2] = b
        }

        labMat.put(0, 0, lab)
        Imgproc.cvtColor(labMat, rgbLowF, Imgproc.COLOR_Lab2RGB)
        labMat.release()
        Core.min(rgbLowF, Scalar(1.0, 1.0, 1.0), rgbLowF)
        Core.max(rgbLowF, Scalar(0.0, 0.0, 0.0), rgbLowF)
    }

    /**
     * 高频墨线正片叠底（零接缝 + 低峰值内存版）：
     *   - 先把低分彩图转成 uint8 再做全分辨率双三次放大（比 float32 省 4 倍内存且 NEON SIMD 快 3 倍，彻底无水平接缝）
     *   - 再按 256 行分条带逐像素混合，Java 堆峰值 < 2MB
     */
    private fun compositeHfMultiply(
        grayU8: Mat,
        styledRgbLowF: Mat,
        params: ColorizeParams,
    ): Mat {
        val h = grayU8.height()
        val w = grayU8.width()
        val cw = styledRgbLowF.width()
        val ch = styledRgbLowF.height()

        val predLowU8 = Mat()
        styledRgbLowF.convertTo(predLowU8, CvType.CV_8UC3, 255.0)
        val predUpU8 = Mat()
        Imgproc.resize(predLowU8, predUpU8, Size(w.toDouble(), h.toDouble()), 0.0, 0.0, Imgproc.INTER_CUBIC)
        predLowU8.release()

        val grayLow = Mat()
        Imgproc.resize(grayU8, grayLow, Size(cw.toDouble(), ch.toDouble()), 0.0, 0.0, Imgproc.INTER_AREA)
        val lowUpU8 = Mat()
        Imgproc.resize(grayLow, lowUpU8, Size(w.toDouble(), h.toDouble()), 0.0, 0.0, Imgproc.INTER_LINEAR)
        grayLow.release()

        val outBgrU8 = Mat(h, w, CvType.CV_8UC3)
        val inkMult = params.inkMultiply.coerceIn(0.0f, 1.0f)
        val stripRows = 256

        val gStrip = ByteArray(stripRows * w)
        val lowStrip = ByteArray(stripRows * w)
        val predStrip = ByteArray(stripRows * w * 3)
        val outStrip = ByteArray(stripRows * w * 3)

        var y = 0
        while (y < h) {
            val rows = minOf(stripRows, h - y)
            val count = rows * w
            val gBuf = if (rows == stripRows) gStrip else ByteArray(count)
            val lBuf = if (rows == stripRows) lowStrip else ByteArray(count)
            val pBuf = if (rows == stripRows) predStrip else ByteArray(count * 3)
            val oBuf = if (rows == stripRows) outStrip else ByteArray(count * 3)

            val gRoi = grayU8.submat(y, y + rows, 0, w)
            val lRoi = lowUpU8.submat(y, y + rows, 0, w)
            val pRoi = predUpU8.submat(y, y + rows, 0, w)
            gRoi.get(0, 0, gBuf)
            lRoi.get(0, 0, lBuf)
            pRoi.get(0, 0, pBuf)
            gRoi.release(); lRoi.release(); pRoi.release()

            val u8Lut = u8ToFloatLut
            for (i in 0 until count) {
                val g = u8Lut[gBuf[i].toInt() and 0xFF]
                val low = u8Lut[lBuf[i].toInt() and 0xFF]
                val base = i * 3
                var r = u8Lut[pBuf[base].toInt() and 0xFF]
                var gr = u8Lut[pBuf[base + 1].toInt() and 0xFF]
                var bl = u8Lut[pBuf[base + 2].toInt() and 0xFF]

                val rawRatio = (g + 0.04f) / (low + 0.04f)
                val hf = if (rawRatio < 1.0f) {
                    1.0f - inkMult * (1.0f - rawRatio)
                } else {
                    val lift = minOf(rawRatio, 1.35f) - 1.0f
                    1.0f + inkMult * 0.65f * lift
                }
                r = (r * hf).coerceIn(0.0f, 1.0f)
                gr = (gr * hf).coerceIn(0.0f, 1.0f)
                bl = (bl * hf).coerceIn(0.0f, 1.0f)

                if (g < 0.12f && low > 0.16f) {
                    val inkW = clamp01((0.12f - g) / 0.12f) * clamp01((low - 0.14f) / 0.18f) * inkMult
                    val inv = 1.0f - inkW
                    r = r * inv + g * inkW
                    gr = gr * inv + g * inkW
                    bl = bl * inv + g * inkW
                }

                // 全分辨率纯白收口：必须同时满足 g > 0.94 且 low > 0.93，彻底杜绝砂点背景白噪点！
                if (g > 0.94f && low > 0.93f) {
                    val cMax = maxOf(r, maxOf(gr, bl))
                    val cMin = minOf(r, minOf(gr, bl))
                    val spread = cMax - cMin
                    if (cMin > 0.80f && spread < 0.10f) {
                        val wb = clamp01((g - 0.94f) / 0.04f) *
                            clamp01((low - 0.93f) / 0.05f) *
                            clamp01((cMin - 0.80f) / 0.10f) *
                            clamp01((0.10f - spread) / 0.06f)
                        val inv = 1.0f - wb
                        r = r * inv + 1.0f * wb
                        gr = gr * inv + 1.0f * wb
                        bl = bl * inv + 1.0f * wb
                    }
                }

                oBuf[base] = (bl * 255.0f + 0.5f).toInt().coerceIn(0, 255).toByte()
                oBuf[base + 1] = (gr * 255.0f + 0.5f).toInt().coerceIn(0, 255).toByte()
                oBuf[base + 2] = (r * 255.0f + 0.5f).toInt().coerceIn(0, 255).toByte()
            }

            val oRoi = outBgrU8.submat(y, y + rows, 0, w)
            oRoi.put(0, 0, oBuf)
            oRoi.release()
            y += rows
        }

        predUpU8.release()
        lowUpU8.release()
        return outBgrU8
    }

    private fun clamp01(v: Float): Float = if (v < 0.0f) 0.0f else if (v > 1.0f) 1.0f else v

    private fun sortedPercentile(sorted: FloatArray, q: Float): Float {
        if (sorted.isEmpty()) return 50.0f
        val idx = (q * (sorted.size - 1)).toInt().coerceIn(0, sorted.lastIndex)
        return sorted[idx]
    }

    private fun arrayMedian(arr: FloatArray, len: Int, fallback: Float): Float {
        if (len < 16) return fallback
        Arrays.sort(arr, 0, len)
        return arr[len / 2]
    }

    private fun interp5(
        x: Float, x1: Float, x2: Float, x3: Float,
        y1: Float, y2: Float, y3: Float,
    ): Float = when {
        x <= 0.0f -> 0.0f
        x < x1 -> y1 * (x / x1)
        x < x2 -> y1 + (y2 - y1) * ((x - x1) / (x2 - x1))
        x < x3 -> y2 + (y3 - y2) * ((x - x2) / (x3 - x2))
        x < 100.0f -> y3 + (100.0f - y3) * ((x - x3) / maxOf(1.0f, 100.0f - x3))
        else -> 100.0f
    }

    /**
     * 对单通道 float Mat 做「拐点式」彩度压缩（a、b 两通道联合处理，先算 C=√(a²+b²)）：
     *   C <= t          → 原样保留（正常肤色/衣物颜色不会被压淡）
     *   C >  t          → t + (lim-t)·tanh((C-t)/(lim-t))，把过饱和的脏色平滑压回 lim 以内
     * 之前用全局 lim·tanh(C·sat/lim) 会把所有颜色都压扁（中调 C 从 35 掉到 15，看着发灰发浅）。
     */
    private fun kneeCompressChroma(aCh: Mat, bCh: Mat, t: Float, lim: Float) {
        val h = aCh.height()
        val w = aCh.width()
        val n = h * w
        val a = FloatArray(n)
        val b = FloatArray(n)
        aCh.get(0, 0, a)
        bCh.get(0, 0, b)
        val span = lim - t
        for (i in 0 until n) {
            val c = kotlin.math.sqrt(a[i] * a[i] + b[i] * b[i])
            if (c > 1e-4f && c > t) {
                val cn = t + span * kotlin.math.tanh((c - t) / span)
                val s = cn / c
                a[i] *= s
                b[i] *= s
            }
        }
        aCh.put(0, 0, a)
        bCh.put(0, 0, b)
    }

    /**
     * 从会话输入维度推导固定正方形边长（如 DDColor 的 256/512）。
     * 读不到动态维度时回退 [fallback]。
     */
    private fun getColorizerSide(session: OrtSession, channels: Int, fallback: Int): Int {
        try {
            val name = session.inputNames.iterator().next()
            val info = session.inputInfo[name]?.info as? ai.onnxruntime.TensorInfo
            val shape = info?.shape
            if (shape != null && shape.size == 4) {
                val h = shape[2].toInt()
                val w = shape[3].toInt()
                if (h > 0 && w > 0) return h
            }
        } catch (_: Throwable) {
        }
        return fallback
    }

    // ----------------------------------------------------------------
    // ESRGAN / ACNet：输入 0–1，放大倍数由模型实际维度推导（见 getModelInfo）。
    //  - Real-ESRGAN：3 通道 RGB [1,3,H,W] -> [1,3,scale·H,scale·W]，全 RGB 管线；
    //  - 官方 Anime4K v4 ACNet：1 通道 Y 亮度 [1,1,H,W] -> [1,1,2H,2W]，走 colorizeAcnet
    //    （RGB -> YCrCb，Y 超分 + CbCr 双线性 -> 合并）。按输入通道数自动路由。
    // 对应 realesrgan 官方推理（img/255 -> RGB -> NCHW -> 推理 -> NCHW -> *255）
    //  - 不归一化到 ImageNet 均值（animevideov3 仅 /255）
    //  - intensity 围绕中性灰 0.5 做对比缩放（默认 1.0 = 不变）
    //
    // 固定尺寸分块策略（NNAPI 友好）：
    //  - 所有 tile（含边界残块）一律 padding 到恒定 TILE_IN×TILE_IN 再送入模型。
    //    ONNX Runtime 的 NNAPI EP 在模型含动态维度时按首次实际形状编译计算图；
    //    形状每变一次就重编译一次，是此前"大图极慢"的主因。输入形状恒定后
    //    整个会话只编译一次，后续 tile 直接复用，可全程走 GPU/NPU。
    //  - ART 堆峰值恒定 = 3*(4*TILE_IN)^2*4 字节 ≈ 28MB（与原图尺寸无关），
    //    彻底消除此前按图尺寸增长导致的 OOM。
    //  - 核心区在 tile 内恒定从 (PAD,PAD) 起，输出按 PAD*scale 中心裁剪，消除接缝。
    //  - NNAPI 输出健全性自检：首个 tile 若"输入非黑、输出全黑"，判定后端异常，
    //    自动整图切 CPU 重跑（CPU EP 对任意形状稳定正确）。
    // ----------------------------------------------------------------
    private fun colorizeEsrgan(
        inputBitmap: Bitmap,
        session: OrtSession,
        modelPath: String,
        useNnapi: Boolean,
        intensity: Float
    ): Bitmap {
        // 先探测模型输入通道数：Real-ESRGAN 为 3(RGB)，官方 Anime4K v4 ACNet 为 1(Y 亮度)。
        // 按通道路由到对应管线，模型无关——换权重无需改原生。
        val cpuSession = modelManager.getSession(modelPath, false)
        val info = getModelInfo(modelPath, cpuSession)
        if (info.channels == 1) {
            return colorizeAcnet(
                inputBitmap, session, modelPath, useNnapi, intensity, info.scale
            )
        }

        val bgr = ImageUtils.bitmapToBgrMat(inputBitmap) // (H,W,3) BGR uint8
        val h = bgr.height()
        val w = bgr.width()

        // BGR -> RGB（模型以 RGB 训练）-> float32 [0,1]（animevideov3 仅 /255）
        val rgb = Mat()
        Imgproc.cvtColor(bgr, rgb, Imgproc.COLOR_BGR2RGB)
        val rgbF = Mat()
        rgb.convertTo(rgbF, CvType.CV_32F, 1.0 / 255.0)
        bgr.release()
        rgb.release()

        try {
            // 放大倍数从模型实际输入/输出维度推导（探测一次并缓存），不再硬编码——
            // 换 2x/3x/4x 权重时自动适配，无需改代码。用 CPU 会话探测，与 NNAPI 是否偏色无关。
            val scale = info.scale
            if (!useNnapi) {
                // CPU：输出恒正确，无需自检
                val out = colorizeEsrganFixedTile(
                    rgbF, h, w, session, intensity, scale, cpuRef = null, channels = 3
                )!!
                return rgbU8ToBitmap(out)
            }
            // NNAPI：首 tile 与 CPU 参考对比，拦截后端返回的错误颜色（典型如整体偏红）。
            // 旧逻辑只检测"全黑"，漏掉了"偏色但仍非黑"的损坏——某些设备的 NNAPI
            // 会把 Real-ESRGAN 输出染红而非归零，表现就是超分后发红。
            val out = colorizeEsrganFixedTile(
                rgbF, h, w, session, intensity, scale, cpuRef = cpuSession, channels = 3
            )
            if (out != null) return rgbU8ToBitmap(out)

            // NNAPI 不可信 -> 整图切 CPU 重跑
            val outCpu = colorizeEsrganFixedTile(
                rgbF, h, w, cpuSession, intensity, scale, cpuRef = null, channels = 3
            )!!
            return rgbU8ToBitmap(outCpu)
        } finally {
            rgbF.release()
        }
    }

    /** uint8 RGB [H,W,3] -> Bitmap（RGB -> BGR，bgrMatToBitmap 内部再做 BGR2RGBA） */
    private fun rgbU8ToBitmap(outRgbU8: Mat): Bitmap {
        val outBgr = Mat()
        Imgproc.cvtColor(outRgbU8, outBgr, Imgproc.COLOR_RGB2BGR)
        outRgbU8.release()
        val bmp = ImageUtils.bgrMatToBitmap(outBgr)
        outBgr.release()
        return bmp
    }

    /**
     * 官方 Anime4K v4 ACNet 管线：模型只吃 1 通道 Y（亮度），色度通道双线性放大。
     * RGB -> YCrCb -> Y 用 ACNet 超分 + Cr/Cb 双线性 2x -> 合并回 YCrCb -> BGR。
     * 与 Anime4KCPP 官方 Android 集成一致（ACNet 即为此设计的 luma 超分器）。
     */
    private fun colorizeAcnet(
        inputBitmap: Bitmap,
        session: OrtSession,
        modelPath: String,
        useNnapi: Boolean,
        intensity: Float,
        scale: Int
    ): Bitmap {
        val bgr = ImageUtils.bitmapToBgrMat(inputBitmap)
        val h = bgr.height()
        val w = bgr.width()

        val ycrcb = Mat()
        Imgproc.cvtColor(bgr, ycrcb, Imgproc.COLOR_BGR2YCrCb)
        val planes = ArrayList<Mat>(3)
        Core.split(ycrcb, planes) // [Y, Cr, Cb]，Y 为亮度 uint8
        bgr.release()
        ycrcb.release()
        val y = planes[0]
        val cr = planes[1]
        val cb = planes[2]

        // Y -> float32 [0,1]
        val yF = Mat()
        y.convertTo(yF, CvType.CV_32F, 1.0 / 255.0)
        y.release()

        try {
            val cpuSession = modelManager.getSession(modelPath, false)
            val outY = if (!useNnapi) {
                colorizeEsrganFixedTile(
                    yF, h, w, session, intensity, scale, cpuRef = null, channels = 1
                )!!
            } else {
                colorizeEsrganFixedTile(
                    yF, h, w, session, intensity, scale, cpuRef = cpuSession, channels = 1
                ) ?: colorizeEsrganFixedTile(
                    yF, h, w, cpuSession, intensity, scale, cpuRef = null, channels = 1
                )!!
            }

            // 色度双线性放大（保持 uint8，与 Y 输出合并）
            val outW = w * scale
            val outH = h * scale
            val size = Size(outW.toDouble(), outH.toDouble())
            val crUp = Mat()
            Imgproc.resize(cr, crUp, size, 0.0, 0.0, Imgproc.INTER_LINEAR)
            val cbUp = Mat()
            Imgproc.resize(cb, cbUp, size, 0.0, 0.0, Imgproc.INTER_LINEAR)
            cr.release()
            cb.release()

            // 合并 [Y_up, Cr_up, Cb_up] -> YCrCb -> BGR
            val outYcrcb = Mat()
            Core.merge(listOf(outY, crUp, cbUp), outYcrcb)
            val outBgr = Mat()
            Imgproc.cvtColor(outYcrcb, outBgr, Imgproc.COLOR_YCrCb2BGR)
            outYcrcb.release()
            val bmp = ImageUtils.bgrMatToBitmap(outBgr)
            outBgr.release()
            outY.release()
            crUp.release()
            cbUp.release()
            return bmp
        } finally {
            yF.release()
        }
    }

    /**
     * 固定尺寸分块推理（模型无关，按 channels 区分 3 通道 RGB 与 1 通道 Y）。
     * 返回 uint8 输出 Mat（3 通道 RGB 或 1 通道 Y），由调用方做颜色空间转换。
     * 返回 null 表示 NNAPI 首 tile 自检未过（全黑或偏色，后端不可信），由调用方回退 CPU。
     * cpuRef 非空时开启自检；为 null 时（CPU 路径或回退重跑）不做自检。
     */
    private fun colorizeEsrganFixedTile(
        inputF: Mat, h: Int, w: Int,
        session: OrtSession, intensity: Float, scale: Int, cpuRef: OrtSession?,
        channels: Int
    ): Mat? {
        val outH = h * scale
        val outW = w * scale

        // 固定输入边长。384 兼顾单 tile 计算量与 ART 堆峰值（输出 1536² ≈ 28MB）
        val tileIn = 384
        val pad = 16                    // 每边重叠感受野，裁剪后消除接缝
        val core = tileIn - 2 * pad     // 每个 tile 实际贡献的有效边长 = 352

        // 全图 uint8 输出（native 内存，不占 ART 堆）
        val outU8 = Mat.zeros(outH, outW, CvType.CV_8UC(channels))
        val inputName = session.inputNames.iterator().next()
        var selfChecked = false

        var y = 0
        while (y < h) {
            val coreH = minOf(core, h - y)
            var x = 0
            while (x < w) {
                val coreW = minOf(core, w - x)

                // 源区域（核心区 + 四周 pad），clamp 到图像内
                val sx0 = maxOf(0, x - pad)
                val sy0 = maxOf(0, y - pad)
                val sx1 = minOf(w, x + coreW + pad)
                val sy1 = minOf(h, y + coreH + pad)

                // 补齐到恒定 tileIn×tileIn：越界侧与右/下不足部分用边缘复制填充
                // （BORDER_REPLICATE 对任意 border 大小安全；BORDER_REFLECT 在
                //  border >= 源边长时行为受限，小图会出问题）
                val padLeft = maxOf(0, pad - x)
                val padTop = maxOf(0, pad - y)
                val padRight = tileIn - padLeft - (sx1 - sx0)
                val padBottom = tileIn - padTop - (sy1 - sy0)

                val src = Mat(inputF, Rect(sx0, sy0, sx1 - sx0, sy1 - sy0))
                val tile = Mat()
                Core.copyMakeBorder(
                    src, tile, padTop, padBottom, padLeft, padRight, Core.BORDER_REPLICATE
                )
                src.release()

                // 推理：tile (tileIn,tileIn,channels) float[0,1] -> (1,channels,scale*tileIn,scale*tileIn) NCHW
                val buf = ImageUtils.hwcToNchwFloatBuffer(tile)
                val tensor = OnnxTensor.createTensor(
                    env, buf, longArrayOf(1L, channels.toLong(), tileIn.toLong(), tileIn.toLong())
                )
                val results = session.run(Collections.singletonMap(inputName, tensor))
                val outBuf = (results.get(0) as OnnxTensor).floatBuffer
                val outTile = ImageUtils.nchwToHwcMat(outBuf, channels, tileIn * scale, tileIn * scale)
                tensor.close()
                results.close()

                // 后端健全性自检（仅 NNAPI，cpuRef 即 CPU 参考会话）
                // 关键修正：旧逻辑只在“首个 tile”比对，而阅读器首 tile 常是黑边，
                // NNAPI 对全黑输入也输出近黑，MAE≈0，自检被蒙混通过。改为在“首个含内容
                // tile”上比对，且偏色比对排除近白像素（白底被 clip 在 1.0 看不出红偏，
                // 暗部/墨线最明显），彻底消除白底稀释导致的漏检。
                if (cpuRef != null && !selfChecked) {
                    // 该 tile 是否含内容（各通道标准差之和 > 阈值，排除纯黑/纯白边框）
                    val std = MatOfDouble(); val meanTmp = MatOfDouble()
                    Core.meanStdDev(tile, meanTmp, std)
                    var sumStd = 0.0
                    for (i in 0 until std.rows()) for (j in 0 until std.cols()) sumStd += std.get(i, j)[0]
                    val hasContent = sumStd > 0.02
                    if (hasContent) {
                        val inMean = Core.mean(tile).`val`
                        val outMean = Core.mean(outTile).`val`
                        var inSum = 0.0; var outSum = 0.0
                        for (i in 0 until channels) { inSum += inMean[i]; outSum += outMean[i] }
                        // 1) 全黑：输入非黑但输出全黑 => 后端异常（原自检逻辑保留）
                        if (inSum / channels > 0.05 && outSum / channels < 0.01) {
                            outTile.release()
                            tile.release()
                            outU8.release()
                            return null
                        }
                        // 2) 偏色/失真：与 CPU 参考 tile 在“非近白像素”上比对，逐通道 MAE 超阈值即
                        //    判定后端返回了错误颜色（典型如整体偏红）。NNAPI 在部分设备上仅做
                        //    fp16 近似，正常数值误差远小于阈值；真偏色 MAE 通常在 0.1+，
                        //    阈值取 0.04（≈10/255）留足余量。非近白像素排除后，白底稀释不再漏检。
                        try {
                            val refBuf = ImageUtils.hwcToNchwFloatBuffer(tile)
                            val refTensor = OnnxTensor.createTensor(
                                env, refBuf, longArrayOf(1L, channels.toLong(), tileIn.toLong(), tileIn.toLong())
                            )
                            val refRes = cpuRef.run(Collections.singletonMap(inputName, refTensor))
                            val refOut = (refRes.get(0) as OnnxTensor).floatBuffer
                            val refTile = ImageUtils.nchwToHwcMat(refOut, channels, tileIn * scale, tileIn * scale)
                            refTensor.close()
                            refRes.close()
                            val mae = maxChannelMaeOnContent(outTile, refTile, channels)
                            refTile.release()
                            if (mae > NNAPI_COLOR_TOL) {
                                outTile.release()
                                tile.release()
                                outU8.release()
                                return null
                            }
                        } catch (_: Exception) {
                            // 参考比对异常则不阻断 NNAPI（退化为仅“全黑”自检）
                        }
                        selfChecked = true
                    }
                }
                tile.release()

                // 核心区在 tile 内恒定从 (pad,pad) 起（已验证与 x/y 是否贴边无关）
                val cropRgb = Mat(
                    outTile,
                    Rect(pad * scale, pad * scale, coreW * scale, coreH * scale)
                )
                val cropCopy = Mat()
                cropRgb.copyTo(cropCopy)
                outTile.release()

                // intensity：围绕 0.5 做对比缩放，在 float 空间计算避免截断误差
                // 多通道 Mat 必须每通道都给值：Scalar(0.5) 会把 G/B 通道乘成 0。
                if (intensity != 1.0f) {
                    val half = Mat(cropCopy.size(), cropCopy.type(), Scalar(0.5, 0.5, 0.5))
                    val centered = Mat()
                    Core.subtract(cropCopy, half, centered)
                    Core.multiply(centered, Scalar(intensity.toDouble(), intensity.toDouble(), intensity.toDouble()), centered)
                    Core.add(centered, half, cropCopy)
                    centered.release()
                    half.release()
                }

                // *255 -> uint8（convertTo 的 alpha=255：cvRound + 饱和截断 = clip[0,255]）
                val cropU8 = Mat()
                cropCopy.convertTo(cropU8, CvType.CV_8U, 255.0)
                cropCopy.release()

                // 写入整图输出 ROI
                val roi = Mat(outU8, Rect(x * scale, y * scale, coreW * scale, coreH * scale))
                cropU8.copyTo(roi)
                cropU8.release()
                roi.release()

                x += coreW
            }
            y += coreH
        }

        // 整图偏色兜底（仅 NNAPI + 3 通道 RGB 路径）：在“非近白像素”上统计 R-G 均值，避免白底把
        // 整体偏色均值稀释到阈值以下而漏检。命中即整图作废，由调用方切 CPU 重跑。
        // 单通道 Y 无颜色信息，不适用该检查。
        if (cpuRef != null && channels == 3) {
            val bias = redShiftOnContent(outU8)
            if (bias > NNAPI_COLOR_TOL_RGB) {
                outU8.release()
                return null
            }
        }

        return outU8
    }

    fun close() {
        modelManager.close()
        clearRawCache()
        releaseMlcZeroTensors()
    }

    /**
     * 两个 float HWC Mat 的逐通道 mean absolute error，取各通道中的最大值。
     * 仅在“非近白像素”（max(R,G,B) < 0.9；单通道取 max < 0.9）上统计，
     * 去除白底对偏色均值的稀释：染红设备的红偏是加性偏移，白底被 clip 在 1.0 看不出，
     * 暗部/墨线最明显。用于 NNAPI 输出与 CPU 参考的偏色/失真比对。
     */
    private fun maxChannelMaeOnContent(a: Mat, b: Mat, channels: Int = 3): Double {
        if (channels == 1) {
            val mask = Mat()
            Core.compare(a, Scalar(0.9), mask, Core.CMP_LT) // 非近白像素
            val total = Core.countNonZero(mask)
            if (total == 0) { mask.release(); return 0.0 } // 整 tile 近白，无法判定，视为通过
            val d = Mat()
            Core.absdiff(a, b, d)
            val m = Core.mean(d, mask).`val`
            d.release(); mask.release()
            return m[0]
        }
        val ch = ArrayList<Mat>(3)
        Core.split(a, ch)
        val m1 = Mat(); val maxc = Mat()
        Core.max(ch[0], ch[1], m1); Core.max(m1, ch[2], maxc)
        ch.forEach { it.release() }; m1.release()
        val mask = Mat()
        Core.compare(maxc, Scalar(0.9), mask, Core.CMP_LT) // 非近白像素
        maxc.release()
        val total = Core.countNonZero(mask)
        if (total == 0) { mask.release(); return 0.0 } // 整 tile 近白，无法判定，视为通过
        val d = Mat()
        Core.absdiff(a, b, d)
        val m = Core.mean(d, mask).`val`
        d.release(); mask.release()
        return maxOf(m[0], m[1], m[2])
    }

    /**
     * 整图“红偏”度量：在“非近白像素”上统计 mean(R - G)（uint8 空间 [0,255]）。
     * 正常动漫各色平均后 R≈G≈B，偏色时 R 独高。排除白底以免稀释。
     */
    private fun redShiftOnContent(a: Mat): Double {
        val ch = ArrayList<Mat>(3)
        Core.split(a, ch)
        val m1 = Mat(); val maxc = Mat()
        Core.max(ch[0], ch[1], m1); Core.max(m1, ch[2], maxc)
        val mask = Mat()
        Core.compare(maxc, Scalar(230.0), mask, Core.CMP_LT) // 非近白像素（outRgbU8 为 uint8，阈值取 0.9*255）
        m1.release(); maxc.release()
        val rg = Mat()
        Core.subtract(ch[0], ch[1], rg)
        ch.forEach { it.release() }
        val total = Core.countNonZero(mask)
        val bias = if (total == 0) 0.0 else Core.mean(rg, mask).`val`[0]
        rg.release(); mask.release()
        return bias
    }

    /**
     * 模型信息：输入通道数（1 = Y 亮度/官方 ACNet，3 = RGB/Real-ESRGAN）+ 放大倍数。
     * 用一次极小的 dummy 前向（CPU 会话，与 NNAPI 是否偏色无关）测量输出/输入的空间比值，
     * 并按 modelPath 缓存。依次尝试 3 通道与 1 通道——Real-ESRGAN 吃 RGB，官方 ACNet 吃单通道 Y。
     *
     * 用输出 NCHW float buffer 的长度反推边长，避免依赖各 onnxruntime 版本输出 shape API 的差异。
     */
    private class ModelInfo(val channels: Int, val scale: Int)

    private val modelInfoCache = HashMap<String, ModelInfo>()

    private fun getModelInfo(modelPath: String, cpuSession: OrtSession): ModelInfo {
        synchronized(modelInfoCache) {
            modelInfoCache[modelPath]?.let { return it }
        }
        val probeIn = 64 // 正方形小图，输出必为 (probeIn*scale)²，避免动态维度干扰
        val inputName = cpuSession.inputNames.iterator().next()
        var found: ModelInfo? = null
        // 全零 dummy 即可：形状与具体数值无关。先试 3 通道（Real-ESRGAN），失败再试 1 通道（ACNet）。
        for (ch in intArrayOf(3, 1)) {
            try {
                val dummy = Mat.zeros(
                    probeIn, probeIn,
                    if (ch == 3) CvType.CV_32FC(3) else CvType.CV_32FC(1)
                )
                val buf = ImageUtils.hwcToNchwFloatBuffer(dummy)
                dummy.release()
                val tensor = OnnxTensor.createTensor(
                    env, buf, longArrayOf(1L, ch.toLong(), probeIn.toLong(), probeIn.toLong())
                )
                val results = cpuSession.run(Collections.singletonMap(inputName, tensor))
                val outBuf = (results.get(0) as OnnxTensor).floatBuffer
                val total = outBuf.remaining().toLong() // 1*ch*outH*outW
                val px = total / ch
                val side = kotlin.math.sqrt(px.toDouble()).roundToLong() // 输入正方形 => 输出正方形
                tensor.close()
                results.close()
                val scale =
                    if (side > 0 && side % probeIn == 0L) (side / probeIn).toInt()
                    else if (ch == 1) 2 else 4
                found = ModelInfo(ch, scale)
                break
            } catch (_: Exception) {
                // 通道数不符（1ch 模型拒绝 3ch 输入等），尝试下一个
            }
        }
        val info = found ?: ModelInfo(3, 1)
        synchronized(modelInfoCache) {
            modelInfoCache[modelPath] = info
        }
        return info
    }

    /// 丢弃已缓存的 ONNX 会话与辅助张量（不释放 env），同时清理原始低分预测缓存。
    fun resetSession() {
        modelManager.close()
        clearRawCache()
        releaseMlcZeroTensors()
    }

    /**
     * 探测外部 .onnx 应使用的推理类型：读取输入/输出张量签名。
     *  - 输入含 "L_bw"（或 4 输入 1 通道）→ "mlc_v6"（2026 Manga Light Colorizer V6）
     *  - 输入含 "gray" 和 "small" → "colorunet"（2026 ColorUNet-Manga-61M）
     *  - 输入通道 5 → "manga"（旧漫画模型 [1,5,H,W]）
     *  - 输入通道 3 且输出通道 2 → "ddcolor"（Lab ab 预测）
     *  - 输入通道 3 且输出通道 3 → "deoldify"（BGR 完整图）
     */
    fun probeModelType(modelPath: String): String? {
        val session = modelManager.getSession(modelPath, false, preferXnnpack = false)
        val inNames = session.inputNames
        if (inNames.contains("L_bw")) return "mlc_v6"
        if (inNames.contains("gray") && inNames.contains("small")) return "colorunet"
        val inName = inNames.iterator().next()
        val inInfo = session.inputInfo[inName]?.info as? ai.onnxruntime.TensorInfo
        val inShape = inInfo?.shape
        val inChannels =
            if (inShape != null && inShape.size == 4) inShape[1].toInt() else 0
        if (inChannels == 1 && inNames.size >= 4) return "mlc_v6"
        if (inChannels == 5) return "manga"
        if (inChannels != 3) return null
        val outName = session.outputNames.iterator().next()
        val outInfo = session.outputInfo[outName]?.info as? ai.onnxruntime.TensorInfo
        val outShape = outInfo?.shape
        val outChannels =
            if (outShape != null && outShape.size == 4) outShape[1].toInt() else 0
        return when (outChannels) {
            2 -> "ddcolor"
            3 -> "deoldify"
            else -> null
        }
    }
}
