-- Moni-Action-CoFeedDo / main.lua
-- 用例 B（《动作之间的相互调用与协作》§7）的合并版：原 ContinueDo（操作者）+ FeedCap（感知者）
-- 合并成一个动作包、一个 Lua VM——「边操作边反馈，再操作再反馈，直到到位」。
--
-- 为什么可以合并：动作是宿主进程内的线程（不是进程），原先的「协作」只是 ctx.actions.call
-- 同线程同步嵌套。合并后每轮少一次新建 VM + 权限预检 + 子预算嵌套，也不再硬绑 FeedCap 的
-- 动作 ID / 版本范围（requires.actions 与 actions.call:<id> 已删除）。
-- `exports.judge` 保留原 §7.2 契约：其他动作仍可复用纯感知能力（截图 + 问求解器，不注入键鼠），
-- 本包的 run 也走同一份 judge_impl，不存在两套逻辑。
--
-- 屏幕输入 = 验证码弹框 DOM 的品红描边**内框**（ctx.capture.anchored，inset 去掉抗锯齿残留）。
-- 安全边界（§7.3）：最大步数 / 最大总位移 / 注入点越出内框即 A419 且不注入 / 滑块消失即 A446 /
-- 单次求解 HTTP 超时 / 每轮检查 ctx.cancelled()；任何失败、取消、超时路径都在 finally 里
-- `input.up`，不留按下态（宿主守卫再兜底一次）。
--
-- 长时运行：宿主 manifest 已支持 `runtime.max_wall_ms`，但本包不声明（缺省 300s 足够）——
-- 48 轮 × 默认 5s HTTP ≈ 240s；若把「HTTP 超时」调到 15s，最坏会撞 300s 墙钟并回 A434。
-- 脚本预算（20s）不受影响：sleep / rpa.act / capture / http 等宿主调用都经 `__moni_wrap`
-- 把耗时补回预算（moni-actions/src/lua/host.rs 的 PRELUDE + sandbox.rs 的 Deadline::extend）。
--
-- 铁律 6 / 15.4：ctx.params、anchored 结果、求解器响应全部校验后使用，
-- 不索引越界、不假设字段存在、不 panic。

-- 求解协议（§7.2）沿用原 FeedCap：schema 不变，后端 /captcha/probe 无需改动。
local SCHEMA = "moni-feedcap-v1"
local DEFAULT_MARKER_COLOR = "#FF00FF"
-- 单步位移上限：与最大总位移（§7.3 的默认 400px）对齐，超过即判为不合法判断。
local MAX_DELTA_PX = 400
local DIRECTIONS = { left = true, right = true, hold = true }
-- 网关 / 求解器业务码：0 / 100 / 200 视为成功，其余按失败折算。
local OK_BUSINESS_CODES = { [0] = true, [100] = true, [200] = true }
local NETWORK_BUSINESS_CODES = { [401] = true, [403] = true, [429] = true }

local DEFAULTS = {
  -- 操作者（原 ContinueDo）
  max_steps = 48,
  max_total_px = 400,
  step_px = 6,
  settle_ms = 80,
  return_to_start = false,
  -- 感知者（原 FeedCap）
  mode = "solver",
  solver_base = "",
  probe_path = "/captcha/probe",
  http_timeout_ms = 5000,
  min_score = 0.6,
  recheck_every = 5,
  use_caller_asset = true,
  -- 两者共用
  marker_color = DEFAULT_MARKER_COLOR,
  marker_tolerance = 40,
  marker_inset = 1,
  auto_activate = true,
  window_title = "",
  window_process = "",
  humanize = "normal",
  stop_on_user_input = true,
}

local HUMANIZE_VALUES = { "off", "low", "normal", "high" }
local MODES = { "solver", "mock" }

local function fail(code, message, hint)
  return { ok = false, code = code, message = message, hint = hint }
end

local function abort(code, message, hint)
  error({ code = code, message = message, hint = hint }, 0)
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function is_integer_number(value)
  return is_finite_number(value) and math.floor(value) == value
end

