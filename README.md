# Moni-Action-CoFeedDo

Moni 动作：**边操作边反馈的滑块验证码闭环**（CoFeedDo）。在一个动作里完成「按住滑块 → 增量移动 → 问求解器判断 → 再移动」的闭环，到位才松开；判断能力同时以 `exports.judge` 暴露给其他动作复用。

> 动作协议：`moni-action-v2` · 动作 ID `c0feed0a1b2c3d4e5f60718293a4b5c6` · 引擎 Lua 5.4 · 版本 1.0.0

## 功能

- **单 VM 闭环**：原 ContinueDo（操作者）+ FeedCap（感知者）合并为一个动作包，每轮省掉一次新建 Lua VM、权限预检与子预算嵌套。
- **可复用感知**：`exports.judge` 契约不变（截图 + 问求解器，不注入键鼠），其他动作可直接调用。
- **安全边界**：最大步数 48、最大总位移 400px、注入点越出内框即 `A419`（不注入）、滑块消失即 `A446`；任何失败 / 取消 / 超时路径都会先松开鼠标（`input.up`），宿主守卫再兜底一次。
- **可中断**：每轮检查 `ctx.cancelled()`；开启「用户动鼠标即停」时用户移动鼠标即中止并松开。
- **纯 CPU**：判断在远端求解服务，客户端不跑模型。

## 安装

1. 用 Moni 客户端的「动作市场」安装，或把本目录放进 `<数据目录>/actions/c0feed0a1b2c3d4e5f60718293a4b5c6/`。
2. 在「动作设置」里授权：`screen.capture`、`input.inject`、`window.read`、`net.fetch`、`asset`。
3. `solver` 模式下在「求解端点」里配一条启用地址（或填「求解基址」），其域名在运行期并入网络白名单。

## 使用

1. 打开带品红描边的验证码弹框后直接运行；未给窗口时默认定位前台窗口，也可在选项里填窗口标题 / 进程。
2. `mock` 模式仅供本地与测试环境自测，**勿用于生产**。
3. 外部调用者可传 `params.window.handle` 精确指定弹框窗口，或直接调 `exports.judge`。

## 选项

| 选项 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `mode` | enum `solver`/`mock` | `solver` | 判断模式；`mock` 仅自测 |
| `solver_base` | string | 空 | 求解基址，留空时取「求解端点」第一条启用地址 |
| `solver_endpoints` | records(≤8) | 空 | 多条求解地址，取第一条启用的 |
| `api_key` | secret | 空 | 作为 `x-api-key` 发送，保存在系统钥匙串 |
| `probe_path` | string | `/captcha/probe` | 增量判断路径 |
| `http_timeout_ms` | int 1000–15000 | 5000 | 单次求解请求超时 |
| `min_score` | number 0–1 | 0.6 | 低于该值回 `A421` |
| `recheck_every` | int 1–50 | 5 | 每 N 轮重新做品红描边定位 |
| `use_caller_asset` | bool | true | 调用方传了 asset 时复用，省一次截屏 |
| `max_steps` | int 1–400 | 48 | 超过即 `A419` 并松开 |
| `max_total_px` | int 1–4000 | 400 | 按住期间累计位移上限 |
| `step_px` | int 1–200 | 6 | 每轮步长，也是 `judge` 缺省 `step_px` |
| `settle_ms` | int 0–2000 | 80 | 注入位移后、截图前等画面稳定（立即截图会拿到位移之前的画面） |
| `return_to_start` | bool | false | 松开后鼠标回起点 |
| `marker_color` | color | `#FF00FF` | 页面注入描边颜色 |
| `marker_tolerance` | int 0–255 | 40 | 描边颜色匹配容差 |
| `marker_inset` | int 0–4 | 1 | 去掉抗锯齿残留的内缩像素 |
| `auto_activate` | bool | true | 目标窗口不在前台时先激活 |
| `window_title` / `window_process` | string | 空 | 按标题 / 进程子串定位弹框窗口 |
| `humanize` | enum | `normal` | 宿主反机器人拟人注入档位 |
| `stop_on_user_input` | bool | true | 用户移动鼠标即中止并松开 |

## 求解协议（`moni-feedcap-v1`）

请求体包含截图矩形、累计位移、步长、轮次等字段；响应需给出 `direction`（`left`/`right`/`hold`）、`delta_px`（0–400）、`done`、`score`（0–1）与 `slider` 坐标，任一字段越界即判失败。业务码 0 / 100 / 200 视为成功。

- `moved_px` 是按住期间累计的**路径长度**（来回修正也累加），不是净位移，求解器只能拿它当「本轮最多挪了多远」；拼块真实位置一律以截图为准。
- `delta_px` 是**屏幕像素**（动作直接注入，不再换算）；`slider` 是**图内像素**（动作按 `区域原点 + 图内坐标 × scale` 换算），只在首轮（`moved_px == 0`）返回。
- `image.w/h` 是截图区域的屏幕尺寸，求解器据此把图内像素换算成屏幕像素。
- `reason == "slider_missing"` 表示画面里已找不到滑块，动作会重新定位一次，仍找不到即 `A446`。

## 错误码

`A419` 越界或超步数、`A421` 置信度不足、`A446` 滑块消失、`A434` 墙钟超时；其余为参数校验与求解服务错误，全部在 `locales/*.json` 有可读文案。

## 开发

```bash
# 校验动作包（Moni 发行包内自带 devtools）
moni-actions-devtools check .
```

`action.json` 为本地清单；`main.lua` 为唯一入口；`locales/zh-CN.json`、`locales/en.json` 提供文案（新增文案需两侧同步）。

## 许可

MIT，见 [LICENSE](LICENSE)。公开的只是本样例动作源码；市场上的付费包由服务端加密下发，本仓库不含任何加密密钥或凭据。
