package com.github.kiastr.venera_ssr.colorize

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.opencv.android.OpenCVLoader
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.PriorityBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * MethodChannel 桥接：Dart 侧通过 'colorize' 方法调用原生计算核心。
 *
 * 防卡死/防 OOM 加固：
 *  1) 有界优先级队列（最多排队 3 个推理任务）：快速滑动加载大量图片时自动淘汰最老的过时任务，
 *     立刻回调 result.success(null) 并释放 imageBytes，杜绝内存堆爆；
 *  2) 解码前先测原图尺寸（inJustDecodeBounds），超过 ~350 万像素的超大图按 inSampleSize 降采样，
 *     避免单张 4K 扫图或超长韩漫直接吃掉 150MB+ Bitmap 内存；
 *  3) 所有 Bitmap 严格在 finally 中回收，异常或 OOM 均安全返回而不崩进程。
 */
class ColorizePlugin : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "com.github.kiastr.venera_ssr/colorize"
        private const val MAX_QUEUED_COLORIZE_TASKS = 6
        private const val MAX_DECODE_PIXELS = 2_400_000L

        @Volatile
        private var activeInstance: ColorizePlugin? = null

        fun registerWith(context: Context, messenger: BinaryMessenger) {
            val plugin = ColorizePlugin(context.applicationContext)
            activeInstance = plugin
            val channel = MethodChannel(messenger, CHANNEL)
            channel.setMethodCallHandler(plugin)
        }

        /** 响应系统内存吃紧 / 退后台回调，主动释放缓存与空闲会话避免被系统 LMKD 强杀 */
        fun onTrimMemory(level: Int) {
            activeInstance?.handleTrimMemory(level)
        }
    }

    private class PrioritizedTask(
        val priority: Int, // 0 = 高优（当前屏/实时调色），1 = 低优（后台预上色），-1 = 控制指令
        val pageIndex: Int, // 1-based 页码，同优先级按页码升序（1→2→3→4），绝不跳页插队
        val seq: Long,
        val isColorize: Boolean,
        val onDrop: (() -> Unit)? = null,
        val action: () -> Unit,
    ) : Comparable<PrioritizedTask> {
        val handled = AtomicBoolean(false)
        override fun compareTo(other: PrioritizedTask): Int {
            if (priority != other.priority) return priority.compareTo(other.priority)
            if (pageIndex > 0 && other.pageIndex > 0 && pageIndex != other.pageIndex) {
                return pageIndex.compareTo(other.pageIndex)
            }
            return seq.compareTo(other.seq)
        }
    }

    private val context: Context
    private val mainHandler = Handler(Looper.getMainLooper())
    private val engine = ColorizeEngine()

    private fun replySuccess(result: MethodChannel.Result, data: Any?) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            result.success(data)
        } else {
            mainHandler.post { result.success(data) }
        }
    }

    private fun replyError(result: MethodChannel.Result, code: String, msg: String?) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            result.error(code, msg, null)
        } else {
            mainHandler.post { result.error(code, msg, null) }
        }
    }
    private val taskSeq = AtomicLong(0)
    private val queueLock = Any()
    private val taskQueue = PriorityBlockingQueue<PrioritizedTask>()
    private val workerThread = Thread({
        while (!Thread.currentThread().isInterrupted) {
            try {
                val task = taskQueue.take()
                if (task.handled.compareAndSet(false, true)) {
                    task.action()
                }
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

    private fun handleTrimMemory(level: Int) {
        // 轻度吃紧（RUNNING_LOW=10 / UI_HIDDEN=20）：清低分预测缓存
        engine.clearRawCache()
        // 中重度吃紧（RUNNING_CRITICAL=15 / BACKGROUND=40+ / onLowMemory=80）：
        // 排空未执行的低优预加载并在空闲时释放 ONNX 会话，保命防卡退，下一页按需自动重建
        if (level == 15 || level >= 40) {
            val dropped = ArrayList<PrioritizedTask>()
            synchronized(queueLock) {
                val iter = taskQueue.iterator()
                while (iter.hasNext()) {
                    val t = iter.next()
                    if (t.isColorize && t.priority > 0 && t.handled.compareAndSet(false, true)) {
                        iter.remove()
                        dropped.add(t)
                    }
                }
            }
            for (d in dropped) {
                try { d.onDrop?.invoke() } catch (_: Throwable) {}
            }
            submitTask(-1) {
                synchronized(inferenceLock) {
                    engine.resetSession()
                }
            }
        }
    }

    private fun submitTask(
        priority: Int,
        pageIndex: Int = 0,
        isColorize: Boolean = false,
        onDrop: (() -> Unit)? = null,
        action: () -> Unit,
    ) {
        val dropped = ArrayList<PrioritizedTask>()
        synchronized(queueLock) {
            if (isColorize) {
                val pending = taskQueue.filter { it.isColorize && !it.handled.get() }
                if (pending.size >= MAX_QUEUED_COLORIZE_TASKS) {
                    // 优先淘汰低优预加载任务，其次淘汰页码最靠后的任务，保证当前阅读页永不被挤掉
                    val victim = pending
                        .filter { it.priority > 0 }
                        .maxByOrNull { it.pageIndex }
                        ?: if (priority == 0) pending.maxByOrNull { it.pageIndex } else null
                    if (victim != null && taskQueue.remove(victim) && victim.handled.compareAndSet(false, true)) {
                        dropped.add(victim)
                    } else if (priority > 0) {
                        // 队列已满且当前是低优预加载，直接丢弃本次预加载
                        onDrop?.invoke()
                        return
                    }
                }
            }
            taskQueue.put(PrioritizedTask(priority, pageIndex, taskSeq.incrementAndGet(), isColorize, onDrop, action))
        }
        for (d in dropped) {
            try {
                d.onDrop?.invoke()
            } catch (_: Throwable) {
            }
        }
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

    /** 探测图片尺寸并在总像素超过 350 万时使用 2 的幂次降采样解码，防止超大扫图 OOM。 */
    private fun decodeBoundedBitmap(imageBytes: ByteArray): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size, bounds)
        val w = bounds.outWidth
        val h = bounds.outHeight
        if (w <= 0 || h <= 0) {
            return BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size)
        }
        var sample = 1
        var pixels = w.toLong() * h.toLong()
        while (pixels > MAX_DECODE_PIXELS && sample < 8) {
            sample *= 2
            pixels = (w / sample).toLong() * (h / sample).toLong()
        }
        val opts = BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        return try {
            BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size, opts)
        } catch (_: OutOfMemoryError) {
            System.gc()
            opts.inSampleSize = sample * 2
            BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size, opts)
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
            // 丢弃队列中尚未开始的旧模型上色任务，立即释放内存
            val dropped = ArrayList<PrioritizedTask>()
            synchronized(queueLock) {
                val iter = taskQueue.iterator()
                while (iter.hasNext()) {
                    val t = iter.next()
                    if (t.isColorize && t.handled.compareAndSet(false, true)) {
                        iter.remove()
                        dropped.add(t)
                    }
                }
            }
            for (d in dropped) {
                try {
                    d.onDrop?.invoke()
                } catch (_: Throwable) {
                }
            }
            submitTask(-1) {
                synchronized(inferenceLock) {
                    engine.resetSession()
                }
                replySuccess(result, null)
            }
            return
        }
        if (call.method == "clearRawCache") {
            engine.clearRawCache()
            replySuccess(result, null)
            return
        }
        if (call.method == "copyUri") {
            val uri = call.argument<String>("uri")
            val destPath = call.argument<String>("destPath")
            if (uri == null || destPath == null) {
                replyError(result, "BAD_ARGS", "uri / destPath required")
                return
            }
            submitTask(-1) {
                try {
                    val resolver = context.contentResolver
                    val srcUri = Uri.parse(uri)
                    val input = resolver.openInputStream(srcUri)
                    if (input == null) {
                        replyError(result, "COPY_FAILED", "Cannot open input stream for $uri")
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
                    replySuccess(result, total)
                } catch (e: Throwable) {
                    replyError(result, "COPY_FAILED", e.message ?: "unknown error")
                }
            }
            return
        }
        if (call.method == "probeModel") {
            val modelPath = call.argument<String>("modelPath")
            if (modelPath == null) {
                replyError(result, "BAD_ARGS", "modelPath required")
                return
            }
            submitTask(-1) {
                try {
                    val type = synchronized(inferenceLock) { engine.probeModelType(modelPath) }
                    replySuccess(result, type)
                } catch (e: Throwable) {
                    replyError(result, "PROBE_FAILED", e.message ?: "unknown error")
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
        val samModelPath = call.argument<String>("samModelPath")
        val priority = call.argument<Int>("priority") ?: 0
        val pageIndex = call.argument<Int>("pageIndex") ?: 0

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
            samModelPath = samModelPath,
        )

        submitTask(
            priority = priority,
            pageIndex = pageIndex,
            isColorize = true,
            onDrop = { replySuccess(result, null) },
        ) {
            var inputBitmap: Bitmap? = null
            var outBitmap: Bitmap? = null
            try {
                ensureOpenCv()
                if (!openCvReady) {
                    replyError(result, "OPENCV_FAILED", "OpenCV native libs failed to load")
                    return@submitTask
                }
                inputBitmap = decodeBoundedBitmap(imageBytes)
                if (inputBitmap == null) {
                    replyError(result, "DECODE_FAILED", "无法解码输入图片")
                    return@submitTask
                }
                if (skipIfColored && type != "esrgan" && engine.isAlreadyColored(inputBitmap)) {
                    replySuccess(result, imageBytes)
                    return@submitTask
                }
                outBitmap = synchronized(inferenceLock) {
                    engine.colorize(
                        inputBitmap, modelPath, type, useNnapi, params,
                    )
                }
                val baos = ByteArrayOutputStream()
                outBitmap.compress(Bitmap.CompressFormat.JPEG, 92, baos)
                replySuccess(result, baos.toByteArray())
            } catch (oom: OutOfMemoryError) {
                // 捕获 OOM 绝不崩进程：立刻释放缓存与 ORT 会话、提示 GC 并安全返回 null，由 Dart 侧稍后自动补色
                try { inputBitmap?.recycle() } catch (_: Throwable) {}
                try { outBitmap?.recycle() } catch (_: Throwable) {}
                inputBitmap = null; outBitmap = null
                try {
                    synchronized(inferenceLock) { engine.resetSession() }
                } catch (_: Throwable) {}
                System.gc()
                replySuccess(result, null)
            } catch (e: Throwable) {
                replyError(result, "COLORIZE_FAILED", e.message ?: "unknown error")
            } finally {
                try { inputBitmap?.recycle() } catch (_: Throwable) {}
                try { outBitmap?.recycle() } catch (_: Throwable) {}
            }
        }
    }
}
