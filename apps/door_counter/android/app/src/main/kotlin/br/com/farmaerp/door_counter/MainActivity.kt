package br.com.farmaerp.door_counter

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.media.Image
import android.media.ImageReader
import android.os.BatteryManager
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.util.Range
import android.util.Size
import android.view.WindowManager
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** Entrega quadros da câmera ao app, um por pedido. A imagem fica na memória e nunca é gravada. */
class MainActivity : FlutterActivity() {
    private val frameSize = 416

    private var thread: HandlerThread? = null
    private var handler: Handler? = null
    private var camera: CameraDevice? = null
    private var reader: ImageReader? = null
    private var opening = false

    /** Câmera da frente (só no calibrador de poses). */
    private var front = false
    private var sensorRotation = 0
    private var facingFront = false

    /** Câmera mais devagar (até 15 quadros por segundo): gasta menos e é mais do que o app analisa. */
    private var slowRange: Range<Int>? = null

    /** Pedido de quadro esperando a câmera. Só a linha principal mexe aqui. */
    @Volatile
    private var waiting: MethodChannel.Result? = null
    private var visible = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // O celular fica na parede: a tela não pode apagar, porque a câmera pararia.
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val store = getSharedPreferences("counter", Context.MODE_PRIVATE)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "suri/door_counter").setMethodCallHandler { call, result ->
            when (call.method) {
                "frame" -> {
                    waiting?.error("replaced", null, null)
                    waiting = result
                    val wanted = call.arguments == true
                    if (wanted != front) {
                        front = wanted
                        closeCamera()
                    }
                    openCamera()
                }
                "load" -> result.success(store.getString("state", null))
                "save" -> {
                    store.edit().putString("state", call.arguments as String).apply()
                    result.success(null)
                }
                "dim" -> {
                    // Mínimo sem apagar: com a tela desligada o Android fecha a câmera.
                    window.attributes = window.attributes.apply {
                        screenBrightness =
                            if (call.arguments == true) 0.01f else WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
                    }
                    result.success(null)
                }
                "health" -> result.success(health())
                "updateDirectory" -> result.success(updateDirectory().absolutePath)
                "installUpdate" -> installUpdate(File(call.arguments as String), result)
                else -> result.notImplemented()
            }
        }
    }

    /** Carga, tomada e temperatura da bateria, do aviso que o Android mantém (sem permissão). */
    private fun health(): Map<String, Any?> {
        val now = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) ?: return emptyMap()
        fun value(name: String) = now.getIntExtra(name, -1)
        val level = value(BatteryManager.EXTRA_LEVEL)
        val scale = value(BatteryManager.EXTRA_SCALE)
        val plugged = value(BatteryManager.EXTRA_PLUGGED)
        // Em décimos de grau. Zero: o aparelho não mede.
        val temperature = now.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, 0)
        return mapOf(
            "battery" to if (level >= 0 && scale > 0) (level * 100 / scale).coerceIn(0, 100) else null,
            "charging" to if (plugged >= 0) plugged > 0 else null,
            "temperature" to if (temperature in -400..1200 && temperature != 0) temperature / 10.0 else null,
        )
    }

    /** Pasta (no cache do app) onde a atualização baixada e conferida fica até ser instalada. */
    private fun updateDirectory(): File = File(cacheDir, "update").apply { mkdirs() }

    /** Abre a instalação do Android, que confere a assinatura e pede a confirmação da pessoa. */
    private fun installUpdate(file: File, result: MethodChannel.Result) {
        try {
            // Só instala o que está na pasta de atualização do próprio app.
            require(file.isFile && file.parentFile?.canonicalPath == updateDirectory().canonicalPath)
            val uri = FileProvider.getUriForFile(this, "$packageName.update", file)
            startActivity(
                Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uri, "application/vnd.android.package-archive")
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            result.success(null)
        } catch (error: Exception) {
            result.error("install", null, null)
        }
    }

    override fun onResume() {
        super.onResume()
        visible = true
        if (waiting != null) openCamera()
    }

    override fun onPause() {
        visible = false
        closeCamera()
        super.onPause()
    }

    private fun openCamera() {
        if (!visible || camera != null || opening) return
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            opening = true
            requestPermissions(arrayOf(Manifest.permission.CAMERA), 1)
            return
        }
        startCamera()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != 1) return
        opening = false
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) openCamera() else fail("permission")
    }

    @SuppressLint("MissingPermission")
    private fun startCamera() {
        opening = true
        try {
            val manager = getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val ids = manager.cameraIdList
            val facing = if (front) CameraCharacteristics.LENS_FACING_FRONT else CameraCharacteristics.LENS_FACING_BACK
            val id = ids.firstOrNull { manager.getCameraCharacteristics(it).get(CameraCharacteristics.LENS_FACING) == facing } ?: ids.first()
            val about = manager.getCameraCharacteristics(id)
            sensorRotation = about.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 0
            facingFront = about.get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_FRONT
            slowRange = about.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)
                ?.filter { it.upper in 10..15 }?.maxWithOrNull(compareBy({ it.lower }, { it.upper }))
            val sizes = about.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)!!.getOutputSizes(ImageFormat.YUV_420_888)
            val size = sizes.minByOrNull { abs(it.width - 640) + abs(it.height - 480) } ?: Size(640, 480)
            val work = HandlerThread("camera").also { it.start() }
            thread = work
            val workHandler = Handler(work.looper)
            handler = workHandler
            val images = ImageReader.newInstance(size.width, size.height, ImageFormat.YUV_420_888, 2)
            reader = images
            images.setOnImageAvailableListener({ source -> deliver(source) }, workHandler)
            manager.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(device: CameraDevice) = runOnUiThread {
                    // O app saiu da tela enquanto a câmera abria.
                    if (reader !== images) {
                        device.close()
                        return@runOnUiThread
                    }
                    opening = false
                    camera = device
                    capture(device, images)
                }

                override fun onDisconnected(device: CameraDevice) = lost(device)

                override fun onError(device: CameraDevice, error: Int) = lost(device)

                private fun lost(device: CameraDevice) {
                    device.close()
                    runOnUiThread { if (reader === images) fail("camera") }
                }
            }, workHandler)
        } catch (error: Exception) {
            fail("camera")
        }
    }

    @Suppress("DEPRECATION")
    private fun capture(device: CameraDevice, images: ImageReader) {
        try {
            val request = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
                addTarget(images.surface)
                set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE)
                slowRange?.let { set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, it) }
            }.build()
            device.createCaptureSession(listOf(images.surface), object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(session: CameraCaptureSession) {
                    try {
                        session.setRepeatingRequest(request, null, handler)
                    } catch (error: Exception) {
                        runOnUiThread { if (reader === images) fail("camera") }
                    }
                }

                override fun onConfigureFailed(session: CameraCaptureSession) = runOnUiThread {
                    if (reader === images) fail("camera")
                }
            }, handler)
        } catch (error: Exception) {
            fail("camera")
        }
    }

    private fun closeCamera() {
        opening = false
        camera?.close()
        camera = null
        reader?.close()
        reader = null
        thread?.quitSafely()
        thread = null
        handler = null
    }

    /** Desfaz a câmera e avisa o app, que tenta de novo. */
    private fun fail(reason: String) {
        closeCamera()
        val result = waiting
        waiting = null
        result?.error(reason, null, null)
    }

    private fun deliver(source: ImageReader) {
        val image = try {
            source.acquireLatestImage()
        } catch (error: IllegalStateException) {
            null
        } ?: return
        val frame = image.use {
            // Sem pedido do app, o quadro é descartado sem nem ser lido.
            if (waiting == null) return
            try {
                read(it)
            } catch (error: IllegalStateException) {
                return
            }
        }
        runOnUiThread {
            val result = waiting
            waiting = null
            result?.success(frame)
        }
    }

    /** Quadro em pé, reduzido para caber em [frameSize], em RGBA. */
    @Suppress("DEPRECATION")
    private fun read(image: Image): Map<String, Any> {
        // A câmera da frente olha para o outro lado: girar o aparelho soma em vez de descontar.
        val display = windowManager.defaultDisplay.rotation * 90 * (if (facingFront) -1 else 1)
        val turn = (sensorRotation - display + 360) % 360
        val upright = turn % 180 == 0
        val fullWidth = if (upright) image.width else image.height
        val fullHeight = if (upright) image.height else image.width
        val scale = frameSize.toFloat() / max(fullWidth, fullHeight)
        val width = min(frameSize, (fullWidth * scale).roundToInt())
        val height = min(frameSize, (fullHeight * scale).roundToInt())
        val rgba = ByteArray(width * height * 4)
        val (light, blue, red) = image.planes
        val lightData = light.buffer
        val blueData = blue.buffer
        val redData = red.buffer
        var to = 0
        for (y in 0 until height) {
            val fy = min(fullHeight - 1, ((y + 0.5f) / scale).toInt())
            for (x in 0 until width) {
                val fx = min(fullWidth - 1, ((x + 0.5f) / scale).toInt())
                val sx: Int
                val sy: Int
                when (turn) {
                    90 -> { sx = fy; sy = image.height - 1 - fx }
                    180 -> { sx = image.width - 1 - fx; sy = image.height - 1 - fy }
                    270 -> { sx = image.width - 1 - fy; sy = fx }
                    else -> { sx = fx; sy = fy }
                }
                val l = lightData.get(sy * light.rowStride + sx * light.pixelStride).toInt() and 0xff
                val at = (sy / 2) * blue.rowStride + (sx / 2) * blue.pixelStride
                val u = (blueData.get(at).toInt() and 0xff) - 128
                val v = (redData.get((sy / 2) * red.rowStride + (sx / 2) * red.pixelStride).toInt() and 0xff) - 128
                rgba[to] = (l + 1.402f * v).toInt().coerceIn(0, 255).toByte()
                rgba[to + 1] = (l - 0.344f * u - 0.714f * v).toInt().coerceIn(0, 255).toByte()
                rgba[to + 2] = (l + 1.772f * u).toInt().coerceIn(0, 255).toByte()
                rgba[to + 3] = -1
                to += 4
            }
        }
        return mapOf("width" to width, "height" to height, "rgba" to rgba)
    }
}

/** Entrega o APK baixado ao instalador do Android (classe própria para não colidir com outros plugins). */
class UpdateFileProvider : FileProvider()
