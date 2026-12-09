#!/usr/bin/env python3
"""Compare the packaged local worker with MLX-LM on the same model directory."""

import argparse
import json
import resource
import subprocess
from time import perf_counter


def translation_prompt(text: str, notes: str = "") -> str:
    instruction = "将以下文本翻译为简体中文，注意只需要输出翻译后的结果，不要额外解释："
    return f"{notes}{instruction}\n\n{text}"


def payload(prompt: str, max_tokens: int = 1024) -> dict:
    return dict(prompt=prompt, maxTokens=max_tokens, greedy=True)


LONG = (
    "A technical artist opened the Unity project and inspected the character rig. The character had a fixed "
    "root transform, three animation layers, and a mesh driven by blend shapes. To make the prop follow the "
    "character's hand without changing the scene hierarchy, she added a Parent Constraint to the prop, moved "
    "the source to the wrist transform, and enabled the constraint. She then previewed the resulting animation "
    "at half speed. After checking the prop's position throughout the motion, she lowered the weight at the "
    "end of the clip so that the character could let go of it. The saved scene was checked independently by "
    "a second artist. They noticed that the animation looked correct in the editor but slipped slightly during "
    "the transition to the idle pose. Instead of moving the entire character or changing the global scale, the "
    "artists adjusted just the wrist offset and saved a separate test scene. When the engineers reviewed the "
    "change the following morning, they confirmed that the original scene was untouched and that the prop "
    "now remained in the expected position for the whole sequence."
)
FIXTURES = [
    ("short", payload(translation_prompt("Good morning."), 32)),
    ("long", payload(translation_prompt(LONG))),
    ("ja-term", payload(translation_prompt(
        "Unityのアバターの表情を編集するときは、BlendShapeの値を調整してください。",
        "只翻译末尾的待译正文，不翻译背景与说明。 优先遵守指定的目标语种和格式。\n\n"
        "参考下面的翻译：\nBlendShape 翻译成 混合形状\n\n"
    ))),
    ("unity-context", payload(translation_prompt(
        "Check the parent constraint before moving the child.",
        "只翻译末尾的待译正文，不翻译背景与说明。 优先遵守指定的目标语种和格式。\n\n"
        "本段要求：\n这里讲的是 Unity Parent Constraint 约束组件。\n\n"
    ))),
    ("family-context", payload(translation_prompt(
        "Check the parent constraint before moving the child.",
        "只翻译末尾的待译正文，不翻译背景与说明。 优先遵守指定的目标语种和格式。\n\n"
        "〖背景信息〗\n这里讲的是寄养家庭的幼儿照护安排；家长的请求限制了迁移。\n\n"
    ))),
    ("mixed-format", payload(translation_prompt(
        "Show ⟦0⟧ for ⟦1⟧ after editing the BlendShape.",
        "只翻译末尾的待译正文，不翻译背景与说明。 原样保留每个 ⟦数字⟧ 标记，各出现一次；保持标记对应的格式和参数。"
        " 优先遵守指定的目标语种和格式。\n\n参考下面的翻译：\nBlendShape 翻译成 混合形状\n\n"
    ))),
]


def native(worker: str, model: str) -> None:
    with subprocess.Popen([worker, model, "--token-ids"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as process:
        for name, request in FIXTURES:
            started = perf_counter()
            process.stdin.write(json.dumps(request, ensure_ascii=False) + "\n")
            process.stdin.flush()
            result = json.loads(process.stdout.readline())
            result["seconds"] = perf_counter() - started
            assert result["stop"] == "end", (name, result)
            print(json.dumps(dict(name=name, **result), ensure_ascii=False), flush=True)
        process.stdin.close()
        assert process.wait() == 0
    print(json.dumps(dict(peakRSSBytes=resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)))


def reference(model: str) -> None:
    # 用固定版本的 Python MLX-LM 对照；它只用于开发验收。
    from mlx_lm import load, stream_generate
    from mlx_lm.sample_utils import make_logits_processors, make_sampler

    started = perf_counter()
    lm, tokenizer = load(model)
    for name, request in FIXTURES:
        ids = tokenizer.apply_chat_template(
            [{"role": "user", "content": request["prompt"]}], add_generation_prompt=True)
        generated = list(stream_generate(
            lm, tokenizer, prompt=ids, max_tokens=request["maxTokens"],
            sampler=make_sampler(temp=0 if request["greedy"] else 0.7, top_p=0.6, top_k=20),
            logits_processors=make_logits_processors(repetition_penalty=None if request["greedy"] else 1.05)))
        last = generated[-1]
        print(json.dumps(dict(
            name=name, text="".join(g.text for g in generated), promptTokens=ids,
            seconds=perf_counter() - started, stop=last.finish_reason,
            tokensPerSecond=last.generation_tps * (last.generation_tokens - 1) / last.generation_tokens,
            outputTokens=last.generation_tokens - 1,
        ), ensure_ascii=False), flush=True)
        started = perf_counter()
    print(json.dumps(dict(peakRSSBytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("model")
    parser.add_argument("--worker", help="Use the native helper. Omit for the Python reference.")
    parser.add_argument("--sample-long", action="store_true", help="Benchmark the retry sampler on long text.")
    args = parser.parse_args()
    if args.sample_long:
        next(request for name, request in FIXTURES if name == "long")["greedy"] = False
    if args.worker:
        native(args.worker, args.model)
    else:
        reference(args.model)
