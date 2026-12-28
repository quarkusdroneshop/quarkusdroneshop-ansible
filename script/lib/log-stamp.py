#!/usr/bin/env python3
"""標準入力をそのまま出力し、時刻を付けた写しをファイルに残す (どの処理に時間がかかったかを調べる)。

使い方: ... | log-stamp.py <時刻付きの写し>
"""
import sys
import time

with open(sys.argv[1], "wb") as out:
    for line in iter(sys.stdin.buffer.readline, b""):
        out.write(time.strftime("%H:%M:%S ").encode() + line)
        out.flush()
        sys.stdout.buffer.write(line)
        sys.stdout.buffer.flush()
