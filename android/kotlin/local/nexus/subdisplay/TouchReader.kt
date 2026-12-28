package local.nexus.subdisplay

import android.annotation.SuppressLint
import android.content.Context
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import kotlin.math.hypot

/**
 * Tells taps, drags, long presses and two-finger scrolling apart and reports them as mouse actions.
 * Positions and distances are fractions of the view, so the Mac's resolution and the tablet's direction do not matter.
 */
class TouchReader(c: Context, private val report: (action: Int, x: Float, y: Float, dx: Float, dy: Float) -> Unit) : View.OnTouchListener {
  private enum class Mode { WAITING, DRAG, SCROLL, DONE }

  private val slop = ViewConfiguration.get(c).scaledTouchSlop
  private var mode = Mode.DONE
  private var finger = 0
  private var x = 0f // where the gesture began; while dragging, the latest position
  private var y = 0f
  private var midX = 0f // between the fingers, at the last scroll step
  private var midY = 0f
  private var view: View? = null
  private val longPress = Runnable {
    if (mode == Mode.WAITING) {
      mode = Mode.DONE
      send(RIGHT)
    }
  }

  private fun send(action: Int, dx: Float = 0f, dy: Float = 0f) {
    val v = view ?: return
    if (v.width > 0 && v.height > 0) report(action, x / v.width, y / v.height, dx / v.width, dy / v.height)
  }

  @SuppressLint("ClickableViewAccessibility")
  override fun onTouch(v: View, e: MotionEvent): Boolean {
    view = v
    when (e.actionMasked) {
      MotionEvent.ACTION_DOWN -> {
        mode = Mode.WAITING
        finger = e.getPointerId(0)
        x = e.x
        y = e.y
        v.postDelayed(longPress, ViewConfiguration.getLongPressTimeout().toLong())
      }
      MotionEvent.ACTION_POINTER_DOWN -> {
        if (mode == Mode.WAITING) {
          v.removeCallbacks(longPress)
          mode = Mode.SCROLL
          middle(e)
          x = midX
          y = midY
        } else if (mode == Mode.SCROLL) middle(e)
      }
      MotionEvent.ACTION_MOVE -> move(v, e)
      MotionEvent.ACTION_POINTER_UP -> {
        if (mode == Mode.SCROLL) mode = Mode.DONE
        if (mode == Mode.DRAG && e.getPointerId(e.actionIndex) == finger) endDrag()
      }
      MotionEvent.ACTION_UP -> {
        v.removeCallbacks(longPress)
        if (mode == Mode.WAITING) {
          send(DOWN)
          send(UP)
        }
        if (mode == Mode.DRAG) {
          x = e.x // moves are partly predicted; this is where the finger really was
          y = e.y
          endDrag()
        }
        mode = Mode.DONE
      }
      MotionEvent.ACTION_CANCEL -> {
        v.removeCallbacks(longPress)
        if (mode == Mode.DRAG) endDrag()
        mode = Mode.DONE
      }
    }
    return true
  }

  private fun move(v: View, e: MotionEvent) {
    if (mode == Mode.SCROLL) {
      val oldX = midX
      val oldY = midY
      middle(e)
      send(SCROLL, midX - oldX, midY - oldY)
      return
    }
    val i = e.findPointerIndex(finger)
    if (i < 0) return
    if (mode == Mode.WAITING && hypot(e.getX(i) - x, e.getY(i) - y) > slop) {
      v.removeCallbacks(longPress)
      mode = Mode.DRAG
      send(DOWN) // where the finger first touched
    }
    if (mode == Mode.DRAG) {
      x = e.getX(i)
      y = e.getY(i)
      send(MOVE)
    }
  }

  private fun endDrag() {
    mode = Mode.DONE
    send(UP)
  }

  private fun middle(e: MotionEvent) {
    midX = 0f
    midY = 0f
    for (i in 0 until e.pointerCount) {
      midX += e.getX(i) / e.pointerCount
      midY += e.getY(i) / e.pointerCount
    }
  }

  companion object {
    const val DOWN = 1
    const val MOVE = 2
    const val UP = 3
    const val RIGHT = 4
    const val SCROLL = 5
  }
}
