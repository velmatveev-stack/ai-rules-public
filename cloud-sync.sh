#!/bin/bash
# Правила й скіли Павла в хмарних сесіях Claude Code.
# Джерело: приватний репозиторій velmatveev-stack/ai-rules → Мак публікує в ai-rules-public → цей скрипт бере звідти.
#   sync.sh install        — перший запуск зі сценарію середовища: хуки + правила + скіли
#   sync.sh hook <Подія>   — з хуків SessionStart/UserPromptSubmit (сценарій середовища або плагін акаунта, plugin/):
#                            оновити й покласти текст правил прямо в розмову, якщо цей чат його ще не має
#   sync.sh skills         — лише скіли, у фоні (≈10 МБ, щоб початок чату не чекав)
# Ніколи не ламає сесію: будь-яка помилка мережі → тихий вихід 0 з попередньою версією.
#   sync.sh guard          — запобіжники (хуки, і на Маку): «до 4 робіт одночасно» перед запуском; звіт «✅» без «Перевірено» чи з «частково»,
#                            звіт без мітки, «від тебе нічого»; питання до Павла; повний прогін на зайнятому Маку; нова робота на завантаженому Маку; загальне правило в пам’яті одного проєкту; нова робота без слова, хто її бере (Duet, Codex) і що вона міняє; робота в розділі, який уже міняє інша; робота довго без руху; прохання «всюди», «як у зразку» без звірки; «Звірено» з нерівними числами; «не перевірено наживо» під «✅»; роботи йдуть, а нагадування за годинником немає; злиття, де щось зникло з екрана чи змінено суми без «було / стало». Збій самого запобіжника роботу не спиняє. Проба: scripts/test_varta.py
#   sync.sh hooks [команда] — вписати ці хуки в ~/.claude/settings.json (повторно не дублює)
if [ "$1" = "guard" ]; then
  exec python3 -I -c '
import fcntl, glob, hashlib, json, os, re, stat, subprocess, sys, time
from datetime import datetime
H = os.path.expanduser("~"); LIMIT = 4; NOW = float(os.environ.get("VARTA_NOW") or time.time()); LAST = "твоє останнє"; STILL = 45                     # хвилин без руху, після яких робота підозріла
LONG_CHAT_START = 250_000                            # токенів у запиті, з яких час передавати роботу
LONG_CHAT_STEP = 75_000                              # приріст від попереднього нагадування
LONG_CHAT_TAIL = 4 * 1024 * 1024                     # обмеження читання навіть для журналів на сотні МБ
LONG_CHAT_FIELDS = ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")
LONG_CHAT_NOTE = ("Чат став довгим. Доведи розпочатий крок до безпечного місця. Запиши стан у пам’ять або PR: "
                  "мета, слова й дозволи Павла, зроблене, доказ і наступний крок. "
                  "Передай решту роботи новому чату. Павлові про це не пиши.")
def out(ev, **k): print(json.dumps({"hookSpecificOutput": {"hookEventName": ev, **k}}, ensure_ascii=False)); sys.exit(0)
def deny(why): out("PreToolUse", permissionDecision="deny", permissionDecisionReason=why)
def texts(x):                                        # усі рядки з вкладеного об’єкта
    if isinstance(x, str): yield x
    elif isinstance(x, dict):
        for v in x.values(): yield from texts(v)
    elif isinstance(x, list):
        for v in x: yield from texts(v)
def found(x, key):                                   # перший JSON-об’єкт із ключем key у відповіді інструмента
    for t in texts(x):
        if "\"" + key + "\"" not in t: continue
        for m in re.finditer(r"\{\"", t):
            try: o, _ = json.JSONDecoder().raw_decode(t[m.start():])
            except ValueError: continue
            if isinstance(o, dict) and isinstance(o.get(key), list): return o
def when(s):
    try: return datetime.fromisoformat(re.sub(r"\.\d+", "", s).replace("Z", "+00:00")).timestamp()
    except (TypeError, ValueError, AttributeError): return 0
norm = lambda s: " ".join(re.sub(r"[^\w]+", " ", s.lower()).split())
def busy(s):                                         # чи займає тред місце
    t = s.get("title") or ""
    if s.get("resolved") or t.startswith(("\u23f8", "\u2705", "\u2753")): return False   # ⏸ пауза, ✅, ❓ чекає Павла
    if s.get("state") == "working": return True
    return t.startswith(("\u23f3", "\U0001f504")) and NOW - when(s.get("last_activity_at")) < 12 * 3600
REPO = {}
def repo(path):                                      # чиє це сховище: від теки вгору до .git, робоча копія веде до свого сховища; назва з адреси origin
    d = path; seen = []
    while d.startswith(H + "/") and d not in REPO:
        seen.append(d); g = d + "/.git"; name = ""
        try:
            if os.path.isfile(g):
                g = os.path.join(d, open(g, encoding="utf-8", errors="replace").read().split("gitdir:", 1)[-1].strip()); g = re.sub(r"/worktrees/[^/]+/?$", "", g)
                name = os.path.basename(os.path.dirname(g))
            elif os.path.isdir(g): name = os.path.basename(d)
            if name:
                try: name = re.search(r"(?m)^\s*url\s*=\s*\S*?([^/:\s]+?)(?:\.git)?/?\s*$", open(g + "/config", encoding="utf-8", errors="replace").read())[1]
                except (OSError, TypeError): pass
                REPO[d] = name; break
        except OSError: pass
        d = os.path.dirname(d)
    for x in seen: REPO[x] = REPO.get(d, "")
    return REPO.get(d, "")
def side(t):                                         # чий чат Codex: сховище, теки якого згадано найчастіше; нічия чи жодної — "" (не видно)
    n = {}; t = t.replace("%D1%81loud/", "\u0441loud/")    # адреси file:// у журналі
    for x in re.findall(r"(?:" + re.escape(H) + r"|(?<![\w/])~)/([^\s\"\x27`«»<>|\\,:;()\[\]]+)", t): n[x] = n.get(x, 0) + 1
    by = {}
    for x, k in n.items():
        if re.match(r"\.(?!codex/worktrees/)|[^/]+/\.(?!wt/)|Documents/Codex/", x): continue    # перелік скілів, пам’ять Codex, .tools є в кожному чаті: це не робота
        r = repo(H + "/" + x.rstrip("./"))
        if r: by[r] = by.get(r, 0) + k
    top = sorted(by.values())[-2:]
    return "" if not by or len(top) == 2 and top[0] == top[1] else max(by, key=by.get)
def named(inp):                                      # проєкт із поля project конектора: ті самі назви, що в mac/codex-feed (known_sites), або шлях
    p = str(inp.get("project") or "").strip(); w = set(re.findall(r"[^\W_]+", p.casefold()))
    if p.startswith(("/", "~")): return repo(os.path.expanduser(p).rstrip("/"))
    if "heats" in w: return repo(H + "/HEATS/heats")
    return repo(H + "/\u0441loud/boro") if w & {"boro", "\u0441айт"} else ""
def owner(f, t):                                     # чий уже відкритий чат: конектор записав теку; чужий чи давній — за згадками
    try: r = repo(json.load(open(H + "/.codex-feed/site-rules/" + hashlib.sha256(os.path.basename(f)[-42:-6].encode()).hexdigest() + ".json", encoding="utf-8"))["project"])
    except (OSError, ValueError, KeyError, TypeError, AttributeError): r = ""
    return r or side(t)
def booted():                                        # чат, що мовчить ще з-перед перезавантаження Мака, вже не працює
    try: return int(re.search(r"sec = (\d+)", subprocess.run(["sysctl", "-n", "kern.boottime"], capture_output=True, text=True, timeout=5).stdout)[1])
    except (OSError, TypeError, subprocess.SubprocessError): return 0
