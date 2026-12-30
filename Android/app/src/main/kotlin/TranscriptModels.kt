package nexus.android

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.net.URI
import java.security.MessageDigest
import java.util.zip.ZipInputStream
import javax.net.ssl.HttpsURLConnection

/** Public language packs only. No account data, media paths or chat APIs. */
internal class TranscriptPack private constructor(val name:String, val bytes:Long, val sha256:String) {
    companion object {
        private val russian = TranscriptPack("vosk-model-small-ru-0.22",46236750L,
            "961d5ff98a17f4aa6de69864d0aa71fa5bac682301d2b5d17a3f24c5c99a46d4")
        private val english = TranscriptPack("vosk-model-small-en-us-0.15",41205931L,
            "30f26242c4eb449f948e42cb302dd7a686cb29a3423a8367f99ff41780942498")
        fun forLanguage(language:String) = when(language) {
            "ru" -> russian
            "en" -> english
            else -> null
        }
        private val allowed = setOf("README","am/final.mdl","conf/model.conf","conf/mfcc.conf",
            "graph/phones/word_boundary.int","graph/Gr.fst","graph/HCLr.fst","graph/disambig_tid.int",
            "ivector/final.dubm","ivector/global_cmvn.stats","ivector/final.ie","ivector/final.mat",
            "ivector/splice.conf","ivector/online_cmvn.conf")
    }

    class Invalid : IOException()
    class Space : IOException()

    fun installed(root:File):File? {
        val dir=File(root,name)
        val stamp=File(dir,".ready")
        return dir.takeIf { stamp.length()==64L && stamp.readText()==sha256 &&
            allowed.all { File(dir,it).length()>0 } }
    }

    fun download(root:File, checkActive:()->Unit, progress:(Int)->Unit) {
        checkActive()
        root.mkdirs()
        if (root.usableSpace < 160L*1024*1024) throw Space()
        val connection=URI.create("https://alphacephei.com/vosk/models/$name.zip").toURL().openConnection() as HttpsURLConnection
        try {
            connection.instanceFollowRedirects=false
            connection.useCaches=false
            connection.connectTimeout=15000
            connection.readTimeout=20000
            connection.setRequestProperty("Accept-Encoding","identity")
            if (connection.responseCode!=200) throw IOException()
            connection.inputStream.use { install(root,it,checkActive,progress) }
        } finally { connection.disconnect() }
    }

    // Only the single transcription worker writes here. Verify the pinned
    // archive before extraction. No paths from an entry are used unless listed.
    fun install(root:File, source:InputStream, checkActive:()->Unit, progress:(Int)->Unit) {
        val archive=File(root,".incoming.zip")
        val staging=File(root,".extracting")
        val output=File(root,name)
        val buf=ByteArray(65536)
        try {
            staging.deleteRecursively()
            val hash=MessageDigest.getInstance("SHA-256")
            var total=0L
            archive.outputStream().use { out ->
                while (true) {
                    checkActive()
                    val n=source.read(buf)
                    if(n<0) break
                    total+=n
                    if(total>bytes) throw Invalid()
                    hash.update(buf,0,n)
                    out.write(buf,0,n)
                    progress((total*100/bytes).toInt())
                }
            }
            if(total!=bytes || hash.digest().joinToString(""){"%02x".format(it)}!=sha256) throw Invalid()
            if(!staging.mkdir()) throw IOException()
            val expected=allowed.toMutableSet()
            ZipInputStream(archive.inputStream().buffered()).use { zip ->
                var expanded=0L
                var count=0
                while(true) {
                    checkActive()
                    val entry=zip.nextEntry ?: break
                    if(++count>40 || !entry.name.startsWith("$name/")) throw Invalid()
                    if(entry.isDirectory) {
                        if(zip.read()!=-1) throw Invalid()
                        continue
                    }
                    val relative=entry.name.removePrefix("$name/")
                    if(!expected.remove(relative)) throw Invalid()
                    val target=File(staging,relative)
                    target.parentFile?.mkdirs()
                    target.outputStream().use { out ->
                        while(true) {
                            checkActive()
                            val n=zip.read(buf)
                            if(n<0) break
                            expanded+=n
                            if(expanded>110L*1024*1024) throw Invalid()
                            out.write(buf,0,n)
                        }
                    }
                    if(target.length()==0L) throw Invalid()
                }
            }
            if(expected.isNotEmpty()) throw Invalid()
            checkActive()
            File(staging,".ready").writeText(sha256)
            if(output.exists() && !output.deleteRecursively()) throw IOException()
            if(!staging.renameTo(output)) throw IOException()
        } finally {
            archive.delete()
            staging.deleteRecursively()
        }
    }
}
