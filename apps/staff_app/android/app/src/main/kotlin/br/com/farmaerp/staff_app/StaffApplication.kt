package br.com.farmaerp.staff_app

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.Ringtone
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.provider.Settings
import androidx.core.app.NotificationManagerCompat

/**
 * Cria o canal dos avisos assim que o processo nasce, também quando quem acorda o app é o próprio
 * aviso: o canal precisa existir antes de o Android mostrar a notificação.
 */
class StaffApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        StaffAlert.createChannel(this)
    }
}

/** O alerta do Suri: som próprio e vibração longa, na notificação e com o app aberto. */
object StaffAlert {
    /** Id do canal, o mesmo que a API manda (fcm.ts). O Android não muda som nem vibração de um canal criado: mudou, troque o id. */
    const val CHANNEL = "suri_alert_v1"

    /** Espera, vibra 1 s, pausa, vibra 1 s. */
    private val PATTERN = longArrayOf(0, 1000, 300, 1000)
    private var ringtone: Ringtone? = null

    private val attributes: AudioAttributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_NOTIFICATION)
        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
        .build()

    /** Pelo nome, e não pelo número do recurso, que muda de uma versão do app para outra. */
    private fun sound(context: Context): Uri = Uri.parse("android.resource://${context.packageName}/raw/suri_alert")

    fun createChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val channel = NotificationChannel(CHANNEL, "Alertas do Suri", NotificationManager.IMPORTANCE_HIGH)
        channel.description = "Liberações, suporte, tarefas, escala e vendas."
        channel.setSound(sound(context), attributes)
        channel.enableVibration(true)
        channel.vibrationPattern = PATTERN
        context.getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
    }

    /** As notificações do app (ou o canal dos alertas) estão desligadas neste celular? */
    fun blocked(context: Context): Boolean {
        val manager = NotificationManagerCompat.from(context)
        if (!manager.areNotificationsEnabled()) return true
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            manager.getNotificationChannel(CHANNEL)?.importance == NotificationManager.IMPORTANCE_NONE
    }

    /** Abre as notificações do app nas configurações do Android. */
    fun openSettings(context: Context) {
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
        } else {
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))
        }
        context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    @Suppress("DEPRECATION")
    private fun vibratorOf(context: Context) = context.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator

    /** Para o som e a vibração (chamada atendida ou encerrada). */
    fun stop(context: Context) {
        ringtone?.stop()
        ringtone = null
        vibratorOf(context).cancel()
    }

    /** Com o app aberto: o mesmo som e a mesma vibração. Respeita o silencioso (nada) e o modo vibrar (só vibra). */
    fun play(context: Context) {
        val mode = (context.getSystemService(Context.AUDIO_SERVICE) as AudioManager).ringerMode
        if (mode == AudioManager.RINGER_MODE_SILENT) return
        val vibrator = vibratorOf(context)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            @Suppress("DEPRECATION")
            vibrator.vibrate(VibrationEffect.createWaveform(PATTERN, -1), attributes)
        } else {
            @Suppress("DEPRECATION")
            vibrator.vibrate(PATTERN, -1, attributes)
        }
        ringtone?.stop()
        ringtone = RingtoneManager.getRingtone(context.applicationContext, sound(context))?.also {
            it.audioAttributes = attributes
            it.play()
        }
    }
}