def codex(mine=""):                                  # чати Codex цього проєкту на Маку, де хід почався й не закінчився; чий чат, не видно — рахуємо
    names = []; up = booted()
    for f in glob.glob(H + "/.codex/sessions/*/*/*/rollout-*.jsonl"):
        try:
            if NOW - os.path.getmtime(f) > 3600 or os.path.getmtime(f) < up: continue
            with open(f, "rb") as h:
                head = h.readline(400000).decode("utf-8", "replace")
                h.seek(max(0, os.path.getsize(f) - 3000000)); tail = h.read().decode("utf-8", "replace")
        except OSError: continue
        if re.search(r"\"source\":\s*\{\s*\"subagent\"", head): continue
        last = re.findall(r"\"type\":\s*\"(task_started|task_complete|turn_aborted)\"", tail)
        if (last and last[-1] == "task_started" or not last and NOW - os.path.getmtime(f) < 300) and not (mine and owner(f, head + tail) not in ("", mine)): names.append("чат Codex " + os.path.basename(f)[8:24])
    return names
def claude(me):                                      # інші чати Claude на цій машині, живі останні 5 хв
    n = []
    for f in glob.glob(H + "/.claude/projects/*/*.jsonl"):
        try:
            if NOW - os.path.getmtime(f) < 300 and os.path.basename(f)[:-6] != me: n.append("чат Claude " + os.path.basename(f)[:8])
        except OSError: pass
    return n

def chat_usage(path, sid, previous_offset):
    # Один обмежений знімок кінця файла. Початок обрізаного рядка пропускаємо.
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        meta = os.fstat(f.fileno())
        if not stat.S_ISREG(meta.st_mode): return None
        start = max(0, meta.st_size - LONG_CHAT_TAIL)
        if 0 <= previous_offset < meta.st_size:
            start = max(start, previous_offset)
        f.seek(start)
        data = f.read(LONG_CHAT_TAIL)
    lines = data.split(b"\n")
    offset = start + len(data) + 1
    sample = None
    for i in range(len(lines) - 1, int(start > 0) - 1, -1):
        line = lines[i]
        offset -= len(line) + 1
        if sample and offset <= previous_offset: break
        if b"\"usage\"" not in line and b"\"compact_boundary\"" not in line: continue
        try: record = json.loads(line)
        except ValueError: continue
        if not isinstance(record, dict) or record.get("isSidechain") or record.get("sessionId", sid) != sid:
            continue
        if record.get("type") == "system" and record.get("subtype") == "compact_boundary":
            if offset > previous_offset: return sample, True
            break
        if sample or record.get("type") != "assistant": continue
        message = record.get("message")
        usage = message.get("usage") if isinstance(message, dict) else None
        if not isinstance(usage, dict) or "input_tokens" not in usage: continue
        counts = [usage.get(key, 0) for key in LONG_CHAT_FIELDS]
        if all(type(n) is int and n >= 0 for n in counts) and sum(counts) > 0:
            sample = (sum(counts), offset)
            if previous_offset < 0: break
    return (sample, False) if sample else None

def long_chat(d, st):
    path, sid = d.get("transcript_path"), d.get("session_id")
    if os.environ.get("VARTA_LONG_CHAT") == "0" or not isinstance(path, str) or not path or not sid:
        return
    if d.get("agent_id") or "subagents" in os.path.normpath(path).split(os.sep): return
    key = hashlib.sha256(os.fsencode(os.path.abspath(path))).hexdigest()
    old = st.get("long_chat", {})
    if old.get("transcript") != key: old = {}
    try: result = chat_usage(path, sid, old.get("offset", -1))
    except (OSError, ValueError): return
    if result is None: return
    sample, compacted = result
    if sample is None: return                         # після стискання наступного запиту ще не було
    size, offset = sample
    warning_size = old.get("warning_size", 0)
    number = old.get("number", 0)
    if compacted or size < LONG_CHAT_START:
        warning_size = number = 0
    remind = size >= LONG_CHAT_START and (not number or size - warning_size >= LONG_CHAT_STEP)
    if remind:
        warning_size = size
        number += 1
    st["long_chat"] = {"transcript": key, "offset": offset, "warning_size": warning_size, "number": number}
    if remind: return size, number

def log_long_chat(d, size, number):
    cwd = d.get("cwd")
    project = ""
    if isinstance(cwd, str) and cwd:
        project = repo(cwd) or os.path.basename(os.path.normpath(cwd))
    row = {"time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(NOW)),
           "project": project or "невідомий", "tokens": size, "reminder": number}
    try:
        # Один append підходить і для одночасних записів з різних чатів.
        with open(H + "/.claude/pavlo-varta/long-chat.jsonl", "ab", buffering=0) as f:
            f.write((json.dumps(row, ensure_ascii=False) + "\n").encode())
    except OSError: pass

