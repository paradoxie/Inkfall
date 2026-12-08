# ChromecastRemoteBridge

让 **Google Chromecast with Google TV 蓝牙遥控器** 在 macOS 上直接变身你的桌面无线遥控器、空中飞鼠与随身语音输入器。

这是一个原生、轻量的 macOS 菜单栏工具（Swift + SwiftUI + AppKit），无需额外驱动或后台服务，打通了 Chromecast 遥控器在 macOS 上原本无法直接使用的全部 15 个按键、飞鼠指针模式，以及遥控器内置的蓝牙麦克风语音通道。

---

## 核心特性

- **全 15 键完整映射**：支持上/下/左/右方向键、确认（OK）、返回、主页、音量加减、静音、YouTube、Netflix、信号源（Input）、电源以及蓝牙语音控制键。
- **飞鼠鼠标模式**：按下 **信号源（Input）** 键一键切换「飞鼠模式 / 按键模式」：
  - 方向键平滑加速移动鼠标指针（60fps）
  - OK 键模拟鼠标左键单击，返回键模拟鼠标右键单击
- **自定义快捷键录制**：
  - 可在设置界面为任意按键录制自定义组合键（`⌃ / ⌥ / ⇧ / ⌘ + 任意键`）
  - 支持直接绑定 **双击修饰键**（如 `双击 ⌥ Option`、`双击 ⌘ Command`、`双击 ⌃ Control`、`双击 ⇧ Shift`、`双击 fn`），完美适配微信输入法、搜狗等语音快捷键
