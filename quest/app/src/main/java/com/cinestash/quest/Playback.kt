package com.cinestash.quest

import android.content.Context
import android.content.Intent
import org.json.JSONArray
import org.json.JSONObject

/** One video to play, as the Cinestash screens describe it. */
data class PlayRequest(
  val key: String,
  val url: String,
  val title: String,
  val subtitle: String,
  val resumeMs: Long,
  val hasNext: Boolean,
  val subs: List<SubFile>,
) {
  data class SubFile(val url: String, val name: String, val ext: String)

  fun toJson(): String = JSONObject()
    .put("key", key).put("url", url).put("title", title).put("subtitle", subtitle)
    .put("resume", resumeMs / 1000.0).put("hasNext", hasNext)
    .put("subs", JSONArray().apply { subs.forEach { put(JSONObject().put("url", it.url).put("name", it.name).put("ext", it.ext)) } })
    .toString()

  fun withResume(ms: Long) = copy(resumeMs = ms)

  companion object {
    fun parse(json: String): PlayRequest {
      val o = JSONObject(json)
      val subs = o.optJSONArray("subs") ?: JSONArray()
      return PlayRequest(
        key = o.getString("key"),
        url = o.getString("url"),
        title = o.optString("title"),
        subtitle = o.optString("subtitle"),
        resumeMs = (o.optDouble("resume", 0.0) * 1000).toLong(),
        hasNext = o.optBoolean("hasNext"),
        subs = (0 until subs.length()).map { i ->
          val s = subs.getJSONObject(i)
          SubFile(s.getString("url"), s.optString("name", "Subtitles"), s.optString("ext", "srt"))
        },
      )
    }
  }
}

/** Opens videos in the window player or in Cinema mode (whichever was used last) and reports back. */
object Playback {
  const val EXTRA_REQUEST = "request"
  private const val PREFS = "player"

  fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

  fun cinemaPreferred(context: Context) = prefs(context).getBoolean("cinema", false)

  fun setCinemaPreferred(context: Context, on: Boolean) = prefs(context).edit().putBoolean("cinema", on).apply()

  fun open(context: Context, request: PlayRequest, cinema: Boolean = cinemaPreferred(context)) {
    val intent = if (cinema) {
      Intent(context, CinemaActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    } else {
      Intent(context, PlayerActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
        .apply { if (context !is android.app.Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) }
    }
    context.startActivity(intent.putExtra(EXTRA_REQUEST, request.toJson()))
  }

  /** progress, ended, next or closed, with the position and length in milliseconds. */
  fun report(type: String, key: String, positionMs: Long, durationMs: Long) {
    if (positionMs < 0 || durationMs <= 0) {
      if (type == "progress") return
    }
    WebHost.playerEvent(JSONObject()
      .put("type", type).put("key", key)
      .put("t", positionMs.coerceAtLeast(0) / 1000.0)
      .put("d", durationMs.coerceAtLeast(0) / 1000.0))
  }
}
