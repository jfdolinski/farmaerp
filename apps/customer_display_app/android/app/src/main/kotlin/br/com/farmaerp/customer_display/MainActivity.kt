package br.com.farmaerp.customer_display

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.SoundPool
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.provider.Settings
import android.view.WindowManager
import com.google.zxing.integration.android.IntentIntegrator
import com.google.zxing.integration.android.IntentResult
import com.journeyapps.barcodescanner.CaptureActivity
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.concurrent.thread

class MainActivity : FlutterActivity() {
    private var pending: MethodChannel.Result? = null
    private var sounds: SoundPool? = null
    private var tapSound = 0
    private var saleDoneSound = 0
    private var cashierOpenSound = 0

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        // Os botões de volume do tablet regulam os sons do app.
        volumeControlStream = AudioManager.STREAM_MUSIC
    }

    /** Sons carregados de antemão: tocam na hora. */
    private fun loadSounds() {
        if (sounds != null) return
        try {
            val attributes = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
            val pool = SoundPool.Builder().setMaxStreams(4).setAudioAttributes(attributes).build()
            tapSound = pool.load(this, R.raw.tap, 1)
            saleDoneSound = pool.load(this, R.raw.sale_done, 2)
            cashierOpenSound = pool.load(this, R.raw.cashier_open, 2)
            sounds = pool
        } catch (_: Exception) {
            // Tablet sem áudio: o app segue sem som.
        }
    }

    private fun play(sound: Int) {
        sounds?.play(sound, 1f, 1f, if (sound == tapSound) 1 else 2, 0, 1f)
    }

    /** Vibração curta; sem motor, não faz nada. */
    private fun vibrate() {
        try {
            @Suppress("DEPRECATION")
            val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                (getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager).defaultVibrator
            } else {
                getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
            }
            if (!vibrator.hasVibrator()) return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                vibrator.vibrate(VibrationEffect.createOneShot(20, VibrationEffect.DEFAULT_AMPLITUDE))
            } else {
                @Suppress("DEPRECATION")
                vibrator.vibrate(20)
            }
        } catch (_: Exception) {
            // Vibração é só um extra.
        }
    }

    override fun onDestroy() {
        sounds?.release()
        sounds = null
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        loadSounds()
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "customer_display/device")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "scan" -> scan(result)
                    "version" -> result.success(packageManager.getPackageInfo(packageName, 0).versionName)
                    "cacheDir" -> result.success(cacheDir.path)
                    "install" -> install(File(call.arguments as String), result)
                    "tap" -> {
                        play(tapSound)
                        vibrate()
                        result.success(null)
                    }
                    "saleDone" -> {
                        play(saleDoneSound)
                        result.success(null)
                    }
                    "cashierOpen" -> {
                        play(cashierOpenSound)
                        result.success(null)
                    }
                    "close" -> {
                        result.success(null)
                        finishAndRemoveTask()
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /** Entrega o APK ao instalador do Android. Se der certo, o Android encerra este app no meio. */
    private fun install(apk: File, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
            try {
                startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")))
            } catch (_: Exception) {
                // Tablet sem essa tela: fica só a mensagem.
            }
            result.error("permission", null, null)
            return
        }
        val action = "$packageName.INSTALL_RESULT"
        var answered = false
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
                if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
                    @Suppress("DEPRECATION")
                    val confirm: Intent? = intent.getParcelableExtra(Intent.EXTRA_INTENT)
                    if (confirm != null) {
                        startActivity(confirm)
                        return
                    }
                }
                if (answered) return
                answered = true
                unregisterReceiver(this)
                if (status == PackageInstaller.STATUS_SUCCESS) result.success(null) else result.error("install", null, null)
            }
        }
        val filter = IntentFilter(action)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(receiver, filter)
        }
        thread {
            try {
                val installer = packageManager.packageInstaller
                val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
                // Só este app: outro pacote é recusado.
                params.setAppPackageName(packageName)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
                }
                val id = installer.createSession(params)
                installer.openSession(id).use { session ->
                    session.openWrite("app", 0, apk.length()).use { out ->
                        apk.inputStream().use { it.copyTo(out) }
                        session.fsync(out)
                    }
                    var flags = PendingIntent.FLAG_UPDATE_CURRENT
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) flags = flags or PendingIntent.FLAG_MUTABLE
                    val intent = Intent(action).setPackage(packageName)
                    session.commit(PendingIntent.getBroadcast(this, id, intent, flags).intentSender)
                }
            } catch (_: Exception) {
                Handler(Looper.getMainLooper()).post {
                    if (!answered) {
                        answered = true
                        unregisterReceiver(receiver)
                        result.error("install", null, null)
                    }
                }
            }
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
