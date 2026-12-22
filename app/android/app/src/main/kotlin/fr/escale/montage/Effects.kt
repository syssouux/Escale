package fr.escale.montage

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.opengl.GLES20
import android.util.LruCache
import androidx.media3.common.C
import androidx.media3.common.VideoCompositorSettings
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.BaseAudioProcessor
import androidx.media3.common.util.GlProgram
import androidx.media3.common.util.GlUtil
import androidx.media3.common.util.Size
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.BaseGlShaderProgram
import androidx.media3.effect.BitmapOverlay
import androidx.media3.effect.GlEffect
import androidx.media3.effect.GlShaderProgram
import androidx.media3.common.OverlaySettings
import androidx.media3.effect.RgbMatrix
import androidx.media3.effect.StaticOverlaySettings
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.max
import kotlin.math.min

private fun frameOf(presentationTimeUs: Long, fps: Int): Int = ((presentationTimeUs * fps + 500_000) / 1_000_000).toInt()

private fun transparent(): Bitmap = Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888)

// ───────────────────────── fond flou + image entière centrée (vidéos de tout format)

/** Sortie w × h : la vidéo recadrée et floutée en fond, la vidéo entière centrée par-dessus. */
@UnstableApi
class BlurFillEffect(private val outW: Int, private val outH: Int) : GlEffect {
    override fun toGlShaderProgram(context: Context, useHdr: Boolean): GlShaderProgram =
        BlurFillProgram(outW, outH, useHdr)
}

@UnstableApi
private class BlurFillProgram(private val outW: Int, private val outH: Int, useHdr: Boolean) :
    BaseGlShaderProgram(useHdr, 1) {
    private val down = GlProgram(VERT, FRAG_DOWN)
    private val blur = GlProgram(VERT, FRAG_BLUR)
    private val comp = GlProgram(VERT, FRAG_COMP)
    private val sw = max(8, outW / 8)
    private val sh = max(8, outH / 8)
    private var inW = 1
    private var inH = 1
    private var texA = -1
    private var fboA = -1
    private var texB = -1
    private var fboB = -1

    init {
        for (p in listOf(down, blur, comp)) {
            p.setBufferAttribute("aFramePosition", GlUtil.getNormalizedCoordinateBounds(), GlUtil.HOMOGENEOUS_COORDINATE_VECTOR_SIZE)
        }
    }

    override fun configure(inputWidth: Int, inputHeight: Int): Size {
        inW = inputWidth
        inH = inputHeight
        if (texA < 0) {
            texA = GlUtil.createTexture(sw, sh, false)
            fboA = GlUtil.createFboForTexture(texA)
            texB = GlUtil.createTexture(sw, sh, false)
            fboB = GlUtil.createFboForTexture(texB)
        }
        return Size(outW, outH)
    }

    override fun drawFrame(inputTexId: Int, presentationTimeUs: Long) {
        val prev = IntArray(1)
        GLES20.glGetIntegerv(GLES20.GL_FRAMEBUFFER_BINDING, prev, 0)
        val ain = inW.toFloat() / inH
        val aout = outW.toFloat() / outH
        val fill = if (ain > aout) floatArrayOf(aout / ain, 1f) else floatArrayOf(1f, ain / aout)
        val fit = if (ain > aout) floatArrayOf(1f, aout / ain) else floatArrayOf(ain / aout, 1f)

        GlUtil.focusFramebufferUsingCurrentContext(fboA, sw, sh)    // 1. recadrage + réduction ×8
        down.use()
        down.setSamplerTexIdUniform("uTex", inputTexId, 0)
        down.setFloatsUniform("uScale", fill)
        down.setFloatsUniform("uStep", floatArrayOf(fill[0] / sw / 4f, fill[1] / sh / 4f))
        down.bindAttributesAndUniforms()
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)

        GlUtil.focusFramebufferUsingCurrentContext(fboB, sw, sh)    // 2. flou gaussien 9 × 9
        blur.use()
        blur.setSamplerTexIdUniform("uTex", texA, 0)
        blur.setFloatsUniform("uTexel", floatArrayOf(1f / sw, 1f / sh))
        blur.bindAttributesAndUniforms()
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)

        GlUtil.focusFramebufferUsingCurrentContext(prev[0], outW, outH)  // 3. fond + image centrée
        comp.use()
        comp.setSamplerTexIdUniform("uBg", texB, 0)
        comp.setSamplerTexIdUniform("uTex", inputTexId, 1)
        comp.setFloatsUniform("uFit", fit)
        comp.bindAttributesAndUniforms()
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
    }

    override fun release() {
        super.release()
        down.delete()
        blur.delete()
        comp.delete()
        if (texA >= 0) {
            GlUtil.deleteFbo(fboA)
            GlUtil.deleteTexture(texA)
            GlUtil.deleteFbo(fboB)
            GlUtil.deleteTexture(texB)
        }
    }

    companion object {
        const val VERT = """
            attribute vec4 aFramePosition;
            varying vec2 vTexCoords;
            void main() {
              gl_Position = aFramePosition;
              vTexCoords = aFramePosition.xy * 0.5 + 0.5;
            }"""
        const val FRAG_DOWN = """
            precision highp float;
            uniform sampler2D uTex;
            uniform vec2 uScale;
            uniform vec2 uStep;
            varying vec2 vTexCoords;
            void main() {
              vec2 c = (vTexCoords - 0.5) * uScale + 0.5;
              vec4 s = vec4(0.0);
              for (int i = 0; i < 4; i++) {
                for (int j = 0; j < 4; j++) {
                  s += texture2D(uTex, c + (vec2(float(i), float(j)) - 1.5) * uStep);
                }
              }
              gl_FragColor = s / 16.0;
            }"""
        const val FRAG_BLUR = """
            precision highp float;
            uniform sampler2D uTex;
            uniform vec2 uTexel;
            varying vec2 vTexCoords;
            void main() {
              vec4 s = vec4(0.0);
              float ws = 0.0;
              for (int i = -4; i <= 4; i++) {
                for (int j = -4; j <= 4; j++) {
                  float w = exp(-float(i * i + j * j) / 18.0);
                  s += w * texture2D(uTex, vTexCoords + vec2(float(i), float(j)) * uTexel);
                  ws += w;
                }
              }
              gl_FragColor = s / ws;
            }"""
        const val FRAG_COMP = """
            precision highp float;
            uniform sampler2D uBg;
            uniform sampler2D uTex;
            uniform vec2 uFit;
            varying vec2 vTexCoords;
            void main() {
              vec2 f = (vTexCoords - 0.5) / uFit + 0.5;
              if (f.x >= 0.0 && f.x <= 1.0 && f.y >= 0.0 && f.y <= 1.0) {
                gl_FragColor = texture2D(uTex, f);
              } else {
                gl_FragColor = texture2D(uBg, vTexCoords);
              }
            }"""
    }
}

