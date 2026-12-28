package com.cinestash.quest

import android.os.Handler
import android.os.Looper
import android.webkit.WebView
import org.json.JSONObject
import java.lang.ref.WeakReference

/** Sends player events to the Cinestash screens in the main window, queueing them until it's ready. */
object WebHost {
  private val main = Handler(Looper.getMainLooper())
  private var view: WeakReference<WebView>? = null
  private var ready = false
  private val pending = ArrayList<String>()

  fun attach(webView: WebView) { view = WeakReference(webView); ready = false }

  fun pageReady() = main.post {
    ready = true
    val queued = ArrayList(pending)
    pending.clear()
    queued.forEach { run(it) }
  }

  fun detach(webView: WebView) {
    if (view?.get() === webView) { view = null; ready = false }
  }

  fun playerEvent(event: JSONObject) = run("window.CS && CS.player && CS.player.native && CS.player.native($event);")

  fun run(script: String) = main.post {
    val v = view?.get()
    if (v != null && ready) v.evaluateJavascript(script, null) else pending.add(script)
  }
}
