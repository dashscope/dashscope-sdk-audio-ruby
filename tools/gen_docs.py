#!/usr/bin/env python3
# Copyright (c) Alibaba, Inc. and its affiliates.
"""派生「公有云百炼文档 Ruby 端」10 篇（结构对齐 C# / PHP 端）。

事实源全部从本仓库现取：
  bin/dashscope models       真机验证清单（可用性 / 默认值 / 反例 / 备注）
  lib/dashscope/**/*.rb      公开 API 面（类 / 方法 / attr / Struct / DEFAULTS）
  usage.md                   功能使用示例（示例代码唯一来源）

自检：覆盖率（清单每行有归属页）、禁用词（内部口吻 / CLI 开关残留）、围栏配平、
每个 ruby 样例 ruby -c。任何一项不过直接非零退出。
"""
import re
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
OUT = REPO / "dist" / "公有云百炼文档Ruby端"
USAGE = (REPO / "usage.md").read_text()
RUBY = ["/opt/homebrew/opt/ruby/bin/ruby"] if Path("/opt/homebrew/opt/ruby/bin/ruby").exists() else ["ruby"]

FACE_CN = {"asr": "实时语音识别", "tts": "流式语音合成", "sambert": "Sambert 语音合成",
           "filetrans": "录音文件转写（异步）", "flash": "录音文件转写（Flash）",
           "chat": "实时语音对话", "translate": "实时翻译", "live": "全双工语音会话（Live）"}

def parse_models():
    out = subprocess.run(RUBY + ["bin/dashscope", "models"],
                         capture_output=True, text=True, cwd=REPO).stdout
    rows, face = [], None
    for line in out.splitlines():
        m = re.match(r"  (\w+)  （dashscope ", line)
        if m:
            face = m.group(1)
            continue
        m = re.match(r"\s+([★ ✗]) (\S+)\s{2,}(.*)$", line)
        if m and face:
            rows.append({"face": face, "model": m.group(2), "mark": m.group(1), "note": m.group(3).strip()})
    return rows

ROWS = parse_models()
if not ROWS:
    sys.exit("models 清单解析为空")

# ---------------------------------------------------------------- API 抽取

GLOSS = {
    "api_key": "百炼 API Key（sk-xxx）。未设置时读取环境变量 DASHSCOPE_API_KEY。",
    "url": "服务地址（只接受百炼 DashScope 域名；业务空间专属域名可整体替换）。",
    "workspace_id": "业务空间 ID（X-DashScope-WorkSpace 头），可选。",
    "connect_timeout": "WebSocket 建连超时（秒）。",
    "start_timeout": "等待 task-started / session.created 超时（秒）。",
    "stop_timeout": "等待 task-finished / session.finished 超时（秒）。",
    "poll_interval": "轮询间隔（秒）。百炼查询接口限流 20 QPS/账号。",
    "completion_timeout": "等待任务终结的总超时（秒）。",
    "http_timeout": "单次 HTTP 请求超时（秒）。",
    "model": "模型名（可用集见「支持的模型」，★ 为默认）。",
    "format": "音频格式。",
    "sample_rate": "采样率（Hz），需与音频实际值一致。",
    "voice": "音色（必须与模型同代际同线，跨线服务端报 Engine error [411]/[418]）。",
    "volume": "音量 [0,100]，nil 不下发。",
    "rate": "语速倍率 [0.5,2.0]，nil 不下发。",
    "pitch": "语调倍率 [0.5,2.0]，nil 不下发。",
    "bit_rate": "码率 kbps，仅 opus/mp3 有效。",
    "seed": "随机种子，同参数同 seed 结果可复现。",
    "enable_ssml": "是否解析 SSML（仅一次性整段合成生效）。",
    "word_timestamp_enabled": "字级别时间戳开关。",
    "phoneme_timestamp_enabled": "音素级时间戳，须与字级同开。",
    "language_hints": "语种提示数组。",
    "instruction": "指令控制文本（方言/情感等，视模型）。",
    "extra_parameters_json": "自定义扩展通道：JSON 文本，平铺合并进 payload.parameters。",
    "vocabulary_id": "预编译热词表 ID。",
    "vocabulary": "即时热词（词 → 权重）。",
    "target_language": "目标语种。",
    "source_language": "源语种；nil 按 auto。",
    "transcription_model": "内部识别模型。",
    "modalities": "输出模态。",
    "finish_mode": "收尾方式覆盖（nil 按模型名自动判定）。",
    "turn_detection_mode": "轮次检测：server_vad / smart_turn / push_to_talk。",
    "vad_threshold": "VAD 灵敏度 [-1.0,1.0]。",
    "vad_silence_ms": "句末静音判定时长（ms）。",
    "tools_json": "function call 工具定义（JSON 数组文本）。",
    "instructions": "系统提示词。",
    "max_history_turns": "多轮历史 QA 轮数。",
    "usage": "收尾后的计费回执：合成/识别面为 task-finished 的 usage Hash（配 usage_text 可读）；Live 面为 UsageSummary（seconds 计费秒）。",
    "front_model": "Live 前台语音模型（session.update 的 `session.model`）：qwen-audio-4.0-realtime-preview（duplex）/ qwen-audio-3.1-realtime-flash（server_vad）。",
    "delegation": "Live 任务委派方式：client 由应用执行 / responses 交后台模型 / none 仅静默转写（模型不开口）。",
    "responses_model": "responses 委派的后台模型 ID（如 qwen4-max），delegation: :responses 时必填。",
}

