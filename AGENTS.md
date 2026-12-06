# Telegram macOS + Lead — порт твика на десктоп

Порт твика **Lead** (на основе `w3ltyyy/lead` / `Rus-IP/lead`) в виде `.dylib` для нативного клиента **Telegram for macOS** (`TelegramSwift`, `ru.keepcoder.Telegram`). Репозиторий — **`Rus-IP/lead-macos`**.

Общие правила (общение, GitHub, порядок работы, состояние, логи) — в `../AGENTS.md` (`softdev/AGENTS.md`), здесь только проектное.

## Цель и архитектура

- Главный приоритет — **надёжный Ghost Mode уровня Lead** (`online`, `read`, `typing` и прочие активности, истории, голосовые) с **нулевым лишним оверхедом** на CPU/GPU.
- Перехват строится на уровне `MTProtoKit` / TL-сериализации (по принципу iOS Lead), без хрупких приватных Swift UI-хуков, где это возможно.
- Донор логики и TL-решений — соседний проект `../swiftgram-lead/` (`Rus-IP/lead`), справочник целевого клиента — открытые исходники `overtake/TelegramSwift`.
- Целевой клиент на машине владельца: `/Applications/Telegram.app` (`ru.keepcoder.Telegram`, `x86_64`). Встраивание — только в рабочую копию приложения с ad-hoc переподписью и `com.apple.security.cs.disable-library-validation`, без отключения SIP.

## Структура

- `Sources/` — исходники `.dylib` (хуки MTProto/TL, настройки, минимальный UI/меню).
- `tools/` — скрипты патчинга/инжекта/переподписи копии `Telegram.app` и извлечения/генерации TL-схемы.
- `.github/workflows/` — сборка CI и `bot-comment.yml` для комментариев в issues/PR.
- Локальные файлы (`.agents/rules/`, `.agents/state.md`, `.agents/notes/`, `.agents/logs/`, `.claude/`, `build/`, `out/`) скрыты через `.git/info/exclude` и в git не попадают.
- `AGENTS.md`, `CLAUDE.md` (`@AGENTS.md`) и проектные навыки `.agents/skills/` могут храниться в git — проект харнесагностичен.

## Сборка и проверки

- Подробности сборки, инжекта и диагностики — в `.agents/rules/build.md`.
- Машина владельца — MacBookPro8,1 (`i5-2415M`, `x86_64`, non-Metal `Intel HD 3000`): тяжёлые сборки (включая universal `x86_64`+`arm64`) — через GitHub Actions; локальные `otool`/`nm`/распаковка и длинные разборы Mach-O — с согласия владельца.
- Метки логов: `[LeadMac]` — рабочие, `[LeadMacDiag:<фича>]` — временная диагностика (убрать после закрытия задачи), `[LeadMacDiag:mark]` — метка «Отметить баг».
