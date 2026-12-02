#!/usr/bin/env python3
"""Persistent JSON-lines TTS worker using Microsoft Edge Neural TTS (Yunxi)."""

import asyncio
import json
import os
import shutil
import subprocess
import sys
import tempfile
import traceback
import edge_tts

VOICE = "zh-CN-YunxiNeural"
MAX_PLAYBACK_CONCURRENCY = 2
MAX_EXPORT_CONCURRENCY = 4
FFMPEG_PATH = "/opt/homebrew/bin/ffmpeg"


async def synth_chunk_to_file(text: str, voice: str, rate: str, out_path: str) -> tuple[bool, str | None]:
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    tmp_path = out_path + ".part"
    last_err = None

    for attempt in range(3):
        try:
            communicate = edge_tts.Communicate(text=text, voice=voice, rate=rate)
            await communicate.save(tmp_path)
            if os.path.exists(tmp_path) and os.path.getsize(tmp_path) > 0:
                os.replace(tmp_path, out_path)
                return True, None
            last_err = "empty audio output"
        except asyncio.CancelledError:
            if os.path.exists(tmp_path):
                try:
                    os.remove(tmp_path)
                except OSError:
                    pass
            raise
        except Exception as exc:
            last_err = str(exc)
            if os.path.exists(tmp_path):
                try:
                    os.remove(tmp_path)
                except OSError:
                    pass
            if attempt < 2:
                await asyncio.sleep(0.6 * (attempt + 1))

    return False, last_err or "synthesis failed"


async def synthesize_one(req: dict, sem: asyncio.Semaphore, send):
    req_id = req.get("id")
    session = req.get("session")
    index = req.get("index")
    text = (req.get("text") or "").strip()
    voice = req.get("voice") or VOICE
    rate = req.get("rate") or "+0%"
    out_path = req.get("out")

    if not text or not out_path:
        await send({
            "id": req_id,
            "session": session,
            "index": index,
            "ok": False,
            "error": "empty text or output path",
        })
        return

    async with sem:
        ok, err = await synth_chunk_to_file(text, voice, rate, out_path)

    if ok:
        await send({
            "id": req_id,
            "session": session,
            "index": index,
            "ok": True,
            "out": out_path,
        })
    else:
        await send({
            "id": req_id,
            "session": session,
            "index": index,
            "ok": False,
            "error": err or "synthesis failed",
        })


async def export_mp3(req: dict, send):
    export_id = req.get("export_id")
    chunks = req.get("chunks") or []
    voice = req.get("voice") or VOICE
    rate = req.get("rate") or "+50%"
    bitrate = req.get("bitrate") or "128k"
    out_path = req.get("out")

    if not chunks or not out_path:
        await send({
            "type": "export_done",
            "export_id": export_id,
            "ok": False,
            "error": "文本为空或导出路径无效",
        })
        return

    total = len(chunks)
    tmp_dir = tempfile.mkdtemp(prefix="narrator_export_")
    exp_sem = asyncio.Semaphore(MAX_EXPORT_CONCURRENCY)
    done_count = 0
    progress_lock = asyncio.Lock()

    try:
        async def work(idx: int, text: str):
            nonlocal done_count
            part_file = os.path.join(tmp_dir, f"part_{idx:05d}.mp3")
            async with exp_sem:
                ok, err = await synth_chunk_to_file(text, voice, rate, part_file)
            if not ok:
                raise RuntimeError(f"第 {idx + 1} 段合成失败：{err}")
            async with progress_lock:
                done_count += 1
                await send({
                    "type": "export_progress",
                    "export_id": export_id,
                    "done": done_count,
                    "total": total,
                })
            return part_file

        part_files = await asyncio.gather(*(work(i, c) for i, c in enumerate(chunks)))

        await send({
            "type": "export_merging",
            "export_id": export_id,
        })

        list_file = os.path.join(tmp_dir, "concat.txt")
        with open(list_file, "w", encoding="utf-8") as f:
            for pf in part_files:
                escaped = pf.replace("'", "'\\''")
                f.write(f"file '{escaped}'\n")

        ffmpeg_bin = FFMPEG_PATH if os.path.exists(FFMPEG_PATH) else (shutil.which("ffmpeg") or "ffmpeg")
        tmp_out = out_path + ".narrator_tmp.mp3"

        cmd = [
            ffmpeg_bin,
            "-y",
            "-f", "concat",
            "-safe", "0",
            "-i", list_file,
            "-c:a", "libmp3lame",
            "-b:a", bitrate,
            "-ar", "44100",
            "-ac", "1",
            tmp_out,
        ]

        proc = await asyncio.create_subprocess_exec(
            *cmd,
            stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.PIPE,
        )
        _, stderr_bytes = await proc.communicate()
        if proc.returncode != 0:
            err_msg = stderr_bytes.decode("utf-8", errors="ignore").strip().splitlines()
            tail = err_msg[-1] if err_msg else "ffmpeg 编码失败"
            raise RuntimeError(tail)

        os.replace(tmp_out, out_path)
        await send({
            "type": "export_done",
            "export_id": export_id,
            "ok": True,
            "out": out_path,
        })
    except asyncio.CancelledError:
        await send({
            "type": "export_done",
            "export_id": export_id,
            "ok": False,
            "cancelled": True,
            "error": "已取消导出",
        })
        raise
    except Exception as exc:
        await send({
            "type": "export_done",
            "export_id": export_id,
            "ok": False,
            "error": str(exc),
        })
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)
        tmp_out_path = (out_path or "") + ".narrator_tmp.mp3"
        if os.path.exists(tmp_out_path):
            try:
                os.remove(tmp_out_path)
            except OSError:
                pass