local function option_number(ctx, key, min, max)
  local raw = type(ctx.options) == "table" and ctx.options[key] or nil
  local value = is_finite_number(raw) and raw or DEFAULTS[key]
  if value < min then
    value = min
  elseif value > max then
    value = max
  end
  return value
end

local function option_int(ctx, key, min, max)
  return math.floor(option_number(ctx, key, min, max))
end

local function option_bool(ctx, key)
  local raw = type(ctx.options) == "table" and ctx.options[key] or nil
  if type(raw) == "boolean" then
    return raw
  end
  return DEFAULTS[key]
end

local function option_string(ctx, key, max_len)
  local raw = type(ctx.options) == "table" and ctx.options[key] or nil
  if type(raw) ~= "string" or raw == "" or #raw > max_len then
    return DEFAULTS[key]
  end
  return raw
end

local function option_enum(ctx, key, allowed)
  local raw = type(ctx.options) == "table" and ctx.options[key] or nil
  if type(raw) == "string" then
    for _, item in ipairs(allowed) do
      if raw == item then
        return raw
      end
    end
  end
  return DEFAULTS[key]
end

local function read_options(ctx)
  return {
    max_steps = option_int(ctx, "max_steps", 1, 400),
    max_total_px = option_int(ctx, "max_total_px", 1, 4000),
    step_px = option_int(ctx, "step_px", 1, 200),
    settle_ms = option_int(ctx, "settle_ms", 0, 2000),
    return_to_start = option_bool(ctx, "return_to_start"),
    mode = option_enum(ctx, "mode", MODES),
    solver_base = option_string(ctx, "solver_base", 2048),
    probe_path = option_string(ctx, "probe_path", 256),
    http_timeout_ms = option_int(ctx, "http_timeout_ms", 1000, 15000),
    min_score = option_number(ctx, "min_score", 0.0, 1.0),
    recheck_every = option_int(ctx, "recheck_every", 1, 50),
    use_caller_asset = option_bool(ctx, "use_caller_asset"),
    marker_color = option_string(ctx, "marker_color", 9),
    marker_tolerance = option_int(ctx, "marker_tolerance", 0, 255),
    marker_inset = option_int(ctx, "marker_inset", 0, 4),
    auto_activate = option_bool(ctx, "auto_activate"),
    window_title = option_string(ctx, "window_title", 256),
    window_process = option_string(ctx, "window_process", 256),
    humanize = option_enum(ctx, "humanize", HUMANIZE_VALUES),
    stop_on_user_input = option_bool(ctx, "stop_on_user_input"),
  }
end

local function rect_of(value)
  if type(value) ~= "table" then
    return nil
  end
  local x, y, w, h = value.x, value.y, value.w, value.h
  if not (is_finite_number(x) and is_finite_number(y) and is_finite_number(w) and is_finite_number(h)) then
    return nil
  end
  if w <= 0 or h <= 0 then
    return nil
  end
  return { x = math.floor(x), y = math.floor(y), w = math.floor(w), h = math.floor(h) }
end

local function same_rect(a, b)
  if a == nil or b == nil then
    return false
  end
  return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h
end

--- 注入点必须落在品红内框内（含边界像素）。
local function in_rect(x, y, rect)
  return x >= rect.x and x <= rect.x + rect.w - 1
    and y >= rect.y and y <= rect.y + rect.h - 1
end

local function error_code_of(err, fallback)
  if type(err) == "table" and type(err.code) == "string" and err.code ~= "" then
    return err.code
  end
  return fallback
end

local function error_detail_of(err)
  if type(err) == "table" and type(err.message) == "string" then
    return err.message
  end
  return tostring(err)
end

--- 调用方给的窗口选择器（judge 的 params.window）：带 handle / title / process 才传。
local function selector_from_value(value)
  if type(value) ~= "table" then
    return nil
  end
  local selector = {}
  local handle = value.handle
  if type(handle) == "number" and is_integer_number(handle) then
    selector.handle = handle
  elseif type(handle) == "string" and handle ~= "" and #handle <= 40 then
    selector.handle = handle
  end
  if type(value.title) == "string" and value.title ~= "" and #value.title <= 256 then
    selector.title = value.title
  end
  if type(value.process) == "string" and value.process ~= "" and #value.process <= 256 then
    selector.process = value.process
  end
  if next(selector) == nil then
    return nil
  end
  return selector
