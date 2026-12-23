package br.com.farmaerp.farmaerp_pdv

import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // O caixa e o autoatendimento ficam com a tela acesa.
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        // Tela inteira também na área da câmera frontal (sem isto, o Android deixa uma faixa preta).
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
    }

    // Voltar na tela principal só esconde o PDV: fechar perderia o atendimento aberto.
    override fun popSystemNavigator(): Boolean {
        moveTaskToBack(true)
        return true
    }

    // Atualização: o PDV baixa e confere o APK (UpdateService); aqui só se abre a instalação do Android.
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "br.com.farmaerp.farmaerp_pdv/update")
            .setMethodCallHandler { call, result ->
                if (call.method != "install") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    val file = File(call.argument<String>("path") ?: "")
                    // Só instala o que está na pasta de atualizações do próprio PDV.
                    if (!file.isFile || file.parentFile?.canonicalPath != File(filesDir, "updates/downloads").canonicalPath) {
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
    }
}

/** Entrega o APK baixado ao instalador do Android (classe própria para não colidir com outros plugins). */
class UpdateFileProvider : FileProvider()
