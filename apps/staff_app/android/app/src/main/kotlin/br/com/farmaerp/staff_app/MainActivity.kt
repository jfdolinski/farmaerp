package br.com.farmaerp.staff_app

import android.content.Intent
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

// FragmentActivity: exigência da tela de digital/rosto do Android (local_auth).
class MainActivity : FlutterFragmentActivity() {
    /** Pasta (no cache do app) onde a atualização baixada fica até ser instalada. */
    private fun updateDirectory(): File = File(cacheDir, "update").apply { mkdirs() }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Alerta do Suri: som e vibração com o app aberto, e as notificações do app nas configurações.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "br.com.farmaerp.staff_app/alert")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "play" -> { StaffAlert.play(this); result.success(null) }
                        "stop" -> { StaffAlert.stop(this); result.success(null) }
                        "blocked" -> result.success(StaffAlert.blocked(this))
                        "settings" -> { StaffAlert.openSettings(this); result.success(null) }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    result.error("alert", "O alerta não funcionou neste aparelho.", null)
                }
            }
        // Atualização do app: o Flutter baixa e confere o APK; aqui só se abre a instalação do
        // Android, que confere a assinatura e pede a confirmação da pessoa.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "br.com.farmaerp.staff_app/update")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "directory" -> result.success(updateDirectory().absolutePath)
                    "install" -> {
                        try {
                            val file = File(call.argument<String>("path") ?: "")
                            // Só instala o que está na pasta de atualização do próprio app.
                            if (!file.isFile || file.parentFile?.canonicalPath != updateDirectory().canonicalPath) {
                                result.error("invalid", "Arquivo de atualização inválido.", null)
                            } else {
                                val uri = FileProvider.getUriForFile(this, "$packageName.update", file)
                                startActivity(
                                    Intent(Intent.ACTION_VIEW)
                                        .setDataAndType(uri, "application/vnd.android.package-archive")
                                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK),
                                )
                                result.success(null)
                            }
                        } catch (error: Exception) {
                            result.error("install", "A instalação não abriu.", null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }
}

/** Entrega o APK baixado ao instalador do Android (classe própria para não colidir com outros plugins). */
class UpdateFileProvider : FileProvider()
