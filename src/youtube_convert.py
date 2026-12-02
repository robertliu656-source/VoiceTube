#!/usr/bin/env python3
"""Standalone YouTube subtitle fetcher + configurable AI Chinese translator for VoiceTube.

No API keys are bundled. To enable Convert, configure your own Qwen (DashScope) or
any OpenAI-compatible translation API in ~/.config/voicetube/config.json or via
environment variables (DASHSCOPE_API_KEY / VOICETUBE_API_KEY / OPENAI_API_KEY).
"""

import hashlib
import html
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

CONFIG_PATH = Path.home() / ".config/voicetube/config.json"
CACHE_ROOT = Path.home() / "Library/Caches/OpenClose/VoiceTube/tasks"
OUTPUT_ROOT = Path.home() / "Documents/VoiceTube"

DEFAULT_API_BASE = "https://dashscope.aliyuncs.com/compatible-mode/v1"
DEFAULT_MODEL = "qwen-mt-plus"
FALLBACK_MODELS = ["qwen-mt-plus", "qwen-mt-flash", "qwen-mt-lite"]


def emit(payload: dict):
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def load_api_config() -> dict:
    cfg = {}
    if CONFIG_PATH.exists():
        try:
            cfg = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        except Exception as exc:
            raise RuntimeError(f"配置文件解析失败（{CONFIG_PATH}）：{exc}")

    api_key = (
        cfg.get("api_key")
        or os.environ.get("VOICETUBE_API_KEY")
        or os.environ.get("DASHSCOPE_API_KEY")
        or os.environ.get("OPENAI_API_KEY")
        or ""
    ).strip()

    if not api_key or api_key == "YOUR_API_KEY_HERE":
        raise RuntimeError(
            "尚未配置翻译 API Key。请在 ~/.config/voicetube/config.json 中填入你的千问（DashScope）或任意 OpenAI 兼容接口密钥，详情见 README。"
        )

    api_base = (
        cfg.get("api_base")
        or os.environ.get("VOICETUBE_API_BASE")
        or DEFAULT_API_BASE
    ).rstrip("/")
    model = (
        cfg.get("model")
        or os.environ.get("VOICETUBE_MODEL")
        or DEFAULT_MODEL
    ).strip()
    return {"api_key": api_key, "api_base": api_base, "model": model}


def extract_youtube_url(raw_text: str) -> str:
    text = raw_text.strip()
    urls = re.findall(r"https?://[^\s<>\"'）)】」]+", text)
    for u in urls:
        parsed = urllib.parse.urlparse(u)
        qs = urllib.parse.parse_qs(parsed.query)
        for key in ("q", "url", "u"):
            if key in qs:
                for val in qs[key]:
                    if "youtube.com" in val or "youtu.be" in val:
                        return normalize_youtube_url(val)
        if "youtube.com" in parsed.netloc or "youtu.be" in parsed.netloc:
            return normalize_youtube_url(u)
    return normalize_youtube_url(text.splitlines()[0].strip())


def normalize_youtube_url(value: str) -> str:
    if re.fullmatch(r"[A-Za-z0-9_-]{11}", value):
        return f"https://www.youtube.com/watch?v={value}"
    parsed = urllib.parse.urlparse(value)
    host = parsed.netloc.lower()
    vid = None
    if "youtu.be" in host:
        vid = parsed.path.strip("/").split("/")[0]
    elif "youtube.com" in host:
        qs = urllib.parse.parse_qs(parsed.query)
        if "v" in qs and qs["v"]:
            vid = qs["v"][0]
        else:
            parts = [p for p in parsed.path.split("/") if p]
            if len(parts) >= 2 and parts[0] in ("shorts", "live", "embed"):
                vid = parts[1]
    if not vid or not re.fullmatch(r"[A-Za-z0-9_-]{11}", vid):
        raise ValueError("未识别到有效的 YouTube 视频链接或视频 ID")
    return f"https://www.youtube.com/watch?v={vid}"