// ───────────────────────── calques (temps absolu de la vidéo finale)

/**
 * Calque plein cadre (titre, texte d'un plan) affiché de [start] à [start] + [frames], avec
 * fondu d'entrée et de sortie. L'image n'est chargée que pendant son affichage.
 */
@UnstableApi
class TextOverlay(
    private val path: String,
    private val start: Int,
    private val frames: Int,
    private val fade: Int,
    private val fps: Int,
) : BitmapOverlay() {
    private val empty = transparent()
    private var bmp: Bitmap? = null

    private fun local(presentationTimeUs: Long) = frameOf(presentationTimeUs, fps) - start

    override fun getBitmap(presentationTimeUs: Long): Bitmap {
        val j = local(presentationTimeUs)
        if (j < 0 || j >= frames) {
            bmp = null                       // libérée par le ramasse-miettes (Media3 peut la tenir)
            return empty
        }
        return bmp ?: BitmapFactory.decodeFile(path).also { bmp = it }
    }

    override fun getOverlaySettings(presentationTimeUs: Long): OverlaySettings {
        val j = local(presentationTimeUs)
        val f = maxOf(1, fade).toFloat()
        val a = if (j < 0 || j >= frames) 0f else min(1f, min((j + 1) / f, (frames - j) / f)).coerceAtLeast(0f)
        return StaticOverlaySettings.Builder().setAlphaScale(a).build()
    }
}

/** Vitesse et altitude (télémétrie GoPro), en bas à droite. */
@UnstableApi
class HudOverlay(entries: List<Pair<Int, List<String>>>, private val w: Int, private val h: Int, private val fps: Int) :
    BitmapOverlay() {
    private val byFrame = HashMap<Int, String>()
    private val cache = LruCache<String, Bitmap>(12)
    private val empty = transparent()
    private val bw = w / 2
    private val bh = h / 10
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        textSize = h / 18f
        typeface = Typeface.DEFAULT_BOLD
        textAlign = Paint.Align.RIGHT
        setShadowLayer(h / 300f, h / 400f, h / 400f, Color.argb(200, 0, 0, 0))
    }

    init {
        for ((start, values) in entries) values.forEachIndexed { j, v -> byFrame[start + j] = v }
    }

    override fun getBitmap(presentationTimeUs: Long): Bitmap {
        val text = byFrame[frameOf(presentationTimeUs, fps)] ?: return empty
        return cache.get(text) ?: Bitmap.createBitmap(bw, bh, Bitmap.Config.ARGB_8888).also {
            Canvas(it).drawText(text, bw - bh * 0.2f, bh * 0.75f, paint)
            cache.put(text, it)
        }
    }

    override fun getOverlaySettings(presentationTimeUs: Long): OverlaySettings {
        val on = byFrame.containsKey(frameOf(presentationTimeUs, fps))
        return StaticOverlaySettings.Builder()
            .setAlphaScale(if (on) 1f else 0f)
            .setBackgroundFrameAnchor(0.92f, -0.88f)
            .setOverlayFrameAnchor(1f, -1f)
            .build()
    }
}

