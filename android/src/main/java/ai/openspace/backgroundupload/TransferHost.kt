package ai.openspace.backgroundupload

internal interface TransferHost {
  fun now(): Long

  suspend fun sleep(ms: Long)

  suspend fun send(request: TransferRequest, onProgress: (Long) -> Unit): UploadResponse

  fun connectivity(wifiOnly: Boolean): Connectivity

  suspend fun foreground(entry: QueueEntry)

  fun progressStarted(id: String, total: Long, sent: Long)

  fun progress(id: String, sent: Long, total: Long)

  fun progressEnded(id: String, completed: Boolean)

  fun attempt(event: AttemptEvent)

  fun stoppedByTimeout(): Boolean
}
