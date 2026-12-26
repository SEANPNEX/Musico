package com.musico.cloud

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.BufferedReader
import java.io.IOException
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlin.coroutines.resumeWithException

@Serializable
data class GoogleDriveOAuthRecord(
    val clientId: String = "",
    val clientSecret: String = "",
    val accessToken: String = "",
    val refreshToken: String = "",
    val expiresAtEpochMs: Long = 0L,
    val accountEmail: String? = null,
)

data class GoogleDrivePkcePair(
    val codeVerifier: String,
    val codeChallenge: String,
)

data class GoogleDriveOAuthCallback(
    val code: String?,
    val state: String?,
    val error: String?,
    val errorDescription: String?,
)

data class GoogleDriveTokenResponse(
    val accessToken: String,
    val refreshToken: String?,
    val expiresInSeconds: Double,
)

data class GoogleDriveOAuthUiState(
    val clientId: String = "",
    val clientSecret: String = "",
    val isSignedIn: Boolean = false,
    val accountEmail: String? = null,
    val isSigningIn: Boolean = false,
    val errorMessage: String? = null,
)

interface OAuthSecretCipher {
    fun encrypt(plaintext: String): String
    fun decrypt(stored: String): String

    companion object {
        const val PREFIX_V1 = "enc:v1:"
    }
}

class AndroidKeystoreOAuthCipher internal constructor(
    private val keyProvider: () -> SecretKey,
) : OAuthSecretCipher {

    constructor(keyAlias: String = DEFAULT_KEY_ALIAS) : this(
        keyProvider = { loadOrCreateKeystoreKey(keyAlias) },
    )

    override fun encrypt(plaintext: String): String {
        if (plaintext.isEmpty()) return ""
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, keyProvider())
        val iv = cipher.iv
        require(iv != null && iv.size == GCM_IV_LENGTH_BYTES) {
            "Expected $GCM_IV_LENGTH_BYTES-byte GCM IV"
        }
        val encrypted = cipher.doFinal(plaintext.toByteArray(StandardCharsets.UTF_8))
        val payload = ByteArray(iv.size + encrypted.size)
        System.arraycopy(iv, 0, payload, 0, iv.size)
        System.arraycopy(encrypted, 0, payload, iv.size, encrypted.size)
        return OAuthSecretCipher.PREFIX_V1 + Base64.getEncoder().encodeToString(payload)
    }

    override fun decrypt(stored: String): String {
        if (stored.isEmpty()) return ""
        if (!stored.startsWith(OAuthSecretCipher.PREFIX_V1)) {
            return stored
        }
        val payload = Base64.getDecoder().decode(stored.removePrefix(OAuthSecretCipher.PREFIX_V1))
        require(payload.size > GCM_IV_LENGTH_BYTES + (GCM_TAG_LENGTH_BITS / 8)) {
            "Truncated encrypted OAuth payload"
        }
        val iv = payload.copyOfRange(0, GCM_IV_LENGTH_BYTES)
        val ciphertext = payload.copyOfRange(GCM_IV_LENGTH_BYTES, payload.size)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, keyProvider(), GCMParameterSpec(GCM_TAG_LENGTH_BITS, iv))
        val plainBytes = cipher.doFinal(ciphertext)
        return String(plainBytes, StandardCharsets.UTF_8)
    }

    companion object {
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val DEFAULT_KEY_ALIAS = "musico_gdrive_oauth_aes_gcm_v1"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val KEY_SIZE_BITS = 256
        private const val GCM_IV_LENGTH_BYTES = 12
        private const val GCM_TAG_LENGTH_BITS = 128

        private fun loadOrCreateKeystoreKey(alias: String): SecretKey {
            val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            val existing = (keyStore.getEntry(alias, null) as? KeyStore.SecretKeyEntry)?.secretKey
            if (existing != null) return existing

            val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
            val spec = KeyGenParameterSpec.Builder(
                alias,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(KEY_SIZE_BITS)
                .build()
            keyGen.init(spec)
            return keyGen.generateKey()
        }
    }
}