end

--- run 的窗口选择器：params.window.handle 优先，其次选项里的标题 / 进程；都不给则截前台窗口。
local function selector_from_options(ctx, cfg)
  local params = type(ctx.params) == "table" and ctx.params or {}
  local window = type(params.window) == "table" and params.window or nil
  if window ~= nil then
    local handle = window.handle
    if type(handle) == "number" and is_integer_number(handle) then
      return { handle = handle }
    end
    if type(handle) == "string" and handle ~= "" and #handle <= 40 then
      return { handle = handle }
    end
  end
  local selector = {}
  if cfg.window_title ~= "" then
    selector.title = cfg.window_title
  end
  if cfg.window_process ~= "" then
    selector.process = cfg.window_process
  end
  if next(selector) == nil then
    return nil
  end
  return selector
end

local function act(ctx, cfg, steps)
  return ctx.rpa.act({ steps = steps }, {
    humanize = cfg.humanize,
    stop_on_user_input = cfg.stop_on_user_input,
  })
end

--- 校验 judge 请求（§7.2）。返回 req 或 (nil, 失败表)。
local function normalize_request(ctx, params, cfg)
  if type(params) ~= "table" then
    return nil, fail("A425_ACTION_INPUT_INVALID", ctx.t("error.bad_params"))
  end

  local rect = rect_of(params.rect)
  if params.rect ~= nil and rect == nil then
    return nil, fail("A425_ACTION_INPUT_INVALID", ctx.t("error.bad_rect"))
  end

  local moved_px = params.moved_px
  if moved_px == nil then
    moved_px = 0
  end
  if not is_finite_number(moved_px) or moved_px < 0 then
    return nil, fail("A425_ACTION_INPUT_INVALID", ctx.t("error.bad_moved_px"))
  end

  local step_px = params.step_px
  if step_px == nil then
    step_px = cfg.step_px
  end
  if not is_finite_number(step_px) or step_px <= 0 or step_px > MAX_DELTA_PX then
    return nil, fail("A425_ACTION_INPUT_INVALID", ctx.t("error.bad_step_px"))
  end

  local session_id = params.session_id
  if type(session_id) ~= "string" or session_id == "" or #session_id > 128 then
    session_id = "feeddo-" .. tostring(ctx.crypto.uuid())
  end

  local type_hint = params.type_hint
  if type(type_hint) ~= "string" or type_hint == "" or #type_hint > 32 then
    type_hint = "slider"
  end

  local asset = params.asset
  if type(asset) ~= "string" or asset == "" or #asset > 512 then
    asset = nil
  end

  local round = params.round
  if round ~= nil then
    if not is_integer_number(round) or round < 0 then
      return nil, fail("A425_ACTION_INPUT_INVALID", ctx.t("error.bad_round"))
    end
  else
    -- 无状态推导：调用方没给轮次时按「已移动距离 / 步长」估轮次（步长恒定时即真实轮次）。
    round = math.floor(moved_px / math.max(1, step_px))
  end

  return {
    rect = rect,
    window = selector_from_value(params.window),
    asset = asset,
    moved_px = moved_px,
    step_px = step_px,
    session_id = session_id,
    type_hint = type_hint,
    round = round,
    first_call = moved_px == 0,
    -- 首次调用不重复检测；之后每 recheck_every 轮复核一次区域（§7.1）。
    anchor_due = rect == nil or (round > 0 and round % cfg.recheck_every == 0),
  }
end

