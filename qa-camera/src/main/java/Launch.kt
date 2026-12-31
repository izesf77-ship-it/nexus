package nexus.android

class Launch : android.app.Activity() {
    override fun onCreate(state: android.os.Bundle?) {
        super.onCreate(state)
        startActivity(android.content.Intent(this, VideoNoteRecordActivity::class.java))
        finish()
    }
}
object MediaBridge {
    fun postVideoNote(path: String, duration: Double) = Unit
    fun postVideoError(message: String) { error(message) }
}