def clean_subtitles(raw: str) -> str:
    """Flatten VTT or timedtext XML cues, removing rolling overlaps."""
    if raw.lstrip().startswith("<?xml") or raw.lstrip().startswith("<timedtext"):
        root = ET.fromstring(raw)
        body = root.find("body")
        if root.tag != "timedtext" or body is None:
            raise RuntimeError("字幕 XML 格式无效")
        return "\n".join(val for p in body.findall("p") if (val := "".join(p.itertext()).strip()))

    out = []
    previous = []
    for block in re.split(r"\n\s*\n", raw.replace("\r", "")):
        lines = [line.strip() for line in block.splitlines()]
        if not any("-->" in line for line in lines):
            continue
        cue = []
        for line in lines[1:]:
            if not line or "-->" in line:
                continue
            val = html.unescape(re.sub(r"<[^>]+>|\{[^}]*\}", "", line)).strip()
            if val and (not cue or cue[-1] != val):
                cue.append(val)
        overlap = 0
        for n in range(min(len(previous), len(cue)), 0, -1):
            if previous[-n:] == cue[:n]:
                overlap = n
                break
        out.extend(cue[overlap:])
        previous = cue
    return "\n".join(out)


def fetch_metadata_and_subtitles(url: str, work: Path) -> tuple[dict, str, str]:
    import yt_dlp

    ydl_opts = {"quiet": True, "no_warnings": True, "skip_download": True}
    with yt_dlp.YoutubeDL(ydl_opts) as ydl:
        info = ydl.extract_info(url, download=False)
    if not info or not info.get("id"):
        raise RuntimeError("无法获取 YouTube 视频信息，请检查链接或网络")

    upload_date = info.get("upload_date") or ""
    published = (
        f"{upload_date[:4]}-{upload_date[4:6]}-{upload_date[6:8]}"
        if len(upload_date) == 8
        else "日期未知"
    )
    meta = {
        "id": info["id"],
        "url": url,
        "title": info.get("title") or info["id"],
        "channel": info.get("channel") or info.get("uploader") or "",
        "published": published,
        "duration": info.get("duration") or 0,
    }

    source_path = work / "source.txt"
    caption_path = work / "caption.json"
    if source_path.exists() and caption_path.exists():
        text = source_path.read_text(encoding="utf-8")
        kind = json.loads(caption_path.read_text(encoding="utf-8")).get("type", "unknown")
        return meta, text, kind

    emit({"stage": "subtitles", "message": f"正在下载完整字幕：{meta['title']}"})

    for kind, tracks in [
        ("manual", info.get("subtitles") or {}),
        ("automatic", info.get("automatic_captions") or {}),
    ]:
        en_tracks = tracks.get("en") or tracks.get("en-US") or tracks.get("en-GB") or []
        candidates = [e for e in en_tracks if e.get("ext") in {"vtt", "srv3"} and e.get("url")]
        for entry in candidates:
            try:
                req = urllib.request.Request(
                    entry["url"],
                    headers={"User-Agent": "Mozilla/5.0"},
                )
                with urllib.request.urlopen(req, timeout=30) as resp:
                    raw = resp.read().decode("utf-8", errors="ignore")
                cleaned = clean_subtitles(raw).strip()
                if len(cleaned) >= 20:
                    source_path.write_text(cleaned, encoding="utf-8")
                    caption_path.write_text(json.dumps({"type": kind}), encoding="utf-8")
                    return meta, cleaned, kind
            except Exception:
                continue

    raise RuntimeError("未找到可用的英文字幕（视频可能无字幕、为私有或受地区限制）")


def chunk_text(text: str, size: int = 4500) -> list[str]:
    lines = [ln.strip() for ln in text.splitlines() if ln.strip()]
    chunks = []
    buf = []
    cur = 0
    for ln in lines:
        if buf and cur + len(ln) + 1 > size:
            chunks.append("\n".join(buf))
            buf = [ln]
            cur = len(ln)
        else:
            buf.append(ln)
            cur += len(ln) + 1
    if buf:
        chunks.append("\n".join(buf))
    return chunks


