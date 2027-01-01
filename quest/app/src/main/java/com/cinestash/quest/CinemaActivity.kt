package com.cinestash.quest

import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.SeekBar
import android.widget.TextView
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.text.CueGroup
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.CaptionStyleCompat
import androidx.media3.ui.SubtitleView
import com.meta.spatial.core.Color4
import com.meta.spatial.core.Entity
import com.meta.spatial.core.Pose
import com.meta.spatial.core.Quaternion
import com.meta.spatial.core.SpatialFeature
import com.meta.spatial.core.Vector3
import com.meta.spatial.runtime.ReferenceSpace
import com.meta.spatial.toolkit.AppSystemActivity
import com.meta.spatial.toolkit.Box
import com.meta.spatial.toolkit.DpPerMeterDisplayOptions
import com.meta.spatial.toolkit.Grabbable
import com.meta.spatial.toolkit.GrabbableType
import com.meta.spatial.toolkit.Material
import com.meta.spatial.toolkit.MediaPanelRenderOptions
import com.meta.spatial.toolkit.MediaPanelSettings
import com.meta.spatial.toolkit.Mesh
import com.meta.spatial.toolkit.Panel
import com.meta.spatial.toolkit.PanelRegistration
import com.meta.spatial.toolkit.PixelDisplayOptions
import com.meta.spatial.toolkit.QuadShapeOptions
import com.meta.spatial.toolkit.Scale
import com.meta.spatial.toolkit.Transform
import com.meta.spatial.toolkit.UIPanelSettings
import com.meta.spatial.toolkit.VideoSurfacePanelRegistration
import com.meta.spatial.toolkit.ViewPanelRegistration
import com.meta.spatial.vr.VRFeature

/**
 * Cinema mode: the video on a big screen in a dark cinema (or in your own room with passthrough),
 * with a control panel in front of you that you can grab and move.
 */
@OptIn(UnstableApi::class)
class CinemaActivity : AppSystemActivity() {
  private lateinit var player: ExoPlayer
  private var request: PlayRequest? = null
  private var leaving = false          // switching to the window player: don't report "closed"
  private val handler = Handler(Looper.getMainLooper())

  private var screen: Entity? = null
  private var captions: Entity? = null
  private val room = ArrayList<Entity>()
  private var aspect = 16f / 9f
  private var size = 1
  private var ownRoom = false

  // Control panel views
  private var titleView: TextView? = null
  private var timeView: TextView? = null
  private var seek: SeekBar? = null
  private var playButton: Button? = null
  private var soundButton: Button? = null
  private var subsButton: Button? = null
  private var nextButton: Button? = null
  private var sizeButton: Button? = null
  private var roomButton: Button? = null
  private var statusView: TextView? = null
  private var subtitleView: SubtitleView? = null
  private var seeking = false

  private val tick = object : Runnable {
    override fun run() { refresh(); handler.postDelayed(this, 500) }
  }
  private val save = object : Runnable {
    override fun run() { report("progress"); handler.postDelayed(this, 10_000) }
  }

  override fun registerFeatures(): List<SpatialFeature> = listOf(VRFeature(this))

