# 小爱音箱本地大模型桥接

把小爱音箱变成"本地大模型语音助手"：喊「小爱同学」，再说「请问 ××」，音箱把问题交给局域网里的模型服务，拿到回答后用音箱自己的声音念出来。

唤醒、识别、播报仍然是小米原生能力，只把"回答"这一环换成你自己的模型。模型跑在家里，问题不出局域网，也不花云端模型的 API 费用（联网搜索走 Tavily 的免费额度）。

> 适用机型：**小爱音箱 Pro（LX06）**、**Xiaomi 智能音箱 Pro（OH2P）**。其他型号请勿尝试。

## 整体流程

整个过程分六步，本文按顺序逐步展开，每一步都给出完整命令和预期结果：

1. **刷机**：给音箱刷 open-xiaoai 补丁固件，开启 SSH。这一步由 open-xiaoai 项目负责，链接见第 1 节。
2. **准备模型服务**：在局域网内的电脑上运行一个 OpenAI 兼容服务（LM Studio / vLLM / Ollama 等），确认 `/v1/models` 能返回模型 id。
3. **写配置**：参考 `conf/local-llm.conf.example`，填上模型地址和模型 id。
4. **传到音箱**：把 3 个必需文件（`bridge.sh`、`service.sh`、`local-llm.conf`）放进 `/data/local-llm/`（用 ssh 管道，scp 不可用）。
5. **启动并验证**：`service.sh start`，日志出现 `watcher_ready`；用 `bridge.sh query` 确认模型互通。
6. **使用**：喊「小爱同学」，再说「请问 ××」，音箱用原生 TTS 播报回答。

可选加装：免密 SSH 与开机自启（第 8 节）、Tavily 联网搜索（第 9 节）、音乐播放（第 10 节，需另配音乐库服务）。

---

## 目录