def ruby_files_regions(path):
    """把源文件切成 (类名, 区域文本) 序列（class/module 层级简化处理：按 class 行切）。"""
    src = (REPO / path).read_text()
    parts = []
    for m in re.finditer(r"^\s*class (\w+)[^\n]*\n", src, re.M):
        start = m.start()
        nxt = re.search(r"^\s*class \w+", src[m.end():], re.M)
        end = m.end() + (nxt.start() if nxt else len(src) - m.end())
        parts.append((m.group(1), src[start:end]))
    # 顶部 module/Struct 常量与 DEFAULTS 也全文件扫（下面各自匹配）
    return parts, src

def parse_class(path, cls):
    regions, whole = ruby_files_regions(Path(path))
    body = next((b for n, b in regions if n == cls), None)
    if body is None:
        raise ValueError(f"找不到类 {cls} in {path}")
    # 类摘要：class 行之前的注释
    # 类摘要：class 行正上方连续的 # 注释
    idx = whole.index(f"class {cls}")
    buf = []
    for l in reversed(whole[:idx].splitlines()):
        ls = l.strip()
        if ls.startswith("#") and not ls.startswith("# frozen"):
            buf.append(ls[1:].strip())
            continue
        if ls == "" and buf:
            break
        if ls == "":
            continue
        break
    doc = "\n".join(reversed(buf))
    # 类注释里的可运行示例段不进摘要（截到第一处 .new( 或移植注记）
    dlines = doc.split("\n")
    for j, x in enumerate(dlines):
        if ".new(" in x or x.startswith("对应"):
            dlines = dlines[:j]
            break
    doc = "\n".join(dlines)
    lines = body.splitlines()
    methods, props, callbacks, structs, defaults = [], [], [], {}, {}
    pending = []
    private = False
    for i, l in enumerate(lines):
        s = l.strip()
        if s.startswith("#") and not s.startswith("# frozen") and not s.startswith("# ──"):
            pending.append(s[1:].strip())
            continue
        if s == "private":
            private = True
            pending = []
            continue
        m = re.match(r"attr_(?:accessor|reader) (:.*)", s)
        if m:
            for name in re.findall(r":(\w+)", m.group(1)):
                if name.startswith("on_"):
                    callbacks.append({"name": name, "summary": " ".join(pending)})
                elif name not in ("options",):
                    props.append({"name": name, "summary": " ".join(pending)})
            pending = []
            continue
        mm = re.match(r"def (?:self\.)?([\w.?]+)\(([^)]*)\)", s)
        if mm:
            name, args = mm.group(1), mm.group(2)
        else:
            mm = re.match(r"def (?:self\.)?([\w.?]+)\s*$", s)
            name, args = (mm.group(1), "") if mm else (None, None)
        if name is None:
            # 无限 def（def x = expr）：session_id / mute_input 这类单行方法，早先被漏抽
            mm = re.match(r"def (?:self\.)?([\w.?]+)\s*=", s)
            name, args = (mm.group(1), "") if mm else (None, None)
        if name:
            if not private:
                if name not in ("initialize", "inspect") and not name.startswith("build_") and name != "format_usage":
                    sig = f"def {name}" + (f"({args.strip()})" if args else "")
                    methods.append({"name": name, "summary": " ".join(pending), "sig": sig})
            pending = []
            continue
        pending = []  # 任何其它行（end、空行、常量）都会中断注释块归属
    # DEFAULTS 常量
    for m in re.finditer(r"DEFAULTS = \{\n(.*?)\n\s*\}.freeze", body, re.S):
        for km in re.finditer(r"(\w+): ([^\n,]+)", m.group(1)):
            defaults[km.group(1)] = km.group(2).strip()
    # initialize kwargs 里 DEFAULTS 之外的键（api_key/workspace_id 等）
    init = re.search(r"def initialize\((.*?)\)", body, re.S)
    extra = []
    if init:
        for km in re.finditer(r"(\w+):", init.group(1)):
            k = km.group(1)
            if k not in defaults and k not in ("**rest",):
                extra.append(k)
    # Struct 常量：找到 `NAME = Struct.new(` 后按平衡括号扫描参数表
    for sm in re.finditer(r"^\s*(\w+) = Struct\.new\(", body, re.M):
        depth, k, s2 = 1, sm.end(), ""
        while k < len(body) and depth:
            ch = body[k]
            depth += (ch == "(") - (ch == ")")
            if depth:
                s2 += ch
            k += 1
        fields = [f for f in re.findall(r":(\w+)", s2) if f != "keyword_init"]
        if fields:
            structs[sm.group(1)] = fields
    return {"name": cls, "summary": re.sub(r"\s*注[:：].*", "", doc).strip(),
            "methods": methods, "callbacks": callbacks, "structs": structs,
            "props": props, "defaults": defaults, "extra": extra}

def parse_struct(info, rn):
    return info["structs"].get(rn)

def usage_samples(heading):
    m = re.search(rf"^### {re.escape(heading)}\n(.*?)(?=^### |^## |\Z)", USAGE, re.M | re.S)
    if not m:
        sys.exit(f"usage.md 找不到小节：{heading}")
    return re.findall(r"```ruby\n(.*?)```", m.group(1), re.S)

