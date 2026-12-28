package local.nexus.subdisplay

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Handler
import android.os.Looper
import kotlin.math.abs
import kotlin.math.hypot

/**
 * Tells subdisplay.sh where the tablet's top edge points right now: up, down, left, right, or flat.
 * Used as "am broadcast"; the answer is the broadcast's result data. MainActivity must be in front,
 * because Android gives background apps no sensor events.
 */
class TopReceiver : BroadcastReceiver() {
  override fun onReceive(c: Context, i: Intent) {
    val result = goAsync()
    val sm = c.applicationContext.getSystemService(SensorManager::class.java)
    val h = Handler(Looper.getMainLooper())
    val listener = object : SensorEventListener, Runnable {
      val sum = FloatArray(2)
      var n = 0
      var done = false

      override fun onSensorChanged(e: SensorEvent) {
        for (k in 0..1) sum[k] += e.values[k]
        if (++n >= SAMPLES) run()
      }

      override fun onAccuracyChanged(s: Sensor?, a: Int) {}

      override fun run() {
        if (done) return
        done = true
        sm.unregisterListener(this)
        result.resultData = if (n == 0) "none" else top(sum[0] / n, sum[1] / n)
        result.finish()
      }
    }
    sm.registerListener(listener, sm.getDefaultSensor(Sensor.TYPE_ACCELEROMETER), SensorManager.SENSOR_DELAY_GAME, h)
    h.postDelayed(listener, 1500)
  }

  companion object {
    private const val SAMPLES = 8

    /** Gravity in the tablet's own axes: x to its right edge, y to its top edge. Below about 20 degrees of tilt it counts as flat. */
    fun top(x: Float, y: Float): String = when {
      hypot(x, y) < 3.4f -> "flat"
      abs(y) >= abs(x) -> if (y > 0) "up" else "down"
      else -> if (x > 0) "left" else "right"
    }
  }
}
