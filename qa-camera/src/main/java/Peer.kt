package nexus.android

import android.content.Context
import android.util.Log
import io.livekit.android.LiveKit
import io.livekit.android.RoomOptions
import io.livekit.android.events.RoomEvent
import io.livekit.android.room.track.VideoTrack
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.collect
import java.util.concurrent.atomic.AtomicBoolean

// Subscribe only in the isolated local emulator room. No user or server data.
fun startProbe(ctx: Context, scope: CoroutineScope) {
    val tag = "NexusLiveKitSession"
    val options = checkNotNull(LiveKitE2EE.buildOptions(ByteArray(32){ it.toByte() }))
    val peer = LiveKit.create(ctx,RoomOptions(e2eeOptions = options))
    val received = AtomicBoolean(false)
    scope.launch {
        try {
            peer.events.events.collect { event ->
                when (event) {
                    is RoomEvent.TrackSubscribed -> {
                        val track = event.track
                        Log.i(tag, "PEER_TRACK " + track.kind)
                        if (track is VideoTrack) {
                            track.addRenderer { frame ->
                                if (frame.rotatedWidth > 0 && received.compareAndSet(false,true)) Log.i(tag,"PEER_VIDEO_DECODED")
                            }
                        }
                    }
                    is RoomEvent.TrackE2EEStateEvent -> Log.i(tag, "PEER_CRYPTOR " + event.state)
                    else -> Unit
                }
            }
        } finally {
            peer.disconnect()
            peer.release()
        }
    }
    scope.launch {
        peer.connect("ws://10.0.2.2:7880", "test-peer")
        Log.i(tag,"PEER_READY")
    }
}
