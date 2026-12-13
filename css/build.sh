#!/bin/bash
# 重新產生收銀頁的樣式檔 css/app.css（掃 index.html 用到的樣式）。
set -e
cd "$(dirname "$0")"
npx -y tailwindcss@3.4.19 -c tailwind.config.js -i input.css -o app.css --minify
