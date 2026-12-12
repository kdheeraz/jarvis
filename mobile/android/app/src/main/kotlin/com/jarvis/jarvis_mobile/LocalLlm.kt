package com.jarvis.jarvis_mobile

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.google.ai.edge.litertlm.Backend
import com.google.ai.edge.litertlm.Content
import com.google.ai.edge.litertlm.Contents
import com.google.ai.edge.litertlm.Conversation
import com.google.ai.edge.litertlm.ConversationConfig
import com.google.ai.edge.litertlm.Engine
import com.google.ai.edge.litertlm.EngineConfig
import com.google.ai.edge.litertlm.Message
import com.google.ai.edge.litertlm.MessageCallback
import com.google.ai.edge.litertlm.OpenApiTool
import com.google.ai.edge.litertlm.SamplerConfig
import com.google.ai.edge.litertlm.ToolCall
import com.google.ai.edge.litertlm.tool
import com.google.gson.Gson
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * On-device LLM (Gemma 4 E2B/E4B via Google LiteRT-LM).
 *
 * Tool calling runs in MANUAL mode: the model's tool calls are sent to Dart,
 * which executes them (same tools + confirmation flow as the cloud providers)
 * and posts the results back with `toolResults`.
 *
 * Events: {id, type: token|done|error, text?, toolCalls?: [{name, args(json)}]}
 */
class LocalLlm(private val ctx: Context, messenger: BinaryMessenger) {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor { r -> Thread(r, "jarvis-llm") }
    private val gson = Gson()
    private var sink: EventChannel.EventSink? = null

    @Volatile private var engine: Engine? = null
    @Volatile private var loadedKey: String? = null
    @Volatile private var loadedBackend: String = ""
    private val conversations = ConcurrentHashMap<String, Conversation>()
    private val pendingCalls = ConcurrentHashMap<String, MutableList<Map<String, Any?>>>()
    private val emitted = ConcurrentHashMap<String, StringBuilder>()

    /** Tool schema passed through verbatim; execution happens in Dart. */
    private class JsonTool(private val json: String) : OpenApiTool {
        override fun getToolDescriptionJsonString() = json
        override fun execute(paramsJsonString: String) = "{}" // unused: manual mode
    }

