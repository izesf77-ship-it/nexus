package nexus.android

import android.content.Context
import org.json.JSONObject
import org.vosk.LibVosk
import org.vosk.LogLevel
import org.vosk.Model
import org.vosk.Recognizer
import java.io.File
import java.util.concurrent.CancellationException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Exactly one decoder/model at a time, even while the user changes language.
 * Results stay in this short-lived job; never pass them to the shared event
 * router, notifications, diagnostics, Intent extras or persistent storage. */
internal object LocalTranscript {
    private val worker=Executors.newSingleThreadScheduledExecutor()
    private class Job(val id:String) {
        @Volatile var state="preparing"
        @Volatile var lastPoll=System.nanoTime()
        fun check() {
            if(current!==this || System.nanoTime()-lastPoll>60_000_000_000L) throw CancellationException()
        }
        fun publish(value:String) { check();state=value }
    }
    @Volatile private var current:Job?=null
    private val ticket=Regex("[0-9a-fA-F-]{36}")

    @Synchronized fun command(context:Context,command:String,id:String,language:String,value:String):String {
        if(!ticket.matches(id)) return "unavailable"
        val previous=current
        when(command) {
            "poll" -> {
                if(previous==null || previous.id!=id) return "cancelled"
                previous.lastPoll=System.nanoTime()
                return previous.state
            }
            "cancel" -> {
                if(previous?.id==id) { current=null; previous.state="cancelled" }
                return "cancelled"
            }
            "prepare","download","recognize" -> Unit
            else -> return "unavailable"
        }
        val model=TranscriptPack.forLanguage(language) ?: return "unavailable"
        val app=context.applicationContext
        val job=Job(id)
        current=job
        previous?.state="cancelled"
        worker.execute {
            try {
                job.check()
                val root=File(app.noBackupFilesDir,"speech-v1")
                if(command=="download" && model.installed(root)==null) {
                    job.publish("download:0")
                    model.download(root,job::check) { job.publish("download:$it") }
                }
                val dir=model.installed(root)
                when {
                    dir==null -> job.publish("missing")
                    command!="recognize" -> job.publish("ready")
                    else -> {
                        val input=File(value).canonicalFile
                        require(input.path.startsWith(app.dataDir.canonicalPath+File.separator))
                        require(input.parentFile?.name in setOf("outbox","media-cache") && input.isFile)
                        job.publish("listening")
                        val result=TranscriptEngine.read(dir,input,job::check) { job.publish("partial:$it") }
                        job.publish(if(result.isBlank()) "empty" else "done:$result")
                    }
                }
            } catch (_:CancellationException) {
                job.state="cancelled"
            } catch (_:TranscriptAudio.Limit) {
                job.state="limit"
            } catch (_:TranscriptPack.Space) {
                job.state="space"
            } catch (_:TranscriptPack.Invalid) {
                job.state="invalid"
            } catch (_:LinkageError) {
                job.state="unavailable"
            } catch (_:Exception) {
                job.state=if(command=="download") "network" else "failed"
            } finally {
                // In case the Swift view vanishes without delivering cancel.
                worker.schedule({ expire(job) },60,TimeUnit.SECONDS)
            }
        }
        return "preparing"
    }
    @Synchronized private fun expire(job:Job) {
        if(current===job) current=null
        job.state="cancelled"
    }
}

internal object TranscriptEngine {
    fun read(dir:File,audio:File,checkActive:()->Unit,partial:(String)->Unit):String {
        checkActive()
        LibVosk.setLogLevel(LogLevel.WARNINGS)
        val output=StringBuilder()
        fun join(value:String):String {
            val text=value.trim()
            if(output.length+text.length>64000) throw TranscriptAudio.Limit()
            return if(output.isNotEmpty() && text.isNotEmpty()) " $text" else text
        }
        fun append(json:String) { output.append(join(JSONObject(json).optString("text"))) }
        Model(dir.path).use { model ->
            checkActive()
            Recognizer(model,16000f).use { recognizer ->
                var lastUpdate=0L
                TranscriptAudio.decode(audio,checkActive) { chunk,length ->
                    checkActive()
                    if(recognizer.acceptWaveForm(chunk,length)) append(recognizer.result)
                    val now=System.nanoTime()
                    if(now-lastUpdate>400_000_000L) {
                        val words=join(JSONObject(recognizer.partialResult).optString("partial"))
                        partial(output.toString()+words)
                        lastUpdate=now
                    }
                }
                checkActive()
                append(recognizer.finalResult)
            }
        }
        return output.toString()
    }
}
