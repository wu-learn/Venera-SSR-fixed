package com.github.kiastr.venera_ssr.colorize

import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession

/**
 * 管理 ONNX Runtime 推理会话（session）生命周期。
 * 同一模型路径 + 同一执行后端（NNAPI / XNNPACK / CPU）只加载一次并缓存复用。
 *
 * 优化：
 *  - 在 Android ARM64 上优先尝试启用 onnxruntime-android 1.25.1 内置的 XNNPACK EP，
 *    对 FastViT / ConvNeXt 等标准 FP32 Conv+MatMul 网络可再提速 30%~80%，且不会像 NNAPI
 *    那样出现驱动偏色问题；如果当前模型或设备不支持 XNNPACK，自动无感回退纯 CPU EP。
 */
class ModelManager(private val env: OrtEnvironment) {

    private var currentPath: String? = null
    private val sessions = HashMap<String, OrtSession>()

    private fun backendKey(useNnapi: Boolean, useXnnpack: Boolean): String = when {
        useNnapi -> "nnapi"
        useXnnpack -> "xnnpack"
        else -> "cpu"
    }

    @Synchronized
    fun getSession(
        modelPath: String,
        useNnapi: Boolean,
        preferXnnpack: Boolean = true,
    ): OrtSession {
        if (currentPath != modelPath) {
            releaseAll()
            currentPath = modelPath
        }

        val useXnn = !useNnapi && preferXnnpack
        val k = backendKey(useNnapi, useXnn)
        sessions[k]?.let { return it }

        if (useXnn) {
            try {
                val opts = OrtSession.SessionOptions()
                try {
                    opts.setIntraOpNumThreads(4)
                    opts.setInterOpNumThreads(1)
                    opts.setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)
                    // 使用 XNNPACK 自带线程池时关闭 MLAS 忙等自旋，降低功耗与线程争抢
                    opts.addConfigEntry("session.intra_op.allow_spinning", "0")
                } catch (_: Throwable) {
                }
                opts.addXnnpack(mapOf("intra_op_num_threads" to "4"))
                opts.addCPU(true)
                val s = env.createSession(modelPath, opts)
                sessions[k] = s
                return s
            } catch (_: Throwable) {
                // XNNPACK 不兼容该模型或设备，自动回退纯 CPU EP
            }
        }

        val opts = OrtSession.SessionOptions()
        try {
            opts.setIntraOpNumThreads(4)
            opts.setInterOpNumThreads(1)
            opts.setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)
        } catch (_: Throwable) {
        }
        if (useNnapi) {
            try {
                opts.addNnapi()
            } catch (_: Exception) {
                opts.addCPU(true)
            }
        } else {
            opts.addCPU(true)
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
