# OKut AI 剪辑参考手册

## 自动化优先使用 MCP

先通过 OKut MCP 调用 `get_project`，确认当前草稿、画布、项目帧率、轨道和 `revision`。读草稿、导入素材、剪时间线、设置关键帧和查询任务状态时，优先调用对应的 MCP 工具。有口播时用 `get_caption_timing` 找到目标句的起止帧，再根据上下文决定镜头范围。编辑时传 `expectedRevision`，同一镜头的修改可用 `batch_edit` 一次保存，再用 `get_clip` 或 `get_project` 核对结果。

客户端没有加载 OKut MCP 时，可用同一个本地入口 `/usr/bin/python3 -B "/实际路径/OKut.app/Contents/Resources/okut_mcp.py" --call get_project`，把 `/实际路径/OKut.app` 换成本机的 App 路径。调用失败时先检查连接和当前草稿。只在 MCP 未覆盖或排查后仍不可用，且确实需要界面时，才对该步骤使用界面操作。核对构图和录制真实交互时，先看 MCP 的预览与录制工具能否完成。

## 所有生成视频都要配音效

生成的视频素材只包含画面。每次点击、弹出、翻页等动作所配的音效，无论来自音效库、外部导入还是本地生成，都在音频时间线上占一个独立片段，可单独移动、裁切、调音量和删除。全幅画面、绿幕、图标动画、软件演示和单独委托制作的片段都按这条规则执行。用户明确要求静音或只保留原声时，按当次要求处理。

1. 先看动作发生在哪一帧，再选声音。例如鼠标按下时配点击声，图标移到角落时配短促的掠过声。关键动作要有听得见的反馈，连续打字等陪衬声可以轻一些。
2. 优先从当前草稿的「音效」库找合适的素材，可用动作名称和近义词搜索。库中缺少合适素材时，使用 [procedural-sfx](procedural-sfx/SKILL.md) 在本机生成独立 WAV。用户指定只用库内素材时，该动作留空。
3. 制作进程在 `sound-cues.json` 中为每次动作记录相对帧和声音。视频保持无音轨，OKut 在「视频片段起点＋音效相对帧」分别放入音频片段。重叠的声音分行，实录原声需要保留时也单独上音轨。手工编排可用 MCP 的 `list_sound_effects` 找素材，用 `add_sound_effect` 放入库内音效，用 `add_audio` 把生成的 WAV 放到对应帧。仅在导出最终成片时混音。
4. **按成片里的听感定音量。** 先把播放音量调到平常听口播的位置，打开口播、配乐和音效一起听。观众第一次听就应能分辨点击、弹出或转场，同时能听清每个字。短动作音可先把音效自身的峰值放在约 −12 至 −9 dBFS，再按这句话的音量微调。听不出来就单独把这处音效提高 3 dB 再听。如果盖住了字，稍微调低或收短尾音。
5. 导出后用同一播放音量复核开头、中段和结尾，尤其是口播最响、动作最密的地方。把音效静音再打开，两遍应能清楚听出动作反馈的变化。尖峰留出余量，遇到爆音要回调。制作记录注明音效取自库中还是本地生成。

## 真实录屏和原生动画

- 不透明度用 `set_clip_properties` 调整，视频和图片传 `properties.video.opacity`，整段文字传 `properties.text.opacity`。0 表示完全透明，100 表示完全显示。视频和图片淡入淡出可用 `set_keyframe`、`set_keyframe_curve` 的 `opacity` 通道，按片段相对帧设置并用 `get_clip` 核对。画面不透明度不会改变音量。
- 保留完整的窗口、网页或桌面录屏，保持比例和操作需要的光标。缩放、平移等画面动画优先做到 OKut 片段上，方便后续逐帧修改。调焦时在检查器的缩放和位置通道使用同一组原生关键帧，推近和拉远都选「三次方缓入缓出」。
- 用 MCP 的 `set_clip_properties` 打开等比缩放。用 `set_keyframe` 建立 `scale` 和 `position`，再用 `set_clip_properties` 在对应帧填写 `scaleWidth`、`x` 和 `y`，最后用 `set_keyframe_curve` 给相邻关键帧设 `preset: "cubicInOut"`。这里的帧号是从片段开头算的相对帧号。用 `get_clip` 读回关键帧和曲线，实际预览核对构图。
- 截图和视频的斜视效果可直接使用片段透视。用 `set_clip_properties` 的 `properties.perspective` 设置 `tiltHorizontal`（正值使左侧靠近）、`tiltVertical`（正值使上侧靠近），或填写 `pinTopLeft`、`pinTopRight`、`pinBottomLeft`、`pinBottomRight` 的 X/Y。角点字段用小写 `x`、`y`，单位为画布像素，原点在左上角。静态造型直接写值，动画用相同属性名设关键帧和曲线。用 `get_clip(frame: …)` 读回指定片段内帧的四角位置。
- 录软件、网页或桌面时读取[录屏聚焦与拉远](screen-recording-focus/SKILL.md)。缩放或平移会露出画面边缘时，按技能默认将黑边合进录屏素材，每段只上轨一个录屏片段。需要逐步显示输入文字时再读[输入框逐步呈现](input-field-reveal/SKILL.md)。
- 需要给实录打码时，参照[按关键词定位局部打码](screen-recording-focus/SKILL.md#按关键词定位局部打码)。先找指定文字或控件，再只遮它在画面中的区域。
- 例如口播说「我想把名字再放大一点」时，先定位这句口播，保留真实网页全幅，让录屏中的鼠标在「你的名字」标题附近轻轻绕一下。需强调标题时，用原生缩放和 X／Y 对准标题；动作与这句口播对齐。

## AI 生成画面

- 首次介绍软件、平台或品牌时，按[展示真实品牌标识](brand-identity/SKILL.md)先单独展示真实大图标，让同一图标缩小移到角落，落稳后再开始演示。
- 制作口播绿幕叠加时，按需读[口播绿幕过程动效](process-green-screen-motion/SKILL.md)。优先把口播中的操作和变化做成能看懂的连续动作，并留时间给结果反馈。
- 先确定镜头在口播或分镜中的起止帧，再通过 `create_ai_segment` 创建有标题、提示词、`startFrame` 和 `endFrame` 的 AI 片段。已有片段用 `update_ai_segment`。AI 片段的 `endFrame` 包含最后一帧；若定位读到的是 `endFrameExclusive`，填入时减一。
- 从这个片段发起 `generate_ai_video`。全幅生成画面用 `picture`，用于叠加的生成元素用 `greenScreen`。生成结果回到同一个 AI 片段，通过 `get_ai_segment` 确认原起止帧、标题和状态，时间线上可以从 AI 片段区分生成画面。
- 真实录屏原片可直接剪辑。使用 `codexTask` 委托制作画面时，核对结果再上轨。已上轨的 Codex 制作画面用 `adopt_ai_video` 原位登记为 AI 片段，保留当前帧范围、源文件、原生关键帧和音频关联。标题写明画面实际来源，例如「豆包工作实录 · 输入演示」。