POLISH = [("真机", "线上环境"), ("实测", "已验证"), ("demo", "示例工程")]

def polish(t):
    for a, b in POLISH:
        t = t.replace(a, b)
    return t

def table(headers, rows):
    out = ["| " + " | ".join(f"**{h}**" for h in headers) + " |",
           "| " + " | ".join("---" for _ in headers) + " |"]
    out += ["| " + " | ".join(c.replace("\n", " ") for c in r) + " |" for r in rows]
    return "\n".join(out)

def fence(lang, code):
    return f"```{lang}\n{code.strip()}\n```"

def ver_line():
    m = re.search(r"\*\*文档版本 ([\d.]+)\*\* ｜ 发布日期 (\S+)", USAGE)
    return f"**文档版本 {m.group(1)}** ｜ 发布日期 {m.group(2)}" if m else "**文档版本 1.1.1**"

DOMAIN_NOTE = ("**重要** 阿里云百炼为华北2（北京）地域推出了业务空间专属域名，能够为推理请求提供"
               "卓越的性能和更高的稳定性，建议从 `dashscope.aliyuncs.com` 迁移至 "
               "`{WorkspaceId}.cn-beijing.maas.aliyuncs.com`。`{WorkspaceId}` 需替换为真实的 "
               "Workspace ID，现有域名仍可正常使用。")

