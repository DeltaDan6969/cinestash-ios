package com.cinestash.quest

import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.annotation.OptIn
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView

/** Plays a video in the window, with the usual controls, sound and subtitle menus. */
@OptIn(UnstableApi::class)
class PlayerActivity : ComponentActivity() {
  private lateinit var player: ExoPlayer
  private lateinit var view: PlayerView
  private lateinit var title: TextView
  private lateinit var subtitle: TextView
  private lateinit var nextButton: Button
  private lateinit var ends: TextView
  private lateinit var message: TextView
  private var request: PlayRequest? = null
  private var switchingToCinema = false
  private val handler = Handler(Looper.getMainLooper())
  private val tick = object : Runnable {
    override fun run() { report("progress"); handler.postDelayed(this, 10_000) }
  }

  private val endsTick = object : Runnable {
    override fun run() { ends.text = Players.endsAt(this@PlayerActivity, player); handler.postDelayed(this, 1000) }
  }

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    player = Players.create(this)
    player.addListener(object : Player.Listener {
      override fun onPlaybackStateChanged(state: Int) {
        if (state == Player.STATE_READY) message.visibility = View.GONE
        if (state == Player.STATE_ENDED) {
          report("ended")
          if (request?.hasNext != true) finish()      // the screens start the next episode otherwise
        }
      }
      override fun onPlayerError(error: PlaybackException) {
        message.text = "This video couldn't play (${error.errorCodeName.removePrefix("ERROR_CODE_").lowercase().replace('_', ' ')})."
        message.visibility = View.VISIBLE
      }
    })

    view = PlayerView(this).apply {
      player = this@PlayerActivity.player
      setShowSubtitleButton(true)
      setShowNextButton(false)
      setShowPreviousButton(false)
      setShowFastForwardButton(true)
      setShowRewindButton(true)
      controllerShowTimeoutMs = 3500
      keepScreenOn = true
      resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
      setBackgroundColor(Color.BLACK)
    }

    title = TextView(this).apply { setTextColor(Color.WHITE); textSize = 22f; paint.isFakeBoldText = true; maxLines = 1 }
    subtitle = TextView(this).apply { setTextColor(0xB3FFFFFF.toInt()); textSize = 15f; maxLines = 1 }
    ends = TextView(this).apply { setTextColor(Color.WHITE); textSize = 15f; maxLines = 1 }
    nextButton = pill("Next episode") { report("next") }
    val cinema = pill("Cinema mode") { openCinema() }
    val top = LinearLayout(this).apply {
      orientation = LinearLayout.HORIZONTAL
      gravity = Gravity.CENTER_VERTICAL
      setPadding(dp(28), dp(18), dp(28), dp(28))
      background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM, intArrayOf(0xCC000000.toInt(), 0x00000000))
      addView(LinearLayout(this@PlayerActivity).apply {
        orientation = LinearLayout.VERTICAL
        addView(subtitle)
        addView(title)
      }, LinearLayout.LayoutParams(0, -2, 1f))
      addView(ends, LinearLayout.LayoutParams(-2, -2).apply { rightMargin = dp(16) })
      addView(nextButton)
      addView(cinema, LinearLayout.LayoutParams(-2, -2).apply { leftMargin = dp(12) })
    }
    view.setControllerVisibilityListener(PlayerView.ControllerVisibilityListener { top.visibility = it })

    message = TextView(this).apply {
      setTextColor(Color.WHITE); textSize = 18f; gravity = Gravity.CENTER; visibility = View.GONE
      setPadding(dp(40), dp(20), dp(40), dp(20))
    }

    setContentView(FrameLayout(this).apply {
      setBackgroundColor(Color.BLACK)
      addView(view, FrameLayout.LayoutParams(-1, -1))
      addView(top, FrameLayout.LayoutParams(-1, -2, Gravity.TOP))
      addView(message, FrameLayout.LayoutParams(-1, -2, Gravity.CENTER))
    })
    load(intent)
  }

  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    setIntent(intent)
    load(intent)
  }

  private fun load(intent: Intent) {
    val json = intent.getStringExtra(Playback.EXTRA_REQUEST) ?: return finish()
    val next = PlayRequest.parse(json)
    if (request != null && request?.key != next.key) report("progress")
    request = next
    title.text = next.title
    subtitle.text = next.subtitle
    subtitle.visibility = if (next.subtitle.isEmpty()) View.GONE else View.VISIBLE
    nextButton.visibility = if (next.hasNext) View.VISIBLE else View.GONE
    message.visibility = View.GONE
    Players.load(player, next)
    view.showController()
  }

  private fun openCinema() {
    val r = request ?: return
    switchingToCinema = true
    report("progress")
    Playback.setCinemaPreferred(this, true)
    Playback.open(this, r.withResume(player.currentPosition), cinema = true)
    finish()
  }

  private fun report(type: String) {
    val r = request ?: return
    Playback.report(type, r.key, player.currentPosition, player.duration)
  }

  override fun onStart() { super.onStart(); handler.post(tick); handler.post(endsTick) }

  override fun onStop() {
    handler.removeCallbacks(tick)
    handler.removeCallbacks(endsTick)
    report("progress")
    player.pause()
    super.onStop()
  }

  override fun onDestroy() {
    if (!switchingToCinema) report("closed")
    player.release()
    super.onDestroy()
  }

  private fun pill(text: String, onClick: () -> Unit) = Button(this).apply {
    this.text = text
    isAllCaps = false
    textSize = 15f
    setTextColor(Color.WHITE)
    background = GradientDrawable().apply { cornerRadius = dp(22).toFloat(); setColor(0x33FFFFFF) }
    setPadding(dp(22), dp(8), dp(22), dp(8))
    minHeight = 0; minimumHeight = 0
    setOnClickListener { onClick() }
  }

  private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()
}