def call_translation_api(text: str, cfg: dict, is_title: bool = False) -> tuple[str, str]:
    models_to_try = [cfg["model"]]
    if cfg["model"] in FALLBACK_MODELS:
        idx = FALLBACK_MODELS.index(cfg["model"])
        models_to_try = FALLBACK_MODELS[idx:]

    endpoint = f"{cfg['api_base']}/chat/completions"
    last_err = None

    for model in models_to_try:
        is_qwen_mt = model.startswith("qwen-mt")
        if is_qwen_mt:
            body = {
                "model": model,
                "messages": [{"role": "user", "content": text}],
                "translation_options": {
                    "source_lang": "auto",
                    "target_lang": "Chinese",
                    "domains": (
                        "Translate accurately into natural Simplified Chinese. "
                        "Keep all proper nouns, personal names, organizations, brands, "
                        "products, models, places, and technical terms in their original "
                        "English spelling without transliteration."
                    ),
                },
            }
        else:
            sys_prompt = (
                "Translate the following video title into a concise, natural Simplified Chinese title. "
                "Keep all proper nouns, personal names, brands, and technical terms in original English. "
                "Return only the translated title."
                if is_title
                else "Translate the following transcript faithfully and completely into natural Simplified Chinese. "
                "Do not summarize or omit anything. Keep all proper nouns, personal names, organizations, "
                "brands, products, and technical terms in their original English spelling."
            )
            body = {
                "model": model,
                "messages": [
                    {"role": "system", "content": sys_prompt},
                    {"role": "user", "content": text},
                ],
                "temperature": 0.2,
            }

        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        for attempt in range(3):
            req = urllib.request.Request(
                endpoint,
                data=data,
                headers={
                    "Content-Type": "application/json",
                    "Authorization": f"Bearer {cfg['api_key']}",
                },
            )
            try:
                with urllib.request.urlopen(req, timeout=120) as resp:
                    res = json.loads(resp.read().decode("utf-8"))
                content = res["choices"][0]["message"]["content"].strip()
                if content:
                    return content, model
                last_err = "接口返回空译文"
            except urllib.error.HTTPError as e:
                err_body = e.read().decode("utf-8", errors="ignore")
                last_err = f"HTTP {e.code}: {err_body[:160]}"
                if e.code in (401, 403):
                    raise RuntimeError(f"翻译 API 鉴权失败，请检查密钥：{last_err}")
                if e.code == 429 and attempt < 2:
                    time.sleep(1.5 * (attempt + 1))
                    continue
                break
            except Exception as exc:
                last_err = str(exc)
                if attempt < 2:
                    time.sleep(1.0 * (attempt + 1))
                    continue
                break

    raise RuntimeError(f"翻译失败：{last_err or '未知错误'}")


def clean_artifacts(text: str) -> str:
    return re.sub(r"&(?:amp;)*gt;\s*&(?:amp;)*gt;|&(?:amp;)*gt;|>>|>|gtgt", "", text, flags=re.I)


def reading_paragraphs(text: str, target: int = 280) -> list[str]:
    flat = re.sub(r"\s+", " ", text).strip()
    sentences = re.findall(r"[^。！？!?\n]+[。！？!?]?", flat)
    paragraphs = []
    buf = ""
    for s in sentences:
        s = s.strip()
        if not s:
            continue
        if buf and len(buf) + len(s) > target:
            paragraphs.append(buf)
            buf = s
        else:
            buf += s
    if buf:
        paragraphs.append(buf)
    return paragraphs


def format_cn_date(published: str) -> str:
    m = re.match(r"^(\d{4})-(\d{2})-(\d{2})$", published or "")
    if m:
        return f"{int(m.group(1))}年{int(m.group(2))}月{int(m.group(3))}号"
    return published or "日期未知"


def format_duration(seconds) -> str:
    if not seconds:
        return "未知"
    sec = int(seconds)
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    if h > 0:
        return f"{h}小时{m}分{s}秒"
    if m > 0:
        return f"{m}分{s}秒"
    return f"{s}秒"


def safe_filename(title: str, limit: int = 85) -> str:
    cleaned = re.sub(r"[/\\:*?\"<>|\x00-\x1f]", " ", title)
    cleaned = re.sub(r"\s+", " ", cleaned).strip(" .")
    return (cleaned[:limit].strip() if len(cleaned) > limit else cleaned) or "YouTube译文"


def unique_output_path(folder: Path, base_name: str, expected_text: str) -> Path:
    folder.mkdir(parents=True, exist_ok=True)
    candidate = folder / f"{base_name}.txt"
    if not candidate.exists():
        return candidate
    try:
        if candidate.read_text(encoding="utf-8") == expected_text:
            return candidate
    except OSError:
        pass
    for n in range(2, 100):
        alt = folder / f"{base_name} ({n}).txt"
        if not alt.exists():
            return alt
    raise RuntimeError("目标文件夹中存在过多同名文件")