--- 品红描边定位（宿主 `ctx.capture.anchored`：原点只由 marker 给出，未命中回 A446）。
local function anchor(ctx, cfg, selector)
  local anchored = ctx.capture.anchored({
    marker = { color = cfg.marker_color, tolerance = cfg.marker_tolerance },
    window = selector,
    auto_activate = cfg.auto_activate,
    inset = cfg.marker_inset,
  })
  local rect = rect_of(type(anchored) == "table" and anchored.rect or nil)
  if rect == nil then
    error({
      code = "A446_CAPTCHA_ANCHOR_FAILED",
      message = ctx.t("error.anchor_rect"),
      detail = error_detail_of(anchored),
    }, 0)
  end
  local scale = type(anchored) == "table" and anchored.scale or nil
  if not is_finite_number(scale) or scale <= 0 then
    scale = 1.0
  end
  return {
    rect = rect,
    asset = (type(anchored) == "table" and type(anchored.asset) == "string") and anchored.asset or nil,
    window = (type(anchored) == "table" and type(anchored.window) == "table") and anchored.window or nil,
    scale = scale,
  }
end

--- 按内框截图（快、稳定，不重复做描边检测）。返回 asset / 实际矩形 / scale。
local function capture_rect(ctx, rect)
  local grab = ctx.capture.region({ x = rect.x, y = rect.y, w = rect.w, h = rect.h })
  if type(grab) ~= "table" or type(grab.asset) ~= "string" or grab.asset == "" then
    error({
      code = "A419_CAPTCHA_SOLVE_FAILED",
      message = ctx.t("error.capture_failed"),
      detail = error_detail_of(grab),
    }, 0)
  end
  local actual = rect_of(grab.rect) or rect
  local scale = is_finite_number(grab.scale) and grab.scale or 1.0
  if scale <= 0 then
    scale = 1.0
  end
  return { asset = grab.asset, rect = actual, scale = scale }
end

--- mock 模式（**测试用，勿用于生产**）：按 moved_px / step_px 确定性返回方向与是否到位，
--- 不发网络请求、不依赖真实求解器，只用于远程验收自测。
local function judge_mock(ctx, cfg, req, rect)
  local target_px = math.max(req.step_px, math.floor(rect.w * 0.6))
  local moved = req.moved_px
  local direction, delta_px, done, reason, score
  if moved > target_px + req.step_px then
    direction = "left"
    delta_px = req.step_px
    done = false
    reason = "overshoot"
    score = 0.85
  elseif moved >= target_px then
    direction = "hold"
    delta_px = 0
    done = true
    reason = "aligned"
    score = 0.95
  else
    direction = "right"
    delta_px = math.min(req.step_px, target_px - moved)
    done = false
    reason = "gap_closing"
    score = 0.9
  end
  -- score 是「判断置信度」而不是「进度」：mock 恒给高置信度，避免被 min_score 判成 A421。
  local slider = nil
  if req.first_call then
    slider = {
      x = rect.x + math.max(4, math.floor(rect.w * 0.08)),
      y = rect.y + math.floor(rect.h / 2),
    }
  end
  return {
    direction = direction,
    delta_px = math.floor(delta_px),
    done = done,
    score = score,
    reason = reason,
    slider = slider,
  }
end

--- 求解器基址：优先取启用的 `solver_endpoints` 行，其次 `solver_base`。
local function solver_base(ctx, cfg)
  local rows = type(ctx.options) == "table" and ctx.options.solver_endpoints or nil
  if type(rows) == "table" then
    for _, row in ipairs(rows) do
      if type(row) == "table" and type(row.url) == "string" and row.url ~= "" then
        if row.enabled == nil or row.enabled == true then
          return (row.url:gsub("/+$", ""))
        end
      end
    end
  end
  local base = cfg.solver_base
  if type(base) == "string" and base ~= "" then
    return (base:gsub("/+$", ""))
  end
  return nil
end