PAGES = [
    {"num": "11", "title": "Qwen-Audio-ASR-Streaming_Fun-ASR-Realtime实时语音识别Ruby SDK",
     "face": "asr", "only": lambda m: m.startswith(("qwen-audio", "fun-asr")),
     "src": "lib/dashscope/speech/funasr_transcriber.rb", "cls": "FunAsrSpeechTranscriber",
     "results": ["Sentence", "Word"], "section": "实时语音识别",
     "cli": "ruby bin/dashscope asr --audio speech_16k.pcm --model qwen-audio-3.1-asr-flash-streaming",
     "steps": ["创建 `FunAsrSpeechTranscriber` 实例并挂回调。",
               "`start()` 建连发送 `run-task`，等待 `task-started`。",
               "`send_audio(pcm)` 持续上行（建议 20ms/帧）。",
               "在 `on_sentence_begin` / `on_partial_result` / `on_sentence_end` 获取结果。",
               "`stop()` 收尾等待 `task-finished`（`on_completed`）。",
               "整段文件直接 `transcribe_pcm_file('x.pcm')`。"],
     "limits": ["上行音频建议单声道 16 bit PCM；`format:` 可声明 pcm/wav/mp3/opus/speex/aac。"
                "SDK 不校验声道数，双声道不会被拒绝，但多轨混音结果不保证。",
                "推送可以快于实时，但长音频要放大 `stop_timeout`，否则收尾超时、结果不完整。",
                "8 kHz 模型只接受 8000 Hz；服务端不校验 `sample_rate`，不符不报错、静默吞字。",
                "`*-message` 默认只回定稿，要中间结果须显式 `intermediate_result_enabled: true`。"]},
    {"num": "12", "title": "Paraformer实时语音识别Ruby SDK",
     "face": "asr", "only": lambda m: m.startswith("paraformer-realtime"),
     "src": "lib/dashscope/speech/funasr_transcriber.rb", "cls": "FunAsrSpeechTranscriber",
     "results": ["Sentence", "Word"], "section": "实时语音识别",
     "cli": "ruby bin/dashscope asr --audio speech_16k.pcm --model paraformer-realtime-v2",
     "steps": ["创建实例并把 `model:` 设为 `paraformer-realtime-v2`（或 8k 款）。",
               "`start()` → `send_audio()` → `on_sentence_end` 收定稿 → `stop()`。"],
     "limits": ["`paraformer-realtime-8k-v2` 仅支持 8000 Hz 采样率。",
                "该代模型会把「百炼」识别成「百练」，固定名词建议热词或改用 Qwen-Audio-ASR。",
                "协议与参数面与 Qwen-Audio-ASR / Fun-ASR 完全一致；新接入优先选 3.1 线。"]},
    {"num": "13", "title": "语音合成Qwen-Audio-TTS_CosyVoice Ruby SDK",
     "face": "tts", "src": "lib/dashscope/speech/synthesizers.rb", "cls": "CosyVoiceSpeechSynthesizer",
     "results": ["SentenceEvent"], "section": "流式语音合成",
     "cli": "ruby bin/dashscope tts --text \"你好。\" --output out.wav --model qwen-audio-3.1-tts-flash",
     "steps": ["创建 `CosyVoiceSpeechSynthesizer` 并挂回调。",
               "`start()` 建连发送 `run-task`。", "`send_text` 分段送文本；整段直接 `synthesize`。",
               "`on_audio` 收音频分片，`on_sentence` 收句进度。",
               "`stop()` 等待 `task-finished`；随后 `usage` / `usage_text` 读计费回执。",
               "中断当前句子但保留连接用 `cancel_keep_connection`。"],
     "limits": ["音色与模型必须同代际同线：3.1 线只认 `_v3.1` 后缀，3.0 线用裸名；跨线报 Engine error [411]/[418]。",
                "计费分两口径：`qwen-audio-*-tts-*` 按 token 计费——收尾后 `usage` 含 "
                "`input_tokens/output_tokens/total_tokens`（附带 characters）；`cosyvoice-*` 按字符计费，"
                "只有 characters。`usage_text` 如「字符 26，token 14+32=46」。",
                "`qwen-audio-3.1-tts-next` 是音频生成形态：脚本经 `extra_parameters_json` 的 text_prompt 传入，"
                "更慢、可能不回 task-finished，需放大 `stop_timeout` 并以已收字节判完成；服务端不稳定，投产必须带重试。",
                "`cosyvoice-v3.5-*` 只接受复刻/设计音色 ID，系统音色一律失败。",
                "SSML 只在一次性整段合成时生效。"]},
    {"num": "14", "title": "语音合成Sambert Ruby SDK",
     "face": "sambert", "src": "lib/dashscope/speech/synthesizers.rb", "cls": "SambertSpeechSynthesizer",
     "results": ["TimestampEvent"], "section": "Sambert 语音合成",
     "cli": "ruby bin/dashscope sambert --text \"你好。\" --output out.wav --model sambert-zhichu-v1",
     "steps": ["创建 `SambertSpeechSynthesizer`（发音人 = 模型名，无 voice 参数）。",
               "`synthesize(text)` 一次交完整文本并拿回全部音频；传块则边收边播。",
               "时间戳开 `word_timestamp_enabled` / `phoneme_timestamp_enabled`，从 `on_timestamps` 接收。",
               "收尾由服务端驱动：音频收完即 `on_completed`；随后 `usage` / `usage_text` 读取计费回执。"],
     "limits": ["仅支持华北2（北京）地域。",
                "文本一次性全量上行：协议没有 continue-task / finish-task，一个实例一个任务。",
                "`sambert-*` 交给 `CosyVoiceSpeechSynthesizer`（duplex 方言）会被拒绝："
                "`InvalidParameter: Request text is invalid!`。",
                "采样率 8000/16000(默认)/22050/24000；48k 发音人建议 48000，不匹配时服务端升降采样。",
                "音素级时间戳须与字级同开，单独开无效。",
                "按字符计费：`usage['characters']` / `usage_text`（如「字符 13」）。",
                "非中文发音人请按该语言书写文本（`sambert-beth-v1` 等以英文文本验证）。"]},
    {"num": "15", "title": "Qwen-Audio-ASR-Flash-Filetrans_Fun-ASR非实时语音识别Ruby SDK",
     "face": "filetrans", "only": lambda m: not m.startswith("paraformer"),
     "src": "lib/dashscope/transcription/file_transcribers.rb", "cls": "FileTranscriber",
     "results": ["Submission", "Result", "Subtask", "TranscriptionFile", "Output"], "section": "录音文件转写（异步两段式）",
     "cli": "ruby bin/dashscope filetrans --model fun-asr --file-url https://example.com/a.wav",
     "steps": ["创建 `FileTranscriber` 实例。", "`submit(request)` 提交，立即拿到 task_id。",
               "`wait_completion` 轮询到终态；或直接 `transcribe` 一步做完「提交→轮询→下载」。",
               "`download(url)` 解析结果 JSON（预签名地址：SDK 不发 Authorization、GET 不带 Content-Type）。",
               "排队中的任务可 `cancel_task`。"],
     "limits": ["HTTPS 提交+轮询，不是 WebSocket。", "查询接口限流 20 QPS/账号，长音频放宽 `poll_interval`。",
                "取消只对排队中的任务有效。", "实时识别名字传到这一面会被本地拦下并指路。"]},
    {"num": "16", "title": "Paraformer非实时语音识别Ruby SDK",
     "face": "filetrans", "only": lambda m: m.startswith("paraformer"),
     "src": "lib/dashscope/transcription/file_transcribers.rb", "cls": "FileTranscriber",
     "results": ["Result", "TranscriptionFile"], "section": "录音文件转写（异步两段式）",
     "cli": "ruby bin/dashscope filetrans --model paraformer-v2 --file-url https://example.com/a.wav",
     "steps": ["请求 `model:` 设为 `paraformer-v2`（或 8k 款），其余同异步两段式流程。",
               "`transcribe(request)` 一步拿到全部子任务结果。"],
     "limits": ["`paraformer-8k-v2` 只处理 8 kHz 电话录音。",
                "说话人分离请用 Fun-ASR。", "新接入优先选 `qwen-audio-3.1-asr-flash-filetrans`。"]},
    {"num": "17", "title": "非实时语音识别（Qwen-Audio-ASR-Flash_Fun-ASR-Flash）Ruby SDK",
     "face": "flash", "src": "lib/dashscope/transcription/file_transcribers.rb", "cls": "FlashFileTranscriber",
     "results": ["Result", "Sentence", "Word"], "section": "录音文件转写（Flash）",
     "cli": "ruby bin/dashscope flash --audio https://example.com/a.wav --model qwen-audio-3.1-asr-flash",
     "steps": ["创建 `FlashFileTranscriber`。", "构造 `Request`：`audio:` 支持 URL / Data URI / 本地文件。",
               "`transcribe(request)` 一次拿全量结果；`transcribe_streaming` 走 SSE 逐帧回调。"],
     "limits": ["这一面走 multimodal-generation 端点，模型名与异步两段式不能互换（SDK 本地拦截并指路）。",
                "同步等待整段识别，`http_timeout` 默认 2 分钟；长音频用异步两段式。",
                "本地裸 PCM/WAV 必须同时给 `sample_rate:`。"]},
    {"num": "18", "title": "Qwen-Audio-Realtime实时语音对话Ruby SDK",
     "face": "chat", "src": "lib/dashscope/qwen/realtime.rb", "cls": "Conversation",
     "results": ["ResponseSummary"], "section": "实时语音对话",
     "cli": "ruby bin/dashscope chat --audio ask16k.pcm --output response.pcm",
     "steps": ["创建 `Conversation` 并挂回调。", "`connect()` 建连（模型名经 URL query），等待 `on_session_ready`。",
               "`append_audio` 持续上行；推送间隙用 `pump` / `pump_until` 收事件。",
               "在 `on_user_transcript_completed` / `on_assistant_text_delta` / `on_assistant_audio_chunk` 取结果；"
               "工具调用经 `on_function_call` + `send_function_call_output` 回传。",
               "`on_response_completed` 后再 `finish()`；`abort()` 立即断开。"],
     "limits": ["音频以 Base64 塞在 JSON 事件里上行，体积比二进制帧多约三分之一。",
                "多轮复用一条连接；请在应答结束后再收尾，`session.finish` 一经发出服务端即停发本轮剩余数据。",
                "收尾按模型族自动判定（qwen-audio 发完即断 / omni 只关连接 / 其余等回执），`finish_mode:` 可覆盖。",
                "送完音频请补 ≥1 秒静音：VAD 靠静音判尾，不补则整轮悬着（已验证）。",
                "`qwen-audio-*-realtime` 建议显式 `voice:`（服务端默认音色不可靠，不给会被判不存在）；"
                "`qwen3.8-omni-flash-realtime` 必须显式音色（已验证 Tina/Serena/Dylan）。",
                "omni 老快照 `qwen3-omni-flash-realtime-2025-09-15` 需 `turn_detection_mode: :push_to_talk`。",
                "图像输入本批验证只覆盖音频链路；需上行视频帧用 `send_raw_event` 自行发送。"]},
    {"num": "19", "title": "Qwen-LiveTranslate实时翻译Ruby SDK",
     "face": "translate", "src": "lib/dashscope/qwen/realtime.rb", "cls": "Translator",
     "results": [], "section": "实时翻译",
     "cli": "ruby bin/dashscope translate --audio ask16k.pcm --source zh --target en",
     "steps": ["创建 `Translator`，设置源/目标语种。", "`connect()` 建连等待 `on_session_ready`。",
               "`append_audio` 持续上行；视频场景可 `append_image`。",
               "在 `on_source_transcript_updated` 取原文、`on_translation_text_delta` / "
               "`on_translated_audio_chunk` 取译文与译文语音。", "`finish()` 等待 `session.finished`。"],
     "limits": ["`qwen3.8-livetranslate-flash-realtime` 必须显式 `voice:`（默认音色被拒；已验证 Serena/Ethan/Dylan/Ryan/longanqian）。",
                "内部识别模型默认 `qwen3-asr-flash-realtime`，可经 `transcription_model:` 更换。",
                "音频末尾不需要补静音：`finish()` 会把最后一段冲出来。"]},
    {"num": "20", "title": "Qwen-Audio-Live全双工语音会话Ruby SDK",
     "face": "live", "src": "lib/dashscope/qwen/live.rb", "cls": "Live",
     "results": ["DelegationSummary", "UsageSummary"], "section": "全双工语音会话（Live）",
     "cli": "ruby bin/dashscope live --audio ask16k.pcm --output response_24k.pcm",
     "steps": ["创建 `Live`（`model:` 为 qwen-audio-*-live；`front_model:` 与 `delegation:` 必配）。",
               "`connect()` 建连发送 `session.update`，等 `on_session_ready`。",
               "`append_audio` 以 `session.input_audio.append` 上行 16k PCM；"
               "输入转写从 `on_user_transcript_delta` 读取。",
               "前台回复：字幕 `on_assistant_text_delta`、24k 音频 `on_assistant_audio_chunk`。",
               "client 委派：`on_delegation_created` 收任务，`send_thinking` / `send_instruction` / "
               "`send_commentary` 回传进度、追问与结果；前台函数经 `on_function_call` + `send_function_call_output`。",
               "responses 委派：`create_backend_response` / `append_backend_item`，后台事件从 `on_backend_event` 读。",
               "`mute_input` / `unmute_input` 临时静音上行。",
               "`finish()` 发 `session.close` 等 `session.closed`（最终计费秒数随回执落地 `usage`）；`abort()` 立即断。"],
     "limits": ["这一面是第三套事件方言：`session.input_audio.append` 上行、`session.close` 收尾，"
                "与 `Qwen-audio-*-realtime` 对话面（`input_audio_buffer.append` / `session.finish`）互不通用；"
                "名字传错一面会被 SDK 本地拦截并指路。",
                "`session.update` 必须携带前台模型 `session.model` 与 `delegation`，缺一服务端直接拒绝。",
                "前台模型二选一：`qwen-audio-4.0-realtime-preview` 配 `duplex`；"
                "`qwen-audio-3.1-realtime-flash` 只支持 `server_vad`（发 duplex 报「不支持该轮次模式」）。",
                "`delegation: :none` 会话能建立、输入能转写，但模型永不开口；要对话用 client 或 responses。",
                "音色跟前台模型走：4.0 用 live 音色（yunshu/xiaoman/wanfeng/qingyou/poxiao/maiya/wulong/xuesong，默认 yunshu），"
                "3.1 用 `_v3.1` 合成音色（默认 longanqian_v3.1）；跨线报 Unsupported voice。",
                "上行 16 kHz、下行 24 kHz 单声道 PCM16LE，均无 WAV 头；`session.output_audio.delta` 带 start/end 毫秒。",
                "按**会话秒**计费（不足 3 秒按 3 秒）：`usage.seconds` 每 5s 经 `session.usage.updated` 刷新，"
                "`session.closed` 定稿；responses 模式的后台 token 在 `response.event` 内层 usage。",
                "文本项（`send_user_text`）服务端接受但不触发前台语音回复；要回答请上行音频。",
                "duplex 回复为流式，字幕停止增长后再 `finish()`——提前 close 会掐断本轮。",
                "官方仅声明业务空间专属域名（`{WorkspaceId}.cn-beijing.maas.aliyuncs.com`）；"
                "通用域名 `dashscope.aliyuncs.com` 默认空间实测亦可，投产建议专属域名。"]},
]

