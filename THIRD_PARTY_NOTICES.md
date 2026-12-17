# Third-party notices

## 大肥鱼 (Q版鲸鱼娘) character and animations

This bundle embeds animation frames converted from the open-source project:

- Project: **PC2005-cloud/dsh-pet**
- Repository: https://github.com/PC2005-cloud/dsh-pet
- Upstream code license: MIT
- Upstream asset files used (under `dsh-pet/assets/webm/`):
  - `待机呼吸休闲.webm` → `assets/pets/fat-fish/idle/`
  - `工作状态-思考冒泡.webm` → `assets/pets/fat-fish/thinking/`
  - `工作状态-忙碌点按.webm` → `assets/pets/fat-fish/working/`
  - `工作状态-清点归档.webm` → `assets/pets/fat-fish/review/`
  - `工作状态-原地踱步张望.webm` → `assets/pets/fat-fish/waiting/`
  - `工作状态-雀跃庆祝.webm` → `assets/pets/fat-fish/done/`
  - `工作状态-垂头叹气冒汗.webm` → `assets/pets/fat-fish/failed/`
  - `点击回应-开心跃动.webm` → `assets/pets/fat-fish/click/`
- Conversion: sampled at 8 fps, cropped to the character, scaled to 176×184, transparent RGBA PNG frames. No artwork was generated or added by this bundle.
- Upstream credit: 二创约定要求公开衍生作品附上原作者 GitHub 地址 https://github.com/PC2005-cloud/dsh-pet 。

### Character licensing

The 大肥鱼 is a community derivative of DeepSeek's whale motif, not an official DeepSeek character:

- Original character 「溟月」: Bilibili [@上善无形](https://space.bilibili.com/4456176)
- DeepSeek version (maid whale girl) design: Bilibili [@ZipZipPipe](https://space.bilibili.com/4168597)
- License: **CC BY-NC-SA 4.0** — Attribution · NonCommercial · ShareAlike
  https://creativecommons.org/licenses/by-nc-sa/4.0/deed.zh-hans
- The upstream author's statement says the character follows CC BY-NC-SA 4.0 and may not be commercialized in any form.
- This bundle is a non-commercial personal plugin. The animation frames remain under CC BY-NC-SA 4.0; any redistribution or adaptation of them must keep the attribution, the non-commercial restriction, and the same license.
- This plugin is not endorsed by or affiliated with PC2005-cloud, DeepSeek, or the character's original designers.

## Voice samples ("鲸" click sound and collision sound)

- Source page: **Fish Audio — 大肥鱼 voice model**, https://fish.audio/m/4414d91f86844e57ba5e511ccb78fa6d/
- Demo sample used: `https://platform.r2.fish.audio/tasks/2026-10-23/f1144e826ca74bc38df68a98989a5cea.mp3` (page transcript: “我是小鲸鱼，不是大肥鱼！”).
- Processing: extracted the “鲸” syllable (≈0.635–0.845 s) from the MP3, applied short fades and gain, and encoded as mono 16-bit 44.1 kHz PCM WAV (`assets/pets/fat-fish/sounds/click.wav`). The collision sound (`collide.wav`) is derived from that same syllable by pitch-shifting it down and mixing a synthetic low-frequency thump; it contains no additional third-party recordings.
- Rights note: the Fish Audio demo is a publicly available AI voice sample of the “大肥鱼” voice model; no explicit open license was found for the sample. It is bundled here only for this personal, non-commercial desktop-pet demo. For any redistribution or commercial use, check Fish Audio's terms and the voice owner's permission first. This plugin is not affiliated with or endorsed by Fish Audio or the voice owner.
- Search context: other community sound assets inspected were `click-duck.wav` from PC2005-cloud/dsh-pet and D1/D2/Ya1/Ya2 from RYANFFY/deepseek-dafeiyu-pet; neither is used in this bundle.