--- solver 模式：按 net.allow 声明的基址发 HTTP（`POST <base><probe_path>`）。
local function judge_solver(ctx, cfg, req, rect, image)
  local base = solver_base(ctx, cfg)
  if base == nil then
    return nil, fail("A425_ACTION_INPUT_INVALID", ctx.t("error.no_endpoint"), ctx.t("error.no_endpoint.hint"))
  end
  local url = base .. cfg.probe_path
  local headers = { ["content-type"] = "application/json" }
  local api_key = type(ctx.options) == "table" and ctx.options.api_key or nil
  if type(api_key) == "string" and api_key ~= "" then
    headers["x-api-key"] = api_key
  end
  local body = {
    schema = SCHEMA,
    session_id = req.session_id,
    type_hint = req.type_hint,
    moved_px = req.moved_px,
    step_px = req.step_px,
    image = { base64 = image.base64, mime = image.mime, w = rect.w, h = rect.h },
  }
  local ok, res = pcall(ctx.http.request, {
    method = "POST",
    url = url,
    headers = headers,
    json = body,
    timeout_ms = cfg.http_timeout_ms,
    max_bytes = 1048576,
  })
  if not ok then
    local code = error_code_of(res, "A413_HTTP_FAILED")
    if code ~= "A509_NETWORK_BLOCKED" then
      code = "A413_HTTP_FAILED"
    end
    return nil, fail(code, ctx.t("error.http_failed", url), error_detail_of(res))
  end
  if type(res) ~= "table" or not is_finite_number(res.status) then
    return nil, fail("A413_HTTP_FAILED", ctx.t("error.http_failed", url), error_detail_of(res))
  end
  if res.status < 200 or res.status >= 300 then
    return nil, fail("A413_HTTP_FAILED", ctx.t("error.http_status", tostring(res.status)), url)
  end

  local decoded_ok, decoded = pcall(ctx.json.decode, type(res.body) == "string" and res.body or "")
  if not decoded_ok or type(decoded) ~= "table" then
    return nil, fail("A413_HTTP_FAILED", ctx.t("error.bad_response"), error_detail_of(decoded))
  end

  local business = decoded.code
  if is_finite_number(business) and not OK_BUSINESS_CODES[business] then
    local code = NETWORK_BUSINESS_CODES[business] and "A413_HTTP_FAILED" or "A419_CAPTCHA_SOLVE_FAILED"
    return nil, fail(code, ctx.t("error.business_code", tostring(business)))
  end

  local payload = decoded
  if type(decoded.data) == "table" then
    payload = decoded.data
  end

  local direction = payload.direction
  if type(direction) ~= "string" or not DIRECTIONS[direction] then
    return nil, fail("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.bad_direction"))
  end

  local delta_px = payload.delta_px
  if delta_px == nil then
    delta_px = req.step_px
  end
  if not is_finite_number(delta_px) or delta_px < 0 or delta_px > MAX_DELTA_PX then
    return nil, fail("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.bad_delta"))
  end

  local done = payload.done
  if done == nil then
    done = false
  end
  if type(done) ~= "boolean" then
    return nil, fail("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.bad_done"))
  end

  local score = payload.score
  if score == nil then
    score = 1.0
  end
  if not is_finite_number(score) or score < 0 or score > 1 then
    return nil, fail("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.bad_score"))
  end

  local reason = payload.reason
  if type(reason) ~= "string" or reason == "" or #reason > 64 then
    reason = "solver"
  end

  local slider = nil
  if req.first_call and type(payload.slider) == "table" then
    local sx, sy = payload.slider.x, payload.slider.y
    if not (is_finite_number(sx) and is_finite_number(sy)) then
      return nil, fail("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.bad_slider"))
    end
    -- 求解器给的是图内坐标：屏幕坐标 = rect 原点 + 图内坐标 × scale（禁止用 dpr 反推）。
    slider = {
      x = math.floor(rect.x + sx * image.scale),
      y = math.floor(rect.y + sy * image.scale),
    }
  end

  return {
    direction = direction,
    delta_px = math.floor(delta_px),
    done = done,
    score = score,
    reason = reason,
    slider = slider,
  }
end