FIELD_GLOSS = {
    "request_id": "服务端 request_id，排障用。", "task_id": "任务 ID。",
    "task_status": "任务状态（PENDING/RUNNING/SUCCEEDED/FAILED…）。",
    "subtask_status": "子任务状态。", "file_url": "对应的音频文件地址。",
    "transcription_url": "结果 JSON 的预签名下载地址（下载不带 Authorization/Content-Type）。",
    "code": "服务端错误码。", "message": "服务端错误描述。", "raw": "回执 JSON 原文。",
    "properties": "音频属性（格式/声道/采样率/时长）。", "transcripts": "各声道转写结果数组。",
    "text": "文本。", "sentences": "句子数组（含时间戳与词级信息）。",
    "begin_time_ms": "起始时间（毫秒）。", "end_time_ms": "结束时间（毫秒），中间结果可能为 nil。",
    "sentence_id": "句子序号。", "channel_id": "声道号。", "words": "词级时间戳数组。",
    "punctuation": "词后标点。", "fixed": "false 表示时间戳后续仍可能修正（仅中间结果）。",
    "speaker_id": "说话人编号（未开分离为 nil）。", "stash_text": "下一句预备文本（句尾报文携带）。",
    "is_begin": "是否句首报文。", "is_end": "是否句尾报文（文本已固化）。",
    "usage_duration_seconds": "已处理音频时长（秒）。", "submit_time": "提交时间。",
    "scheduled_time": "调度时间。", "end_time": "结束时间。",
    "status": "response.status（completed/failed/incomplete）。",
    "failure_reason": "非 completed 时的可读原因。", "total_tokens": "总 token 数。",
    "input_tokens": "输入 token 数。", "output_tokens": "输出 token 数。",
    "audio_input_tokens": "音频输入 token 数。", "audio_output_tokens": "音频输出 token 数。",
    "phase": "句子进度阶段（begin/synthesis/end）。", "sentence_index": "句子序号，从 0 开始。",
    "original_text": "原始文本。", "normalized_text": "归一化后的文本。",
    "billed_characters": "计费字符数（qwen-audio 线为附带计数，账单看 usage_text）。",
    "words": "字级时间戳数组。",
    "sentence_end": "是否句终（true 时文本固化）。",
    "begin_time": "起始时间（毫秒）。", "end_time_": "",
}

