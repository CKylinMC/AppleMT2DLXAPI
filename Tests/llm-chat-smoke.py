"""Exercise a running local server with the official Python OpenAI SDK (text only)."""
import argparse
import os

from openai import OpenAI, DefaultHttpxClient

parser = argparse.ArgumentParser()
parser.add_argument("base_url", help="Example: http://127.0.0.1:10825/v1")
parser.add_argument("--model", help="Installed repository ID; defaults to the first translation model")
args = parser.parse_args()

with OpenAI(base_url=args.base_url, api_key=os.getenv("APPLEMT_CHAT_KEY", "local"),
            http_client=DefaultHttpxClient(trust_env=False), max_retries=0, timeout=65) as client:
    ids = [item.id for item in client.models.list()]
    print("Available:", ids)
    model = args.model or next(key.removesuffix(":translate") for key in ids if key.endswith(":translate"))
    for translate in (False, True):
        request = dict(
            model=model + (":translate" if translate else ""),
            messages=[{"role": "user", "content": (
                "Coding agents are becoming runtimes.\nAn Agent coordinates multiple agents."
                if translate else "Translate the following text into Chinese. Output only the translation:\n\n"
                "The team decided to try something simple. They gave each task a new workspace.")}],
            temperature=0,
            max_completion_tokens=128,
            extra_body={"target_lang": "ZH"} if translate else {},
        )
        reply = client.chat.completions.create(**request)
        text = reply.choices[0].message.content
        print(reply.model, text, reply.usage)
        assert reply.model == request["model"] and text and reply.usage.total_tokens > 0
        pieces = []
        usage = finish = None
        with client.chat.completions.create(**request, stream=True, stream_options={"include_usage": True}) as stream:
            for chunk in stream:
                if chunk.choices:
                    choice = chunk.choices[0]
                    if choice.delta.content:
                        pieces.append(choice.delta.content)
                    finish = choice.finish_reason or finish
                if chunk.usage:
                    usage = chunk.usage
        assert finish == "stop" and usage and usage.total_tokens > 0
        assert len(pieces) > 1 and "".join(pieces) == text, pieces
        print(len(pieces), "content deltas; exact match")