--- 纯感知：按内框截图 → 问求解器 / mock → 返回 §7.2 响应。不注入键鼠、不改宿主状态。
--- 返回响应表（ok=true）或失败表（ok=false）；只有 anchor / capture 用 error() 抛结构化错误。
local function judge_impl(ctx, params)
  local cfg = read_options(ctx)
  local req, failure = normalize_request(ctx, params, cfg)
  if req == nil then
    return failure
  end

  local rect = req.rect
  local selector = req.window
  local asset = req.asset
  local scale = 1.0
  local rect_changed = false

  -- 区域复核：首次调用沿用调用方给的 rect（它刚 anchored 过）；之后每 N 轮或异常时重新 anchored。
  if req.anchor_due then
    local anchored = anchor(ctx, cfg, selector)
    if not same_rect(anchored.rect, rect) then
      rect_changed = true
    end
    rect = anchored.rect
    scale = anchored.scale
    if selector == nil then
      selector = selector_from_value(anchored.window)
    end
    asset = nil
  end

  -- 只有 solver 模式需要把图编码成 base64 上传；mock 模式照样截图（验证区域）但不编码。
  local need_image = cfg.mode == "solver"

  local grab = nil
  local image = nil
  if need_image and asset ~= nil and cfg.use_caller_asset then
    -- 调用方（或 run 的首次调用）给了上一帧资产：省一次截屏（§7.2）。
    local ok, base64 = pcall(ctx.asset.base64, asset)
    if ok and type(base64) == "table" and type(base64.base64) == "string" and base64.base64 ~= "" then
      image = {
        base64 = base64.base64,
        mime = type(base64.mime) == "string" and base64.mime or "image/png",
        scale = scale,
      }
    end
  end
  if image == nil then
    grab = capture_rect(ctx, rect)
    if not same_rect(grab.rect, rect) then
      -- 实际截到的尺寸与请求不一致（多半是矩形越出屏幕边界）：按异常复核一次区域。
      local anchored = anchor(ctx, cfg, selector)
      rect = anchored.rect
      scale = anchored.scale
      rect_changed = true
      grab = capture_rect(ctx, rect)
    end
    if need_image then
      local ok, base64 = pcall(ctx.asset.base64, grab.asset)
      if not ok or type(base64) ~= "table" or type(base64.base64) ~= "string" or base64.base64 == "" then
        return fail("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.capture_failed"), error_detail_of(base64))
      end
      image = {
        base64 = base64.base64,
        mime = type(base64.mime) == "string" and base64.mime or "image/png",
        scale = grab.scale,
      }
    end
  end

  local verdict, judge_failure
  if cfg.mode == "mock" then
    verdict = judge_mock(ctx, cfg, req, rect)
  else
    if image == nil then
      return fail("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.capture_failed"))
    end
    verdict, judge_failure = judge_solver(ctx, cfg, req, rect, image)
    if verdict == nil then
      return judge_failure
    end
  end

  -- 异常：求解器 / mock 说找不到滑块 → 立即复核区域（§7.1「找不到滑块时重新 anchored」）。
  if verdict.reason == "slider_missing" then
    local anchored = anchor(ctx, cfg, selector)
    if not same_rect(anchored.rect, rect) then
      rect_changed = true
    end
    rect = anchored.rect
  end

  if is_finite_number(verdict.score) and verdict.score < cfg.min_score then
    return fail("A421_CAPTCHA_LOW_CONFIDENCE", ctx.t("error.low_confidence", tostring(verdict.score)))
  end

  local response = {
    ok = true,
    direction = verdict.direction,
    delta_px = verdict.delta_px,
    done = verdict.done,
    score = verdict.score,
    reason = verdict.reason,
    rect = rect,
    rect_changed = rect_changed,
  }
  if verdict.slider ~= nil then
    response.slider = verdict.slider
  end
  if rect_changed then
    -- 弹框移动导致重新定位：留痕，供调用方/验收核对（rect_changed 走响应字段）。
    ctx.log(
      "info",
      ctx.t("log.rect_changed", tostring(rect.x), tostring(rect.y), tostring(rect.w), tostring(rect.h))
    )
  end
  return response
end

--- exports.judge（§7.2 契约不变）：其他动作可继续复用纯感知能力。
function judge(ctx, params)
  return judge_impl(ctx, params)
end