def render_page(pg):
    info = parse_class(pg["src"], pg["cls"])
    rows = [r for r in ROWS if r["face"] == pg["face"]]
    if pg.get("only"):
        rows = [r for r in rows if pg["only"](r["model"])]
    ok = [r for r in rows if r["mark"] != "✗"]
    bad = [r for r in rows if r["mark"] == "✗"]
    conn_names = {"api_key", "url", "workspace_id", "connect_timeout", "start_timeout",
                  "stop_timeout", "poll_interval", "completion_timeout", "http_timeout"}
    d = info["defaults"]
    all_keys = list(d.keys()) + info["extra"]
    conn = [k for k in all_keys if k in conn_names]
    eff = [k for k in all_keys if k not in conn_names]
    parts = [f"# {pg['title']}", "", ver_line(), "", DOMAIN_NOTE, ""]
    parts += ["## 快速开始", "", "1. 获取并配置 API Key（端侧勿硬编码长期 Key）。",
              "2. 安装 SDK：`gem 'dashscope'`（或仓库内 `require_relative 'lib/dashscope'`）。",
              "3. 命令行示例工程可直接验证本页链路：", "", fence("bash", pg["cli"]), "",
              "### 调用步骤", ""]
    for i, s in enumerate(pg["steps"], 1):
        parts.append(f"{i}.  {s}")
    parts += ["", "## 请求参数", ""]
    if conn:
        parts += ["### 连接与控制参数", "",
                  table(["参数", "默认值", "说明"],
                        [[f"`{k}:`", f"`{d.get(k, '—')}`", GLOSS.get(k, "—")] for k in conn]), ""]
    if eff:
        parts += ["### 效果参数", "",
                  table(["参数", "默认值", "说明"],
                        [[f"`{k}:`", f"`{d.get(k, '—')}`", GLOSS.get(k, "—")] for k in eff]), ""]
    parts += ["## 支持的模型", "",
              "下表为本 SDK 已验证可用的模型（★ 为默认值），新增/下线以控制台模型列表为准。", "",
              table(["模型", "已验证说明"], [[f"`{r['model']}`", r["note"]] for r in ok]), ""]
    parts += ["## 关键接口", "", f"### {info['name']}", "", info["summary"] or "", ""]
    for m in info["methods"]:
        parts += [f"#### `{m['name']}`", "", m["summary"] or "", "", fence("ruby-decl", m["sig"]), ""]
    if info["callbacks"]:
        parts += ["### 回调", "", table(["回调属性", "说明"],
                  [[f"`{c['name']}`", c["summary"] or "触发时机见对应方法说明"] for c in info["callbacks"]]), ""]
    if info["props"]:
        parts += ["### 只读属性", "",
                  table(["属性", "说明"],
                        [[f"`{p['name']}`", p["summary"] or GLOSS.get(p["name"]) or
                          FIELD_GLOSS.get(p["name"]) or "—"] for p in info["props"]]), ""]
    seen_results = set()
    parts_results = None
    for rn in pg["results"]:
        fields = parse_struct(info, rn)
        if not fields or rn in seen_results:
            continue
        seen_results.add(rn)
        if parts_results is None:
            parts.append("")
            parts.append("### 结果对象")
            parts_results = True
        parts += ["", f"#### {rn}", "",
                  table(["字段", "说明"], [[f"`{f}`", FIELD_GLOSS.get(f, GLOSS.get(f, "对应报文字段"))] for f in fields]), ""]
    parts += ["## 示例代码", ""]
    for s in usage_samples(pg["section"])[:2]:
        parts += [fence("ruby", s), ""]
    parts += ["## 使用限制", ""] + [f"- {l}" for l in pg["limits"]] + [""]
    parts += ["## 常见问题", ""]
    parts += [f"- `{r['model']}` 不可用：{r['note']}" for r in bad] or ["- 本页模型均已验证可用。"]
    parts.append("")
    return polish("\n".join(parts))

