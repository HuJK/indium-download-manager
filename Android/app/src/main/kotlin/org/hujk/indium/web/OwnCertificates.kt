package org.hujk.indium.web

import android.net.http.X509TrustManagerExtensions
import java.io.ByteArrayInputStream
import java.net.Socket
import java.security.KeyStore
import java.security.Provider
import java.security.Security
import java.security.cert.CertificateExpiredException
import java.security.cert.CertificateFactory
import java.security.cert.CertificateNotYetValidException
import java.security.cert.X509Certificate
import javax.net.ssl.*

/**
 * Whom the web views trust: the system's authorities, and the certificates of the app's own local proxy. A web view asks the
 * process's trust manager about every connection, those of frames, sockets and service workers, too, so this is where it is
 * said, and not in `onReceivedSslError`, which service workers never get to.
 *
 * The proxy's key is made at every start and never leaves the process; nobody else can use a certificate that carries it.
 */
object OwnCertificates {
    /** The key the proxy's certificates carry (SubjectPublicKeyInfo). */
    @Volatile var key: ByteArray? = null

    /** Once, before the first web view. */
    fun install() {
        Security.insertProviderAt(object : Provider("Indium", 1.0, "") { init { put("TrustManagerFactory.Indium", Factory::class.java.name) } }, 1)
        Security.setProperty("ssl.TrustManagerFactory.algorithm", "Indium")
    }

    private fun system(): X509ExtendedTrustManager = TrustManagerFactory.getInstance("PKIX").run {
        init(null as KeyStore?)
        trustManagers.first { it is X509TrustManager } as X509ExtendedTrustManager
    }

    private val judge by lazy { X509TrustManagerExtensions(system()) }

    /** Why the device does not trust a server (its own certificate first, DER); null: it does. */
    fun distrust(chain: List<ByteArray>, host: String): String? {
        val factory = CertificateFactory.getInstance("X.509")
        val certificates = try { chain.map { factory.generateCertificate(ByteArrayInputStream(it)) as X509Certificate } } catch (_: Exception) { return "untrusted" }
        val leaf = certificates.firstOrNull() ?: return "untrusted"
        try { leaf.checkValidity() } catch (_: CertificateExpiredException) { return "expired" } catch (_: CertificateNotYetValidException) { return "notYetValid" }
        try { judge.checkServerTrusted(certificates.toTypedArray(), if (leaf.publicKey.algorithm == "EC") "ECDHE_ECDSA" else "ECDHE_RSA", host) } catch (e: Exception) {
            return if (generateSequence<Throwable>(e) { it.cause }.any { it is java.security.cert.CertPathValidatorException && it.reason == java.security.cert.CertPathValidatorException.BasicReason.REVOKED }) "revoked" else "untrusted"
        }
        return if (HttpsURLConnection.getDefaultHostnameVerifier().verify(host, Session(certificates))) null else "wrongHost"
    }

    class Factory : TrustManagerFactorySpi() {
        private val factory = TrustManagerFactory.getInstance("PKIX")
        override fun engineInit(store: KeyStore?) = factory.init(store)
        override fun engineInit(spec: ManagerFactoryParameters?) = factory.init(spec)
        override fun engineGetTrustManagers(): Array<TrustManager> = factory.trustManagers.map { if (it is X509ExtendedTrustManager) Manager(it) else it }.toTypedArray()
    }

    class Manager(private val system: X509ExtendedTrustManager) : X509ExtendedTrustManager() {
        private val more = X509TrustManagerExtensions(system)
        private fun isOwn(chain: Array<X509Certificate>) = key != null && chain.isNotEmpty() && chain[0].publicKey.encoded.contentEquals(key)

        // Android looks for these three by name.
        @Suppress("unused") fun checkServerTrusted(chain: Array<X509Certificate>, type: String, host: String): List<X509Certificate> = if (isOwn(chain)) chain.toList() else more.checkServerTrusted(chain, type, host)
        @Suppress("unused") fun isUserAddedCertificate(certificate: X509Certificate) = more.isUserAddedCertificate(certificate)
        @Suppress("unused") fun isSameTrustConfiguration(a: String, b: String) = more.isSameTrustConfiguration(a, b)

        override fun checkServerTrusted(chain: Array<X509Certificate>, type: String) { if (!isOwn(chain)) system.checkServerTrusted(chain, type) }
        override fun checkServerTrusted(chain: Array<X509Certificate>, type: String, socket: Socket?) { if (!isOwn(chain)) system.checkServerTrusted(chain, type, socket) }
        override fun checkServerTrusted(chain: Array<X509Certificate>, type: String, engine: SSLEngine?) { if (!isOwn(chain)) system.checkServerTrusted(chain, type, engine) }
        override fun checkClientTrusted(chain: Array<X509Certificate>, type: String) = system.checkClientTrusted(chain, type)
        override fun checkClientTrusted(chain: Array<X509Certificate>, type: String, socket: Socket?) = system.checkClientTrusted(chain, type, socket)
        override fun checkClientTrusted(chain: Array<X509Certificate>, type: String, engine: SSLEngine?) = system.checkClientTrusted(chain, type, engine)
        override fun getAcceptedIssuers(): Array<X509Certificate> = system.acceptedIssuers
    }

    /** As much of a session as the check of a name looks at. */
    private class Session(private val chain: List<X509Certificate>) : SSLSession {
        override fun getPeerCertificates() = chain.toTypedArray<java.security.cert.Certificate>()
        override fun getId() = ByteArray(0)
        override fun getSessionContext() = null
        override fun getCreationTime() = 0L
        override fun getLastAccessedTime() = 0L
        override fun invalidate() {}
        override fun isValid() = true
        override fun putValue(name: String?, value: Any?) {}
        override fun getValue(name: String?) = null
        override fun removeValue(name: String?) {}
        override fun getValueNames() = emptyArray<String>()
        override fun getLocalCertificates() = null
        @Deprecated("") override fun getPeerCertificateChain() = throw UnsupportedOperationException()
        override fun getPeerPrincipal() = chain[0].subjectX500Principal
        override fun getLocalPrincipal() = null
        override fun getCipherSuite() = ""
        override fun getProtocol() = ""
        override fun getPeerHost() = null
        override fun getPeerPort() = 0
        override fun getPacketBufferSize() = 0
        override fun getApplicationBufferSize() = 0
    }
}
