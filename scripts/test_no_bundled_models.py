"""Exercise the release guard against real bundle-like directories."""
import importlib.util
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('guard', Path(__file__).with_name('check_no_bundled_models.py'))
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


class ModelBundleGuardTests(unittest.TestCase):
    def test_runtime_and_identity_are_allowed_but_nested_weights_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            runtime = root / 'Contents/Frameworks/Search.framework/Resources/Reranker/Runtime'
            runtime.mkdir(parents=True)
            for name in ['RetraceRerankerHelper', 'libtorch.dylib', 'identity.json']:
                (runtime / name).write_bytes(b'runtime')
            self.assertEqual(guard.bundled_models(root), [])
            weights = runtime / '_internal/model'
            weights.mkdir(parents=True)
            for name in ['model.safetensors', 'embedding.gguf', 'ggml-small.bin']:
                (weights / name).write_bytes(b'weights')
            compiled = weights / 'Vision.mlmodelc'
            compiled.mkdir()
            (compiled / 'weights.dat').write_bytes(b'compiled weights')
            self.assertEqual({p.name for p in guard.bundled_models(root)},
                             {'model.safetensors', 'embedding.gguf', 'ggml-small.bin', 'weights.dat'})

    def test_missing_bundle_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(FileNotFoundError):
                guard.bundled_models(Path(directory) / 'missing.app')


if __name__ == '__main__':
    unittest.main()
