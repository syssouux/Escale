package fr.escale.montage

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.ColorMatrix
import android.graphics.ColorMatrixColorFilter
import android.graphics.ImageDecoder
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import android.media.AudioFormat
import android.media.Image
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/** Opérations hors rendu : musique → PCM, accès aux fichiers, photos préparées, galerie. */
class Engine(private val ctx: Context) {
    private val fds = HashMap<Int, ParcelFileDescriptor>()
    private var nextFd = 1

    // ───────────────────────── musique → PCM mono 22 050 Hz (float32, little-endian)
    /**
     * Décode la musique et l'écrit au fil de l'eau : rien n'est gardé en mémoire à la cadence
     * d'origine (un FLAC 24 bits / 192 kHz de 5 min pèserait plus de 200 Mo une fois décodé).
     * Au-delà de [maxSeconds], la suite du morceau est ignorée. Renvoie la durée écrite (s).
     */
    fun decodeAudio(uri: String, out: String, maxSeconds: Double, onProgress: (Double) -> Unit = {}): Double {
        val ex = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            ex.setDataSource(ctx, Uri.parse(uri), null)
            var track = -1
            for (i in 0 until ex.trackCount) {
                if (ex.getTrackFormat(i).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true) {
                    track = i
                    break
                }
            }
            require(track >= 0) { "aucune piste audio dans la musique" }
            ex.selectTrack(track)
            val fmt = ex.getTrackFormat(track)
            val mime = fmt.getString(MediaFormat.KEY_MIME)!!
            val c = try {
                MediaCodec.createDecoderByType(mime)
            } catch (e: Exception) {
                throw IllegalStateException("format audio non pris en charge par le téléphone ($mime)", e)
            }
            codec = c
            c.configure(fmt, null, null, 0)
            c.start()
            val maxUs = (maxSeconds * 1e6).toLong()
            val durUs = if (fmt.containsKey(MediaFormat.KEY_DURATION)) fmt.getLong(MediaFormat.KEY_DURATION) else 0L
            val spanUs = (if (durUs > 0) min(durUs, maxUs) else maxUs).coerceAtLeast(1L)
            // le FLAC est souvent décodé par l'extracteur lui-même (piste audio/raw) : l'encodage
            // des échantillons est alors donné par la piste
            var encoding = if (fmt.containsKey(MediaFormat.KEY_PCM_ENCODING)) fmt.getInteger(MediaFormat.KEY_PCM_ENCODING)
                else AudioFormat.ENCODING_PCM_16BIT
            var rate = fmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            var channels = fmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            val info = MediaCodec.BufferInfo()
            var inDone = false
            var outDone = false
            var lastP = -1.0
            var mono = FloatArray(8192)
            var rs: Resampler? = null
            var kept = 0L                                   // échantillons d'entrée gardés
            var limit = Long.MAX_VALUE
            F32Writer(out).use { w ->
                while (!outDone) {
                    if (!inDone) {
                        val ii = c.dequeueInputBuffer(10_000)
                        if (ii >= 0) {
                            val n = ex.readSampleData(c.getInputBuffer(ii)!!, 0)
                            if (n < 0 || ex.sampleTime > maxUs) {
                                c.queueInputBuffer(ii, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                inDone = true
                            } else {
                                c.queueInputBuffer(ii, 0, n, ex.sampleTime, 0)
                                ex.advance()
                            }
                        }
                    }
                    val oi = c.dequeueOutputBuffer(info, 10_000)
                    if (oi == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        val f = c.outputFormat
                        if (rs == null) {
                            rate = f.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                            channels = f.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        }
                        if (f.containsKey(MediaFormat.KEY_PCM_ENCODING)) encoding = f.getInteger(MediaFormat.KEY_PCM_ENCODING)
                    } else if (oi >= 0) {
                        val r = rs ?: Resampler(rate, SR) { a, n -> w.write(a, n) }.also {
                            rs = it
                            limit = (maxSeconds * rate).toLong()
                        }
                        val buf = c.getOutputBuffer(oi)!!
                        buf.position(info.offset)
                        buf.limit(info.offset + info.size)
                        buf.order(ByteOrder.nativeOrder())
                        val frames = info.size / (bytesPerSample(encoding) * channels)
                        if (mono.size < frames) mono = FloatArray(frames)
                        downmix(buf, encoding, channels, frames, mono)
                        val n = min(frames.toLong(), limit - kept).toInt()
                        if (n > 0) r.push(mono, n)
                        kept += n
                        c.releaseOutputBuffer(oi, false)
                        if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0 || kept >= limit) outDone = true
                        val p = min(1.0, info.presentationTimeUs.toDouble() / spanUs)
                        if (p - lastP >= 0.01) {
                            lastP = p
                            onProgress(p)
                        }
                    }
                }
                rs?.finish()
            }
            return (rs?.written ?: 0L).toDouble() / SR
        } finally {
            try {
                codec?.stop()
            } catch (_: Exception) {
            }
            codec?.release()
            ex.release()
        }
    }

    private fun bytesPerSample(encoding: Int): Int = when (encoding) {
        AudioFormat.ENCODING_PCM_8BIT -> 1
        AudioFormat.ENCODING_PCM_16BIT -> 2
        PCM_24BIT_PACKED -> 3
        AudioFormat.ENCODING_PCM_FLOAT, PCM_32BIT -> 4
        else -> throw IllegalStateException("format d'échantillons non pris en charge ($encoding)")
    }

    /** Moyenne des canaux, en float [-1, 1], quel que soit le format des échantillons. */
    private fun downmix(buf: ByteBuffer, encoding: Int, channels: Int, frames: Int, dst: FloatArray) {
        val inv = 1f / channels
        when (encoding) {
            AudioFormat.ENCODING_PCM_FLOAT -> {
                val fb = buf.asFloatBuffer()
                for (i in 0 until frames) {
                    var s = 0f
                    for (ch in 0 until channels) s += fb.get(i * channels + ch)
                    dst[i] = s * inv
                }
            }
            AudioFormat.ENCODING_PCM_16BIT -> {
                val sb = buf.asShortBuffer()
                for (i in 0 until frames) {
                    var s = 0f
                    for (ch in 0 until channels) s += sb.get(i * channels + ch)
                    dst[i] = s * inv / 32768f
                }
            }
            PCM_32BIT -> {
                val ib = buf.asIntBuffer()
                for (i in 0 until frames) {
                    var s = 0.0
                    for (ch in 0 until channels) s += ib.get(i * channels + ch)
                    dst[i] = (s * inv / 2147483648.0).toFloat()
                }
            }
            PCM_24BIT_PACKED -> {                        // 3 octets, petit-boutiste
                val o = buf.position()
                for (i in 0 until frames) {
                    var s = 0f
                    for (ch in 0 until channels) {
                        val k = o + 3 * (i * channels + ch)
                        val v = (buf.get(k).toInt() and 0xff) or ((buf.get(k + 1).toInt() and 0xff) shl 8) or
                            (buf.get(k + 2).toInt() shl 16)
                        s += v
                    }
                    dst[i] = s * inv / 8388608f
                }
            }
            AudioFormat.ENCODING_PCM_8BIT -> {           // non signé, centré sur 128
                val o = buf.position()
                for (i in 0 until frames) {
                    var s = 0f
                    for (ch in 0 until channels) s += (buf.get(o + i * channels + ch).toInt() and 0xff) - 128
                    dst[i] = s * inv / 128f
                }
            }
            else -> throw IllegalStateException("format d'échantillons non pris en charge ($encoding)")
        }
    }

    /** Écriture de floats little-endian, par blocs. */
    private class F32Writer(path: String) : java.io.Closeable {
        private val os = java.io.BufferedOutputStream(FileOutputStream(path), 1 shl 16)
        private val bb = ByteBuffer.allocate(4 * 8192).order(ByteOrder.LITTLE_ENDIAN)
        fun write(a: FloatArray, n: Int) {
            var i = 0
            while (i < n) {
                val k = min(8192, n - i)
                bb.clear()
                bb.asFloatBuffer().put(a, i, k)
                os.write(bb.array(), 0, 4 * k)
                i += k
            }
        }
        override fun close() = os.close()
    }

    /**
     * Rééchantillonnage en flux par sinus cardinal fenêtré (Hann, 16 passages par zéro, table de
     * 1024 phases) : seule la fenêtre en cours est gardée en mémoire. Mêmes valeurs qu'un calcul
     * sur le morceau entier (les échantillons hors du morceau comptent pour zéro).
     */
    private class Resampler(from: Int, to: Int, private val sink: (FloatArray, Int) -> Unit) {
        private val same = from == to
        private val ratio = to.toDouble() / from
        private val fc = 0.95 * min(1.0, ratio)                 // coupure, en fraction du Nyquist d'entrée
        private val half = ceil(16 / fc).toInt()
        private val taps = 2 * half
        private val phases = 1024
        private val table = if (same) emptyArray() else Array(phases) { p ->
            val phi = p.toDouble() / phases
            val w = DoubleArray(taps) { j ->
                val d = phi + (half - 1 - j)
                val a = PI * fc * d
                val sinc = if (abs(a) < 1e-12) 1.0 else sin(a) / a
                sinc * (0.5 + 0.5 * cos(PI * d / half))
            }
            val s = w.sum()
            FloatArray(taps) { (w[it] / s).toFloat() }
        }
        private var buf = FloatArray(1 shl 15)                  // entrée en attente ; buf[0] = indice base
        private var len = 0
        private var base = 0L
        private var nIn = 0L
        private val out = FloatArray(4096)
        private var outN = 0
        var written = 0L
            private set

        fun push(x: FloatArray, n: Int) {
            if (same) {
                sink(x, n)
                written += n
                return
            }
            if (len + n > buf.size) buf = buf.copyOf(maxOf(buf.size * 2, len + n))
            System.arraycopy(x, 0, buf, len, n)
            len += n
            nIn += n
            produce(false)
        }

        fun finish() {
            if (!same) produce(true)
            flush()
        }

        private fun produce(last: Boolean) {
            val total = if (last) floor(nIn * ratio).toLong() else Long.MAX_VALUE
            while (written + outN < total) {
                val t = (written + outN) / ratio
                val c = floor(t).toLong()
                if (!last && c + half >= base + len) break        // fenêtre pas encore complète
                val k = table[min(phases - 1, ((t - c) * phases).toInt())]
                val start = (c - half + 1 - base).toInt()
                var s = 0f
                if (start >= 0 && start + taps <= len) {
                    for (j in 0 until taps) s += buf[start + j] * k[j]
                } else {
                    for (j in 0 until taps) {
                        val idx = start + j
                        if (idx >= 0 && idx < len) s += buf[idx] * k[j]
                    }
                }
                out[outN++] = s
                if (outN == out.size) flush()
            }
            // l'entrée sous la fenêtre de la prochaine sortie ne servira plus
            val keep = floor((written + outN) / ratio).toLong() - half + 1
            val drop = (keep - base).coerceIn(0L, len.toLong()).toInt()
            if (drop > 0) {
                System.arraycopy(buf, drop, buf, 0, len - drop)
                len -= drop
                base += drop
            }
        }

        private fun flush() {
            if (outN == 0) return
            sink(out, outN)
            written += outN
            outN = 0
        }
    }

    // ───────────────────────── images basse définition pour l'analyse du tremblement
    /**
     * Décode la vidéo (décodeur matériel, au plus vite) et écrit une image en niveaux de gris
     * w × h tous les 1/pfps s (luminance moyennée par blocs). Renvoie le nombre d'images.
     */
    fun videoFrames(uri: String, out: String, pfps: Int, w: Int, h: Int, onProgress: (Double) -> Unit = {}): Int {
        val ex = MediaExtractor()
        ex.setDataSource(ctx, Uri.parse(uri), null)
        var track = -1
        for (i in 0 until ex.trackCount) {
            if (ex.getTrackFormat(i).getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true) {
                track = i
                break
            }
        }
        require(track >= 0) { "aucune piste vidéo" }
        ex.selectTrack(track)
        val fmt = ex.getTrackFormat(track)
        fmt.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
        val mime = fmt.getString(MediaFormat.KEY_MIME)!!
        var codec = MediaCodec.createDecoderByType(mime)
        try {
            val fast = MediaFormat(fmt)
            fast.setInteger(MediaFormat.KEY_PRIORITY, 1)                  // pas du temps réel
            fast.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
            codec.configure(fast, null, null, 0)
        } catch (e: Exception) {                                          // décodeur qui refuse : normal
            codec.release()
            codec = MediaCodec.createDecoderByType(mime)
            codec.configure(fmt, null, null, 0)
        }
        codec.start()
        val stepUs = 1_000_000L / pfps
        val durUs = if (fmt.containsKey(MediaFormat.KEY_DURATION)) fmt.getLong(MediaFormat.KEY_DURATION) else 0L
        var shown = 0
        val frame = ByteArray(w * h)
        var count = 0
        var firstUs = Long.MIN_VALUE
        var nextUs = 0L
        val info = MediaCodec.BufferInfo()
        var inDone = false
        var outDone = false
        FileOutputStream(out).buffered().use { os ->
            try {
                while (!outDone) {
                    if (!inDone) {
                        val ii = codec.dequeueInputBuffer(10_000)
                        if (ii >= 0) {
                            val n = ex.readSampleData(codec.getInputBuffer(ii)!!, 0)
                            if (n < 0) {
                                codec.queueInputBuffer(ii, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                inDone = true
                            } else {
                                codec.queueInputBuffer(ii, 0, n, ex.sampleTime, 0)
                                ex.advance()
                            }
                        }
                    }
                    val oi = codec.dequeueOutputBuffer(info, 10_000)
                    if (oi < 0) continue
                    if (info.size > 0) {
                        if (firstUs == Long.MIN_VALUE) firstUs = info.presentationTimeUs
                        val t = info.presentationTimeUs - firstUs
                        if (durUs > 0) {
                            val pc = (100 * t / durUs).toInt().coerceIn(0, 100)
                            if (pc > shown) {
                                shown = pc
                                onProgress(pc / 100.0)
                            }
                        }
                        if (t >= nextUs) {
                            codec.getOutputImage(oi)?.use { img -> grayThumb(img, frame, w, h) }
                            while (t >= nextUs) {                // source lente : image répétée
                                os.write(frame)
                                count++
                                nextUs += stepUs
                            }
                        }
                    }
                    codec.releaseOutputBuffer(oi, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) outDone = true
                }
            } finally {
                codec.stop()
                codec.release()
                ex.release()
            }
        }
        return count
    }

    /** Luminance moyennée sur 2 × 2 points par bloc (gère le 8 et le 10 bits). */
    private fun grayThumb(img: Image, dst: ByteArray, w: Int, h: Int) {
        val plane = img.planes[0]
        val buf = plane.buffer
        val rs = plane.rowStride
        val ps = plane.pixelStride
        val crop = img.cropRect
        val hi = if (ps >= 2) 1 else 0                           // 10 bits : octet de poids fort
        for (oy in 0 until h) {
            for (ox in 0 until w) {
                var s = 0
                for (k in 0 until 4) {
                    val x = crop.left + ((ox * 4 + 1 + 2 * (k and 1)) * crop.width()) / (w * 4)
                    val y = crop.top + ((oy * 4 + 1 + 2 * (k shr 1)) * crop.height()) / (h * 4)
                    s += buf.get(y * rs + x * ps + hi).toInt() and 0xFF
                }
                dst[oy * w + ox] = (s / 4).toByte()
            }
        }
    }

    // ───────────────────────── accès direct aux fichiers de la galerie (lecteur MP4 en Dart)
    fun openFd(uri: String): Map<String, Any> {
        val pfd = ctx.contentResolver.openFileDescriptor(Uri.parse(uri), "r")
            ?: throw IllegalStateException("impossible d'ouvrir $uri")
        synchronized(fds) {
            val id = nextFd++
            fds[id] = pfd
            return mapOf("path" to "/proc/self/fd/${pfd.fd}", "handle" to id)
        }
    }

    fun closeFd(handle: Int) {
        synchronized(fds) { fds.remove(handle) }?.close()
    }

    // ───────────────────────── photo au format de la vidéo : fond flou + photo entière centrée
    fun prepareImage(uri: String, out: String, w: Int, h: Int) {
        val src = ImageDecoder.createSource(ctx.contentResolver, Uri.parse(uri))
        val bmp = ImageDecoder.decodeBitmap(src) { dec, info, _ ->
            dec.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val iw = info.size.width.toDouble()
            val ih = info.size.height.toDouble()
            // assez de pixels pour la photo centrée, quelle que soit l'orientation EXIF
            val s = min(1.0, max(min(w / iw, h / ih), min(w / ih, h / iw)) * 1.25)
            if (s < 1.0) dec.setTargetSize(max(1, (iw * s).roundToInt()), max(1, (ih * s).roundToInt()))
        }
        val paint = Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG)
        paint.colorFilter = ColorMatrixColorFilter(autoContrast(bmp))

        val frame = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(frame)
        val sw = max(8, w / 8)
        val sh = max(8, h / 8)
        val bg = Bitmap.createBitmap(sw, sh, Bitmap.Config.ARGB_8888)
        Canvas(bg).drawBitmap(bmp, fillRect(bmp.width, bmp.height, sw, sh), Rect(0, 0, sw, sh), paint)
        boxBlur(bg, 2, 3)
        canvas.drawBitmap(bg, null, Rect(0, 0, w, h), Paint(Paint.FILTER_BITMAP_FLAG))
        val k = min(w.toFloat() / bmp.width, h.toFloat() / bmp.height)
        val fw = bmp.width * k
        val fh = bmp.height * k
        canvas.drawBitmap(bmp, null, RectF((w - fw) / 2, (h - fh) / 2, (w + fw) / 2, (h + fh) / 2), paint)
        FileOutputStream(out).use { frame.compress(Bitmap.CompressFormat.JPEG, 92, it) }
        bmp.recycle()
        bg.recycle()
        frame.recycle()
    }

    /** Contraste automatique à tons préservés (comme ImageOps.autocontrast(cutoff=0,5 %,
     *  preserve_tone=True)) : histogramme de luminance, même échelle sur R, G et B. */
    private fun autoContrast(bmp: Bitmap): ColorMatrix {
        val sw = 256
        val sh = max(1, 256 * bmp.height / bmp.width)
        val small = Bitmap.createScaledBitmap(bmp, sw, sh, true)
        val px = IntArray(sw * sh)
        small.getPixels(px, 0, sw, 0, 0, sw, sh)
        small.recycle()
        val hist = IntArray(256)
        for (p in px) {
            val r = (p shr 16) and 255
            val g = (p shr 8) and 255
            val b = p and 255
            hist[(r * 299 + g * 587 + b * 114 + 500) / 1000]++
        }
        val cut = (px.size * 0.005).toInt()
        var lo = 0
        var acc = 0
        while (lo < 255 && acc + hist[lo] <= cut) acc += hist[lo++]
        var hi = 255
        acc = 0
        while (hi > 0 && acc + hist[hi] <= cut) acc += hist[hi--]
        if (hi <= lo) return ColorMatrix()
        val scale = 255f / (hi - lo)
        val offset = -lo * scale
        return ColorMatrix(floatArrayOf(
            scale, 0f, 0f, 0f, offset,
            0f, scale, 0f, 0f, offset,
            0f, 0f, scale, 0f, offset,
            0f, 0f, 0f, 1f, 0f,
        ))
    }

    /** Zone source qui remplit dw × dh (recadrage centré). */
    private fun fillRect(sw: Int, sh: Int, dw: Int, dh: Int): Rect {
        val a = dw.toDouble() / dh
        return if (sw.toDouble() / sh > a) {
            val cw = (sh * a).roundToInt()
            Rect((sw - cw) / 2, 0, (sw + cw) / 2, sh)
        } else {
            val ch = (sw / a).roundToInt()
            Rect(0, (sh - ch) / 2, sw, (sh + ch) / 2)
        }
    }

    /** Flou boîte séparable répété (≈ gaussien), sur une petite image. */
    private fun boxBlur(b: Bitmap, r: Int, passes: Int) {
        val w = b.width
        val h = b.height
        val a = IntArray(w * h)
        val t = IntArray(w * h)
        b.getPixels(a, 0, w, 0, 0, w, h)
        repeat(passes) {
            for (pass in 0..1) {
                val (len, lines) = if (pass == 0) w to h else h to w
                val src = if (pass == 0) a else t
                val dst = if (pass == 0) t else a
                for (l in 0 until lines) {
                    for (i in 0 until len) {
                        var rs = 0
                        var gs = 0
                        var bs = 0
                        for (k in -r..r) {
                            val j = (i + k).coerceIn(0, len - 1)
                            val p = if (pass == 0) src[l * w + j] else src[j * w + l]
                            rs += (p shr 16) and 255
                            gs += (p shr 8) and 255
                            bs += p and 255
                        }
                        val n = 2 * r + 1
                        val v = (0xFF shl 24) or ((rs / n) shl 16) or ((gs / n) shl 8) or (bs / n)
                        if (pass == 0) dst[l * w + i] = v else dst[i * w + l] = v
                    }
                }
            }
        }
        b.setPixels(a, 0, w, 0, 0, w, h)
    }

    /**
     * Aperçu d'un extrait pour la timeline : une image JPEG tous les 1/fps s, côté ≤ maxSide,
     * orientée (MediaMetadataRetriever applique la rotation). Image manquante : la précédente.
     */
    fun videoPreview(uri: String, out: String, start: Double, duration: Double, fps: Int, maxSide: Int): Int {
        val dir = File(out)
        dir.mkdirs()
        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(ctx, Uri.parse(uri))
            var vw = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
            var vh = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
            val rot = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
            if (rot == 90 || rot == 270) vw = vh.also { vh = vw }
            if (vw <= 0 || vh <= 0) return 0
            val k = minOf(1.0, maxSide.toDouble() / maxOf(vw, vh))
            val dw = maxOf(2, (vw * k).toInt())
            val dh = maxOf(2, (vh * k).toInt())
            val n = maxOf(1, ceil(duration * fps).toInt())
            var last: Bitmap? = null
            for (i in 0 until n) {
                val us = ((start + i.toDouble() / fps) * 1e6).toLong()
                val bmp = r.getScaledFrameAtTime(us, MediaMetadataRetriever.OPTION_CLOSEST, dw, dh) ?: last ?: continue
                FileOutputStream(File(dir, "f_%03d.jpg".format(i))).use { bmp.compress(Bitmap.CompressFormat.JPEG, 80, it) }
                if (last !== bmp) last?.recycle()
                last = bmp
            }
            last?.recycle()
            return n
        } finally {
            r.release()
        }
    }

    // ───────────────────────── film terminé → galerie (Films/Montages)
    fun saveToGallery(path: String, name: String): String {
        val resolver = ctx.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Video.Media.DISPLAY_NAME, name)
            put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
            put(MediaStore.Video.Media.RELATIVE_PATH, "Movies/Montages")
            put(MediaStore.Video.Media.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), values)
            ?: throw IllegalStateException("enregistrement dans la galerie impossible")
        resolver.openOutputStream(uri)!!.use { o -> File(path).inputStream().use { it.copyTo(o) } }
        values.clear()
        values.put(MediaStore.Video.Media.IS_PENDING, 0)
        resolver.update(uri, values, null, null)
        File(path).delete()
        return uri.toString()
    }

    companion object {
        const val SR = 22050
        // AudioFormat.ENCODING_PCM_24BIT_PACKED et ENCODING_PCM_32BIT (constantes d'Android 12)
        private const val PCM_24BIT_PACKED = 21
        private const val PCM_32BIT = 22
    }
}
