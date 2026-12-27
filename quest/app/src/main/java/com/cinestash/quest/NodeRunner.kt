package com.cinestash.quest

import android.content.Context
import android.system.Os
import android.util.Log
import java.io.File
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.security.SecureRandom

/**
 * Runs the Cinestash background service (the same Node.js code as the LG TV app) inside the app.
 * It lists the cloud folders and passes videos to the players on http://127.0.0.1:9310, and every
 * request must carry [token], so other apps on the headset can't use it.
 */
object NodeRunner {
  const val PORT = 9310
  private const val TAG = "CinestashNode"

  val token: String = ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }

  @Volatile private var started = false

  @JvmStatic private external fun startNode(args: Array<String>): Int

  @Synchronized
  fun start(context: Context) {
    if (started) return
    started = true
    val dir = unpack(context)
    Os.setenv("CINESTASH_TOKEN", token, true)
    Os.setenv("CINESTASH_LAN", lanAddresses().joinToString(","), true)
    Os.setenv("TMPDIR", context.cacheDir.path, true)
    Os.setenv("HOME", context.filesDir.path, true)
    // Node needs a big stack; Android's default thread stack is too small for it.
    Thread(null, {
      try {
        System.loadLibrary("node")
        System.loadLibrary("nodestart")
        val code = startNode(arrayOf("node", File(dir, "service.js").path))
        Log.e(TAG, "The service stopped ($code)")
      } catch (t: Throwable) {
        Log.e(TAG, "Couldn't start the service", t)
      }
    }, "cinestash-node", 64L * 1024 * 1024).start()
  }

  /** Waits until the service answers, up to [timeoutMs]. Call off the main thread. */
  fun waitUntilReady(timeoutMs: Long = 20_000): Boolean {
    val end = System.currentTimeMillis() + timeoutMs
    while (System.currentTimeMillis() < end) {
      try {
        Socket().use { it.connect(InetSocketAddress("127.0.0.1", PORT), 300); return true }
      } catch (_: Exception) {
        Thread.sleep(150)
      }
    }
    return false
  }

  /** Copies the service from the app's assets to its files folder when the app has changed. */
  private fun unpack(context: Context): File {
    val dir = File(context.filesDir, "nodejs-project")
    val info = context.packageManager.getPackageInfo(context.packageName, 0)
    val stamp = "${info.longVersionCode}-${info.lastUpdateTime}"
    val stampFile = File(dir, ".stamp")
    if (stampFile.exists() && stampFile.readText() == stamp) return dir
    dir.deleteRecursively()
    copyAssets(context, "nodejs-project", dir)
    stampFile.writeText(stamp)
    return dir
  }

  private fun copyAssets(context: Context, path: String, to: File) {
    val names = context.assets.list(path).orEmpty()
    if (names.isEmpty()) {
      to.parentFile?.mkdirs()
      context.assets.open(path).use { input -> to.outputStream().use { input.copyTo(it) } }
      return
    }
    to.mkdirs()
    names.forEach { copyAssets(context, "$path/$it", File(to, it)) }
  }

  /** The headset's Wi-Fi addresses, for the "Add from my iPhone" QR code. */
  private fun lanAddresses(): List<String> = try {
    NetworkInterface.getNetworkInterfaces().toList()
      .filter { it.isUp && !it.isLoopback }
      .flatMap { it.inetAddresses.toList() }
      .filterIsInstance<Inet4Address>()
      .map { it.hostAddress.orEmpty() }
      .filter { it.isNotEmpty() }
  } catch (_: Exception) {
    emptyList()
  }
}
