#!/bin/bash
# Правила й скіли Павла в хмарних сесіях Claude Code.
# Джерело: приватний репозиторій velmatveev-stack/ai-rules → Мак публікує в ai-rules-public → цей скрипт бере звідти.
#   sync.sh install        — перший запуск зі сценарію середовища: хуки + правила + скіли
#   sync.sh hook <Подія>   — з хуків SessionStart/UserPromptSubmit: оновити, якщо щось змінилось
# Ніколи не ламає сесію: будь-яка помилка мережі → тихий вихід 0 з попередньою версією.
#   sync.sh guard          — хук Stop/PreToolUse: «✅» без рядка «Перевірено: …» не проходить (і на Маку)
if [ "$1" = "guard" ]; then
  exec python3 -I -c '
import json, re, sys
try: d = json.load(sys.stdin)
except Exception: sys.exit(0)
ev = d.get("hook_event_name", "")
if ev == "Stop":
    if d.get("stop_hook_active"): sys.exit(0)        # уже раз повернули — не зациклюємось
    t = d.get("last_assistant_message") or ""
else:                                                 # PreToolUse на повідомлення Павлу
    i = d.get("tool_input") or {}
    t = i.get("text") or i.get("message") or ""
t = t.strip() if isinstance(t, str) else ""
if not t.startswith("\u2705"): sys.exit(0)            # перевіряємо лише звіт «✅ Готово…»
if re.search(r"(?im)^\W*(перевірено|перевірив|перевірила|не перевірено)\b", t): sys.exit(0)
why = ("Звіт з «✅» без рядка «Перевірено: …». Перевір результат так, як його побачить Павло "
       "(новий чат, живий сайт, його пристрій, свіже число), і додай рядок «Перевірено: що, де, чим». "
       "Не вдалося перевірити — постав мітку ⏳ або ⚠ і рядок «Не перевірено: що й чому».")
if ev == "Stop": print(json.dumps({"decision": "block", "reason": why}, ensure_ascii=False))
else: print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                        "permissionDecisionReason": why}}, ensure_ascii=False))
'
fi
# На Маку Павла правила оновлює mac/sync.sh. Звідси хмарна копія лягла б поверх, і Мак розніс би її в базу як нову правку.
if [ "$(uname)" = Darwin ] && [ -d "$HOME/сloud/.tools/ai-source" ]; then
  [ "$1" = install ] && echo "На цьому Маку правила вже оновлює синхронізація: просто прочитай ~/.claude/CLAUDE.md."
  exit 0
