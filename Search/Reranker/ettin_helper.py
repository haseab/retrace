"""Local Ettin 68M helper: bounded JSON lines on stdin/stdout, no HTTP listener."""
import argparse, base64, contextlib, ctypes, hashlib, json, math, os, struct, sys
from pathlib import Path

# Keep inference from writing bytecode into the signed application bundle.
sys.dont_write_bytecode = True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--model', required=True)
    args = parser.parse_args()
    os.environ.update(HF_HUB_OFFLINE='1', TRANSFORMERS_OFFLINE='1',
                      HF_HUB_DISABLE_TELEMETRY='1', PYTORCH_ENABLE_MPS_FALLBACK='0')
    print('Reranker: verifying assets', file=sys.stderr, flush=True)
    model_path = Path(args.model)
    identity = json.loads(Path(__file__).with_name('identity.json').read_text())
    for name, expected in identity['files'].items():
        with (model_path / name).open('rb') as stream:
            digest = hashlib.file_digest(stream, 'sha256').hexdigest()
        if digest != expected:
            raise ValueError('Reranker asset checksum mismatch')
    print('Reranker: importing runtime', file=sys.stderr, flush=True)
    # Library diagnostics may never corrupt the JSON protocol on stdout.
    with contextlib.redirect_stdout(sys.stderr):
        import torch
        print('Reranker: PyTorch imported', file=sys.stderr, flush=True)
        from sentence_transformers import CrossEncoder
        torch.set_num_threads(2)
        if not torch.backends.mps.is_available():
            raise RuntimeError('Metal required; CPU fallback disabled')
        print('Reranker: loading model on Metal', file=sys.stderr, flush=True)
        model = CrossEncoder(str(model_path), device='mps', max_length=1024,
                             model_kwargs={'dtype': torch.float32, 'attn_implementation': 'eager'},
                             trust_remote_code=False, local_files_only=True)
    # Compile/initialize the Metal path before advertising readiness, so the
    # first real query does not spend its request budget on runtime warmup.
    with contextlib.redirect_stdout(sys.stderr), torch.inference_mode():
        model.predict([('warm up', 'local relevance warm up')], batch_size=1,
                      show_progress_bar=False,
                      processing_kwargs={'text': {'padding': 'max_length', 'max_length': 1024, 'truncation': True}})
        torch.mps.synchronize()
    print(json.dumps({'ready': True}), flush=True)
    while True:
        line = sys.stdin.buffer.readline(512 * 1024 + 1)
        if not line:
            break
        if len(line) > 512 * 1024:
            raise ValueError('Oversized request')
        request = json.loads(line)
        if request.get('op') == 'quit':
            break
        try:
            query, documents = request['query'], request['documents']
            if request.get('op') != 'rerank' or not isinstance(query, str) or not query.strip():
                raise ValueError('Invalid query')
            if not isinstance(documents, list) or not 1 <= len(documents) <= 20:
                raise ValueError('Invalid candidate count')
            if not all(isinstance(d, str) and len(d) <= 6000 for d in documents):
                raise ValueError('Invalid documents')
            with contextlib.redirect_stdout(sys.stderr), torch.inference_mode():
                values = model.predict([(query[:6000], d) for d in documents], batch_size=1,
                                       show_progress_bar=False, convert_to_numpy=True,
                                       processing_kwargs={'text': {'padding': 'max_length',
                                                          'max_length': 1024, 'truncation': True}})
                torch.mps.synchronize()
            values = values.reshape(-1).tolist()
            lib = ctypes.CDLL('/usr/lib/libproc.dylib')
            buffer = ctypes.create_string_buffer(1024)
            if lib.proc_pid_rusage(os.getpid(), 0, buffer):
                raise RuntimeError('Cannot measure memory')
            physical = struct.unpack_from('8Q', buffer.raw, 16)[7]
            if max(physical, torch.mps.driver_allocated_memory()) > 5 * 1024 ** 3:
                raise RuntimeError('Reranker memory limit exceeded')
            if len(values) != len(documents) or not all(math.isfinite(v) for v in values):
                raise ValueError('Invalid scores')
            encoded = base64.b64encode(struct.pack('<' + 'f' * len(values), *values)).decode()
            print(json.dumps({'id': request['id'], 'ok': True, 'dim': 1, 'vectors': encoded}), flush=True)
        except Exception:
            print(json.dumps({'id': request.get('id'), 'ok': False, 'error': 'Local reranking failed'}), flush=True)
            break


if __name__ == '__main__':
    import multiprocessing
    multiprocessing.freeze_support()
    main()
