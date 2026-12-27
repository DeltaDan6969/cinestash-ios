package com.cinestash.quest

import android.annotation.SuppressLint
import android.graphics.Color
import android.os.Bundle
import android.util.Log
import android.view.Gravity
import android.view.View
import android.webkit.ConsoleMessage
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import org.json.JSONObject

/** The Cinestash screens (shared with the LG TV app) in a window. */
class MainActivity : ComponentActivity() {
  private lateinit var web: WebView
  private lateinit var splash: View
  private lateinit var splashText: TextView

  @SuppressLint("SetJavaScriptEnabled")
  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    WebView.setWebContentsDebuggingEnabled(BuildConfigFlags.debuggable(this))
    web = WebView(this).apply {
      setBackgroundColor(Color.BLACK)
      settings.javaScriptEnabled = true
      settings.domStorageEnabled = true
      settings.allowFileAccess = true
      settings.mediaPlaybackRequiresUserGesture = false
      settings.setSupportZoom(false)
      settings.builtInZoomControls = false
      settings.textZoom = 100
      isVerticalScrollBarEnabled = false
      isHorizontalScrollBarEnabled = false
      overScrollMode = View.OVER_SCROLL_NEVER
      addJavascriptInterface(Bridge(), "CSNative")
      webChromeClient = object : WebChromeClient() {
        override fun onConsoleMessage(m: ConsoleMessage): Boolean {
          Log.i("CinestashWeb", "${m.message()} (${m.sourceId()}:${m.lineNumber()})")
          return true
        }
      }
      webViewClient = object : WebViewClient() {
        override fun onPageFinished(view: WebView, url: String) {
          splash.visibility = View.GONE
          WebHost.pageReady()
        }
      }
    }
    WebHost.attach(web)
    splashText = TextView(this).apply { setTextColor(0xAAFFFFFF.toInt()); textSize = 18f; text = "Starting…"; gravity = Gravity.CENTER }
    splash = LinearLayout(this).apply {
      orientation = LinearLayout.VERTICAL
      gravity = Gravity.CENTER
      setBackgroundColor(Color.BLACK)
      addView(ImageView(this@MainActivity).apply { setImageResource(R.mipmap.ic_launcher) }, LinearLayout.LayoutParams(dp(96), dp(96)))
      addView(splashText, LinearLayout.LayoutParams(-2, -2).apply { topMargin = dp(20) })
    }
    setContentView(FrameLayout(this).apply {
      setBackgroundColor(Color.BLACK)
      addView(web, FrameLayout.LayoutParams(-1, -1))
      addView(splash, FrameLayout.LayoutParams(-1, -1))
    })

    onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
      override fun handleOnBackPressed() {
        web.evaluateJavascript("window.CSQuest ? CSQuest.back() : false", null)
      }
    })

    Thread {
      NodeRunner.start(applicationContext)
      val ok = NodeRunner.waitUntilReady()
      runOnUiThread {
        if (isDestroyed) return@runOnUiThread
        if (!ok) splashText.text = "The Cinestash service didn't start. Close the app and open it again."
        else if (savedInstanceState == null || web.url == null) {
          web.loadUrl("file:///android_asset/www/index.html?token=${NodeRunner.token}&platform=quest")
        }
      }
    }.start()
  }

  override fun onSaveInstanceState(outState: Bundle) {
    super.onSaveInstanceState(outState)
    web.saveState(outState)
  }

  override fun onDestroy() {
    WebHost.detach(web)
    web.destroy()
    super.onDestroy()
  }

  private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()

  /** What the Cinestash screens can ask of the app (window.CSNative). */
  inner class Bridge {
    @JavascriptInterface fun play(json: String) {
      val request = try { PlayRequest.parse(json) } catch (e: Exception) { Log.e("Cinestash", "Bad play request", e); return }
      runOnUiThread { Playback.open(this@MainActivity, request) }
    }

    @JavascriptInterface fun exit() = runOnUiThread { finishAndRemoveTask() }

    @JavascriptInterface fun info(): String = JSONObject()
      .put("platform", "quest")
      .put("version", packageManager.getPackageInfo(packageName, 0).versionName)
      .put("cinema", Playback.cinemaPreferred(this@MainActivity))
      .toString()

    @JavascriptInterface fun setCinema(on: Boolean) = Playback.setCinemaPreferred(this@MainActivity, on)
  }
}

object BuildConfigFlags {
  fun debuggable(activity: android.app.Activity) =
    (activity.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0
}