fi
# Джерело — публічна копія на raw.githubusercontent.com: ця адреса є в стандартному списку дозволених
# у кожній хмарній сесії. Запасну адресу (PAVLO_SYNC_FALLBACK) задає той, хто запускає, а не цей файл.
B="https://raw.githubusercontent.com/velmatveev-stack/ai-rules-public/main"
B2="${PAVLO_SYNC_FALLBACK:-$(cat "$HOME/.claude/pavlo-sync-fallback" 2>/dev/null)}"
C="$HOME/.claude"; S="$C/skills"; ST="$C/pavlo-sync.state"; ME="$C/pavlo-sync.sh"
mkdir -p "$C" "$S"
get() { local u="$1?t=$(date +%s)"   # ?t= — повз 5-хв кеш CDN
  curl -fsS --max-time "${3:-8}" "$B/$u" -o "$2" 2>/dev/null || { [ -n "$B2" ] && curl -fsS --max-time "${3:-8}" "$B2/$u" -o "$2" 2>/dev/null; }; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT

# Маніфест: короткі хеші правил, скілів і цього скрипта (один маленький запит на кожне повідомлення).
get manifest.txt "$T/m" || exit 0
grep -q '^rules=' "$T/m" || exit 0
h12() { sha256sum "$1" | cut -c1-12; }
val() { sed -n "s/^$1=//p" "$T/m" | head -1; }
old() { sed -n "s/^$1=//p" "$ST" 2>/dev/null | head -1; }
CHANGED=""

# 1. Сам скрипт (щоб зміни логіки доходили без правки середовища).
if [ "$(val sync)" != "$(old sync)" ] && get cloud-sync.sh "$T/s"; then
  # mv, а не cp: bash дочитує скрипт, що зараз працює, тож перезапис на місці ламає поточний запуск.
  if [ "$(h12 "$T/s")" = "$(val sync)" ] && bash -n "$T/s"; then chmod +x "$T/s"; mv "$T/s" "$ME"
  else sed -i '/^sync=/d' "$T/m"; fi   # застаріла копія з кешу — спробуємо наступного разу
fi

# 2. Правила.
if [ "$(val rules)" != "$(old rules)" ] || [ ! -s "$C/CLAUDE.md" ]; then
  if get CLAUDE.md "$T/r" && head -1 "$T/r" | grep -q 'Глобальні правила Павла'; then
    get cloud-note.md "$T/n"
    if [ "$(h12 "$T/r")$(h12 "$T/n")" = "$(val rules)" ]; then
      cat "$T/n" >> "$T/r"; mv "$T/r" "$C/CLAUDE.md"; CHANGED="правила"
    else sed -i '/^rules=/d' "$T/m"; fi   # застаріла копія з кешу — спробуємо наступного разу
  else
    sed -i '/^rules=/d' "$T/m"    # не вийшло — спробуємо наступного разу
  fi
fi

# 3. Скіли (архів без важких Mac-скілів). Перезаписує лише скіли з набору, чужі не чіпає.
if [ "$(val skills)" != "$(old skills)" ]; then
  if get skills.tgz.b64 "$T/k.b64" 60 && base64 -d "$T/k.b64" > "$T/k.tgz" 2>/dev/null \
     && mkdir -p "$T/k" && tar -xzf "$T/k.tgz" -C "$T/k" 2>/dev/null; then
    for d in "$T"/k/*/; do n="$(basename "$d")"; rm -rf "${S:?}/$n"; cp -R "$d" "$S/$n"; done
    sed -i 's/^disable-model-invocation: *true$/disable-model-invocation: false/' "$S"/*/SKILL.md 2>/dev/null
    CHANGED="${CHANGED:+$CHANGED і }скіли"
  else
    sed -i '/^skills=/d' "$T/m"   # не вийшло — спробуємо наступного разу
  fi
fi
# 3б. Superpowers уже є як плагін акаунта (superpowers:…) — наші копії без префікса подвоювали б скіли.
for d in "$C"/plugins/synced/*/*/skills/using-superpowers; do
  [ -d "$d" ] || continue
  for s in "$(dirname "$d")"/*/; do n="$(basename "$s")"; [ -f "$S/$n/SKILL.md" ] && rm -rf "${S:?}/$n"; done
  break
done
cp "$T/m" "$ST"

# 4. Хуки (лише при install; повторно не дублює).
if [ "$1" = "install" ]; then
  python3 - <<'P'
import json, os
p = os.path.expanduser("~/.claude/settings.json")
d = json.load(open(p)) if os.path.exists(p) else {}
h = d.setdefault("hooks", {})
for ev in ("SessionStart", "UserPromptSubmit"):
    cmd = f'bash "$HOME/.claude/pavlo-sync.sh" hook {ev}'
    g = [x for x in h.get(ev, []) if not any("pavlo-rules-sync.sh" in y.get("command", "") for y in x.get("hooks", []))]
    if not any(y.get("command") == cmd for x in g for y in x.get("hooks", [])):
        g.append({"hooks": [{"type": "command", "command": cmd, "timeout": 30}]})
    h[ev] = g
G = 'bash "$HOME/.claude/pavlo-sync.sh" guard'
for ev, m in (("Stop", None), ("PreToolUse", "mcp__hearthbot__post_message|SendMessage")):
    g = h.setdefault(ev, [])
    if not any(y.get("command") == G for x in g for y in x.get("hooks", [])):
        e = {"hooks": [{"type": "command", "command": G, "timeout": 10}]}
        if m: e["matcher"] = m
        g.append(e)
d.setdefault("skillListingBudgetFraction", 0.08)   # інакше частина описів скілів не влазить у перелік
json.dump(d, open(p, "w"), ensure_ascii=False, indent=2)
P
  echo "rules: $(wc -l < "$C/CLAUDE.md" 2>/dev/null) рядків; skills: $(ls "$S" | wc -l)"
  exit 0
fi

# 5. У хуку: якщо щось змінилось посеред сесії — попросити перечитати.
if [ "$1" = "hook" ] && [ -n "$CHANGED" ] && [ -n "$2" ]; then
  M="Павло оновив $CHANGED: перечитай ~/.claude/CLAUDE.md повністю й дій за новою версією; оновлені скіли — у ~/.claude/skills."
  printf '{"hookSpecificOutput":{"hookEventName":"%s","additionalContext":"%s"}}\n' "$2" "$M"
fi
exit 0