def render_public():
    parts = ["# Ruby SDK 接入与通用约定", "",
             "本篇是各能力调用文档的共同前提：如何引入 SDK、配置凭证与访问地址、"
             "协议形态、计费口径、错误码与真机验证全量清单。各能力的接口与示例见对应篇。", "",
             ver_line(), "", DOMAIN_NOTE, ""]
    parts += ["## 功能介绍", "",
              table(["能力", "类", "通信方式"],
                    [["实时语音识别", "`DashScope::Speech::FunAsrSpeechTranscriber`", "WebSocket 全双工·任务协议"],
                     ["流式语音合成", "`DashScope::Speech::CosyVoiceSpeechSynthesizer`", "WebSocket 全双工·任务协议"],
                     ["Sambert 语音合成", "`DashScope::Speech::SambertSpeechSynthesizer`", "WebSocket·任务协议（单发式）"],
                     ["录音文件转写（异步）", "`DashScope::Transcription::FileTranscriber`", "HTTPS 提交 + 轮询"],
                     ["录音文件转写（Flash）", "`DashScope::Transcription::FlashFileTranscriber`", "HTTPS 单次调用（可 SSE）"],
                     ["实时语音对话", "`DashScope::Qwen::Conversation`", "WebSocket·会话事件协议"],
                     ["全双工语音会话（Live）", "`DashScope::Qwen::Live`", "WebSocket·Live 事件方言"],
                     ["实时翻译", "`DashScope::Qwen::Translator`", "WebSocket·会话事件协议"]]), ""]
    parts += ["## 安装与运行要求", "", "Ruby ≥ 3.0，零第三方依赖（socket / openssl / net-http / json 标准库）。"
              "macOS Homebrew Ruby 缺系统信任库时 SDK 自动挂载常见 CA bundle，也可用环境变量 `SSL_CERT_FILE` 指定。", "",
              fence("ruby", "require 'dashscope'   # gem 安装后；仓库内 require_relative 'lib/dashscope'"), ""]
    parts += ["## 配置 API Key", "", fence("bash", "export DASHSCOPE_API_KEY=sk-xxxxxxxx"), "",
              "未显式传 `api_key:` 时 SDK 读取环境变量。", ""]
    parts += ["## 协议形态", "",
              "- **任务协议**（识别、合成）：`/api-ws/v1/inference` 上 `run-task` → `continue-task` → `finish-task`，一条连接一个任务。",
              "- **任务协议·单发式**（Sambert）：同一条通道，`header.streaming=out`，文本随 run-task 一次交完，无 continue/finish。",
              "- **会话事件协议**（对话、翻译）：`/api-ws/v1/realtime?model=…` 事件流，一条连接跨轮复用。",
              "- **Live 事件方言**（全双工会话）：同一 `/api-ws/v1/realtime` 端点，但收发音频走 "
              "`session.input_audio.append` / `session.output_audio.delta`，收尾 `session.close`。", ""]
    parts += ["## 计费口径", "",
              "- `qwen-audio-*-tts-*`（3.0/3.1 线）按 **token** 计费：usage 含 `input_tokens/output_tokens/total_tokens`（附带 characters）。",
              "- `cosyvoice-*` 与 Sambert 按**字符**计费：usage 只有 `characters`。",
              "- SDK 收尾后经 `usage` / `usage_text` 透出（如「字符 26，token 14+32=46」）。",
              "- `qwen-audio-*-live` 按**会话秒**计费（最少 3 秒）：`Live#usage.seconds`，`session.closed` 定稿。", ""]
    parts += ["## 全量模型清单（逐条验证）", "",
              table(["能力", "模型", "结论", "说明"],
                    [[FACE_CN[r["face"]], f"`{r['model']}`",
                      ("默认可用 ★" if r["mark"] == "★" else ("可用" if r["mark"] == " " else "不可用 ✗")),
                      r["note"]] for r in ROWS]), "",
              "`ruby bin/dashscope models [--face …] [--names-only]` 可现取同一张表。", ""]
    parts += ["## 错误码", ""]
    ec_src = (REPO / "lib/dashscope/support.rb").read_text()
    ec_block = ec_src.split("module ErrorCode", 1)[1].split("\n  end", 1)[0]
    ec = re.findall(r"^\s*([A-Z_]+) = (\d[\d_]*)\s*#\s*(.+)$", ec_block, re.M)
    parts += [table(["常量", "数值", "说明"],
                    [[f"`{n}`", v.replace("_", ""), d.strip()] for n, v, d in ec]), ""]
    parts += ["## 收尾与取消", "",
              "- 识别/合成：`stop()`（正常收尾，可重复）与 `cancel()`（立即断连、丢弃在途）。",
              "- **连接回收**：一连接一任务。`stop()` 收到 `task-finished` 后 SDK 自动关闭连接，无需手动 `dispose`；",
              "  `stop()` 只是超时（服务端可能还在补发）则保留连接，可再次 `stop()` 续收；`cancel_keep_connection`（directive=cancel）按语义保连接。",
              "- Sambert 无 finish 指令，服务端自动收尾；显式等待用 `wait_finished`（收完自动关连接）。",
              "- 对话/翻译：`finish()` 按模型族自动分流；`abort()` 直接断。",
              "- Live：`finish()` 发 `session.close` 并等 `session.closed`（携带最终计费秒数）；`abort()` 直接断。",
              "- 对话面请在**本轮应答结束后**再收尾。", ""]
    parts += ["## 本 SDK 不适用的模型", "",
              table(["能力", "模型", "原因"],
                    [[FACE_CN[r["face"]], f"`{r['model']}`", r["note"]] for r in ROWS if r["mark"] == "✗"]), ""]
    parts += ["## 各能力调用文档", "", "| 能力 | 文档 |", "| --- | --- |"]
    for pg in PAGES:
        parts.append(f"| {pg['title'].replace('Ruby SDK', '').rstrip()} | [{pg['title']}]({quote(pg['file'])}) |")
    parts.append("")
    return polish("\n".join(parts))

