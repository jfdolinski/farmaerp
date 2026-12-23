package br.com.farmaerp.farmaerp_pdv

import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // O caixa e o autoatendimento ficam com a tela acesa.
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    // Voltar na tela principal só esconde o PDV: fechar perderia o atendimento aberto.
    override fun popSystemNavigator(): Boolean {
        moveTaskToBack(true)
        return true
    }
}