--- 校验 judge 响应（§7.2 契约）；不合法一律 A425（协议 / 参数错），绝不猜值。
local function normalize_verdict(ctx, res)
  if type(res) ~= "table" then
    abort("A425_ACTION_INPUT_INVALID", ctx.t("error.judge_result"))
  end
  local direction = res.direction
  if type(direction) ~= "string" or not DIRECTIONS[direction] then
    abort("A425_ACTION_INPUT_INVALID", ctx.t("error.judge_direction"))
  end
  local delta_px = res.delta_px
  if not is_finite_number(delta_px) or delta_px < 0 or delta_px > MAX_DELTA_PX then
    abort("A425_ACTION_INPUT_INVALID", ctx.t("error.judge_delta"))
  end
  local done = res.done
  if type(done) ~= "boolean" then
    abort("A425_ACTION_INPUT_INVALID", ctx.t("error.judge_done"))
  end
  local score = res.score
  if not is_finite_number(score) or score < 0 or score > 1 then
    abort("A425_ACTION_INPUT_INVALID", ctx.t("error.judge_score"))
  end
  local reason = res.reason
  if type(reason) ~= "string" or reason == "" or #reason > 64 then
    reason = "solver"
  end
  local rect = rect_of(res.rect)
  if rect == nil then
    abort("A425_ACTION_INPUT_INVALID", ctx.t("error.judge_rect"))
  end
  return {
    direction = direction,
    delta_px = math.floor(delta_px),
    done = done,
    score = score,
    reason = reason,
    rect = rect,
    rect_changed = res.rect_changed == true,
    slider = res.slider,
  }
end

--- 同 VM 内调用 judge_impl；失败表折算成动作错误，宿主标记原样上抛（finally 会松开）。
local function call_judge(ctx, params)
  local ok, res = pcall(judge_impl, ctx, params)
  if not ok then
    if type(res) ~= "table" then
      error(res, 0)
    end
    local code = error_code_of(res, "A419_CAPTCHA_SOLVE_FAILED")
    local message = type(res.message) == "string" and res.message ~= "" and res.message
      or ctx.t("error.judge_failed")
    error({
      code = code,
      message = message,
      hint = type(res.hint) == "string" and res.hint or nil,
      detail = error_detail_of(res),
    }, 0)
  end
  return normalize_verdict(ctx, res)
end

local function signed_delta(verdict)
  if verdict.direction == "hold" or verdict.delta_px == 0 then
    return 0
  end
  if verdict.direction == "left" then
    return -verdict.delta_px
  end
  return verdict.delta_px
end

--- finally：松开（失败 / 取消 / 超时 / 成功都执行）。`input.up` 不移动光标。
local function release(ctx, cfg, state)
  local ok, err = pcall(ctx.rpa.act, { steps = { { type = "input.up" } } })
  state.held = false
  if not ok then
    ctx.log("warn", ctx.t("warn.release_failed"), { detail = error_detail_of(err) })
    return
  end
  if cfg.return_to_start then
    local moved, move_err = pcall(act, ctx, cfg, {
      { type = "input.move", x = state.start_x, y = state.start_y },
    })
    if not moved then
      ctx.log("warn", ctx.t("warn.return_failed"), { detail = error_detail_of(move_err) })
    end
  end
end

