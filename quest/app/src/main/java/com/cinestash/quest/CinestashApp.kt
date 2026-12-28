package com.cinestash.quest

import android.app.Application

class CinestashApp : Application() {
  override fun onCreate() {
    super.onCreate()
    NodeRunner.start(this)
  }
}
