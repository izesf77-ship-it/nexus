package nexus.android
class Launch : androidx.appcompat.app.AppCompatActivity() {
    override fun onCreate(state: android.os.Bundle?) {
        super.onCreate(state)
        LiveKitBridge.attach(this)
        setContentView(android.widget.Button(this).apply {
            text = "Answer"
            setOnClickListener {
                startActivity(android.content.Intent(context, LiveKitCallActivity::class.java).apply {
                    putExtra(LiveKitCallActivity.EXTRA_URL, "ws://10.0.2.2:7880")
                    putExtra(LiveKitCallActivity.EXTRA_TOKEN, "test")
                    putExtra(LiveKitCallActivity.EXTRA_CALL_ID, "regression")
                    putExtra(LiveKitCallActivity.EXTRA_E2EE_KEY, android.util.Base64.encodeToString(ByteArray(32){ it.toByte() }, 2))
                    putExtra(LiveKitCallActivity.EXTRA_VIDEO, true)
                })
            }
        })
    }
}
object MediaBridge {
    fun callVisible(a: android.app.Activity, visible: Boolean) = Unit
}
