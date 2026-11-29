package com.openminis.app.security

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import java.security.MessageDigest

/**
 * L1 签名自校验：当前 APK 签名证书 SHA-256 必须命中构建期注入的白名单，
 * 否则进程自杀。防重打包/自签分发。
 *
 * 白名单由 gradle 注入 BuildConfig.SIGNATURE_SHA256（逗号分隔多条指纹）。
 * 未注入（本地开发）时放行，不影响日常构建。
 */
object SignatureGuard {

    @JvmStatic
    fun verify(context: Context) {
        val expected = try {
            val bc = Class.forName("com.openminis.app.BuildConfig")
            bc.getField("SIGNATURE_SHA256").get(null) as? String
        } catch (_: Throwable) { null } ?: return

        val allow = expected.split(',').map { it.trim().lowercase() }.filter { it.isNotEmpty() }
        if (allow.isEmpty()) return

        val actual = currentSignatureSha256(context)
        if (actual == null || actual.lowercase() !in allow) {
            android.os.Process.killProcess(android.os.Process.myPid())
            kotlin.system.exitProcess(0)
        }
    }

    private fun currentSignatureSha256(context: Context): String? = try {
        val pm = context.packageManager
        val pkg = context.packageName
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val info = pm.getPackageInfo(pkg, PackageManager.GET_SIGNING_CERTIFICATES)
            val sc = info.signingInfo ?: return null
            val certs: Array<android.content.pm.Signature> =
                if (sc.hasMultipleSigners()) sc.apkContentsSigners
                else sc.signingCertificateHistory
            certs.firstOrNull()?.let { sha256(it.toByteArray()) }
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(pkg, PackageManager.GET_SIGNATURES)
                .signatures?.firstOrNull()?.let { sha256(it.toByteArray()) }
        }
    } catch (_: Throwable) { null }

    private fun sha256(b: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }
}
