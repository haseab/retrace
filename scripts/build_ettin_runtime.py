#!/usr/bin/env python3
"""Freeze the pinned Ettin inference environment into a relocatable macOS helper.

Run with the verified runtime prepared by setup_ettin_reranker.py. Build tools are
installed into an isolated directory, never into that inference environment.
Generated runtime binaries are ignored and copied as a Search bundle resource.
Release signing must sign every nested Mach-O binary before the enclosing app.
"""
import argparse, json, os, subprocess, sys
from pathlib import Path

def runtime_metadata(python, destination, tools):
    """Keep dependency attribution and the actual bundled binaries' OS floor with the runtime."""
    import shutil
    inventory_code = """
import importlib.metadata as metadata,json,pathlib
result=[]
for distribution in metadata.distributions():
 files=[]
 for file in distribution.files or []:
  name=str(file)
  if '.dist-info/' in name and any(part.upper().startswith(('LICENSE','COPYING','NOTICE')) for part in pathlib.PurePosixPath(name).parts):
   path=distribution.locate_file(file)
   if path.is_file(): files.append(str(path))
 result.append(dict(name=distribution.metadata['Name'],version=distribution.version,files=files))
import sys
license=pathlib.Path(sys.base_prefix)/('lib/python'+str(sys.version_info.major)+'.'+str(sys.version_info.minor))/'LICENSE.txt'
result.append(dict(name='CPython',version=sys.version.split()[0],files=[str(license)] if license.is_file() else []))
print(json.dumps(result))
"""
    inventory = json.loads(subprocess.check_output([str(python), '-c', inventory_code], text=True, env={**os.environ, 'PYTHONPATH': str(tools)}))
    licenses = destination/'dependency-licenses'
    licenses.mkdir(exist_ok=True)
    for item in inventory:
        target = licenses/item['name']
        target.mkdir(exist_ok=True)
        for number, name in enumerate(item['files']):
            shutil.copyfile(name, target/(str(number)+'-'+Path(name).name))
    sys.path.insert(0, str(tools))
    from macholib.MachO import MachO
    minimum = (11, 0, 0)
    outside = []
    for path in destination.rglob('*'):
        if path.is_symlink():
            if not path.resolve().is_relative_to(destination.resolve()): outside.append(path)
            continue
        if not path.is_file(): continue
        try:
            with path.open('rb') as stream: magic = stream.read(4)
            if magic not in [b'\xcf\xfa\xed\xfe',b'\xfe\xed\xfa\xcf',b'\xca\xfe\xba\xbe',b'\xbe\xba\xfe\xca']: continue
            for header in MachO(str(path)).headers:
                if header.header.cputype != 0x100000c: continue
                for command, data, payload in header.commands:
                    value = data.minos if command.cmd == 0x32 else data.version if command.cmd == 0x24 else None
                    if value is not None: minimum=max(minimum,(value>>16,(value>>8)&255,value&255))
        except (OSError, ValueError): raise RuntimeError('Cannot inspect generated runtime binary')
    if outside: raise RuntimeError('Generated runtime contains nonportable symlinks')
    info = dict(minimum_macos=list(minimum), dependencies=[dict(name=i['name'],version=i['version']) for i in inventory])
    (destination/'runtime-info.json').write_text(json.dumps(info,indent=2)+'\n')

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--python', type=Path, required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    work = root / 'Vendors/ettin-build'
    work.mkdir(parents=True, exist_ok=True)
    tools = work / 'tools'
    probe = subprocess.run([str(args.python), '-c', 'import pip'], capture_output=True)
    if probe.returncode == 0:
        install = [str(args.python), '-m', 'pip', 'install', '--target', str(tools), 'pyinstaller==6.17.0', 'pyinstaller-hooks-contrib==2026.10']
    else:
        import shutil
        uv = shutil.which('uv')
        if uv is None:
            raise SystemExit('This runtime has no pip. Install uv or use a verified runtime with pip.')
        install = [uv, 'pip', 'install', '--python', str(args.python), '--target', str(tools), 'pyinstaller==6.17.0', 'pyinstaller-hooks-contrib==2026.10']
    subprocess.run(install, check=True)
    env = {**os.environ, 'PYTHONPATH': str(tools)}
    subprocess.run([str(args.python), '-m', 'PyInstaller', '--noconfirm', '--onedir',
        '--name', 'RetraceRerankerHelper', '--python-option', 'B', '--distpath', str(work/'dist'), '--workpath', str(work/'build'),
        '--specpath', str(work), '--collect-all', 'sentence_transformers', '--collect-all', 'transformers',
        '--collect-all', 'tokenizers', '--collect-data', 'torch', '--hidden-import', 'torch',
        '--exclude-module', 'tkinter', '--exclude-module', 'matplotlib',
        '--add-data', str(root/'Search/Reranker/identity.json')+':.',
        str(root/'Search/Reranker/ettin_helper.py')], env=env, check=True)
    import shutil
    destination = root/'Search/Reranker/Runtime'
    if destination.exists():
        raise SystemExit('Runtime already exists. Preserve or explicitly remove the previous generated runtime before replacing it.')
    shutil.copytree(work/'dist/RetraceRerankerHelper', destination, symlinks=True,
                    ignore=shutil.ignore_patterns('__pycache__', '*.pyc'))
    # SciPy's array-api compatibility modules use dynamic relative imports that
    # PyInstaller's current hook does not fully enumerate. Include their sources.
    scipy_root = subprocess.check_output([str(args.python), '-c',
        'import scipy,pathlib;print(pathlib.Path(scipy.__file__).parent)'], text=True).strip()
    shutil.copytree(Path(scipy_root)/'_external', destination/'_internal/scipy/_external', dirs_exist_ok=True, ignore=shutil.ignore_patterns('__pycache__', '*.pyc'))
    runtime_metadata(args.python, destination, tools)
    print('Prepared relocatable runtime. Verify actual inference from a different working directory before release.')

if __name__ == '__main__':
    main()
