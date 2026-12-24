package com.joexuyi.pokeexpedition

import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import org.json.JSONArray
import org.json.JSONObject

/**
 * KPA 掌机实体按键 -> 虚拟标准手柄状态（pad_shim.js 消费）。
 * 标准映射下标：0=A 1=B 2=X 3=Y 4=LB 5=RB 6=LT 7=RT 8=Select 9=Start
 * 10=左摇杆按 11=右摇杆按 12=上 13=下 14=左 15=右（十字键）；axes=[左X,左Y,右X,右Y]。
 */
class PadInput(private val js: JsEval) {

    private val buttons = Array(17) { false }
    private val buttonValues = FloatArray(17)
    private val axes = FloatArray(4)
    private val deadzone = 0.12f
    private var lastJson = ""

    private fun indexForKeyCode(keyCode: Int): Int = when (keyCode) {
        KeyEvent.KEYCODE_BUTTON_A -> 0
        KeyEvent.KEYCODE_BUTTON_B -> 1
        KeyEvent.KEYCODE_BUTTON_X -> 2
        KeyEvent.KEYCODE_BUTTON_Y -> 3
        KeyEvent.KEYCODE_BUTTON_L1 -> 4
        KeyEvent.KEYCODE_BUTTON_R1 -> 5
        KeyEvent.KEYCODE_BUTTON_L2 -> 6
        KeyEvent.KEYCODE_BUTTON_R2 -> 7
        KeyEvent.KEYCODE_BUTTON_SELECT -> 8
        KeyEvent.KEYCODE_BUTTON_START -> 9
        KeyEvent.KEYCODE_BUTTON_THUMBL -> 10
        KeyEvent.KEYCODE_BUTTON_THUMBR -> 11
        KeyEvent.KEYCODE_DPAD_UP -> 12
        KeyEvent.KEYCODE_DPAD_DOWN -> 13
        KeyEvent.KEYCODE_DPAD_LEFT -> 14
        KeyEvent.KEYCODE_DPAD_RIGHT -> 15
        KeyEvent.KEYCODE_BUTTON_MODE -> 16
        else -> -1
    }

    fun isGamepadKey(keyCode: Int): Boolean = indexForKeyCode(keyCode) >= 0

    /** 返回 true 表示已消费。 */
    fun onKey(keyCode: Int, action: Int): Boolean {
        val idx = indexForKeyCode(keyCode)
        if (idx < 0) return false
        val down = action == KeyEvent.ACTION_DOWN
        if (buttons[idx] == down) return true
        buttons[idx] = down
        buttonValues[idx] = if (down) 1f else 0f
        // 十字键同时驱动左轴（游戏移动优先读按钮 12-15 与左轴，双保险）
        when (idx) {
            12 -> axes[1] = if (down) -1f else if (buttons[13]) 1f else 0f
            13 -> axes[1] = if (down) 1f else if (buttons[12]) -1f else 0f
            14 -> axes[0] = if (down) -1f else if (buttons[15]) 1f else 0f
            15 -> axes[0] = if (down) 1f else if (buttons[14]) -1f else 0f
        }
        push()
        return true
    }

    fun onMotion(event: MotionEvent): Boolean {
        if (event.source and InputDevice.SOURCE_JOYSTICK != InputDevice.SOURCE_JOYSTICK &&
            event.source and InputDevice.SOURCE_GAMEPAD != InputDevice.SOURCE_GAMEPAD
        ) {
            return false
        }
        fun axis(code: Int): Float {
            val v = event.getAxisValue(code)
            return if (kotlin.math.abs(v) < deadzone) 0f else v
        }
        axes[0] = axis(MotionEvent.AXIS_X)
        axes[1] = axis(MotionEvent.AXIS_Y)
        axes[2] = axis(MotionEvent.AXIS_Z)
        axes[3] = axis(MotionEvent.AXIS_RZ)
        setAnalog(6, maxOf(event.getAxisValue(MotionEvent.AXIS_LTRIGGER), event.getAxisValue(MotionEvent.AXIS_BRAKE)))
        setAnalog(7, maxOf(event.getAxisValue(MotionEvent.AXIS_RTRIGGER), event.getAxisValue(MotionEvent.AXIS_GAS)))
        val hatX = event.getAxisValue(MotionEvent.AXIS_HAT_X)
        val hatY = event.getAxisValue(MotionEvent.AXIS_HAT_Y)
        setDigital(14, hatX < -0.5f)
        setDigital(15, hatX > 0.5f)
        setDigital(12, hatY < -0.5f)
        setDigital(13, hatY > 0.5f)
        push()
        return true
    }

    private fun setAnalog(idx: Int, value: Float) {
        val v = value.coerceIn(0f, 1f)
        buttonValues[idx] = v
        buttons[idx] = v > 0.4f
    }

    private fun setDigital(idx: Int, down: Boolean) {
        buttons[idx] = down
        buttonValues[idx] = if (down) 1f else 0f
    }

    private fun push() {
        val btnArr = JSONArray()
        for (i in buttons.indices) {
            val o = JSONObject()
            o.put("p", buttons[i])
            o.put("v", buttonValues[i].toDouble())
            btnArr.put(o)
        }
        val axArr = JSONArray()
        for (v in axes) axArr.put(v.toDouble())
        val root = JSONObject()
        root.put("buttons", btnArr)
        root.put("axes", axArr)
        val json = root.toString()
        if (json == lastJson) return
        lastJson = json
        js.eval("window.__pokePadSet && window.__pokePadSet(${JsEval.quote(json)})")
    }
}
