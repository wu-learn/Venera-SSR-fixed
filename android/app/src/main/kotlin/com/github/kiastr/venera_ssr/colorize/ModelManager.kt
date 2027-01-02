package com.github.kiastr.venera_ssr.colorize

import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession

/**
 * 管理 ONNX Runtime 推理会话（session）生命周期。
 *
 * 稳定性加固（修复多图加载卡死/闪退）：
 *  1) 明确关闭 MemoryPatternOptimization：避免动态/多桶尺寸下 ORT Arena 反复累积独立内存块导致 OOM；
 *  2) 手机端默认走纯 CPU EP（ORT 1.25.1 MLAS ARM64），避免 XNNPACK 线程池争抢与工作区内存泄漏；
 *  3) 同一时刻仅常驻一个模型会话，切换模型立即释放旧会话内存。
 */
class ModelManager(private val env: OrtEnvironment) {

    private var currentPath: String? = null
    private val sessions = HashMap<String, OrtSession>()

    private fun backendKey(useNnapi: Boolean) = if (useNnapi) "nnapi" else "cpu"

    @Synchronized
    fun getSession(
        modelPath: String,
        useNnapi: Boolean,
        preferXnnpack: Boolean = false,
    ): OrtSession {
        if (currentPath != modelPath) {
            releaseAll()
            currentPath = modelPath
        }

        val k = backendKey(useNnapi)
        sessions[k]?.let { return it }

        val opts = OrtSession.SessionOptions()
        try {
            val cores = Runtime.getRuntime().availableProcessors()
            val threads = minOf(4, maxOf(2, cores / 2))
            opts.setIntraOpNumThreads(threads)
            opts.setInterOpNumThreads(1)
            opts.setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)
            // 关闭 memory pattern 与 BFCArena 囤积：每次推理后立刻归还中间张量内存给系统分配器，
            // 彻底根治连续翻几十页后原生 RSS 只涨不降触发 Android LMKD 卡退！
            opts.setMemoryPatternOptimization(false)
            opts.addConfigEntry("session.intra_op.allow_spinning", "0")
            opts.addConfigEntry("session.set_denormal_as_zero", "1")
        } catch (_: Throwable) {
        }
        if (useNnapi) {
            try {
                opts.addNnapi()
            } catch (_: Exception) {
                opts.addCPU(false)
            }
        } else {
            opts.addCPU(false)
        }
        val s = env.createSession(modelPath, opts)
        sessions[k] = s
        return s
    }

    private fun releaseAll() {
        for (s in sessions.values) {
            try {
                s.close()
            } catch (_: Exception) {
            }
        }
        sessions.clear()
    }

    @Synchronized
    fun close() {
        releaseAll()
        currentPath = null
    }
}