    init {
        MethodChannel(messenger, "jarvis/llm").setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> result.success(mapOf(
                    "loaded" to (engine != null), "key" to loadedKey, "backend" to loadedBackend))
                "load" -> load(call.argument<String>("path")!!, call.argument<String>("backend") ?: "gpu",
                    call.argument<Int>("maxTokens") ?: 4096, result)
                "unload" -> worker.execute { unload(); main.post { result.success(null) } }
                "start" -> { start(call.arguments as Map<*, *>); result.success(null) }
                "toolResults" -> { toolResults(call.arguments as Map<*, *>); result.success(null) }
                "cancel" -> { cancel(call.argument<String>("id")!!); result.success(null) }
                "end" -> { end(call.argument<String>("id")!!); result.success(null) }
                else -> result.notImplemented()
            }
        }
        EventChannel(messenger, "jarvis/llm/events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(args: Any?, events: EventChannel.EventSink?) { sink = events }
            override fun onCancel(args: Any?) { sink = null }
        })
    }

    private fun emit(m: Map<String, Any?>) {
        main.post { sink?.success(m) }
    }

    // ------------------------------------------------------------------ engine

    private fun load(path: String, backend: String, maxTokens: Int, result: MethodChannel.Result) {
        worker.execute {
            val key = "$path|$backend|$maxTokens"
            if (engine != null && loadedKey == key) {
                main.post { result.success(mapOf("ok" to true, "ms" to 0, "backend" to loadedBackend)) }
                return@execute
            }
            unload()
            if (!File(path).exists()) {
                main.post { result.success(mapOf("ok" to false, "error" to "model file not found: $path")) }
                return@execute
            }
            val t0 = System.currentTimeMillis()
            val tries = if (backend == "gpu") listOf("gpu", "cpu") else listOf("cpu")
            var lastErr: Throwable? = null
            for (b in tries) {
                try {
                    val e = Engine(EngineConfig(
                        modelPath = path,
                        backend = if (b == "gpu") Backend.GPU() else Backend.CPU(),
                        maxNumTokens = maxTokens,
                        cacheDir = ctx.cacheDir.path,
                    ))
                    e.initialize()
                    engine = e
                    loadedKey = key
                    loadedBackend = b
                    val ms = System.currentTimeMillis() - t0
                    main.post { result.success(mapOf("ok" to true, "ms" to ms, "backend" to b,
                        "fellBack" to (b != backend), "gpuError" to lastErr?.message)) }
                    return@execute
                } catch (t: Throwable) {
                    lastErr = t
                }
            }
            main.post { result.success(mapOf("ok" to false, "error" to (lastErr?.toString() ?: "unknown"))) }
        }
    }

    private fun unload() {
        conversations.values.forEach { runCatching { it.close() } }
        conversations.clear()
        runCatching { engine?.close() }
        engine = null
        loadedKey = null
        loadedBackend = ""
    }

    // ------------------------------------------------------------ conversation

    private fun start(a: Map<*, *>) {
        val id = a["id"] as String
        worker.execute {
            val e = engine
            if (e == null) {
                emit(mapOf("id" to id, "type" to "error", "text" to "model not loaded"))
                return@execute
            }
            try {
                // Past turns, with tool calls replayed as call -> result -> reply so
                // the model learns actions only happen through tools.
                val history = mutableListOf<Message>()
                for (h in a["history"] as List<*>) {
                    val m = h as Map<*, *>
                    val text = m["text"] as String
                    if (m["role"] == "user") { history.add(Message.user(text)); continue }
                    val calls = (m["calls"] as List<*>?).orEmpty().map { it as Map<*, *> }
                    if (calls.isNotEmpty()) {
                        @Suppress("UNCHECKED_CAST")
                        history.add(Message.model(Contents.of(emptyList<Content>()), calls.map { c ->
                            ToolCall(c["name"] as String,
                                gson.fromJson(c["args"] as String, Map::class.java) as Map<String, Any>)
                        }, emptyMap()))
                        history.add(Message.tool(Contents.of(calls.map { c ->
                            Content.ToolResponse(c["name"] as String, c["result"] as String)
                        })))
                    }
                    if (text.isNotBlank()) history.add(Message.model(text))
                }
                val tools = (a["tools"] as List<*>).map { tool(JsonTool(it as String)) }
                val conv = e.createConversation(ConversationConfig(
                    systemInstruction = Contents.of(a["system"] as String),
                    initialMessages = history,
                    tools = tools,
                    samplerConfig = SamplerConfig(
                        topK = 40, topP = 0.95,
                        temperature = (a["temperature"] as Number).toDouble(), seed = 0),
                    automaticToolCalling = false,
                ))
                conversations[id] = conv
                send(id, conv, Message.user(a["user"] as String))
            } catch (t: Throwable) {
                emit(mapOf("id" to id, "type" to "error", "text" to t.toString()))
            }
        }
    }

    private fun toolResults(a: Map<*, *>) {
        val id = a["id"] as String
        worker.execute {
            val conv = conversations[id] ?: run {
                emit(mapOf("id" to id, "type" to "error", "text" to "conversation ended"))
                return@execute
            }
            val responses = (a["results"] as List<*>).map { r ->
                val m = r as Map<*, *>
                Content.ToolResponse(m["name"] as String, m["result"] as String)
            }
            send(id, conv, Message.tool(Contents.of(responses)))
        }
    }

    private fun send(id: String, conv: Conversation, msg: Message) {
        pendingCalls[id] = mutableListOf()
        emitted[id] = StringBuilder()
        conv.sendMessageAsync(msg, object : MessageCallback {
            override fun onMessage(message: Message) {
                val text = message.contents.contents
                    .filterIsInstance<Content.Text>().joinToString("") { it.text }
                if (text.isNotEmpty()) {
                    // Chunks are deltas; tolerate cumulative text just in case.
                    val acc = emitted[id]!!
                    val delta = if (acc.isNotEmpty() && text.startsWith(acc)) text.substring(acc.length) else text
                    if (delta.isNotEmpty()) {
                        acc.append(delta)
                        emit(mapOf("id" to id, "type" to "token", "text" to delta))
                    }
                }
                for (tc in message.toolCalls) {
                    pendingCalls[id]?.add(mapOf("name" to tc.name, "args" to gson.toJson(tc.arguments)))
                }
            }
            override fun onDone() {
                emit(mapOf("id" to id, "type" to "done", "toolCalls" to (pendingCalls.remove(id) ?: emptyList())))
            }
            override fun onError(throwable: Throwable) {
                emit(mapOf("id" to id, "type" to "error", "text" to throwable.toString()))
            }
        })
    }

    private fun cancel(id: String) {
        conversations[id]?.let { runCatching { it.cancelProcess() } }
        end(id)
    }

    private fun end(id: String) {
        worker.execute {
            conversations.remove(id)?.let { runCatching { it.close() } }
            pendingCalls.remove(id)
            emitted.remove(id)
        }
    }

    fun destroy() {
        worker.execute { unload() }
    }
}
