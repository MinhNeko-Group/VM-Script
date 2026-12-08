#!/usr/bin/env bash
set -euo pipefail

AFK_URL="https://console.altare.gg/billing/rewards/afk"
DAILY_URL="https://console.altare.gg/billing/rewards/daily"
TERMS_URL="https://altare.gg/en/terms"

cat <<'NOTICE'
Altare rewards — mở trang thủ công

Lưu ý: Điều khoản Altare cấm dùng script, bot hoặc tự động hóa để nhận AFK bolts,
daily rewards hoặc referrals; điều khoản cũng cấm dùng tài khoản phụ để nhận thưởng.
Script này chỉ mở trang chính thức để bạn tự thao tác. Nó không đăng nhập, không hỏi
hoặc lưu mật khẩu, không gọi API và không tự nhận thưởng.

MinhNeko-Group không chịu trách nhiệm về mất mát phát sinh từ việc bạn tự sử dụng
Altare. Vui lòng chỉ đăng nhập trực tiếp tại console.altare.gg.
NOTICE

printf '\nĐiều khoản: %s\n\n' "$TERMS_URL"
printf 'Đang mở các trang rewards chính thức...\n'

open_url() {
    local url="$1"
    if command -v xdg-open >/dev/null 2>&1; then
        xdg-open "$url" >/dev/null 2>&1 &
    elif command -v open >/dev/null 2>&1; then
        open "$url" >/dev/null 2>&1 &
    else
        printf '%s\n' "$url"
    fi
}

open_url "$AFK_URL"
open_url "$DAILY_URL"
