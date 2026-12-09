#!/usr/bin/env python3
"""固定リリースの speech.cpp を検証し、アプリ内に実行ファイルを配置する。"""

from hashlib import sha256
from pathlib import Path
import os
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile

VERSION = '0.15.0'
ASSET = f'speech-{VERSION}-macos-arm64-metal.zip'
URL = f'https://github.com/nyosegawa/speech.cpp/releases/download/v{VERSION}/{ASSET}'
ARCHIVE_SHA256 = '7eb4dac85ca2e6994547f3436b425f968c96555e907ca33ce1675d232ce2c14f'


def verified_archive(cache: Path) -> Path:
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / ASSET
    if archive.is_file() and sha256(archive.read_bytes()).hexdigest() == ARCHIVE_SHA256:
        return archive

    with TemporaryDirectory(dir=cache) as staging:
        download = Path(staging) / ASSET
        subprocess.run(['curl', '--fail', '--silent', '--show-error', '--location',
                        '--retry', '2', '--max-time', '120', '--output', str(download), URL], check=True)
        if sha256(download.read_bytes()).hexdigest() != ARCHIVE_SHA256:
            raise RuntimeError('speech.cppのリリースのSHA-256が一致しません。')
        download.replace(archive)
    return archive


def bundle(executable: Path) -> None:
    root = Path(__file__).resolve().parent.parent
    archive = verified_archive(root / 'build' / 'speech-cpp' / f'v{VERSION}')
    executable.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(archive) as release, TemporaryDirectory(dir=executable.parent) as staging:
        helper = Path(staging) / 'speech'
        helper.write_bytes(release.read('speech'))
        os.chmod(helper, 0o755)
        helper.replace(executable)


if __name__ == '__main__':
    bundle(Path(sys.argv[1]))
