package com.example.nisbat

import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.GeneratedPluginRegistrant

class MainActivity : FlutterFragmentActivity() {
	companion object {
		private const val CHANNEL = "nisbat/window_security"
	}

	override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
		super.configureFlutterEngine(flutterEngine)
		GeneratedPluginRegistrant.registerWith(flutterEngine) // Ensure this line is present for plugin registration

		MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
			.setMethodCallHandler { call, result ->
				when (call.method) {
					"enableSecure" -> {
						runOnUiThread {
							window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
							result.success(null)
						}
					}

					"disableSecure" -> {
						runOnUiThread {
							window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
							result.success(null)
						}
					}

					else -> result.notImplemented()
				}
			}
	}
}
