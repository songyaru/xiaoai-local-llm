# 小爱音箱本地大模型桥接

把小爱音箱变成"本地大模型语音助手"：喊「小爱同学」，再说「请问 ××」，音箱把问题交给局域网里的模型服务，拿到回答用音箱自己的声音念出来。

唤醒、识别、播报全部还是小米原生能力，只在"回答"这一环换成了你的模型。模型跑在自己家里，问题不出局域网。

## 它能做什么

| 能力 | 表现 |
|---|---|
| 唤醒式问答 | 说「请问 今天适合跑步吗」，普通指令（放歌、音量、家居控制）完全不受影响 |
| 本地模型回答 | 接 LM Studio / vLLM / Ollama / 自建服务，模型在局域网内，无需联网 |
| 联网搜索（可选） | 接 Tavily，新闻、天气这类实时问题先检索再让模型总结 |
| 上下文记忆 | 保留最近 4 轮，「那上海呢」能接住；闲置 180 秒自动清空，说「请问重新开始」立即清空 |
| 可打断 | 播报中再喊「小爱同学」立刻停止 |
| 模型跟随 | 请求失败时自动查当前可用模型重试一次，换模型不用改配置 |

## 先确认这 5 件事

1. **机型**：小爱音箱 Pro（LX06）或 Xiaomi 智能音箱 Pro（OH2P）。**其他型号不要尝试。**
2. **已刷补丁固件**：本项目依赖 [open-xiaoai](https://github.com/idootop/open-xiaoai) 的补丁固件（它负责开启 SSH 和开机钩子）。没刷过的先看它的 [刷机教程](https://github.com/idootop/open-xiaoai/blob/main/docs/flash.md)。
3. **能 SSH 登录**：`ssh -o HostKeyAlgorithms=+ssh-rsa root@音箱IP`，刷机后的默认密码是 `open-xiaoai`。
4. **有模型服务**：局域网里任意 OpenAI 兼容服务，确认 `curl http://模型机IP:端口/v1/models` 有返回。常见默认端口：LM Studio `1234`、vLLM `8000`、Ollama `11434`（路径带 `/v1`）。
5. **会一点点命令行**：需要在一台电脑上执行几条 `ssh` 命令。Windows 用 Git Bash 或 WSL 也可以。

## 下载后先看目录

| 文件 | 作用 |
|---|---|
| `bridge.sh` | 主程序：读识别结果 → 调模型/搜索 → TTS 播报；含打断、回退、记忆 |
| `service.sh` | 服务管理：`start` / `stop` / `status`，崩溃自动拉起 |
| `set-model.sh` | 列出、切换模型，改完自动重启并测试 |
| `init.sh` | 开机入口：恢复免密 SSH → 开机模型检测 → 启动服务 |
| `ask-test.sh` | 不用喊话，注入一轮"唤醒+识别"来测链路 |
| `selftest.sh` | 60 项离线自测，在电脑上跑，不需要音箱 |
| `conf/local-llm.conf.example` | 配置模板，改完另存为 `local-llm.conf` |

## 部署（三步）

所有文件都放音箱的 `/data/local-llm/`。音箱根目录只读、`/data` 只有十几 MB，别往上面放其他东西。

先在电脑上设置音箱地址，后面命令都复用它：

```sh
SPEAKER=192.168.31.227   # 改成你的音箱 IP
```

**第 1 步：准备配置**

复制模板并修改，至少改两行：

```sh
cp conf/local-llm.conf.example local-llm.conf
# 编辑 local-llm.conf：
#   MODEL_URL   改成你的模型服务地址，例如 http://192.168.31.10:1234/v1/chat/completions
#   MODEL_NAME  改成 /v1/models 里列出的模型 id，例如 qwen3-27b
# 需要联网搜索的话，再准备 tavily.key（下一步写入）
```

**第 2 步：传到音箱**

音箱没有装 sftp-server，`scp` 会失败，用 `ssh` 管道传：

```sh
ssh root@$SPEAKER 'mkdir -p /data/local-llm'

for f in bridge.sh service.sh set-model.sh ask-test.sh init.sh local-llm.conf; do
  ssh root@$SPEAKER "cat > /data/local-llm/$f" < "$f"
done

ssh root@$SPEAKER 'chmod +x /data/local-llm/*.sh && ls -l /data/local-llm/'
```

**第 3 步：启动并验证**

```sh
ssh root@$SPEAKER 'sh /data/local-llm/service.sh start'
ssh root@$SPEAKER 'sh /data/local-llm/service.sh status'
ssh root@$SPEAKER 'tail -5 /tmp/local-llm.log'
```

日志里出现 `watcher_ready trigger=请问 model=你的模型名` 就算起来了。再直接问一句模型（不走语音，不出声）：

```sh
ssh root@$SPEAKER 'sh /data/local-llm/bridge.sh query "今天适合跑步吗"'
```

能打印出回答，说明模型这一环通了；然后对着音箱喊「小爱同学」，再说「请问 今天适合跑步吗」，听它念出来。

## 可选：免密 SSH 和开机自启

免密登录（推荐，省得每次输密码）：

```sh
# 电脑上的公钥路径按实际修改
ssh root@$SPEAKER 'mkdir -p /data/etc/dropbear && cat >> /data/etc/dropbear/authorized_keys && chmod 600 /data/etc/dropbear/authorized_keys' < ~/.ssh/id_ed25519.pub
ssh root@$SPEAKER 'cat > /data/init.sh' < init.sh
```

`init.sh` 会把公钥从 `/data` 挂载到只读的 `/etc/dropbear/`，并启动服务。补丁固件的 rc.local 已经写好了开机执行 `/data/init.sh` 的钩子，**不需要改只读的 /etc**。没做这一步也有替代方案：每次重启后手动 `sh /data/local-llm/service.sh start`。

## 日常使用

| 想做什么 | 命令 / 说法 |
|---|---|
| 看服务状态 | `sh /data/local-llm/service.sh status` |
| 重启服务 | `sh /data/local-llm/service.sh stop` 再 `start` |
| 换模型 | 改 `local-llm.conf` 的 `MODEL_NAME`，重启服务；或 `sh /data/local-llm/set-model.sh --list` |
| 跟随服务端当前模型 | `sh /data/local-llm/set-model.sh --auto` |
| 问一句但不出声 | `sh /data/local-llm/bridge.sh query "你的问题"` |
| 清空记忆 | 对音箱说「请问 重新开始」 |
| 临时停用 | `sh /data/local-llm/service.sh stop`（音箱原生功能不受影响） |
| 跑离线自测 | 在电脑上 `sh selftest.sh` |

## 常见问题

| 现象 | 原因与处理 |
|---|---|
| 喊了「请问 ××」没反应 | 先看 `tail /tmp/local-llm.log`：没有 `voice_request_accepted` 说明触发词没匹配上（要说**开头**就是「请问」，且是最终识别结果）；检查 `TRIGGER_WORD` 是否被改过 |
| 日志里有 `model_request_failed` | 模型服务不通或模型名不对。`curl http://模型机:端口/v1/models` 检查；确认 `MODEL_NAME` 在列表里 |
| `curl: (7) Connection refused` | 模型服务没启动，或地址/端口写错，或电脑防火墙拦截 |
| 回答出来了但没声音 | 看日志有没有 `tts_playback_completed`；`tts_not_ready` 会自动重试 6 次。音箱静音/音量为 0 也会这样 |
| 有的回答不播报 | 音箱固件对敏感内容有过滤，这一层绕不过去。系统提示词里已要求模型避开，但不可能 100% |
| 播报很长、想打断 | 直接再喊「小爱同学」，桥接会停掉当前回答 |
| 改完配置没生效 | 配置是启动时读取的，要 `service.sh stop` 再 `start` |
| 重启后服务没起来 | 没配 `init.sh` 或没挂载授权文件；手动 `sh /data/init.sh` 看输出 |

## 卸载

```sh
ssh root@$SPEAKER 'sh /data/local-llm/service.sh stop'
ssh root@$SPEAKER 'rm -rf /data/local-llm /data/init.sh'
# 如果配过免密，把 /data/etc/dropbear/authorized_keys 里对应那行删掉（注意不要 mv 替换源文件）
```

删掉后音箱回到原样，小米原生功能不受影响。

## 安全提醒

- 模型服务的 `/v1` 端口通常没有认证，只在可信局域网使用，**不要暴露到公网**。
- Tavily key 存在音箱 `/data/local-llm/tavily.key`（权限 600），不要提交到仓库或发到公开场合。
- 上下文记忆存在 `/tmp`（内存盘），重启即清空；想立即清除就 `rm -rf /tmp/local-llm.history`。

## 致谢与免责

- 刷机、补丁固件、开机钩子来自 [idootop/open-xiaoai](https://github.com/idootop/open-xiaoai)。刷机会失去保修甚至变砖，请自行评估风险。
- 本项目只做桥接，不修改小米原生的唤醒、识别和播报。

## 技术细节

<details>
<summary>实现原理（想改代码的看）</summary>

- 固件把语音识别结果写进 `/tmp/mico_aivs_lab/instruction.log`（`RecognizeResult`），唤醒事件写进 `event.log`（`Wakeup`）。桥接轮询两个文件，用 `header.id == dialog_id` 确认"这次识别属于刚才那次唤醒"。
- 回答通过 `ubus call mibrain text_to_speech` 合成，`mphelper pause` 抢占播放，`miplayer -f` 播放；播放中被新的 `Wakeup` 打断就 kill 掉。
- JSON 组装用固件自带的 `libubox jshn.sh`，解析用 `jsonfilter`。
- 请求失败回退：查 `/v1/models` 取一个可用 id，改运行时 `MODEL_NAME` 重试一次，不写回配置。
- 上下文记忆存在 `/tmp/local-llm.history`，以真实的 user/assistant 消息注入；播报完成后才写入，被打断或被拦截的回答不留痕。
- 全部脚本兼容 BusyBox ash（音箱上没有 bash、没有 GNU 工具）。

</details>
