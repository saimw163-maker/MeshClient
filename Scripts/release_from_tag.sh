#!/bin/bash
# release_from_tag.sh <tag> [--dry-run] — публикация релиза из тега
# (волна 0 системной рекомендации, п. 0.1: docs/analysis/10 §Эпик 0).
#
# Зачем: macOS-джоба release.yml отменяется платформой (~15 мин в очереди,
# пул macOS-раннеров недоступен) — macOS.zip отсутствует в Releases с 0.8.0
# (tech-debt C6/3.2). Скрипт собирает артефакты ЛОКАЛЬНО из checkout'а тега
# и грузит в GitHub Release через gh CLI. Правило: никогда не публиковать
# артефакты, собранные не из тега (инцидент 23.12: /Applications с v0.1.0
# при живом v0.11.0).
#
# Использование:
#   ./Scripts/release_from_tag.sh v0.12.0             # сборка + публикация
#   ./Scripts/release_from_tag.sh v0.12.0 --dry-run   # проверка без сборки
#   ./Scripts/release_from_tag.sh v0.12.0 --force     # пропустить гейт CI
#
# Гейт CI (волна 0, «честный CI»): перед публикацией проверяется статус
# CI-рана коммита тега через публичный API GitHub — Красный core-c/android
# блокирует публикацию (инцидент 25.12: два релиза вышли с красным CI —
# stack-use-after-return в telemetry-тестах не был замечен). Отмена
# macOS-джобы НЕ блокирует — известная инфраструктурная проблема пула
# macOS-раннеров (волна 0, п. 0.2; 0 шагов, cancelled).
#
# Требования: чистое дерево в коммите тега; curl+python3 (гейт CI);
# gh CLI с авторизацией (шаг публикации)
# (brew install gh && gh auth login); swift/CLT (make_app.sh подключит
# плагин SwiftUI-макросов Xcode, если найден); gradle (android/).
set -euo pipefail

TAG=""
DRY=0
FORCE=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY=1 ;;
        --force) FORCE=1 ;;
        --*) echo "Неизвестный флаг: $arg" >&2; exit 1 ;;
        *) if [ -z "$TAG" ]; then TAG="$arg"; else echo "Лишний аргумент: $arg" >&2; exit 1; fi ;;
    esac
done
if [ -z "$TAG" ]; then
    echo "Использование: $0 <tag> [--dry-run] [--force]"
    exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

# 1. Тег существует и указывает на HEAD (артефакты собираются из checkout'а
#    тега — иначе нарушается правило «сборка из тега»)
if ! git rev-parse -q --verify "refs/tags/$TAG^{commit}" >/dev/null; then
    echo "ОШИБКА: тег $TAG не найден (сначала: git tag $TAG)"
    exit 1
fi
TAG_COMMIT="$(git rev-parse "$TAG^{commit}")"
HEAD_COMMIT="$(git rev-parse HEAD)"
if [ "$TAG_COMMIT" != "$HEAD_COMMIT" ]; then
    echo "ОШИБКА: тег $TAG ($TAG_COMMIT) ≠ HEAD ($HEAD_COMMIT)."
    echo "Переключитесь на тег (git checkout $TAG) или создайте тег на HEAD."
    exit 1
fi
if ! git diff-index --quiet HEAD --; then
    echo "ОШИБКА: dirty дерево — закоммитьте или уберите изменения."
    exit 1
fi

# 2. VERSION должен совпадать с тегом
VERSION="${TAG#v}"
CURRENT_VERSION="$(cat VERSION | tr -d '[:space:]')"
if [ "$VERSION" != "$CURRENT_VERSION" ]; then
    echo "ОШИБКА: VERSION ($CURRENT_VERSION) ≠ тег ($VERSION)"
    exit 1
fi

# 2b. Гейт CI: красный core-c/android для коммита тега блокирует публикацию
REMOTE_URL="$(git remote get-url origin 2>/dev/null || true)"
REPO_SLUG="$(echo "$REMOTE_URL" | sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##')"
if [ -n "$REPO_SLUG" ] && command -v curl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
    echo "--- гейт CI (коммит тега $TAG_COMMIT) ---"
    CI_VERDICT="$(TAG_SHA="$TAG_COMMIT" REPO_SLUG="$REPO_SLUG" python3 - <<'PYEOF'
import json, os, sys, urllib.request

