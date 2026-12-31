package nexus.android
import android.view.MotionEvent
class Launch : androidx.appcompat.app.AppCompatActivity() {
    private val video = RoundVideoHost(this)
    override fun dispatchTouchEvent(e: MotionEvent): Boolean {
        video.observe(e)
        return super.dispatchTouchEvent(e)
    }
    override fun onCreate(state: android.os.Bundle?) {
        super.onCreate(state)
        val chat = android.widget.FrameLayout(this)
        chat.background = android.graphics.drawable.GradientDrawable(
          android.graphics.drawable.GradientDrawable.Orientation.TL_BR,
          intArrayOf(0xff191925.toInt(),0xff7052bc.toInt(),0xff102040.toInt()))
        chat.addView(android.widget.Button(this).apply {
            text = "Video"
            contentDescription = "Видеосообщение"
            setOnTouchListener { _, event ->
                if (event.actionMasked == MotionEvent.ACTION_DOWN) {
                    video.open(java.io.File(cacheDir, "video-note-${System.currentTimeMillis()}.mp4").absolutePath)
                }
                true
            }
        },android.widget.FrameLayout.LayoutParams(220,180,android.view.Gravity.BOTTOM or android.view.Gravity.RIGHT))
        setContentView(chat)
    }
}
object MediaBridge {
    fun postVideoNote(path: String, duration: Double) = Unit
    fun postVideoError(message: String) { error(message) }
}
