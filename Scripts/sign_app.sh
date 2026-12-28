#!/bin/bash
# Подпись MeshClient.app стабильной идентичностью для подписи кода.
#
# Зачем (план 0.10.0, п. 3.1): ad-hoc подпись ("--sign -") блокирует
# UNUserNotificationCenter на macOS — «Notifications are not allowed for this
# application» (7+ ошибок в diagnostics.log), а TCC-разрешение на Bluetooth
# сбрасывается после каждой пересборки (ad-hoc меняет designated requirement).
# Стабильный self-signed сертификат с extendedKeyUsage=codeSigning даёт
# постоянную идентичность: уведомления и разрешения TCC переживают пересборки.
#
# Использование:
#   Scripts/sign_app.sh [путь к .app]     (по умолчанию build/MeshClient.app)
#
# Переменные окружения:
#   MESHC_SIGN_IDENTITY — имя идентичности (по умолчанию "MeshClient Dev");
#                         пустая строка — сразу ad-hoc подпись (например, CI).
#
# Материалы идентичности (cert.pem/identity.p12) сохраняются в
# build/sign-identity/ — можно проверить отпечаток или доверить сертификат
# вручную (см. сообщение скрипта, если автодоверие не удалось).
set -euo pipefail
cd "$(dirname "$0")/.."

APP="${1:-build/MeshClient.app}"
SIGN_IDENTITY="${MESHC_SIGN_IDENTITY-MeshClient Dev}"
IDENTITY_DIR="build/sign-identity"

# Защита от инъекции в openssl.cnf (P3-хвост ревью 06): имя идентичности
# попадает в distinguished_name конфига openssl req — допускаем только
# безопасные символы (пустая строка — легитимный режим ad-hoc)
if [ -n "$SIGN_IDENTITY" ]; then
    case "$SIGN_IDENTITY" in
        *[!A-Za-z0-9\ ._-]*)
            echo "!! MESHC_SIGN_IDENTITY содержит недопустимые символы — допускаются" >&2
            echo "   буквы, цифры, пробел, точка, дефис, подчёркивание" >&2
            exit 1
            ;;
    esac
fi

if [ ! -d "$APP" ]; then
    echo "Ошибка: бандл $APP не найден — сначала соберите его (Scripts/make_app.sh)" >&2
    exit 1
fi

find_sign_identity() {
    security find-identity -v -p codesigning 2>/dev/null | grep -F "\"$SIGN_IDENTITY\"" | head -1 || true
}

sign_adhoc() {
    echo "    ad-hoc подпись (ВНИМАНИЕ: уведомления UNUserNotificationCenter"
    echo "    с ad-hoc подписью НЕ работают — см. начало скрипта)"
    codesign --force --sign - --timestamp=none "$APP" 2>/dev/null \
        || codesign --force --sign - "$APP"
}

