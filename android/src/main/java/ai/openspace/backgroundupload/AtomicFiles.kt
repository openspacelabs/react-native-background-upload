package ai.openspace.backgroundupload

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption

internal object AtomicFiles {
  const val TMP_SUFFIX = ".tmp"

  fun tmpFor(target: File) = File(target.parentFile, target.name + TMP_SUFFIX)

  fun writeAtomically(target: File, write: (FileOutputStream) -> Unit) {
    val parent = target.parentFile ?: throw IOException("no parent directory for ${target.path}")
    if (!parent.isDirectory) Files.createDirectories(parent.toPath())
    val tmp = tmpFor(target)
    try {
      FileOutputStream(tmp).use { out ->
        write(out)
        out.flush()
        out.fd.sync()
      }
      Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
    } catch (error: Throwable) {
      tmp.delete()
      throw error
    }
    syncDirectory(parent)
  }

  fun writeText(target: File, text: String) =
    writeAtomically(target) { it.write(text.toByteArray(Charsets.UTF_8)) }

  fun syncDirectory(dir: File) {
    runCatching {
      FileChannel.open(dir.toPath(), StandardOpenOption.READ).use { it.force(true) }
    }
  }
}
