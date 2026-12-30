package nexus.android

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.os.Bundle
import android.util.Log
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.concurrent.CancellationException

// Invoked only in a clean CI emulator. Never use real messages in this fixture.
class SpeechCheck:Activity() {
    private val tag="NxSpeechTest"
    override fun onCreate(state:Bundle?) {
        super.onCreate(state)
        Thread {
            try {
                for (permission in listOf(Manifest.permission.INTERNET,Manifest.permission.RECORD_AUDIO)) {
                    check(checkSelfPermission(permission)==PackageManager.PERMISSION_DENIED)
                }
                checkResampling()
                check(TranscriptPack.forLanguage("other")==null)
                val root=File(noBackupFilesDir,"speech-v1").apply { mkdirs() }
                val dir=File(filesDir,"media-cache").apply { mkdirs() }
                for (language in listOf("ru","en")) {
                    val pack=checkNotNull(TranscriptPack.forLanguage(language))
                    check(call("prepare",language)=="missing")
                    val bad=runCatching {
                        "not a model".byteInputStream().use { pack.install(root,it,{},{}) }
                    }
                    check(bad.exceptionOrNull() is TranscriptPack.Invalid && pack.installed(root)==null)
                    val cancelled=runCatching {
                        assets.open("$language.zip").use { pack.install(root,it,{throw CancellationException()},{}) }
                    }
                    check(cancelled.isFailure && root.listFiles()?.none { it.name.startsWith(".") }==true)
                    assets.open("$language.zip").use { pack.install(root,it,{},{}) }
                    check(call("prepare",language)=="ready")
                    Log.i(tag,"$language pinned model verified in isolated process")
                    for (suffix in listOf("m4a","mp4")) {
                        val input=copyFile(dir,"$language.$suffix")
                        val output=call("recognize",language,input.path)
                        check(output.startsWith("done:")) { "failure status: "+output.substringBefore(':') }
                        val words=output.removePrefix("done:").trim().split(" ")
                        val expected=if(language=="ru") setOf("один","два","три","четыре","пять","шесть","семь","восемь","девять","десять")
                            else setOf("one","two","three","four","five","six","seven","eight","nine","ten")
                        val hits=expected.intersect(words.toSet()).size
                        Log.i(tag,"$language $suffix decoded, $hits matching numbers")
                        check(hits>=2)
                    }
                }
                check(call("recognize","en",copyFile(dir,"silent.mp4").path)=="failed")
                check(call("recognize","en",copyFile(filesDir,"en.m4a").path)=="failed")
                val ticket=UUID.randomUUID().toString()
                LocalTranscript.command(this,"recognize",ticket,"en",File(dir,"en.m4a").path)
                LocalTranscript.command(this,"cancel",ticket,"en","")
                check(LocalTranscript.command(this,"poll",ticket,"en","")=="cancelled")
                check(call("prepare","en")=="ready")
                Log.i(tag,"PASS offline audio and round video")
            } catch(t:Throwable) {
                Log.e(tag,"FAIL offline speech check",t)
            }
        }.start()
    }

    private fun copyFile(dir:File,name:String):File {
        val dest=File(dir,name)
        assets.open(name).use { input -> dest.outputStream().use { input.copyTo(it) } }
        return dest
    }

    private fun call(command:String,lang:String,path:String=""):String {
        val id=UUID.randomUUID().toString()
        try {
            var result=LocalTranscript.command(this,command,id,lang,path)
            repeat(1200) {
                if(result!="preparing" && result!="listening" && !result.startsWith("partial:")) return result
                Thread.sleep(100)
                result=LocalTranscript.command(this,"poll",id,lang,"")
            }
            error("timeout")
        } finally { LocalTranscript.command(this,"cancel",id,lang,"") }
    }

    private fun checkResampling() {
        for (rate in listOf(8000,16000,22050,44100,48000)) {
            var n=0
            val pcm=TranscriptPcm(rate,2) { data,count ->
                check((0 until count).all { data[it].toInt()==300 })
                n+=count
            }
            repeat(2) {
                val b=ByteBuffer.allocate(rate*2).order(ByteOrder.LITTLE_ENDIAN)
                repeat(rate/2) { b.putShort(200);b.putShort(400) }
                b.flip()
                pcm.feed(b,false)
            }
            pcm.finish()
            check(n==16000)
        }
        check(runCatching { TranscriptPcm(16000,1){_,_->}.feed(ByteBuffer.wrap(ByteArray(1)),false) }.isFailure)
        Log.i(tag,"PASS continuous PCM downmix and rate conversion")
    }
}
