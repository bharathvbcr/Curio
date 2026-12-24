package com.example.interop

import android.content.pm.PackageManager
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowApplicationPackageManager
import java.security.MessageDigest

/**
 * Robolectric 4.16.1's [ShadowApplicationPackageManager] does not shadow
 * [PackageManager.hasSigningCertificate], so calls fall through to a null IPackageManager stub
 * returning false. This test-only shadow evaluates SHA-256 certificate digests against the
 * installed [android.content.pm.PackageInfo]'s signing certificates so tests can exercise both the
 * reject and accept paths of [ChronosFlowBridge]'s signing-certificate pinning.
 */
@Implements(className = "android.app.ApplicationPackageManager")
class ShadowSigningCertificatePackageManager : ShadowApplicationPackageManager() {
    @Implementation
    protected fun hasSigningCertificate(
        packageName: String,
        certificate: ByteArray,
        type: Int,
    ): Boolean {
        val pkgInfo = try {
            getPackageInfo(packageName, PackageManager.GET_SIGNING_CERTIFICATES)
        } catch (_: PackageManager.NameNotFoundException) {
            return false
        } ?: return false
        @Suppress("DEPRECATION")
        val signers = pkgInfo.signingInfo?.apkContentsSigners?.takeIf { it.isNotEmpty() }
            ?: pkgInfo.signatures
            ?: return false
        val md = MessageDigest.getInstance("SHA-256")
        return when (type) {
            PackageManager.CERT_INPUT_SHA256 -> signers.any { sig ->
                MessageDigest.isEqual(md.digest(sig.toByteArray()), certificate)
            }
            PackageManager.CERT_INPUT_RAW_X509 -> signers.any { sig ->
                MessageDigest.isEqual(sig.toByteArray(), certificate)
            }
            else -> false
        }
    }
}
