package ai.openspace.backgroundupload

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class NotificationReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context?, intent: Intent?) {
    context ?: return
    val packageName = context.packageName
    val launchIntent = context.packageManager.getLaunchIntentForPackage(packageName)
    context.startActivity(launchIntent)
    EventReporter.notification()
  }
}