interface GoogleDriveOAuthStorage {
    fun loadRecord(): GoogleDriveOAuthRecord
    fun saveRecord(record: GoogleDriveOAuthRecord)
}

class SharedPrefsGoogleDriveOAuthStorage internal constructor(
    private val readRaw: () -> String?,
    private val writeRaw: (String) -> Unit,
    private val cipher: OAuthSecretCipher,
) : GoogleDriveOAuthStorage {
    private val lock = Any()

    constructor(
        context: Context,
        cipher: OAuthSecretCipher = AndroidKeystoreOAuthCipher(),
    ) : this(
        prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE),
        cipher = cipher,
    )

    private constructor(
        prefs: android.content.SharedPreferences,
        cipher: OAuthSecretCipher,
    ) : this(
        readRaw = { prefs.getString(KEY_RECORD, null) },
        writeRaw = { encoded -> prefs.edit().putString(KEY_RECORD, encoded).apply() },
        cipher = cipher,
    )

    override fun loadRecord(): GoogleDriveOAuthRecord = synchronized(lock) {
        val raw = readRaw()?.takeIf { it.isNotBlank() }
            ?: return@synchronized GoogleDriveOAuthRecord()
        val isEncrypted = raw.startsWith(OAuthSecretCipher.PREFIX_V1)
        val jsonText = if (isEncrypted) {
            runCatching { cipher.decrypt(raw) }.getOrNull()
                ?: return@synchronized GoogleDriveOAuthRecord()
        } else {
            raw
        }
        val record = runCatching { jsonCodec.decodeFromString<GoogleDriveOAuthRecord>(jsonText) }
            .getOrDefault(GoogleDriveOAuthRecord())
        if (!isEncrypted && hasPersistedContent(record)) {
            runCatching {
                val migrated = cipher.encrypt(jsonCodec.encodeToString(record))
                if (migrated.startsWith(OAuthSecretCipher.PREFIX_V1)) {
                    writeRaw(migrated)
                }
            }
        }
        record
    }

    override fun saveRecord(record: GoogleDriveOAuthRecord) = synchronized(lock) {
        val plainJson = jsonCodec.encodeToString(record)
        val encoded = runCatching { cipher.encrypt(plainJson) }.getOrDefault(plainJson)
        writeRaw(encoded)
    }

    private fun hasPersistedContent(record: GoogleDriveOAuthRecord): Boolean =
        record.clientId.isNotBlank() ||
            record.clientSecret.isNotBlank() ||
            record.accessToken.isNotBlank() ||
            record.refreshToken.isNotBlank() ||
            !record.accountEmail.isNullOrBlank()

    companion object {
        private const val PREFS_NAME = "musico_gdrive_oauth"
        private const val KEY_RECORD = "oauth_record_v1"
        private val jsonCodec = Json { ignoreUnknownKeys = true }
    }
}

class GoogleDriveOAuthException(
    message: String,
    val isRevokedOrInvalid: Boolean = false,
) : Exception(message)

