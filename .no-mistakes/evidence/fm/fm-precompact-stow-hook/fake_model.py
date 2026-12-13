#!/usr/bin/env python3
"""Disposable OpenAI-compatible streaming model for driving a real Pi session.

The human prompt carries `PLAN: <step> <step> ...`. The step index is the number
of assistant messages after that prompt. Steps:
  T<usage>  respond with a bash tool call, reporting <usage> prompt tokens
  X<usage>  respond with plain text
  C<usage>  if the request carries the extension's checkpoint request, respond
            with a checkpoint whose first line is FM-PRECOMPACT-CHECKPOINT;
            otherwise respond NO-CHECKPOINT-REQUEST-SEEN
  O         respond with a context-overflow error (HTTP 400)
Compaction summarization requests get a short summary at small usage.
Every request is logged as one JSON line to LOG.
"""
import json, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = sys.argv[2]
FILLER = " ".join(["filler"] * 120)
overflowed = set()


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(p.get("text", "") for p in content if isinstance(p, dict))
    return ""


def log(entry):
    entry["at"] = time.strftime("%H:%M:%S")
    with open(LOG, "a") as fh:
        fh.write(json.dumps(entry) + "\n")


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def sse(self, chunks):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for c in chunks:
            self.wfile.write(b"data: " + json.dumps(c).encode() + b"\n\n")
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()

    def reply(self, text=None, tool=None, usage=1000):
        base = {"id": "fake", "object": "chat.completion.chunk", "created": int(time.time()), "model": "fake-1m"}
        chunks = []
        if text is not None:
            chunks.append({**base, "choices": [{"index": 0, "delta": {"role": "assistant", "content": text}, "finish_reason": None}]})
            chunks.append({**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]})
        else:
            chunks.append({**base, "choices": [{"index": 0, "delta": {"role": "assistant", "content": "Working. " + FILLER}, "finish_reason": None}]})
            chunks.append({**base, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": f"call_{time.time_ns()}", "type": "function", "function": {"name": "bash", "arguments": json.dumps({"command": tool})}}]}, "finish_reason": None}]})
            chunks.append({**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]})
        chunks.append({**base, "choices": [], "usage": {"prompt_tokens": usage, "completion_tokens": 10, "total_tokens": usage + 10}})
        self.sse(chunks)

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"data": [{"id": "fake-1m", "object": "model"}]}).encode())

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        msgs = body.get("messages", [])
        system = "\n".join(text_of(m.get("content")) for m in msgs if m.get("role") in ("system", "developer"))
        if "context summarization assistant" in system:
            prompt = text_of(msgs[-1].get("content")) if msgs else ""
            focus = prompt.split("Additional focus:", 1)[1].strip() if "Additional focus:" in prompt else None
            log({"kind": "summarize", "additional_focus": focus,
                 "checkpoint_marker_in_summarized_history": "FM-PRECOMPACT-CHECKPOINT" in prompt})
            return self.reply(text="## Goal\nFake summary of the earlier conversation.", usage=5000)
        plan_idx = None
        for i in range(len(msgs) - 1, -1, -1):
            if msgs[i].get("role") == "user" and "PLAN:" in text_of(msgs[i].get("content")):
                plan_idx = i
                break
        tail = msgs[plan_idx + 1:] if plan_idx is not None else msgs
        user_tail = [text_of(m.get("content")) for m in tail if m.get("role") == "user"]
        ext_msgs = [t for t in user_tail if "pre-compaction checkpoint" in t]
        if plan_idx is None:
            log({"kind": "chat", "plan": None, "messages": len(msgs), "extension_messages_in_tail": ext_msgs})
            return self.reply(text="No plan in context; idle.", usage=20000)
        steps = text_of(msgs[plan_idx].get("content")).split("PLAN:", 1)[1].split()
        step_no = sum(1 for m in tail if m.get("role") == "assistant")
        step = steps[step_no] if step_no < len(steps) else "X20000"
        entry = {"kind": "chat", "plan": " ".join(steps), "step_no": step_no, "step": step,
                 "messages": len(msgs), "extension_messages_in_tail": ext_msgs}
        if step == "O":
            key = (" ".join(steps), step_no)
            if key not in overflowed:
                overflowed.add(key)
                entry["response"] = "overflow-error"
                log(entry)
                self.send_response(400)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps({"error": {"message": "This model's maximum context length is 1000000 tokens. However, your messages resulted in 1200000 tokens. Please reduce the length of the messages.", "type": "invalid_request_error", "code": "context_length_exceeded"}}).encode())
                return
            step = "X30000"
        kind, usage = step[0], int(step[1:])
        entry["usage_reported"] = usage
        if kind == "T":
            entry["response"] = "tool-call"
            log(entry)
            return self.reply(tool=f"echo step-{step_no}", usage=usage)
        if kind == "C":
            if ext_msgs:
                entry["response"] = "checkpoint"
                log(entry)
                return self.reply(text="FM-PRECOMPACT-CHECKPOINT\n- brief path: n/a\n- inbox path: n/a\n- delivery mode: n/a\n- current step: lab fixture\n- no-mistakes run id and gate: n/a\n- respond sent: n/a\n- PR URL: n/a\n- pending acknowledgement command: n/a\n- open decisions: none\n- memory budget report: not run in fixture", usage=usage)
            entry["response"] = "no-checkpoint-request-seen"
            log(entry)
            return self.reply(text="NO-CHECKPOINT-REQUEST-SEEN", usage=usage)
        entry["response"] = "text"
        log(entry)
        return self.reply(text=f"Done step {step_no}. " + FILLER, usage=usage)


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