def main():
    t0 = time.monotonic()
    if len(sys.argv) < 2:
        emit({"stage": "done", "ok": False, "error": "请先在文本框中粘贴 YouTube 链接"})
        sys.exit(1)

    try:
        cfg = load_api_config()
        url = extract_youtube_url(sys.argv[1])
        emit({"stage": "metadata", "message": "正在获取 YouTube 视频信息..."})

        # Create cache dir keyed by video ID
        vid = urllib.parse.parse_qs(urllib.parse.urlparse(url).query)["v"][0]
        work = CACHE_ROOT / vid
        work.mkdir(parents=True, exist_ok=True)

        meta, source_text, caption_kind = fetch_metadata_and_subtitles(url, work)

        emit({"stage": "title", "message": "正在翻译视频标题..."})
        title_cache = work / "title-zh.json"
        title_fp = hashlib.sha256((cfg["model"] + "\0" + meta["title"]).encode()).hexdigest()
        if title_cache.exists():
            cached = json.loads(title_cache.read_text(encoding="utf-8"))
            zh_title = cached["text"] if cached.get("fingerprint") == title_fp else None
        else:
            zh_title = None
        if not zh_title:
            zh_title, _ = call_translation_api(meta["title"], cfg, is_title=True)
            zh_title = " ".join(zh_title.split()).strip(' "“”')
            title_cache.write_text(
                json.dumps({"fingerprint": title_fp, "text": zh_title}, ensure_ascii=False),
                encoding="utf-8",
            )

        parts = chunk_text(source_text)
        total = len(parts)
        emit({
            "stage": "progress",
            "current": 0,
            "total": total,
            "message": f"正在翻译正文：第 0 / {total} 段...",
        })

        results = [None] * total
        used_models = []

        def translate_one(idx: int, part: str):
            part_file = work / f"part-{idx:05d}.json"
            fp = hashlib.sha256((cfg["model"] + "\0" + part).encode()).hexdigest()
            if part_file.exists():
                cached = json.loads(part_file.read_text(encoding="utf-8"))
                if cached.get("fingerprint") == fp and cached.get("text", "").strip():
                    return idx, cached["text"], cached.get("model", cfg["model"])
            translated, used_model = call_translation_api(part, cfg, is_title=False)
            part_file.write_text(
                json.dumps({"fingerprint": fp, "text": translated, "model": used_model}, ensure_ascii=False),
                encoding="utf-8",
            )
            return idx, translated, used_model

        with ThreadPoolExecutor(max_workers=2) as pool:
            futs = [pool.submit(translate_one, i, p) for i, p in enumerate(parts)]
            for done_count, fut in enumerate(as_completed(futs), 1):
                i, txt, mdl = fut.result()
                results[i] = txt
                if mdl not in used_models:
                    used_models.append(mdl)
                pct = int(done_count * 100 / max(total, 1))
                emit({
                    "stage": "progress",
                    "current": done_count,
                    "total": total,
                    "message": f"正在翻译正文：第 {done_count} / {total} 段（{pct}%）",
                })

        emit({"stage": "saving", "message": "正在核验译文并保存到 文稿/VoiceTube..."})
        cleaned_body = clean_artifacts("\n".join(results))
        paragraphs = reading_paragraphs(cleaned_body)
        body_text = "\n\n".join(paragraphs)
        body_chars = len(re.sub(r"\s", "", body_text))

        cn_date = format_cn_date(meta.get("published", ""))
        duration_text = format_duration(meta.get("duration"))
        caption_label = "发布者字幕" if caption_kind == "manual" else "YouTube 自动字幕"
        main_title = f"{cn_date} {zh_title}"

        header_lines = [
            main_title,
            "",
            f"视频时长：{duration_text}",
            f"正文总字数：{body_chars} 字（按非空白字符计）",
            "",
            "来源信息",
            f"原题：{meta.get('title', '')}",
            f"频道：{meta.get('channel', '')}",
            f"发布日期：{meta.get('published', '')}",
            f"视频 ID：{meta['id']}",
            f"原视频链接：{url}",
            f"字幕来源：{caption_label}",
            "",
            "完整译文",
            "",
        ]
        full_txt = "\n".join(header_lines) + body_text + "\n"

        out_path = unique_output_path(OUTPUT_ROOT, safe_filename(main_title), full_txt)
        if not out_path.exists():
            out_path.write_text(full_txt, encoding="utf-8")

        elapsed = int(round(time.monotonic() - t0))
        emit({
            "stage": "done",
            "ok": True,
            "txt_path": str(out_path),
            "filename": out_path.name,
            "title": main_title,
            "chars": body_chars,
            "duration_text": duration_text,
            "models": used_models,
            "elapsed_seconds": elapsed,
        })
    except Exception as exc:
        emit({"stage": "done", "ok": False, "error": str(exc)})
        sys.exit(1)


if __name__ == "__main__":
    main()
