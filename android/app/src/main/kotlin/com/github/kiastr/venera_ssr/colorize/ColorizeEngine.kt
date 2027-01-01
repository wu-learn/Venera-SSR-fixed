package com.github.kiastr.venera_ssr.colorize

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import android.graphics.Bitmap
import org.opencv.core.Core
import org.opencv.core.CvType
import org.opencv.core.Mat
import org.opencv.core.MatOfDouble
import org.opencv.core.Rect
import org.opencv.core.Scalar
import org.opencv.core.Size
import org.opencv.imgproc.Imgproc
import java.util.Collections
import kotlin.math.roundToLong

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

    /**
     * 单次处理：输入已解码的 Bitmap，返回处理后的 Bitmap。
     * 不负责输入 Bitmap 的回收（由调用方持有），仅回收内部 Mat 与输出 Bitmap 之外的中间对象。
     */
    fun colorize(
        inputBitmap: Bitmap,
        modelPath: String,
        type: String,
        useNnapi: Boolean,
        intensity: Float,
        paletteA: Float? = null,
        paletteB: Float? = null,
        paletteSat: Float? = null,
    ): Bitmap {
        // Utils.bitmapToMat 要求 ARGB_8888；非该配置会产出异常/空 Mat（曾导致 resize 空源崩溃）
        val (working, needsRecycle) = if (inputBitmap.config == Bitmap.Config.ARGB_8888) {
            Pair(inputBitmap, false)
        } else {
            Pair(inputBitmap.copy(Bitmap.Config.ARGB_8888, false), true)
        }
        if (working.width <= 0 || working.height <= 0) {
            if (needsRecycle) working.recycle()
            throw IllegalArgumentException("图片尺寸无效: ${working.width}x${working.height}")
        }
        val session = modelManager.getSession(modelPath, useNnapi)
        val palette = if (paletteA != null && paletteB != null && paletteSat != null)
            CoverPalette(paletteA, paletteB, paletteSat) else null
        val out = when (type) {
            "ddcolor" -> colorizeDdcolor(working, session, intensity)
            "manga" -> colorizeManga(working, session, intensity, palette)
            "esrgan" -> colorizeEsrgan(working, session, modelPath, useNnapi, intensity)
            else -> colorizeDeoldify(working, session, intensity)
        }
        if (needsRecycle) working.recycle()
        return out
    }

    /** 封面提取的调色板：主体色相均值(a,b) 与平均饱和度，用于引导整页风格。 */
    data class CoverPalette(val a: Float, val b: Float, val sat: Float)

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
        imgNorm.release()
        val origL = Mat()
        Core.extractChannel(labFull, origL, 0)
        labFull.release()

        // img_resized side x side
        val imgResized = Mat()
        Imgproc.resize(imgNorm, imgResized, Size(side.toDouble(), side.toDouble()))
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
        // 暗部色度门控：k = smoothstep((L0-10)/20)，L0<=10 去色，L0>=30 全保留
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
        Core.multiply(aCh, kCh, aCh)
        Core.multiply(bCh, kCh, bCh)
        kCh.release(); w2.release(); origL.release()

        // 纸白判定：原图灰度 > 0.93 的像素
        val paperMask = Mat()
        val grayFPost = Mat()
        grayU8.convertTo(grayFPost, CvType.CV_32F, 1.0 / 255.0)
        Core.compare(grayFPost, Scalar(0.93), paperMask, Core.CMP_GT)
        grayFPost.release()
        val paperCount = Core.countNonZero(paperMask)
        if (paperCount > 100) {
            val meanA = Core.mean(aCh, paperMask)
            val meanB = Core.mean(bCh, paperMask)
            // aCh/bCh 是单通道 float Mat，单值 Scalar 合法
            Core.subtract(aCh, Scalar(meanA.`val`[0]), aCh)
            Core.subtract(bCh, Scalar(meanB.`val`[0]), bCh)
        }
        paperMask.release()
        // 拐点式彩度压缩：C<=POST_CHROMA_T 不动，C>t 才压到 lim（t=22, lim=40）
        kneeCompressChroma(aCh, bCh, POST_CHROMA_T, POST_CHROMA_LIMIT)

        // ---- 封面轻引导（可选）----
        // 只做「轻微」调整：权重 0.15（原 0.35 太重），饱和度系数限制在 0.92~1.08。
        // 黑/白封面在 Dart 侧已判为无效（不传 palette），此时完全由模型自己判断颜色。
        if (palette != null) {
            val aMean = Core.mean(aCh).`val`[0]
            val bMean = Core.mean(bCh).`val`[0]
            val da = palette.a - aMean
            val db = palette.b - bMean
            val pull = 0.15
            Core.add(aCh, Scalar((da * pull).toDouble(), 0.0), aCh)
            Core.add(bCh, Scalar((db * pull).toDouble(), 0.0), bCh)
            val satFactor = (palette.sat / 24.0).coerceIn(0.92, 1.08).toFloat()
            Core.multiply(aCh, Scalar(satFactor.toDouble()), aCh)
            Core.multiply(bCh, Scalar(satFactor.toDouble()), bCh)
        }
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

    /// 丢弃已缓存的 ONNX 会话（仅关闭 session，不释放 env）。
    /// 模型切换/导入/删除后调用，使下次推理按当前路径重新加载。
    fun resetSession() {
        modelManager.close()
    }

    /**
     * 探测外部 .onnx 应使用的推理类型：读取输入/输出张量签名。
     *  - 输入通道 5 → "manga"（漫画模型 [1,5,H,W]）
     *  - 输入通道 3 且输出通道 2 → "ddcolor"（Lab ab 预测）
     *  - 输入通道 3 且输出通道 3 → "deoldify"（BGR 完整图）
     *  - 其他（含 1 通道）→ null（调用方回退当前变体类型）
     */
    fun probeModelType(modelPath: String): String? {
        val session = modelManager.getSession(modelPath, false)
        val inName = session.inputNames.iterator().next()
        val inInfo = session.inputInfo[inName]?.info as? ai.onnxruntime.TensorInfo
        val inShape = inInfo?.shape
        val inChannels =
            if (inShape != null && inShape.size == 4) inShape[1].toInt() else 0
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