async def main():
    sem = asyncio.Semaphore(MAX_PLAYBACK_CONCURRENCY)
    write_lock = asyncio.Lock()
    loop = asyncio.get_running_loop()
    playback_tasks: dict[int, set[asyncio.Task]] = {}
    active_export_task: asyncio.Task | None = None
    latest_session = 0

    async def send(payload: dict):
        line = json.dumps(payload, ensure_ascii=False) + "\n"
        async with write_lock:
            sys.stdout.write(line)
            sys.stdout.flush()

    def cancel_old_playback(keep_session: int | None = None):
        for sess_id in list(playback_tasks.keys()):
            if keep_session is not None and sess_id == keep_session:
                continue
            for t in list(playback_tasks.pop(sess_id, set())):
                if not t.done():
                    t.cancel()

    sys.stdout.write(json.dumps({"ready": True}) + "\n")
    sys.stdout.flush()

    reader = asyncio.StreamReader()
    protocol = asyncio.StreamReaderProtocol(reader)
    await loop.connect_read_pipe(lambda: protocol, sys.stdin)

    while True:
        raw = await reader.readline()
        if not raw:
            break
        line = raw.decode("utf-8", errors="ignore").strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            continue

        cmd = req.get("cmd")
        if cmd == "quit":
            break
        elif cmd == "cancel_playback":
            cancel_old_playback(keep_session=None)
        elif cmd == "cancel_export":
            if active_export_task and not active_export_task.done():
                active_export_task.cancel()
        elif cmd == "export":
            if active_export_task and not active_export_task.done():
                active_export_task.cancel()
            active_export_task = asyncio.create_task(export_mp3(req, send))
        else:
            sess_id = int(req.get("session") or 0)
            if sess_id < latest_session:
                continue
            if sess_id > latest_session:
                latest_session = sess_id
                cancel_old_playback(keep_session=sess_id)

            async def run_synth(r=req):
                try:
                    await synthesize_one(r, sem, send)
                except asyncio.CancelledError:
                    pass

            task = asyncio.create_task(run_synth())
            playback_tasks.setdefault(sess_id, set()).add(task)

            def _cleanup(t, sid=sess_id):
                s = playback_tasks.get(sid)
                if s:
                    s.discard(t)
                    if not s:
                        playback_tasks.pop(sid, None)

            task.add_done_callback(_cleanup)

    cancel_old_playback(keep_session=None)
    if active_export_task and not active_export_task.done():
        active_export_task.cancel()
        await asyncio.gather(active_export_task, return_exceptions=True)


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
    except Exception:
        traceback.print_exc(file=sys.stderr)
        sys.exit(1)
