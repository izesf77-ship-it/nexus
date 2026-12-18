package nexus.android

import android.app.Activity
import android.graphics.*
import android.view.*
import android.widget.*
import kotlin.math.*

/** Same square export, circular preview and 1–4× framing as AvatarCropView. */
internal class ProfileCrop(
    private val host: Activity,
    private val bitmap: Bitmap,
    private val done: (Bitmap?) -> Unit
) : View(host) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private var zoom = 1f
    private var dx = 0f
    private var dy = 0f
    private var x0 = 0f
    private var y0 = 0f
    private val side get() = min(width,height)*0.90f
    private val factor get() = side * zoom / min(bitmap.width,bitmap.height)
    private val density get() = resources.displayMetrics.density
    private val detector = ScaleGestureDetector(host, object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
        override fun onScale(detector: ScaleGestureDetector): Boolean {
            zoom = (zoom * detector.scaleFactor).coerceIn(1f, 4f)
            clamp()
            return true
        }
    })

    fun present() {
        val root = LinearLayout(host).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setBackgroundColor(Color.BLACK)
            setPadding(0,(42*density).toInt(),0,(42*density).toInt())
        }
        fun label(title: String, size: Float, action: (() -> Unit)? = null) =
            TextView(host).apply {
                text = title
                textSize = size
                setTextColor(Color.WHITE)
                gravity = Gravity.CENTER
                setPadding(0,(14*density).toInt(),0,(14*density).toInt())
                if (action != null) setOnClickListener { action() }
            }
        val bar = LinearLayout(host)
        bar.addView(label("Отмена",15f) { done(null) },LinearLayout.LayoutParams(0,-2,1f))
        bar.addView(label("Фото профиля",16f),LinearLayout.LayoutParams(0,-2,1.6f))
        bar.addView(label("Готово",15f) {
            if (side > 0) {
                val out = Bitmap.createBitmap(512,512,Bitmap.Config.ARGB_8888)
                drawPhoto(Canvas(out),512f)
                done(out)
            }
        },LinearLayout.LayoutParams(0,-2,1f))
        root.addView(bar,LinearLayout.LayoutParams(-1,-2))
        root.addView(this,LinearLayout.LayoutParams(-1,0,1f))
        root.addView(label("Перетащите и увеличьте, чтобы выбрать кадр",13f))
        root.addView(label("Сбросить",15f) { zoom=1f; dx=0f; dy=0f; invalidate() })
        host.setContentView(root)
    }

    private fun clamp() {
        val x = max(0f,(bitmap.width*factor-side)/2)
        val y = max(0f,(bitmap.height*factor-side)/2)
        dx=dx.coerceIn(-x,x)
        dy=dy.coerceIn(-y,y)
        invalidate()
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        detector.onTouchEvent(event)
        if (event.actionMasked == MotionEvent.ACTION_MOVE && event.pointerCount == 1) {
            dx += event.x-x0
            dy += event.y-y0
            clamp()
        }
        val index = if (event.actionMasked == MotionEvent.ACTION_POINTER_UP && event.actionIndex == 0) 1 else 0
        x0=event.getX(index)
        y0=event.getY(index)
        return true
    }

    private fun drawPhoto(canvas: Canvas, target: Float) {
        val ratio = target / side
        val w = bitmap.width * factor * ratio
        val h = bitmap.height * factor * ratio
        val left = (target-w)/2 + dx*ratio
        val top = (target-h)/2 + dy*ratio
        canvas.drawBitmap(bitmap,null,RectF(left,top,left+w,top+h),paint)
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (side <= 0) return
        canvas.save()
        canvas.translate((width-side)/2,(height-side)/2)
        canvas.clipPath(Path().apply { addCircle(side/2,side/2,side/2,Path.Direction.CW) })
        drawPhoto(canvas,side)
        canvas.restore()
    }
}
