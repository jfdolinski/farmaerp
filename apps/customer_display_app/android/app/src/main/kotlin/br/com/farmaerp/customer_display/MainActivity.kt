package br.com.farmaerp.customer_display

import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.view.WindowManager
import com.google.zxing.integration.android.IntentIntegrator
import com.google.zxing.integration.android.IntentResult
import com.journeyapps.barcodescanner.CaptureActivity
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pending: MethodChannel.Result? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "customer_display/device")
            .setMethodCallHandler { call, result ->
                if (call.method == "scan") scan(result) else result.notImplemented()
            }
    }

    private fun scan(result: MethodChannel.Result) {
        if (!packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)) {
            result.error("camera", null, null)
            return
        }
        pending?.success(null)
        pending = result
        // Leitura no próprio aparelho (ZXing): não usa internet nem serviços do Google.
        IntentIntegrator(this)
            .setCaptureActivity(CaptureActivity::class.java)
            .setDesiredBarcodeFormats(IntentIntegrator.QR_CODE)
            .setPrompt("Aponte para o código na tela do caixa")
            .setBeepEnabled(false)
            .setOrientationLocked(false)
            .initiateScan()
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        val scanned: IntentResult? = IntentIntegrator.parseActivityResult(requestCode, resultCode, data)
        if (scanned == null) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val result = pending ?: return
        pending = null
        if (data?.getBooleanExtra("MISSING_CAMERA_PERMISSION", false) == true) {
            result.error("permission", null, null)
        } else {
            result.success(scanned.contents)
        }
    }
}