def works(d, ev, tool, inp):
    sid = re.sub(r"[^\w.-]", "_", str(d.get("session_id") or "x"))[:120]
    os.makedirs(H + "/.claude/pavlo-varta", exist_ok=True)
    path = H + "/.claude/pavlo-varta/" + sid + ".json"
    with open(path + ".lock", "w") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        try: st = json.load(open(path, encoding="utf-8"))
        except (OSError, ValueError): st = {}
        def save():
            with open(path + ".new", "w", encoding="utf-8") as f: json.dump(st, f, ensure_ascii=False)
            os.replace(path + ".new", path)
        def heard(t, at):                            # слова Павла: ними можна зняти межу
            w = [x for x in st.get("words", []) if NOW - x[0] < 86400 and x[1] != t[:6000]]
            st["words"] = (w + [[at, t[:6000]]])[-60:]
        if ev == "UserPromptSubmit":
            p = d.get("prompt") or ""
            got = re.findall(r"(?s)<message\b(?=[^>]*from=\"human\")(?=[^>]*trust=\"principal\")[^>]*>(.*?)</message>", p) + \
                  re.findall(r"(?s)<cited\b(?=[^>]*author=\"user\")[^>]*>(.*?)</cited>", p)
            if not got and not re.search(r"<(wake|relay|coordinator-relay|system-reminder|task-notification|agent-message|cross-session)", p): got = [p]
            for t in got: heard(t, NOW)
            late = st.get("busy") and NOW - max(st.get("counted", 0), st.get("nudged", 0)) > 3600      # роботи йдуть, а ніхто годину не дивився, чи рухаються
            if late: st["nudged"] = NOW
            before = st.get("long_chat")
            reminder = long_chat(d, st)
            if got or late or st.get("long_chat") != before: save()
            if reminder: log_long_chat(d, *reminder)
            notes = [LONG_CHAT_NOTE] if reminder else []
            if late: notes.append("Понад годину ніхто не дивився, чи рухаються роботи, що йдуть. Виклич list_threads (limit 50): покажу, що стоїть. Павлові про це не пиши, хіба що щось справді зупинилось.")
            if notes: out(ev, additionalContext="\n".join(notes))
            return
        if tool.endswith("send_later"):              # годинник: чат сам прокинеться (далі — clock)
            if ev == "PostToolUse" and "trigger_id" in " ".join(texts(d.get("tool_response"))): st["bells"] = [x for x in st.get("bells", []) if x > NOW] + [bell(inp)]; save()
            return
        if ev == "PostToolUse" and not tool.endswith("list_threads"):
            o = found(d.get("tool_response"), "messages")
            for m in (o or {}).get("messages", []):
                at = when(m.get("created_at"))
                if m.get("author") == "user" and NOW - at < 86400: heard(m.get("body") or "", at)
            if o: save()
            return
        limit = LIMIT                                # Павло, 30.12, 20:11: «Зроби 4 задачі, хай йдуть паралельно, а не 3»; у HEATS так само з 27.12
        if tool.endswith("start_thread"): limit = st.get("room", LIMIT)
        if tool.endswith("list_threads"):
            if inp.get("state") or inp.get("since"): return           # неповний перелік не рахунок
            if ev == "PreToolUse": st["asked"] = NOW; save(); return
            o = found(d.get("tool_response"), "sessions")
            if o is None: return
            old = st.get("busy", {}) if inp.get("cursor") else {}
            new = {s.get("thread_id") or s.get("session_id"): (s.get("title") or "")[:60] for s in o["sessions"] if busy(s)}
            # BORO — 5 (Павло, 30.12, 21:16: «Дозволяю тобі уже 5 паралельно задач робити»); проєкт — за відбитком початку номера треду
            ids = [str(s.get("thread_id"))[5:29] for s in o["sessions"]]
            if ids: st["room"] = {"099d9a7d703f": 5}.get(hashlib.sha256(ids[0].encode()).hexdigest()[:12], LIMIT)
            limit = st.get("room", LIMIT); st.update(busy={**old, **new}, counted=NOW)
            if not inp.get("cursor"): st["started"] = []
            still = []; told = {k: v for k, v in st.get("still", {}).items() if NOW - v < 3 * 3600}      # про ту саму роботу — не частіше ніж раз на 3 години
            for s in o["sessions"]:
                k = s.get("thread_id") or s.get("session_id"); ago = (NOW - when(s.get("last_activity_at"))) / 60
                if busy(s) and STILL <= ago < 1440 and k not in told: told[k] = NOW; still.append((s.get("title") or "")[:60] + f" ({ago:.0f} хв)")
            st["still"] = told
            save(); n = len(st["busy"])
            out(ev, additionalContext=f"Запобіжник «до {limit} робіт»: зараз у роботі {n}" + (": " + "; ".join(st["busy"].values()) if n else "") +
                (f". Вільних місць {limit - n}." if n < limit else ". Місць немає: нове став у чергу й скажи Павлу його місце.") +
                (" Довго без руху: " + "; ".join(still) + ". Прочитай ці треди зараз: чекають на Павла — так і познач, зависли — знайди причину й зруш (правило 15). Чужого запуску не зупиняй." if still else "") + (" " + BELL if n and st.get("boss") and not awake(st) else ""))
        # PreToolUse: запуск нової роботи
        body = "\n".join(texts(inp))
        q = re.search(r"Понад ліміт:\s*[«\"“](.+?)[»\"”]", body, re.S); bad = ""
        if q:
            want = norm(q[1]); ok = r"понад (ліміт|чотир|п ят|[45])|більше (чотирьох|п яти|[45]|ніж)|не чекай|поза черг|без черг|п ят(а|у|ою) |шост|одразу всі|запускай (все|всі)"
            no = r"найбільше|не більше|до (чотирьох|п яти|[345]|трьох)|а не 3|чому|ігнор|не запускай|не економно"
            for at, w in st.get("words", []):
                w = norm(w); i = w.find(want)
                if len(want) >= 12 and i >= 0 and re.search(ok, want) and not re.search(no, w[max(0, i - 80):i + len(want) + 80]):
                    st.setdefault("started", []).append(["понад ліміт", NOW]); save(); return
            bad = " Наведених слів Павла з дозволом саме перевищити межу я не знайшов: прочитай його повідомлення через read_messages_by_id і наведи дослівно (від 12 знаків, не старше доби)."
        if tool.endswith("start_thread"):
            if NOW - st.get("counted", 0) > 900:
                if NOW - st.get("asked", 0) < 900 and st.get("asked", 0) > st.get("counted", 0) + 1:   # перелік просили, відповіді не розібрали
                    out(ev, additionalContext="Запобіжник «до 4 робіт» не зміг прочитати перелік тредів і пропустив запуск. Порахуй сам; уже 4 (у BORO 5) — постав у чергу.")
                deny("Спершу порахуй, скільки робіт уже йде: виклич list_threads (limit 50, без фільтрів) і повтори запуск. Рахунок діє 15 хвилин.")
            if any(t in st.get("busy", {}) for t in texts(inp)): return   # перезапуск роботи, яка вже займає місце
            run = list(st.get("busy", {}).values()) + [x[0] for x in st.get("started", [])]
        else:
            if tool.endswith("codex__task") and re.search(r"(?i)незалежн\w+ (перевірк|огляд)", body): return
            whose = named(inp) or side(body); c = codex(whose); run = c if tool.endswith("codex__task") else max(c, claude(sid), key=len)
            run = run + [x[0] for x in st.get("started", []) if NOW - x[1] < 60]
        if len(run) >= limit:
            deny(f"Уже йде {len(run)} робіт, межа {limit} (правило 12, Павло 30.12): " + "; ".join(run[:12]) + ". Нове не запускай: постав у чергу й скажи Павлу одним рядком, яке воно за рахунком і після чого почнеться. "
                 "Термінове чи поламане — спершу постав одну з цих робіт на паузу (⏸ на початку назви), онови перелік і запускай. «Роби одразу» межі не знімає. "
                 + ("" if tool.endswith("start_thread") or whose else "Проєкту із завдання не видно, тож пораховано чати всіх: назви сайт у полі project, тоді рахую лише цей проєкт. ") +
                 "Павло прямо дозволив більше — додай у завдання рядок: Понад ліміт: «його дослівні слова»." + bad)
        st.setdefault("started", []).append([str(inp.get("title") or inp.get("name") or "щойно запущена")[:60], NOW])
        if tool.endswith("start_thread"): st["boss"] = True      # головний чат: лише він відповідає за чужий простій
        save()
        if tool.endswith("codex__task"):
            out(ev, additionalContext=f"Чатів Codex уже йде {len(run)} з {limit}. Схожі задачі — разом в один новий чат; після помилки запуску спершу глянь list, щоб не було дубля.")

