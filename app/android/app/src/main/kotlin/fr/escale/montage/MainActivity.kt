package fr.escale.montage

import android.app.Activity
import android.Manifest
import android.content.Intent
import android.os.Build
import android.content.pm.PackageManager
import android.media.MediaPlayer
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** Canaux Flutter ↔ moteur natif : décodage, fichiers, préparation des photos, rendu Media3. */
class MainActivity : FlutterActivity() {
    private val worker = Executors.newSingleThreadExecutor()
    private val previews = Executors.newSingleThreadExecutor()
    private var player: MediaPlayer? = null
    private var playerUri: String? = null
    private val main = Handler(Looper.getMainLooper())
    private var pendingPick: MethodChannel.Result? = null
    private var progressSink: EventChannel.EventSink? = null
    private lateinit var engine: Engine

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        engine = Engine(applicationContext)
        val version = try {
            packageManager.getPackageInfo(packageName, 0).versionName ?: ""
        } catch (_: Exception) {
            ""
        }
        CrashLog.install(applicationContext, version)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        EventChannel(messenger, "montage/progress").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                progressSink = events
            }

            override fun onCancel(arguments: Any?) {
                progressSink = null
            }
        })
        MethodChannel(messenger, "montage/engine").setMethodCallHandler { call, result ->
            when (call.method) {
                "pickMusic" -> pickMusic(result)
                "lastCrash" -> result.success(CrashLog.take(applicationContext))
                "decodeAudio" -> background(result) {
                    engine.decodeAudio(
                        call.argument<String>("uri")!!, call.argument<String>("out")!!,
                        call.argument<Number>("maxSeconds")?.toDouble() ?: 1200.0,
                    ) { p -> main.post { progressSink?.success(p) } }
                }
                "videoFrames" -> background(result) {
                    engine.videoFrames(
                        call.argument<String>("uri")!!, call.argument<String>("out")!!,
                        call.argument<Int>("fps")!!, call.argument<Int>("width")!!, call.argument<Int>("height")!!,
                    ) { p -> main.post { progressSink?.success(p) } }
                }
                "openFd" -> background(result) { engine.openFd(call.argument<String>("uri")!!) }
                "closeFd" -> {
                    engine.closeFd(call.argument<Int>("handle")!!)
                    result.success(null)
                }
                "prepareImage" -> background(result) {
                    engine.prepareImage(
                        call.argument<String>("uri")!!, call.argument<String>("out")!!,
                        call.argument<Int>("width")!!, call.argument<Int>("height")!!,
                    )
                    null
                }
                "render" -> try {
                    // l'export continue si l'appli passe en arrière-plan (service de premier plan)
                    if (Build.VERSION.SDK_INT >= 33 &&
                        checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
                    ) {
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
                    }
                    ExportService.start(this)
                    Renderer(applicationContext).render(
                        call.arguments as Map<*, *>,
                        onProgress = { p ->
                            progressSink?.success(p)
                            ExportService.progress(this, p)
                        },
                        onDone = { path ->
                            ExportService.stop(this)
                            result.success(path)
                        },
                        onError = { e ->
                            ExportService.stop(this)
                            result.error("render", e.message ?: e.toString(), null)
                        },
                    )
                } catch (e: Throwable) {
                    ExportService.stop(this)
                    result.error("render", e.message ?: e.toString(), null)
                }
                "saveToGallery" -> background(result) {
                    engine.saveToGallery(call.argument<String>("path")!!, call.argument<String>("name")!!)
                }
                "openVideo" -> {
                    val i = Intent(Intent.ACTION_VIEW)
                        .setDataAndType(Uri.parse(call.argument<String>("uri")!!), "video/mp4")
                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    startActivity(i)
                    result.success(null)
                }
                "videoPreview" -> background(result, previews) {
                    engine.videoPreview(
                        call.argument<String>("uri")!!, call.argument<String>("out")!!,
                        call.argument<Double>("start")!!, call.argument<Double>("duration")!!,
                        call.argument<Int>("fps")!!, call.argument<Int>("maxSide")!!,
                    )
                }
                "musicPlay" -> try {
                    musicPlay(call.argument<String>("uri")!!, call.argument<Double>("at")!!)
                    result.success(null)
                } catch (e: Exception) {
                    result.error("music", e.message, null)
                }
                "musicPause" -> {
                    player?.takeIf { it.isPlaying }?.pause()
                    result.success(null)
                }
                "musicPosition" -> result.success((player?.currentPosition ?: 0) / 1000.0)
                else -> result.notImplemented()
            }
        }
    }

    /** Travail long hors du fil principal, réponse sur le fil principal. */
    /** Aperçu de la timeline : la musique depuis [at] secondes du morceau. */
    private fun musicPlay(uri: String, at: Double) {
        var p = player
        if (p == null || playerUri != uri) {
            p?.release()
            p = MediaPlayer().apply {
                setDataSource(applicationContext, Uri.parse(uri))
                prepare()
            }
            player = p
            playerUri = uri
        }
        p.seekTo((at * 1000).toLong(), MediaPlayer.SEEK_CLOSEST)
        p.start()
    }

    override fun onDestroy() {
        player?.release()
        player = null
        super.onDestroy()
    }

    private fun background(
        result: MethodChannel.Result,
        executor: java.util.concurrent.ExecutorService = worker,
        block: () -> Any?,
    ) {
        executor.execute {
            try {
                val v = block()
                main.post { result.success(v) }
            } catch (e: Throwable) {
                main.post { result.error("engine", e.message ?: e.toString(), null) }
            }
        }
    }

    private fun pickMusic(result: MethodChannel.Result) {
        pendingPick?.success(null)
        pendingPick = result
        val i = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "audio/*"
        }
        startActivityForResult(i, PICK_MUSIC)
    }

    @Deprecated("API Activity classique, suffisante ici")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != PICK_MUSIC) return
        val r = pendingPick ?: return
        pendingPick = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            r.success(null)
            return
        }
        try {
            contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        } catch (_: SecurityException) {
        }
        var name = "musique"
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) name = c.getString(0) ?: name
        }
        r.success(mapOf("uri" to uri.toString(), "name" to name))
    }

    companion object {
        private const val PICK_MUSIC = 4242
    }
}
