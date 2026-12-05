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
    private val driveScope = "https://www.googleapis.com/auth/drive"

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
            if (call.method != "authorize") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            if (pending != null) {
                result.error("busy", "Authorization already in progress", null)
                return@setMethodCallHandler
            }
            val interactive = call.argument<Boolean>("interactive") == true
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
            if (!email.isNullOrBlank()) builder.setAccount(Account(email, "com.google"))
            if (interactive && email.isNullOrBlank()) {
                builder.setPrompt(AuthorizationRequest.Prompt.SELECT_ACCOUNT)
            }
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
            !result.grantedScopes.contains(driveScope)) {
            fail("reconnect", "Google Drive permission is required")
            return
        }
        pending?.success(token)
        pending = null
    }

    private fun fail(code: String, message: String) {
        pending?.error(code, message, null)
        pending = null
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
