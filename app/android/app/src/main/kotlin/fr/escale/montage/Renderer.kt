package fr.escale.montage

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
import androidx.media3.common.C
import androidx.media3.common.MimeTypes
import androidx.media3.common.audio.SpeedProvider
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.FrameDropEffect
import androidx.media3.effect.OverlayEffect
import androidx.media3.effect.Presentation
import androidx.media3.effect.TextureOverlay
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import com.google.common.collect.ImmutableList
import java.io.File
import kotlin.math.abs
import kotlin.math.roundToLong

/**
 * Rendu de la timeline avec Media3 Transformer (encodeurs matériels, aucun composant GPL).
 *  - séquence vidéo : photos préparées (déjà au format), extraits vidéo (ralenti, fond flou)
 *  - séquence audio : la musique, avec fondu de fin
 *  - effets globaux (temps absolu) : titre, HUD GoPro, calques de la carte, fondu au noir
 * Les durées viennent des bornes globales en images : aucune dérive par rapport aux temps.
 */
@UnstableApi
class Renderer(private val ctx: Context) {
    private val main = Handler(Looper.getMainLooper())

    fun render(
        args: Map<*, *>,
        onProgress: (Double) -> Unit,
        onDone: (String) -> Unit,
        onError: (Throwable) -> Unit,
    ) {
        val w = (args["width"] as Number).toInt()
        val h = (args["height"] as Number).toInt()
        val fps = (args["fps"] as Number).toInt()
        val out = args["output"] as String
        val totalFrames = (args["totalFrames"] as Number).toInt()
        val totalUs = frameUs(totalFrames, fps)

        val items = ArrayList<EditedMediaItem>()
        var frame = 0
        for (s in args["shots"] as List<*>) {
            s as Map<*, *>
            val n = (s["frames"] as Number).toInt()
            val startUs = frameUs(frame, fps)
            val endUs = frameUs(frame + n, fps)
            when (s["type"]) {
                "image" -> {
                    val durMs = (endUs + 500) / 1000 - (startUs + 500) / 1000
                    val mi = MediaItem.Builder()
                        .setUri(Uri.fromFile(File(s["path"] as String)))
                        .setImageDurationMs(durMs)
                        .build()
                    items += EditedMediaItem.Builder(mi).setFrameRate(fps).build()
                }
                "video" -> {
                    val start = (s["start"] as Number).toDouble()
                    val speed = (s["speed"] as Number).toDouble()
                    val outUs = endUs - startUs
                    val srcUs = (outUs * speed).roundToLong()
                    val st = (start * 1e6).roundToLong()
                    val clip = MediaItem.ClippingConfiguration.Builder()
                        .setStartPositionUs(st)
                        .setEndPositionUs(st + srcUs)
                        .build()
                    val mi = MediaItem.Builder()
                        .setUri(Uri.parse(s["uri"] as String))
                        .setClippingConfiguration(clip)
                        .build()
                    // cadence homogène : après le ralenti (appliqué à la source), on ne garde que
                    // les images les plus proches de la grille 1/fps
                    val fx = listOf<Effect>(FrameDropEffect.createDefaultFrameDropEffect(fps.toFloat()), BlurFillEffect(w, h))
                    val b = EditedMediaItem.Builder(mi)
                        .setRemoveAudio(true)
                        .setEffects(Effects(listOf(), fx))
                    if (abs(speed - 1.0) > 1e-6) b.setSpeed(ConstantSpeed(speed.toFloat()))  // ralenti
                    items += b.build()
                }
                else -> error("plan inconnu : ${s["type"]}")
            }
            frame += n
        }

        // départ choisi dans la timeline ; le fondu de sortie compte depuis ce départ
        val musicStartUs = ((args["musicStart"] as? Number)?.toDouble() ?: 0.0).let { (it * 1e6).toLong() }
        val music = MediaItem.Builder()
            .setUri(Uri.parse(args["music"] as String))
            .setClippingConfiguration(
                MediaItem.ClippingConfiguration.Builder()
                    .setStartPositionUs(musicStartUs)
                    .setEndPositionUs(musicStartUs + totalUs)
                    .build(),
            )
            .build()
        val fadeAudio = (args["fadeAudio"] as Number).toDouble()
        val musicItem = EditedMediaItem.Builder(music)
            .setRemoveVideo(true)
            .setEffects(Effects(listOf(AudioFadeOut(totalUs, fadeAudio)), listOf()))
            .build()

        val overlays = ImmutableList.builder<TextureOverlay>()
        for (o in (args["overlays"] as? List<*>).orEmpty()) {             // titre, textes des plans
            o as Map<*, *>
            overlays.add(
                TextOverlay(
                    o["path"] as String, (o["start"] as Number).toInt(), (o["frames"] as Number).toInt(),
                    (o["fade"] as Number).toInt(), fps,
                ),
            )
        }
        val hud = (args["hud"] as? List<*>).orEmpty().map { e ->
            e as Map<*, *>
            (e["start"] as Number).toInt() to (e["values"] as List<*>).map { it as String }
        }
        if (hud.isNotEmpty()) overlays.add(HudOverlay(hud, w, h, fps))
        (args["map"] as? Map<*, *>)?.let {
            overlays.add(FramesOverlay(it["dir"] as String, (it["start"] as Number).toInt(), (it["count"] as Number).toInt(), fps))
        }
        val globalFx = listOf<Effect>(
            Presentation.createForWidthAndHeight(w, h, Presentation.LAYOUT_SCALE_TO_FIT),
            OverlayEffect(overlays.build()),
            FadeToBlack(totalUs, (args["fadeVideo"] as Number).toDouble()),
        )

        val composition = Composition.Builder(
            EditedMediaItemSequence.withVideoFrom(items),
            EditedMediaItemSequence.withAudioFrom(listOf(musicItem)),
        )
            .setEffects(Effects(listOf(), globalFx))
            .setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
            .build()

        val bitrate = if (w.toLong() * h >= 1920L * 1080) 16_000_000 else 8_000_000
        val holder = ProgressHolder()
        var running = true
        lateinit var transformer: Transformer
        val poll = object : Runnable {
            override fun run() {
                if (!running) return
                if (transformer.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) {
                    onProgress(holder.progress / 100.0)
                }
                main.postDelayed(this, 300)
            }
        }
        transformer = Transformer.Builder(ctx)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .setEncoderFactory(
                DefaultEncoderFactory.Builder(ctx)
                    .setRequestedVideoEncoderSettings(VideoEncoderSettings.Builder().setBitrate(bitrate).build())
                    .build(),
            )
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                    running = false
                    onDone(out)
                }

                override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                    running = false
                    onError(exportException)
                }
            })
            .build()
        File(out).delete()
        transformer.start(composition, out)
        main.post(poll)
    }

    /** Vitesse constante sur tout l'extrait. */
    private class ConstantSpeed(private val speed: Float) : SpeedProvider {
        override fun getSpeed(timeUs: Long): Float = speed
        override fun getNextSpeedChangeTimeUs(timeUs: Long): Long = C.TIME_UNSET
    }

    companion object {
        /** Instant (µs) de l'image f : bornes globales, sans dérive. */
        fun frameUs(f: Int, fps: Int): Long = (f * 1_000_000L + fps / 2) / fps
    }
}
