#!/bin/bash
# Mac で練習・確認するときの起動用（Python 3 が必要）。ダブルクリックで起動できる。
cd "$(dirname "$0")" || exit 1
python3 live_quiz_server.py "$@"
