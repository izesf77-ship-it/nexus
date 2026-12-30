package nexus.android

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaCodecList
import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** Stream mono PCM directly to the recognizer. Never export the video, use
 * a network-capable URI, start the microphone, or write decoded audio to disk. */
internal object TranscriptAudio {
    const val MAX_SECONDS = 1200
    private const val MAX_BYTES = 128L * 1024 * 1024
    class Limit : Exception()
    fun decode(file: File, checkActive: () -> Unit, consume: (ShortArray,Int) -> Unit) {
        if (file.length() !in 1..MAX_BYTES) throw Limit()
        val extractor = MediaExtractor()
        try {
            FileInputStream(file).use { extractor.setDataSource(it.fd) }
            val track = (0 until extractor.trackCount).firstOrNull {
                extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME) == MediaFormat.MIMETYPE_AUDIO_AAC
            } ?: error("No AAC audio")
            extractor.selectTrack(track)
            val format = extractor.getTrackFormat(track)
            if (format.containsKey(MediaFormat.KEY_DURATION) &&
                format.getLong(MediaFormat.KEY_DURATION) > MAX_SECONDS * 1_000_000L) throw Limit()
            require(format.getInteger(MediaFormat.KEY_CHANNEL_COUNT) in 1..2)
            require(format.getInteger(MediaFormat.KEY_SAMPLE_RATE) in 8000..96000)
            checkActive()
            val name = MediaCodecList(MediaCodecList.REGULAR_CODECS).findDecoderForFormat(format)
                ?: error("No decoder")
            val codec = MediaCodec.createByCodecName(name)
            try {
                codec.configure(format, null, null, 0)
                codec.start()
                try {
                    drain(codec,extractor,checkActive,consume)
                } finally { codec.stop() }
            } finally { codec.release() }
        } finally { extractor.release() }
    }

    private fun drain(codec: MediaCodec, extractor: MediaExtractor,
                      checkActive: () -> Unit, consume: (ShortArray,Int) -> Unit) {
        var inputEnded = false
        var stalled = 0
        var packets = 0
        val info = MediaCodec.BufferInfo()
        var samples: TranscriptPcm? = null
        while (true) {
            checkActive()
            if (++stalled > 500) error("Stalled codec")
            if (!inputEnded) {
                val index = codec.dequeueInputBuffer(10_000)
                if (index >= 0) {
                    if (++packets > 250_000) throw Limit()
                    val buffer = requireNotNull(codec.getInputBuffer(index))
                    val size = extractor.readSampleData(buffer,0)
                    if (size < 0) {
                        codec.queueInputBuffer(index,0,0,0L,MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        inputEnded = true
                    } else {
                        require(size > 0 && size <= buffer.capacity())
                        codec.queueInputBuffer(index,0,size,extractor.sampleTime,0)
                        extractor.advance()
                    }
                    stalled = 0
                }
            }
            val index = codec.dequeueOutputBuffer(info,10_000)
            if (index < 0) continue
            try {
                if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                    val raw = requireNotNull(codec.getOutputBuffer(index))
                    raw.position(info.offset)
                    raw.limit(info.offset + info.size)
                    val fmt = codec.getOutputFormat(index)
                    val rate = fmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                    val channels = fmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                    val encoding = if (fmt.containsKey(MediaFormat.KEY_PCM_ENCODING))
                        fmt.getInteger(MediaFormat.KEY_PCM_ENCODING) else AudioFormat.ENCODING_PCM_16BIT
                    require(encoding == AudioFormat.ENCODING_PCM_16BIT || encoding == AudioFormat.ENCODING_PCM_FLOAT)
                    val pcm = samples ?: TranscriptPcm(rate,channels,consume).also { samples = it }
                    require(pcm.rate == rate && pcm.channels == channels)
                    pcm.feed(raw.order(ByteOrder.nativeOrder()),encoding == AudioFormat.ENCODING_PCM_FLOAT)
                    stalled = 0
                }
            } finally { codec.releaseOutputBuffer(index,false) }
            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
        }
        requireNotNull(samples).finish()
    }
}

/** Area-weighted conversion, continuous across codec buffer boundaries. */
internal class TranscriptPcm(val rate: Int, val channels: Int, private val consume: (ShortArray, Int) -> Unit) {
    private val chunk = ShortArray(4000)
    private var used = 0
    private var weight = 0
    private var sum = 0L
    private var frames = 0L
    init { require(rate in 8000..96000 && channels in 1..2) }
    fun feed(b: ByteBuffer, floating: Boolean) {
        val frameSize = channels * (if (floating) 4 else 2)
        require(b.remaining() % frameSize == 0)
        frames += b.remaining()/frameSize
        if (frames > rate.toLong()*TranscriptAudio.MAX_SECONDS) throw TranscriptAudio.Limit()
        while (b.hasRemaining()) {
            var mono = 0
            repeat(channels) {
                mono += if (floating) (b.float.coerceIn(-1f,1f)*32767f).toInt() else b.short.toInt()
            }
            mono /= channels
            var remaining = 16000
            while (remaining > 0) {
                val take = minOf(rate-weight,remaining)
                sum += mono.toLong()*take
                weight += take
                remaining -= take
                if (weight == rate) {
                    chunk[used++] = (sum/rate).toShort()
                    sum = 0
                    weight = 0
                    if (used == chunk.size) {
                        consume(chunk,used)
                        used = 0
                    }
                }
            }
        }
    }
    fun finish() {
        if (used > 0) consume(chunk,used)
        used = 0
        chunk.fill(0)
    }
}