/** Calques de la carte dessinés par l'appli (PNG transparents) ; le dernier reste affiché. */
@UnstableApi
class FramesOverlay(private val dir: String, private val start: Int, private val count: Int, private val fps: Int) :
    BitmapOverlay() {
    private val empty = transparent()
    private var lastIdx = -1
    private var last: Bitmap? = null

    override fun getBitmap(presentationTimeUs: Long): Bitmap {
        val j = frameOf(presentationTimeUs, fps) - start
        if (j < 0 || count <= 0) return empty
        val idx = min(j, count - 1)
        if (idx != lastIdx) {
            last = BitmapFactory.decodeFile("%s/frame_%04d.png".format(dir, idx)) ?: last
            lastIdx = idx
        }
        return last ?: empty
    }
}

/** Fondu au noir sur la fin de la vidéo. */
@UnstableApi
class FadeToBlack(private val totalUs: Long, private val fadeS: Double) : RgbMatrix {
    override fun getMatrix(presentationTimeUs: Long, useHdr: Boolean): FloatArray {
        val k = ((totalUs - presentationTimeUs) / 1e6 / fadeS).coerceIn(0.0, 1.0).toFloat()
        return floatArrayOf(k, 0f, 0f, 0f, 0f, k, 0f, 0f, 0f, 0f, k, 0f, 0f, 0f, 0f, 1f)
    }
}

/**
 * Gain de la musique : fondu de sortie sur [fadeS] secondes avant [totalUs], et atténuation à
 * [duck] pendant les plans dont on garde le son d'origine ([ducks], µs depuis le début du film),
 * avec des rampes de 0,25 s. Les échantillons sont comptés depuis le départ choisi.
 */
@UnstableApi
class MusicGain(
    private val totalUs: Long,
    private val fadeS: Double,
    private val ducks: List<LongArray> = emptyList(),
    private val duck: Double = 1.0,
) : BaseAudioProcessor() {
    private var frames = 0L

    override fun onConfigure(inputAudioFormat: AudioProcessor.AudioFormat): AudioProcessor.AudioFormat {
        if (inputAudioFormat.encoding != C.ENCODING_PCM_16BIT && inputAudioFormat.encoding != C.ENCODING_PCM_FLOAT) {
            throw AudioProcessor.UnhandledAudioFormatException(inputAudioFormat)
        }
        return inputAudioFormat
    }

    private fun duckGain(t: Double): Double {
        var g = 1.0
        for (r in ducks) {
            val a = r[0] / 1e6
            val b = r[1] / 1e6
            val inside = when {
                t < a - RAMP || t > b + RAMP -> 0.0
                t < a -> (t - (a - RAMP)) / RAMP
                t > b -> ((b + RAMP) - t) / RAMP
                else -> 1.0
            }
            g = min(g, 1.0 - inside * (1.0 - duck))
        }
        return g
    }

    override fun queueInput(inputBuffer: ByteBuffer) {
        inputBuffer.order(ByteOrder.nativeOrder())
        val out = replaceOutputBuffer(inputBuffer.remaining())
        val ch = inputAudioFormat.channelCount
        val rate = inputAudioFormat.sampleRate.toDouble()
        val isFloat = inputAudioFormat.encoding == C.ENCODING_PCM_FLOAT
        val frameBytes = ch * (if (isFloat) 4 else 2)
        val end = totalUs / 1e6
        while (inputBuffer.remaining() >= frameBytes) {
            val t = frames / rate
            val g = ((end - t) / fadeS).coerceIn(0.0, 1.0) * (if (ducks.isEmpty()) 1.0 else duckGain(t))
            for (c in 0 until ch) {
                if (isFloat) {
                    out.putFloat((inputBuffer.float * g).toFloat())
                } else {
                    out.putShort((inputBuffer.short * g).toInt().toShort())
                }
            }
            frames++
        }
        out.flip()
    }

    override fun onFlush(streamMetadata: AudioProcessor.StreamMetadata) {
        frames = 0
    }

    private companion object {
        const val RAMP = 0.25
    }
}

/**
 * Fondus enchaînés : la séquence principale (au-dessus) apparaît progressivement sur la fin
 * prolongée du plan précédent (séquence 1) pendant chaque fenêtre [début, fin] en µs.
 */
@UnstableApi
class CrossfadeSettings(private val w: Int, private val h: Int, private val windows: List<LongArray>) :
    VideoCompositorSettings {
    override fun getOutputSize(inputSizes: List<Size>): Size = Size(w, h)

    override fun getOverlaySettings(inputId: Int, presentationTimeUs: Long): OverlaySettings {
        val win = windows.firstOrNull { presentationTimeUs >= it[0] && presentationTimeUs < it[1] }
        val a = if (inputId == 0) {
            if (win == null) 1f else ((presentationTimeUs - win[0]).toFloat() / (win[1] - win[0])).coerceIn(0f, 1f)
        } else {
            if (win == null) 0f else 1f
        }
        return StaticOverlaySettings.Builder().setAlphaScale(a).build()
    }
}
