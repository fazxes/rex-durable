--[[
rex-durable: keep the programs in your Rex tabs across server restarts and
reboots.

Rex saves your sessions, tabs, and splits when its server stops, and brings
them back when it starts again. The programs that were running in them don't
come back: every tab returns as an empty shell. rex-durable remembers what was
running in each tab and puts it back after a restart:

  * fx, Claude Code, Codex, pi and explicitly restored Rovo CLI chats reopen.
  * Any other program is typed at the prompt but not run. You press Enter.
  * Plain shells are left alone.

Run it as a service with install.sh, or by hand:

  rex do durable.lua --all                        watch, save, and restore
  rex do durable.lua mode=status                  what is saved
  rex do durable.lua mode=save                    save now
  rex do durable.lua mode=reopen [dry_run=true]   reopen programs in their tabs
  rex do durable.lua mode=repair [dry_run=true]   put back tabs that closed while Rex ran
  rex do durable.lua mode=checkpoint [name=NAME]  pin a copy of the latest save
  rex do durable.lua mode=rebuild [from=NAME]     rebuild saved sessions
  rex do durable.lua mode=version

https://github.com/fazxes/rex-durable (MIT License)
]]

local M = {}
M.VERSION = "0.2.0"

local TERMINAL = "com.superlogical.terminal"
local SHELL_FLAVOR = "com.superlogical.terminal.shell"
local SAVE_EVERY = 30         -- seconds between saves while watching
local SAVE_AFTER_CHANGE = 5   -- seconds to wait after a change before saving
local KEEP_SNAPSHOTS = 10     -- saves kept, one per server instance
local MAX_AGE_DAYS = 30       -- older saves are never restored on their own
local TYPE_DELAY = 0.4        -- seconds between reopened programs
local SETTLE_TRIES = 10       -- tries while restored tabs finish starting their shells
local SETTLE_WAIT = 3         -- seconds between those tries
local HISTORY_EVERY = 600     -- seconds between copies kept in history/
local HISTORY_KEEP = 144      -- copies kept: 24 hours
local DROP_MIN = 3            -- a big drop loses at least this many tabs or chats...
local DROP_KEEP = 0.6         -- ...and keeps at most this fraction of them
local AUTO_PREFIX = "auto-before-drop-"
local AUTO_KEEP = 10          -- automatic checkpoints kept

local SHELLS = {
  bash = true, csh = true, dash = true, elvish = true, fish = true, ksh = true,
  nu = true, sh = true, tcsh = true, xonsh = true, zsh = true,
}

-- Options each chat program keeps when it reopens. Anything else on the
-- original command line, such as an internal relaunch flag, is dropped.
M.CHATS = {
  fx = {
    values = { ["--model"] = true, ["--effort"] = true, ["--provider"] = true,
               ["--add-dir"] = true, ["--context-limit"] = true },
    switches = { ["--fast"] = true, ["--no-fast"] = true, ["--ultrafast"] = true,
                 ["--no-ultrafast"] = true, ["--no-additional-dirs"] = true,
                 ["--sessions-v2"] = true },
  },
  claude = {
    values = { ["--model"] = true, ["--permission-mode"] = true, ["--add-dir"] = true,
               ["--settings"] = true, ["--agent"] = true },
    switches = { ["--dangerously-skip-permissions"] = true },
  },
  codex = {
    values = { ["-m"] = true, ["--model"] = true, ["-p"] = true, ["--profile"] = true,
               ["-s"] = true, ["--sandbox"] = true, ["-a"] = true,
               ["--ask-for-approval"] = true, ["--add-dir"] = true, ["-c"] = true,
               ["--config"] = true },
    switches = { ["--dangerously-bypass-approvals-and-sandbox"] = true,
                 ["--yolo"] = true, ["--search"] = true, ["--oss"] = true },
  },
  pi = {
    values = { ["--model"] = true, ["--provider"] = true, ["--thinking"] = true },
    switches = {},
  },
  rovo = { values = {}, switches = {} },
}

local UUID = "%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x"

local args = rex.args or {}
local HOME = os.getenv("HOME") or ""

---------------------------------------------------------------------------
-- Small helpers

local function stamp() return os.date("%Y-%m-%d %H:%M:%S") end
local function now_iso() return os.date("!%Y-%m-%dT%H:%M:%SZ") end

local function log(message) print(stamp() .. " " .. message) end

local function basename(path)
  return tostring(path or ""):match("([^/]+)/*$") or ""
end

local function list(t) return type(t) == "table" and t or {} end

function M.quote(word)
  word = tostring(word)
  if word ~= "" and word:match("^[%w@%%+=:,%./_%-]+$") then return word end
  local escaped = word:gsub("'", "'\\''")
  return "'" .. escaped .. "'"
end

function M.join(argv)
  local out = {}
  for i, word in ipairs(argv) do out[i] = M.quote(word) end
  return table.concat(out, " ")
end

local function run(argv, opts)
  return rex.exec(argv, opts)  -- nil only when the program could not start
end

local function stdout_of(argv, opts)
  local r = run(argv, opts)
  return r and r.stdout or ""
end

