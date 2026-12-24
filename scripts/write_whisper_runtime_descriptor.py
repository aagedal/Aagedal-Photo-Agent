#!/usr/bin/env python3
"""Bind the app resource seal to the exact FFmpeg (and optional Silero VAD) bytes after nested code signing."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import sys


def digest_file(path: Path, label: str) -> tuple[str, int]:
    digest = hashlib.sha256()
    count = 0
    with path.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(chunk)
            count += len(chunk)
    if count <= 0:
        raise ValueError(f'{label} is empty')
    return digest.hexdigest(), count


def build_descriptor(executable: Path, vad_model: Path | None) -> dict:
    exec_sha, exec_count = digest_file(executable, 'Bundled FFmpeg')
    value: dict = {
        'schemaVersion': 1,
        'executableSHA256': exec_sha,
        'executableByteCount': exec_count,
        'producerContract': 'photo-agent-whisper-json-v1',
    }
    if vad_model is not None:
        vad_sha, vad_count = digest_file(vad_model, 'Bundled Silero VAD model')
        value['vadModelFilename'] = vad_model.name
        value['vadModelSHA256'] = vad_sha
        value['vadModelByteCount'] = vad_count
    return value


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable', type=Path)
    parser.add_argument('destination', type=Path)
    parser.add_argument('--vad-model', type=Path, default=None)
    parser.add_argument('--verify', action='store_true',
                        help='Verify destination matches executable (and optional --vad-model) instead of writing')
    args = parser.parse_args()

    expected = build_descriptor(args.executable, args.vad_model)
    if args.verify:
        if not args.destination.is_file():
            print(f'error: missing descriptor: {args.destination}', file=sys.stderr)
            return 1
        try:
            actual = json.loads(args.destination.read_text(encoding='utf-8'))
        except (OSError, json.JSONDecodeError) as error:
            print(f'error: unreadable descriptor {args.destination}: {error}', file=sys.stderr)
            return 1
        if actual != expected:
            print(f'error: {args.destination} does not match {args.executable}', file=sys.stderr)
            return 1
        return 0

    data = (json.dumps(expected, sort_keys=True, indent=2) + '\n').encode()
    if args.destination.exists() and args.destination.read_bytes() == data:
        return 0
    temporary = args.destination.with_suffix('.tmp')
    temporary.write_bytes(data)
    os.replace(temporary, args.destination)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
