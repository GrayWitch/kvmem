#!/usr/bin/env python3
"""Prepare a verified PolyStrata checkout from a KVMem source ZIP, without touching a running installation."""
import argparse
import configparser
import importlib.util
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--checkout', type=Path,
                        default=ROOT / 'build' / 'polystrata-q4-gfx1100' / 'source')
    args = parser.parse_args()
    dest = args.checkout.resolve()
    spec = importlib.util.spec_from_file_location('prepare_backends', ROOT / 'scripts' / 'prepare-backends.py')
    prepare = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(prepare)
    entry = json.loads((ROOT / 'backends' / 'versions.json').read_text(encoding='utf-8'))['polystrata']
    patches = prepare.patch_series('polystrata', entry)
    if not (dest / '.git').is_dir():
        if dest.exists() and (not dest.is_dir() or any(dest.iterdir())):
            raise RuntimeError(f'Expected an empty checkout directory: {dest}')
        config = configparser.ConfigParser()
        config.read(ROOT / '.gitmodules', encoding='utf-8')
        remote = config['submodule "backends/polystrata"']['url']
        dest.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(['git', '-c', 'core.longpaths=true', '-c', 'core.autocrlf=false', 'clone',
                        '--depth', '1', '--branch', entry['upstream'], '--recurse-submodules',
                        '--shallow-submodules', remote, str(dest)], check=True)
    head = prepare.git(dest, 'rev-parse', 'HEAD').stdout.strip()
    if head != entry['base_commit']:
        raise RuntimeError(f'Wrong PolyStrata base: {head}; expected {entry["base_commit"]}')
    prepare.verify_patch_series(dest, entry, patches)
    actual = prepare.source_tree(dest)
    if actual != entry['patched_tree']:
        # Accept the stock tree or an exact prior layer. Never overwrite local edits.
        known = [prepare.git(dest, 'rev-parse', 'HEAD^{tree}').stdout.strip()] + [p['after_tree'] for p in patches]
        if actual not in known:
            raise RuntimeError(f'Checkout has edits outside the known patch stack: {dest}')
        remaining = patches[known.index(actual):]
        # The temporary index verified every patch. --check also verifies the
        # checkout/index agree before each operation that would change files.
        for patch in remaining:
            filename = str(ROOT / patch['path'])
            prepare.git(dest, 'apply', '--index', '--check', filename)
            prepare.git(dest, 'apply', '--index', '--whitespace=nowarn', filename)
    if prepare.source_tree(dest) != entry['patched_tree']:
        raise RuntimeError('Prepared PolyStrata tree differs from versions.json')
    print(f'{dest}: verified {len(patches)} layers, {entry["patched_tree"]}')


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(f'PolyStrata preparation failed: {getattr(error, "stderr", None) or error}')
