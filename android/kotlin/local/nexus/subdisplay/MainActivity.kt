package local.nexus.subdisplay

import android.app.Activity
import android.content.Intent
import android.content.pm.ActivityInfo
import android.media.MediaCodec
import android.media.MediaFormat
import android.net.LocalServerSocket
import android.net.LocalSocket
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.util.Log
import android.view.Gravity
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.util.ArrayDeque
import java.util.TreeMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

private const val TAG = "SubDisplay"
private const val SOCKET = "local.nexus.subdisplay"
private const val IDLE_MS = 20000L

// Mac to tablet
private const val CONFIG = 1
private const val FRAME = 2
private const val PING = 3
private const val BYE = 4

// Tablet to Mac
private const val HELLO = 1
private const val PONG = 2
private const val RELEASED = 3
private const val RENDERED = 4
private const val R_BYE = 5
private const val TOUCH = 6 // seq = action, a = position, b = scroll distance; see TouchReader

/** Receives H.264 tiles over an adb-forwarded local socket and shows them side by side (stacked in portrait). */
class MainActivity : Activity() {
  private lateinit var root: FrameLayout
  private lateinit var hint: TextView
  private var top = "auto"
  private var screen: LinearLayout? = null
  private val idle = Runnable { finish() } // do not keep the screen on when the Mac is gone
  private lateinit var codecThread: HandlerThread
  private lateinit var netThread: HandlerThread
  private lateinit var codecH: Handler
  private lateinit var netH: Handler
  @Volatile private var server: LocalServerSocket? = null
  @Volatile private var client: LocalSocket? = null
  @Volatile private var out: DataOutputStream? = null
  @Volatile private var closing = false
  private var tiles = emptyList<Tile>() // codec thread only
  private val recv = LongArray(256) // arrival of the last tile of each frame