local function lines(text)
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do out[#out + 1] = line end
  return out
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end

local function write_file(path, data)
  local tmp = path .. ".tmp"
  local f, err = io.open(tmp, "wb")
  if not f then return nil, err end
  f:write(data)
  f:close()
  return os.rename(tmp, path)
end

local function read_json(path)
  local text = read_file(path)
  if not text then return nil end
  return rex.json.decode(text)
end

local function write_json(path, value)
  return write_file(path, rex.json.encode(value, { indent = true }) .. "\n")
end

local function file_exists(path)
  local f = io.open(path, "rb")
  if f then f:close() return true end
  return false
end

local function dir_exists(path)
  local r = run({ "test", "-d", path })
  return r ~= nil and r.ok
end

local function list_dir(dir, suffix)
  local out = {}
  local r = run({ "ls", "-1", dir })
  if not (r and r.ok) then return out end
  for _, name in ipairs(lines(r.stdout)) do
    if not suffix or name:sub(-#suffix) == suffix then out[#out + 1] = dir .. "/" .. name end
  end
  return out
end

local OS = stdout_of({ "uname", "-s" }):gsub("%s+$", "")
local IS_MAC = OS == "Darwin"
M.OS = OS

local STATE_DIR = args.state_dir
  or (IS_MAC and (HOME .. "/Library/Application Support/rex-durable"))
  or ((os.getenv("XDG_STATE_HOME") or (HOME .. "/.local/state")) .. "/rex-durable")
local SNAP_DIR = STATE_DIR .. "/snapshots"
local CHECKPOINT_DIR = STATE_DIR .. "/checkpoints"
local HISTORY_DIR = STATE_DIR .. "/history"
local STATE_FILE = STATE_DIR .. "/state.json"
-- Seconds a typed pi may take to start before it counts as a different one.
local REOPEN_START = 120
M.STATE_DIR = STATE_DIR

local function notify(message)
  if args.notify == false then return end
  if IS_MAC then
    run({ "osascript", "-e", "on run argv",
          "-e", "display notification (item 1 of argv) with title \"Rex\"",
          "-e", "end run", message })
  else
    run({ "notify-send", "Rex", message })
  end
end

---------------------------------------------------------------------------
-- Processes: what is running in a tab, its command line, and its open files

-- ps prints elapsed time as [[dd-]hh:]mm:ss.
function M.parse_etime(text)
  text = text or ""
  local days, rest = text:match("^(%d+)%-(.+)$")
  if not days then days, rest = "0", text end
  local seconds = 0
  for n in rest:gmatch("%d+") do seconds = seconds * 60 + tonumber(n) end
  return tonumber(days) * 86400 + seconds
end

function M.parse_ps(text)
  local out = {}
  for _, line in ipairs(lines(text)) do
    local pid, etime, command = line:match("^%s*(%d+)%s+(%S+)%s*(.*)$")
    if pid then out[tonumber(pid)] = { age = M.parse_etime(etime), args = command } end
  end
  return out
end

local function processes(pids)
  if #pids == 0 then return {} end
  return M.parse_ps(stdout_of({ "ps", "-o", "pid=,etime=,args=", "-p", table.concat(pids, ",") }))
end

-- lsof -F output: "p<pid>" starts a process, "n<path>" names one of its files.
function M.parse_lsof(text)
  local out, pid = {}, nil
  for _, line in ipairs(lines(text)) do
    local kind, rest = line:sub(1, 1), line:sub(2)
    if kind == "p" then
      pid = tonumber(rest)
      out[pid] = out[pid] or {}
    elseif kind == "n" and pid then
      table.insert(out[pid], rest)
    end
  end
  return out
end

local function open_files(pids)
  if #pids == 0 then return {} end
  local r = run({ "lsof", "-nP", "-w", "-Fpn", "-p", table.concat(pids, ",") })
  if r then return M.parse_lsof(r.stdout) end
  -- No lsof (common on minimal Linux): read /proc/<pid>/fd instead.
  local argv = { "sh", "-c",
    'for p in "$@"; do for f in /proc/$p/fd/*; do ' ..
    'l=$(readlink "$f" 2>/dev/null) && printf "p%s\\nn%s\\n" "$p" "$l"; done; done', "sh" }
  for _, pid in ipairs(pids) do argv[#argv + 1] = tostring(pid) end
  return M.parse_lsof(stdout_of(argv))
end

-- Which of these paths some process has open right now.
local function held_files(paths)
  local held = {}
  if #paths == 0 then return held end
  local argv = { "lsof", "-nP", "-w", "-Fn", "--" }
  for _, p in ipairs(paths) do argv[#argv + 1] = p end
  local r = run(argv)
  if r then
    for _, line in ipairs(lines(r.stdout)) do
      if line:sub(1, 1) == "n" then held[line:sub(2)] = true end
    end
    return held
  end
  if IS_MAC then return held end
  argv = { "find", "/proc", "-mindepth", "3", "-maxdepth", "3", "-path", "/proc/[0-9]*/fd/*",
           "-type", "l", "(" }
  for i, p in ipairs(paths) do
    if i > 1 then argv[#argv + 1] = "-o" end
    argv[#argv + 1] = "-lname"
    argv[#argv + 1] = p
  end
  for _, word in ipairs({ ")", "-printf", "%l\\n" }) do argv[#argv + 1] = word end
  for _, line in ipairs(lines(stdout_of(argv))) do held[line] = true end
  return held
end

local function mtimes(paths)
  local out = {}
  if #paths == 0 then return out end
  local argv = IS_MAC and { "stat", "-f", "%m %N" } or { "stat", "-c", "%Y %n" }
  for _, p in ipairs(paths) do argv[#argv + 1] = p end
  for _, line in ipairs(lines(stdout_of(argv))) do
    local t, path = line:match("^(%d+) (.+)$")
    if t then out[path] = tonumber(t) end
  end
  return out
end

local function split_words(text)
  local out = {}
  for word in (text or ""):gmatch("%S+") do out[#out + 1] = word end
  return out
end

-- The exact command line on Linux; on macOS, ps's words, which is enough for
-- the options rex-durable keeps.
local function argv_of(pid, ps)
  if not IS_MAC then
    local raw = read_file("/proc/" .. pid .. "/cmdline")
    if raw and #raw > 0 then
      local out, from = {}, 1
      while from <= #raw do
        local nul = raw:find("\0", from, true) or (#raw + 1)
        out[#out + 1] = raw:sub(from, nul - 1)
        from = nul + 1
      end
      if #out > 0 then return out end
    end
  end
  return split_words(ps and ps.args)
end

-- The tab's process chain, closest to the screen first, without login.
function M.chain_of(proc)
  local out, seen, candidates = {}, {}, {}
  if type(proc) ~= "table" then return out end
  if proc.foreground then candidates[#candidates + 1] = proc.foreground end
  for _, p in ipairs(list(proc.ancestors)) do candidates[#candidates + 1] = p end
  for _, p in ipairs(candidates) do
    if p.pid and not seen[p.pid] and p.name ~= "login" then
      seen[p.pid] = true
      out[#out + 1] = p
    end
  end
  return out
end

local function is_shell(p)
  return SHELLS[basename((p.name or ""):gsub("^%-", ""))] == true
end

---------------------------------------------------------------------------
-- Chats: which conversation each program is on

local function under(path, dir)
  return path:sub(1, #dir) == dir and path:sub(#dir + 1) or nil
end

local function first_line(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local line = f:read("*l")
  f:close()
  return line
end

-- The chat that owns a subagent session, or nil for a main chat. A subagent's
-- log starts with {"role":"child","parent":"<id>"}; fx won't resume it directly.
function M.fx_parent(id, home, reader)
  local line = (reader or first_line)((home or HOME) .. "/.fx/sessions/v2/" .. id .. "/log.jsonl")
  local record = line and rex.json.decode(line)
  if type(record) == "table" and record.role == "child" and type(record.parent) == "string"
    and record.parent ~= "" then
    return record.parent
  end
end

-- fx holds ~/.fx/sessions/v2/<id>/lock (older: ~/.fx/sessions/<id>/session.lock).
-- A chat that runs subagents also holds their locks, so prefer the main chat.
function M.fx_session(files, home, reader)
  local found = {}
  for _, f in ipairs(list(files)) do
    local rest = under(f, (home or HOME) .. "/.fx/sessions/")
    if rest then
      local id = rest:match("^v2/([%w_%-]+)/lock$")
      if id then found[#found + 1] = { id, "v2" } end
      id = rest:match("^([%w_%-]+)/session%.lock$")
      if id then found[#found + 1] = { id, "v1" } end
    end
  end
  if #found == 0 then return nil end
  for _, chat in ipairs(found) do
    if chat[2] ~= "v2" or not M.fx_parent(chat[1], home, reader) then return chat[1], chat[2] end
  end
  -- Only subagent locks: follow the owners up to the main chat.
  local id = found[1][1]
  for _ = 1, 5 do
    local parent = M.fx_parent(id, home, reader)
    if not parent then break end
    id = parent
  end
  return id, "v2"
end

-- Where each chat writes its session, under the home folder.
local SESSION_FILES = {
  codex = { dir = "/.codex/sessions/", id = "rollout%-.*%-(" .. UUID .. ")%.jsonl$" },
  claude = { dir = "/.claude/projects/", id = "/(" .. UUID .. ")%.jsonl$" },
  pi = { dir = "/.pi/agent/sessions/", id = "_(" .. UUID .. ")%.jsonl$" },
}

function M.session_file(app, files, home)
  local where = SESSION_FILES[app]
  for _, f in ipairs(list(files)) do
    if under(f, (home or HOME) .. where.dir) then
      local id = f:match(where.id)
      if id then return id, f end
    end
  end
end

-- Claude Code names its folder with non-alphanumerics as -.
function M.claude_slug(cwd) return (tostring(cwd or ""):gsub("[^%w]", "-")) end

-- pi names its folder --<folder>-- with /, \ and : as - (getDefaultSessionDirPath).
function M.pi_slug(cwd) return "--" .. (tostring(cwd or ""):gsub("^/", ""):gsub("[/\\:]", "-")) .. "--" end

local MONTHS = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6,
                 Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12 }

-- Seconds since 1970 for a UTC time written like "Sun Nov 22 21:40:38 2026".
function M.parse_utc(text)
  local mon, day, hour, min, sec, year = tostring(text or ""):match(
    "^%a+%s+(%a+)%s+(%d+)%s+(%d+):(%d+):(%d+)%s+(%d+)$")
  if not MONTHS[mon or ""] then return nil end
  local t = { year = tonumber(year), month = MONTHS[mon], day = tonumber(day),
              hour = tonumber(hour), min = tonumber(min), sec = tonumber(sec), isdst = false }
  if t.day < 1 or t.day > 31 or t.hour > 23 or t.min > 59 or t.sec > 60 then return nil end
  -- os.time reads a table as local time. Both calls use standard time
  -- (isdst = false), so the offset is exact, also in summer.
  local now = os.time()
  local utc_now = os.date("!*t", now)
  utc_now.isdst = false
  return os.time(t) + os.difftime(now, os.time(utc_now))
end

-- Claude Code writes ~/.claude/sessions/<pid>.json while it runs. It names the
-- session the chat is on now, also after /clear or /resume, so it tells apart
-- chats that share a folder. The format isn't documented, so its ID is used
-- only when the file is about this very process: same pid, and a start time
-- within a few seconds of ps's (procStart, which is UTC, or else startedAt).
local START_SLACK = 3        -- seconds between the file's start time and ps's
local REGISTER_WINDOW = 120  -- seconds after start that startedAt may be

function M.claude_pid_session(pid, started, home, reader)
  pid = tonumber(pid)
  if not pid or not started then return nil end
  local text = (reader or read_file)((home or HOME) .. "/.claude/sessions/" .. pid .. ".json")
  if type(text) ~= "string" or #text > 65536 then return nil end
  local ok, d = pcall(rex.json.decode, text)
  if not ok or type(d) ~= "table" or tonumber(d.pid) ~= pid then return nil end
  local id = type(d.sessionId) == "string" and d.sessionId:match("^" .. UUID .. "$")
  if not id then return nil end
  local proc_start = M.parse_utc(d.procStart)
  if proc_start then
    if math.abs(proc_start - started) > START_SLACK then return nil end
  elseif type(d.startedAt) == "number" then
    local at = d.startedAt / 1000
    if at < started - START_SLACK or at > started + REGISTER_WINDOW then return nil end
  else
    return nil
  end
  return id
end

-- The standalone Rovo launcher can exec a versioned binary. Rovo Dev also
-- uses that binary name, so only accept it in Rovo's own install folder.
local function is_rovo(exe)
  if basename(exe) == "rovo" then return true end
  local path = under(exe or "", HOME .. "/.local/share/rovo/generations/")
  return path and path:match("^rovo%-[%w_.%-]+/atlassian_cli_rovodev$")
end

-- A session ID given on the command line.
function M.argv_session(app, argv)
  argv = list(argv)
  -- Only an explicit interactive restore. A bare --restore can select a
  -- different session, and a trailing prompt makes this a one-shot command.
  if app == "rovo" then
    if not is_rovo(argv[1]) or argv[2] ~= "run" then return nil end
    local flag, id = argv[3], argv[4]
    if #argv == 3 then flag, id = argv[3]:match("^(%-%-%a+)=(.+)$")
    elseif #argv ~= 4 then return nil end
    if (flag == "--restore" or flag == "--resume") and id and id:match("^" .. UUID .. "$") then
      return id:lower()
    end
    return nil
  end
  for i = 1, #argv - 1 do
    local a, b = argv[i], argv[i + 1]
    local wanted = (app == "codex" and a == "resume")
      or (app == "claude" and (a == "--resume" or a == "-r" or a == "--session-id"))
      or (app == "pi" and (a == "--session" or a == "--session-id"))
    if wanted and b:match("^" .. UUID .. "$") then return b end
  end
  for _, a in ipairs(argv) do
    local id = app == "claude" and (a:match("^%-%-resume=(" .. UUID .. ")$")
      or a:match("^%-%-session%-id=(" .. UUID .. ")$"))
    if id then return id end
  end
end

-- Whether a process is the given app, including Node launchers such as
-- `node /usr/local/bin/claude`.
function M.is_app(app, name, argv)
  argv = list(argv)
  if basename(name) == app or basename(argv[1]) == app then return true end
  if basename(argv[1]):match("^node") then
    for i = 2, math.min(#argv, 3) do
      local a = argv[i] or ""
      if basename(a) == app or a:find("/" .. app .. "/", 1, true)
        or (app == "claude" and a:find("claude-code", 1, true)) then
        return true
      end
    end
  end
  return false
end

local function chat_in(p, info)
  local files = info.files[p.pid]
  local argv = argv_of(p.pid, info.ps[p.pid])
  local name = p.name or argv[1]
  local id, store = M.fx_session(files)
  if id then return { kind = "chat", app = "fx", id = id, store = store, argv = argv } end
  if is_rovo(argv[1]) or basename(name) == "rovo" then
    local session = M.argv_session("rovo", argv)
    -- Rovo starts in its workspace. Don't substitute the shell's folder or
    -- HOME when Rex couldn't read the launch folder.
    if session and p.cwd and p.cwd ~= "" then
      return { kind = "chat", app = "rovo", id = session, argv = argv }
    end
    -- Never infer a Rovo session from the folder or a previous restore.
    if not argv[2] or argv[2] == "run" or argv[2]:sub(1, 1) == "-" then
      return { kind = "program", unknown_app = "rovo", argv = argv }
    end
  end
  for _, app in ipairs({ "claude", "codex", "pi" }) do
    if M.is_app(app, name, argv) then
      local found, file
      if app == "claude" then
        local age = (info.ps[p.pid] or {}).age
        if age and info.now then found = M.claude_pid_session(p.pid, info.now - age) end
      end
      if not found then found, file = M.session_file(app, files) end
      return { kind = "chat", app = app, id = found or M.argv_session(app, argv),
               session_file = file, argv = argv, pid = p.pid }
    end
  end
end

-- What a tab is running: a chat, another program, or just its shell.
function M.describe(proc, info)
  local home = HOME
  local chain = M.chain_of(proc)
  if #chain == 0 then return { kind = "shell", cwd = home } end
  local outer = chain[#chain]
  local inner = {}
  for i = 1, is_shell(outer) and #chain - 1 or #chain do inner[i] = chain[i] end
  for _, p in ipairs(inner) do
    local chat = chat_in(p, info)
    if chat then
      chat.cwd = p.cwd or outer.cwd or home
      return chat
    end
  end
  if #inner == 0 then return { kind = "shell", cwd = outer.cwd or home } end
  local top = inner[#inner]
  return { kind = "program", cwd = top.cwd or outer.cwd or home,
           argv = argv_of(top.pid, info.ps[top.pid]) }
end

local function codex_cwd(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local first = f:read("*l")
  f:close()
  local meta = first and rex.json.decode(first)
  local payload = type(meta) == "table" and (meta.payload or meta) or {}
  return payload.cwd
end

-- A chat that keeps no session file open and named none on its command line:
-- use the newest session file for its folder written since it started. Only
-- when it is the only such chat in that folder; otherwise it isn't certain.
local function newest_session_file(pane, info)
  local age = (info.ps[pane.pid] or {}).age or 0
  local since = info.now - age - 5
  local candidates = {}
  if pane.app == "claude" or pane.app == "pi" then
    local slug = pane.app == "claude" and M.claude_slug(pane.cwd) or M.pi_slug(pane.cwd)
    candidates = list_dir(HOME .. SESSION_FILES[pane.app].dir .. slug, ".jsonl")
  else
    local minutes = tostring(math.floor(age / 60) + 2)
    for _, path in ipairs(lines(stdout_of({ "find", HOME .. "/.codex/sessions", "-name",
                                            "rollout-*.jsonl", "-mmin", "-" .. minutes }))) do
      if codex_cwd(path) == pane.cwd then candidates[#candidates + 1] = path end
    end
  end
  local best, best_time
  for path, t in pairs(mtimes(candidates)) do
    if t >= since and (not best_time or t > best_time) then best, best_time = path, t end
  end
  if not best then return nil end
  return best:match(SESSION_FILES[pane.app].id), best
end

local function resolve_chats(pending, info)
  local groups = {}
  for _, pane in ipairs(pending) do
    local key = pane.app .. "\0" .. tostring(pane.cwd)
    groups[key] = groups[key] or {}
    table.insert(groups[key], pane)
  end
  -- An idle pi writes nothing and hides --session, so the command the last
  -- restore typed into its tab is the only record. Bind it to the first pi
  -- that starts in that tab after the typing, and remember that pi's pid.
  local state = read_json(STATE_FILE) or {}
  local typed_in, bound = state.reopened or {}, false
  for _, group in pairs(groups) do
    for _, pane in ipairs(group) do
      if not pane.id and #group == 1 then pane.id, pane.session_file = newest_session_file(pane, info) end
      local typed = typed_in[pane.block_id]
      if not pane.id and typed and typed.app == pane.app then
        local started = info.now - ((info.ps[pane.pid] or {}).age or 0)
        -- Started within REOPEN_START after the typing (5 s of slack for clock skew).
        local fresh = started >= typed.at - 5 and started <= typed.at + REOPEN_START
        if typed.pid == pane.pid or (not typed.pid and fresh) then
          pane.id = typed.id
          if not typed.pid then typed.pid, bound = pane.pid, true end
        end
      end
      if not pane.id then
        -- Not sure which conversation it is: bring it back typed, not run.
        pane.unknown_app = pane.app
        pane.kind, pane.app, pane.session_file = "program", nil, nil
        pane.note = "conversation unknown"
      end
    end
  end
  if bound then write_json(STATE_FILE, state) end
end

---------------------------------------------------------------------------
-- Reading Rex: every session, window, split, and what each tab runs

function M.panes(node, out)
  out = out or {}
  if type(node) ~= "table" then return out end
  if node.split then
    M.panes(node.split.before, out)
    M.panes(node.split.after, out)
  elseif node.pane then
    out[#out + 1] = node.pane
  end
  return out
end

local function convert(node, procs, info, pending)
  if type(node) ~= "table" then return nil end
  if node.split then
    local before = convert(node.split.before, procs, info, pending)
    local after = convert(node.split.after, procs, info, pending)
    if not before or not after then return before or after end
    return { split = { direction = node.split.direction, ratio = node.split.ratio or 0.5,
                       before = before, after = after } }
  end
  local proc = node.block_id and procs[node.block_id]
  if not proc then return nil end
  local pane = M.describe(proc, info)
  pane.block_id = node.block_id
  pane.focused = node.focused and true or false
  if pane.kind == "chat" and not pane.id then pending[#pending + 1] = pane end
  return { pane = pane }
end

local function collect()
  local status = assert(rex.call("server.status"))
  local listing = rex.call("session.list") or {}
  local raw, pids = {}, {}
  for _, s in ipairs(list(listing.sessions)) do
    rex.session.attach{ session_id = s.session_id }
    local view, err = rex.session.view{ session_id = s.session_id }
    local entry = { id = s.session_id, label = s.label, view = view, procs = {} }
    if not view then log("couldn't read session " .. tostring(s.label) .. ": " .. tostring(err)) end
    for _, w in ipairs(list(view and view.windows)) do
      for _, layer in ipairs(list(w.layers)) do
        for _, b in ipairs(list(layer.blocks)) do
          if b.creator_name == TERMINAL then
            local proc = rex.block.call(TERMINAL, "process",
              { session_id = s.session_id, block_id = b.block_id }) or {}
            entry.procs[b.block_id] = proc
            for _, p in ipairs(M.chain_of(proc)) do pids[#pids + 1] = p.pid end
          end
        end
      end
    end
    raw[#raw + 1] = entry
  end

  local info = { ps = processes(pids), files = open_files(pids), now = os.time() }
  local sessions, pending = {}, {}
  for _, entry in ipairs(raw) do
    if entry.view then
      local windows = {}
      for _, w in ipairs(list(entry.view.windows)) do
        local tiled
        for _, layer in ipairs(list(w.layers)) do
          if layer.kind == "tiled" then tiled = layer break end
        end
        local layout = tiled and convert(tiled.layout, entry.procs, info, pending)
        if layout then
          local label = w.label
          local short = label and label:match("^Window (%x%x%x%x%x%x%x%x)$")
          if short and tostring(w.window_id):sub(-8) == short then label = nil end
          windows[#windows + 1] = { window_id = w.window_id, label = label,
                                    active = w.window_id == entry.view.active_window_id,
                                    layout = layout }
        end
      end
      sessions[#sessions + 1] = { session_id = entry.id, label = entry.label, windows = windows }
    end
  end
  resolve_chats(pending, info)
  for _, s in ipairs(sessions) do
    for _, w in ipairs(s.windows) do
      for _, pane in ipairs(M.panes(w.layout)) do pane.pid = nil end
    end
  end
  return {
    tool = "rex-durable", version = M.VERSION, saved_at = now_iso(),
    server = { instance_id = status.instance_id, started_at = status.started_at },
    sessions = sessions,
  }
end
M.collect = collect

---------------------------------------------------------------------------
-- Saves

local function ensure_dirs() run({ "mkdir", "-p", SNAP_DIR, CHECKPOINT_DIR, HISTORY_DIR }) end

local function snapshot_path(instance) return SNAP_DIR .. "/" .. instance .. ".json" end

local function load_snapshots()
  local out = {}
  for _, path in ipairs(list_dir(SNAP_DIR, ".json")) do
    local snap = read_json(path)
    if type(snap) == "table" and type(snap.server) == "table" and snap.saved_at then
      snap.path = path
      out[#out + 1] = snap
    end
  end
  table.sort(out, function(a, b) return a.saved_at > b.saved_at end)
  return out
end

local function checkpoint_path(name)
  return CHECKPOINT_DIR .. "/" .. tostring(name):gsub("[^%w%._%-]", "-") .. ".json"
end

local function previous_snapshot(instance)
  for _, snap in ipairs(load_snapshots()) do
    if snap.server.instance_id ~= instance then return snap end
  end
end

local function load_source(name)
  if name then
    local snap = read_json(checkpoint_path(name))
    if not snap then error("no checkpoint named " .. name .. " in " .. CHECKPOINT_DIR, 0) end
    return snap
  end
  return load_snapshots()[1]
end

-- One idle shell in the home folder: what Rex opens by default.
function M.is_default_session(s)
  local windows = list(s.windows)
  if #windows ~= 1 then return false end
  local panes = M.panes(windows[1].layout)
  return #panes == 1 and panes[1].kind == "shell"
    and (panes[1].cwd == HOME or panes[1].cwd == HOME .. "/")
end

function M.is_blank(snap)
  for _, s in ipairs(list(snap and snap.sessions)) do
    if not M.is_default_session(s) then return false end
  end
  return true
end

function M.summary(snap)
  local sessions, tabs, chats, programs = 0, 0, 0, 0
  local apps = {}
  for _, s in ipairs(list(snap and snap.sessions)) do
    if not M.is_default_session(s) then
      sessions = sessions + 1
      for _, w in ipairs(list(s.windows)) do
        tabs = tabs + 1
        for _, p in ipairs(M.panes(w.layout)) do
          if p.kind == "chat" then
            chats = chats + 1
            apps[p.app] = (apps[p.app] or 0) + 1
          elseif p.kind == "program" then
            programs = programs + 1
          end
        end
      end
    end
  end
  local parts = {}
  for _, app in ipairs({ "fx", "claude", "codex", "pi", "rovo" }) do
    if apps[app] then parts[#parts + 1] = apps[app] .. " " .. app end
  end
  local text = string.format("%d sessions, %d tabs, %d chats", sessions, tabs, chats)
  if #parts > 0 then text = text .. " (" .. table.concat(parts, ", ") .. ")" end
  return text .. string.format(", %d other programs", programs), chats, programs
end

function M.counts(snap)
  local tabs, chats = 0, 0
  for _, s in ipairs(list(snap and snap.sessions)) do
    for _, w in ipairs(list(s.windows)) do
      tabs = tabs + 1
      for _, p in ipairs(M.panes(w.layout)) do
        if p.kind == "chat" then chats = chats + 1 end
      end
    end
  end
  return { tabs = tabs, chats = chats }
end

-- Many tabs or chats gone between two saves of the same server: something
-- closed them all at once, not a person closing tabs one by one.
function M.big_drop(before, after)
  local a, b = M.counts(before), M.counts(after)
  local lost_tabs, lost_chats = a.tabs - b.tabs, a.chats - b.chats
  return (lost_tabs >= DROP_MIN and b.tabs <= a.tabs * DROP_KEEP)
    or (lost_chats >= DROP_MIN and b.chats <= a.chats * DROP_KEEP)
end

local function stamp_time(name)
  local y, mo, d, h, mi, s = name:match("(%d%d%d%d)(%d%d)(%d%d)%-(%d%d)(%d%d)(%d%d)")
  if not y then return 0 end
  return os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
                   hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) })
end

local function keep_newest(paths, n)
  table.sort(paths)
  for i = 1, #paths - n do os.remove(paths[i]) end
end

-- A copy every HISTORY_EVERY seconds, so an older save survives later ones.
local function add_history(snap)
  local copies = list_dir(HISTORY_DIR, ".json")
  table.sort(copies)
  local newest = copies[#copies]
  if newest and os.time() - stamp_time(basename(newest)) < HISTORY_EVERY then return end
  write_json(HISTORY_DIR .. "/" .. os.date("%Y%m%d-%H%M%S") .. ".json", snap)
  keep_newest(list_dir(HISTORY_DIR, ".json"), HISTORY_KEEP)
end

local function save()
  ensure_dirs()
  local snap = collect()
  local path = snapshot_path(snap.server.instance_id)
  local before = read_json(path)
  if type(before) == "table" and M.big_drop(before, snap) then
    -- Keep the save from just before, where later saves can't replace it.
    local name = AUTO_PREFIX .. os.date("%Y%m%d-%H%M%S")
    write_json(checkpoint_path(name), before)
    local auto = {}
    for _, p in ipairs(list_dir(CHECKPOINT_DIR, ".json")) do
      if basename(p):sub(1, #AUTO_PREFIX) == AUTO_PREFIX then auto[#auto + 1] = p end
    end
    keep_newest(auto, AUTO_KEEP)
    local a, b = M.counts(before), M.counts(snap)
    log(string.format("%d tabs and %d chats closed at once (%d -> %d tabs); kept the save from " ..
                      "before as checkpoint %s. Run mode=repair to bring them back.",
                      a.tabs - b.tabs, a.chats - b.chats, a.tabs, b.tabs, name))
    notify(string.format("%d Rex tabs closed at once. rex-durable kept a copy. " ..
                         "To bring them back, run Repair Missing Tabs.", a.tabs - b.tabs))
  end
  write_json(path, snap)
  add_history(snap)
  local all = load_snapshots()
  for i = KEEP_SNAPSHOTS + 1, #all do os.remove(all[i].path) end
  return snap
end

---------------------------------------------------------------------------
-- Commands that reopen a chat

local fx_help = {}
local function fx_accepts(exe, option)
  if fx_help[exe] == nil then
    local r = run({ exe, "--help" }, { timeout = 10 })
    fx_help[exe] = r and ((r.stdout or "") .. (r.stderr or "")) or false
  end
  if not fx_help[exe] then return option ~= "--sessions-v2" end
  return fx_help[exe]:find(option, 1, true) ~= nil
end
M.fx_accepts = fx_accepts

function M.kept_options(argv, spec)
  local out, i = {}, 2
  argv = list(argv)
  while i <= #argv do
    local a = argv[i]
    i = i + 1
    local name = a:match("^(%-%-?[%w%-]+)=") or a
    if spec.switches[a] then
      out[#out + 1] = a
    elseif spec.values[name] then
      if a ~= name then
        out[#out + 1] = a
      elseif i <= #argv then
        out[#out + 1] = a
        out[#out + 1] = argv[i]
        i = i + 1
      end
    end
  end
  return out
end

local function chat_executable(pane)
  local exe = list(pane.argv)[1]
  if not exe or basename(exe) ~= pane.app then exe = pane.app end
  if exe:find("/", 1, true) and not file_exists(exe) then exe = pane.app end
  return exe
end

function M.resume_argv(pane, accepts)
  accepts = accepts or fx_accepts
  local exe = chat_executable(pane)
  local argv = { exe }
  if pane.app == "codex" then argv[#argv + 1] = "resume" end
  local has_v2 = false
  for _, option in ipairs(M.kept_options(pane.argv, M.CHATS[pane.app])) do
    if option == "--sessions-v2" then
      if accepts(exe, "--sessions-v2") and not has_v2 then
        has_v2 = true
        argv[#argv + 1] = option
      end
    else
      argv[#argv + 1] = option
    end
  end
  if pane.app == "fx" then
    if pane.store == "v2" and not has_v2 and accepts(exe, "--sessions-v2") then
      argv[#argv + 1] = "--sessions-v2"
    end
    argv[#argv + 1] = "--resume"
  elseif pane.app == "claude" then
    argv[#argv + 1] = "--resume"
  elseif pane.app == "pi" then
    argv[#argv + 1] = "--session"
  elseif pane.app == "rovo" then
    argv[#argv + 1] = "run"
    argv[#argv + 1] = "--restore"
  end
  argv[#argv + 1] = pane.id
  return argv
end

-- Without a known lock, another instance with an unknown session could
-- already be on this chat. Leave the command at the prompt in that case.
local function command_for(pane, open, exists)
  if pane.kind == "chat" then
    local command = M.join(M.resume_argv(pane))
    if open["unknown_" .. pane.app] then return command end
    -- Rovo uses its launch folder as the workspace.
    if pane.app == "rovo" and (not pane.cwd or not (exists or dir_exists)(pane.cwd)) then return command end
    return command .. "\n"
  end
  if pane.kind == "program" and #list(pane.argv) > 0 then return M.join(pane.argv) end
end

-- Chats already running, in Rex or anywhere else, so none is opened twice.
local function open_chats(saved, live)
  local open = {}
  for _, s in ipairs(list(live and live.sessions)) do
    for _, w in ipairs(list(s.windows)) do
      for _, p in ipairs(M.panes(w.layout)) do
        if p.kind == "chat" then open[p.app .. ":" .. p.id] = true end
        if p.unknown_app == "pi" or p.unknown_app == "rovo" then open["unknown_" .. p.unknown_app] = true end
      end
    end
  end
  local paths, owner = {}, {}
  for _, s in ipairs(list(saved.sessions)) do
    for _, w in ipairs(list(s.windows)) do
      for _, p in ipairs(M.panes(w.layout)) do
        if p.kind == "chat" then
          local path = p.session_file
          if p.app == "fx" then
            path = HOME .. "/.fx/sessions/" ..
              (p.store == "v2" and ("v2/" .. p.id .. "/lock") or (p.id .. "/session.lock"))
          end
          -- Claude and pi hold no file open, so only the tabs show them.
          if path and p.app ~= "claude" and p.app ~= "pi" then
            paths[#paths + 1] = path
            owner[path] = p.app .. ":" .. p.id
          end
        end
      end
    end
  end
  for path in pairs(held_files(paths)) do
    if owner[path] then open[owner[path]] = true end
  end
  return open
end

---------------------------------------------------------------------------
-- Reopening programs in the tabs Rex restored

-- Rex keeps session and block IDs when it restores its own sessions, so a
-- saved tab is found by its block ID first, then by session and position.
function M.plan_reopen(saved, live, open, opts)
  opts = opts or {}
  local writes, notes, busy = {}, {}, 0
  local skip = opts.skip_blocks or {}
  local by_id, by_label, by_block = {}, {}, {}
  for _, s in ipairs(list(live.sessions)) do
    by_id[s.session_id] = s
    by_label[s.label or ""] = by_label[s.label or ""] or {}
    table.insert(by_label[s.label or ""], s)
    for _, w in ipairs(list(s.windows)) do
      for _, p in ipairs(M.panes(w.layout)) do by_block[p.block_id] = { pane = p, session = s } end
    end
  end
  local used, claimed = {}, {}
  for _, s in ipairs(list(saved.sessions)) do
    local target = by_id[s.session_id]
    if not target then
      for _, candidate in ipairs(by_label[s.label or ""] or {}) do
        if not used[candidate.session_id] then target = candidate break end
      end
    end
    if target then used[target.session_id] = true end
    for wi, w in ipairs(list(s.windows)) do
      local want = M.panes(w.layout)
      local have_list
      local tw = target and list(target.windows)[wi]
      if tw and #list(target.windows) == #list(s.windows) then
        have_list = M.panes(tw.layout)
        if #have_list ~= #want then have_list = nil end
      end
      for pi, p in ipairs(want) do
        local where = string.format("%s tab %d", s.label or "session", wi)
        if #want > 1 then where = where .. string.format(" pane %d", pi) end
        local command = command_for(p, open, opts.dir_exists)
        if command and (p.kind == "chat" or opts.programs ~= false) then
          local hit = by_block[p.block_id]
          local have, session_id = hit and hit.pane, hit and hit.session.session_id
          if not have and have_list then have, session_id = have_list[pi], target.session_id end
          local key = p.kind == "chat" and (p.app .. ":" .. p.id)
          if not have then
            notes[#notes + 1] = where .. ": no matching tab"
          elseif skip[have.block_id] then
            -- Typed into on an earlier try.
          elseif (have.kind == "chat" and key == (have.app .. ":" .. tostring(have.id)))
            or (have.kind == "program" and p.kind == "program"
                and M.join(list(have.argv)) == M.join(list(p.argv))) then
            -- Already running in its own tab.
          elseif have.kind ~= "shell" or claimed[have.block_id] then
            notes[#notes + 1] = where .. ": the tab is busy, left alone"
            busy = busy + 1
          elseif key and open[key] then
            notes[#notes + 1] = where .. ": " .. p.app .. " chat " .. p.id .. " is already open"
          else
            if p.cwd and have.cwd and p.cwd ~= have.cwd and (opts.dir_exists or dir_exists)(p.cwd) then
              command = "cd " .. M.quote(p.cwd) .. " && " .. command
            end
            claimed[have.block_id] = true
            if key then open[key] = true end
            writes[#writes + 1] = { session_id = session_id, block_id = have.block_id,
                                    data = command, where = where, kind = p.kind, key = key or nil }
          end
        end
      end
    end
  end
  return writes, notes, busy
end

local function perform(writes)
  local done = 0
  for _, w in ipairs(writes) do
    rex.session.attach{ session_id = w.session_id }
    w.at = os.time()
    local ok, err = rex.block.call(TERMINAL, "write",
      { session_id = w.session_id, block_id = w.block_id, data = w.data })
    if ok then done = done + 1 else log(w.where .. ": couldn't type into the tab: " .. tostring(err)) end
    rex.sleep(TYPE_DELAY)
  end
  return done
end

local function count_kind(writes, kind)
  local n = 0
  for _, w in ipairs(writes) do if w.kind == kind then n = n + 1 end end
  return n
end

-- Tabs Rex has just restored are still starting their shells, and a shell's
-- startup can run commands that make the tab look busy. Try again for a while;
-- a tab is typed into at most once.
local function reopen(saved, live, dry_run, tries)
  local written, typed = {}, {}
  local chats, programs = 0, 0
  tries = (dry_run and 1) or tries or SETTLE_TRIES
  for try = 1, tries do
    if try > 1 then
      rex.sleep(SETTLE_WAIT)
      live = collect()
    end
    local open = open_chats(saved, live)
    for key in pairs(typed) do open[key] = true end
    local writes, notes, busy = M.plan_reopen(saved, live, open,
      { programs = args.programs, skip_blocks = written })
    for _, w in ipairs(writes) do
      log(string.format("  %s %s: %s", dry_run and "would type" or "type", w.where,
                        (w.data:gsub("\n$", w.kind == "chat" and " (run)" or ""))))
    end
    if not dry_run then
      perform(writes)
      -- An idle pi is known only by what was typed into its tab: keep that
      -- for tabs that are still there.
      local state = read_json(STATE_FILE) or {}
      local reopened = state.reopened or {}
      local blocks = {}
      for _, s in ipairs(list(live.sessions)) do
        for _, lw in ipairs(list(s.windows)) do
          for _, p in ipairs(M.panes(lw.layout)) do blocks[p.block_id] = true end
        end
      end
      for block_id in pairs(reopened) do
        if not blocks[block_id] then reopened[block_id] = nil end
      end
      for _, w in ipairs(writes) do
        written[w.block_id] = true
        if w.key then
          typed[w.key] = true
          local app, id = w.key:match("^([^:]+):(.+)$")
          reopened[w.block_id] = { app = app, id = id, at = w.at }
        end
      end
      state.reopened = reopened
      write_json(STATE_FILE, state)
      chats = chats + count_kind(writes, "chat")
      programs = programs + count_kind(writes, "program")
    end
    if busy == 0 or try == tries then
      for _, note in ipairs(notes) do log("  skip " .. note) end
      break
    end
    log(string.format("  %d tabs are busy, maybe still starting; trying again in %d seconds",
                      busy, SETTLE_WAIT))
  end
  return chats, programs
end

---------------------------------------------------------------------------
-- Rebuilding sessions on a server that has none

local function create_layout(node, open, leaves, typed)
  if node.split then
    return { split = { direction = node.split.direction, ratio = node.split.ratio,
                       before = create_layout(node.split.before, open, leaves, typed),
                       after = create_layout(node.split.after, open, leaves, typed) } }
  end
  local p = node.pane
  leaves[#leaves + 1] = p
  local options = {}
  if p.cwd and dir_exists(p.cwd) then options.cwd = p.cwd end
  local key = p.kind == "chat" and (p.app .. ":" .. p.id)
  if not (key and open[key]) then
    local command = command_for(p, open)
    if command and (p.kind == "chat" or args.programs ~= false) then options.initial_input = command end
    if key then
      open[key] = true
      typed[#leaves] = { app = p.app, id = p.id }
    end
  end
  local block = { flavor = SHELL_FLAVOR }
  if next(options) then block.options = options end
  return { block = block }
end

-- Like reopen, for new tabs. Rex returns block_ids in the order of the leaves.
local function remember_typed(state, block_ids, typed, at)
  state.reopened = state.reopened or {}
  for i, block_id in ipairs(list(block_ids)) do
    local t = typed[i]
    if t then state.reopened[block_id] = { app = t.app, id = t.id, at = at } end
  end
end

-- Create one saved session, with all its windows. Returns its new ID.
local function rebuild_session(s, open, state)
  local windows, leaves_by_window, typed_by_window = {}, {}, {}
  for i, w in ipairs(s.windows) do
    local leaves, typed = {}, {}
    local window = { layout = create_layout(w.layout, open, leaves, typed) }
    if w.label then window.label = w.label end
    windows[i], leaves_by_window[i], typed_by_window[i] = window, leaves, typed
  end
  local at = os.time()
  local request = { initial_windows = windows }
  if s.label then request.label = s.label end
  local result, err = rex.call("session.create", request)
  if not result and request.label then
    -- The name may be taken; keep the session under a new one.
    request.label = request.label .. " (restored)"
    result, err = rex.call("session.create", request)
  end
  if result then
    log("  rebuilt session " .. tostring(s.label))
    for i, made_window in ipairs(list(result.initial_windows)) do
      remember_typed(state, made_window.block_ids, typed_by_window[i] or {}, at)
    end
    rex.session.attach{ session_id = result.session_id }
    -- Focus each window's focused pane, then the window that was active.
    local active_block
    for i, made_window in ipairs(list(result.initial_windows)) do
      local focused = 1
      for j, p in ipairs(leaves_by_window[i] or {}) do if p.focused then focused = j end end
      local block_id = list(made_window.block_ids)[focused]
      if block_id then
        rex.session.focus_block{ session_id = result.session_id, block_id = block_id }
        if s.windows[i].active then active_block = block_id end
      end
    end
    if active_block then
      rex.session.focus_block{ session_id = result.session_id, block_id = active_block }
    end
    rex.sleep(TYPE_DELAY)
    return result.session_id, result
  end
  log("  couldn't rebuild session " .. tostring(s.label) .. ": " .. tostring(err))
end

local function rebuild(saved, live)
  local open = open_chats(saved, live)
  local state = read_json(STATE_FILE) or {}
  local made = 0
  for _, s in ipairs(list(saved.sessions)) do
    if not M.is_default_session(s) and #list(s.windows) > 0 and rebuild_session(s, open, state) then
      made = made + 1
    end
  end
  write_json(STATE_FILE, state)
  return made
end

---------------------------------------------------------------------------
-- Repairing tabs that closed while the server kept running

local function read_state() return read_json(STATE_FILE) or {} end

-- What is missing from Rex compared with a save: whole sessions, and tabs of
-- sessions that still exist. A tab counts as there if any of its blocks is, if
-- an earlier repair put it back (`repaired` maps saved IDs to new ones), or if
-- every chat in it is already open somewhere else.
function M.plan_repair(saved, live, open, repaired)
  repaired = repaired or {}
  local by_id, by_label, blocks, windows = {}, {}, {}, {}
  for _, s in ipairs(list(live.sessions)) do
    by_id[s.session_id] = s
    by_label[s.label or ""] = by_label[s.label or ""] or s
    for _, w in ipairs(list(s.windows)) do
      if w.window_id then windows[w.window_id] = true end
      for _, p in ipairs(M.panes(w.layout)) do blocks[p.block_id] = true end
    end
  end
  local actions = {}
  for _, s in ipairs(list(saved.sessions)) do
    if not M.is_default_session(s) and #list(s.windows) > 0 then
      local target = by_id[s.session_id] or by_id[repaired[s.session_id] or ""] or by_label[s.label or ""]
      if not target then
        actions[#actions + 1] = { kind = "session", saved = s }
      else
        for wi, w in ipairs(list(s.windows)) do
          local again = w.window_id and repaired[w.window_id]
          local present, chats, open_count = again ~= nil and windows[again] == true, 0, 0
          for _, p in ipairs(M.panes(w.layout)) do
            if blocks[p.block_id] then present = true end
            if p.kind == "chat" then
              chats = chats + 1
              if open[p.app .. ":" .. tostring(p.id)] then open_count = open_count + 1 end
            end
          end
          if not present and not (chats > 0 and open_count == chats) then
            actions[#actions + 1] = { kind = "window", session_id = target.session_id,
                                      label = s.label, saved = w, index = wi, session = s }
          end
        end
      end
    end
  end
  return actions
end

-- Put every saved window of a session back in the saved order. Windows that
-- the save doesn't have go after them.
local function reorder_windows(session_id, saved_session, made)
  rex.session.attach{ session_id = session_id }
  local view = rex.session.view{ session_id = session_id }
  if not view then return end
  local window_of = {}
  for _, w in ipairs(list(view.windows)) do
    for _, layer in ipairs(list(w.layers)) do
      for _, b in ipairs(list(layer.blocks)) do window_of[b.block_id] = w.window_id end
    end
  end
  local ordered, used = {}, {}
  for wi, w in ipairs(list(saved_session.windows)) do
    local id = made[wi]
    if not id then
      for _, p in ipairs(M.panes(w.layout)) do id = id or window_of[p.block_id] end
    end
    if id and not used[id] then ordered[#ordered + 1] = id; used[id] = true end
  end
  for _, w in ipairs(list(view.windows)) do
    if not used[w.window_id] then ordered[#ordered + 1] = w.window_id end
  end
  for _, id in ipairs(ordered) do
    rex.call("session.move_window", { session_id = session_id, window_id = id })
  end
end

local function repair(saved, dry_run)
  -- First, chats whose tab is still there but whose program stopped.
  local live = collect()
  local chats, programs = reopen(saved, live, dry_run, 1)
  live = collect()
  local open = open_chats(saved, live)
  local state = read_state()
  state.repaired = state.repaired or {}
  local actions = M.plan_repair(saved, live, open, state.repaired)
  local tabs, sessions, made, touched = 0, 0, {}, {}
  for _, a in ipairs(actions) do
    if a.kind == "session" then
      log(string.format("  %s session %s (%d tabs)", dry_run and "would rebuild" or "rebuild",
                        tostring(a.saved.label), #list(a.saved.windows)))
      if not dry_run then
        local new_id, result = rebuild_session(a.saved, open, state)
        if new_id then
          sessions = sessions + 1
          state.repaired[a.saved.session_id] = new_id
          for i, w in ipairs(list(result.initial_windows)) do
            local saved_window = list(a.saved.windows)[i]
            if saved_window and saved_window.window_id and w.window_id then
              state.repaired[saved_window.window_id] = w.window_id
            end
          end
        end
      end
    else
      log(string.format("  %s %s tab %d", dry_run and "would add" or "add", tostring(a.label), a.index))
      if not dry_run then
        rex.session.attach{ session_id = a.session_id }
        local typed = {}
        local layout = create_layout(a.saved.layout, open, {}, typed)
        local request = { session_id = a.session_id, layout = layout, focus = false }
        if a.saved.label then request.window_label = a.saved.label end
        local at = os.time()
        local result, err = rex.call("session.new_window", request)
        if result then
          tabs = tabs + 1
          remember_typed(state, result.block_ids, typed, at)
          made[a.session_id] = made[a.session_id] or {}
          made[a.session_id][a.index] = result.window_id
          if a.saved.window_id then state.repaired[a.saved.window_id] = result.window_id end
          touched[a.session_id] = a.session
          rex.sleep(TYPE_DELAY)
        else
          log("  couldn't add the tab: " .. tostring(err))
        end
      end
    end
  end
  if not dry_run then
    write_json(STATE_FILE, state)
    for session_id, saved_session in pairs(touched) do
      reorder_windows(session_id, saved_session, made[session_id] or {})
    end
    -- Sessions keep their saved order; sessions the save doesn't have go after them.
    local current = {}
    for _, s in ipairs(list((rex.call("session.list") or {}).sessions)) do current[s.label or ""] = s.session_id end
    if sessions > 0 then
      local moved = {}
      for _, s in ipairs(list(saved.sessions)) do
        local id = current[s.label or ""]
        if id and not moved[id] then
          rex.call("session.move", { session_id = id })
          moved[id] = true
        end
      end
      for _, s in ipairs(list((rex.call("session.list") or {}).sessions)) do
        if not moved[s.session_id] then rex.call("session.move", { session_id = s.session_id }) end
      end
    end
  end
  return chats, programs, tabs, sessions
end

---------------------------------------------------------------------------
-- Modes

-- Print a result; actions from the command palette also show it as a notification.
local function tell(message)
  print(message)
  if args.palette == true then notify(message) end
end

local function startup()
  ensure_dirs()
  local status = assert(rex.call("server.status"))
  local state = read_state()
  if state.instance == status.instance_id then return save() end
  -- A server rex-durable hasn't seen: record it first, so it is handled once.
  state.instance = status.instance_id
  write_json(STATE_FILE, state)
  local saved = previous_snapshot(status.instance_id)
  local cutoff = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - MAX_AGE_DAYS * 86400)
  if not saved or M.is_blank(saved) or saved.saved_at < cutoff then
    log("new Rex server; nothing to bring back")
    return save()
  end
  log("new Rex server; bringing back the save from " .. saved.saved_at)
  local live = collect()
  if M.is_blank(live) then
    local made = rebuild(saved, live)
    log(string.format("rebuilt %d sessions", made))
    if made > 0 then notify(string.format("Brought back %d sessions.", made)) end
  else
    local chats, programs = reopen(saved, live, false)
    log(string.format("reopened %d chats; typed %d other programs", chats, programs))
    if chats + programs > 0 then
      local text = string.format("Reopened %d chats", chats)
      if programs > 0 then text = text .. string.format(" and typed %d other programs", programs) end
      notify(text .. ".")
    end
  end
  state = read_state()
  state.last_restore = { at = now_iso(), from = saved.saved_at, instance = status.instance_id }
  write_json(STATE_FILE, state)
  return save()
end

local function status_mode()
  local status = rex.call("server.status") or {}
  print("rex-durable " .. M.VERSION .. " (" .. STATE_DIR .. ")")
  print("Rex server: " .. tostring(status.instance_id) .. ", started " .. tostring(status.started_at))
  local snaps = load_snapshots()
  if #snaps == 0 then print("No saves yet.") end
  for i, snap in ipairs(snaps) do
    if i > 3 then break end
    local which = snap.server.instance_id == status.instance_id and "this server" or "an earlier server"
    print(string.format("Save from %s (%s): %s", snap.saved_at, which, (M.summary(snap))))
  end
  for _, path in ipairs(list_dir(CHECKPOINT_DIR, ".json")) do
    local snap = read_json(path) or {}
    print(string.format("Checkpoint %s, from %s: %s", basename(path):gsub("%.json$", ""),
                        tostring(snap.saved_at), (M.summary(snap))))
  end
  local state = read_state()
  if state.last_restore then
    print(string.format("Last brought back at %s, from the save of %s", state.last_restore.at,
                        state.last_restore.from))
  end
end

local function script_path()
  if args.script then return args.script end
  local info = debug and debug.getinfo and debug.getinfo(1, "S")
  local source = info and info.source or ""
  if source:sub(1, 1) == "@" then return source:sub(2) end
  error("can't tell where durable.lua is; pass script=/path/to/durable.lua", 0)
end

-- The watcher only schedules. Each save or restore runs as its own short
-- `rex do`, so reading every session never touches the watcher's own events.
local function watch()
  local rex_bin = args.rex or "rex"
  local script = script_path()
  local function child(mode)
    local argv = { rex_bin, "--autostart=false" }
    if args.server then argv[#argv + 1] = "--server"; argv[#argv + 1] = args.server end
    for _, word in ipairs({ "do", script, "mode=" .. mode }) do argv[#argv + 1] = word end
    for _, key in ipairs({ "state_dir", "programs", "notify" }) do
      if args[key] ~= nil then argv[#argv + 1] = key .. "=" .. tostring(args[key]) end
    end
    local r, err = rex.exec(argv, { timeout = 300 })
    if not r then log("couldn't run rex: " .. tostring(err)) return end
    io.write(r.stdout or "")
    if not r.ok then io.write(r.stderr or "") end
    io.flush()
  end

  local instance
  local function tick()
    local status = rex.call("server.status")
    if not status then return end
    if status.instance_id ~= instance then
      instance = status.instance_id
      child("startup")
    else
      child("save")
    end
  end

  local pending
  local function soon()
    if pending then return end
    pending = rex.after(SAVE_AFTER_CHANGE, function() pending = nil; child("save") end)
  end
  for _, event in ipairs({ "session_created", "session_destroyed", "session_view_changed",
                           "block_created", "block_closed", "terminal.child_exited",
                           "terminal.pwd_changed", "terminal.program_status_changed" }) do
    rex.on(event, soon)
  end
  log("rex-durable " .. M.VERSION .. " watching; saves in " .. STATE_DIR)
  tick()
  rex.every(SAVE_EVERY, tick)
end

local function main()
  local mode = args.mode or "watch"
  if mode == "watch" then return watch() end
  if mode == "version" then print("rex-durable " .. M.VERSION) return end
  if mode == "status" then return status_mode() end
  if mode == "startup" then startup() return end
  if mode == "save" then
    local snap = save()
    if args.verbose == true or args.palette == true then tell("Saved " .. (M.summary(snap)) .. ".") end
    return
  end
  if mode == "checkpoint" then
    ensure_dirs()
    local snap = save()
    local name = args.name or os.date("%Y%m%d-%H%M%S")
    write_json(checkpoint_path(name), snap)
    tell("Pinned checkpoint " .. name .. ": " .. (M.summary(snap)))
    return
  end
  if mode == "reopen" then
    local saved = load_source(args.from)
    local live = collect()
    if not args.from then
      -- The latest save of an earlier server, else the latest save at all.
      saved = previous_snapshot(live.server.instance_id) or saved
    end
    if not saved then print("No save to reopen from.") return end
    print("Reopening programs from the save of " .. saved.saved_at)
    local chats, programs = reopen(saved, live, args.dry_run == true)
    if args.dry_run ~= true then
      tell(string.format("Reopened %d chats; typed %d other programs.", chats, programs))
    end
    return
  end
  if mode == "repair" then
    local saved, from = nil, args.from
    if from then
      saved = load_source(from)
    else
      -- The newest copy kept from before many tabs closed at once, else the latest save.
      local auto = {}
      for _, p in ipairs(list_dir(CHECKPOINT_DIR, ".json")) do
        if basename(p):sub(1, #AUTO_PREFIX) == AUTO_PREFIX then auto[#auto + 1] = p end
      end
      table.sort(auto)
      if #auto > 0 then
        saved = read_json(auto[#auto])
        from = basename(auto[#auto]):gsub("%.json$", "")
      else
        saved = load_snapshots()[1]
        from = "the latest save"
      end
    end
    if not saved then print("No save to repair from.") return end
    print(string.format("Repairing from %s (saved %s): %s", from, tostring(saved.saved_at), (M.summary(saved))))
    local chats, programs, tabs, sessions = repair(saved, args.dry_run == true)
    if args.dry_run ~= true then
      tell(string.format("Added %d tabs and %d sessions; reopened %d chats; typed %d other programs.",
                         tabs, sessions, chats, programs))
    end
    return
  end
  if mode == "rebuild" then
    local live = collect()
    local saved = args.from and load_source(args.from) or previous_snapshot(live.server.instance_id)
    if not saved then print("No save to rebuild from.") return end
    if not M.is_blank(live) and args.yes ~= true then
      print("This Rex server already has sessions. Use mode=reopen to put programs back in " ..
            "them, or add yes=true to add the saved sessions next to them.")
      return
    end
    print(string.format("Rebuilt %d sessions.", rebuild(saved, live)))
    return
  end
  error("unknown mode " .. tostring(mode) ..
        "; use watch, status, save, reopen, repair, checkpoint, rebuild, or version", 0)
end

-- For the tests: the helpers that read processes and files.
M._processes, M._open_files, M._held_files = processes, open_files, held_files
M._mtimes, M._argv_of = mtimes, argv_of

if rawget(_G, "REX_DURABLE_LIB") then return M end
main()
