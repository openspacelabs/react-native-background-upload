package ai.openspace.backgroundupload

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities.NET_CAPABILITY_VALIDATED
import android.net.NetworkCapabilities.TRANSPORT_WIFI
import android.os.Build
import android.widget.RemoteViews
import androidx.core.app.NotificationCompat
import androidx.work.ForegroundInfo

internal enum class Connectivity { NoWifi, NoInternet, Ok }

@Synchronized
internal fun validateConnectivity(context: Context, wifiOnly: Boolean): Connectivity {
  val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
  val network = manager.activeNetwork
  val capabilities = manager.getNetworkCapabilities(network)

  val hasInternet = capabilities?.hasCapability(NET_CAPABILITY_VALIDATED) == true

  if (!wifiOnly) return if (hasInternet) Connectivity.Ok else Connectivity.NoInternet

  return if (hasInternet && capabilities?.hasTransport(TRANSPORT_WIFI) == true)
    Connectivity.Ok
  else
    Connectivity.NoWifi
}

internal fun ensureNotificationChannel(manager: NotificationManager, config: NotificationConfig) {
  if (manager.getNotificationChannel(config.notificationChannel) != null) return
  val channel = NotificationChannel(
    config.notificationChannel,
    "Uploads",
    NotificationManager.IMPORTANCE_LOW,
  )
  manager.createNotificationChannel(channel)
}

internal fun buildUploadNotification(
  context: Context,
  config: NotificationConfig,
  connectivity: Connectivity,
): Notification {
  val channel = config.notificationChannel
  val progress = UploadProgress.total()
  val progress2Decimals = "%.2f".format(progress)
  val title = when (connectivity) {
    Connectivity.NoWifi -> config.notificationTitleNoWifi
    Connectivity.NoInternet -> config.notificationTitleNoInternet
    Connectivity.Ok -> config.notificationTitle
  }

  val content = RemoteViews(context.packageName, R.layout.notification)
  content.setTextViewText(R.id.notification_title, title)
  content.setTextViewText(R.id.notification_progress, "${progress2Decimals}%")
  content.setProgressBar(R.id.notification_progress_bar, 100, progress.toInt(), false)

  return NotificationCompat.Builder(context, channel).run {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S)
      foregroundServiceBehavior = Notification.FOREGROUND_SERVICE_IMMEDIATE

    setSmallIcon(android.R.drawable.stat_sys_upload)
    setOngoing(true)
    setAutoCancel(false)
    setCustomContentView(content)
    setCustomBigContentView(content)
    setContentIntent(openAppIntent(context))
    build()
  }
}

internal fun uploadForegroundInfo(config: NotificationConfig, notification: Notification): ForegroundInfo {
  val id = config.systemNotificationId
  return if (Build.VERSION.SDK_INT > Build.VERSION_CODES.TIRAMISU)
    ForegroundInfo(id, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
  else
    ForegroundInfo(id, notification)
}

internal fun isForegroundStartDenied(error: Throwable): Boolean {
  if (Build.VERSION.SDK_INT < 31) return false
  return generateSequence(error) { it.cause }
    .any { it is android.app.ServiceStartNotAllowedException }
}

private fun openAppIntent(context: Context): PendingIntent? {
  val intent = Intent(context, NotificationReceiver::class.java)
  val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
  return PendingIntent.getBroadcast(context, "RNFileUpload-notification".hashCode(), intent, flags)
}