  override fun onCreate(savedInstanceState: Bundle?) {
    // The player has to exist before the panels: the screen panel hands it its surface.
    player = Players.create(this)
    val prefs = Playback.prefs(this)
    size = prefs.getInt("cinemaSize", 1).coerceIn(0, SIZES.size - 1)
    ownRoom = prefs.getBoolean("cinemaOwnRoom", false)
    super.onCreate(savedInstanceState)
    player.addListener(object : Player.Listener {
      override fun onVideoSizeChanged(v: VideoSize) {
        if (v.width > 0 && v.height > 0) {
          aspect = v.width * v.pixelWidthHeightRatio / v.height
          placeScreen()
        }
      }
      override fun onCues(cueGroup: CueGroup) { subtitleView?.setCues(cueGroup.cues) }
      override fun onPlaybackStateChanged(state: Int) {
        if (state == Player.STATE_READY) status(null)
        if (state == Player.STATE_BUFFERING) status("Loading…")
        if (state == Player.STATE_ENDED) {
          report("ended")
          if (request?.hasNext != true) status("The end")
        }
      }
      override fun onPlayerError(error: PlaybackException) {
        status("This video couldn't play (${error.errorCodeName.removePrefix("ERROR_CODE_").lowercase().replace('_', ' ')}).")
      }
    })
    load(intent)
  }

  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    setIntent(intent)
    load(intent)
  }

  private fun load(intent: Intent) {
    val json = intent.getStringExtra(Playback.EXTRA_REQUEST) ?: return
    val next = PlayRequest.parse(json)
    if (request != null && request?.key != next.key) report("progress")
    request = next
    titleView?.text = listOf(next.subtitle, next.title).filter { it.isNotEmpty() }.joinToString("  ·  ")
    nextButton?.visibility = if (next.hasNext) View.VISIBLE else View.GONE
    Players.load(player, next)
  }

  override fun registerPanels(): List<PanelRegistration> = listOf(
    VideoSurfacePanelRegistration(
      R.id.cinema_screen,
      surfaceConsumer = { _, surface -> player.setVideoSurface(surface) },
      settingsCreator = {
        MediaPanelSettings(
          shape = QuadShapeOptions(width = BASE_WIDTH, height = BASE_WIDTH * 9f / 16f),
          display = PixelDisplayOptions(width = 1920, height = 1080),
          rendering = MediaPanelRenderOptions(),
        )
      },
    ),
    ViewPanelRegistration(
      R.id.cinema_captions,
      dynamicViewCreator = { _, ctx -> buildCaptions(ctx) },
      settingsCreator = { UIPanelSettings(shape = QuadShapeOptions(width = BASE_WIDTH, height = BASE_WIDTH * 0.2f), display = DpPerMeterDisplayOptions(dpPerMeter = 400f)) },
    ),
    ViewPanelRegistration(
      R.id.cinema_controls,
      dynamicViewCreator = { _, ctx -> buildControls(ctx) },
      settingsCreator = { UIPanelSettings(shape = QuadShapeOptions(width = 1.2f, height = 0.36f), display = DpPerMeterDisplayOptions(dpPerMeter = 900f)) },
    ),
  )

  override fun onSceneReady() {
    super.onSceneReady()
    scene.setReferenceSpace(ReferenceSpace.LOCAL_FLOOR)
    scene.setLightingEnvironment(
      ambientColor = Vector3(0.5f),
      sunColor = Vector3(0.1f),
      sunDirection = -Vector3(1f, 3f, -2f),
      environmentIntensity = 0.3f,
    )
    scene.setViewOrigin(0f, 0f, 0f, 0f)
    screen = Entity.create(listOf(Panel(R.id.cinema_screen), Transform(Pose(Vector3(0f, 2f, 6f))), Scale(Vector3(1f))))
    captions = Entity.create(listOf(Panel(R.id.cinema_captions), Transform(Pose(Vector3(0f, 1.2f, 5.9f))), Scale(Vector3(1f))))
    Entity.create(listOf(
      Panel(R.id.cinema_controls),
      Transform(Pose(Vector3(0f, 0.8f, 0.85f), Quaternion(-30f, 0f, 0f))),
      Grabbable(type = GrabbableType.PIVOT_Y),
    ))
    applyRoom()
    placeScreen()
  }

  // MARK: The room and the screen

  private fun applyRoom() {
    room.forEach { it.destroy() }
    room.clear()
    scene.enablePassthrough(ownRoom)
    if (ownRoom) return
    val wall = Color4(0.035f, 0.03f, 0.045f, 1f)
    val carpet = Color4(0.10f, 0.025f, 0.035f, 1f)
    val seat = Color4(0.22f, 0.04f, 0.06f, 1f)
    val stage = Color4(0.05f, 0.045f, 0.06f, 1f)
    fun box(min: Vector3, max: Vector3, color: Color4) {
      room.add(Entity.create(listOf(
        Mesh(Uri.parse("mesh://box")),
        Box(min, max),
        Material(baseColor = color, unlit = true),
        Transform(Pose(Vector3(0f))),
      )))
    }
    box(Vector3(-8f, -0.05f, -4f), Vector3(8f, 0f, 12f), carpet)               // floor
    box(Vector3(-8f, 9f, -4f), Vector3(8f, 9.05f, 12f), wall)                   // ceiling
    box(Vector3(-8.05f, 0f, -4f), Vector3(-8f, 9f, 12f), wall)                  // left wall
    box(Vector3(8f, 0f, -4f), Vector3(8.05f, 9f, 12f), wall)                    // right wall
    box(Vector3(-8f, 0f, -4.05f), Vector3(8f, 9f, -4f), wall)                   // back wall
    box(Vector3(-8f, 0f, 12f), Vector3(8f, 9f, 12.05f), Color4(0.02f, 0.02f, 0.025f, 1f)) // screen wall
    box(Vector3(-6f, 0f, 10.6f), Vector3(6f, 0.6f, 12f), stage)                 // stage under the screen
    // Rows of seats in front of you, low enough to see over.
    for (row in 0..2) {
      val z = 1.6f + row * 1.25f
      for (i in -3..3) {
        val x = i * 0.75f
        box(Vector3(x - 0.3f, 0f, z - 0.3f), Vector3(x + 0.3f, 0.45f, z + 0.3f), seat)       // seat
        box(Vector3(x - 0.3f, 0.45f, z + 0.18f), Vector3(x + 0.3f, 0.85f, z + 0.3f), seat)   // back
      }
    }
    // Seats beside you.
    for (x in listOf(-0.75f, 0.75f)) {
      box(Vector3(x - 0.3f, 0f, -0.3f), Vector3(x + 0.3f, 0.45f, 0.3f), seat)
      box(Vector3(x - 0.3f, 0.45f, -0.42f), Vector3(x + 0.3f, 0.95f, -0.3f), seat)
    }
  }

  /** Sizes the screen for the chosen size and the video's shape (wide films get a wider screen). */
  private fun placeScreen() {
    val s = SIZES[size]
    val width = if (aspect >= 16f / 9f) s.width else s.width * aspect / (16f / 9f)
    val height = width / aspect
    val bottom = if (ownRoom) 0.9f else 1.0f
    val centreY = bottom + height / 2f
    val distance = if (ownRoom) s.distance * 0.8f else s.distance
    screen?.setComponent(Transform(Pose(Vector3(0f, centreY, distance))))
    screen?.setComponent(Scale(Vector3(width / BASE_WIDTH, height / (BASE_WIDTH * 9f / 16f), 1f)))
    val k = width / BASE_WIDTH
    captions?.setComponent(Transform(Pose(Vector3(0f, bottom + BASE_WIDTH * 0.1f * k, distance - 0.05f))))
    captions?.setComponent(Scale(Vector3(k)))
    sizeButton?.text = "Screen: ${s.name}"
    roomButton?.text = if (ownRoom) "Room: yours" else "Room: cinema"
  }

  // MARK: Panels

  private fun buildCaptions(ctx: Context): View = SubtitleView(ctx).apply {
    setApplyEmbeddedStyles(true)
    setFractionalTextSize(0.16f)
    setStyle(CaptionStyleCompat(Color.WHITE, 0x99000000.toInt(), Color.TRANSPARENT, CaptionStyleCompat.EDGE_TYPE_DROP_SHADOW, Color.BLACK, null))
    setBottomPaddingFraction(0.05f)
    subtitleView = this
  }

  private fun buildControls(ctx: Context): View {
    fun button(text: String, onClick: (Button) -> Unit) = Button(ctx).apply {
      this.text = text
      isAllCaps = false
      textSize = 15f
      setTextColor(Color.WHITE)
      background = GradientDrawable().apply { cornerRadius = 40f; setColor(0x33FFFFFF) }
      setPadding(26, 10, 26, 10)
      minHeight = 0; minimumHeight = 0; minWidth = 0; minimumWidth = 0
      setOnClickListener { onClick(this) }
    }
    fun row(vararg views: View) = LinearLayout(ctx).apply {
      orientation = LinearLayout.HORIZONTAL
      gravity = Gravity.CENTER
      views.forEach { addView(it, LinearLayout.LayoutParams(-2, -2).apply { setMargins(6, 6, 6, 6) }) }
    }
    val title = TextView(ctx).apply { setTextColor(Color.WHITE); textSize = 19f; paint.isFakeBoldText = true; maxLines = 1; gravity = Gravity.CENTER }
    val status = TextView(ctx).apply { setTextColor(0xFFFFB199.toInt()); textSize = 14f; gravity = Gravity.CENTER; visibility = View.GONE }
    val time = TextView(ctx).apply { setTextColor(0xCCFFFFFF.toInt()); textSize = 14f }
    val bar = SeekBar(ctx).apply {
      max = 1000
      setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
        override fun onProgressChanged(sb: SeekBar, p: Int, fromUser: Boolean) {
          if (fromUser && player.duration > 0) time.text = "${Players.time(player.duration * p / 1000)} / ${Players.time(player.duration)}"
        }
        override fun onStartTrackingTouch(sb: SeekBar) { seeking = true }
        override fun onStopTrackingTouch(sb: SeekBar) {
          seeking = false
          if (player.duration > 0) player.seekTo(player.duration * sb.progress / 1000)
        }
      })
    }
    val play = button("Pause") { player.playWhenReady = !player.playWhenReady; refresh() }
    val sound = button("Sound") { it.text = "Sound: " + Players.nextAudio(player) }
    val subs = button("Subtitles") { it.text = "Subtitles: " + Players.nextText(player) }
    val next = button("Next episode") { report("next") }
    val sizeB = button("Screen") {
      size = (size + 1) % SIZES.size
      Playback.prefs(this).edit().putInt("cinemaSize", size).apply()
      placeScreen()
    }
    val roomB = button("Room") {
      ownRoom = !ownRoom
      Playback.prefs(this).edit().putBoolean("cinemaOwnRoom", ownRoom).apply()
      applyRoom()
      placeScreen()
    }
    val window = button("Window") { toWindow() }
    val close = button("Close") { closeCinema() }

    titleView = title; timeView = time; seek = bar; playButton = play; soundButton = sound
    subsButton = subs; nextButton = next; sizeButton = sizeB; roomButton = roomB; statusView = status
    request?.let { r ->
      title.text = listOf(r.subtitle, r.title).filter { it.isNotEmpty() }.joinToString("  ·  ")
      next.visibility = if (r.hasNext) View.VISIBLE else View.GONE
    }
    placeScreen()

    val seekRow = LinearLayout(ctx).apply {
      orientation = LinearLayout.HORIZONTAL
      gravity = Gravity.CENTER_VERTICAL
      addView(bar, LinearLayout.LayoutParams(0, -2, 1f))
      addView(time, LinearLayout.LayoutParams(-2, -2).apply { leftMargin = 12 })
    }
    return LinearLayout(ctx).apply {
      orientation = LinearLayout.VERTICAL
      gravity = Gravity.CENTER
      setPadding(28, 18, 28, 18)
      background = GradientDrawable().apply { cornerRadius = 48f; setColor(0xE6141218.toInt()) }
      addView(title)
      addView(status)
      addView(seekRow, LinearLayout.LayoutParams(-1, -2).apply { topMargin = 6 })
      addView(row(button("−10 s") { player.seekBack() }, play, button("+30 s") { player.seekForward() }, sound, subs, next))
      addView(row(sizeB, roomB, window, close))
    }
  }

  private fun refresh() {
    playButton?.text = if (player.playWhenReady) "Pause" else "Play"
    val d = player.duration
    if (!seeking && d > 0) {
      seek?.progress = (player.currentPosition * 1000 / d).toInt()
      timeView?.text = "${Players.time(player.currentPosition)} / ${Players.time(d)}  ·  ${Players.endsAt(this, player)}"
    }
    if (soundButton?.text == "Sound") soundButton?.text = "Sound: " + Players.currentLabel(player, C.TRACK_TYPE_AUDIO)
    if (subsButton?.text == "Subtitles") subsButton?.text = "Subtitles: " + Players.currentLabel(player, C.TRACK_TYPE_TEXT)
  }

  private fun status(text: String?) {
    statusView?.text = text.orEmpty()
    statusView?.visibility = if (text == null) View.GONE else View.VISIBLE
  }

  // MARK: Leaving

  private fun toWindow() {
    val r = request ?: return
    leaving = true
    report("progress")
    Playback.setCinemaPreferred(this, false)
    startActivity(Intent(this, PlayerActivity::class.java)
      .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
      .putExtra(Playback.EXTRA_REQUEST, r.withResume(player.currentPosition).toJson()))
    finish()
  }

  private fun closeCinema() {
    startActivity(Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    finish()
  }

  @Deprecated("Back closes Cinema mode")
  override fun onBackPressed() = closeCinema()

  private fun report(type: String) {
    val r = request ?: return
    Playback.report(type, r.key, player.currentPosition, player.duration)
  }

  override fun onResume() {
    super.onResume()
    handler.post(tick)
    handler.postDelayed(save, 10_000)
  }

  override fun onPause() {
    handler.removeCallbacks(tick)
    handler.removeCallbacks(save)
    report("progress")
    player.pause()
    super.onPause()
  }

  override fun onDestroy() {
    if (!leaving) report("closed")
    player.release()
    super.onDestroy()
  }

  private data class ScreenSize(val name: String, val width: Float, val distance: Float)

  companion object {
    private const val BASE_WIDTH = 4.8f
    private val SIZES = listOf(
      ScreenSize("medium", 4.8f, 5f),
      ScreenSize("large", 7.2f, 7f),
      ScreenSize("huge", 10f, 9.5f),
    )
  }
}
