---
name: procedural-sfx
description: '当前 OKut 草稿的音效库缺少合适的动作音效时，在本机生成独立 WAV。用于动画、章卡和录屏中的点击、弹出、掠过、落点、翻页和界面反馈。'
---

# 本地生成动作音效

先定位动作发生的帧，通过 `list_sound_effects` 搜索当前草稿的音效库。可以换动作名称、材质或中英文近义词再搜一次。找到听感合适的素材就用 `add_sound_effect` 上轨。用户指定只用库内素材时，缺少匹配的动作留空。

库里没有合适的声音时，自动制作任务在 `sound-cues.json` 写入镜头相对帧、`kind` 和库内搜索用的 `query`。OKut 会先查库，缺失时调用本技能的生成器并独立上轨。

```json
{"cues":[{"frame":12,"kind":"paper","query":"翻书 纸张 page turn"}]}
```

手工补音时，用本技能的 `scripts/procedural_sfx.py` 先生成 WAV，再通过 `add_audio` 按项目帧放入独立音轨。示例从技能目录运行，输出路径可改到草稿的素材目录。

```sh
python3 scripts/procedural_sfx.py pop --seed 12 -o "贴纸弹出.wav"
```

可用的 `kind` 包括 `click` 点击、`pop` 弹出、`whoosh` 掠过、`impact` 落点、`chime` 确认提示、`typing` 打字、`paper` 翻页、`tear` 撕纸、`error` 失败提示。重复动作可以换 seed 保持细微变化。生成器只需 Python 标准库，可离线运行。开发源码中的生成器位于 `Sources/OKutCore/Resources/procedural_sfx.py`。

上轨后按相邻口播和配乐调整 `audio.volumeDB`，留意短音的清晰度和合成峰值，读回确认帧位和增益。制作记录把来源写为「本地生成 · procedural-sfx」。

常用配方移植自 [bianbianzhu/procedural-sfx](https://github.com/bianbianzhu/procedural-sfx)，见 [MIT License](LICENSE)。
