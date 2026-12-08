#!/usr/bin/env python3
"""Reject model weights in a release app while allowing the inference runtime."""
import argparse
from pathlib import Path


def bundled_models(root):
    if not root.is_dir():
        raise FileNotFoundError('App bundle does not exist')
    return sorted(path for path in root.rglob('*') if path.is_file() and (
        path.suffix.lower() in {'.gguf', '.safetensors', '.onnx', '.pt', '.pth', '.mlmodel', '.mlpackage'}
        or (path.name.startswith('ggml-') and path.suffix.lower() == '.bin')
        or any(part.lower().endswith(('.mlmodelc', '.mlpackage')) for part in path.parts)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('bundle', type=Path)
    args = parser.parse_args()
    try:
        weights = bundled_models(args.bundle)
    except OSError as error:
        parser.exit(1, str(error) + '\n')
    if weights:
        parser.exit(1, 'Model weights must be downloaded separately:\n' +
                    '\n'.join(str(path.relative_to(args.bundle)) for path in weights) + '\n')
    print('No bundled model weights found.')


if __name__ == '__main__':
    main()