  override fun onCreate(b: Bundle?) {
    super.onCreate(b)
    takeTop(intent)
    orient(intent.getBooleanExtra("portrait", top == "up" || top == "down"))
    window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON or WindowManager.LayoutParams.FLAG_SECURE) // no screenshots or recordings by other apps
    hint = TextView(this).apply {
      text = "Macからの接続を待っています"
      setTextColor(0xffaaaaaa.toInt())
      textSize = 18f
    }
    root = FrameLayout(this).apply {
      setBackgroundColor(0xff000000.toInt())
      addView(hint, FrameLayout.LayoutParams(-2, -2, Gravity.CENTER))
      setOnTouchListener(TouchReader(this@MainActivity) { action, x, y, dx, dy -> send(TOUCH, action, pair(x.coerceIn(0f, 1f), y.coerceIn(0f, 1f)), pair(dx, dy)) })
    }
    setContentView(root)
    root.postDelayed(idle, IDLE_MS)
    codecThread = HandlerThread("codec", Process.THREAD_PRIORITY_URGENT_DISPLAY).apply { start() }
    codecH = Handler(codecThread.looper)
    netThread = HandlerThread("netout", Process.THREAD_PRIORITY_DISPLAY).apply { start() }
    netH = Handler(netThread.looper)
    thread(name = "net") { serve() }
  }

  override fun onNewIntent(i: Intent) {
    super.onNewIntent(i)
    takeTop(i)
  }

  /** subdisplay.sh says where the tablet's top edge points. It is stored because the Mac's own (re)starts do not repeat it. */
  private fun takeTop(i: Intent) {
    val p = getSharedPreferences("view", MODE_PRIVATE)
    if (i.hasExtra("top")) p.edit().putString("top", i.getStringExtra("top")).apply()
    top = p.getString("top", null) ?: "auto"
  }

  private fun orient(portrait: Boolean) {
    requestedOrientation = when {
      portrait && top == "up" -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
      portrait && top == "down" -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_PORTRAIT
      portrait -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
      top == "left" -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
      top == "right" -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE
      else -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
    }
  }

  override fun onWindowFocusChanged(f: Boolean) {
    super.onWindowFocusChanged(f)
    if (!f) return
    window.insetsController?.run {
      systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
      hide(WindowInsets.Type.systemBars())
    }
  }

  /** Leaving the screen (Home/Back/lock) ends the session, which also removes the display on the Mac. */
  override fun onStop() {
    super.onStop()
    if (!isChangingConfigurations) {
      sayBye()
      finish()
    }
  }

  override fun onDestroy() {
    super.onDestroy()
    sayBye()
    netH.postDelayed({ closeQuietly(); netThread.quitSafely() }, 200)
    codecH.post { releaseTiles(); codecThread.quitSafely() }
  }

  private fun sayBye() {
    if (closing) return
    closing = true
    send(R_BYE, 0, 0, 0)
  }

  private fun closeQuietly() {
    try { client?.close() } catch (_: IOException) {}
    try {
      server?.let { s ->
        LocalSocket().use { it.connect(s.localSocketAddress) } // unblock accept()
        s.close()
      }
    } catch (_: IOException) {}
  }

  private fun send(type: Int, seq: Int, a: Long, b: Long) {
    netH.post {
      val o = out ?: return@post
      val r = ByteBuffer.allocate(24).putInt(type).putInt(seq).putLong(a).putLong(b)
      try { o.write(r.array()); o.flush() } catch (_: IOException) { out = null }
    }
  }

  /** Two fractions of the screen in one number, in units of 1/65535. */
  private fun pair(x: Float, y: Float) = ((x * 65535).toLong() shl 32) or ((y * 65535).toLong() and 0xffffffffL)

  private fun serve() {
    Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)
    val srv = try { LocalServerSocket(SOCKET) } catch (e: IOException) {
      Log.e(TAG, "listen", e)
      runOnUiThread { finish() }
      return
    }
    server = srv
    while (!closing) {
      try {
        srv.accept().use { s ->
          val uid = s.peerCredentials.uid
          if (closing) return
          if (uid != Process.SHELL_UID && uid != 0) {
            Log.w(TAG, "refused uid $uid")
            continue
          }
          client = s
          root.removeCallbacks(idle)
          out = DataOutputStream(s.outputStream)
          send(HELLO, 1, 0, 0)
          read(DataInputStream(s.inputStream.buffered(1 shl 17)))
        }
      } catch (e: IOException) {
        Log.i(TAG, "link closed: $e")
      } finally {
        out = null
        client = null
      }
      if (!closing) runOnUiThread { showWaiting() }
    }
  }

  private fun showWaiting() {
    hint.visibility = View.VISIBLE
    screen?.let { root.removeView(it) }
    screen = null
    root.removeCallbacks(idle)
    root.postDelayed(idle, IDLE_MS)
  }

  private fun read(input: DataInputStream) {
    while (!closing) {
      val len = input.readInt()
      val type = input.readUnsignedByte()
      val tile = input.readUnsignedByte()
      input.readUnsignedShort()
      val seq = input.readInt()
      if (len < 0 || len > 8 shl 20) throw IOException("bad length $len")
      val d = ByteArray(len)
      input.readFully(d)
      val t = System.nanoTime()
      when (type) {
        FRAME -> codecH.post { tiles.getOrNull(tile)?.feed(d, seq, t) }
        PING -> send(PONG, 0, ByteBuffer.wrap(d).long, t)
        CONFIG -> configure(String(d))
        BYE -> {
          closing = true
          runOnUiThread { finish() }
          return
        }
      }
    }
  }

  private fun configure(c: String) {
    val p = c.trim().split(" ")
    val n = p[0].toInt()
    val w = p[1].toInt()
    val h = p[2].toInt()
    val portrait = p.getOrNull(3) == "1"
    Log.i(TAG, "config $c")
    codecH.post {
      releaseTiles()
      tiles = List(n) { Tile(it, w, h) }
    }
    runOnUiThread {
      hint.visibility = View.GONE
      screen?.let { root.removeView(it) }
      orient(portrait)
      val l = LinearLayout(this) // weights keep the tiles filling the screen when the system bars disappear later
      l.orientation = if (portrait) LinearLayout.VERTICAL else LinearLayout.HORIZONTAL
      repeat(n) { l.addView(tileView(it), if (portrait) LinearLayout.LayoutParams(-1, 0, 1f) else LinearLayout.LayoutParams(0, -1, 1f)) }
      root.addView(l, FrameLayout.LayoutParams(-1, -1))
      screen = l
    }
  }

  private fun tileView(idx: Int) = SurfaceView(this).apply {
    holder.addCallback(object : SurfaceHolder.Callback {
      override fun surfaceCreated(s: SurfaceHolder) { codecH.post { tiles.getOrNull(idx)?.start(s) } }
      override fun surfaceChanged(s: SurfaceHolder, f: Int, w: Int, h: Int) {}
      override fun surfaceDestroyed(s: SurfaceHolder) = runBlocking { tiles.getOrNull(idx)?.let { if (it.holder === s) it.stop() } }
    })
  }

  /** Runs r on the codec thread and waits, because a surface must not be used after surfaceDestroyed returns. */
  private fun runBlocking(r: () -> Unit) {
    val l = CountDownLatch(1)
    if (codecH.post { try { r() } finally { l.countDown() } })
      try { l.await(1, TimeUnit.SECONDS) } catch (_: InterruptedException) {}
  }

  private fun releaseTiles() {
    tiles.forEach { it.stop() }
    tiles = emptyList()
  }

  /** Shows a frame only when every tile has decoded it, so the halves never get out of step. */
  private fun present() {
    val first = tiles.firstOrNull() ?: return
    val best = first.ready.keys.lastOrNull { seq -> tiles.all { seq in it.ready } } ?: return
    val now = System.nanoTime()
    for (t in tiles) {
      val codec = t.codec ?: continue
      while (t.ready.isNotEmpty() && t.ready.firstKey() < best) codec.releaseOutputBuffer(t.ready.pollFirstEntry()!!.value, false)
      t.ready.remove(best)?.let { codec.releaseOutputBuffer(it, now) }
    }
    send(RELEASED, best, 0, now)
  }

  private class Packet(val data: ByteArray, val seq: Int)

  /** One decoder and its surface. Everything here runs on the codec thread. */
  private inner class Tile(val id: Int, val w: Int, val h: Int) {
    var codec: MediaCodec? = null
    var holder: SurfaceHolder? = null
    val inputs = ArrayDeque<Int>()
    val waiting = ArrayDeque<Packet>()
    val ready = TreeMap<Int, Int>() // frame number to output buffer

    fun start(s: SurfaceHolder) {
      try {
        holder = s
        val f = MediaFormat.createVideoFormat("video/avc", w, h)
        f.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 1 shl 20)
        f.setInteger(MediaFormat.KEY_PRIORITY, 0)
        // KEY_LOW_LATENCY must stay unset: this 2013 decoder rejects it and configure() fails.
        val c = MediaCodec.createByCodecName("OMX.qcom.video.decoder.avc")
        codec = c
        c.setCallback(callback, codecH)
        c.configure(f, s.surface, null, 0)
        if (id == 0) c.setOnFrameRenderedListener({ _, pts, ns -> send(RENDERED, pts.toInt(), recv[pts.toInt() and 255], ns) }, codecH)
        c.start()
      } catch (e: Exception) {
        Log.e(TAG, "start tile $id", e)
        fail()
      }
    }

    private val callback = object : MediaCodec.Callback() {
      override fun onInputBufferAvailable(c: MediaCodec, i: Int) {
        if (c !== codec) return
        inputs.add(i)
        drain()
      }

      override fun onOutputBufferAvailable(c: MediaCodec, i: Int, info: MediaCodec.BufferInfo) {
        if (c !== codec) return
        if (info.size == 0 && info.presentationTimeUs == 0L) {
          c.releaseOutputBuffer(i, false)
          return
        }
        ready[info.presentationTimeUs.toInt()] = i
        present()
      }

      override fun onError(c: MediaCodec, e: MediaCodec.CodecException) {
        Log.e(TAG, "tile $id", e)
        fail()
      }

      override fun onOutputFormatChanged(c: MediaCodec, m: MediaFormat) { Log.i(TAG, "tile $id $m") }
    }

    private fun fail() = runOnUiThread {
      hint.text = "映像デコーダーでエラーが発生しました"
      finish()
    }

    fun feed(d: ByteArray, seq: Int, t: Long) {
      recv[seq and 255] = t
      waiting.add(Packet(d, seq))
      drain()
    }

    private fun drain() {
      val c = codec ?: return
      while (inputs.isNotEmpty() && waiting.isNotEmpty()) {
        val p = waiting.remove()
        val i = inputs.remove()
        val b = c.getInputBuffer(i)!!
        if (p.data.size > b.capacity()) {
          Log.e(TAG, "frame too large ${p.data.size}")
          fail()
          return
        }
        b.clear()
        b.put(p.data)
        c.queueInputBuffer(i, 0, p.data.size, p.seq.toLong(), 0)
      }
    }

    fun stop() {
      val c = codec
      codec = null
      holder = null
      inputs.clear()
      waiting.clear()
      ready.clear()
      if (c == null) return
      try { c.stop() } catch (_: IllegalStateException) {}
      c.release()
    }
  }
}