def report(d, ev, inp):
    if ev == "Stop":
        if d.get("stop_hook_active"): return         # уже раз повернули — не зациклюємось
        t = d.get("last_assistant_message") or ""
    else: t = inp.get("text") or inp.get("message") or ""
    t = t.strip() if isinstance(t, str) else ""
    sent = ev == "PostToolUse"                       # у чаті проєкту хук бачить повідомлення лише одразу після відправки
    def back(why, head="Щойно надіслане повідомлення порушує правило, виправ його зараз же через edit_message"):
        if sent:
            i = re.search(r"cmsg_\w+", " ".join(texts(d.get("tool_response"))))
            out(ev, additionalContext=f"{head} ({i[0] if i else LAST}). " + why)
        if ev == "Stop": print(json.dumps({"decision": "block", "reason": why}, ensure_ascii=False)); sys.exit(0)
        deny(why)
    if t.startswith("\u2705"):                       # «✅ Готово…»: лише з доказом і без «частково»
        item = r"(?i)№\s*\d+.*\b(частково|не всі екрани)\b|^\W*(\d+\W+)?частково\b|\b\d+ (пункт\w* )?частково\b|\bчастково (зроблено|готово|виконано|перенесено)|(зроблено|готово|виконано|перенесено)\W+частково\b"
        half = [x for x in t.splitlines() if re.search(item, x) and not re.search(r"(?<!не )за словом Павла,? \d\d\.\d\d", x)]
        if half: back("Звіт з «✅», а в ньому є «частково»: " + half[0].strip()[:150] + ". Частково — ще не готово (правило 14): дороби, "
                      "або постав мітку 🔄 чи ⚠ і скажи, що лишилось і чому. Якщо слово не про стан роботи, скажи інакше.")
        if not re.search(r"(?im)^\W*(перевірено|перевірив|перевірила|не перевірено)\b", t):
            back("Звіт з «✅» без рядка «Перевірено: …». Перевір результат так, як його побачить Павло "
                 "(новий чат, живий сайт, його пристрій, свіже число), і додай рядок «Перевірено: що, де, чим». "
                 "Не вдалося перевірити — постав мітку ⏳ або ⚠ і рядок «Не перевірено: що й чому».")
        why = []; pairs = [(int(x), int(y)) for s in re.findall(r"(?i)звірено([^\n;]*)", t) if not re.search(r"(?<!не )за словом Павла,? \d\d\.\d\d", s) for x, y in re.findall(r"\b(\d+)\s*(?:з|із|зі|/)\s*(\d+)\b", s)]
        odd = [f"{x} з {y}" for x, y in pairs if x != y]; w = asked(d)
        if odd and not once(d, "n-", t): why.append(f"«Звірено {odd[0]}» — це не все. Дороби решту й напиши рівні числа, або постав мітку 🔄 і скажи, що лишилось. Решту відклав сам Павло — додай «за словом Павла ДД.ММ».")
        elif w and not any(x == y > 0 for x, y in pairs) and not once(d, "z-", w[1]):
            why.append(f"Павло просив «{w[0]}»: це весь зразок і всі місця (правило 10, його найчастіше зауваження 28.12–01.01). Звір кожен елемент і екран зі зразком і додай рядок «Звірено: N з N, де саме» з рівними числами; не все — мітка 🔄 і що лишилось. Цей звіт не про те прохання — лиши як є.")
        live = re.search(r"(?i)\bне\s+(?:перевірен\w*|перевіря\w+|перевірив|перевірила|дивив\w*|дивил\w*)\b[^\n.;]{0,140}?\b(?:наживо|на live|жив\w+ (?:сайт\w*|crm)|на сайті)\b|\bнаживо\s*[:—-]?\s*(?:ще |поки )?не\s+(?:перевір|дивив)\w*", t)
        if live and not once(d, "l-", t): why.append(f"«{live[0].strip()[:120]}» стоїть під «✅», а «Готово» — лише перевірене там, де дивиться Павло (правило 14). Перевір наживо зараз і заміни рядок. Зараз не можна — мітка ⏳ або ⚠ і чого чекаєш. Це про те, чого Павло не просив, — назви саме ту частину й причину.")
        if why: back(" ".join(why))
    if not d.get("tool_name", "").endswith("hearthbot__post_message"): return   # далі лише про повідомлення Павлу в проєкті
    m = re.search(r"(?i)(?<![«\w])(від тебе[^.\n«»]{0,40}\bнічого\b|\bнічого\b[^.\n«»]{0,20} від тебе)[^.\n]{0,30}", t)
    if m: back(f"Прибери «{m[0].strip()}»: Павло просив порожнього не писати, навіть «від тебе нічого» (розділ 2, 29.12). Решту лиши.")
    if len(t) > 300 and re.search(r"(?m)^\W{0,6}\*\*\W{0,4}(Від тебe|Від тебе|Задача|Готово|Зроблено|Уже на сайті|У роботі|Проблем\w+|Нюанси|Як працює|Що зробл\w+)\b", t) \
       and not re.match(r"[\W_]{0,3}(\U0001f504|\u23f3|\u2753|\u26a0|\u2705)", t):
        back("Це звіт із блоками, а перший рядок без мітки стану. Почни рядком «🔄 Працюю / ⏳ Чекаю / ❓ Чекає на тебе / ⚠ Зупинилось / ✅ Готово · «назва задачі»» (розділ 2).")
    if sent and re.match(r"[\W_]{0,3}\u23f3", t) and not once(d, "c-", str(int(NOW // 7200))):      # сам чекає: хтось має перевірити, чи рушило
        out(ev, additionalContext="Ти чекаєш на запуск, випуск чи інший чат. Постав собі нагадування (send_later) на час, коли це вже має скінчитись, або переконайся, що воно є. Прокинувся, а руху немає — одразу знайди причину (правило 15), а не чекай ще.")
    if sent and re.search(r"(?m)^\W{0,4}\u2753", t): back(ASK + "Є серед питань зайве — прибери його з повідомлення й виріши сам; усі потрібні — лиши як є.", "У щойно надісланому повідомленні є питання")

def asked(d):                                        # чи просив Павло в цьому чаті за добу «всюди», «усі фішки», «як у BORO»: [влучне слово, усе повідомлення]
    try: st = json.load(open(H + "/.claude/pavlo-varta/" + re.sub(r"[^\w.-]", "_", str(d.get("session_id") or "x"))[:120] + ".json", encoding="utf-8"))
    except (OSError, ValueError): return
    for at, w in reversed(st.get("words", [])):
        m = re.search(r"(?i)\b(всюди|усюди|скрізь|(всі|усі)\W+(ці\W+)?(фішки|таблиц\w+|розділ\w+|екран\w+|модул\w+)|як (у|в|на)\W+(зразку|boro|боро|heats|хедсі|макеті)|за зразком)\b", w)
        if m and NOW - at < 86400: return [m[0], w]

def clock(d):                                        # роботи йдуть, а головний чат засинає: хто прокинеться, якщо замовкнуть усі? (Павло, 30.12: «Склад» простояв півтори години)
    if d.get("stop_hook_active"): return
    path = H + "/.claude/pavlo-varta/" + re.sub(r"[^\w.-]", "_", str(d.get("session_id") or "x"))[:120] + ".json"
    if not os.path.exists(path): return
    with open(path + ".lock", "w") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX); st = json.load(open(path, encoding="utf-8")); going = list(st.get("busy", {}).values()) + [x[0] for x in st.get("started", [])]
        seen = max([st.get("counted", 0)] + [x[1] for x in st.get("started", [])])
        if not st.get("boss") or not going or NOW - seen > 12 * 3600 or awake(st) or NOW - st.get("rang", 0) < 2400: return
        st["rang"] = NOW
        with open(path + ".new", "w", encoding="utf-8") as f: json.dump(st, f, ensure_ascii=False)
        os.replace(path + ".new", path)
    print(json.dumps({"decision": "block", "reason": f"Робіт іде {len(going)} (" + "; ".join(going[:4]) + "), а нагадування за годинником немає: замовкнуть усі — простою ніхто не помітить (правило 15). " + BELL + " Павлові про це не пиши."}, ensure_ascii=False)); sys.exit(0)
awake = lambda st: any(NOW < x <= NOW + 5400 for x in st.get("bells", []))      # чи прокинеться цей чат сам найближчі півтори години
BELL = "Постав send_later на 50 хвилин із текстом «Годинник: виклич list_threads, подивись, що стоїть; роботи ще йдуть — постав наступне нагадування». Інструмента немає — закінчуй хід."
def bell(inp):                                       # на коли поставлено нагадування
    if inp.get("delay_minutes"): return NOW + 60 * float(inp["delay_minutes"])
    at = str(inp.get("at") or ""); z = re.search(r"\[([\w/+-]+)\]$", at)
    if not z: return when(at)
    from zoneinfo import ZoneInfo
    return datetime.fromisoformat(at[:z.start()]).replace(tzinfo=ZoneInfo(z[1])).timestamp()

def release(d, inp):                                 # злиття PR: чи не зникло щось з екранів і чи порівняно суми. У HEATS те саме робить його випуск
    cmd = inp.get("command") if isinstance(inp.get("command"), str) else " ".join(texts(inp.get("command")))
    kept = []                                        # текст у лапках не команда: ховаємо під номером, щоб повернути, якщо це шлях
    def hide(q): kept.append(q[0][1:-1]); return kept[-1] if re.fullmatch(r"[\w./~-]*", kept[-1]) else f"\ue000{len(kept) - 1}\ue000"
    bare = re.sub(r"\"[^\"]*\"|\x27[^\x27]*\x27", hide, cmd or "")
    m = re.search(r"(?:^|[;&|\n(]|\b(?:ba)?sh )\s*(?:\w+=\S*\s+)*(?:\S*/)?(?:pr-wait\.sh|gh pr merge)\s+(?![^;&|\n]*--(?:no-merge|check-deploy))(?:--?[a-z][\w-]*\s+)*(\d+)\b|\bgh api\b(?=[^;&|\n]*\bPUT\b)[^;&|\n]*\bpulls/(\d+)/merge\b", bare)
    if not m: return
    n = m[1] or m[2]; cwd = str(d.get("cwd") or os.getcwd()); head = bare[:m.start() + 1]
    lost = lambda: out("PreToolUse", additionalContext=f"Запобіжник випуску не визначив теку проєкту для PR {n}, тож цього злиття не перевірив. Глянь сам: чи не зникла кнопка, фільтр чи колонка без пояснення і чи є в описі «Було / стало», коли змінено суми. Щоб перевірив він, злий із теки проєкту: cd /повний/шлях && …")
    while (cut := re.sub(r"\([^()]*\)", "", head)) != head: head = cut      # cd у закритих дужках на злиття не діє
    for c in re.finditer(r"(?:^|[;&|\n({])\s*cd(?:[ \t]+--)?(?:[ \t]+((?:\\.|[^\s;&|()<>\\])+))?(?=[\s;&|)<>]|$)", head):
        to = re.sub(r"\\(.)", r"\1", re.sub("\ue000(\\d+)\ue000", lambda k: kept[int(k[1])], c[1] or "~")); to = re.sub(r"^\$(HOME\b|\{HOME\})", "~", to)
        cwd = os.path.join(cwd, os.path.expanduser(to))
    if not os.path.isdir(cwd): lost()
    def go(*a): return subprocess.Popen(a, cwd=cwd, start_new_session=a[-1].startswith("+refs/"), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env={**os.environ, "GIT_TERMINAL_PROMPT": "0", "GH_PROMPT_DISABLED": "1"})
    def got(p, left):
        try: o = p.communicate(timeout=max(0.1, left))[0]; return o.strip() if p.returncode == 0 else None
        except subprocess.TimeoutExpired:            # завантаження не вбиваємо: лишило б shallow.lock і зламало всі наступні git fetch. Дійде саме, наступна перевірка буде швидка
            if not p.args[-1].startswith("+refs/"): p.kill()
            return None
    t0 = time.monotonic(); left = lambda: 6 - (time.monotonic() - t0)
    top = got(go("git", "rev-parse", "--show-toplevel"), 1); tool = os.environ.get("VARTA_VYPUSK") or H + "/.claude/skills/pavlo-code/vypusk.mjs"
    url = got(go("git", "remote", "get-url", "origin"), 1) or ""; slug = re.search(r"([\w.-]+/[\w.-]+?)(?:\.git)?/?$", url)
    if not top: lost()
    if not slug or os.path.exists(top + "/scripts/znyklo.mjs") or not os.path.isdir(top + "/src") or not os.path.exists(tool): return
    asked_repo = re.search(r"repos/([\w.-]+/[\w.-]+)/pulls/", m[0])
    if asked_repo and asked_repo[1].lower() != slug[1].lower(): lost()
    tools = H + "/\u0441loud/.tools"; gh = tools + "/bin/gh" if os.path.exists(tools + "/bin/gh") else "gh"
    if os.path.isdir(tools + "/gh-config"): os.environ.setdefault("GH_CONFIG_DIR", tools + "/gh-config")
    a = go(gh, "api", f"repos/{slug[1]}/pulls/{n}"); shallow = ["--deepen=100"] if got(go("git", "rev-parse", "--is-shallow-repository"), 1) == "true" else []
    b = go("git", "-c", "http.lowSpeedLimit=1000", "-c", "http.lowSpeedTime=20", "fetch", "-q", *shallow, "--no-write-fetch-head", "origin", "+refs/heads/main:refs/varta/main", f"+refs/pull/{n}/head:refs/varta/pr")
    pr = got(a, left()); ready = got(b, left())
    late = lambda: out("PreToolUse", additionalContext="Запобіжник випуску не зміг прочитати PR за відведений час і пропустив злиття. Глянь сам: чи не зникла кнопка, фільтр чи колонка без пояснення і чи є в описі «Було / стало», коли змінено суми.")
    if pr is None or ready is None: late()
    try: r = subprocess.run(["node", tool, "refs/varta/main", "refs/varta/pr", top], cwd=top, input=json.loads(pr).get("body") or "", capture_output=True, text=True, timeout=max(1, left() + 2.5))
    except subprocess.TimeoutExpired: late()
    if r.returncode not in (0, 1) or r.returncode == 1 and not r.stdout.strip(): raise RuntimeError((r.stderr or "vypusk.mjs").strip()[-200:])
    if r.returncode == 0 or once(d, "v-", slug[1] + n): return
    deny(f"Перед злиттям PR {n} бракує пояснень.\n{r.stdout.strip()}\nТермінове або хибна тривога — повтори ту саму команду, вона пройде.")

ASK = ("Перевір питання до Павла (правило 11; Павло, 30.12: «менше питати мене, тільки важливе»). Лишай, тільки якщо це: дозвіл із розділу 9; як рахувати гроші чи хто що бачить; "
       "пароль, код, його гроші чи фізична дія, якої ти не можеш зробити; зміна задуму чи справді різна робота. Тестові дані, натиснути кнопку, спосіб, назву, порядок виріши сам і назви у звіті. ")
def once(d, kind, text):                             # чи вже повертали це саме; уперше запам’ятовує
    f = H + "/.claude/pavlo-varta/" + kind + hashlib.sha256((str(d.get("session_id")) + text).encode()).hexdigest()[:16]
    if os.path.exists(f): return True
    os.makedirs(os.path.dirname(f), exist_ok=True); open(f, "w").close()
def question(d, ev, inp):                            # перше надсилання картки повертаємо на самоперевірку, те саме вдруге проходить
    q = json.dumps(inp.get("question") or inp.get("questions") or inp, ensure_ascii=False, sort_keys=True)
    if once(d, "q-", q): return
    if ev == "PreToolUse": deny(ASK + "Вирішити може лише він — повтори той самий виклик, він пройде.")
    out(ev, additionalContext=ASK + "Картку вже надіслано: зайва — забери її через close_decision і виріши сам.")

def task(d, inp):                                    # конектор сам вкладає правила сайту з поля project; без нього чат правил не бачить (30.12: 290 сеансів із 290)
    body = "\n".join(texts(inp))
    if str(inp.get("project") or "").strip() or "AGENTS.md" in body or once(d, "t-", body): return
    deny("У завданні немає правил проєкту: чат Codex стартує зі спільної теки й сам їх не бачить. Заповни поле project: boro, heats або повний шлях до робочої копії. Тоді конектор сам укладе свіжі правила повністю. "
         "Робота без проєкту або продовження того самого чату — повтори той самий виклик, він пройде.")

def memory(d, tool, inp):                            # слова «завжди», «всюди» лягають у пам’ять одного проєкту — решта їх не побачить (Павло, 30.12, 18:16)
    if tool.endswith("memory_write") and inp.get("if_version") != "new": return      # перезапис цілого файлу: там і старі правила
    old = inp.get("old_str") or ""; new = "\n".join(x for x in str(inp.get("new_str") or inp.get("content") or "").splitlines() if x not in old)
    m = re.search(r"(?i)головн\w+ правил|завжди|всюди|усюди|в усіх проєктах|standing rule|pavlo rule|\balways\b|\beverywhere\b|all (his )?projects", new)
    if not m or re.search(r"(?i)лише (для )?ц(ього|ей|ьому) проєкт|this project only|ai-rules|global rules|osnova|основ\w+ 1", new) or once(d, "m-", new): return
    deny(f"У записі є «{m[0]}». Це слово Павла для всіх проєктів? Тоді запиши його в головні правила (скіл pavlo-rules-update) чи в «Основу 1» (скіл osnova-1), а тут лиши рядок із позначкою «ai-rules» або «Основа 1»: пам’ять проєкту інші не бачать. "
         "Лише для цього проєкту — додай «лише цей проєкт». Не правило Павла — повтори той самий виклик, він пройде.")

def where(d, tool, inp):                             # Мак: нова робота йде туди, де вільно (Павло, 30.12, 23:59). Межі — у mac/misce.py, одні для всіх
    if (os.environ.get("VARTA_OS") or os.uname().sysname) != "Darwin" or inp.get("target") in ("cloud", "ssh"): return
    m = os.environ.get("VARTA_MISCE") or H + "/\u0441loud/.tools/ai-source/mac/misce.py"; why = []
    try: place, said = subprocess.run([sys.executable, "-I", "-X", "utf8", m], capture_output=True, text=True, timeout=5).stdout.strip().split("\t")
    except (OSError, ValueError, subprocess.SubprocessError): place = said = ""
    if place == "hmara": why.append("Мак завантажений (" + said + ")")
    if tool.endswith("codex__task"):
        try: c = json.load(open(H + "/.local/share/ai-hub/limits.json", encoding="utf-8"))["codex"]; used = max(c.get("weeklyPercent") or 0, c.get("usedPercent") or 0) if (c.get("resetsAt") or 0) > NOW * 1000 else 0
        except (OSError, ValueError, KeyError, TypeError, AttributeError): used = 0
        if used >= 90: why.append(f"у Codex використано {used:.0f} % ліміту, решту лишаємо на розпочате")
    if not why or once(d, "w-", "\n".join(texts(inp))): return
    deny("; ".join(why)[:1].upper() + "; ".join(why)[1:] + ". Нову роботу почни в хмарі: задача для Claude Duet, або чат Claude в хмарі (start_session з target \"cloud\", у проєкті start_thread без пристрою). Хмари Codex не бери: ліміт у неї той самий. "
         "Потрібен саме Мак (випуск, його програми, розпочата тут тека) — повтори той самий виклик, він пройде.")

DUET = 1799481540                                    # 09.01.2027, 09:59 за Києвом: безкоштовний Duet скінчився, далі мовчимо (міняєш дату — і в pavlo-codex)
ALL = re.compile(r"(?i)^(весь|увесь|всі|усі|всюди|усюди|скрізь)\b")
def zone(inp):                                       # що робота міняє: рядок «Міняє: …» → перелік; «нічого», «лише читає» → порожньо; рядка немає → None
    m = re.search(r"(?im)(?:^|[\s*_])(?:міняє|змінює)[*_]*\s*:[*_]*\s*(.+?)(?:\.\s|\.?$)", "\n".join(texts(inp)))
    if not m: return None
    if re.match(r"(?i)\W*(нічого|ніщо|лише (чита|дивит|досліджу|перевір)|немає)", m[1]): return []
    z = [re.sub(r"[«»\"“”`*_]|\([^)]*\)", "", x).split(":")[0].strip(" .\t").lower() for x in re.split(r"[,;]", m[1])]
    return [x for x in z if len(x) > 2]
def same(a, b):                                      # той самий розділ: рівні, «склад» і «склад рух», тека й файл у ній, «всюди» і будь-що
    for x in a:
        for y in b:
            s, l = sorted((x, y), key=len)
            if ALL.match(x) or ALL.match(y) or s == l or l.startswith(s.rstrip("/")) and l[len(s.rstrip("/"))] in " /": return l
def zones(d, change=None):                           # хто що міняє в роботах, запущених із цього чату
    path = H + "/.claude/pavlo-varta/" + re.sub(r"[^\w.-]", "_", str(d.get("session_id") or "x"))[:120] + ".json"
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".lock", "w") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        try: st = json.load(open(path, encoding="utf-8"))
        except (OSError, ValueError): st = {}
        if change:
            st["zones"] = {**{k: v for k, v in st.get("zones", {}).items() if NOW - v[0] < 14 * 86400}, **change}
            with open(path + ".new", "w", encoding="utf-8") as f: json.dump(st, f, ensure_ascii=False)
            os.replace(path + ".new", path)
        return st
def who(d, tool, inp):                               # хто бере роботу й що вона міняє: порядок чати читали, а в мить запуску забували (Павло, 01.01.2027, 17:13 і 19:10)
    body = "\n".join(texts(inp)); bare = re.sub(r"(?i)(claude )?duet\W{1,4}(кошти )?api\b|(→|->)\s*codex\b|\bcodex\s*(→|->)", "", body)
    said = NOW > DUET or re.search(r"(?i)\b(duet|дует)", bare); st = zones(d)
    if tool.endswith("update_progress_checklist"):   # план у самому треді: раз на розмову й лише про помітну роботу
        t = str(inp.get("text") or "")
        if said or len(re.findall(r"(?m)^\s*[\u2713\u2731\u25cb]", t)) < 4 or not re.search(r"(?m)^\s*\u25cb", t) or once(d, "d-", "план"): return
        out("PostToolUse", additionalContext="У плані немає Claude Duet, а порядок такий: Duet → кошти API → Codex → Claude (Павло, 30.12 і 01.01). Виріши зараз: яку частину (дослідження, код, тести, перевірка) віддати документом «Duet · чекає · …» за скілом pavlo-codex; чого Duet не бере — Codex. Додай це кроком. Не дати нічого — теж рішення: назви причину у звіті.")
    if re.search(r"(?i)незалежн\w+ (перевірк|огляд)|термінов", body) or any(x in st.get("busy", {}) for x in texts(inp)): return   # і віднова роботи, яка вже йде
    z = zone(inp); codex = tool.endswith("codex__task"); need = []
    if not said: need.append("«Duet: яку частину бере» (документ «Duet · чекає · …», скіл pavlo-codex) або «Duet: не бере, бо …»")
    if not codex and not re.search(r"(?i)\b(codex|кодекс)", bare) and (NOW > DUET or not said or re.search(r"(?i)\b(duet|дует)\b[^\n.;]{0,40}?\bне\s", bare)):
        need.append("«Codex: яку частину бере» або «Codex: не бере, бо …»: код, якого не взяв Duet, пише він, а Claude лише тоді, коли в Codex немає ліміту чи доступу")
    if z is None: need.append("«Міняє: які екрани, розділи чи файли» або «Міняє: нічого»")
    if need and not once(d, "d-", body):
        deny("Бракує в завданні: " + "; ".join(need) + ". Порядок: Claude Duet → кошти API → Codex → Claude (Павло, 30.12 і двічі 01.01). Допиши й повтори. Термінове — просто повтори той самий виклик, він пройде.")
    thread = tool.endswith("start_thread"); near = str(inp.get("project") or inp.get("cwd") or ""); me = hashlib.sha256(body.encode()).hexdigest()[:16]
    for k, (at, name, his, place) in st.get("zones", {}).items():
        live = k in st.get("busy", {}) or NOW - at < (900 if k.startswith("cmsg_") else 3 * 3600); hit = live and k != me and place == near and same(z or [], his)
        if hit and not once(d, "s-", body):
            deny(f"Той самий розділ уже міняє інша робота: «{name}» ({hit}). Дві роботи водночас його не правлять (правило 12, Павло 01.01). Об’єднай із нею, постав нову в чергу після неї або поділи так, щоб не перетинались, і познач це в рядку «Міняє: …». Перетин лише на словах — повтори той самий виклик, він пройде.")
    if z and not thread: zones(d, {me: [NOW, str(inp.get("title") or inp.get("name") or body)[:60], z, near]})
def started(d, inp):                                 # тред запущено: запам’ятати його розділи за номером
    k = re.search(r"\bcmsg_\w+", " ".join(texts(d.get("tool_response")))); z = zone(inp)
    if k and z: zones(d, {k[0]: [NOW, str(inp.get("title") or "")[:60], z, str(inp.get("project") or inp.get("cwd") or "")]})

def full(cmd):                                       # чи це повний прогін усіх тестів, а не вибраних
    cmd = re.sub(r"\"[^\"]*\"|\x27[^\x27]*\x27", " Q ", cmd); cmd = re.sub(r"\d?>>?\s*(&\d|\S+)", " ", cmd)
    for x in re.split(r"[;&|\n()]+", cmd):
        x = re.sub(r" (--prefix|--dir|--cwd|-C)[ =]\S+", "", " ".join(x.split()))      # тека — ще не вибір тестів
        if re.search(r"(^| )(npm|pnpm|yarn) (run )?(test|verify|test:all)( --)?( --\S+)*$", x): return x
        if re.search(r"(^| )(playwright test|vitest( run)?|node --test)( --\S+( (on|off|list|line|dot|\d+))?)*$", x): return x
        if re.search(r"ui-check/(run|live)\.mjs", x) and "--only" not in x: return x
def pictures(d, inp):                                # огляд знімків: після п’ятого за пів години нагадуємо віддати решту Sonnet (Павло, 01.01.2027, 23:05: «робимо пробу й, якщо вийде, вмикаємо»)
    if d.get("agent_id") or "subagents" in str(d.get("transcript_path") or "").split(os.sep) or not re.search(r"(?i)\.(png|jpe?g|webp)$", str(inp.get("file_path") or "")): return
    f = H + "/.claude/pavlo-varta/" + re.sub(r"[^\w.-]", "_", str(d.get("session_id") or "x"))[:120] + ".znimky"
    os.makedirs(os.path.dirname(f), exist_ok=True)
    try: seen = [float(x) for x in open(f, encoding="utf-8").read().split()]
    except (OSError, ValueError): seen = []
    told = [x for x in seen if x < 0 and NOW + x < 3 * 3600]; seen = [x for x in seen if x > 0 and NOW - x < 1800] + [NOW]; say = len(seen) >= 5 and not told
    with open(f, "w", encoding="utf-8") as o: o.write(" ".join(map(str, told + ([-NOW] if say else seen))))
    if say: out("PostToolUse", additionalContext="Уже п’ятий знімок за пів години. Огляд багатьох екранів робить не Opus: спершу програма (огляд правилами), далі субагент на Sonnet за списком зі скіла pavlo-design, «Багато екранів», а ти дивишся лише позначене ним і 1–2 головні екрани. Якщо це не огляд, працюй далі.")
def heavy(d, inp):                                   # Мак: повний прогін лише коли він вільний
    if (os.environ.get("VARTA_OS") or os.uname().sysname) != "Darwin": return
    x = full(inp.get("command") if isinstance(inp.get("command"), str) else " ".join(texts(inp.get("command"))))
    if not x: return
    load, cpu = map(float, os.environ["VARTA_LOAD"].split("/")) if os.environ.get("VARTA_LOAD") else (os.getloadavg()[0], os.cpu_count() or 8)
    if load < cpu * 0.7: return
    deny(f"Мак зараз зайнятий (навантаження {load:.0f} на {cpu:.0f} ядер), а «{x[:80]}» — повний прогін усього проєкту. Павло (30.12): швидко перевіряємо лише змінене, повний — у кінці, коли Мак вільний. "
         "Запусти тести зміненого й пов’язаного (назви файли; гроші, права й база — усі їхні тести). Повний набір перед злиттям однаково проганяє перевірка PR, або повтори цю команду, коли навантаження спаде.")

try: d = json.load(sys.stdin)
except Exception: sys.exit(0)
ev = d.get("hook_event_name", ""); tool = d.get("tool_name") or ""; inp = d.get("tool_input") or {}
start = re.search(r"__(start_thread|start_session|create_session)$|codex__task$", tool)
RUN = r"^mcp__memory__memory_(write|append|str_replace)$|^mcp__.+__(start_thread|start_session|create_session|list_threads|request_decision)$|^mcp__codex__task$|^(SendMessage|AskUserQuestion|Bash|shell|exec_command|local_shell)$|^mcp__hearthbot__post_message$"
SEEN = r"^Read$|^mcp__.+__(list_threads|read_project_chat|read_thread|read_messages_by_id|post_message|request_decision|update_progress_checklist|send_later|start_thread)$"
if tool and (ev == "PreToolUse" and not re.search(RUN, tool) or ev == "PostToolUse" and not re.search(SEEN, tool)): sys.exit(0)   # плагін кличе ширше
def twice():                                         # той самий виклик бачать і налаштування, і плагін: відповідає перший
    i = d.get("tool_use_id")
    if not i or ev not in ("PreToolUse", "PostToolUse"): return False
    v = H + "/.claude/pavlo-varta/u"; os.makedirs(v, exist_ok=True)
    for f in glob.glob(v + "/*"):
        try:
            if NOW - os.path.getmtime(f) > 600: os.remove(f)
        except OSError: pass
    try: os.close(os.open(v + "/" + ev + hashlib.sha256(str(i).encode()).hexdigest()[:20], os.O_CREAT | os.O_EXCL)); return False
    except FileExistsError: return True
try:
    if twice(): sys.exit(0)
    if tool in ("Bash", "shell", "exec_command", "local_shell"):
        if ev == "PreToolUse": heavy(d, inp); release(d, inp)
    elif tool == "Read": pictures(d, inp)
    elif tool == "AskUserQuestion" or tool.endswith("__request_decision"): question(d, ev, inp)
    elif tool.startswith("mcp__memory__"): memory(d, tool, inp)
    elif tool.endswith("update_progress_checklist"): who(d, tool, inp)
    elif ev == "PostToolUse" and tool.endswith("start_thread"): started(d, inp)
    elif ev == "PostToolUse" and tool.endswith("__post_message"): report(d, ev, inp)
    elif ev in ("UserPromptSubmit", "PostToolUse") or start or tool.endswith("list_threads"):
        if start and ev == "PreToolUse": who(d, tool, inp)
        if tool.endswith("codex__task") and ev == "PreToolUse": task(d, inp)
        if re.search(r"codex__task$|__(start|create)_session$", tool) and ev == "PreToolUse": where(d, tool, inp)
        works(d, ev, tool, inp)
    else:
        report(d, ev, inp)
        if ev == "Stop": clock(d)
except Exception as e:                               # зламався сам запобіжник: роботу не спиняємо, але кажемо
    if start: out(ev, additionalContext=f"Запобіжник «до 4 робіт» дав збій ({type(e).__name__}) і пропустив запуск. Порахуй роботи сам і скажи про збій.")
    if tool in ("Bash", "shell", "exec_command", "local_shell") and not isinstance(e, subprocess.TimeoutExpired): out(ev, additionalContext=f"Запобіжник випуску дав збій ({type(e).__name__}: {str(e)[:150]}) і пропустив команду. Глянь сам, чи не зникло щось з екрана, і скажи про збій.")
'
fi
hooks_on() {
  python3 -I - "$1" <<'P'
import json, os, sys, tempfile
G = sys.argv[1]; p = os.path.expanduser("~/.claude/settings.json")
try: d = json.load(open(p, encoding="utf-8")) if os.path.exists(p) else {}
except ValueError: sys.exit(0)   # зіпсований файл не чіпаємо
h = d.setdefault("hooks", {}); before = json.dumps(d)
RUN = "start_thread|start_session|create_session|list_threads|request_decision"
MAC = "|Bash"   # повні прогони стережемо лише на Маку, злиття PR — усюди
for ev, m in (("Stop", None), ("UserPromptSubmit", None),
              ("PreToolUse", f"^(mcp__hearthbot__post_message|SendMessage|AskUserQuestion{MAC}|mcp__.+__({RUN})|mcp__codex__task|mcp__memory__memory_(write|append|str_replace))$"),
              ("PostToolUse", "^(Read|mcp__.+__(list_threads|read_project_chat|read_thread|read_messages_by_id|post_message|request_decision|update_progress_checklist|send_later|start_thread))$")):
    g = h.setdefault(ev, [])
    e = next((x for x in g if any(y.get("command") == G for y in x.get("hooks", []))), None)
    if e is None: e = {"hooks": [{"type": "command", "command": G, "timeout": 10}]}; g.append(e)
    if m: e["matcher"] = m
if json.dumps(d) != before:
    fd, t = tempfile.mkstemp(dir=os.path.dirname(p))
    with os.fdopen(fd, "w", encoding="utf-8") as f: json.dump(d, f, ensure_ascii=False, indent=2)
    if os.path.exists(p): os.chmod(t, os.stat(p).st_mode & 0o777)
    os.replace(t, p); print("added")
P
}
[ "$1" = hooks ] && { hooks_on "${2:-bash \"\$HOME/.claude/pavlo-sync.sh\" guard}"; exit 0; }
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
MODE="$1"; EV="$2"; IN=""; SST="$C/pavlo-skills.state"
[ "$MODE" = hook ] && [ ! -t 0 ] && IN="$(cat)"
# Той самий хук можуть запустити і середовище, і плагін: працюють по черзі, другий бачить, що текст уже показано.
# Головний чат проєкту не запускає сценарію середовища, лише плагін: запобіжники вписуємо звідси для тредів, а в головному чаті їх кличе сам плагін (hooks/guard.sh).
[ "$MODE" = hook ] && hooks_on 'bash "$HOME/.claude/pavlo-sync.sh" guard' >/dev/null 2>&1
L="$C/.pavlo-lock"; [ "$MODE" = skills ] && L="$C/.pavlo-lock-skills"
MINE=""
lock() {   # чекає до 8 с; замок убитого процесу знімає одразу
  local i p
  for i in $(seq 1 16); do
    mkdir "$1" 2>/dev/null && { MINE="$1"; echo $$ > "$1.pid"; return 0; }
    p="$(cat "$1.pid" 2>/dev/null)"
    if { [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null; } || [ -n "$(find "$1" -maxdepth 0 -mmin +3 2>/dev/null)" ]; then rmdir "$1" 2>/dev/null; continue; fi
    [ "$MODE" = skills ] && return 1
    sleep 0.5
  done
  return 1
}
unlock() { [ -n "$MINE" ] && { rm -f "$MINE.pid"; rmdir "$MINE" 2>/dev/null; MINE=""; }; }
lock "$L" || [ "$MODE" != skills ] || exit 0
get() { local u="$1?t=$(date +%s)"
  curl -fsS --connect-timeout 3 --max-time "${3:-6}" "$B/$u" -o "$2" 2>/dev/null || { [ -n "$B2" ] && curl -fsS --connect-timeout 3 --max-time "${3:-6}" "$B2/$u" -o "$2" 2>/dev/null; }; }
T="$(mktemp -d "${TMPDIR:-/tmp}/pavlo.XXXXXX")"; trap 'rm -rf "$T"; unlock' EXIT
printf '%s' "$IN" > "$T/in"
# raw.githubusercontent.com тримає стару копію до 5 хв і на ?t= не зважає (заміряно 30.12). Тому питаємо в git номер останнього коміту
# й беремо файли саме за ним: такої адреси в кеші ще немає. Не відповів — звичайна адреса main, лише повільніше.
fresh() {
  local s; s="$(curl -fsS --connect-timeout 2 --max-time 3 "https://github.com/velmatveev-stack/ai-rules-public/info/refs?service=git-upload-pack" -o "$T/refs" 2>/dev/null \
    && LC_ALL=C tr -d '\000' < "$T/refs" | LC_ALL=C sed -n 's/^....\([0-9a-f]\{40\}\) refs\/heads\/main$/\1/p' | head -1)"
  [ ${#s} = 40 ] && B="${B%/main}/$s"
}

# Текст правил у розмову. Межа Claude Code для одного хука — 10 000 знаків (довше він замінює уривком).
say() {
  [ "$MODE" = hook ] && [ -n "$EV" ] || return 0
  python3 -I - "$EV" "$C" "$ST" "$HAD" "$OFF" "$T/in" <<'P'
import hashlib, json, os, re, sys, time
ev, c, st, had, off, inp = sys.argv[1:7]
def read(p):
    try: return open(p, encoding="utf-8").read()
    except OSError: return ""
try: d = json.loads(read(inp) or "{}")
except ValueError: d = {}
rules = read(c + "/CLAUDE.md")
if not rules.startswith("# Глобальні правила Павла"): rules = ""
m = re.search(r"(?m)^version=(.+)$", read(st)); version = m[1] if m else "невідома"
seen = os.path.join(c, "pavlo-seen", re.sub(r"[^\w.-]", "_", str(d.get("session_id") or "без-номера"))[:120])
note = " Чи є новіша, перевірити не вдалося: немає зв'язку." if off == "1" else ""
now = hashlib.sha256((version + rules).encode()).hexdigest() if rules else "немає"
before, _, last = read(seen).partition(" ")   # що показано й з якої нагоди
source = str(d.get("source") or "") if ev == "SessionStart" else ""
twin = last == source and os.path.exists(seen) and time.time() - os.path.getmtime(seen) < 20   # другий хук тієї ж миті
again = source in ("compact", "clear") and not twin   # старий текст із розмови вже зник
if before == now and not again: sys.exit(0)
body = "\n".join(x for x in rules.splitlines() if not x.startswith("> Для хмарних чатів"))
if not rules:
    text = ("Головні правила Павла НЕ завантажились (немає зв'язку з їхньою копією). Почни відповідь рядком "
            "«⚠ Головні правила не завантажились» і працюй обережно: українською, просто, без незворотних дій.")
elif had == "1" and ev == "SessionStart" and source in ("startup", "resume") and not before:
    text = (f"Діють головні правила Павла, версія {version}, з ~/.claude/CLAUDE.md. Якщо їхнього тексту немає у твоєму "
            "контексті, прочитай цей файл повністю до першої відповіді.")
else:
    head = "Павло оновив головні правила: ця версія замінює попередню." if before and not again and before != "немає" else \
           "Головні правила Павла. Вони діють у кожній відповіді цього чату, від першої."
    text = (f"{head} Версія {version}.{note} Скіли з таблиці — у ~/.claude/skills/<назва>/SKILL.md.\n\n{body}")
    if len(text) > 9800:
        text = f"{head} Версія {version}.{note} Прочитай ~/.claude/CLAUDE.md повністю до першої відповіді й дій за ним."
os.makedirs(os.path.dirname(seen), exist_ok=True)
with open(seen, "w", encoding="utf-8") as f: f.write(f"{now} {source}")
print(json.dumps({"hookSpecificOutput": {"hookEventName": ev, "additionalContext": text}}, ensure_ascii=False))
P
}
HAD=0; OFF=0

# Маніфест: короткі хеші правил, скілів і цього скрипта (один маленький запит на кожне повідомлення).
# Мережа щойно не відповіла — хвилину не чекаємо на неї знову в кожному повідомленні.
if [ "$MODE" = hook ] && [ -n "$(find "$C/.pavlo-offline" -maxdepth 0 -mmin -1 2>/dev/null)" ]; then OFF=1; say; exit 0; fi
fresh
if ! get manifest.txt "$T/m" || ! grep -q '^rules=' "$T/m"; then touch "$C/.pavlo-offline"; OFF=1; say; exit 0; fi
rm -f "$C/.pavlo-offline"
h12() { sha256sum "$1" | cut -c1-12; }
val() { sed -n "s/^$1=//p" "$T/m" | head -1; }
old() { sed -n "s/^$1=//p" "$ST" 2>/dev/null | head -1; }

if [ "$MODE" != skills ]; then
[ -s "$C/CLAUDE.md" ] && [ "$(val rules)" = "$(old rules)" ] && HAD=1   # Claude Code сам прочитав цей файл на старті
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
      cat "$T/n" >> "$T/r"; mv "$T/r" "$C/CLAUDE.md"
    else sed -i '/^rules=/d' "$T/m"; fi   # застаріла копія з кешу — спробуємо наступного разу
  else
    sed -i '/^rules=/d' "$T/m"    # не вийшло — спробуємо наступного разу
  fi
fi
grep -q '^rules=' "$T/m" || { sed -i '/^version=/d' "$T/m"; grep '^version=' "$ST" >> "$T/m" 2>/dev/null; }   # лишилась стара
cp "$T/m" "$ST"
fi

# 3. Скіли (архів без важких Mac-скілів). Перезаписує лише скіли з набору, чужі не чіпає.
if [ "$MODE" = hook ]; then
  say
  [ "$(val skills)" = "$(cat "$SST" 2>/dev/null)" ] || { (trap "" HUP; exec $(command -v setsid) bash "$ME" skills) >/dev/null 2>&1 </dev/null & }
  exit 0
fi
if [ "$MODE" != skills ]; then unlock; for i in 1 2 3 4 5 6; do lock "$C/.pavlo-lock-skills" && break; done; fi   # install: не разом із фоном
if [ "$(val skills)" != "$(cat "$SST" 2>/dev/null)" ]; then
  if get skills.tgz.b64 "$T/k.b64" 60 && base64 -d < "$T/k.b64" > "$T/k.tgz" 2>/dev/null \
     && mkdir -p "$T/k" && tar -xzf "$T/k.tgz" -C "$T/k" 2>/dev/null \
     && [ "$(cat "$T/k/.version" 2>/dev/null || val skills)" = "$(val skills)" ]; then   # стара копія з кешу: спробуємо наступного разу
    for d in "$T"/k/*/; do n="$(basename "$d")"; rm -rf "${S:?}/$n"; cp -R "$d" "$S/$n"; done
    sed -i 's/^disable-model-invocation: *true$/disable-model-invocation: false/' "$S"/*/SKILL.md 2>/dev/null
    val skills > "$SST"
  fi   # не вийшло — спробуємо наступного разу
fi
# 3б. Superpowers уже є як плагін акаунта (superpowers:…) — наші копії без префікса подвоювали б скіли.
for d in "$C"/plugins/synced/*/*/skills/using-superpowers; do
  [ -d "$d" ] || continue
  for s in "$(dirname "$d")"/*/; do n="$(basename "$s")"; [ -f "$S/$n/SKILL.md" ] && rm -rf "${S:?}/$n"; done
  break
done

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
d.setdefault("skillListingBudgetFraction", 0.08)   # інакше частина описів скілів не влазить у перелік
json.dump(d, open(p, "w"), ensure_ascii=False, indent=2)
P
  hooks_on 'bash "$HOME/.claude/pavlo-sync.sh" guard' >/dev/null
  echo "rules: $(wc -l < "$C/CLAUDE.md" 2>/dev/null) рядків; skills: $(ls "$S" | wc -l)"
  exit 0
fi
exit 0
