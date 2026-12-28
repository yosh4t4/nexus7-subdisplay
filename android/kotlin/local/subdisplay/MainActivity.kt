package local.subdisplay

import android.app.Activity
import android.content.Intent
import android.content.pm.ActivityInfo
import android.hardware.display.DisplayManager
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.net.LocalServerSocket
import android.net.LocalSocket
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.util.Log
import android.view.Display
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
private const val SOCKET = "local.subdisplay"
private const val IDLE_MS = 20000L
private const val AVC = "video/avc"
private const val PROTOCOL = 2

// Mac to tablet
private const val CONFIG = 1
private const val FRAME = 2
private const val PING = 3
private const val BYE = 4

// Tablet to Mac
private const val HELLO = 1 // seq = PROTOCOL, a = width and height in pixels, b = dots per inch and number of tiles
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
  @Volatile private var portrait = false // what orient() asked for
  @Volatile private var size = 0L // of the window: width in the upper half, height in the lower
  @Volatile private var told = 0L // the size the Mac knows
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
  private val resized = Runnable { if (told != 0L && size != told) client?.let { dropLink(it) } } // the Mac reconnects and learns the new size
  private val decoder by lazy {
    MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
      .filter { !it.isEncoder && !it.name.endsWith(".secure") && AVC in it.supportedTypes.map(String::lowercase) }
      .maxByOrNull { if (it.isHardwareAccelerated) 1 else 0 }!!
  }
  private val recv = LongArray(256) // arrival of the last tile of each frame

  override fun onCreate(b: Bundle?) {
    super.onCreate(b)
    takeTop(intent)
    window.setDecorFitsSystemWindows(false) // the picture covers the whole window, also behind bars and the camera
    window.attributes = window.attributes.apply { layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS }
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
    root.addOnLayoutChangeListener { v, _, _, _, _, _, _, _, _ ->
      size = both(v.width, v.height)
      leaveStrip()
      v.removeCallbacks(resized)
      v.postDelayed(resized, 500) // folding and rotating pass through sizes in between
    }
    root.postDelayed(idle, IDLE_MS)
    codecThread = HandlerThread("codec", Process.THREAD_PRIORITY_URGENT_DISPLAY).apply { start() }
    codecH = Handler(codecThread.looper)
    netThread = HandlerThread("netout", Process.THREAD_PRIORITY_DISPLAY).apply { start() }
    netH = Handler(netThread.looper)
    thread(name = "net") { serve() }
  }

  override fun onNewIntent(i: Intent) {
    super.onNewIntent(i)
    if (i.hasExtra("top")) takeTop(i) // not at the Mac's reconnections, which would undo leaveStrip()
  }

  /** subdisplay.sh says where the tablet's top edge points. It is stored because the Mac's own (re)starts do not repeat it. */
  private fun takeTop(i: Intent) {
    val p = getSharedPreferences("view", MODE_PRIVATE)
    if (i.hasExtra("top")) p.edit().putString("top", i.getStringExtra("top")).apply()
    top = p.getString("top", null) ?: "auto"
    orient()
  }

  /**
   * up, down, left and right say where the top edge of the tablet points; portrait and auto (landscape) leave the side to the sensor.
   * What is portrait depends on the device: "up" is landscape on a tablet that is built wide.
   */
  private fun orient() {
    val m = panel()
    val tall = m == null || m.physicalHeight >= m.physicalWidth
    portrait = top == "portrait" || (if (tall) top == "up" || top == "down" else top == "left" || top == "right")
    requestedOrientation = when (top) {
      "up" -> if (tall) ActivityInfo.SCREEN_ORIENTATION_PORTRAIT else ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
      "down" -> if (tall) ActivityInfo.SCREEN_ORIENTATION_REVERSE_PORTRAIT else ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE
      "left" -> if (tall) ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE else ActivityInfo.SCREEN_ORIENTATION_REVERSE_PORTRAIT
      "right" -> if (tall) ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE else ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
      "portrait" -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
      else -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
    }
  }

  /** The whole screen in its natural position, even when this window gets only a part of it. */
  private fun panel() = getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY)?.mode

  /** Some large devices do not turn for an app and show it in a strip instead. Then follow the device and fill the screen. */
  private fun leaveStrip() {
    val m = panel() ?: return
    if (isInMultiWindowMode || root.width == 0 || root.width.toLong() * root.height > m.physicalWidth.toLong() * m.physicalHeight * 9 / 10) return
    Log.i(TAG, "strip ${root.width}x${root.height}, following the device instead")
    requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_FULL_USER
  }

  private fun both(hi: Int, lo: Int) = (hi.toLong() shl 32) or (lo.toLong() and 0xffffffffL)

  /** Waits for the window to turn the way orient() asked. Some devices ignore that, so not for long. */
  private fun settledSize(): Long {
    val end = System.nanoTime() + 1_500_000_000L
    while (System.nanoTime() < end) {
      val s = size
      if (s != 0L && (s.toInt() > (s shr 32).toInt()) == portrait) break
      Thread.sleep(30)
    }
    return size
  }

  /** The picture is cut in two when the decoder cannot take it whole. */
  private fun tilesFor(s: Long): Int {
    val w = (s shr 32).toInt() and 3.inv()
    val h = s.toInt() and 3.inv()
    return if (decoder.getCapabilitiesForType(AVC).videoCapabilities.isSizeSupported(w, h)) 1 else 2
  }

  private fun dropLink(s: LocalSocket) {
    try { s.shutdownInput(); s.shutdownOutput() } catch (_: IOException) {}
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
    if (isChangingConfigurations) closing = true else sayBye() // Android is making a new one, which the Mac will reconnect to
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

  /** The previous instance may still hold the name for a moment. */
  private fun listen(): LocalServerSocket? {
    repeat(20) {
      try { return LocalServerSocket(SOCKET) } catch (e: IOException) { Log.i(TAG, "listen: $e") }
      Thread.sleep(100)
    }
    return null
  }

  private fun serve() {
    Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)
    val srv = listen()
    if (srv == null) {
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
          val now = settledSize()
          told = now
          Log.i(TAG, "window ${now shr 32}x${now.toInt()} tiles ${tilesFor(now)} decoder ${decoder.name}")
          send(HELLO, PROTOCOL, now, both(resources.displayMetrics.xdpi.toInt(), tilesFor(now)))
          read(DataInputStream(s.inputStream.buffered(1 shl 17)))
        }
      } catch (e: IOException) {
        Log.i(TAG, "link closed: $e")
      } finally {
        out = null
        client = null
        told = 0L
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
    val stacked = p.getOrNull(3) == "1"
    Log.i(TAG, "config $c")
    codecH.post {
      releaseTiles()
      tiles = List(n) { Tile(it, w, h) }
    }
    runOnUiThread {
      hint.visibility = View.GONE
      screen?.let { root.removeView(it) }
      val l = LinearLayout(this) // weights keep the tiles filling the screen when the system bars disappear later
      l.orientation = if (stacked) LinearLayout.VERTICAL else LinearLayout.HORIZONTAL
      repeat(n) { l.addView(tileView(it), if (stacked) LinearLayout.LayoutParams(-1, 0, 1f) else LinearLayout.LayoutParams(0, -1, 1f)) }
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
        // Asking for low latency makes configure() fail on some old decoders, such as the Nexus 7's, so only where it is announced.
        val low = decoder.getCapabilitiesForType(AVC).isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
        try { open(s, low) } catch (e: Exception) {
          if (!low) throw e
          Log.w(TAG, "tile $id without low latency", e)
          codec?.release()
          open(s, false)
        }
      } catch (e: Exception) {
        Log.e(TAG, "start tile $id", e)
        fail()
      }
    }

    private fun open(s: SurfaceHolder, low: Boolean) {
      val f = MediaFormat.createVideoFormat(AVC, w, h)
      f.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 1 shl 20)
      f.setInteger(MediaFormat.KEY_PRIORITY, 0)
      if (low) f.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
      val c = MediaCodec.createByCodecName(decoder.name)
      codec = c
      c.setCallback(callback, codecH)
      c.configure(f, s.surface, null, 0)
      if (id == 0) c.setOnFrameRenderedListener({ _, pts, ns -> send(RENDERED, pts.toInt(), recv[pts.toInt() and 255], ns) }, codecH)
      c.start()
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
