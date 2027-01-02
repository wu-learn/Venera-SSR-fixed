package com.github.kiastr.venera_ssr.colorize

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.opencv.android.OpenCVLoader
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.PriorityBlockingQueue
import java.util.concurrent.atomic.AtomicLong

/**
 * MethodChannel 桥接：Dart 侧通过 'colorize' 方法调用原生计算核心。
 *
 * 升级点：
 *  1) 优先级单线程推理队列：当前可见页 / 实时调色预览（priority=0，后进先出 LIFO 插队）
 *     永远优先于后台预上色任务（priority=1，先进先出 FIFO），快速翻页绝不卡死在旧页上；
 *  2) 原图已是彩页时直接零损原样返回原字节，不破坏官彩页与彩漫；
 *  3) 透传三阶封面画风 DNA、肤色三阶色卡、正片叠底、暗部变浅、饱和度/色温等全套调色参数。
 */
class ColorizePlugin : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "com.github.kiastr.venera_ssr/colorize"

        fun registerWith(context: Context, messenger: BinaryMessenger) {
            val channel = MethodChannel(messenger, CHANNEL)
            channel.setMethodCallHandler(ColorizePlugin(context))
        }
    }

    private class PrioritizedTask(
        val priority: Int, // 0 = 高优（当前屏/实时调色），1 = 低优（后台预上色）
        val seq: Long,
        val action: () -> Unit,
    ) : Comparable<PrioritizedTask> {
        override fun compareTo(other: PrioritizedTask): Int {
            if (priority != other.priority) return priority.compareTo(other.priority)
            // 高优任务用 LIFO（最新翻到的页最先算）；低优预加载用 FIFO（按页码顺序算）
            return if (priority == 0) other.seq.compareTo(seq) else seq.compareTo(other.seq)
        }
    }

    private val context: Context
    private val engine = ColorizeEngine()
    private val taskSeq = AtomicLong(0)
    private val taskQueue = PriorityBlockingQueue<PrioritizedTask>()
    private val workerThread = Thread({
        while (!Thread.currentThread().isInterrupted) {
            try {
                val task = taskQueue.take()
                task.action()
            } catch (_: InterruptedException) {
                break
            } catch (_: Throwable) {
            }
        }
    }, "venera-colorize-worker").apply {
        isDaemon = true
        start()
    }
    private val inferenceLock = Any()

    constructor(context: Context) {
        this.context = context
    }

    private fun submitTask(priority: Int, action: () -> Unit) {
        taskQueue.put(PrioritizedTask(priority, taskSeq.incrementAndGet(), action))
    }

    @Volatile
    private var openCvReady = false

    private fun ensureOpenCv() {
        if (!openCvReady) {
            synchronized(this) {
                if (!openCvReady) {
                    openCvReady = OpenCVLoader.initDebug()
                }
            }
        }
    }

    private fun asFloatArray(raw: Any?): FloatArray? {
        if (raw == null) return null
        return when (raw) {
            is FloatArray -> raw
            is DoubleArray -> FloatArray(raw.size) { raw[it].toFloat() }
            is List<*> -> {
                val out = FloatArray(raw.size)
                for (i in raw.indices) {
                    val v = raw[i] as? Number ?: return null
                    out[i] = v.toFloat()
                }
                out
            }
            else -> null
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "resetSession") {
            engine.resetSession()
            result.success(null)
            return
        }
        if (call.method == "clearRawCache") {
            engine.clearRawCache()
            result.success(null)
            return
        }
        if (call.method == "copyUri") {
            val uri = call.argument<String>("uri")
            val destPath = call.argument<String>("destPath")
            if (uri == null || destPath == null) {
                result.error("BAD_ARGS", "uri / destPath required", null)
                return
            }
            submitTask(0) {
                try {
                    val resolver = context.contentResolver
                    val srcUri = Uri.parse(uri)
                    val input = resolver.openInputStream(srcUri)
                    if (input == null) {
                        result.error("COPY_FAILED", "Cannot open input stream for $uri", null)
                        return@submitTask
                    }
                    var total = 0L
                    input.use {
                        val outFile = File(destPath)
                        outFile.parentFile?.mkdirs()
                        FileOutputStream(outFile).use { output ->
                            val buffer = ByteArray(64 * 1024)
                            var read: Int
                            while (input.read(buffer).also { read = it } != -1) {
                                output.write(buffer, 0, read)
                                total += read.toLong()
                            }
                            output.flush()
                        }
                    }
                    result.success(total)
                } catch (e: Throwable) {
                    result.error("COPY_FAILED", e.message ?: "unknown error", null)
                }
            }
            return
        }
        if (call.method == "probeModel") {
            val modelPath = call.argument<String>("modelPath")
            if (modelPath == null) {
                result.error("BAD_ARGS", "modelPath required", null)
                return
            }
            submitTask(0) {
                try {
                    val type = engine.probeModelType(modelPath)
                    result.success(type)
                } catch (e: Throwable) {
                    result.error("PROBE_FAILED", e.message ?: "unknown error", null)
                }
            }
            return
        }
        if (call.method != "colorize") {
            result.notImplemented()
            return
        }
        val imageBytes = call.argument<ByteArray>("imageBytes")
        val modelPath = call.argument<String>("modelPath")
        val type = call.argument<String>("type") ?: "mlc_v6"
        val useNnapi = call.argument<Boolean>("useNnapi") ?: false
        val intensity = call.argument<Double>("intensity")?.toFloat() ?: 1.0f
        val paletteA = call.argument<Double>("paletteA")?.toFloat()
        val paletteB = call.argument<Double>("paletteB")?.toFloat()
        val paletteSat = call.argument<Double>("paletteSat")?.toFloat()

        // v8 升级参数
        val longSide = call.argument<Int>("longSide") ?: 512
        val saturation = call.argument<Double>("saturation")?.toFloat() ?: 0.94f
        val warmth = call.argument<Double>("warmth")?.toFloat() ?: 0.0f
        val toneLift = call.argument<Double>("toneLift")?.toFloat() ?: 0.15f
        val inkMultiply = call.argument<Double>("inkMultiply")?.toFloat() ?: 0.90f
        val styleStrength = call.argument<Double>("styleStrength")?.toFloat() ?: 0.75f
        val coverStyle = asFloatArray(call.argument<Any>("coverStyle"))
        val skinCard = asFloatArray(call.argument<Any>("skinCard"))
        val skipIfColored = call.argument<Boolean>("skipIfColored") ?: true
        val pageKey = call.argument<String>("pageKey")
        val priority = call.argument<Int>("priority") ?: 0

        if (imageBytes == null || modelPath == null) {
            result.error("BAD_ARGS", "imageBytes / modelPath 不能为空", null)
            return
        }

        val params = ColorizeEngine.ColorizeParams(
            intensity = intensity,
            longSide = longSide,
            saturation = saturation,
            warmth = warmth,
            toneLift = toneLift,
            inkMultiply = inkMultiply,
            styleStrength = styleStrength,
            coverStyle = coverStyle,
            skinCard = skinCard,
            palette = if (paletteA != null && paletteB != null && paletteSat != null)
                ColorizeEngine.CoverPalette(paletteA, paletteB, paletteSat) else null,
            pageKey = pageKey,
        )

        submitTask(priority) {
            try {
                ensureOpenCv()
                if (!openCvReady) {
                    result.error("OPENCV_FAILED", "OpenCV native libs failed to load", null)
                    return@submitTask
                }
                val inputBitmap = BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size)
                    ?: run {
                        result.error("DECODE_FAILED", "无法解码输入图片", null)
                        return@submitTask
                    }
                // 自动跳过官方彩页/全彩漫（阈值 12% 彩色像素，避免被 2% 彩色汉化组水印误触发）
                if (skipIfColored && type != "esrgan" && engine.isAlreadyColored(inputBitmap)) {
                    inputBitmap.recycle()
                    result.success(imageBytes)
                    return@submitTask
                }
                val outBitmap = synchronized(inferenceLock) {
                    engine.colorize(
                        inputBitmap, modelPath, type, useNnapi, params,
                    )
                }
                val baos = ByteArrayOutputStream()
                outBitmap.compress(Bitmap.CompressFormat.JPEG, 94, baos)
                inputBitmap.recycle()
                outBitmap.recycle()
                result.success(baos.toByteArray())
            } catch (e: Throwable) {
                result.error("COLORIZE_FAILED", e.message ?: "unknown error", null)
            }
        }
    }
}