- **遥控器自带麦克风语音输入（ATVV over BLE）**：
  - 通过 CoreBluetooth 接收遥控器的 IMA-ADPCM 音频，根据设备报告的 8 kHz 或 16 kHz 采样率解码
  - 在「偏好设置与按键映射」中可下载离线听写模型。16 GB 及以上内存的 Mac 默认推荐「准确」Qwen3-ASR 1.7B（4 位，下载 1.61 GB），其余默认推荐「快速」0.6B（1.88 GB）。两者可手动切换。所选模型下载期间可继续使用已安装的另一款模型，两款均未就绪时使用 Apple 本机普通话听写。录音和文字均在 Mac 上处理。[模型](https://github.com/QwenLM/Qwen3-ASR) · [4 位权重](https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-4bit) · [原生推理库](https://github.com/antirez/qwen-asr)
  - 系统听写不可用且本机尚无可用模型时，浮层会显示模型大小。点「下载本地模型」即可开始并查看进度，下载完成后再按语音键即可使用。
  - 下载可暂停。断网恢复或重新打开 App 后，会从已保存的位置继续；手动暂停后，点「继续下载」恢复。主下载源异常时自动切换备用源。空间不足会显示还需释放的容量。已安装的模型可点「校验并修复」，只重新获取缺失或损坏的文件。
  - 按住说话、松开输入，或短按开始、再按结束。按键后浮层立即出现，录音时显示「正在听」、实时声波和识别预览，松键后依次显示「正在识别」和「正在输入」。确认文字写入后浮层立即消失，无法确认时可从浮层取回听写。遥控器返回键可取消当前这句，连续两次预览一致的文字会加深显示。[微信输入法的轻按交互](https://apps.apple.com/sc/app/微信输入法/id1618175312) · [连续预览一致前缀的研究](https://github.com/ufal/whisper_streaming)
  - 长句在明显停顿处分段定稿，松键后只需核对尾段。停顿时麦克风保持录音，继续说话后预览会更新。上一句处理中可以继续说下一句，文字按顺序写入当前光标位置。
  - 日常听写省略末尾的单个中文句号，保留问号、感叹号和句间标点。在同一光标位置，20 秒内再次按键续说时，会按语意补逗号，例如「你先走」接「我马上到」会写成「你先走，我马上到」。光标或原文无法核对时，只输入本次听写。
  - 听写预览、光标写入和常用词重识别都会把逐字母拼读的「A P P」「S D K」连成「APP」「SDK」，保留「App Store」等英文词组的空格。连续两次听写英文单词时会自动补空格。
  - 增强模型在按下语音键时预热。单次听写空闲 10 秒后卸载，连续使用时保留 30 秒，内存紧张时提前释放。准确模式通过 Apple MLX 直接计算 4 位权重，图形加速不可用时自动回到本机 CPU。遇到人名、软件名或中英混说被听错，可从菜单选择「常用词重识别上一句…」。对照原句和新结果后可选择替换或复制。只有原输入框、光标和原句都能核对时才允许替换。
  - 可在「偏好设置与按键映射 → 听写常用词」编辑词表。勾选「首遍听写优先识别这些词」并保存后，从下一句起生效，支持 Qwen 和 Apple 本机听写。此项默认关闭，清空词表也会关闭。手动重识别仅在内存中保留最近一次有文字结果且时长不超过五分钟的听写音频。
  - 松键时记住输入框、选区和光标附近的文字。听写直接写入原处，支持多行；切换草稿或移动光标后，文字可从菜单取回。编辑器未提供可核对的光标时，可点「在此输入」或「复制听写」。仅主动复制会使用剪贴板。
  - 在偏好设置的「听写格式」中选择日常聊天、识别原文或整理成文。整理成文在本机按完整句子和段落提示分段，保留原意，并清理句首独立的「呃，」。预览、写入和常用词重识别使用本次录音选定的格式。
  - 从菜单选择「修改上一句听写…」可改字、还原上次修订，并写回经过核对的原处。未能核实写入的文字在浮层消失后仍可从「复制待取回的听写」取回。最近一次听写和最多八条待取回文字只存在内存，十分钟后自动清理，暂停遥控器控制、系统休眠或退出时也会清除。听写不生成历史文件，运行日志上限为 1 MiB。
  - 长听写中途断连或部分识别失败时，浮层会提示「听写中断」。点「复制已识别部分」可取回已识别文字，缺失片段前后的内容分行显示。只有预览可用时会标明「含未定稿预览」，供手动取回。
  - 在偏好设置的「长回复口令」里保存名称和正文，单独说「插入交付说明」即可写入名为「交付说明」的回复，保留标点和换行。只匹配最终识别的整句，可随时编辑或删除。口令只保存在本机，最多 32 条，每条正文最多 8 KB。
- **原生菜单栏体验**：
  - 分别显示按键和语音的连接状态，检测到遥控器唤醒时立即尝试恢复语音连接。支持飞鼠/按键模式切换及开机自启
  - 所有配置文件、运行日志收纳在「高级」子菜单中，界面简洁不打扰

---

## 听写方案与实测

1.0.16 与 1.0.15 在同一台 M5 Pro 上交替回放。连续听写短句时，识别进程的物理内存占用从 4.62 GiB 降至 3.43 GiB（准确模式），从 1.14 GiB 降至 0.47 GiB（快速模式）。两轮测试均包含一段 22 秒录音，模拟内存压力并卸载模型后，准确模式从 739 MiB 降至 90 MiB，快速模式从 702 MiB 降至 82 MiB。另用两款模型各回放 192 段短句和 30 段长对话，444 组新旧输出的文字和标点完全一致。[MagicData-RAMC](https://github.com/MagicHub-io/MagicData-RAMC)

1.0.15 与 1.0.14 在 M5 Pro 上用同一款 1.7B 模型回放真人普通话。192 段短句逐字输出相同。另测 30 段 18～34 秒对话，两个版本在 2,773 个参考字符中均有 137 处增、漏或错字（4.94%）。其中 5 段在松键时剩下的待识别音频更短，其余 25 段长度相同。[MagicData-RAMC](https://github.com/MagicHub-io/MagicData-RAMC)

1.0.12 用同一台 M5 Pro、同一款 1.7B 模型，在原始语速下交替回放 12 段自然对话。松键到整句就绪的中位时间从 0.89 秒缩短至 0.72 秒。模拟最后约 100 毫秒音频在松键后到达时，从 1.41 秒缩短至 0.82 秒。两种条件共 24 对回放，前后版本逐句输出相同。[MagicData-RAMC](https://github.com/MagicHub-io/MagicData-RAMC)

1.0.11 在 M5 Pro 上回放公开真人录音，关闭常用词。对照 1.0.10 的 0.6B 和 1.0.11 的「准确」模式，按人工原稿统计增字、漏字、错字，忽略标点、空格和大小写，保留数字写法的差异。

| 普通话录音 | 段数 | 参考字数 | 1.0.10 字错率 | 1.0.11 字错率 |
| --- | ---: | ---: | ---: | ---: |
| 自然对话，16 kHz 遥控器编码 | 192 | 3,162 | 6.01% | 5.76% |
| 相同对话，8 kHz 遥控器编码 | 192 | 3,162 | 6.83% | 5.57% |
| 真人朗读，16 kHz 遥控器编码 | 96 | 3,460 | 7.98% | 7.51% |
| 连续对话，28–40 秒，按实际听写流程分段 | 15 | 1,638 | 5.62% | 5.62% |

自然对话来自 8 场录音、16 位说话人。另取 36 段对话叠加 10 dB 信噪比的合成稳定噪声，编辑错误由 60 个降至 51 个。另取 40 段叠加真实厨房或车内背景录音，由 21 个降至 20 个。以上为软件回放。[MagicData-RAMC](https://github.com/MagicHub-io/MagicData-RAMC) · [Google FLEURS](https://huggingface.co/datasets/google/fleurs) · [DEMAND 环境录音](https://zenodo.org/records/1227121)

同机交替识别 12 段日常对话各两轮，录音时长中位数为 3.75 秒。模型已加载时，一次识别的中位用时由 0.35 秒增到 0.74 秒。

早期版本曾用 36 段合成普通话录音比较引擎。446 个参考字符中，Apple 本机听写有 111 个编辑错误，SenseVoice Small 有 54 个，Qwen3-ASR 1.7B 有 41 个，0.6B 有 35 个。当时采用了 0.6B。相同合成短句在 1.0.11「准确」模式下有 43 个编辑错误。另测的静音、白噪声和粉红噪声均得到空结果。

另取 FLEURS 简体普通话开发集音频归档的前 6 段真人朗读，通过同一遥控器编码、解码和增强识别流程回放。忽略标点、空格与大小写后，173 个参考字符有 4 个编辑错误。这组结果仅代表这 6 段朗读。[Google FLEURS 数据集](https://huggingface.co/datasets/google/fleurs)

1.0.6 提前显示首段预览，保留整句音频识别最终文本。5 次模型已加载的实时回放中，首段文字出现的中位时间从 1.25 秒缩短到 0.82 秒。模拟松键后 350 毫秒收到遥控器结束确认，最终文本就绪从 0.72 秒缩短到 0.37 秒。实际输入框另行核对写入结果。

1.0.9 在同一台 M5 Pro 上交替启动新进程，各回放六次。模拟按键至首段预览的中位时间由 1.82 秒降至 1.38 秒。对 16 句另行合成的含软件名短句，使用预设词表手动重识别后，22 处软件名由认对 11 处增至 18 处，单次重识别中位用时 0.37 秒。32 段 FLEURS 普通话测试集真人朗读的字符编辑数由 89 降至 83，共 1,093 个参考字符。

1.0.10 在原 36 段合成录音中启用首遍常用词后，446 个参考字符的编辑错误从 35 个降至 21 个，改善来自含 Safari 和 Mac 的同一句话在两种录音条件下的表现。另测 24 段近音词合成录音和 96 段 FLEURS 普通话真人朗读，开关词表前后逐句输出一致。在同一台 M5 Pro 上用 12 段短句交替回放三轮，默认听写的热模型推理中位用时从 344 毫秒降至 318 毫秒。

## 系统要求与硬件说明

- macOS 14.0 (Sonoma) 或更高版本（Apple Silicon）
- 已通过系统「蓝牙」配对连接的 **Chromecast Remote**（`VID: 0x18D1`, `PID: 0x9450`）
- **实测适配的芯片方案**：
  - 主控芯片厂商：**珠海杰理科技（`zhuhai_jieli`）BLE SoC 方案**（第三方/兼容款 Chromecast 语音遥控器，固件版本 `0.0.1`）
  - 语音协议：标准 Android TV Voice over BLE（ATVV，`AB5E0001` GATT 服务 + `16kHz` IMA-ADPCM 音频流）
  - > **注**：Google 原厂 Chromecast Voice Remote（如 G9N9N 等）采用不同的蓝牙主控芯片与固件，部分按键 Usage 码或 ATVV 语音帧格式可能存在差异，如遇按键未识别可通过「高级 → 查看运行日志」核对码值后调整。

![Chromecast 遥控器按键与语音键布局](assets/remote-layout.jpg)
- 首次使用时需授予以下系统权限：
  - **辅助功能（Accessibility）**：用于发送系统快捷键、媒体键与鼠标事件
  - **输入监控（Input Monitoring）**：系统限制读取遥控器 HID 报告时，可在偏好设置中点击「授权输入监控」
  - **蓝牙（Bluetooth）**：用于监听语音控制键及遥控器麦克风音频流
  - **语音识别（Speech Recognition）**：使用 Apple 听写时需要授权，并下载系统普通话听写资源；Qwen 可独立运行

---

## 直接下载安装（免编译）

1.0.13 的 Apple 芯片版安装包已用 Developer ID 签名并通过 Apple 公证，适用于 macOS 14.0 及以上版本。打开 DMG 后将 App 拖入「应用程序」即可安装。

[下载公证版 DMG](https://github.com/paradoxie/ChromecastRemoteBridge/releases/download/v1.0.13/ChromecastRemoteBridge-1.0.13-macOS-arm64.dmg) · [1.0.13 更新说明](docs/releases/1.0.13.md) · [GitHub Releases](https://github.com/paradoxie/ChromecastRemoteBridge/releases)

当前源码版的听写恢复、光标保护和模型切换改进见 [1.0.21 更新说明](docs/releases/1.0.21.md)。

---

## 快速构建与安装（从源码）

1. 克隆仓库：

```bash
git clone https://github.com/paradoxie/ChromecastRemoteBridge.git
cd ChromecastRemoteBridge
```

2. 运行一键编译、签名与安装脚本：

```bash
chmod +x scripts/build_and_install.sh
./scripts/build_and_install.sh
```

首次构建会下载并校验固定版本的 Qwen 原生推理库源码。脚本编译、签名并安装到 `/Applications/ChromecastRemoteBridge.app` 后启动应用。安装时可用 `SIGN_IDENTITY` 指定证书，默认优先读取本机项目配置。运行 `./scripts/build_and_install.sh --package` 可生成用于本地测试的临时签名 DMG。

覆盖安装会先校验签名，再原子交换应用。若新版本启动失败，脚本会恢复旧版，并在旧版原先运行时重新启动它。可用 `bash Tests/Integration/install_app.sh` 在临时目录验证升级与回滚。

准确模式随 App 附带听写用的预编译 Metal 运算。常规构建直接使用仓库内的资源。维护者更新解码器时，可用 Xcode Metal 工具链运行 `bash scripts/prepare_dictation_kernels.sh .build/qwen-native/mlx-0.25.2/mac14-arm64.whl Native/DictationKernels.metallib.gz` 重建资源，再校验构建脚本中的 SHA-256。[MLX 0.25.2 GPU 运算](https://github.com/ml-explore/mlx/tree/v0.25.2/mlx/backend/metal)

生成 Developer ID 签名和 Apple 公证的 DMG 可运行 `./scripts/build_and_install.sh --notarize`。本机配置 `.release-local/signing.env` 保存证书名称、签名钥匙串路径和公证配置名称，分别使用 `RELEASE_SIGN_IDENTITY`、`RELEASE_SIGN_KEYCHAIN`、`RELEASE_NOTARY_PROFILE`。签名包和公证回执均放在该 Git 忽略目录内。

运行 `swift test` 可执行应用回归测试。在 Apple 芯片 Mac 上下载准确模型后，可用合成普通话验证 1.7B 的 GPU 听写、常用词和流式文字回调。

```bash
bash scripts/build_qwen_runtime.sh --test-model "$HOME/Library/Application Support/ChromecastRemoteBridge/Models/Qwen3-ASR-1.7B-4bit-78a389c"
```

> 也可以直接用 Xcode 打开目录中的 `Package.swift` 进行调试与二次开发。

---

## 按键与功能一览

| 遥控器按键 | 硬件键码 / 通道 | 默认映射动作 |
| :--- | :--- | :--- |
| 上 / 下 / 左 / 右方向键 | `0x0042` ~ `0x0045` | 飞鼠模式下移动光标；普通模式下发送方向键 |
| 确认键 (OK) | `0x0041` | 飞鼠模式下鼠标左键；普通模式下 `Return` |
| 返回键 (Back) | `0x0224` | 飞鼠模式下鼠标右键；普通模式下 `Esc` |
| 主页键 (Home) | `0x0223` | `Space`（播放/暂停或空格） |
| 音量加 / 减 / 静音 | `0x00E9` / `0x00EA` / `0x00E2` | 系统音量调节与静音 |
| YouTube / Netflix 键 | `0x0077` / `0x0078` | 播放/暂停、下一曲（可自由改绑） |
| 信号源键 (Input) | `0x0189` | 切换「飞鼠模式 / 按键模式」 |
| 电源键 (Power) | `0x019E` | 锁定屏幕 (`⌃ ⌘ Q`) |
| 语音控制键 | BLE GATT `AB5E0004` | 新安装默认「遥控器麦克风语音输入」。升级保留已有映射，可在偏好设置中改绑 |

---

## 目录结构与运行数据

- `Sources/ChromecastRemoteBridge/main.swift`：主程序源码（按设备型号匹配的 IOKit HID 按键监听、CoreBluetooth ATVV 麦控与 IMA-ADPCM 解码、飞鼠引擎、语音悬浮弹窗及 SwiftUI 设置界面）
- `Resources/Info.plist`：应用 Bundle 配置与系统权限说明
- `Package.swift`：SwiftPM 工程描述文件
- `scripts/build_and_install.sh`：一键编译、签名、安装与启动脚本
- `assets/remote-layout.jpg`：适配遥控器外观与语音键示意图

运行态数据保存在用户目录 `~/.local/share/chromecast-remote-mac/`：
- `keymap.json`：按键映射配置文件
- `bridge.log`：运行日志

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
