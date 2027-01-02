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

    /** 辅助语义编码器槽位（如 SAM 2.1 29MB INT8）：与主生成器共存不互踢，并在 close() 时一并释放 */
    private var auxPath: String? = null
    private var auxSession: OrtSession? = null

    private fun backendKey(useNnapi: Boolean) = if (useNnapi) "nnapi" else "cpu"

    private fun createCpuOptions(): OrtSession.SessionOptions {
        val opts = OrtSession.SessionOptions()
        try {
            val cores = Runtime.getRuntime().availableProcessors()
            val threads = minOf(4, maxOf(2, cores / 2))
            opts.setIntraOpNumThreads(threads)
            opts.setInterOpNumThreads(1)
            opts.setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)
            // 关闭 memory pattern 与 BFCArena 囤积：每次推理后立刻归还中间张量内存给系统分配器，
            // 实测 SAM 2.1 INT8 + MLC-v6 双模型合计 RSS 仅 ~342MB（开启 arena 会飙至 1.12GB！）
            opts.setMemoryPatternOptimization(false)
            opts.addConfigEntry("session.intra_op.allow_spinning", "0")
            opts.addConfigEntry("session.set_denormal_as_zero", "1")
        } catch (_: Throwable) {
        }
        return opts
    }

    @Synchronized
    fun getSession(
        modelPath: String,
        useNnapi: Boolean,
        preferXnnpack: Boolean = false,
    ): OrtSession {
        if (currentPath != modelPath) {
            releaseMain()
            currentPath = modelPath
        }

        val k = backendKey(useNnapi)
        sessions[k]?.let { return it }

        val opts = createCpuOptions()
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

    /** 获取或懒加载辅助语义编码器（SAM 2.1），与主模型隔离缓存、避免逐页重载抖动。 */
    @Synchronized
    fun getAuxSession(modelPath: String): OrtSession {
        if (auxPath == modelPath) {
            auxSession?.let { return it }
        }
        releaseAux()
        val opts = createCpuOptions()
        opts.addCPU(false)
        val s = env.createSession(modelPath, opts)
        auxPath = modelPath
        auxSession = s
        return s
    }

    private fun releaseMain() {
        for (s in sessions.values) {
            try {
                s.close()
            } catch (_: Exception) {
            }
        }
        sessions.clear()
    }

    @Synchronized
    fun releaseAux() {
        try {
            auxSession?.close()
        } catch (_: Exception) {
        }
        auxSession = null
        auxPath = null
    }

    @Synchronized
    fun close() {
        releaseMain()
        releaseAux()
        currentPath = null
    }
}
