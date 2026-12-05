package com.ertelek.squeeze.platform

import android.accounts.Account
import android.app.Activity
import android.content.Context
import android.content.Intent
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.auth.api.identity.ClearTokenRequest
import com.google.android.gms.auth.api.identity.RevokeAccessRequest
import com.google.android.gms.common.api.Scope
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/** Tokens are returned only to the requesting engine and never persisted. */
internal class GoogleDriveAuthorization(
    private val context: Context,
    messenger: BinaryMessenger
) : PluginRegistry.ActivityResultListener {
    private val channel = MethodChannel(messenger, "er_squeeze/google_drive_auth")
    private var binding: ActivityPluginBinding? = null
    private var pending: MethodChannel.Result? = null
    private val requestCode = 7643
    private val driveScope = "https://www.googleapis.com/auth/drive.file"
    private var picking = false

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method == "clearToken") {
                val token = call.argument<String>("token")
                if (token.isNullOrBlank()) {
                    result.error("reconnect", "Missing token", null)
                } else {
                    Identity.getAuthorizationClient(context)
                        .clearToken(ClearTokenRequest.Builder().setToken(token).build())
                        .addOnSuccessListener { result.success(null) }
                        .addOnFailureListener { result.error("reconnect", "Could not renew authorization", null) }
                }
                return@setMethodCallHandler
            }
            if (call.method == "revoke") {
                val email = call.argument<String>("email")
                if (email.isNullOrBlank()) {
                    result.error("reconnect", "Missing account", null)
                } else {
                    Identity.getAuthorizationClient(context)
                        .revokeAccess(RevokeAccessRequest.builder()
                            .setAccount(Account(email, "com.google"))
                            .setScopes(listOf(Scope(driveScope))).build())
                        .addOnSuccessListener { result.success(null) }
                        .addOnFailureListener { result.error("reconnect", "Could not revoke access", null) }
                }
                return@setMethodCallHandler
            }
            if (call.method != "authorize" && call.method != "pick") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            if (pending != null) {
                result.error("busy", "Authorization already in progress", null)
                return@setMethodCallHandler
            }
            val pick = call.method == "pick"
            val folder = call.argument<Boolean>("folder") == true
            val interactive = pick || call.argument<Boolean>("interactive") == true
            val email = call.argument<String>("email")
            if (!interactive && email.isNullOrBlank()) {
                result.error("reconnect", "Connect your Google account", null)
                return@setMethodCallHandler
            }
            if (interactive && binding == null) {
                result.error("reconnect", "Open Squeeze to connect", null)
                return@setMethodCallHandler
            }
            val builder = AuthorizationRequest.builder()
                .setRequestedScopes(listOf(Scope(driveScope)))
                .setOptOutIncludingGrantedScopes(true)
            if (!email.isNullOrBlank()) builder.setAccount(Account(email, "com.google"))
            if (pick) {
                val types = if (folder) "application/vnd.google-apps.folder" else
                    "video/mp4,video/quicktime,video/x-matroska,video/x-msvideo,video/webm," +
                    "video/3gpp,video/3gpp2,video/mpeg,video/x-ms-wmv,video/x-m4v,video/mp2t," +
                    "video/avi,video/mov,video/m4v,video/x-flv,video/ogg"
                builder.setPrompt(AuthorizationRequest.Prompt.CONSENT or
                    (if (email.isNullOrBlank()) AuthorizationRequest.Prompt.SELECT_ACCOUNT else 0))
                    .addResourceParameter(AuthorizationRequest.ResourceParameter.PICKER_OAUTH_TRIGGER, "true")
                    .addResourceParameter(AuthorizationRequest.ResourceParameter.PICKER_ALLOW_MULTIPLE, if (folder) "false" else "true")
                    .addResourceParameter(AuthorizationRequest.ResourceParameter.PICKER_MIMETYPES, types)
                    .addResourceParameter(AuthorizationRequest.ResourceParameter.PICKER_ALLOW_FOLDER_SELECTION, if (folder) "true" else "false")
            } else if (interactive && email.isNullOrBlank()) {
                builder.setPrompt(AuthorizationRequest.Prompt.SELECT_ACCOUNT)
            }
            picking = pick
            pending = result
            try {
                Identity.getAuthorizationClient(context).authorize(builder.build())
                    .addOnSuccessListener { authorization ->
                        if (authorization.hasResolution()) {
                            val activity = binding?.activity
                            val intent = authorization.pendingIntent
                            if (!interactive || activity == null || intent == null) {
                                fail("reconnect", "Reconnect your Google account")
                            } else {
                                try {
                                    activity.startIntentSenderForResult(
                                        intent.intentSender, requestCode, null, 0, 0, 0
                                    )
                                } catch (_: Exception) {
                                    fail("reconnect", "Could not open Google authorization")
                                }
                            }
                        } else finish(authorization)
                    }
                    .addOnFailureListener {
                        fail("reconnect", "Google authorization failed")
                    }
            } catch (_: Exception) {
                fail("reconnect", "Google authorization unavailable")
            }
        }
    }

    private fun finish(result: AuthorizationResult) {
        val token = result.accessToken
        if (token.isNullOrBlank() ||
            result.grantedScopes.toSet() != setOf(driveScope)) {
            fail("reconnect", "Google Drive permission is required")
            return
        }
        if (picking) {
            val ids = result.tokenResponseParams?.getString("picked_file_ids")
                ?.split(",")?.map { it.trim() }?.filter { it.isNotEmpty() }?.distinct()
                ?: emptyList()
            pending?.success(mapOf("token" to token, "ids" to ids))
        } else {
            pending?.success(token)
        }
        pending = null
        picking = false
    }

    private fun fail(code: String, message: String) {
        pending?.error(code, message, null)
        pending = null
        picking = false
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != this.requestCode) return false
        if (resultCode != Activity.RESULT_OK || data == null) {
            fail("cancelled", "Google authorization cancelled")
            return true
        }
        try {
            finish(Identity.getAuthorizationClient(context).getAuthorizationResultFromIntent(data))
        } catch (_: Exception) {
            fail("reconnect", "Google authorization failed")
        }
        return true
    }

    fun attach(binding: ActivityPluginBinding) {
        this.binding = binding
        binding.addActivityResultListener(this)
    }

    fun detach() {
        binding?.removeActivityResultListener(this)
        binding = null
    }

    fun close() {
        detach()
        fail("reconnect", "Authorization closed")
        channel.setMethodCallHandler(null)
    }
}