class GoogleDriveOAuthManager(
    private val storage: GoogleDriveOAuthStorage,
    private val httpClient: CloudHttpClient = UrlConnectionCloudHttpClient(),
) {
    constructor(context: Context, httpClient: CloudHttpClient = UrlConnectionCloudHttpClient()) : this(
        storage = SharedPrefsGoogleDriveOAuthStorage(context),
        httpClient = httpClient,
    )

    // Lock order: mutex -> recordLock (never acquire mutex while holding recordLock;
    // never hold recordLock across network I/O).
    private val mutex = Mutex()
    private val recordLock = Any()
    private var currentRecord: GoogleDriveOAuthRecord = storage.loadRecord()

    private val _state = MutableStateFlow(toUiState(readRecord(), isSigningIn = false, errorMessage = null))
    val state: StateFlow<GoogleDriveOAuthUiState> = _state.asStateFlow()

    private fun readRecord(): GoogleDriveOAuthRecord = synchronized(recordLock) { currentRecord }

    private fun signOutLocked() {
        val cleared = currentRecord.copy(
            accessToken = "",
            refreshToken = "",
            expiresAtEpochMs = 0L,
            accountEmail = null,
        )
        currentRecord = cleared
        storage.saveRecord(cleared)
        _state.value = toUiState(cleared, isSigningIn = false, errorMessage = null)
    }

    fun updateClientCredentials(clientId: String, clientSecret: String) {
        val cleanId = clientId.trim()
        val cleanSecret = clientSecret.trim()
        synchronized(recordLock) {
            val updated = currentRecord.copy(clientId = cleanId, clientSecret = cleanSecret)
            currentRecord = updated
            storage.saveRecord(updated)
            _state.update { cur ->
                toUiState(updated, isSigningIn = cur.isSigningIn, errorMessage = cur.errorMessage)
            }
        }
    }

    fun signOut() {
        synchronized(recordLock) {
            signOutLocked()
        }
    }

    suspend fun validAccessToken(forceRefresh: Boolean = false): String? = mutex.withLock {
        val snapshot = readRecord()
        val nowMs = System.currentTimeMillis()
        if (!forceRefresh &&
            snapshot.accessToken.isNotBlank() &&
            snapshot.expiresAtEpochMs > nowMs + 60_000L
        ) {
            return@withLock snapshot.accessToken
        }

        if (snapshot.refreshToken.isBlank() || snapshot.clientId.isBlank()) {
            if (snapshot.accessToken.isNotBlank() && snapshot.expiresAtEpochMs > nowMs + 5_000L) {
                return@withLock snapshot.accessToken
            }
            return@withLock null
        }

        try {
            val refreshed = refreshAccessToken(
                clientId = snapshot.clientId,
                clientSecret = snapshot.clientSecret.takeIf { it.isNotBlank() },
                refreshToken = snapshot.refreshToken,
                httpClient = httpClient,
            )
            val newExpiry = System.currentTimeMillis() +
                (refreshed.expiresInSeconds.coerceAtLeast(60.0) * 1000.0).toLong()
            synchronized(recordLock) {
                // Do not resurrect a session that was signed out or switched mid-refresh.
                if (currentRecord.refreshToken != snapshot.refreshToken ||
                    currentRecord.clientId != snapshot.clientId
                ) {
                    return@withLock currentRecord.accessToken.takeIf { it.isNotBlank() }
                }
                val updated = currentRecord.copy(
                    accessToken = refreshed.accessToken,
                    refreshToken = refreshed.refreshToken?.takeIf { it.isNotBlank() } ?: currentRecord.refreshToken,
                    expiresAtEpochMs = newExpiry,
                )
                currentRecord = updated
                storage.saveRecord(updated)
                _state.update { cur ->
                    toUiState(updated, isSigningIn = cur.isSigningIn, errorMessage = null)
                }
                updated.accessToken
            }
        } catch (err: GoogleDriveOAuthException) {
            if (err.isRevokedOrInvalid) {
                synchronized(recordLock) {
                    if (currentRecord.refreshToken == snapshot.refreshToken &&
                        currentRecord.clientId == snapshot.clientId
                    ) {
                        signOutLocked()
                    }
                }
            }
            throw err
        }
    }

    suspend fun startSignIn(context: Context) {
        val initialRecord = readRecord()
        val cleanClientId = initialRecord.clientId.trim()
        val cleanSecret = initialRecord.clientSecret.trim()
        if (cleanClientId.isEmpty()) {
            _state.value = toUiState(
                initialRecord,
                isSigningIn = false,
                errorMessage = "Enter a Google Cloud OAuth Client ID first.",
            )
            return
        }

        _state.value = toUiState(initialRecord, isSigningIn = true, errorMessage = null)
        try {
            val pkce = generatePKCE()
            val expectedState = randomBase64Url(24)

            val (redirectUri, parsedCallback) = awaitLoopbackCallback { redirectUri ->
                val authUrl = buildAuthorizationUrl(
                    clientId = cleanClientId,
                    redirectUri = redirectUri,
                    state = expectedState,
                    codeChallenge = pkce.codeChallenge,
                )
                withContext(Dispatchers.Main) {
                    val intent = Intent(Intent.ACTION_VIEW, Uri.parse(authUrl)).addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK,
                    )
                    context.startActivity(intent)
                }
            }

            if (!parsedCallback.error.isNullOrBlank()) {
                throw GoogleDriveOAuthException(parsedCallback.errorDescription ?: parsedCallback.error)
            }
            if (parsedCallback.state != expectedState) {
                throw GoogleDriveOAuthException("OAuth state validation failed.")
            }
            val code = parsedCallback.code?.takeIf { it.isNotBlank() }
                ?: throw GoogleDriveOAuthException("Google sign-in was cancelled.")

            val tokens = exchangeAuthorizationCode(
                clientId = cleanClientId,
                clientSecret = cleanSecret.takeIf { it.isNotBlank() },
                code = code,
                codeVerifier = pkce.codeVerifier,
                redirectUri = redirectUri,
                httpClient = httpClient,
            )
            val email = fetchUserEmail(tokens.accessToken, httpClient)
            mutex.withLock {
                synchronized(recordLock) {
                    val updated = currentRecord.copy(
                        clientId = cleanClientId,
                        clientSecret = cleanSecret,
                        accessToken = tokens.accessToken,
                        refreshToken = tokens.refreshToken?.takeIf { it.isNotBlank() } ?: currentRecord.refreshToken,
                        expiresAtEpochMs = System.currentTimeMillis() + (tokens.expiresInSeconds.coerceAtLeast(60.0) * 1000.0).toLong(),
                        accountEmail = email,
                    )
                    currentRecord = updated
                    storage.saveRecord(updated)
                    _state.value = toUiState(updated, isSigningIn = false, errorMessage = null)
                }
            }
        } catch (err: CancellationException) {
            _state.value = toUiState(readRecord(), isSigningIn = false, errorMessage = null)
            throw err
        } catch (err: Throwable) {
            _state.value = toUiState(
                readRecord(),
                isSigningIn = false,
                errorMessage = err.message ?: "Google Drive sign-in failed.",
            )
        }
    }

    private fun toUiState(
        record: GoogleDriveOAuthRecord,
        isSigningIn: Boolean,
        errorMessage: String?,
    ): GoogleDriveOAuthUiState = GoogleDriveOAuthUiState(
        clientId = record.clientId,
        clientSecret = record.clientSecret,
        isSignedIn = record.accessToken.isNotBlank() || record.refreshToken.isNotBlank(),
        accountEmail = record.accountEmail,
        isSigningIn = isSigningIn,
        errorMessage = errorMessage,
    )

    companion object {
        const val DRIVE_READONLY_SCOPE =
            "https://www.googleapis.com/auth/drive.readonly https://www.googleapis.com/auth/userinfo.email"
        const val AUTH_ENDPOINT = "https://accounts.google.com/o/oauth2/v2/auth"
        const val TOKEN_ENDPOINT = "https://oauth2.googleapis.com/token"
        const val USERINFO_ENDPOINT = "https://www.googleapis.com/oauth2/v3/userinfo"

        private val secureRandom = SecureRandom()
        private val urlEncoder = Base64.getUrlEncoder().withoutPadding()
        private val jsonParser = Json { ignoreUnknownKeys = true }

        fun randomBase64Url(byteCount: Int): String {
            val bytes = ByteArray(byteCount.coerceAtLeast(16))
            secureRandom.nextBytes(bytes)
            return urlEncoder.encodeToString(bytes)
        }

        fun generatePKCE(): GoogleDrivePkcePair {
            val verifier = randomBase64Url(32)
            val digest = MessageDigest.getInstance("SHA-256")
                .digest(verifier.toByteArray(StandardCharsets.UTF_8))
            val challenge = urlEncoder.encodeToString(digest)
            return GoogleDrivePkcePair(codeVerifier = verifier, codeChallenge = challenge)
        }

        fun buildAuthorizationUrl(
            clientId: String,
            redirectUri: String,
            state: String,
            codeChallenge: String,
        ): String {
            val params = listOf(
                "client_id" to clientId,
                "redirect_uri" to redirectUri,
                "response_type" to "code",
                "scope" to DRIVE_READONLY_SCOPE,
                "access_type" to "offline",
                "prompt" to "consent",
                "code_challenge_method" to "S256",
                "code_challenge" to codeChallenge,
                "state" to state,
            )
            val qs = params.joinToString("&") { (k, v) ->
                "${encodeQuery(k)}=${encodeQuery(v)}"
            }
            return "$AUTH_ENDPOINT?$qs"
        }

        fun parseCallbackRequest(rawHttpRequest: String): GoogleDriveOAuthCallback? {
            val firstLine = rawHttpRequest.lineSequence().firstOrNull()?.trim().orEmpty()
            val parts = firstLine.split(' ')
            if (parts.size < 2) return null
            val uri = runCatching { URI("http://127.0.0.1${parts[1]}") }.getOrNull() ?: return null
            val query = LinkedHashMap<String, String>()
            val rawQuery = uri.rawQuery.orEmpty()
            if (rawQuery.isNotEmpty()) {
                for (pair in rawQuery.split('&')) {
                    if (pair.isEmpty()) continue
                    val eq = pair.indexOf('=')
                    val key = if (eq >= 0) decodeQuery(pair.substring(0, eq)) else decodeQuery(pair)
                    val valStr = if (eq >= 0) decodeQuery(pair.substring(eq + 1)) else ""
                    if (key.isNotEmpty()) query[key] = valStr
                }
            }
            return GoogleDriveOAuthCallback(
                code = query["code"],
                state = query["state"],
                error = query["error"],
                errorDescription = query["error_description"],
            )
        }

        suspend fun exchangeAuthorizationCode(
            clientId: String,
            clientSecret: String?,
            code: String,
            codeVerifier: String,
            redirectUri: String,
            httpClient: CloudHttpClient,
        ): GoogleDriveTokenResponse {
            val params = mutableListOf(
                "grant_type" to "authorization_code",
                "client_id" to clientId,
                "code" to code,
                "code_verifier" to codeVerifier,
                "redirect_uri" to redirectUri,
            )
            if (!clientSecret.isNullOrBlank()) {
                params.add("client_secret" to clientSecret)
            }
            return postTokenRequest(params, httpClient)
        }

        suspend fun refreshAccessToken(
            clientId: String,
            clientSecret: String?,
            refreshToken: String,
            httpClient: CloudHttpClient,
        ): GoogleDriveTokenResponse {
            val params = mutableListOf(
                "grant_type" to "refresh_token",
                "client_id" to clientId,
                "refresh_token" to refreshToken,
            )
            if (!clientSecret.isNullOrBlank()) {
                params.add("client_secret" to clientSecret)
            }
            return postTokenRequest(params, httpClient)
        }

        private suspend fun postTokenRequest(
            params: List<Pair<String, String>>,
            httpClient: CloudHttpClient,
        ): GoogleDriveTokenResponse {
            val body = params.joinToString("&") { (k, v) -> "${encodeQuery(k)}=${encodeQuery(v)}" }
            val resp = httpClient.request(
                CloudHttpRequest(
                    method = "POST",
                    url = TOKEN_ENDPOINT,
                    headers = mapOf("Content-Type" to "application/x-www-form-urlencoded"),
                    body = body,
                    followRedirects = true,
                )
            )
            val json = runCatching { jsonParser.parseToJsonElement(resp.text).jsonObject }.getOrNull()
            val errCode = json?.get("error")?.jsonPrimitive?.contentOrNull
            if (!errCode.isNullOrBlank()) {
                val desc = json["error_description"]?.jsonPrimitive?.contentOrNull ?: errCode
                val revoked = errCode == "invalid_grant" || errCode == "unauthorized_client" || resp.status == 401
                throw GoogleDriveOAuthException(desc, isRevokedOrInvalid = revoked)
            }
            val accessToken = json?.get("access_token")?.jsonPrimitive?.contentOrNull
            if (resp.status !in 200..299 || accessToken.isNullOrBlank()) {
                throw GoogleDriveOAuthException("Google OAuth token request failed (HTTP ${resp.status}).")
            }
            val refreshToken = json["refresh_token"]?.jsonPrimitive?.contentOrNull
            val expiresIn = json["expires_in"]?.jsonPrimitive?.doubleOrNull ?: 3600.0
            return GoogleDriveTokenResponse(
                accessToken = accessToken,
                refreshToken = refreshToken,
                expiresInSeconds = expiresIn,
            )
        }

        suspend fun fetchUserEmail(
            accessToken: String,
            httpClient: CloudHttpClient,
        ): String? = runCatching {
            val resp = httpClient.get(
                url = USERINFO_ENDPOINT,
                headers = mapOf("Authorization" to "Bearer $accessToken"),
                followRedirects = true,
            )
            if (resp.statusCode !in 200..299) return@runCatching null
            val json = jsonParser.parseToJsonElement(resp.bodyText).jsonObject
            json["email"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() }
        }.getOrNull()

        internal suspend fun awaitLoopbackCallback(
            timeoutMs: Int = 180_000,
            onListening: suspend (redirectUri: String) -> Unit,
        ): Pair<String, GoogleDriveOAuthCallback> = withContext(Dispatchers.IO) {
            ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
                server.soTimeout = timeoutMs
                val redirectUri = "http://127.0.0.1:${server.localPort}/oauth2callback"
                onListening(redirectUri)

                var matchedCallback: GoogleDriveOAuthCallback? = null
                while (matchedCallback == null) {
                    currentCoroutineContext().ensureActive()
                    val accepted = suspendCancellableCoroutine<Socket> { cont ->
                        cont.invokeOnCancellation {
                            runCatching { server.close() }
                        }
                        try {
                            val socket = server.accept()
                            cont.resume(socket) { _, value, _ ->
                                runCatching { value.close() }
                            }
                        } catch (err: IOException) {
                            if (cont.isActive) {
                                cont.resumeWithException(err)
                            }
                        }
                    }
                    accepted.use { socket ->
                        socket.soTimeout = 5_000
                        val reader = BufferedReader(InputStreamReader(socket.getInputStream(), StandardCharsets.UTF_8))
                        val requestLine = reader.readLine().orEmpty()
                        val parsed = parseCallbackRequest(requestLine)
                        val html = buildSuccessHtmlResponse()
                        socket.getOutputStream().write(html.toByteArray(StandardCharsets.UTF_8))
                        socket.getOutputStream().flush()
                        if (parsed != null && (parsed.code != null || parsed.error != null)) {
                            matchedCallback = parsed
                        }
                    }
                }
                redirectUri to matchedCallback!!
            }
        }

        private fun encodeQuery(raw: String): String =
            URLEncoder.encode(raw, StandardCharsets.UTF_8.name()).replace("+", "%20")

        private fun decodeQuery(raw: String): String =
            runCatching { URLDecoder.decode(raw, StandardCharsets.UTF_8.name()) }.getOrDefault(raw)

        private fun buildSuccessHtmlResponse(): String {
            val html = """
                <!doctype html><html><body style="font-family:sans-serif;text-align:center;padding:48px;">
                <h2>Musico</h2><p>Google Drive sign-in complete. You can close this tab and return to Musico.</p>
                </body></html>
            """.trimIndent()
            val bytes = html.toByteArray(StandardCharsets.UTF_8)
            return "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: ${bytes.size}\r\nConnection: close\r\n\r\n$html"
        }
    }
}
