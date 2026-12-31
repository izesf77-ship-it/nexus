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
    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        val chat = findViewById<android.view.ViewGroup>(android.R.id.content).getChildAt(0) as android.view.ViewGroup
        if (intent.getBooleanExtra("two_fingers", false)) chat.postDelayed({
            val first = chat.getChildAt(0)
            val properties = Array(2) { MotionEvent.PointerProperties().apply {
                id = it
                toolType = MotionEvent.TOOL_TYPE_FINGER
            } }
            val coords = Array(2) { MotionEvent.PointerCoords().apply { pressure = 1f; size = 1f } }
            fun center(index: Int, view: android.view.View) {
                val pos = IntArray(2)
                view.getLocationInWindow(pos)
                coords[index].x = pos[0] + view.width / 2f
                coords[index].y = pos[1] + view.height / 2f
            }
            val start = android.os.SystemClock.uptimeMillis()
            fun dispatch(action: Int, count: Int) {
                val event = MotionEvent.obtain(start, android.os.SystemClock.uptimeMillis(),
                    action, count, properties, coords, 0, 0, 1f, 1f, 0, 0,
                    android.view.InputDevice.SOURCE_TOUCHSCREEN, 0)
                dispatchTouchEvent(event)
                event.recycle()
            }
            center(0, first)
            dispatch(MotionEvent.ACTION_DOWN, 1)
            chat.postDelayed({
                fun find(v: android.view.View): android.view.View? {
                    if (v.contentDescription == "Переключить камеру" && v.isEnabled && v.isShown) return v
                    if (v is android.view.ViewGroup) {
                        for (i in 0 until v.childCount) find(v.getChildAt(i))?.let { return it }
                    }
                    return null
                }
                val flip = checkNotNull(find(window.decorView))
                center(1, flip)
                dispatch(MotionEvent.ACTION_POINTER_DOWN or (1 shl 8), 2)
                dispatch(MotionEvent.ACTION_POINTER_UP or (1 shl 8), 2)
                chat.postDelayed({ dispatch(MotionEvent.ACTION_UP, 1) }, 200)
            }, 7500)
        }, 1200)
    }
}
object MediaBridge {
    fun postVideoNote(path: String, duration: Double) = Unit
    fun postVideoError(message: String) { error(message) }
}
