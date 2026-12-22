// Dans le paquet de Media3 pour étendre FrameCacheGlShaderProgram (visibilité paquet), qui
// fournit le programme de copie de texture et la réserve de textures de sortie.
package androidx.media3.effect

import android.content.Context
import androidx.media3.common.C
import androidx.media3.common.GlObjectsProvider
import androidx.media3.common.GlTextureInfo
import androidx.media3.common.util.GlUtil
import androidx.media3.common.util.UnstableApi
import kotlin.math.ceil

/**
 * Cadence constante pour un clip plus lent que le film (24 i/s dans un montage à 30) : chaque
 * image source est émise à tous les instants de la grille 1/fps qu'elle couvre, donc parfois
 * deux fois. Les clips plus rapides passent par FrameDropEffect.
 */
@UnstableApi
class EscaleFrameRepeatEffect(private val fps: Float) : GlEffect {
    override fun toGlShaderProgram(context: Context, useHdr: Boolean): GlShaderProgram =
        EscaleFrameRepeatProgram(context, useHdr, fps)
}

/**
 * Une image d'entrée peut produire plusieurs sorties : l'amont n'est autorisé à envoyer une
 * image que lorsque tout ce qui précède est émis (le portier intercepte les autorisations que
 * BaseGlShaderProgram donne à chaque texture libérée).
 */
@UnstableApi
internal class EscaleFrameRepeatProgram(context: Context, private val useHdr: Boolean, fps: Float) :
    FrameCacheGlShaderProgram(context, CAPACITY, useHdr) {

    private val stepUs = 1_000_000.0 / fps
    private var upstream: GlShaderProgram.InputListener = object : GlShaderProgram.InputListener {}
    private var provider: GlObjectsProvider? = null

    /** Copie de la dernière image source, émise tant que la grille tombe avant la suivante. */
    private var held: GlTextureInfo? = null
    private var heldUs = C.TIME_UNSET
    private var lastDeltaUs = 0L
    private var nextK = 0L
    private val pending = ArrayDeque<Long>()
    private var stashed: Pair<GlTextureInfo, Long>? = null
    private var granted = false
    private var ending = false

    private val gate = object : GlShaderProgram.InputListener {
        override fun onReadyToAcceptInputFrame() = pump()
        override fun onInputFrameProcessed(inputTexture: GlTextureInfo) = upstream.onInputFrameProcessed(inputTexture)
        override fun onFlush() = upstream.onFlush()
    }

    override fun setInputListener(inputListener: GlShaderProgram.InputListener) {
        upstream = inputListener
        granted = false
        super.setInputListener(gate)
    }

    private fun gridUs(k: Long): Long = Math.round(k * stepUs)

    override fun queueInputFrame(glObjectsProvider: GlObjectsProvider, inputTexture: GlTextureInfo, presentationTimeUs: Long) {
        granted = false
        provider = glObjectsProvider
        if (held == null || heldUs == C.TIME_UNSET) {
            nextK = ceil(presentationTimeUs / stepUs - 1e-6).toLong()
            accept(inputTexture, presentationTimeUs)
        } else {
            lastDeltaUs = presentationTimeUs - heldUs
            schedule(presentationTimeUs)
            stashed = inputTexture to presentationTimeUs
        }
        pump()
    }

    /** Instants de la grille couverts par l'image tenue, jusqu'à [untilUs] exclu. */
    private fun schedule(untilUs: Long) {
        while (gridUs(nextK) < untilUs) {
            if (gridUs(nextK) >= heldUs) pending.addLast(gridUs(nextK))
            nextK++
        }
    }

    private fun accept(input: GlTextureInfo, us: Long) {
        try {
            val p = provider ?: return
            var h = held
            if (h == null || h.width != input.width || h.height != input.height) {
                h?.release()
                val tex = GlUtil.createTexture(input.width, input.height, useHdr)
                h = p.createBuffersForTexture(tex, input.width, input.height)
                held = h
            }
            GlUtil.focusFramebufferUsingCurrentContext(h.fboId, h.width, h.height)
            GlUtil.clearFocusedBuffers()
            drawFrame(input.texId, us)
            heldUs = us
        } catch (e: Exception) {
            onError(e)
        }
        upstream.onInputFrameProcessed(input)
    }

    private fun emit(us: Long) {
        try {
            val h = held ?: return
            val p = provider ?: return
            val size = configure(h.width, h.height)
            outputTexturePool.ensureConfigured(p, size.width, size.height)
            val out = outputTexturePool.useTexture()
            GlUtil.focusFramebufferUsingCurrentContext(out.fboId, out.width, out.height)
            GlUtil.clearFocusedBuffers()
            drawFrame(h.texId, us)
            outputListener.onOutputFrameAvailable(out, us)
        } catch (e: Exception) {
            onError(e)
        }
    }

    /** Émet ce qui attend, prend l'image suivante, puis en autorise une autre. */
    private fun pump() {
        while (true) {
            while (pending.isNotEmpty() && outputTexturePool.freeTextureCount() > 0) emit(pending.removeFirst())
            if (pending.isNotEmpty()) return                       // attend une texture libre
            val s = stashed
            if (s != null) {
                stashed = null
                accept(s.first, s.second)
                continue
            }
            break
        }
        if (ending) {
            ending = false
            reset()
            super.signalEndOfCurrentInputStream()
            return
        }
        if (!granted) {
            granted = true
            upstream.onReadyToAcceptInputFrame()
        }
    }

    override fun signalEndOfCurrentInputStream() {
        // la dernière image couvre aussi la durée d'une image source après elle
        if (heldUs != C.TIME_UNSET) schedule(heldUs + maxOf(lastDeltaUs, 1L))
        ending = true
        pump()
    }

    override fun flush() {
        pending.clear()
        stashed = null
        reset()
        granted = false
        super.flush()
    }

    private fun reset() {
        heldUs = C.TIME_UNSET
        lastDeltaUs = 0
        pending.clear()
        stashed = null
    }

    override fun release() {
        super.release()
        try {
            held?.release()
        } catch (e: GlUtil.GlException) {
            onError(e)
        }
        held = null
    }

    private companion object {
        const val CAPACITY = 3
    }
}