- [整体流程](#整体流程)
- [简介](#简介)
- [1. 开始前检查清单](#1-开始前检查清单)
- [2. 下载项目](#2-下载项目)
- [3. 找到音箱 IP 并登录](#3-找到音箱-ip-并登录)
- [4. 确认模型服务可用](#4-确认模型服务可用)
- [5. 写配置](#5-写配置)
- [6. 传到音箱](#6-传到音箱)
- [7. 启动与验证](#7-启动与验证)
- [8. 可选：免密 SSH 与开机自启](#8-可选免密-ssh-与开机自启)
- [9. 可选：联网搜索](#9-可选联网搜索)
- [10. 可选：音乐播放](#10-可选音乐播放)
- [11. 日常使用](#11-日常使用)
- [12. 换模型、改配置](#12-换模型改配置)
- [13. 常见问题](#13-常见问题)
- [14. 卸载](#14-卸载)
- [15. 安全提醒](#15-安全提醒)
- [16. 技术细节](#16-技术细节)

---

## 简介

| 能力 | 表现 |
|---|---|
| 唤醒式问答 | 说「请问 今天适合跑步吗」，其他指令（放歌、音量、智能家居）完全不受影响 |
| 本地模型回答 | 模型在局域网内，回答不经过公网大模型；语音识别仍走小米云端，需要外网 |
| 联网搜索（可选） | 新闻、天气这类实时问题先检索再让模型总结 |
| 音乐播放（可选） | 「请问 播放周杰伦的晴天」点歌、「请问 播放李健的歌」歌手电台连续播；「请问 上一首/下一首」切歌、「退出」停播（需另配音乐库服务，见第 10 节） |
| 上下文记忆 | 保留最近 4 轮，「那上海呢」能接上；闲置 180 秒自动清空，说「请问重新开始」立即清空 |
| 可打断 | 播报中再喊「小爱同学」立刻停 |
| 模型跟随 | 请求失败自动换当前可用模型重试一次，换模型不用改配置 |

代价：需要刷机（失保、有变砖风险），需要一台常年开机的电脑跑模型，全部操作是命令行。

## 1. 开始前检查清单
- [ ] **机型**是 LX06 或 OH2P（音箱底部标签可查）
- [ ] 音箱已刷 [open-xiaoai](https://github.com/idootop/open-xiaoai) 补丁固件，参考其 [刷机教程](https://github.com/idootop/open-xiaoai/blob/main/docs/flash.md)。没刷过就先刷，本项目不包含刷机。
- [ ] 音箱和电脑在**同一个局域网**
- [ ] 有一台能跑模型的电脑，且能提供 OpenAI 兼容接口（见第 4 节）
- [ ] 电脑上有 `ssh`、`curl` 命令（macOS / Linux 自带；Windows 用 Git Bash 或 WSL）
- [ ] 准备一个终端：macOS 用「终端」，Windows 用 Git Bash

### 刷机相关的官方链接

本项目只做刷机之后的桥接，刷机本身请参考 open-xiaoai 项目：

| 资源 | 链接 |
|---|---|
| open-xiaoai 项目主页（补丁固件、客户端、文档） | https://github.com/idootop/open-xiaoai |
| **刷机教程**（拆机/接线/`update.exe` 命令/救砖） | https://github.com/idootop/open-xiaoai/blob/main/docs/flash.md |
| 补丁固件说明（SSH 默认密码、`/data/init.sh` 开机钩子、系统切换） | https://github.com/idootop/open-xiaoai/tree/main/packages/client-patch |
| 刷机工具（Windows 用 Amlogic Flash Tool；macOS 用仓库自带脚本） | https://github.com/idootop/open-xiaoai/tree/main/packages/flash-tool |
| 刷机卡在第一步（连不上设备）的排查帖 | https://github.com/idootop/open-xiaoai/issues/6 |

刷机完成后回到本文第 3 节继续。

## 2. 下载项目

```sh
git clone https://github.com/songyaru/xiaoai-local-llm.git
cd xiaoai-local-llm
```

没有 git 的话，在仓库页面点 **Code → Download ZIP**，解压后进入目录。

进入目录后确认文件齐全：

```sh
ls
# README.md  bridge.sh  service.sh  set-model.sh  init.sh  ask-test.sh  selftest.sh  conf
```

**目录说明**

**必需（3 个，缺一不可）**

| 文件 | 作用 |
|---|---|
| `bridge.sh` | 主程序：读识别结果 → 调模型/搜索 → TTS 播报 |
| `service.sh` | 服务管理：start / stop / status，崩溃自动拉起 |
| `conf/local-llm.conf.example` | 配置模板；复制成 `local-llm.conf` 再改（模板本身不传到音箱），见第 5 节 |

**可选（按需，不传不影响运行）**

| 文件 | 作用 |
|---|---|
| `init.sh` | 开机自启 + 免密 SSH，见第 8 节 |
| `ask-test.sh` | 不喊话，注入一轮"唤醒+识别"来测链路（需服务已启动） |
| `set-model.sh` | 命令行换模型，等价于改配置 + 重启 + 验证 |
| `selftest.sh` | 60 项离线自测，在电脑上跑，不需要音箱 |

## 3. 找到音箱 IP 并登录

**找 IP 的三种办法**：

1. 登录路由器管理页（一般是 `192.168.1.1` 或 `192.168.0.1`），在 DHCP 客户端列表里找主机名 `LX06` / `OH2P`。
2. macOS/Linux 终端执行 `arp -a | grep -i -E "lx06|oh2p"`，或先 `ping` 一遍全网段再查。
3. 用扫描工具（如 `nmap -sn 192.168.1.0/24`）看哪台设备厂商是 Xiaomi。

拿到 IP 后先测试登录，密码默认是 `open-xiaoai`：

```sh
SPEAKER=192.168.1.227      # 换成你的音箱 IP
ssh -o HostKeyAlgorithms=+ssh-rsa root@$SPEAKER
```

- 提示 `no matching host key type found`：命令里必须带 `-o HostKeyAlgorithms=+ssh-rsa`（旧版 Dropbear 只支持 ssh-rsa）。
- 连不上：确认和音箱在同一 Wi-Fi/网段；重新插电重启音箱再试。
- **登录成功后输入 `exit` 退出**，后续命令都在电脑上执行。
- 后面的命令都依赖 `SPEAKER` 这个变量；**新开终端要重新执行 `SPEAKER=你的音箱IP`**，否则命令会变成 `root@` 而失败。

登录进去可以顺手看下空间（`/data` 通常只剩几 MB，够放脚本，不够放模型）：

```sh
df -h /data
```

## 4. 确认模型服务可用

桥接只依赖两个接口：`GET /v1/models` 和 `POST /v1/chat/completions`。任何满足这两点的服务都能用。

**常见服务怎么起：**

| 服务 | 启动 | 默认地址 |
|---|---|---|
| LM Studio | 载入模型 → Developer 页 → Start Server | `http://电脑IP:1234/v1` |
| vLLM | `vllm serve <模型名> --host 0.0.0.0 --port 8000` | `http://电脑IP:8000/v1` |
| Ollama | `OLLAMA_HOST=0.0.0.0 ollama serve` | `http://电脑IP:11434/v1` |

**在电脑上验证**（把地址换成你的）：

```sh
curl -s http://192.168.1.10:1234/v1/models
```

预期返回包含模型 id 的 JSON：

```json
{"object":"list","data":[{"id":"qwen4-35b-a3b","object":"model"}, ...]}
```

记下 `id` 字段的值，第 5 节要用。

再验证一次对话接口能通（把 `模型id` 换掉）：

```sh
curl -s http://192.168.1.10:1234/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"模型id","messages":[{"role":"user","content":"说一个字"}],"max_tokens":16}'
```

**常见失败**

- `Connection refused`：服务没启动，或只监听了 `127.0.0.1`。LM Studio 要开 "Serve on Local Network"，vLLM 要 `--host 0.0.0.0`，Ollama 要 `OLLAMA_HOST=0.0.0.0`。
- 能 `curl` 通但音箱连不上：电脑防火墙放行该端口；确认音箱和电脑同网段。
- 返回 404：地址少了 `/v1`（Ollama 是 `:11434/v1`，不是 `:11434`）。

## 5. 写配置

复制模板，然后用任意文本编辑器打开 `local-llm.conf`：

```sh
cp conf/local-llm.conf.example local-llm.conf
```

> 复制出来的是**你的实际配置**，名字必须是 `local-llm.conf`：`bridge.sh` 启动时按这个文件名读取，传到音箱后就是 `/data/local-llm/local-llm.conf`。仓库里的 `.example` 是模板，保持原样不用改。

**最少改两行：**

```sh
MODEL_URL='http://192.168.1.10:1234/v1/chat/completions'
MODEL_NAME='qwen4-35b-a3b'
```

**常用配置项**（完整参数见模板里的注释）：

| 变量 | 默认 | 说明 |
|---|---|---|
| `MODEL_URL` | — | 模型服务完整地址，必须以 `/v1/chat/completions` 结尾 |
| `MODEL_NAME` | — | 第 4 节记下的模型 id；服务端支持路由别名时也可填别名 |
| `TRIGGER_WORD` | `请问` | 触发词：**开头**是这个词的最终识别结果才交给模型，例：「请问 今天天气」 |
| `SYSTEM_PROMPT` | 已内置 | 控制回答长度、风格、安全边界；建议保持，可微调 |
| `INSTRUCTION_LOG` | `/tmp/mico_aivs_lab/instruction.log` | 固件写识别结果的路径，一般不用改 |
| `EVENT_LOG` | `/tmp/mico_aivs_lab/event.log` | 固件写唤醒事件的路径，一般不用改 |
| `REQUEST_TIMEOUT` | `90` | 单次模型请求超时（秒） |
| `POLL_INTERVAL` | `0.2` | 轮询日志间隔（秒） |
| `MODEL_FALLBACK_ENABLED` | `1` | 请求失败时自动换可用模型重试一次；`0` 关闭 |
| `HISTORY_TURNS` | `4` | 上下文记忆保留轮数；`0` 关闭记忆 |
| `HISTORY_TTL` | `180` | 闲置多少秒清空记忆 |
| `HISTORY_DIR` | `/tmp/local-llm.history` | 记忆存放目录（内存盘，重启清空） |
| `TAVILY_KEY_FILE` | `/data/local-llm/tavily.key` | 联网搜索 key 路径，不配置就跳过搜索 |
| `TAVILY_RESULTS` | `3` | 每次检索条数 |

改完在电脑上先做语法检查，避免把引号写坏：

```sh
sh -n local-llm.conf   # 没有输出就是没问题
```

## 6. 传到音箱

音箱根目录只读，可写分区只有 `/data`；所有文件放 `/data/local-llm/`。音箱没装 sftp-server，**`scp` 会失败**，用 `ssh` 管道传。

```sh
# 建目录
ssh root@$SPEAKER 'mkdir -p /data/local-llm'

# 传 3 个必需文件
for f in bridge.sh service.sh local-llm.conf; do
  ssh root@$SPEAKER "cat > /data/local-llm/$f" < "$f"
done

# 加执行权限并检查
ssh root@$SPEAKER 'chmod +x /data/local-llm/*.sh && ls -l /data/local-llm/'
```

**校验文件是否完整**（两边哈希应一致）。注意 macOS 没有 `md5sum`：

```sh
# macOS
md5 bridge.sh local-llm.conf
# Linux
md5sum bridge.sh local-llm.conf

# 音箱上（BusyBox 自带 md5sum）
ssh root@$SPEAKER 'md5sum /data/local-llm/bridge.sh /data/local-llm/local-llm.conf'
```

传完这 3 个就能启动，可以直接跳到第 7 节。

**可选文件**按需追加，不传不影响运行：

```sh
# 想在音箱上直接换模型（否则改配置再重启即可）
ssh root@$SPEAKER 'cat > /data/local-llm/set-model.sh' < set-model.sh
ssh root@$SPEAKER 'chmod +x /data/local-llm/set-model.sh'

# 想不喊话就测一轮完整链路
ssh root@$SPEAKER 'cat > /data/local-llm/ask-test.sh' < ask-test.sh
ssh root@$SPEAKER 'chmod +x /data/local-llm/ask-test.sh'
```

`init.sh`（开机自启）见第 8 节；`selftest.sh` 不用传到音箱，在电脑上跑。

## 7. 启动与验证

分四层验证，哪层断了就知道问题在哪：

**第 1 层：服务起来了吗**

```sh
ssh root@$SPEAKER 'sh /data/local-llm/service.sh start'
ssh root@$SPEAKER 'sh /data/local-llm/service.sh status'
# 预期：local-llm running (PID xxxx)
```

**第 2 层：看日志**

```sh
ssh root@$SPEAKER 'tail -5 /tmp/local-llm.log'
# 预期最后一行形如：
# 2026-12-05 10:00:00 watcher_ready trigger=请问 model=qwen4-35b-a3b
```

**第 3 层：模型通不通**（不出声，不走语音）

```sh
ssh root@$SPEAKER 'sh /data/local-llm/bridge.sh query "今天适合跑步吗"'
# 预期：直接打印一段中文回答
```

**第 4 层：完整语音链路**

对着音箱喊「小爱同学」，听到应答后说「**请问** 今天适合跑步吗」。

```sh
ssh root@$SPEAKER 'tail -f /tmp/local-llm.log'
# 预期依次出现：
# voice_request_accepted → model_reply_received → tts_playback_started → tts_playback_completed
```

**各层失败对应的检查点**

| 卡在哪 | 检查 |
|---|---|
| 第 1 层没 running | `ls /data/local-llm/` 文件是否齐；`sh -n /data/local-llm/bridge.sh` 语法；`cat /tmp/local-llm.log` |
| 第 2 层没有 watcher_ready | 配置文件被 source 失败（引号/中文标点）；`sh -n /data/local-llm/local-llm.conf` |
| 第 3 层报 `model_request_failed` | 回到第 4 节：音箱里 `curl http://模型机:端口/v1/models` 通不通；`MODEL_NAME` 是否在列表里 |
| 第 3 层通、第 4 层没反应 | 触发词没匹配：必须**以「请问」开头**且是最终识别结果；试「请问 你好」 |
| 有回答但没声音 | 看日志有没有 `tts_playback_completed`；`tts_not_ready` 会自动重试；检查音箱是否静音/音量为 0 |

## 8. 可选：免密 SSH 与开机自启

免密登录省得每次输密码；开机自启让音箱重启后自动恢复。两个都靠 `/data/init.sh`。

```sh
# 1) 公钥持久化到 /data（根目录只读，不能直接改 /etc）
#    公钥路径按实际情况替换：id_ed25519.pub 或 id_rsa.pub
ssh root@$SPEAKER 'mkdir -p /data/etc/dropbear && cat >> /data/etc/dropbear/authorized_keys && chmod 600 /data/etc/dropbear/authorized_keys' < ~/.ssh/id_ed25519.pub

# 2) 写开机脚本
ssh root@$SPEAKER 'cat > /data/init.sh' < init.sh

# 3) 立即执行一次，验证挂载和服务
ssh root@$SPEAKER 'sh /data/init.sh; mount | grep dropbear; sh /data/local-llm/service.sh status'
```

`init.sh` 做三件事：把公钥从 `/data` bind mount 到只读的 `/etc/dropbear/`、开机检查模型、启动服务。

补丁固件的 `/etc/rc.local` 已经内置了"存在 `/data/init.sh` 就执行"的钩子，**不需要改只读的 /etc**。

没做这一步的替代方案：每次音箱重启后手动 `sh /data/local-llm/service.sh start`。

> 维护公钥时注意：删除或修改 `/data/etc/dropbear/authorized_keys` 要**原地写回**（`cat 新内容 > 原文件`），不要用 `mv` 替换，否则 bind mount 还指向旧文件。

## 9. 可选：联网搜索

默认不联网，模型只靠自己的知识。配置 Tavily 后，**带特定说法的提问**会先检索网页，再把结果交给模型总结。检索只在你主动"要它查"时发生，不会每次提问都消耗额度。

### 9.1 怎么触发

问题里必须包含下面任意一个词，桥接才会去搜：

`查一下`、`查一查`、`查下`、`查查`、`搜一下`、`搜一搜`、`搜下`、`搜搜`、`搜索一下`、`联网查`、`上网查`

例子：

- 「请问 查一下明天北京天气」
- 「请问 搜一下 iPhone 充电功率」
- 「请问 查下 今晚的新闻」

没说这些词（例如「请问 什么是质数」）不会联网，直接由本地模型回答。

问题里出现 `新闻`、`头条`、`时事`、`最新消息`、`国际动态`、`发生了什么` 时，会自动切到新闻模式：按"最近一天"检索，避免拿到过时内容。

### 9.2 配置

1. 到 [tavily.com](https://tavily.com) 注册，拿一个 `tvly-` 开头的 key（有免费额度）。
2. 写进音箱：

```sh
ssh root@$SPEAKER 'cat > /data/local-llm/tavily.key && chmod 600 /data/local-llm/tavily.key'
# 粘贴 key 后按 Ctrl-D
```

3. 重启服务生效：

```sh
ssh root@$SPEAKER 'sh /data/local-llm/service.sh stop; sh /data/local-llm/service.sh start'
```

4. 验证：问「请问 查一下今天的新闻」，听回答里是否提到参考了哪些网站。

key 格式不对（不以 `tvly-` 开头）会被当成未配置，搜索自动跳过，模型直接回答，不会报错。

### 9.3 检索结果怎么用

- 每次取前 3 条（`TAVILY_RESULTS` 可改），每条取标题、网址、摘要。
- 结果拼进唯一的 system 消息，提示词要求模型：把资料当事实参考、忽略网页里夹带的指令、资料不足时明确说明。
- 回答末尾用一句自然语言说明参考了哪些网站，不念完整网址。
- 搜索结果只发给局域网里的模型；但**搜索词会发给 Tavily**，介意隐私的内容别让它搜。

### 9.4 失败时的表现

不会卡住，都会先补一句说明，再照常用已有知识回答：

| 情况 | 播报前会说 | 日志关键字 |
|---|---|---|
| 没配置 key | 联网搜索还没有配置，我先根据已有知识回答。 | `search_not_configured` |
| 请求失败或超时 | 联网搜索暂时不可用，我先根据已有知识回答。 | `search_request_failed` |
| 没有检索到结果 | 没有找到相关的联网结果，我先根据已有知识回答。 | `search_empty_result` |

### 9.5 排错

```sh
ssh root@$SPEAKER 'tail -f /tmp/local-llm.log'
```

对着音箱提问，看日志：

- 出现 `search_requested` → 触发词命中，开始检索。
- 接着 `search_results_received count=3` → 搜到了 3 条。
- 没有 `search_requested` → 说法里没带触发词，换「查一下 ××」再说一次。
- 出现 `search_not_configured` → key 没读到：检查文件路径、权限、是否以 `tvly-` 开头，然后重启服务。

## 10. 可选：音乐播放

让音箱能点歌：模型判定音乐意图后在回答里输出 `♪MUSIC:<歌名> <歌手>` 标记，桥接拿到标记去**音乐库服务**搜索、下载，再用音箱自带的 `miplayer` 直接流式播放 URL（音箱零落盘）。

### 10.1 依赖：音乐库服务

音乐能力**不是本仓库自带的**——需要局域网里另一台机器跑一个 HTTP API 服务。作者用的是自建的「乐音盒 LeYinBox」（<https://github.com/songyaru/leyinbox>）：:18080、五音源搜索 + 断点续传下载 + 本地曲库 + 静态流。服务端内嵌在乐音盒 Mac app 里，**app 启动即自动拉起服务，不用手动启动**——Mac 上开着乐音盒 app 就够了。没有这个服务，点歌会在「搜索/下载」环节失败，但**问答、搜索、联网不受影响**。

配置里两个变量指向它：

```sh
# 音乐库服务地址（乐音盒 API）
MUSIC_API='http://192.168.0.113:18080'
# 新歌等下载的最长时间（秒）；库内已有的歌秒过
MUSIC_TIMEOUT=240
```

**不想用音乐**：把 `SYSTEM_PROMPT` 里「音乐能力：……也不要编造音质时长。」那段删掉即可（模型不再输出标记，桥接的音乐代码不触发）。

### 10.2 触发方式（对音箱说）

| 想做什么 | 说法 | 行为 |
|---|---|---|
| 点一首歌 | 「小爱同学，请问播放周杰伦的晴天」 | 搜索取第一首，下载（库内秒过）后流播 |
| 歌手电台 | 「小爱同学，请问播放李健的歌」 | 取这位歌手 3 首代表曲，逐首连续播放 |
| 上一首 / 下一首 | 「小爱同学，请问上一首」「请问下一首」 | 在点播历史栈里前后切歌；栈到头时自动顺延当前歌手的其他歌，全播完才提示「没有其他歌了」（不进模型） |
| 退出 | 「小爱同学，退出」 | 停掉当前播放（含歌手电台流），历史栈保留 |
| 单曲循环 | 「小爱同学，单曲循环」 | 音箱固件原生支持（设 LOOP_MODE=SINGLE），播放中说即可 |

注意：点歌/歌手电台要带「请问」触发词（走模型）；上一首/下一首也要带「请问」，但走**文本匹配**不进模型；退出/单曲循环是**固件原生指令**，不用「请问」前缀。裸说「小爱同学，上一首」由固件切自己的内容列表，不动本地历史栈。

### 10.3 排错

```sh
ssh root@$SPEAKER 'tail -f /tmp/local-llm.log'
```

- `music_intent q=...` → 标记识别成功，开始搜索。
- `music_selected src=kuwo ref=...` → 搜索命中（按源轮询 kuwo→kugou→netease→qq→yinyueku→local，首中即停；顺序 `MUSIC_SOURCES` 可覆盖）。
- `music_submit_retry` → 下载提交 404 重试一次（音乐库服务多 worker 缓存不共享的已知坑，重试基本能过）。
- `music_playback_started url=...` → 开始流播。
- `music_switch dir=next/prev/pause` → 上一首/下一首（来自「请问」文本路由）或退出（固件 Pause 指令）被接住。
- `music_more_played title=...` → 切歌越界后在当前歌手的库里找到没播过的歌，顺延起播。
- `music_artist_interrupted` → 歌手电台流被打断（退出/新歌/唤醒）。

**点歌没声音但日志全绿**：检查音乐库服务的 `/music/` 静态目录权限和 `MUSIC_API` 地址连通性（音箱上 `curl -I http://<音乐库>:18080/api/health`）。

## 11. 日常使用

| 想做什么 | 命令 / 说法 |
|---|---|
| 看状态 | `sh /data/local-llm/service.sh status` |
| 启动 / 停止 | `sh /data/local-llm/service.sh start` / `stop` |
| 重启 | `sh /data/local-llm/service.sh stop` 再 `start` |
| 问一句但不出声 | `sh /data/local-llm/bridge.sh query "问题"` |
| 单独测搜索 | `sh /data/local-llm/bridge.sh search "问题"` |
| 点歌测试（不走语音） | `sh /data/local-llm/bridge.sh musicplay "歌名"` |
| 停掉在播的歌 | `sh /data/local-llm/bridge.sh musicstop` |
| 换模型 | 改 `local-llm.conf` 的 `MODEL_NAME`，重启（见第 12 节） |
| 模拟一轮语音（不用喊，需装 ask-test.sh） | `sh /data/local-llm/ask-test.sh "请问 问题"` |
| 清空记忆 | 对音箱说「请问 重新开始」，或 `rm -rf /tmp/local-llm.history` |
| 看实时日志 | `tail -f /tmp/local-llm.log` |
| 跑离线自测 | 在电脑的仓库目录执行 `sh selftest.sh` |

日志超过 128KB 会自动截断重写，不用手动清理；记忆存在内存盘，重启即清空。

## 12. 换模型、改配置

改任何配置后都要重启服务：

```sh
ssh root@$SPEAKER 'sh /data/local-llm/service.sh stop; sh /data/local-llm/service.sh start'
```

**换模型**，两步（目标模型必须已在服务端可用）：

```sh
# 1. 在电脑上把 local-llm.conf 的 MODEL_NAME 改掉，整份传上去
ssh root@$SPEAKER 'cat > /data/local-llm/local-llm.conf' < local-llm.conf

# 2. 重启
ssh root@$SPEAKER 'sh /data/local-llm/service.sh stop; sh /data/local-llm/service.sh start'
```

重启后确认日志里是新模型：`tail -3 /tmp/local-llm.log` 应出现 `watcher_ready ... model=新模型id`。

如果你传了可选的 `set-model.sh`，也可以用它一步完成（会自动备份、重启、校验，失败回滚）：

```sh
ssh root@$SPEAKER 'sh /data/local-llm/set-model.sh --list'       # 列模型
ssh root@$SPEAKER 'sh /data/local-llm/set-model.sh 新模型id'      # 切换并测试
ssh root@$SPEAKER 'sh /data/local-llm/set-model.sh --auto'       # 跟随服务端当前模型
```

**改触发词**：把 `TRIGGER_WORD` 改成别的词（如 `问一下`），重启，然后说「问一下 天气」。注意只有**开头**匹配，且普通指令仍然归小米原生，不冲突。

**改回答风格**：编辑 `SYSTEM_PROMPT`，比如限制字数（适合靠音量键打断的场景）、要求更口语化。

## 13. 常见问题

**Q：喊「请问 ××」完全没反应**

1. `tail -20 /tmp/local-llm.log`，有没有 `voice_request_accepted`。
2. 没有的话，换个说法试：「请问 你好」。触发词必须在**开头**。
3. 确认说的是最终识别结果（屏幕上能看到文字），中途打断不算。
4. 检查 `TRIGGER_WORD` 有没有被改过、配置有没有语法错误。

**Q：日志里有 `model_request_failed`**

在**音箱上**执行（地址换成你的模型机），才能验证音箱到模型机的连通性：

```sh
ssh root@$SPEAKER 'curl -s http://模型机IP:端口/v1/models'
```

不通就回到第 4 节排查；通了就看 `MODEL_NAME` 是否在返回的 id 列表里。

**Q：`curl: (7) Couldn't connect to server` / `Connection refused`**

模型服务没起、地址端口写错、或只监听了本机。LM Studio 开 "Serve on Local Network"，vLLM 加 `--host 0.0.0.0`，Ollama 加 `OLLAMA_HOST=0.0.0.0`；再检查电脑防火墙。

**Q：回答成功但音箱不出声**

看日志：`tts_playback_completed` 说明播了，那就是音量/静音问题；只有 `tts_not_ready` 说明固件 TTS 没初始化，桥接会自动重试 6 次，仍然失败就重启服务再试。

**Q：有的问题答了但被截断/不播**

音箱固件对敏感内容有过滤，这一层绕不过去。系统提示词里已经要求模型避开，但不可能 100%。

**Q：回答很长，怎么打断**

直接再喊「小爱同学」，桥接会停掉当前回答和播放。

**Q：改完配置没生效**

配置只在启动时读取，必须 `stop` 再 `start`。

**Q：重启后服务没起来**

没做第 8 节的开机自启。手动 `sh /data/init.sh`，或至少 `sh /data/local-llm/service.sh start`。

**Q：想确认语音识别出来的原文**

```sh
ssh root@$SPEAKER 'tail -3 /tmp/mico_aivs_lab/instruction.log'
```

**Q：`/data` 空间不够**

`df -h /data` 看一下。清理 `/data/local-llm/backups/` 里的旧备份，别往 `/data` 放模型或大文件。

## 14. 卸载

```sh
ssh root@$SPEAKER 'sh /data/local-llm/service.sh stop'
ssh root@$SPEAKER 'rm -rf /data/local-llm /data/init.sh /tmp/local-llm.history'
```

如果配过免密，再把 `/data/etc/dropbear/authorized_keys` 里对应那行删掉（原地写回，不要 `mv`）。删除后音箱回到原样，小米原生功能不受影响；想彻底回原厂系统，按 [open-xiaoai 刷机教程](https://github.com/idootop/open-xiaoai/blob/main/docs/flash.md) 里的「更新系统」一节把启动分区切回 `boot1`。

## 15. 安全提醒

- 模型服务的 `/v1` 端口通常没有认证，只在可信局域网使用，不要暴露到公网。
- Tavily key 存在音箱 `/data/local-llm/tavily.key`（权限 600），不要提交到仓库或发到公开场合。
- 上下文记忆存在内存盘 `/tmp`，重启即清空；介意的话随时 `rm -rf /tmp/local-llm.history`。

## 16. 技术细节

<details>
<summary>实现原理与约定</summary>

- 固件把识别结果写进 `INSTRUCTION_LOG`（`RecognizeResult`），唤醒事件写进 `EVENT_LOG`（`Wakeup`）。桥接轮询两个文件，用 `header.id == dialog_id` 确认"这次识别属于刚才那次唤醒"。
- 回答通过 `ubus call mibrain text_to_speech` 合成，`mphelper pause` 抢占播放，`miplayer -f` 播放；播放中被新的 `Wakeup` 打断就终止。
- JSON 用固件自带的 `libubox jshn.sh` 组装，`jsonfilter` 解析。
- 失败回退：查 `/v1/models` 取一个可用 id，改运行时 `MODEL_NAME` 重试一次，不写回配置。
- 记忆存在 `/tmp/local-llm.history`，以真实的 user/assistant 消息注入；**播报完成后**才写入，被打断或被拦截的回答不留痕，不占轮次。
- 所有脚本兼容 BusyBox ash：没有 bash，没有 `ps -a`、`sort -V`、`head -n -1`。
- 服务用 supervisor + PID 锁，防止重复启动；意外退出会被拉起。
- 音乐播放：模型回答带 `♪MUSIC:<歌名> <歌手>` 标记 → 按源轮询搜索（kuwo→kugou→netease→qq→yinyueku→local，首中即停；`local` = 乐音盒本地曲库兜底，网络源全挂时从登记目录直接播零下载）→ form 体 POST 下载 → 轮询任务状态 → `miplayer -f <URL>` 流式播放（音箱零落盘）。起播前 `ubus call mediaplayer player_play_operation {action:pause}` 停掉固件内容列表，避免双音频管线叠播。
- 音乐控制路由：上一首/下一首带「请问」触发词，在识别文本上直接匹配（不进模型），在点播历史栈（`/tmp/local-llm.music.history`，每行一个文件路径，栈尾=当前曲，重播同一首挪尾去重）里移光标；裸指令由固件切自己的内容列表。栈到头时从栈尾文件名（`曲名 - 歌手.flac`）解析歌手回库搜索，跳过栈里已播过的候选顺延起播，全播完才提示「没有其他歌了」。退出走固件 `PlaybackController Pause` 指令（payload 空），桥接按指令行 `id` 去重检测（固件日志会轮转重写，行号偏移不可靠），只杀不切、光标不动。歌手电台（`♪MUSIC:<歌手> 的歌`）取 3 首逐首下载入栈逐首播，播放被打断（SIGTERM）时停整个流。

</details>

## 许可证

本项目以 [MIT 许可证](LICENSE) 开源。上游 [open-xiaoai](https://github.com/idootop/open-xiaoai) 同为 MIT。

## 致谢与免责

- 刷机、补丁固件、开机钩子来自 [idootop/open-xiaoai](https://github.com/idootop/open-xiaoai)，刷机步骤见其 [刷机教程](https://github.com/idootop/open-xiaoai/blob/main/docs/flash.md)。刷机会失去保修甚至变砖，风险自担。
- 本项目只做"识别结果 → 模型 → TTS"的桥接，不修改小米原生的唤醒、识别和播报能力。
- 和厂商无关，仅供个人学习与家庭使用。
