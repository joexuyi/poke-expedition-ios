// 宝可梦远征 · 安卓掌机壳手柄垫片
// Android WebView 不向网页暴露 Gamepad API，而远征游戏本体（_expedition/game.js）
// 认的是标准 Gamepad API（Object.defineProperty 包装 navigator.getGamepads 做轮询）。
// 本垫片在 document-start 注入一个虚拟标准手柄，原生侧（MainActivity）把 KPA 的
// 物理按键/摇杆事件经 window.__pokePadSet 推入，游戏自己的 pad 层会原样消费：
//   场上：A=调查/出入口，X=背包，Y=队伍，Start=设置，RT=跑步（按住），左摇杆/十字键=移动
//   战斗：A/B/X/Y=招式1-4，RT=闪避，RB/LB=换精灵，Start=暂停，Select=投球，LT=用伤药
// 同时把常用按钮跳变翻译成 KeyboardEvent 兜底给底座游戏与菜单（方向键/Enter/Escape 等）。
(function () {
  if (window.__pokePadShim) return;
  window.__pokePadShim = true;

  var state = {
    buttons: [], // {pressed, touched, value}
    axes: [0, 0, 0, 0]
  };
  for (var i = 0; i < 17; i++) state.buttons.push({ pressed: false, touched: false, value: 0 });

  function snapshot() {
    return {
      id: "KPA Handheld (STANDARD GAMEPAD Vendor: 0000 Product: 0000)",
      index: 0,
      connected: true,
      mapping: "standard",
      timestamp: performance.now(),
      axes: state.axes.slice(),
      buttons: state.buttons.map(function (b) {
        return { pressed: b.pressed, touched: b.touched, value: b.value };
      })
    };
  }

  var rawGet = (navigator.getGamepads ? navigator.getGamepads.bind(navigator) : null);
  function pokeGetGamepads() {
    var pads = [snapshot(), null, null, null];
    return pads;
  }
  try {
    Object.defineProperty(navigator, "getGamepads", {
      configurable: true, writable: true, value: pokeGetGamepads
    });
  } catch (e) {
    navigator.getGamepads = pokeGetGamepads;
  }

  // 通知游戏手柄已连接（game.js 的 pad 层也监听 gamepadconnected）
  function announce() {
    try {
      window.dispatchEvent(new GamepadEvent("gamepadconnected", { gamepad: snapshot() }));
    } catch (e) { /* 老 WebView 没有 GamepadEvent 时游戏靠轮询，忽略 */ }
  }
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", announce);
  } else {
    announce();
  }

  // ---------- 键盘兜底派发 ----------
  // 映射（定版 v1，待真机验证）：
  //   十字键/摇杆 -> 方向键；A(0) -> Enter；B(1) -> Escape；
  //   X(2) -> Space（闪避/确认兜底）；Y(3) -> KeyP（暂停/设置）；
  //   LB(4) -> KeyQ（换上一只）；RB(5) -> KeyE（换下一只）；
  //   Start(9) -> Enter；Select(8) -> Escape。
  var KEYMAP = {
    0: { code: "Enter", key: "Enter", keyCode: 13 },
    1: { code: "Escape", key: "Escape", keyCode: 27 },
    2: { code: "Space", key: " ", keyCode: 32 },
    3: { code: "KeyP", key: "p", keyCode: 80 },
    4: { code: "KeyQ", key: "q", keyCode: 81 },
    5: { code: "KeyE", key: "e", keyCode: 69 },
    8: { code: "Escape", key: "Escape", keyCode: 27 },
    9: { code: "Enter", key: "Enter", keyCode: 13 },
    12: { code: "ArrowUp", key: "ArrowUp", keyCode: 38 },
    13: { code: "ArrowDown", key: "ArrowDown", keyCode: 40 },
    14: { code: "ArrowLeft", key: "ArrowLeft", keyCode: 37 },
    15: { code: "ArrowRight", key: "ArrowRight", keyCode: 39 }
  };

  function inTextField() {
    var el = document.activeElement;
    if (!el) return false;
    var tag = (el.tagName || "").toUpperCase();
    return tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || el.isContentEditable === true;
  }

  function fireKey(spec, down) {
    var ev;
    try {
      ev = new KeyboardEvent(down ? "keydown" : "keyup", {
        code: spec.code, key: spec.key, bubbles: true, cancelable: true
      });
    } catch (e) { return; }
    try {
      Object.defineProperty(ev, "keyCode", { get: function () { return spec.keyCode; } });
      Object.defineProperty(ev, "which", { get: function () { return spec.keyCode; } });
    } catch (e) { /* 只读时忽略 */ }
    (document.activeElement || document).dispatchEvent(ev);
    document.dispatchEvent(ev);
  }

  var prevPressed = state.buttons.map(function () { return false; });

  // 摇杆合成方向键（阈值 0.5，迟滞 0.35）
  var stickKeys = { up: false, down: false, left: false, right: false };
  var STICK_SPECS = {
    up: { code: "ArrowUp", key: "ArrowUp", keyCode: 38 },
    down: { code: "ArrowDown", key: "ArrowDown", keyCode: 40 },
    left: { code: "ArrowLeft", key: "ArrowLeft", keyCode: 37 },
    right: { code: "ArrowRight", key: "ArrowRight", keyCode: 39 }
  };
  function updateStickKeys() {
    var x = state.axes[0], y = state.axes[1];
    var next = {
      up: stickKeys.up ? y < -0.35 : y < -0.5,
      down: stickKeys.down ? y > 0.35 : y > 0.5,
      left: stickKeys.left ? x < -0.35 : x < -0.5,
      right: stickKeys.right ? x > 0.35 : x > 0.5
    };
    if (inTextField()) next = { up: false, down: false, left: false, right: false };
    for (var k in STICK_SPECS) {
      if (next[k] !== stickKeys[k]) {
        stickKeys[k] = next[k];
        fireKey(STICK_SPECS[k], next[k]);
      }
    }
  }

  // 原生入口：{buttons:[{p:bool,v:number}...], axes:[x,y,z,rz]}
  window.__pokePadSet = function (json) {
    var s;
    try { s = (typeof json === "string") ? JSON.parse(json) : json; } catch (e) { return; }
    if (!s) return;
    var textMode = inTextField();
    if (Array.isArray(s.buttons)) {
      for (var i = 0; i < Math.min(s.buttons.length, 17); i++) {
        var b = s.buttons[i] || {};
        var pressed = !!b.p;
        var value = (typeof b.v === "number") ? b.v : (pressed ? 1 : 0);
        state.buttons[i] = { pressed: pressed, touched: pressed, value: value };
        if (pressed !== prevPressed[i]) {
          prevPressed[i] = pressed;
          var spec = KEYMAP[i];
          // 文本输入时只放行 Enter/Escape，其余游戏键不派发（免得打字触发游戏动作）
          if (spec && (!textMode || spec.code === "Enter" || spec.code === "Escape")) {
            fireKey(spec, pressed);
          }
        }
      }
    }
    if (Array.isArray(s.axes)) {
      for (var a = 0; a < 4; a++) {
        if (typeof s.axes[a] === "number") state.axes[a] = s.axes[a];
      }
      updateStickKeys();
    }
  };
})();
