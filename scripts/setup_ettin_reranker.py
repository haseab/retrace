#!/usr/bin/env python3
"""Prepare the optional pinned local reranker. Never reads a recording database.

Use Python 3.11+. Existing verified experiment assets can be registered without
installing/downloading anything: --python <venv-python> --model-directory <model>
--configure. Otherwise this prepares a dedicated runtime and downloads public
weights before --configure registers it. Restart Retrace after initial setup.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--runtime-root', type=Path, default=Path.home() / 'Library/Application Support/Retrace/reranker')
    parser.add_argument('--python', type=Path)
    parser.add_argument('--model-directory', type=Path)
    parser.add_argument('--configure', action='store_true')
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    identity = json.loads((root / 'Search/Reranker/identity.json').read_text())
    python = args.python
    model = args.model_directory
    if python is None:
        if sys.version_info < (3, 11):
            raise SystemExit('Use Python 3.11 or newer, or supply an existing --python runtime')
        args.runtime_root.mkdir(parents=True, exist_ok=True)
        runtime = args.runtime_root / 'venv'
        subprocess.run([sys.executable, '-m', 'venv', str(runtime)], check=True)
        python = runtime / 'bin/python'
        subprocess.run([str(python), '-m', 'pip', 'install', 'torch==2.7.1',
                        'sentence-transformers==6.3.0', 'transformers==5.24.1'], check=True)
    python = python.absolute()
    if model is None:
        model = args.runtime_root / 'model'
        code = ('from huggingface_hub import snapshot_download;import sys;'
                'snapshot_download(repo_id=sys.argv[1],revision=sys.argv[2],local_dir=sys.argv[3],'
                'allow_patterns=sys.argv[4:])')
        subprocess.run([str(python), '-c', code, identity['repo'], identity['revision'],
                        str(model), *identity['files']], check=True)
    model = model.resolve()
    for name, expected in identity['files'].items():
        if hashlib.sha256((model / name).read_bytes()).hexdigest() != expected:
            raise SystemExit('Reranker asset checksum mismatch: ' + name)
    subprocess.run([str(python), '-c',
                    'import sys,torch;from sentence_transformers import CrossEncoder;'
                    'assert sys.version_info >= (3,11), "Python 3.11 or newer is required";'
                    'assert torch.backends.mps.is_available(), "Metal is required"'], check=True)
    if args.configure:
        for key, value in [('semanticRerankPythonPath', str(python)), ('semanticRerankModelPath', str(model))]:
            subprocess.run(['defaults', 'write', 'io.retrace.app', key, '-string', value], check=True)
        subprocess.run(['defaults', 'write', 'io.retrace.app', 'semanticRerankEnabled', '-bool', 'true'], check=True)
        print('Verified and configured. Restart the updated Retrace build to use local reranking.')
    else:
        print('Runtime and model verified. Re-run with --configure to register them with Retrace.')


if __name__ == '__main__':
    main()