create_sign_identity() {
    echo "==> создание self-signed идентичности '$SIGN_IDENTITY' (RSA-2048, 10 лет)"
    mkdir -p "$IDENTITY_DIR"
    cat > "$IDENTITY_DIR/openssl.cnf" <<CNF
[req]
distinguished_name = req_dn
x509_extensions = v3_code_sign
prompt = no

[req_dn]
CN = $SIGN_IDENTITY

[v3_code_sign]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = codeSigning
CNF

    # Ошибки openssl видимы (ревью P2.2): раньше stderr заглушался, и set -e
    # ронял make_app.sh без сообщения. Логи шагов — build/sign-identity/*.log.
    local OSSL_LOG="$IDENTITY_DIR/openssl.log"
    if ! openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -config "$IDENTITY_DIR/openssl.cnf" \
        -keyout "$IDENTITY_DIR/key.pem" -out "$IDENTITY_DIR/cert.pem" \
        >"$OSSL_LOG" 2>&1; then
        echo "Ошибка: openssl req не удался (лог: $OSSL_LOG):" >&2
        tail -n 5 "$OSSL_LOG" >&2
        return 1
    fi

    # macOS `security import` принимает p12, созданный OpenSSL 3, только
    # с флагом -legacy (старые алгоритмы упаковки); LibreSSL флаг не знает —
    # пробуем оба варианта. Пустой пароль p12 macOS не переваривает
    # («MAC verification failed»). Пароль генерируется СЛУЧАЙНЫМ и хранится
    # рядом с ключом (600; ревью P1.10: фиксированный публичный пароль в
    # репозитории позволил бы извлечь ключ из утёкшего p12).
    local P12PASS
    if ! P12PASS="$(openssl rand -hex 16 2>>"$OSSL_LOG")"; then
        echo "Ошибка: openssl rand не удался (лог: $OSSL_LOG)" >&2
        return 1
    fi
    printf '%s' "$P12PASS" > "$IDENTITY_DIR/p12-password.txt"
    chmod 600 "$IDENTITY_DIR/p12-password.txt"
    if ! openssl pkcs12 -export -legacy \
        -inkey "$IDENTITY_DIR/key.pem" -in "$IDENTITY_DIR/cert.pem" \
        -out "$IDENTITY_DIR/identity.p12" -passout "pass:$P12PASS" \
        >>"$OSSL_LOG" 2>&1; then
        # LibreSSL не знает -legacy — пробуем без флага
        if ! openssl pkcs12 -export \
            -inkey "$IDENTITY_DIR/key.pem" -in "$IDENTITY_DIR/cert.pem" \
            -out "$IDENTITY_DIR/identity.p12" -passout "pass:$P12PASS" \
            >>"$OSSL_LOG" 2>&1; then
            echo "Ошибка: openssl pkcs12 -export не удался (оба варианта; лог: $OSSL_LOG):" >&2
            tail -n 5 "$OSSL_LOG" >&2
            return 1
        fi
    fi

    # -A: доступ к ключу без диалога-разрешения; -T: доступ только codesign.
    if ! security import "$IDENTITY_DIR/identity.p12" \
        -k "$HOME/Library/Keychains/login.keychain-db" \
        -P "$P12PASS" -A -T /usr/bin/codesign \
        >>"$OSSL_LOG" 2>&1; then
        echo "    ВНИМАНИЕ: не удалось импортировать идентичность в keychain (лог: $OSSL_LOG)."
    fi

    # Доверие политике code signing (best-effort: может потребовать
    # административных прав — тогда доверьте сертификат вручную).
    if ! security add-trusted-cert -p codeSign \
            -k "$HOME/Library/Keychains/login.keychain-db" \
            "$IDENTITY_DIR/cert.pem" >/dev/null 2>&1; then
        echo "    ВНИМАНИЕ: не удалось автоматически установить доверие сертификату."
        echo "    Если подпись/уведомления не работают, выполните:"
        echo "      sudo security add-trusted-cert -d -r trustRoot -p codeSign \\"
        echo "           -k /Library/Keychains/System.keychain \"$IDENTITY_DIR/cert.pem\""
    fi
}

if [ -z "$SIGN_IDENTITY" ]; then
    echo "==> подпись: MESHC_SIGN_IDENTITY пуста — ad-hoc"
    sign_adhoc
elif [ -n "$(find_sign_identity)" ]; then
    echo "==> подпись идентичностью: $SIGN_IDENTITY"
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP"
else
    # Ошибка создания не роняет скрипт (set -e): конкретная причина уже
    # показана внутри, а откат на ad-hoc обрабатывает ветка ниже.
    create_sign_identity || true
    if [ -n "$(find_sign_identity)" ]; then
        echo "==> подпись идентичностью: $SIGN_IDENTITY (создана)"
        codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP"
    else
        echo "!! Не удалось создать идентичность '$SIGN_IDENTITY' — откат на ad-hoc." >&2
        echo "   Если keychain заблокирован: security unlock-keychain" >&2
        echo "   ~/Library/Keychains/login.keychain-db" >&2
        sign_adhoc
    fi
fi

echo "==> Проверка подписи:"
codesign -dv "$APP" 2>&1 | grep -E "Identifier|Authority|TeamIdentifier|Signature" || true
# Структурная проверка подписи (P3-хвост ревью 06): доверие/нотация не
# проверяются — только валидность подписи бандла
if codesign --verify --strict "$APP" 2>/dev/null; then
    echo "    codesign --verify: OK"
else
    echo "!! codesign --verify --strict: подпись не прошла проверку" >&2
    exit 1
fi