--- §7.3 主流程：按住 → 逐步移动 → 判断 → 再移动 → 松开。
local function drive(ctx, cfg, state, rect, win, sid)
  -- 2) 首次判断：拿到滑块起点。不复用 anchored 的资产：按内框重截一次，
  --    才能拿到真实的 capture scale（调用方资产的 scale 未知，直接按 1.0 换算会偏）。
  local verdict = call_judge(ctx, {
    rect = rect,
    window = win,
    moved_px = 0,
    step_px = cfg.step_px,
    session_id = sid,
    type_hint = "slider",
    round = 0,
  })
  local slider = verdict.slider
  if type(slider) ~= "table" or not is_finite_number(slider.x) or not is_finite_number(slider.y) then
    abort("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.no_slider"))
  end
  local cx = math.floor(slider.x)
  local cy = math.floor(slider.y)
  if not in_rect(cx, cy, rect) then
    abort("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.out_of_rect"))
  end
  state.cx, state.cy = cx, cy
  state.start_x, state.start_y = cx, cy

  -- 3) 按住（跨 ctx.rpa.act 批次保持；run 结束 / 取消 / panic 由宿主守卫兜底抬起）。
  act(ctx, cfg, { { type = "input.down", x = cx, y = cy } })
  state.held = true

  local total_px = 0
  local steps = 0
  local round = 0
  local delta = signed_delta(verdict)

  -- 4) 循环：移动 → 等画面稳定 → 判断 → 更新边界 → 下一轮方向
  while not verdict.done do
    if verdict.reason == "slider_missing" then
      abort("A446_CAPTCHA_ANCHOR_FAILED", ctx.t("error.slider_missing"))
    end
    if ctx.cancelled() then
      abort("A502_CANCELLED", ctx.t("error.cancelled"))
    end
    if steps >= cfg.max_steps then
      abort("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.max_steps", tostring(cfg.max_steps)))
    end
    if total_px >= cfg.max_total_px then
      abort("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.max_total_px", tostring(cfg.max_total_px)))
    end

    if delta ~= 0 then
      local nx = state.cx + delta
      if not in_rect(nx, state.cy, rect) then
        -- 越界：不注入，直接松开并报错。
        abort("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.out_of_rect"))
      end
      act(ctx, cfg, { { type = "input.move", x = nx, y = state.cy, drag = true } })
      state.cx = nx
      total_px = total_px + math.abs(delta)
    end
    -- 注入位移后**先等画面刷新再截图**：立即截图拿到的是位移之前的画面（1.100 实测
    -- 拼块描边还停在上一轮位置），求解器会把拼块判在旧位置、继续往同方向推 → 冲过头。
    ctx.sleep(cfg.settle_ms)
    steps = steps + 1
    round = round + 1

    verdict = call_judge(ctx, {
      rect = rect,
      window = win,
      moved_px = total_px,
      step_px = cfg.step_px,
      session_id = sid,
      type_hint = "slider",
      round = round,
    })
    if verdict.rect_changed then
      -- 弹框移动：更新边界；坐标仍用增量位移，但当前点必须仍在新内框内。
      rect = verdict.rect
      if not in_rect(state.cx, state.cy, rect) then
        abort("A419_CAPTCHA_SOLVE_FAILED", ctx.t("error.out_of_rect"))
      end
    end
    if verdict.done then
      break
    end
    delta = signed_delta(verdict)
  end

  return {
    ok = true,
    done = true,
    steps = steps,
    moved_px = total_px,
    rect = rect,
    score = verdict.score,
    reason = verdict.reason,
    session_id = sid,
  }
end

function run(ctx)
  local cfg = read_options(ctx)
  local selector = selector_from_options(ctx, cfg)
  local sid = "feeddo-" .. tostring(ctx.crypto.uuid())

  -- 1) 定位：品红描边内框（宿主未命中回 A446，不会猜坐标）。
  local anchored = ctx.capture.anchored({
    marker = { color = cfg.marker_color, tolerance = cfg.marker_tolerance },
    window = selector,
    auto_activate = cfg.auto_activate,
    inset = cfg.marker_inset,
  })
  local rect = rect_of(type(anchored) == "table" and anchored.rect or nil)
  if rect == nil then
    return fail("A446_CAPTCHA_ANCHOR_FAILED", ctx.t("error.anchor_rect"), error_detail_of(anchored))
  end
  local win = (type(anchored) == "table" and type(anchored.window) == "table") and anchored.window or nil

  ctx.log("info", ctx.t("log.start", sid), {
    rect = rect,
    max_steps = cfg.max_steps,
    max_total_px = cfg.max_total_px,
    step_px = cfg.step_px,
    mode = cfg.mode,
  })

  local state = { held = false, cx = 0, cy = 0, start_x = 0, start_y = 0 }
  local ok, result = pcall(drive, ctx, cfg, state, rect, win, sid)

  -- 5) finally：任何失败 / 取消 / 超时路径都必须松开，不留按下态。
  if state.held then
    release(ctx, cfg, state)
  end
  if not ok then
    error(result, 0)
  end
  ctx.log("info", ctx.t("log.done", sid, tostring(result.steps), tostring(result.moved_px)), {
    steps = result.steps,
    moved_px = result.moved_px,
  })
  return result
end