def quote(n):
    return n.replace("#", "%23").replace(" ", "%20")

def main():
    for pg in PAGES:
        pg["file"] = f"{pg['num']}-{pg['title']}.md"
    OUT.mkdir(parents=True, exist_ok=True)
    files = {pg["file"]: render_page(pg) for pg in PAGES}
    files["00-Ruby SDK 接入与通用约定.md"] = render_public()
    problems = []
    for name, text in files.items():
        (OUT / name).write_text(text)
        if text.count("```") % 2:
            problems.append(f"{name}: 围栏不配平")
        outside = re.sub(r"```.*?```", "", text, flags=re.S)
        outside = "\n".join(l for l in outside.splitlines() if not l.startswith("|"))
        outside = re.sub(r"`[^`\n]*`", "", outside)
        if re.search(r"--[a-z][a-z-]+", outside):
            problems.append(f"{name}: 正文残留 CLI 开关 {re.findall(r'--[a-z][a-z-]+', outside)[:3]}")
        if re.search(r"实测|真机|demo(?!\w)|TODO|FIXME", outside):
            problems.append(f"{name}: 内部口吻残留")
        # 表头之后一行都没有 = 抽取器空转，必须挡下来（PHP 端曾静默出过 17 张空表）
        tbls = text.splitlines()
        for i in range(len(tbls) - 1):
            if re.fullmatch(r"\|( :?-{2,}:? \|)+", tbls[i]) and not tbls[i + 1].startswith("|"):
                problems.append(f"{name} 第 {i + 1} 行: 空表格")
        for i, block in enumerate(re.findall(r"```ruby-decl\n(.*?)```", text, re.S)):
            for line in block.strip().splitlines():
                if line.strip() and not re.match(r"^def [\w.?!]+(\(|$)", line.strip()):
                    problems.append(f"{name} 声明块{i}: 非法签名行 {line[:60]!r}")
        for i, code in enumerate(re.findall(r"```ruby\n(.*?)```", text, re.S)):
            with tempfile.NamedTemporaryFile("w", suffix=".rb", delete=False) as f:
                f.write(code)
                tmp = f.name
            r = subprocess.run(RUBY + ["-c", tmp], capture_output=True, text=True)
            if r.returncode:
                problems.append(f"{name} 样例{i}: ruby -c 失败: {(r.stdout + r.stderr).strip()[:120]}")
            Path(tmp).unlink(missing_ok=True)
    all_text = "\n".join(files.values())
    missing = [r["model"] for r in ROWS if f"`{r['model']}`" not in all_text]
    if missing:
        problems.append(f"清单名字缺归属页: {missing}")
    print(f"  写出 {OUT} 共 {len(files)} 篇")
    if problems:
        for p in problems:
            print("  ✗", p)
        sys.exit(1)
    print(f"  自检通过：{len(files)} 篇；清单 {len(ROWS)} 行全覆盖；样例语法全部 ok")

if __name__ == "__main__":
    main()
