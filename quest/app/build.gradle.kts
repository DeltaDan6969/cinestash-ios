import java.util.Properties

plugins {
  id("com.android.application")
}

// The web screens and the background service are shared with the LG TV app (../webos).
// This task copies them into the app, adds the Quest's own script and styles, and writes
// js/config.js with the TMDB key from the environment (TMDB_KEY), so the key never goes in git.
abstract class PrepareWebAssets : DefaultTask() {
  @get:InputDirectory abstract val webDir: DirectoryProperty
  @get:InputDirectory abstract val questWebDir: DirectoryProperty
  @get:Input @get:Optional abstract val tmdbKey: Property<String>
  @get:OutputDirectory abstract val outputDir: DirectoryProperty

  @TaskAction
  fun run() {
    val out = outputDir.get().asFile
    out.deleteRecursively()
    val web = webDir.get().asFile
    val www = File(out, "www")
    listOf("index.html", "icon.png", "largeIcon.png", "splash.png").forEach { name ->
      File(web, name).takeIf { it.exists() }?.copyTo(File(www, name), overwrite = true)
    }
    File(web, "css").copyRecursively(File(www, "css"), overwrite = true)
    File(web, "js").copyRecursively(File(www, "js"), overwrite = true)
    File(web, "img").copyRecursively(File(www, "img"), overwrite = true)
    val quest = questWebDir.get().asFile
    File(quest, "quest.js").copyTo(File(www, "js/quest.js"), overwrite = true)
    File(quest, "quest.css").copyTo(File(www, "css/quest.css"), overwrite = true)
    val key = tmdbKey.orNull?.trim().orEmpty()
    File(www, "js/config.js").writeText(
      if (key.isNotEmpty()) "CS.defaultTmdbKey = \"$key\";\n" else "// No built-in TMDB key.\n")
    val index = File(www, "index.html")
    var html = index.readText()
    html = html.replace("<link rel=\"stylesheet\" href=\"css/app.css\">",
      "<link rel=\"stylesheet\" href=\"css/app.css\">\n  <link rel=\"stylesheet\" href=\"css/quest.css\">")
    html = html.replace("<script src=\"js/app.js\"></script>",
      "<script src=\"js/quest.js\"></script>\n  <script src=\"js/app.js\"></script>")
    require(html.contains("js/quest.js") && html.contains("css/quest.css")) { "index.html changed: can't add the Quest files" }
    index.writeText(html)
    File(web, "services/com.cinestash.tv.service").copyRecursively(File(out, "nodejs-project"), overwrite = true)
  }
}

val prepareWeb = tasks.register<PrepareWebAssets>("prepareWebAssets") {
  webDir.set(rootProject.layout.projectDirectory.dir("../webos"))
  questWebDir.set(rootProject.layout.projectDirectory.dir("web"))
  tmdbKey.set(providers.environmentVariable("TMDB_KEY"))
  outputDir.set(layout.buildDirectory.dir("generated/webAssets"))
}

val signing = Properties().apply {
  val f = rootProject.file("keystore.properties")
  if (f.exists()) f.inputStream().use { load(it) }
}

android {
  namespace = "com.cinestash.quest"
  compileSdk { version = release(36) { minorApiLevel = 1 } }
  ndkVersion = "29.0.14206865"

  defaultConfig {
    applicationId = "com.cinestash.quest"
    minSdk = 32          // Quest 3 runs Horizon OS on Android 12L or newer
    targetSdk = 34       // Horizon OS supports up to Android 14
    versionCode = 3
    versionName = "1.0.2"
    ndk { abiFilters += "arm64-v8a" }
    externalNativeBuild { cmake { arguments += "-DANDROID_STL=c++_shared" } }
  }

  signingConfigs {
    create("sideload") {
      // Made by build.sh on the first build and kept out of git. Keep it: every later version
      // must be signed with the same key, or the Quest won't install it over the old one.
      storeFile = rootProject.file(signing.getProperty("storeFile", "cinestash-quest.keystore"))
      storePassword = signing.getProperty("storePassword")
      keyAlias = signing.getProperty("keyAlias", "cinestash")
      keyPassword = signing.getProperty("keyPassword")
    }
  }

  buildTypes {
    release {
      isMinifyEnabled = false
      signingConfig = signingConfigs.getByName("sideload")
    }
  }

  externalNativeBuild { cmake { path = file("src/main/cpp/CMakeLists.txt"); version = "3.31.6" } }

  sourceSets { getByName("main") { jniLibs.directories += "libnode/bin" } }

  packaging {
    jniLibs {
      useLegacyPackaging = true          // keeps the APK small: Node.js alone is 60 MB unpacked
      pickFirsts += "**/libc++_shared.so"
    }
    resources { excludes += setOf("META-INF/*.kotlin_module", "META-INF/LICENSE*", "META-INF/NOTICE*") }
  }

  compileOptions {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
  }
  dependenciesInfo { includeInApk = false; includeInBundle = false }
}

androidComponents {
  onVariants { variant ->
    variant.sources.assets?.addGeneratedSourceDirectory(prepareWeb, PrepareWebAssets::outputDir)
  }
}

dependencies {
  val media3 = "1.9.0"
  implementation("androidx.media3:media3-exoplayer:$media3")
  implementation("androidx.media3:media3-ui:$media3")
  // FFmpeg sound decoders (Dolby Digital, Dolby Digital Plus, DTS, TrueHD...): the Quest has none.
  implementation("org.jellyfin.media3:media3-ffmpeg-decoder:1.9.0+1")
  implementation("androidx.activity:activity:1.10.1")
  implementation("androidx.webkit:webkit:1.12.1")
  // Cinema mode (Meta Spatial SDK)
  val spatial = "0.15.0"
  implementation("com.meta.spatial:meta-spatial-sdk:$spatial")
  implementation("com.meta.spatial:meta-spatial-sdk-toolkit:$spatial")
  implementation("com.meta.spatial:meta-spatial-sdk-vr:$spatial")
}