slug = os.environ["REPO_SLUG"]
target = os.environ["TAG_SHA"]
try:
    with urllib.request.urlopen(
            f"https://api.github.com/repos/{slug}/actions/runs?per_page=30", timeout=30) as r:
        runs = json.load(r).get("workflow_runs", [])
except Exception as e:
    print(f"ERROR:{e}")
    sys.exit(0)
run_id = None
for run in runs:
    if run.get("name") == "CI" and run.get("head_sha") == target:
        run_id = run["id"]
        break
if run_id is None:
    print("NO_RUN")
    sys.exit(0)
try:
    with urllib.request.urlopen(
            f"https://api.github.com/repos/{slug}/actions/runs/{run_id}/jobs", timeout=30) as r:
        jobs = json.load(r).get("jobs", [])
except Exception as e:
    print(f"ERROR:{e}")
    sys.exit(0)
red = [j["name"] for j in jobs
       if (j.get("name", "").startswith("MeshC") or j.get("name", "").startswith("Android"))
       and j.get("conclusion") == "failure"]
# Отмена/провал macOS-джобы не блокирует — известная проблема пула
# macOS-раннеров (волна 0, п. 0.2); блокирующие гарантии живут в core-c.
print("RED:" + ",".join(red) if red else "GREEN")
PYEOF
)"
    case "$CI_VERDICT" in
        GREEN)
            echo "OK: CI-ран коммита тега зелёный (блокирующие джобы core-c/android)" ;;
        NO_RUN)
            echo "ВНИМАНИЕ: CI-ран для коммита тега не найден — проверьте GitHub Actions вручную" ;;
        ERROR:*)
            echo "ВНИМАНИЕ: гейт CI не выполнен ($CI_VERDICT) — проверьте Actions вручную" ;;
        RED:*)
            if [ "$FORCE" -eq 1 ]; then
                echo "ВНИМАНИЕ: CI красный ($CI_VERDICT), но --force — публикация продолжается"
            else
                echo "ОШИБКА: CI-ран коммита тега красный — джобы: ${CI_VERDICT#RED:}"
                echo "Почините CI и перевыпустите тег (или --force для обхода гейта)."
                exit 1
            fi ;;
        *)
            echo "ВНИМАНИЕ: неожиданный вердикт гейта: $CI_VERDICT" ;;
    esac
else
    echo "ВНИМАНИЕ: curl/python3/remote не найдены — гейт CI пропущен"
fi

# 3. Notes = секция текущей версии из CHANGELOG (та же awk-логика, что в
#    release.yml — единый источник правды для CI и локальной публикации)
NOTES="$(mktemp)"
awk -v ver="$VERSION" 'index($0, "## [" ver "]") == 1 {found=1; next} found && /^## \[/ {exit} found {print}' CHANGELOG.md > "$NOTES"
if [ ! -s "$NOTES" ]; then echo "См. CHANGELOG.md" > "$NOTES"; fi

echo "=== Релиз $TAG (VERSION $VERSION) ==="
echo "--- notes (CHANGELOG [$VERSION]) ---"
cat "$NOTES"
echo "-------------------------------------"

if [ "$DRY" -eq 1 ]; then
    echo "DRY-RUN: проверка пройдена; сборка/публикация пропущены."
    rm -f "$NOTES"
    exit 0
fi

# 4. gh CLI + авторизация
if ! command -v gh >/dev/null 2>&1; then
    echo "ОШИБКА: gh CLI не установлен — brew install gh && gh auth login"
    rm -f "$NOTES"
    exit 1
fi

# 5. Сборка macOS .app (подпись «MeshClient Dev» — sign_app.sh)
./Scripts/make_app.sh
(cd build && zip -qry MeshClient-macOS.zip MeshClient.app)

# 6. Сборка APK (release; подпись — env-секреты MESHTASTIC_KEYSTORE* или
#    debug-фолбэк gradle — как в release.yml)
(cd android && ./gradlew :app:assembleRelease)
APK="android/app/build/outputs/apk/release/app-release.apk"
[ -f "$APK" ] || { echo "ОШИБКА: APK не найден: $APK"; rm -f "$NOTES"; exit 1; }

# 7. Публикация (релиз может уже существовать — created || true, как в CI)
gh release create "$TAG" --title "MeshClient $TAG" --notes-file "$NOTES" 2>/dev/null || true
gh release upload "$TAG" build/MeshClient-macOS.zip "$APK" --clobber
rm -f "$NOTES"
echo "=== Опубликовано: $TAG (MeshClient-macOS.zip + MeshClient.apk) ==="
