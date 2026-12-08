#!/usr/bin/env python3
"""Exercise real BF16 kernels and compare GPU embeddings with the CPU fallback.

Usage: validate_metal_bf16.py --helper PATH --model PATH
Requires an Apple Silicon Mac and the pinned EmbeddingGemma 2 model.
"""
import argparse
import array
import base64
import json
import math
import os
import subprocess
import tempfile
import time


def run(helper, model, fallback, tensor):
    env = os.environ.copy()
    for key in ('GGML_METAL_BF16_DISABLE', 'GGML_METAL_TENSOR_DISABLE', 'RETRACE_EMBEDDING_DEVICE'):
        env.pop(key, None)
    if fallback:
        env['GGML_METAL_BF16_DISABLE'] = '1'
    if not tensor:
        env['GGML_METAL_TENSOR_DISABLE'] = '1'
    inputs = [('Project planning notes. Review the draft proposal, confirm the delivery date, '
               'and prepare the next design meeting. ' * 12) + str(i) for i in range(16)]
    requests = ''.join(json.dumps(dict(id=i, op='embed', inputs=inputs)) + '\n' for i in range(3))
    requests += '{"id":99,"op":"quit"}\n'
    with tempfile.TemporaryFile(mode='w+') as log:
        started = time.monotonic()
        result = subprocess.run([helper, '--model', model], input=requests, text=True,
                                stdout=subprocess.PIPE, stderr=log, env=env, timeout=180)
        elapsed = time.monotonic() - started
        log.seek(0)
        diagnostics = log.read()
    if result.returncode:
        raise RuntimeError(f'helper exited {result.returncode}: {diagnostics[-2000:]}')
    if 'kernel not found' in diagnostics:
        raise AssertionError('Missing Metal kernel')
    rows = [json.loads(line) for line in result.stdout.splitlines()]
    assert rows[0].get('ready'), rows[0]
    replies = rows[1:4]
    assert len(replies) == 3 and all(r.get('ok') and r.get('count') == 16 for r in replies)
    vectors = array.array('f')
    vectors.frombytes(base64.b64decode(replies[-1]['vectors']))
    assert len(vectors) == 16 * 768
    assert all(math.isfinite(v) for v in vectors)
    return vectors, dict(total_seconds=elapsed, load_seconds=rows[0]['load_seconds'], texts=48)


def cosine_rows(a, b):
    scores = []
    for start in range(0, len(a), 768):
        x, y = a[start:start + 768], b[start:start + 768]
        scores.append(sum(u*v for u, v in zip(x, y)) /
                      math.sqrt(sum(u*u for u in x) * sum(v*v for v in y)))
    return min(scores)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--helper', required=True)
    parser.add_argument('--model', required=True)
    args = parser.parse_args()
    baseline, cpu = run(args.helper, args.model, True, False)
    gpu, non_tensor = run(args.helper, args.model, False, False)
    tensor, default = run(args.helper, args.model, False, True)
    scores = dict(non_tensor=cosine_rows(baseline, gpu), default=cosine_rows(baseline, tensor))
    assert min(scores.values()) > 0.999, scores
    print(json.dumps(dict(fallback=cpu, non_tensor=non_tensor, default=default,
                          minimum_cosine=scores), indent=2))


if __name__ == '__main__':
    main()
