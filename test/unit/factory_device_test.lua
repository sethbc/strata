-- test/unit/factory_device_test.lua
-- The device helper (4.0 design §6, plan Task 6): tools/factory/device.sh
-- and tools/factory/repl.py, and #1272's measurement,
-- test/hardware/preset_reload.lua. No test reaches a device: device.sh runs
-- on a PATH whose first folder holds a fake ssh, rsync and git (and, for
-- `run`, python3), each logging its arguments; the fake ssh runs the remote
-- command in a folder standing for the device's home (its sudo runs only a
-- fake systemctl: the norns' services, modeled for restart), the fake rsync passes its arguments to the real rsync with the
-- device's host replaced by that folder, and the fake git answers `archive`
-- with a tar made here. repl.py is run against a WebSocket server of this
-- file's own on 127.0.0.1. See docs/notes/tools/factory-device.md.
-- Run alone: lua test/run.lua factory_device

return function(h)
local test, assert_true, assert_equal = h.test, h.assert_true, h.assert_equal
local load_strata, local_value, finish_startup = h.load_strata, h.local_value, h.finish_startup
local write_text, file_text, data_root, shell_quote = h.write_text, h.file_text, h.data_root, h.shell_quote

-- The host every fake answers to: no real host's name
local HOST = "test-device"

local function command_output(command)
  local pipe = assert(io.popen(command))
  local output = pipe:read("*a")
  pipe:close()
  return output
end

local repo = command_output("cd " .. shell_quote(h.repo_root) .. " && pwd"):gsub("%s+$", "")
local DEVICE = repo .. "/tools/factory/device.sh"
local REPL = repo .. "/tools/factory/repl.py"

local function real_tool(name)
  local path = command_output("command -v " .. name .. " 2>/dev/null"):gsub("%s+$", "")
  assert_true(path:sub(1, 1) == "/", "the device tests need " .. name .. " on PATH")
  return path
end

-- os.execute's result is true or nil on Lua 5.2 and later, the wait status
-- (a number, 0 for success) on 5.1 and a plain LuaJIT: never test its truth
local function exists(path)
  local result = os.execute("test -e " .. shell_quote(path))
  if type(result) == "number" then return result == 0 end
  return result == true
end
local function mkdir(path) os.execute("mkdir -p " .. shell_quote(path)) end

local function write_executable(path, lines)
  write_text(path, table.concat(lines, "\n") .. "\n")
  os.execute("chmod +x " .. shell_quote(path))
end

-- A fake device of its own: root/home (the device's home folder),
-- root/bin (the fakes), root/log.txt (each fake's call, one line:
-- "<tool> [arg] [arg] ..."), root/export.tar (git archive's answer)
local devices = 0
local function fake_device(opts)
  opts = opts or {}
  devices = devices + 1
  local root = data_root .. "device-" .. devices
  local user = opts.user or "we"  -- the device user the fakes answer to ($STRATA_NORNS_USER, default we)
  local home, bin, log = root .. "/home", root .. "/bin", root .. "/log.txt"
  mkdir(home); mkdir(bin)
  write_text(log, "")
  local logged = { "{ printf '%s' \"$(basename \"$0\")\"; for a in \"$@\"; do printf ' [%s]' \"$a\"; done; printf '\\n'; } >> "
    .. shell_quote(log) }
  local ssh = { "#!/bin/sh", logged[1],
    "destination=''; command=''",
    "for a in \"$@\"; do destination=$command; command=$a; done",
    "[ \"$destination\" = " .. shell_quote(user .. "@" .. HOST) .. " ] || { echo 'fake ssh: not the test device' >&2; exit 97; }",
    "[ -f " .. shell_quote(root .. "/ssh-fails") .. " ] && { echo 'fake ssh: connection refused' >&2; exit 255; }",
    -- a connection that drops for the commands holding root/ssh-fails-on's text
    "[ -f " .. shell_quote(root .. "/ssh-fails-on") .. " ] && case $command in *\"$(cat " .. shell_quote(root .. "/ssh-fails-on")
      .. ")\"*) echo 'fake ssh: connection dropped' >&2; exit 255 ;; esac",
    -- a test's hook, run in the home folder with the command before it
    "[ -f " .. shell_quote(root .. "/before-remote.sh") .. " ] && ( cd " .. shell_quote(home) .. " && /bin/sh "
      .. shell_quote(root .. "/before-remote.sh") .. " \"$command\" )",
    -- a reply lost for the commands holding root/ssh-reply-lost-on's text:
    -- the command runs, then the connection drops
    "if [ -f " .. shell_quote(root .. "/ssh-reply-lost-on") .. " ]; then case $command in *\"$(cat "
      .. shell_quote(root .. "/ssh-reply-lost-on") .. ")\"*) ( cd " .. shell_quote(home)
      .. " && /bin/sh -c \"$command\" ) > /dev/null 2>&1; echo 'fake ssh: connection dropped' >&2; exit 255 ;; esac; fi",
    -- the device's own PATH, when a test gives it one (root/device-path)
    "[ -f " .. shell_quote(root .. "/device-path") .. " ] && PATH=$(cat " .. shell_quote(root .. "/device-path") .. ")",
    "cd " .. shell_quote(home) .. " && exec /bin/sh -c \"$command\"" }
  write_executable(bin .. "/ssh", ssh)
  local rsync = { "#!/bin/sh", logged[1],
    "prefix=" .. shell_quote(user .. "@" .. HOST .. ":"),
    -- a copy that fails for the calls holding root/rsync-fails-on's text
    "[ -f " .. shell_quote(root .. "/rsync-fails-on") .. " ] && case \" $* \" in *\"$(cat "
      .. shell_quote(root .. "/rsync-fails-on") .. ")\"*) echo 'fake rsync: connection dropped' >&2; exit 23 ;; esac",
    "n=$#",
    "while [ $n -gt 0 ]; do",
    "  a=$1; shift; n=$((n - 1))",
    "  case $a in \"$prefix\"*) a=" .. shell_quote(home .. "/") .. "\"${a#\"$prefix\"}\" ;; -*) ;;"
      .. " *:*) echo \"fake rsync: a remote path left: $a\" >&2; exit 98 ;; esac",
    "  set -- \"$@\" \"$a\"",
    "  last=$a",
    "done",
    shell_quote(real_tool("rsync")) .. " \"$@\" || exit $?",
    -- a test's hook after a copy, given its destination (a copy cut short)
    "[ -f " .. shell_quote(root .. "/after-rsync.sh") .. " ] && /bin/sh " .. shell_quote(root .. "/after-rsync.sh")
      .. " \"$last\"",
    "exit 0" }
  write_executable(bin .. "/rsync", rsync)
  write_executable(bin .. "/git", { "#!/bin/sh", logged[1],
    -- a git that fails for the calls holding root/git-fails-on's text
    "[ -f " .. shell_quote(root .. "/git-fails-on") .. " ] && case \" $* \" in *\"$(cat "
      .. shell_quote(root .. "/git-fails-on") .. ")\"*) echo 'fatal: the fake git failed' >&2; exit 128 ;; esac",
    "case \" $* \" in *' archive '*) exec cat " .. shell_quote(root .. "/export.tar") .. " ;;",
    -- the repository's working trees, from the real git (reads), then each
    -- folder root/worktrees names (device.worktree), as git lists a tree
    "  *' worktree list '*) " .. shell_quote(real_tool("git")) .. " \"$@\" || exit $?",
    "    [ -f " .. shell_quote(root .. "/worktrees") .. " ] && while IFS= read -r tree; do"
      .. " printf 'worktree %s\\nHEAD 0000000000000000000000000000000000000000\\ndetached\\n\\n' \"$tree\"; done < "
      .. shell_quote(root .. "/worktrees"),
    "    exit 0 ;;",
    "  *' rev-parse '*) exec " .. shell_quote(real_tool("git")) .. " \"$@\" ;; esac", "exit 1" })
  -- repl.py's stand-in: prints root/repl-answer (sclang's port:
  -- root/repl-answer-sc) and exits with root/repl-status (by default
  -- matron's answer to the clear, no script, and sclang's, no engine)
  -- On the device (python3 -c <repl.py's text> 127.0.0.1 <port> ..., as
  -- restart asks the REPLs from inside its session) it logs the code as
  -- [<code>], keeps it in root/repl-code, and answers as the norns does
  -- (the services' model, below): exit 0 once the REPL is up, else
  -- root/down-matron or root/down-sclang (4 by default: refused)
  write_executable(bin .. "/python3", { "#!/bin/sh",
    "if [ \"$1\" = -c ]; then",
    "  printf '%s' \"$2\" > " .. shell_quote(root .. "/repl-code"),
    "  shift 2; set -- -c '<code>' \"$@\"",
    "  " .. logged[1],
    "  . " .. shell_quote(root .. "/norns.sh"),
    "  case $4 in 5555) up norns-main matron && { echo 'strata-device: up=matron'; exit 0; }; down matron ;;",
    "    5556) up norns-sclang sclang && { echo 'strata-device: up=sclang'; exit 0; }; down sclang ;; esac",
    "  exit 9",
    "fi",
    logged[1],
    "case \" $* \" in *' 5556 '*) cat " .. shell_quote(root .. "/repl-answer-sc") .. ";; *) cat "
      .. shell_quote(root .. "/repl-answer") .. ";; esac",
    "exit \"$(cat " .. shell_quote(root .. "/repl-status") .. ")\"" })
  write_text(root .. "/repl-answer", "# script clear\nstrata-device: script=none\n")
  write_text(root .. "/repl-answer-sc", "strata-device: engine=true\n-> strata-device: engine=true\n")
  write_text(root .. "/repl-status", "0")
  -- The norns' services (#1381), on a clock of the fake's own (root/clock,
  -- in seconds: `date +%s` reads it, each `sleep` moves it on). JACK starts
  -- as an SSH logout leaves it: running, its shared memory gone, so no new
  -- client connects (no root/jack-fresh). A `systemctl start` (or restart)
  -- naming norns-jack makes it fresh; norns-sclang and norns-main started
  -- after that (root/started-<unit>) come up root/delay-<name> seconds later
  -- (matron 3, sclang's REPL 5, scsynth's ports 8, its connections to crone
  -- 9; "never": not at all); started on the old JACK, never. The sudo fake
  -- runs only the systemctl fake, which fails an action root/systemctl-fails
  -- names, changing nothing; root/sleep-steps, a step a line, replaces each
  -- sleep's seconds (the last line repeats)
  write_text(root .. "/clock", "1000\n")
  write_text(root .. "/norns.sh", table.concat({
    "state=" .. shell_quote(root),
    "now() { cat \"$state/clock\"; }",
    -- up <unit> <name>: whether name is up now
    "up() {",
    "  [ -f \"$state/jack-fresh\" ] && [ -f \"$state/started-$1\" ] || return 1",
    "  [ \"$(cat \"$state/started-$1\")\" -ge \"$(cat \"$state/jack-fresh\")\" ] || return 1",
    "  delay=$(cat \"$state/delay-$2\")",
    "  [ \"$delay\" != never ] && [ \"$(now)\" -ge $(( $(cat \"$state/started-$1\") + delay )) ]",
    "}",
    "down() { exit \"$(cat \"$state/down-$1\")\"; }",
  }, "\n") .. "\n")
  for name, value in pairs({ matron = "3", sclang = "5", scsynth = "8", connect = "9" }) do
    write_text(root .. "/delay-" .. name, value .. "\n")
  end
  write_text(root .. "/down-matron", "4\n")
  write_text(root .. "/down-sclang", "4\n")
  write_executable(bin .. "/sudo", { "#!/bin/sh", logged[1],
    "[ \"$1\" = systemctl ] || { echo 'fake sudo: only systemctl' >&2; exit 1; }",
    "shift; exec " .. shell_quote(bin .. "/systemctl") .. " \"$@\"" })
  write_executable(bin .. "/systemctl", { "#!/bin/sh", logged[1],
    ". " .. shell_quote(root .. "/norns.sh"),
    "action=$1; shift",
    "[ -f \"$state/systemctl-fails\" ] && [ \"$(cat \"$state/systemctl-fails\")\" = \"$action\" ] && "
      .. "{ echo \"Failed to $action units: the fake failed\" >&2; exit 1; }",
    "case $action in",
    "  is-active) for unit in \"$@\"; do if [ -f \"$state/started-$unit\" ]; then echo active; else echo inactive; fi; done ;;",
    "  reset-failed) ;;",
    "  stop | start | restart)",
    "    case $action in stop | restart) for unit in \"$@\"; do rm -f \"$state/started-$unit\"; done",
    "      case \" $* \" in *' norns-jack '*) rm -f \"$state/jack-fresh\" ;; esac ;; esac",
    "    case $action in start | restart)",
    "      case \" $* \" in *' norns-jack '*) now > \"$state/jack-fresh\" ;; esac",
    "      for unit in \"$@\"; do now > \"$state/started-$unit\"; done ;; esac ;;",
    "  *) exit 1 ;;",
    "esac" })
  -- jack_lsp [-c]: no server to reach on the old JACK; on a fresh one,
  -- crone's ports, scsynth's once up, and with -c their connections
  write_executable(bin .. "/jack_lsp", { "#!/bin/sh", logged[1],
    ". " .. shell_quote(root .. "/norns.sh"),
    "[ -f \"$state/jack-fresh\" ] || { echo 'JACK server not running' >&2; exit 1; }",
    "c=''; [ \"$1\" = -c ] && c=yes",
    "up norns-sclang scsynth && up norns-sclang connect && linked=yes || linked=''",
    "port() { echo \"$1\"; if [ -n \"$c\" ] && [ -n \"$linked\" ] && [ -n \"$2\" ]; then echo \"   $2\"; fi; }",
    "port crone:output_5 SuperCollider:in_1; port crone:output_6 SuperCollider:in_2",
    "port crone:input_5 SuperCollider:out_1; port crone:input_6 SuperCollider:out_2",
    "if up norns-sclang scsynth; then",
    "  port SuperCollider:in_1 crone:output_5; port SuperCollider:in_2 crone:output_6",
    "  port SuperCollider:out_1 crone:input_5; port SuperCollider:out_2 crone:input_6",
    "fi" })
  -- the workstation's date (root/today, when a test writes it), the
  -- clock's seconds, and a sleep that only logs and moves the clock on
  write_executable(bin .. "/date", { "#!/bin/sh",
    "if [ \"$*\" = '+%Y-%m-%d' ] && [ -f " .. shell_quote(root .. "/today") .. " ]; then cat "
      .. shell_quote(root .. "/today") .. "; exit 0; fi",
    "if [ \"$*\" = '+%s' ]; then cat " .. shell_quote(root .. "/clock") .. "; exit 0; fi",
    "exec " .. shell_quote(real_tool("date")) .. " \"$@\"" })
  write_executable(bin .. "/sleep", { "#!/bin/sh", logged[1],
    "seconds=${1%%.*}; case $1 in *.*) seconds=$(( ${seconds:-0} + 1 )) ;; esac",
    "steps=" .. shell_quote(root .. "/sleep-steps"),
    "if [ -f \"$steps\" ]; then seconds=$(head -n 1 \"$steps\"); [ \"$(wc -l < \"$steps\")\" -gt 1 ] && sed -i 1d \"$steps\"; fi",
    "echo $(( $(cat " .. shell_quote(root .. "/clock") .. ") + seconds )) > " .. shell_quote(root .. "/clock"),
    "exit 0" })
  mkdir(root .. "/workstation-home")
  local device = { root = root, home = home, log = log, workstation_home = root .. "/workstation-home" }
  -- both REPLs' answer (sclang's alone: repl_sc, after this)
  function device.repl(answer, status)
    write_text(root .. "/repl-answer", answer)
    write_text(root .. "/repl-answer-sc", answer)
    write_text(root .. "/repl-status", tostring(status or 0))
  end
  function device.repl_sc(answer) write_text(root .. "/repl-answer-sc", answer) end
  -- the norns' model: a delay (seconds or "never") or a down status
  -- ("delay-matron", "down-sclang", ...), and the fake clock's seconds
  function device.norns(name, value) write_text(root .. "/" .. name, tostring(value) .. "\n") end
  -- the device's PATH from now on: a folder of its own holding these tools
  -- (the fakes', else the workstation's), so a test can leave one out
  function device.device_tools(tools)
    local folder = root .. "/device-bin"
    mkdir(folder)
    for _, tool in ipairs(tools) do
      local path = exists(bin .. "/" .. tool) and bin .. "/" .. tool or real_tool(tool)
      os.execute("ln -sf " .. shell_quote(path) .. " " .. shell_quote(folder .. "/" .. tool))
    end
    write_text(root .. "/device-path", folder .. "\n")
  end
  function device.clock() return tonumber((file_text(root .. "/clock"):gsub("%s+$", ""))) end
  -- the workstation's date from now on, YYYY-MM-DD
  function device.today(date) write_text(root .. "/today", date .. "\n") end
  function device.rsync_fails_on(text) write_text(root .. "/rsync-fails-on", text) end
  function device.after_rsync(lines) write_text(root .. "/after-rsync.sh", table.concat(lines, "\n") .. "\n") end
  function device.ssh_reply_lost_on(text) write_text(root .. "/ssh-reply-lost-on", text) end
  function device.git_fails_on(text) write_text(root .. "/git-fails-on", text) end
  -- a folder `git worktree list` names as one more working tree from now on
  function device.worktree(path)
    local listed = file_text(root .. "/worktrees") or ""
    write_text(root .. "/worktrees", listed .. path .. "\n")
  end
  -- a shell script run in the home folder before each remote command,
  -- the command as $1
  function device.before_remote(lines) write_text(root .. "/before-remote.sh", table.concat(lines, "\n") .. "\n") end
  function device.ssh_fails() write_text(root .. "/ssh-fails", "") end
  -- ssh exits 255 (the connection failed) for a remote command holding text
  function device.ssh_fails_on(text) write_text(root .. "/ssh-fails-on", text) end
  -- the index of the first logged call holding text, or nil
  function device.first_call(text)
    for index, line in ipairs(device.calls()) do
      if line:find(text, 1, true) then return index end
    end
    return nil
  end
  -- device.sh with these arguments (each shell-quoted here), on the fake
  -- PATH with no STRATA_NORNS_HOST unless env names one, and a home folder
  -- of the fake workstation's own; returns its output (stdout and stderr)
  -- and its exit status
  function device.run(args, env, script)
    local words = {}
    for i, word in ipairs(args) do words[i] = shell_quote(word) end
    local output = command_output("cd " .. shell_quote(root) .. " && env -u STRATA_NORNS_HOST -u STRATA_NORNS_USER "
      .. "PATH=" .. shell_quote(bin .. ":/usr/bin:/bin") .. " TMPDIR=" .. shell_quote(root)
      .. " HOME=" .. shell_quote(device.workstation_home) .. " " .. (env or "")
      .. " /bin/sh " .. shell_quote(script or DEVICE) .. " " .. table.concat(words, " ") .. " 2>&1; echo \"exit=$?\"")
    local status = tonumber(output:match("exit=(%d+)%s*$"))
    return output:gsub("exit=%d+%s*$", ""), status
  end
  -- device.run for a refusal whose target folder must never be made (one in
  -- the repository or another real folder): the folder is not there before,
  -- ssh fails for the run (every copy needs ssh first, so a regressed check
  -- still makes nothing), and the folder is not there after
  function device.run_refused(args, folder)
    assert_true(not exists(folder), folder .. " is not there before the run")
    write_text(root .. "/ssh-fails", "")
    local output, status = device.run(args)
    os.remove(root .. "/ssh-fails")
    assert_true(not exists(folder), folder .. " was made: " .. output)
    return output, status
  end
  function device.calls()
    local lines = {}
    for line in file_text(log):gmatch("[^\n]+") do lines[#lines + 1] = line end
    return lines
  end
  function device.reached()
    for _, line in ipairs(device.calls()) do
      if line:match("^ssh ") or line:find(user .. "@", 1, true) then return true end
    end
    return false
  end
  function device.file(path, text)
    mkdir((home .. "/" .. path):match("^(.*)/[^/]*$"))
    write_text(home .. "/" .. path, text or path)
  end
  function device.has(path) return exists(home .. "/" .. path) end
  function device.text(path) return file_text(home .. "/" .. path) end
  -- the names under a device folder, sorted, folders ending in /
  function device.listing(path)
    local names = {}
    local listed = command_output("cd " .. shell_quote(home .. "/" .. path) .. " && find . -mindepth 1 -printf '%y %P\\n' | sort")
    for kind, name in listed:gmatch("(%a) ([^\n]+)") do names[#names + 1] = name .. (kind == "d" and "/" or "") end
    return names
  end
  -- export.tar from files {[path] = text}
  function device.export(files)
    local folder = root .. "/export-src"
    for path, text in pairs(files) do
      mkdir((folder .. "/" .. path):match("^(.*)/[^/]*$"))
      write_text(folder .. "/" .. path, text)
    end
    os.execute("tar -cf " .. shell_quote(root .. "/export.tar") .. " -C " .. shell_quote(folder) .. " .")
  end
  return device
end

-- A drafts folder: index.data listing sets {key, name, version}, and a
-- set.params in each set's folder
local function drafts_folder(device, sets)
  local folder = device.root .. "/drafts"
  mkdir(folder)
  write_text(folder .. "/index.data", h.tabutil_text({ version = 1, sets = sets, first_run = sets[1].key }))
  for _, set in ipairs(sets) do
    if not set.key:find("/", 1, true) then
      mkdir(folder .. "/" .. set.key)
      write_text(folder .. "/" .. set.key .. "/set.params", '"v1_level": 0.5\n')
    end
  end
  return folder
end

local function contains(list, value)
  for _, item in ipairs(list) do if item == value then return true end end
  return false
end

local function today() return os.date("%Y-%m-%d") end

---------------------------------------------------------------------------
-- The host
---------------------------------------------------------------------------

-- os.execute returns true or nil on Lua 5.2 and later, and the wait status
-- as a number on 5.1 and a plain LuaJIT (0 is success there)
test("exists answers the same under an os.execute that returns a number (#1326)", function()
  local present = data_root .. "exists-probe"
  write_text(present, "here")
  local missing = data_root .. "exists-probe-missing"
  local real = os.execute
  local ok, why = pcall(function()
    os.execute = function(command)
      local result, _, code = real(command)
      if command == nil or type(result) == "number" then return result end
      return (code or 0) * 256
    end
    assert_true(exists(present) == true, "a path that exists")
    assert_true(exists(missing) == false, "a path that does not")
  end)
  os.execute = real
  assert_true(ok, tostring(why))
  assert_true(exists(present) == true and exists(missing) == false, "and under the real os.execute")
end)

test("no host is read from a tracked file", function()
  local device = fake_device()
  local output, status = device.run({})
  assert_true(status ~= 0, "no host and no command fails")
  assert_true(output:find("usage: tools/factory/device.sh", 1, true) ~= nil, "with its usage line: " .. output)
  output, status = device.run({ "restart" })
  assert_true(status ~= 0 and output:find("usage: tools/factory/device.sh", 1, true) ~= nil,
    "a command with no host given and none in STRATA_NORNS_HOST: the usage line: " .. output)
  assert_true(not device.reached(), "nothing reached a device")
  local _, from_environment = device.run({ "restart" }, "STRATA_NORNS_HOST=" .. HOST)
  assert_equal(from_environment, 0, "the host from STRATA_NORNS_HOST")
  -- the helper's own files name no host and no user: every ssh and rsync target is $user@$host
  for _, path in ipairs({ DEVICE, REPL }) do
    local text = file_text(path)
    for who, target in text:gmatch("([%w_$]*)@([^%s\"':/]+)") do
      if target:sub(1, 1) == "$" or who ~= "" then
        assert_true(who == "$user" and target == "$host", path .. " names a target other than $user@$host: "
          .. who .. "@" .. target)
      end
    end
  end
end)

test("the device's user is $STRATA_NORNS_USER, else we, and a user that is no plain name is refused", function()
  local device = fake_device({ user = "pi" })
  local output, status = device.run({ HOST, "restart" }, "STRATA_NORNS_USER=pi")
  assert_equal(status, 0, "restart as pi: " .. output)
  assert_true(device.first_call("[pi@" .. HOST .. "]") ~= nil, "ssh logged in as pi: " .. table.concat(device.calls(), "\n"))
  local we = fake_device()
  output, status = we.run({ HOST, "restart" })
  assert_equal(status, 0, "restart as we by default: " .. output)
  for _, user in ipairs({ "-oProxyCommand=x", "a;b", "$(id)", "Root", "a b", "a@b" }) do
    output, status = we.run({ HOST, "restart" }, "STRATA_NORNS_USER=" .. shell_quote(user))
    assert_true(status ~= 0 and output:find("not a user name", 1, true) ~= nil, "user " .. user .. ": " .. output)
  end
  -- an empty setting is the default
  output, status = we.run({ HOST, "restart" }, "STRATA_NORNS_USER=")
  assert_equal(status, 0, "an empty STRATA_NORNS_USER: " .. output)
end)

test("a host or commit that is no plain name is refused before ssh runs", function()
  local device = fake_device()
  device.export({ ["strata.lua"] = "-- new" })
  for _, host in ipairs({ "-x", "-oProxyCommand=x", "a;b", "$(id)", "we@x", "x:y" }) do
    local output, status = device.run({ host, "restart" })
    assert_true(status ~= 0, "host " .. host .. " refused: " .. output)
    assert_true(output:find("not a host name", 1, true) ~= nil, "host " .. host .. ": " .. output)
  end
  for _, commit in ipairs({ "-x", "a;b", "$(id)", "a b" }) do
    local output, status = device.run({ HOST, "push", commit })
    assert_true(status ~= 0, "commit " .. commit .. " refused: " .. output)
    assert_true(output:find("not a commit", 1, true) ~= nil, "commit " .. commit .. ": " .. output)
  end
  assert_true(not device.reached(), "nothing reached a device: " .. table.concat(device.calls(), "\n"))
  assert_true(device.first_call("git ") == nil, "no export was made")
end)

-- The calls of a run to a tool: its name and its first argument (a
-- logged remote command's own lines start otherwise)
local function calls_of(device, tool)
  local found = {}
  for _, line in ipairs(device.calls()) do
    if line:sub(1, #tool + 2) == tool .. " [" then found[#found + 1] = line end
  end
  return found
end

-- An SSH logout on a norns removes JACK's shared memory (#1381): restart
-- must restart JACK with sclang and matron, in norns' order, through sudo
test("restart restarts JACK with sclang and matron, JACK first, and no other service (#1381)", function()
  local device = fake_device()
  local output, status = device.run({ HOST, "restart" })
  assert_equal(status, 0, output)
  local systemctl = calls_of(device, "systemctl")
  local stop, start
  for index, line in ipairs(systemctl) do
    if line:find("systemctl [stop]", 1, true) then stop = stop or index end
    if line:find("systemctl [start]", 1, true) then start = start or index end
  end
  assert_true(stop and systemctl[stop] == "systemctl [stop] [norns-main] [norns-sclang] [norns-jack]",
    "the three stopped: " .. table.concat(systemctl, "\n"))
  assert_true(start and start > stop and systemctl[start] == "systemctl [start] [norns-jack] [norns-sclang] [norns-main]",
    "then started, JACK first: " .. table.concat(systemctl, "\n"))
  for _, line in ipairs(calls_of(device, "sudo")) do
    assert_true(line:match("^sudo %[systemctl%] %[[a-z-]+%] %[norns%-[a-z]+%] %[norns%-[a-z]+%] %[norns%-[a-z]+%]$"),
      "sudo runs only systemctl on the three: " .. line)
  end
  for _, line in ipairs(systemctl) do
    assert_true(line:find("maiden", 1, true) == nil and line:find("watcher", 1, true) == nil
      and line:find("norns.target", 1, true) == nil, "no other service: " .. line)
  end
end)

test("restart returns only once matron, sclang and scsynth are up, all in one ssh session (#1381)", function()
  local device = fake_device()
  local output, status = device.run({ HOST, "restart" })
  assert_equal(status, 0, output)
  assert_equal(#calls_of(device, "ssh"), 1, "one ssh session: " .. table.concat(device.calls(), "\n"))
  -- the fake's clients come up 3, 5, 8 and 9 s after the start (scsynth's
  -- connections to crone last): it waited for every one, polling
  assert_true(device.clock() >= 1009, "returned at " .. device.clock() .. ", before every client was up")
  assert_true(device.clock() <= 1011, "it polls, never a long fixed sleep: returned at " .. device.clock())
  for _, line in ipairs(calls_of(device, "sleep")) do assert_equal(line, "sleep [1]", "a poll's pause") end
  -- every question from inside the session: repl.py's own text, to 127.0.0.1
  local asked = { ["5555"] = false, ["5556"] = false }
  for _, line in ipairs(calls_of(device, "python3")) do
    local port = line:match("^python3 %[%-c%] %[<code>%] %[127%.0%.0%.1%] %[(%d+)%]")
    assert_true(port ~= nil, "asked from the device: " .. line)
    asked[port] = true
  end
  assert_true(asked["5555"] and asked["5556"], "both REPLs asked")
  assert_equal(file_text(device.root .. "/repl-code"), (file_text(REPL):gsub("\n+$", "")), "repl.py's text")
  assert_true(#calls_of(device, "jack_lsp") > 0, "jack_lsp asked")
  assert_true(output:find("matron, sclang and scsynth are up", 1, true) ~= nil, output)
end)

test("restart exits non-zero within its bound and names what is not up (#1381)", function()
  local device = fake_device()
  device.norns("delay-matron", "never")
  device.norns("delay-sclang", "never")
  device.norns("down-sclang", 3)
  device.norns("delay-scsynth", "never")
  -- three polls, at 1000, 1089 and 1090: the bound's value, 90 s, is what
  -- ends the wait (89 would end it a poll earlier, 91 a poll later)
  device.norns("sleep-steps", "89\n1")
  local output, status = device.run({ HOST, "restart" })
  assert_true(status ~= 0, "a restart whose clients never come up fails: " .. output)
  assert_equal(device.clock(), 1090, "it waited its 90 s, by the fake's clock")
  assert_equal(#calls_of(device, "jack_lsp"), 3, "three polls")
  assert_equal(#calls_of(device, "ssh"), 1, "in one session")
  assert_true(output:find("matron's REPL (port 5555) refused the connection", 1, true) ~= nil, "matron refused: " .. output)
  assert_true(output:find("sclang's REPL (port 5556) took the connection but did not answer", 1, true) ~= nil,
    "sclang not yet: " .. output)
  assert_true(output:find("scsynth is no JACK client", 1, true) ~= nil, "scsynth: " .. output)
  assert_true(output:find("within 90 s", 1, true) ~= nil, output)
  -- only what is missing is named
  local late = fake_device()
  late.norns("delay-connect", "never")
  late.norns("sleep-steps", "45")
  output, status = late.run({ HOST, "restart" })
  assert_true(status ~= 0, output)
  assert_true(output:find("scsynth's ports are not connected to crone's", 1, true) ~= nil, output)
  assert_true(output:find("port 5555", 1, true) == nil and output:find("port 5556", 1, true) == nil
    and output:find("no JACK client", 1, true) == nil, "only scsynth's connections named: " .. output)
end)

-- each unit's state after a failed systemctl: "norns-jack: active", ...
local function names_states(output)
  for _, unit in ipairs({ "norns-jack", "norns-sclang", "norns-main" }) do
    if not output:find("  " .. unit:gsub("%-", "%%-") .. ": %a+") then return false end
  end
  return true
end

test("restart says which unit is down when systemctl cannot start them, and asks no REPL (#1381)", function()
  local device = fake_device()
  device.norns("systemctl-fails", "start")
  local output, status = device.run({ HOST, "restart" })
  assert_true(status ~= 0, output)
  assert_true(output:find("systemctl could not start norns-jack norns-sclang norns-main", 1, true) ~= nil, output)
  assert_true(names_states(output) and output:find("norns-jack: inactive", 1, true) ~= nil, "each unit's state: " .. output)
  assert_equal(#calls_of(device, "python3"), 0, "no REPL asked")
end)

test("restart still starts the units after a failed stop, says which is down, and fails (#1381)", function()
  local device = fake_device()
  device.norns("systemctl-fails", "stop")
  local output, status = device.run({ HOST, "restart" })
  assert_true(status ~= 0, "a restart whose stop failed may have restarted nothing: " .. output)
  assert_true(output:find("systemctl could not stop norns-main norns-sclang norns-jack", 1, true) ~= nil, output)
  assert_true(names_states(output), "each unit's state: " .. output)
  assert_true(device.first_call("systemctl [start] [norns-jack] [norns-sclang] [norns-main]") ~= nil,
    "the start still tried: " .. table.concat(device.calls(), "\n"))
  -- and the session stays open until the started clients are up
  assert_true(device.clock() >= 1009, "waited for the clients: " .. device.clock())
  assert_equal(#calls_of(device, "ssh"), 1, "in one session")
end)

test("restart refuses, restarting nothing, when the device has no python3 or jack_lsp (#1381)", function()
  local common = { "sudo", "systemctl", "date", "sleep", "basename", "cat" }
  for _, missing in ipairs({ "jack_lsp", "python3" }) do
    local device = fake_device()
    local tools = { missing == "python3" and "jack_lsp" or "python3" }
    for _, tool in ipairs(common) do tools[#tools + 1] = tool end
    device.device_tools(tools)
    local output, status = device.run({ HOST, "restart" })
    assert_true(status ~= 0, missing .. " missing: " .. output)
    assert_true(output:find("the device has no " .. missing .. " to check the restart with; nothing was restarted", 1, true)
      ~= nil, output)
    assert_equal(#calls_of(device, "systemctl"), 0, "nothing restarted: " .. table.concat(device.calls(), "\n"))
  end
  -- the same tools with both present restart (the refusal is the tool's)
  local device = fake_device()
  device.device_tools({ "python3", "jack_lsp", "sudo", "systemctl", "date", "sleep", "basename", "cat",
    "awk", "grep", "sed", "head", "wc" })
  local output, status = device.run({ HOST, "restart" })
  assert_equal(status, 0, output)
end)

test("a restart that does not restart JACK never comes up on the fake (#1381)", function()
  -- the fake's model itself: sclang and matron restarted on the old JACK
  -- never come up, as on the norns after a logout
  local device = fake_device()
  local script = device.root .. "/old-restart.sh"
  write_text(script, "ssh -n -o BatchMode=yes we@" .. HOST .. " 'sudo systemctl restart norns-sclang norns-main;"
    .. " for n in 1 2 3 4 5 6 7 8 9 10; do sleep 1; done; jack_lsp'\n")
  local output, status = device.run({}, nil, script)
  assert_true(status ~= 0 and output:find("JACK server not running", 1, true) ~= nil, output)
end)

test("restart says the connection failed when its ssh fails (#1381)", function()
  local device = fake_device()
  device.ssh_fails()
  local output, status = device.run({ HOST, "restart" })
  assert_true(status ~= 0, output)
  assert_true(output:find("the connection to the device failed", 1, true) ~= nil, output)
end)

---------------------------------------------------------------------------
-- push
---------------------------------------------------------------------------

test("push sends the named commit's export and removes only the pushed drafts' installed audio", function()
  local device = fake_device()
  device.export({ ["strata.lua"] = "-- the script", ["lib/state.lua"] = "-- a module" })
  device.file("dust/code/strata/old.lua")
  device.file("dust/code/strata/factory/gone/set.params")
  device.file("dust/audio/strata/factory/tide-1/a.wav")
  device.file("dust/audio/strata/factory/cuts-1/beat.wav")
  device.file("dust/audio/strata/factory/tide-2/b.wav")
  device.file("dust/audio/strata/2026-11-30-buf1.wav")
  local drafts = drafts_folder(device, { { key = "tide", name = "tide", version = 1 },
    { key = "chime", name = "chime", version = 1 } })
  local output, status = device.run({ HOST, "push", "1d1315cf", "--drafts", drafts })
  assert_equal(status, 0, output)
  local archived = false
  for _, line in ipairs(device.calls()) do
    if line:match("^git ") and line:find("[archive]", 1, true) and line:find("[1d1315cf]", 1, true) then archived = true end
  end
  assert_true(archived, "git archive of the named commit: " .. table.concat(device.calls(), "\n"))
  assert_equal(device.text("dust/code/strata/strata.lua"), "-- the script", "the export is pushed")
  assert_equal(device.text("dust/code/strata/lib/state.lua"), "-- a module")
  assert_true(not device.has("dust/code/strata/old.lua"), "what the export lacks is deleted")
  assert_true(device.has("dust/code/strata/factory/index.data") and device.has("dust/code/strata/factory/tide/set.params"),
    "the drafts are pushed as the factory folder")
  assert_true(not device.has("dust/code/strata/factory/gone"), "the factory folder holds the drafts only")
  assert_true(not device.has("dust/audio/strata/factory/tide-1"), "a pushed draft's installed copy is removed")
  assert_true(device.has("dust/audio/strata/factory/cuts-1/beat.wav"), "a set not pushed keeps its copy")
  assert_true(device.has("dust/audio/strata/factory/tide-2/b.wav"), "another version of a pushed set is kept")
  assert_true(device.has("dust/audio/strata/2026-11-30-buf1.wav"), "the player's audio is left alone")
  assert_true(device.has("dust/audio/strata/factory"), "the install folder stays")
end)

-- a build's leftover .<key>.old or .<key>.new folder is no draft (#1363)
test("push sends no hidden folder of the drafts", function()
  local device = fake_device()
  device.export({ ["strata.lua"] = "-- the script" })
  device.file("dust/code/strata/strata.lua", "-- old")
  local drafts = drafts_folder(device, { { key = "tide", name = "tide", version = 1 } })
  mkdir(drafts .. "/.tide.old"); write_text(drafts .. "/.tide.old/set.params", "old")
  mkdir(drafts .. "/.tide.new"); write_text(drafts .. "/.tide.new/set.params", "new")
  local output, status = device.run({ HOST, "push", "main", "--drafts", drafts })
  assert_equal(status, 0, output)
  assert_true(device.has("dust/code/strata/factory/tide/set.params"), "the draft is pushed")
  assert_equal(table.concat(device.listing("dust/code/strata/factory"), " "), "tide/ index.data tide/set.params",
    "and no hidden folder")
end)

test("push leaves the device's .git alone", function()
  local device = fake_device()
  device.export({ ["strata.lua"] = "-- new" })
  device.file("dust/code/strata/.git/HEAD", "ref: refs/heads/main\n")
  device.file("dust/code/strata/.git/objects/pack/p.pack", "pack")
  device.file("dust/code/strata/strata.lua", "-- old")
  local output, status = device.run({ HOST, "push", "main" })
  assert_equal(status, 0, output)
  assert_equal(device.text("dust/code/strata/.git/HEAD"), "ref: refs/heads/main\n", "a maiden install stays a git checkout")
  assert_equal(device.text("dust/code/strata/.git/objects/pack/p.pack"), "pack")
  assert_equal(device.text("dust/code/strata/strata.lua"), "-- new")
end)

-- push --drafts mirrors the export with its own options (#1921)
test("push --drafts leaves the device's .git alone too", function()
  local device = fake_device()
  device.export({ ["strata.lua"] = "-- new" })
  device.file("dust/code/strata/.git/HEAD", "ref: refs/heads/main\n")
  device.file("dust/code/strata/.git/objects/pack/p.pack", "pack")
  device.file("dust/code/strata/strata.lua", "-- old")
  local drafts = drafts_folder(device, { { key = "tide", name = "tide", version = 1 } })
  local output, status = device.run({ HOST, "push", "main", "--drafts", drafts })
  assert_equal(status, 0, output)
  assert_equal(device.text("dust/code/strata/.git/HEAD"), "ref: refs/heads/main\n", "a maiden install stays a git checkout")
  assert_equal(device.text("dust/code/strata/.git/objects/pack/p.pack"), "pack")
  assert_equal(device.text("dust/code/strata/strata.lua"), "-- new", "the export is pushed")
  assert_true(device.has("dust/code/strata/factory/tide/set.params"), "the drafts are pushed")
end)

test("a command given a path outside the three folders fails before ssh runs", function()
  local device = fake_device()
  device.export({ ["strata.lua"] = "-- new" })
  device.file("dust/data/strata/scenes.data")
  local drafts = drafts_folder(device, { { key = "../../../data/strata", name = "x", version = 1 } })
  local output, status = device.run({ HOST, "push", "main", "--drafts", drafts })
  assert_true(status ~= 0, "refused: " .. output)
  assert_true(output:find("outside the three folders", 1, true) ~= nil, output)
  assert_true(not device.reached(), "before ssh or rsync ran: " .. table.concat(device.calls(), "\n"))
  assert_true(device.has("dust/data/strata/scenes.data"))
  for _, number in ipairs({ "../1", "0", "100", "-1", "1x" }) do
    output, status = device.run({ HOST, "pull", number, device.root .. "/out" })
    assert_true(status ~= 0, "PSET " .. number .. " refused: " .. output)
    assert_true(not device.reached(), "PSET " .. number .. ": before ssh ran")
  end
end)

-- rsync reads a path holding a colon as host:path
test("a drafts or out folder whose path holds a colon is refused before rsync runs", function()
  local device = fake_device()
  device.export({ ["strata.lua"] = "-- new" })
  device.file("dust/code/strata/strata.lua", "-- old")
  local folder = device.root .. "/a:b"
  mkdir(folder)
  write_text(folder .. "/index.data", h.tabutil_text({ version = 1, sets = { { key = "tide", name = "tide", version = 1 } } }))
  local output, status = device.run({ HOST, "push", "main", "--drafts", folder })
  assert_true(status ~= 0 and output:find("colon", 1, true) ~= nil, "drafts refused: " .. output)
  output, status = device.run({ HOST, "pull", "5", device.root .. "/out:1" })
  assert_true(status ~= 0 and output:find("colon", 1, true) ~= nil, "out refused: " .. output)
  assert_true(not device.reached(), "nothing reached a device: " .. table.concat(device.calls(), "\n"))
  assert_true(device.first_call("git ") == nil, "no export was made")
end)

-- No command line reaches mirror with one of these sources (push's sources
-- are its own export and a drafts folder checked first), so the script is
-- run with its command dispatch cut off and a call to mirror in its place:
-- the script's own mirror, on the fakes. These pin existing behavior.
test("mirror refuses an unsafe source and never runs rsync (#1324)", function()
  local device = fake_device()
  local text = command_output("sed '/^case \\$command in$/,$d' " .. shell_quote(DEVICE))
  assert_true(text:find("mirror()", 1, true) ~= nil and text:find("case $command in", 1, true) == nil, "the dispatch is cut")
  local script = device.root .. "/mirror-only.sh"
  write_text(script, text .. 'mirror "$MIRROR_SOURCE" "we@$host:dust/code/strata" --checksum\n'
    .. 'echo mirrored\n')
  local file = device.root .. "/a-file"
  write_text(file, "not a folder")
  -- a real folder holding a colon, so only the colon check can refuse it
  local colon_folder = device.root .. "/a:b"
  mkdir(colon_folder)
  -- each row's refusal text is its own check's: the first three quote the source
  -- (the colon or empty or / branch), and none of them says "not a folder"
  local cases = {
    { "empty", "", "refusing to mirror from ''" },
    { "/", "/", "refusing to mirror from '/'" },
    { "a colon", colon_folder, "refusing to mirror from '" .. colon_folder .. "'" },
    { "not a folder", file, "refusing to mirror from " .. file .. ": not a folder" },
  }
  for _, case in ipairs(cases) do
    local output = command_output("cd " .. shell_quote(device.root) .. " && env -u STRATA_NORNS_HOST PATH="
      .. shell_quote(device.root .. "/bin:/usr/bin:/bin") .. " TMPDIR=" .. shell_quote(device.root)
      .. " HOME=" .. shell_quote(device.workstation_home) .. " MIRROR_SOURCE=" .. shell_quote(case[2]) .. " /bin/sh " .. shell_quote(script) .. " " .. HOST
      .. " push 2>&1; echo \"exit=$?\"")
    assert_true(output:find(case[3], 1, true) ~= nil, case[1] .. " refused: " .. output)
    assert_true(not output:find("exit=0", 1, true) and output:find("mirrored", 1, true) == nil, case[1] .. " ended the script: " .. output)
    if case[1] ~= "not a folder" then
      assert_true(output:find("not a folder", 1, true) == nil, case[1] .. " is refused by its own check: " .. output)
    end
  end
  for _, line in ipairs(device.calls()) do
    assert_true(not line:match("^rsync "), "rsync never ran: " .. line)
  end
  assert_true(not device.reached(), "nothing reached a device")
end)

-- mirror's targets guard the script's one recursive delete (#1921): any
-- target but its list's refuses before rsync runs, so a mirror of an empty
-- folder (push's emptying of an installed copy) deletes nothing else
test("mirror refuses a target outside its list and never runs rsync (#1921)", function()
  local device = fake_device()
  local text = command_output("sed '/^case \\$command in$/,$d' " .. shell_quote(DEVICE))
  assert_true(text:find("mirror()", 1, true) ~= nil and text:find("case $command in", 1, true) == nil, "the dispatch is cut")
  local script = device.root .. "/mirror-target.sh"
  write_text(script, text .. 'mirror "$MIRROR_SOURCE" "$MIRROR_TARGET"\necho mirrored\n')
  local empty = device.root .. "/empty-source"
  mkdir(empty)
  local mine = device.root .. "/workstation-folder"
  mkdir(mine); write_text(mine .. "/keep.txt", "the workstation's")
  device.file("dust/data/strata/scenes.data", "the player's scenes")
  device.file("dust/audio/strata/factory/tide-1/sub/a.wav", "installed")
  device.file("dust/audio/strata/2026-11-30-buf1.wav", "the player's take")
  local function mirror_to(target)
    write_text(device.log, "")
    return command_output("cd " .. shell_quote(device.root) .. " && env -u STRATA_NORNS_HOST PATH="
      .. shell_quote(device.root .. "/bin:/usr/bin:/bin") .. " TMPDIR=" .. shell_quote(device.root)
      .. " HOME=" .. shell_quote(device.workstation_home) .. " MIRROR_SOURCE=" .. shell_quote(empty)
      .. " MIRROR_TARGET=" .. shell_quote(target) .. " /bin/sh " .. shell_quote(script) .. " " .. HOST
      .. " push 2>&1; echo \"exit=$?\"")
  end
  local remote = "we@" .. HOST .. ":"
  for _, target in ipairs({ remote .. "dust/data/strata", remote .. "dust/audio/strata",
      remote .. "dust/audio/strata/factory/tide-1/sub", remote .. "dust/audio/strata/factory/",
      remote .. "dust/audio/strata/factory/..", mine }) do
    local output = mirror_to(target)
    assert_true(output:find("refusing to delete " .. target .. "\n", 1, true) ~= nil, target .. " refused: " .. output)
    assert_true(not output:find("exit=0", 1, true) and not output:find("mirrored", 1, true), target .. " ended the script: " .. output)
    for _, line in ipairs(device.calls()) do
      assert_true(not line:match("^rsync "), target .. ": rsync never ran: " .. line)
    end
  end
  assert_equal(device.text("dust/data/strata/scenes.data"), "the player's scenes", "the data folder is untouched")
  assert_equal(device.text("dust/audio/strata/factory/tide-1/sub/a.wav"), "installed", "and the installed copy")
  assert_equal(device.text("dust/audio/strata/2026-11-30-buf1.wav"), "the player's take", "and the player's audio")
  assert_equal(file_text(mine .. "/keep.txt"), "the workstation's", "and the workstation's folder")
  -- a target on its list goes ahead: an installed copy emptied
  local output = mirror_to(remote .. "dust/audio/strata/factory/tide-1")
  assert_true(output:find("mirrored", 1, true) ~= nil, "an installed copy is a target: " .. output)
  assert_true(not device.has("dust/audio/strata/factory/tide-1/sub"), "emptied")
end)

test("push fails, saying so, when it cannot ask whether a draft's installed audio is there", function()
  local device = fake_device()
  device.export({ ["strata.lua"] = "-- new" })
  device.file("dust/code/strata/strata.lua", "-- old")
  device.file("dust/audio/strata/factory/tide-1/a.wav")
  local drafts = drafts_folder(device, { { key = "tide", name = "tide", version = 1 } })
  device.ssh_fails()
  local output, status = device.run({ HOST, "push", "main", "--drafts", drafts })
  assert_true(status ~= 0, output)
  assert_true(output:find("dust/audio/strata/factory/tide-1", 1, true) ~= nil and output:find("could not", 1, true) ~= nil,
    "names the installed copy it could not check: " .. output)
end)

---------------------------------------------------------------------------
-- pull
---------------------------------------------------------------------------

test("pull copies a PSET's files and the audio its buffer lines name", function()
  local device = fake_device()
  local data = "dust/data/strata/"
  device.file(data .. "strata-05.pset", table.concat({ "-- tuned",
    '"buf1_file": /home/we/dust/audio/strata/factory/cuts-1/beat.wav',
    '"buf2_file": /home/we/dust/audio/strata/factory/cuts-1/beat.wav',
    '"buf3_file": /home/we/dust/audio/strata/factory/cuts-1/an air.wav\r',
    '"buf4_file": /home/we/dust/audio/',
    '"buf5_file": -', '"v1_level": 0.5', "" }, "\n"))
  for _, suffix in ipairs({ ".scenes.data", ".macros.data", ".matrix.data", ".gestures.data", ".sequences.data" }) do
    device.file(data .. "strata-05" .. suffix)
  end
  for _, name in ipairs({ "samples.data", "buffers.data", "performance_active.data", "strata-06.pset" }) do
    device.file(data .. name)
  end
  device.file("dust/audio/strata/factory/cuts-1/beat.wav", "beat")
  device.file("dust/audio/strata/factory/cuts-1/an air.wav", "air")
  device.file("dust/audio/strata/factory/cuts-1/unused.wav", "unused")
  local out = device.root .. "/pulled"
  local output, status = device.run({ HOST, "pull", "5", out })
  assert_equal(status, 0, output)
  local names = {}
  for name in command_output("ls " .. shell_quote(out .. "/data")):gmatch("[^\n]+") do names[#names + 1] = name end
  assert_equal(table.concat(names, " "), "buffers.data performance_active.data samples.data strata-05.gestures.data "
    .. "strata-05.macros.data strata-05.matrix.data strata-05.pset strata-05.scenes.data strata-05.sequences.data",
    "the PSET, its five side files and the three data files")
  assert_equal(file_text(out .. "/audio/strata/factory/cuts-1/beat.wav"), "beat", "at its path under dust/audio/")
  assert_equal(file_text(out .. "/audio/strata/factory/cuts-1/an air.wav"), "air", "a name with a space")
  assert_true(not exists(out .. "/audio/strata/factory/cuts-1/unused.wav"), "only the files the lines name")
  local copies = 0
  for _, line in ipairs(device.calls()) do
    if line:find("beat.wav]", 1, true) then copies = copies + 1 end
  end
  assert_equal(copies, 1, "two slots naming one file copy it once")
end)

-- the script writes samples.data and buffers.data only on a change or at
-- cleanup, and pack takes a data folder without them (#1363)
test("pull copies a PSET whose device has no samples.data or buffers.data", function()
  local device = fake_device()
  local data = "dust/data/strata/"
  device.file(data .. "strata-02.pset", '"v1_level": 0.5\n')
  for _, name in ipairs({ "strata-02.scenes.data", "strata-02.macros.data", "strata-02.matrix.data",
      "strata-02.gestures.data", "strata-02.sequences.data", "performance_active.data" }) do
    device.file(data .. name)
  end
  local out = device.root .. "/pulled"
  local output, status = device.run({ HOST, "pull", "2", out })
  assert_equal(status, 0, output)
  assert_true(output:find("no samples.data", 1, true) ~= nil and output:find("no buffers.data", 1, true) ~= nil,
    "says which it did not find: " .. output)
  assert_true(exists(out .. "/data/strata-02.pset") and exists(out .. "/data/performance_active.data"))
  assert_true(not exists(out .. "/data/samples.data"), "none made up")
  -- a required file missing still fails
  os.remove(device.home .. "/" .. data .. "strata-02.macros.data")
  output, status = device.run({ HOST, "pull", "2", device.root .. "/pulled-2" })
  assert_true(status ~= 0 and output:find("strata-02.macros.data", 1, true) ~= nil, "a side file is needed: " .. output)
end)

-- an earlier pull on the workstation is never written over (#1921)
test("pull refuses an out folder that already holds data/ or audio/, writing nothing", function()
  local device = fake_device()
  local data = "dust/data/strata/"
  device.file(data .. "strata-04.pset", '"buf1_file": /home/we/dust/audio/strata/factory/cuts-1/beat.wav\n')
  for _, name in ipairs({ "strata-04.scenes.data", "strata-04.macros.data", "strata-04.matrix.data",
      "strata-04.gestures.data", "strata-04.sequences.data", "samples.data", "buffers.data", "performance_active.data" }) do
    device.file(data .. name, "the device's " .. name)
  end
  device.file("dust/audio/strata/factory/cuts-1/beat.wav", "the device's beat")
  for _, held in ipairs({ "data/strata-04.pset", "audio/strata/factory/cuts-1/beat.wav" }) do
    local out = device.root .. "/earlier-" .. held:match("^(%a+)")
    mkdir((out .. "/" .. held):match("^(.*)/[^/]*$"))
    write_text(out .. "/" .. held, "an earlier pull's")
    write_text(device.log, "")
    local output, status = device.run({ HOST, "pull", "4", out })
    assert_true(status ~= 0 and output:find("already holds data/ or audio/", 1, true) ~= nil, held .. ": refused: " .. output)
    assert_equal(file_text(out .. "/" .. held), "an earlier pull's", held .. ": the earlier pull is untouched")
    assert_true(not device.reached(), held .. ": nothing copied: " .. table.concat(device.calls(), "\n"))
  end
end)

test("pull refuses a buffer line outside the factory audio, copying no audio", function()
  local device = fake_device()
  local data = "dust/data/strata/"
  device.file(data .. "strata-07.pset", '"buf1_file": /home/we/dust/audio/strata/factory/cuts-1/beat.wav\n'
    .. '"buf2_file": /home/we/dust/audio/tape/mine.wav\n')
  for _, name in ipairs({ "strata-07.scenes.data", "strata-07.macros.data", "strata-07.matrix.data",
      "strata-07.gestures.data", "strata-07.sequences.data", "samples.data", "buffers.data", "performance_active.data" }) do
    device.file(data .. name)
  end
  device.file("dust/audio/strata/factory/cuts-1/beat.wav", "beat")
  device.file("dust/audio/tape/mine.wav", "mine")
  local out = device.root .. "/pulled"
  local output, status = device.run({ HOST, "pull", "07", out })
  assert_true(status ~= 0, output)
  assert_true(output:find("/home/we/dust/audio/tape/mine.wav", 1, true) ~= nil, "names the line: " .. output)
  for _, line in ipairs(device.calls()) do
    assert_true(not line:find("dust/audio", 1, true), "no audio copied: " .. line)
  end
end)

---------------------------------------------------------------------------
-- #1276's WAVs (take-saves)
---------------------------------------------------------------------------

-- save_latency.lua's saves land in a folder of its own, which take-saves
-- copies to the workstation and empties file by file (#1363)
local SAVES = "dust/audio/strata/save-latency/"

test("take-saves copies the measurement's WAVs and removes exactly those, by name", function()
  local device = fake_device()
  device.file(SAVES .. "20261201-101500-buf1.wav", "one")
  device.file(SAVES .. "20261201-101500-buf2.wav", "two")
  device.file("dust/audio/strata/20261201-090000-buf1.wav", "the player's save")
  local out = device.root .. "/saves"
  local output, status = device.run({ HOST, "take-saves", out })
  assert_equal(status, 0, output)
  assert_equal(file_text(out .. "/20261201-101500-buf1.wav"), "one")
  assert_equal(file_text(out .. "/20261201-101500-buf2.wav"), "two")
  assert_true(output:find(out, 1, true) ~= nil, "the copy's path printed: " .. output)
  assert_true(not device.has(SAVES), "the measurement's folder is gone")
  assert_equal(device.text("dust/audio/strata/20261201-090000-buf1.wav"), "the player's save", "the player's audio stays")
  -- no mirror (mirror's rsync runs with -rlpt), and each removal a single file's
  for _, line in ipairs(device.calls()) do
    assert_true(not (line:match("^rsync ") and line:find("[-rlpt]", 1, true)), "no mirror: " .. line)
    for flag in line:gmatch("rm (%S+)") do assert_equal(flag, "-f", "a file's removal: " .. line) end
  end
  output, status = device.run({ HOST, "take-saves", device.root .. "/saves-2" })
  assert_true(status ~= 0 and output:find("no WAV", 1, true) ~= nil, "nothing to take: " .. output)
  output, status = device.run({ HOST, "take-saves", out })
  assert_true(status ~= 0 and output:find("already there", 1, true) ~= nil, "a copy is never overwritten: " .. output)
end)

-- a save that lands between the copy and the removal stays, and is named (#1363)
test("take-saves says what is left on the device when a save arrives after its copy", function()
  local device = fake_device()
  device.file(SAVES .. "20261201-101500-buf1.wav", "one")
  device.before_remote({ 'case $1 in *"rm -f"*) echo late > dust/audio/strata/save-latency/20261201-101600-buf1.wav ;; esac' })
  local output, status = device.run({ HOST, "take-saves", device.root .. "/saves" })
  assert_equal(status, 0, output)
  assert_true(output:find("left on the device", 1, true) ~= nil and output:find("20261201-101600-buf1.wav", 1, true) ~= nil,
    "names what is left: " .. output)
  assert_equal(device.text(SAVES .. "20261201-101600-buf1.wav"), "late\n", "the late save stays")
  assert_true(not device.has(SAVES .. "20261201-101500-buf1.wav"), "the copied one is removed")
end)

test("take-saves removes nothing while a save is written or when its copy fails", function()
  local device = fake_device()
  device.file(SAVES .. "20261201-101500-buf1.wav", "one")
  device.file(SAVES .. "20261201-101500-buf2.wav.3-1.part", "being written")
  local output, status = device.run({ HOST, "take-saves", device.root .. "/saves" })
  assert_true(status ~= 0 and output:find("20261201-101500-buf2.wav.3-1.part", 1, true) ~= nil, "refused: " .. output)
  assert_true(output:find("ssh we@" .. HOST .. " \"rm -- 'dust/audio/strata/save-latency/20261201-101500-buf2.wav.3-1.part'\"",
    1, true) ~= nil, "a crashed save's .part: how to remove it (#1363): " .. output)
  assert_equal(device.text(SAVES .. "20261201-101500-buf1.wav"), "one", "nothing removed")
  os.remove(device.home .. "/" .. SAVES .. "20261201-101500-buf2.wav.3-1.part")
  device.rsync_fails_on("save-latency")
  output, status = device.run({ HOST, "take-saves", device.root .. "/saves-failed" })
  assert_true(status ~= 0 and output:find("nothing was removed", 1, true) ~= nil, "a failed copy: " .. output)
  assert_equal(device.text(SAVES .. "20261201-101500-buf1.wav"), "one", "nothing removed")
end)

-- the removal compares the WAVs with their copies in its own command (#1921)
test("take-saves removes nothing when a WAV changes between its copy and the removal, and names the copy", function()
  local device = fake_device()
  device.file(SAVES .. "20261201-101500-buf1.wav", "one")
  device.file(SAVES .. "20261201-101500-buf2.wav", "two")
  device.before_remote({ 'case $1 in *"rm -f"*) echo rewritten > dust/audio/strata/save-latency/20261201-101500-buf2.wav ;; esac' })
  local out = device.root .. "/saves"
  local output, status = device.run({ HOST, "take-saves", out })
  assert_true(status ~= 0 and output:find("differs from its copy", 1, true) ~= nil and output:find(out, 1, true) ~= nil,
    "refused, naming the copy: " .. output)
  assert_equal(device.text(SAVES .. "20261201-101500-buf2.wav"), "rewritten\n", "the changed WAV stays")
  assert_equal(device.text(SAVES .. "20261201-101500-buf1.wav"), "one", "and the unchanged one")
  assert_equal(file_text(out .. "/20261201-101500-buf2.wav"), "two", "the copy holds what was copied")
end)

-- only finished saves leave (#1921): anything else in the folder refuses
-- before a copy, and stays
test("take-saves refuses a name that is no save, touching nothing", function()
  for _, name in ipairs({ "notes.txt", ".20261201-101500-buf3.wav", "nested/20261201-101500-buf3.wav",
      "20261201 101500-buf3.wav" }) do
    local device = fake_device()
    device.file(SAVES .. "20261201-101500-buf1.wav", "one")
    device.file(SAVES .. name, "not a save")
    local out = device.root .. "/saves"
    local output, status = device.run({ HOST, "take-saves", out })
    local shown = name:match("^[^/]*")
    assert_true(status ~= 0 and output:find("holds " .. shown .. ",", 1, true) ~= nil
      and output:find("nothing was touched", 1, true) ~= nil, name .. ": refused, naming it: " .. output)
    assert_equal(device.text(SAVES .. name), "not a save", name .. ": it stays")
    assert_equal(device.text(SAVES .. "20261201-101500-buf1.wav"), "one", name .. ": the save stays")
    assert_true(not exists(out), name .. ": no copy made")
    assert_true(device.first_call("rsync ") == nil, name .. ": nothing copied")
  end
end)

-- save_latency.lua on the stubs: its saves go to the folder take-saves
-- empties, and the save name rule is the script's own again after it
test("save_latency saves into dust/audio/strata/save-latency/ and puts the save name back", function()
  local context = load_strata(); finish_startup(context)
  load_buffer(1, context.audio_dir .. "sample.wav")
  context.polls.fire("bufferState", context.polls.buffer_state_value(1, 1, 4))
  local normal = buffer_save_path(1)
  local env = setmetatable({
    print = function() end,
    osc = { send = function() end },
    _norns = { audio_get_xrun_count = function() return 0 end },
    clock = { run = function(fn) return fn() end, sleep = function() error("stopped here") end },
  }, { __index = _G })
  local trial = assert(loadfile(h.repo_root .. "/test/hardware/save_latency.lua", "t", env))()
  pcall(trial, 1)
  local saves = context.calls_named("saveBufferRequest")
  assert_equal(#saves, 1)
  local folder = _path.audio .. "strata/save-latency/"
  assert_equal(saves[1].args[2]:sub(1, #folder), folder, "the save went to the measurement's folder: " .. saves[1].args[2])
  assert_true(saves[1].args[2]:match("/%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%-buf1%.wav$") ~= nil,
    "under the name the script gives it: " .. saves[1].args[2])
  assert_equal(buffer_save_path(1):match("^(.*/)"), normal:match("^(.*/)"), "the next save goes where it always did")
end)

---------------------------------------------------------------------------
-- set-aside and restore
---------------------------------------------------------------------------

test("set-aside refuses when a kept folder exists", function()
  local device = fake_device()
  device.file("dust/data/strata/strata-01.pset", "mine")
  device.file("dust/data/strata-kept-2026-11-30/strata-01.pset", "older")
  local output, status = device.run({ HOST, "set-aside" })
  assert_true(status ~= 0, output)
  assert_true(output:find("strata-kept-2026-11-30", 1, true) ~= nil, "names the kept folder: " .. output)
  assert_equal(device.text("dust/data/strata/strata-01.pset"), "mine", "nothing moved")
  assert_equal(device.text("dust/data/strata-kept-2026-11-30/strata-01.pset"), "older")
end)

-- the rename refuses in its own remote command when the kept folder has
-- appeared since the listing, so mv never moves the data inside it (#1921)
test("set-aside refuses a kept folder that appears just before its rename, moving nothing", function()
  local device = fake_device()
  device.today("2026-12-01")
  device.file("dust/data/strata/strata-01.pset", "mine")
  device.before_remote({ 'case $1 in *"mv --"*) mkdir -p dust/data/strata-kept-2026-12-01 && echo older > dust/data/strata-kept-2026-12-01/scenes.data ;; esac' })
  local output, status = device.run({ HOST, "set-aside" })
  assert_true(status ~= 0 and output:find("nothing was set aside", 1, true) ~= nil, "refused: " .. output)
  assert_equal(device.text("dust/data/strata/strata-01.pset"), "mine", "the data folder stays in place")
  assert_equal(table.concat(device.listing("dust/data/strata-kept-2026-12-01"), " "), "scenes.data",
    "nothing moved into the kept folder")
  assert_true(output:find("set aside as", 1, true) == nil, "no set-aside reported: " .. output)
end)

-- a rename whose ssh exits 255 may have gone through, its reply lost: the
-- device is asked again, as restore's rename back does (#1919)
test("set-aside asks the device again when its rename's connection drops, and says what it found", function()
  local kept = "dust/data/strata-kept-2026-12-01"
  -- the rename went through and its reply was lost
  local device = fake_device()
  device.today("2026-12-01")
  device.file("dust/data/strata/strata-01.pset", "mine")
  device.ssh_reply_lost_on("mv --")
  local output, status = device.run({ HOST, "set-aside" })
  assert_equal(status, 0, "the data is set aside: " .. output)
  assert_true(output:find("set aside as " .. kept, 1, true) ~= nil
    and output:find("run restore before the session ends", 1, true) ~= nil, "says so, with the reminder: " .. output)
  assert_true(output:find('strata_file(<scenes>, "strata-kept-2026-12-01")', 1, true) ~= nil, "and the preset reload call: " .. output)
  assert_true(output:find("nothing was set aside", 1, true) == nil, output)
  assert_equal(device.text(kept .. "/strata-01.pset"), "mine")
  -- the connection dropped before the rename ran
  local before = fake_device()
  before.today("2026-12-01")
  before.file("dust/data/strata/strata-01.pset", "mine")
  before.ssh_fails_on("mv --")
  output, status = before.run({ HOST, "set-aside" })
  assert_true(status ~= 0 and output:find("nothing was set aside", 1, true) ~= nil, "nothing set aside: " .. output)
  assert_true(output:find("run restore", 1, true) == nil, "no reminder to restore: " .. output)
  assert_equal(before.text("dust/data/strata/strata-01.pset"), "mine", "the data folder is in place")
  assert_true(not before.has(kept), "no kept folder")
  -- the rename went through, and the device cannot be asked again
  local unknown = fake_device()
  unknown.today("2026-12-01")
  unknown.file("dust/data/strata/strata-01.pset", "mine")
  unknown.ssh_reply_lost_on("mv --")
  unknown.ssh_fails_on("echo moved")
  output, status = unknown.run({ HOST, "set-aside" })
  assert_true(status ~= 0 and output:find("unknown", 1, true) ~= nil and output:find(kept, 1, true) ~= nil,
    "the state unknown, naming the kept folder to check: " .. output)
  assert_true(output:find("nothing was set aside", 1, true) == nil, "never that nothing was set aside: " .. output)
  assert_true(unknown.first_call("echo moved") ~= nil, "it tried to ask: " .. table.concat(unknown.calls(), "\n"))
  -- the rename went through, and a new dust/data/strata appeared before the
  -- device was asked again: neither renamed nor in place
  local neither = fake_device()
  neither.today("2026-12-01")
  neither.file("dust/data/strata/strata-01.pset", "mine")
  neither.ssh_reply_lost_on("mv --")
  neither.before_remote({ 'case $1 in *"echo moved"*) mkdir -p dust/data/strata ;; esac' })
  output, status = neither.run({ HOST, "set-aside" })
  assert_true(status ~= 0 and output:find("answered neither as renamed nor as in place", 1, true) ~= nil
    and output:find("unknown", 1, true) ~= nil and output:find(kept, 1, true) ~= nil,
    "the device's answer named, the state unknown, the kept folder to check: " .. output)
  assert_true(output:find("could not be asked again", 1, true) == nil and output:find("nothing was set aside", 1, true) == nil,
    output)
  assert_equal(neither.text(kept .. "/strata-01.pset"), "mine", "the kept folder holds the data")
end)

-- The REPL's line that clears the script and asks what is loaded
local CLEAR = "[--text=norns.script.clear()"

test("set-aside ends the running script through the REPL before it renames the folder", function()
  local device = fake_device()
  device.file("dust/data/strata/strata-01.pset", "mine")
  local output, status = device.run({ HOST, "set-aside" })
  assert_equal(status, 0, output)
  local clear, rename = device.first_call(CLEAR), device.first_call("mv --")
  assert_true(clear ~= nil and rename ~= nil and clear < rename,
    "the clear is sent and answered before the rename: " .. table.concat(device.calls(), "\n"))
  assert_true(output:find('strata_file(<scenes>, "strata-kept-' .. today() .. '")', 1, true) ~= nil,
    "the preset reload measurement's call, with the folder's name (#1363): " .. output)
  assert_true(device.calls()[clear]:find("[5555]", 1, true) ~= nil, "to matron")
end)

-- matron's clear frees the engine asynchronously in sclang (#1363): the
-- rename waits for sclang's Crone.engine to be nil and for no engine write
-- (a .part) left in the data folder
test("set-aside waits for the engine to free and for its writes to end before the rename", function()
  local device = fake_device()
  device.file("dust/data/strata/strata-01.pset", "mine")
  local output, status = device.run({ HOST, "set-aside" })
  assert_equal(status, 0, output)
  local clear, engine, rename = device.first_call(CLEAR), device.first_call("[5556]"), device.first_call("mv --")
  assert_true(clear ~= nil and engine ~= nil and rename ~= nil and clear < engine and engine < rename,
    "the clear, then sclang asked, then the rename: " .. table.concat(device.calls(), "\n"))
  assert_true(device.calls()[engine]:find("Crone.engine.isNil", 1, true) ~= nil, device.calls()[engine])
end)

test("set-aside refuses, touching nothing, while sclang answers that the engine is still there", function()
  local device = fake_device()
  device.file("dust/data/strata/strata-01.pset", "mine")
  device.repl_sc("strata-device: engine=false\n-> strata-device: engine=false\n")
  local output, status = device.run({ HOST, "set-aside" })
  assert_true(status ~= 0 and output:find("still there", 1, true) ~= nil and output:find("nothing was touched", 1, true) ~= nil,
    "refused: " .. output)
  assert_true(device.first_call("mv --") == nil and device.has("dust/data/strata/strata-01.pset"), "no rename")
  assert_true(device.first_call("sleep [1]") ~= nil, "it asked again a second apart")
end)

-- sclang's answer is read from source, never seen on a device: one that
-- cannot be read (no reply, a refused connection, other text) is no
-- refusal but a fixed wait, with a line showing what came (#1363)
test("set-aside waits a fixed time when sclang's answer cannot be read, and shows what came", function()
  local cases = { { "", '""' }, { "Traceback: ConnectionRefusedError\n", '"Traceback: ConnectionRefusedError' },
    { "-> nil\nstrata-device: engine=maybe\n", "engine=maybe" } }
  for _, case in ipairs(cases) do
    local device = fake_device()
    device.file("dust/data/strata/strata-01.pset", "mine")
    device.repl_sc(case[1])
    local output, status = device.run({ HOST, "set-aside" })
    assert_equal(status, 0, output)
    assert_true(output:find("could not be read", 1, true) ~= nil and output:find(case[2], 1, true) ~= nil,
      "the line shows what came (" .. case[2] .. "): " .. output)
    local waited, rename = device.first_call("sleep [5]"), device.first_call("mv --")
    assert_true(waited ~= nil and rename ~= nil and waited < rename, "the fixed wait before the rename: "
      .. table.concat(device.calls(), "\n"))
    assert_true(device.first_call(".part") ~= nil and device.first_call(".part") < rename, "the .part check still runs")
  end
  -- an answer in another form (a false with a trailing CR, terminal codes)
  -- takes the fallback, and its line shows only plain text
  local odd = fake_device()
  odd.file("dust/data/strata/strata-01.pset", "mine")
  odd.repl_sc("strata-device: engine=false\r\n\27[0m done\n")
  local shown, odd_status = odd.run({ HOST, "set-aside" })
  assert_equal(odd_status, 0, shown)
  local line = shown:match("[^\n]*could not be read[^\n]*") or ""
  assert_true(line:find('engine=false?|?[0m done"', 1, true) ~= nil, "control characters shown as ?: " .. line)
  assert_true(not line:find("[%c]"), "no control character printed: " .. line)
  -- a clean answer waits no fixed time
  local device = fake_device()
  device.file("dust/data/strata/strata-01.pset", "mine")
  local output, status = device.run({ HOST, "set-aside" })
  assert_equal(status, 0, output)
  assert_true(device.first_call("sleep [5]") == nil and output:find("could not be read", 1, true) == nil, output)
end)

test("set-aside refuses a .part that stays whether sclang's answer was read or not", function()
  for _, answer in ipairs({ "strata-device: engine=true\n", "" }) do
    local device = fake_device()
    device.file("dust/data/strata/strata-01.pset", "mine")
    device.file("dust/data/strata/buf2.peaks.9-1.part", "left")
    device.repl_sc(answer)
    local output, status = device.run({ HOST, "set-aside" })
    assert_true(status ~= 0 and output:find("rm -- 'dust/data/strata/buf2.peaks.9-1.part'", 1, true) ~= nil,
      "refused with the removal (answer " .. answer .. "): " .. output)
    assert_true(device.first_call("mv --") == nil, "no rename")
  end
end)

test("set-aside waits out an engine write's .part, and refuses one that stays", function()
  local device = fake_device()
  device.file("dust/data/strata/strata-01.pset", "mine")
  device.file("dust/data/strata/buf1.peaks.7-3.part", "in flight")
  -- the mover renames it after the first look
  device.before_remote({ 'case $1 in *".part"*) if [ -f looked ]; then mv dust/data/strata/buf1.peaks.7-3.part dust/data/strata/buf1.peaks; fi; : > looked ;; esac' })
  local output, status = device.run({ HOST, "set-aside" })
  assert_equal(status, 0, output)
  assert_equal(device.text("dust/data/strata-kept-" .. today() .. "/buf1.peaks"), "in flight", "renamed before the move")
  local stuck = fake_device()
  stuck.file("dust/data/strata/strata-01.pset", "mine")
  stuck.file("dust/data/strata/buf2.peaks.9-1.part", "left")
  output, status = stuck.run({ HOST, "set-aside" })
  assert_true(status ~= 0 and output:find("buf2.peaks.9-1.part", 1, true) ~= nil, "names the .part: " .. output)
  assert_true(output:find("rm -- 'dust/data/strata/buf2.peaks.9-1.part'", 1, true) ~= nil, "says how to remove it: " .. output)
  assert_true(stuck.first_call("mv --") == nil and stuck.has("dust/data/strata/buf2.peaks.9-1.part"), "nothing touched")
end)

test("set-aside and restore refuse, touching nothing, when the REPL does not answer", function()
  local device = fake_device()
  device.file("dust/data/strata/strata-01.pset", "mine")
  device.repl("", 3)
  local output, status = device.run({ HOST, "set-aside" })
  assert_true(status ~= 0 and output:find("did not answer", 1, true) ~= nil, "set-aside refused: " .. output)
  assert_true(device.first_call("mv --") == nil and device.has("dust/data/strata/strata-01.pset"), "no rename")
  device.file("dust/data/strata-kept-" .. today() .. "/strata-01.pset", "kept")
  output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0 and output:find("did not answer", 1, true) ~= nil, "restore refused: " .. output)
  assert_true(device.first_call("rm -f") == nil and device.first_call("mv --") == nil, "no delete and no rename")
  assert_equal(device.text("dust/data/strata/strata-01.pset"), "mine")
end)

test("set-aside and restore refuse when a script is still loaded after the clear", function()
  local device = fake_device()
  device.file("dust/data/strata/strata-01.pset", "mine")
  device.repl("# script clear\nstrata-device: script=strata\n")
  local output, status = device.run({ HOST, "set-aside" })
  assert_true(status ~= 0 and output:find("still loaded", 1, true) ~= nil, "set-aside refused: " .. output)
  assert_true(device.first_call("mv --") == nil, "no rename")
  device.file("dust/data/strata-kept-" .. today() .. "/strata-01.pset", "kept")
  output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0 and output:find("still loaded", 1, true) ~= nil, "restore refused: " .. output)
  assert_true(device.first_call("rm -f") == nil and device.first_call("mv --") == nil, "no delete and no rename")
end)

test("restore refuses, listing the files, when the first run's folder holds a PSET", function()
  local device = fake_device()
  device.file("dust/data/strata-kept-" .. today() .. "/strata-01.pset", "mine")
  device.file("dust/data/strata/scenes.data")
  device.file("dust/data/strata/factory.data")
  device.file("dust/data/strata/strata-02.pset", "saved during the check")
  device.file("dust/data/strata/strata-02.scenes.data")
  local output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0, output)
  for _, name in ipairs({ "strata-02.pset", "strata-02.scenes.data", "scenes.data", "factory.data" }) do
    assert_true(output:find(name, 1, true) ~= nil, "lists " .. name .. ": " .. output)
  end
  assert_equal(device.text("dust/data/strata/strata-02.pset"), "saved during the check", "nothing removed")
  assert_equal(device.text("dust/data/strata-kept-" .. today() .. "/strata-01.pset"), "mine", "the kept folder stays")
end)

-- only the top-level names are on the first-run list: a file inside
-- tunings/ is a player's tuning (#1921)
test("restore refuses a file inside tunings/, listing it and removing nothing", function()
  local device = fake_device()
  local kept = "dust/data/strata-kept-" .. today()
  device.file(kept .. "/strata-01.pset", "mine")
  device.file("dust/data/strata/scenes.data", "first run")
  device.file("dust/data/strata/tunings/mine.scl", "a tuning")
  local output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0 and output:find("holds more than a first run writes", 1, true) ~= nil, "refused: " .. output)
  local listed = output:match("Not a first run's:\n(.-)\n[^ ]") or ""
  assert_true(listed:find("tunings/mine.scl", 1, true) ~= nil, "listed as not a first run's: " .. output)
  assert_equal(device.text("dust/data/strata/tunings/mine.scl"), "a tuning", "the tuning stays")
  assert_equal(device.text("dust/data/strata/scenes.data"), "first run", "nothing removed")
  assert_equal(device.text(kept .. "/strata-01.pset"), "mine", "the kept folder stays")
  assert_true(device.first_call("rm -f") == nil and device.first_call("mv --") == nil, "no delete and no rename")
end)

-- What restore says to do about entries no first run writes (#1363):
-- today's leftovers of the session it knows are removed by hand; anything
-- else is copied off first; an earlier day's may be the player's own
test("restore's refusal says what to remove by hand and what to copy off first", function()
  local device = fake_device()
  device.file("dust/data/strata-kept-" .. today() .. "/strata-01.pset", "mine")
  for _, name in ipairs({ "scenes.data", "strata-97.pset", "strata-97.scenes.data", "buf1.peaks.4-2.part",
      "strata-02.pset" }) do
    device.file("dust/data/strata/" .. name)
  end
  local output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0, output)
  for _, name in ipairs({ "strata-97.pset", "strata-97.scenes.data", "buf1.peaks.4-2.part" }) do
    assert_true(output:find("ssh we@" .. HOST .. " \"rm -- 'dust/data/strata/" .. name .. "'\"", 1, true) ~= nil,
      "how to remove " .. name .. ": " .. output)
  end
  assert_true(output:find("rm -- 'dust/data/strata/strata-02.pset'", 1, true) == nil, "no removal of a PSET it does not know")
  assert_true(output:find("copy each off", 1, true) ~= nil and output:find("strata-02.pset", 1, true) ~= nil, output)
  assert_equal(device.text("dust/data/strata/strata-97.pset"), "dust/data/strata/strata-97.pset", "nothing removed")
  local earlier = fake_device()
  earlier.file("dust/data/strata-kept-2026-11-30/strata-01.pset", "older")
  earlier.file("dust/data/strata/strata-97.pset")
  output, status = earlier.run({ HOST, "restore", "--kept", "2026-11-30" })
  assert_true(status ~= 0 and output:find("may be the player's own", 1, true) ~= nil, output)
  assert_true(output:find("rm --", 1, true) == nil, "no removal suggested beside the player's data: " .. output)
end)

-- Every failure after the first change names the kept folder and says to
-- run restore again
local function says_kept(output, kept)
  return output:find(kept, 1, true) ~= nil and output:find("run restore again", 1, true) ~= nil
end

-- Every name the script itself can write into the data folder in a session
-- by its own code (#1389): the backups .bak to .bak.9 of each data file it
-- sets aside (DATA_FILES.backups names), the scenes file's .kept names
-- (SCENE_LOAD.kept_suffix) and a load's give-way's .bak.dropped, which
-- data_files names after the first backup name
local SET_ASIDE_FILES = { "scenes.data", "buffers.data", "samples.data", "notes.data", "factory.data",
  "voices.data", "gestures.data", "sequences.data", "matrix.data", "macros.data", "grids.data", "io.data" }
-- data files the script never sets aside: the factory index is read only
-- and the performance files are the engine's
local NEVER_SET_ASIDE = { ["index.data"] = true, ["performance.data"] = true, ["performance_active.data"] = true }

local function session_file_names()
  local count = local_value("S").lib.data_files.DATA_FILES.backups
  local kept = local_value("S").lib.scenes.SCENE_LOAD.kept_suffix
  local names = { "scenes.data.bak.dropped" }
  for _, base in ipairs(SET_ASIDE_FILES) do
    for number = 1, count do
      names[#names + 1] = base .. ".bak" .. (number > 1 and ("." .. number) or "")
    end
  end
  for number = 1, count do
    names[#names + 1] = "scenes.data" .. kept .. (number > 1 and ("." .. number) or "")
  end
  return names
end

test("every data file and backup suffix the script's modules name is one restore knows (#1389)", function()
  local known = {}
  for _, base in ipairs(SET_ASIDE_FILES) do known[base] = true end
  local listing = command_output("cd " .. shell_quote(repo) .. " && grep -rhoE '\"[A-Za-z_0-9]+[.]data\"' lib")
  local found = 0
  for name in listing:gmatch('"([%w_]+%.data)"') do
    found = found + 1
    assert_true(known[name] or NEVER_SET_ASIDE[name], name .. " is a data file the helper's session files do not account for")
  end
  assert_true(found > 10, "the scan found the files")
  local suffixes = command_output("cd " .. shell_quote(repo) .. " && grep -rhoE 'backup_suffix = \"[^\"]*\"' lib")
  local suffix_count = 0
  for suffix in suffixes:gmatch('backup_suffix = "([^"]*)"') do
    suffix_count = suffix_count + 1
    assert_equal(suffix, ".bak", "a backup suffix the helper does not list")
  end
  assert_true(suffix_count > 5, "the scan found the suffixes")
end)

test("restore removes the backups a session's loads made, listing each (#1389)", function()
  local device = fake_device()
  local kept = "dust/data/strata-kept-" .. today()
  device.file(kept .. "/strata-01.pset", "mine")
  device.file("dust/data/strata/scenes.data", "live")
  device.file("dust/data/strata/factory.data")
  local names = session_file_names()
  for _, name in ipairs(names) do device.file("dust/data/strata/" .. name, "backup") end
  local output, status = device.run({ HOST, "restore" })
  assert_equal(status, 0, output)
  for _, name in ipairs(names) do
    assert_true(output:find(name, 1, true) ~= nil, "lists " .. name .. ": " .. output)
  end
  assert_equal(device.text("dust/data/strata/strata-01.pset"), "mine", "the kept folder is back")
  assert_true(device.text("dust/data/strata/scenes.data.bak") == nil, "the session's backup is gone")
end)

test("restore still refuses an unknown file beside the session's backups, naming it (#1389)", function()
  local device = fake_device()
  local kept = "dust/data/strata-kept-" .. today()
  device.file(kept .. "/strata-01.pset", "mine")
  device.file("dust/data/strata/scenes.data.bak", "backup")
  device.file("dust/data/strata/scenes.data.bak.10", "not a name a load writes")
  device.file("dust/data/strata/buffers.data.bak", "another file's")
  local output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0, output)
  assert_true(output:find("scenes.data.bak.10", 1, true) ~= nil, "names it: " .. output)
  assert_equal(device.text("dust/data/strata/scenes.data.bak"), "backup", "nothing removed")
  assert_equal(device.text(kept .. "/strata-01.pset"), "mine", "the kept folder stays")
end)

test("restore removes an empty first-run folder and renames the kept one back", function()
  local device = fake_device()
  device.file("dust/data/strata-kept-" .. today() .. "/strata-01.pset", "mine")
  mkdir(device.home .. "/dust/data/strata")
  local output, status = device.run({ HOST, "restore" })
  assert_equal(status, 0, output)
  assert_equal(device.text("dust/data/strata/strata-01.pset"), "mine")
end)

test("restore deletes by name: a file written after the listing survives, and it says so", function()
  local device = fake_device()
  local kept = "dust/data/strata-kept-" .. today()
  device.file(kept .. "/strata-01.pset", "mine")
  device.file("dust/data/strata/scenes.data", "first run")
  device.file("dust/data/strata/factory.data")
  -- the player saves a PSET between restore's listing and its delete
  device.before_remote({ 'case $1 in *"rm -f"*) echo late > dust/data/strata/strata-03.pset ;; esac' })
  local output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0, output)
  assert_true(says_kept(output, kept), "names the kept folder and says to run restore again: " .. output)
  assert_equal(device.text("dust/data/strata/strata-03.pset"), "late\n", "the late file survives")
  assert_equal(device.text(kept .. "/strata-01.pset"), "mine", "the kept folder stays")
  for _, line in ipairs(device.calls()) do
    assert_true(not (line:match("^rsync ") and line:find("dust/data", 1, true)), "no mirror into the data folder: " .. line)
  end
end)

test("restore says the connection failed when its removal's ssh fails (#1323)", function()
  local device = fake_device()
  local kept = "dust/data/strata-kept-" .. today()
  device.file(kept .. "/strata-01.pset", "mine")
  device.file("dust/data/strata/scenes.data", "first run")
  device.ssh_fails_on("; rmdir -- dust/data/strata")
  local output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0, output)
  assert_true(output:find("connection failed", 1, true) ~= nil, "says the connection failed: " .. output)
  assert_true(says_kept(output, kept), "names the kept folder and says to run restore again: " .. output)
  assert_true(output:find("written since the listing", 1, true) == nil, "does not blame a late file: " .. output)
  assert_true(output:find("still holds files", 1, true) == nil, "prints no list of what is left: " .. output)
  assert_equal(device.text(kept .. "/strata-01.pset"), "mine", "the kept folder stays")
  assert_true(device.first_call("mv --") == nil, "no rename ran: " .. table.concat(device.calls(), "\n"))
end)

test("restore says so when the rename back fails after the delete", function()
  local device = fake_device()
  local kept = "dust/data/strata-kept-" .. today()
  device.file(kept .. "/strata-01.pset", "mine")
  device.file("dust/data/strata/scenes.data", "first run")
  -- something makes the data folder again between the delete and the rename
  device.before_remote({ 'case $1 in *"mv --"*) mkdir -p dust/data/strata ;; esac' })
  local output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0, output)
  assert_true(says_kept(output, kept), "names the kept folder and says to run restore again: " .. output)
  assert_equal(device.text(kept .. "/strata-01.pset"), "mine", "the kept folder stays")
end)

test("restore says it is done when the rename back went through but its reply was lost (#1363)", function()
  local device = fake_device()
  local kept = "dust/data/strata-kept-" .. today()
  device.file(kept .. "/strata-01.pset", "mine")
  device.file("dust/data/strata/scenes.data", "first run")
  device.ssh_reply_lost_on("mv --")
  local output, status = device.run({ HOST, "restore" })
  assert_equal(status, 0, output)
  assert_true(output:find("renamed back", 1, true) ~= nil and output:find("run restore again", 1, true) == nil,
    "says it is done: " .. output)
  assert_equal(device.text("dust/data/strata/strata-01.pset"), "mine")
end)

test("restore refuses a kept folder from an earlier day unless --kept names it", function()
  local device = fake_device()
  device.file("dust/data/strata-kept-2026-11-30/strata-01.pset", "older")
  device.file("dust/data/strata/scenes.data", "weeks of the player's scenes")
  local output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0 and output:find("--kept 2026-11-30", 1, true) ~= nil, "refused, naming --kept: " .. output)
  assert_equal(device.text("dust/data/strata/scenes.data"), "weeks of the player's scenes", "nothing removed")
  assert_true(device.first_call(CLEAR) == nil, "the script is left running")
end)

test("restore's refusal of an earlier day's folder names both steps (#1323)", function()
  local device = fake_device()
  device.file("dust/data/strata-kept-2026-11-30/strata-01.pset", "older")
  device.file("dust/data/strata/scenes.data", "weeks of the player's scenes")
  local output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0, output)
  assert_true(output:find("restore --kept 2026-11-30", 1, true) ~= nil, "names --kept <that date>: " .. output)
  assert_true(output:find("--confirm", 1, true) ~= nil, "names --confirm: " .. output)
end)

-- An earlier day's kept folder (#1359): the listing-only run prints the
-- value the restoring run must be given, and the restoring run copies
-- dust/data/strata to the workstation, checked, before it removes anything

-- The value a listing-only run printed, or nil
local function confirm_value(output) return output:match("%-%-confirm (%d+)") end

-- A device whose data was set aside on 2026-11-30, with a first run's
-- folder holding these files {[name] = text}
local function earlier_day(files)
  local device = fake_device()
  device.file("dust/data/strata-kept-2026-11-30/strata-01.pset", "older")
  for name, text in pairs(files or { ["scenes.data"] = "first run" }) do device.file("dust/data/strata/" .. name, text) end
  return device
end

test("restore --yes, the one-call form, deletes nothing and names the two steps (#1359)", function()
  local device = earlier_day()
  for _, args in ipairs({ { "restore", "--kept", "2026-11-30", "--yes" }, { "restore", "--yes", "--kept", "2026-11-30" },
      { "restore", "--yes" } }) do
    local words = { HOST }
    for _, word in ipairs(args) do words[#words + 1] = word end
    local output, status = device.run(words)
    local shown = table.concat(args, " ")
    assert_true(status ~= 0, shown .. " refused: " .. output)
    assert_true(output:find("restore --kept <YYYY-MM-DD> --confirm <value>", 1, true) ~= nil
      and output:find("prints", 1, true) ~= nil, shown .. " names the two steps: " .. output)
    assert_true(output:find("nothing was touched", 1, true) ~= nil, shown .. ": " .. output)
  end
  assert_true(not device.reached(), "refused before ssh: " .. table.concat(device.calls(), "\n"))
  assert_equal(device.text("dust/data/strata/scenes.data"), "first run", "nothing removed")
end)

test("restore --kept an earlier day lists the files with their dates and prints the value it needs (#1359)", function()
  local device = earlier_day()
  local output, status = device.run({ HOST, "restore", "--kept", "2026-11-30" })
  assert_true(status ~= 0, "the listing restores nothing: " .. output)
  assert_true(output:find("scenes.data", 1, true) ~= nil and output:find(today(), 1, true) ~= nil,
    "the current files with their dates: " .. output)
  assert_true(confirm_value(output) ~= nil and output:find("restore --kept 2026-11-30 --confirm", 1, true) ~= nil,
    "the command and value to restore: " .. output)
  assert_true(device.first_call(CLEAR) ~= nil, "the script ended before the listing, so its cleanup cannot change it later")
  assert_true(device.first_call("rm -f") == nil and device.first_call("mv --") == nil, "nothing removed or renamed")
  for _, line in ipairs(device.calls()) do
    assert_true(not line:match("^rsync "), "nothing copied: " .. line)
  end
  assert_equal(device.text("dust/data/strata/scenes.data"), "first run")
  output, status = device.run({ HOST, "restore", "--kept", "2026-11-30", "--confirm", "x1" })
  assert_true(status ~= 0 and output:find("not a value", 1, true) ~= nil, "a value of digits only: " .. output)
  output, status = device.run({ HOST, "restore", "--confirm", "123" })
  assert_true(status ~= 0 and output:find("usage", 1, true) ~= nil, "--confirm needs --kept: " .. output)
  output, status = device.run({ HOST, "restore", "--kept", "2026-13-99" })
  assert_true(status ~= 0, "a date that is no date is refused: " .. output)
end)

test("restore refuses a value the listing no longer gives, touching nothing (#1359)", function()
  local device = earlier_day()
  local output = device.run({ HOST, "restore", "--kept", "2026-11-30" })
  local value = confirm_value(output)
  assert_true(value ~= nil, output)
  device.file("dust/data/strata/scenes.data", "the player saved again")
  local status
  output, status = device.run({ HOST, "restore", "--kept", "2026-11-30", "--confirm", value,
    "--copy-to", device.root .. "/copy" })
  assert_true(status ~= 0 and output:find("changed since", 1, true) ~= nil, "a stale value refused: " .. output)
  assert_true(output:find("restore --kept 2026-11-30", 1, true) ~= nil, "says to list it again: " .. output)
  assert_true(not exists(device.root .. "/copy"), "no copy made")
  assert_true(device.first_call("rm -f") == nil and device.first_call("mv --") == nil, "nothing removed or renamed")
  assert_equal(device.text("dust/data/strata/scenes.data"), "the player saved again")
  assert_equal(device.text("dust/data/strata-kept-2026-11-30/strata-01.pset"), "older")
end)

-- the session's backup names are today's only (#1389, #1921): beside an
-- earlier day's kept folder a .bak may be the player's own
test("an earlier day's restore refuses the session's backup names as the player's, removing nothing", function()
  local device = earlier_day({ ["scenes.data"] = "a week of scenes", ["scenes.data.bak"] = "the player's backup",
    ["macros.data.bak.2"] = "the player's older backup" })
  local output, status = device.run({ HOST, "restore", "--kept", "2026-11-30" })
  assert_true(status ~= 0 and output:find("may be the player's own", 1, true) ~= nil, "refused: " .. output)
  local listed = output:match("Not a first run's:\n(.-)\nThese may be") or ""
  assert_true(listed:find("scenes.data.bak", 1, true) ~= nil and listed:find("macros.data.bak.2", 1, true) ~= nil,
    "each listed as not a first run's: " .. output)
  assert_true(confirm_value(output) == nil, "no value to restore with: " .. output)
  assert_equal(device.text("dust/data/strata/scenes.data.bak"), "the player's backup", "the backup stays")
  assert_equal(device.text("dust/data/strata/macros.data.bak.2"), "the player's older backup")
  assert_equal(device.text("dust/data/strata/scenes.data"), "a week of scenes")
  assert_true(device.first_call("rm -f") == nil and device.first_call("mv --") == nil, "no delete and no rename")
end)

test("restore removes nothing when the copy to the workstation fails or differs (#1359)", function()
  local device = earlier_day({ ["scenes.data"] = "a week of scenes", ["macros.data"] = "macros" })
  local value = confirm_value((device.run({ HOST, "restore", "--kept", "2026-11-30" })))
  assert_true(value ~= nil)
  device.rsync_fails_on("dust/data/strata/")
  local copy = device.root .. "/copy-failed"
  local output, status = device.run({ HOST, "restore", "--kept", "2026-11-30", "--confirm", value, "--copy-to", copy })
  assert_true(status ~= 0 and output:find("copy", 1, true) ~= nil and output:find(copy, 1, true) ~= nil,
    "a failed copy refused, naming the copy: " .. output)
  assert_true(device.first_call("rm -f") == nil and device.first_call("mv --") == nil, "nothing removed or renamed")
  os.remove(device.root .. "/rsync-fails-on")
  -- a copy that ends without error but short of a file
  device.after_rsync({ 'rm -f -- "$1/macros.data"' })
  copy = device.root .. "/copy-short"
  output, status = device.run({ HOST, "restore", "--kept", "2026-11-30", "--confirm", value, "--copy-to", copy })
  assert_true(status ~= 0 and output:find("differs", 1, true) ~= nil and output:find(copy, 1, true) ~= nil,
    "a copy short of a file refused: " .. output)
  assert_true(device.first_call("rm -f") == nil and device.first_call("mv --") == nil, "nothing removed or renamed")
  assert_equal(device.text("dust/data/strata/scenes.data"), "a week of scenes")
  assert_equal(device.text("dust/data/strata/macros.data"), "macros")
  assert_equal(device.text("dust/data/strata-kept-2026-11-30/strata-01.pset"), "older")
end)

test("restore's failure after the copy repeats where the copy is (#1363)", function()
  local device = earlier_day({ ["scenes.data"] = "a week of scenes" })
  local value = confirm_value((device.run({ HOST, "restore", "--kept", "2026-11-30" })))
  device.ssh_fails_on("; rmdir -- dust/data/strata")
  local copy = device.root .. "/copy"
  local output, status = device.run({ HOST, "restore", "--kept", "2026-11-30", "--confirm", value, "--copy-to", copy })
  assert_true(status ~= 0, output)
  local stopped = output:find("restore stopped", 1, true)
  assert_true(stopped ~= nil and output:find("copy of dust/data/strata is at " .. copy, stopped, true) ~= nil,
    "the failure names the copy: " .. output)
end)

test("restore removes nothing when the folder changes after its copy (#1359)", function()
  local device = earlier_day({ ["scenes.data"] = "a week of scenes" })
  local value = confirm_value((device.run({ HOST, "restore", "--kept", "2026-11-30" })))
  -- written between the copy and the removal
  device.before_remote({ 'case $1 in *"rm -f"*) echo late > dust/data/strata/scenes.data ;; esac' })
  local output, status = device.run({ HOST, "restore", "--kept", "2026-11-30", "--confirm", value,
    "--copy-to", device.root .. "/copy" })
  assert_true(status ~= 0 and output:find("changed after", 1, true) ~= nil, "refused: " .. output)
  assert_true(output:find("strata-kept-2026-11-30", 1, true) ~= nil, "names the kept folder: " .. output)
  assert_equal(device.text("dust/data/strata/scenes.data"), "late\n", "nothing removed")
  assert_equal(device.text("dust/data/strata-kept-2026-11-30/strata-01.pset"), "older")
end)

test("restore's copy holds every file it removed, at a new folder outside the repository (#1359)", function()
  local files = { ["scenes.data"] = "a week of scenes", ["macros.data"] = "macros", ["buf1.peaks"] = "peaks" }
  local device = earlier_day(files)
  mkdir(device.home .. "/dust/data/strata/tunings")
  local value = confirm_value((device.run({ HOST, "restore", "--kept", "2026-11-30" })))
  -- refused before ssh: a copy folder in the repository, one already there, one with no parent
  mkdir(device.root .. "/taken")
  for _, case in ipairs({ { repo .. "/strata-copy", "working tree" }, { device.root .. "/taken/copy", "already there", device.root .. "/taken" },
      { device.root .. "/no/such/parent", "no folder" } }) do
    write_text(device.log, "")
    local args = { HOST, "restore", "--kept", "2026-11-30", "--confirm", value, "--copy-to", case[3] or case[1] }
    local output, status = device.run_refused(args, case[1])
    assert_true(status ~= 0 and output:find(case[2], 1, true) ~= nil, case[1] .. " refused: " .. output)
    assert_true(not device.reached(), case[1] .. ": before ssh")
  end
  -- nor in any other working tree of the repository (#1363): one of the
  -- test's own, which the fake git lists after the real ones, so the check
  -- runs in a checkout with no other tree (CI's) and whatever trees the
  -- machine has elsewhere (#1920)
  local tree = device.root .. "/another-tree"
  mkdir(tree)
  device.worktree(tree)
  write_text(device.log, "")
  local refused_output, refused_status = device.run_refused({ HOST, "restore", "--kept", "2026-11-30", "--confirm", value,
    "--copy-to", tree .. "/strata-copy-test" }, tree .. "/strata-copy-test")
  assert_true(refused_status ~= 0 and refused_output:find("inside a working tree of the repository", 1, true) ~= nil
    and refused_output:find("another-tree)", 1, true) ~= nil, "another working tree refused, named: " .. refused_output)
  assert_true(device.first_call("ssh ") == nil, "another working tree: before ssh")
  os.remove(device.root .. "/worktrees")
  -- the default: a new folder under the workstation's home, its path printed
  local output, status = device.run({ HOST, "restore", "--kept", "2026-11-30", "--confirm", value })
  assert_equal(status, 0, output)
  local copy = output:match("copied dust/data/strata to (%S+)")
  assert_true(copy ~= nil and copy:sub(1, #device.workstation_home + 1) == device.workstation_home .. "/",
    "the copy's path, under the workstation's home: " .. output)
  for name, text in pairs(files) do
    assert_equal(file_text(copy .. "/" .. name), text, name .. " copied byte for byte")
  end
  assert_true(exists(copy .. "/tunings"), "the folder too")
  assert_equal(device.text("dust/data/strata/strata-01.pset"), "older", "the kept folder is back")
  assert_equal(table.concat(device.listing("dust/data/strata"), " "), "strata-01.pset", "and only it")
  assert_true(not device.has("dust/data/strata-kept-2026-11-30"))
end)

-- The working trees the copy is kept out of come from git: a git that fails
-- inside the repository refuses, naming it; a helper with no repository
-- around it (an exported copy) has no working tree but its own folder (#1359)
test("restore refuses a copy folder when git cannot list the working trees", function()
  local device = earlier_day()
  local value = confirm_value((device.run({ HOST, "restore", "--kept", "2026-11-30" })))
  device.git_fails_on("worktree list")
  write_text(device.log, "")
  local output, status = device.run_refused({ HOST, "restore", "--kept", "2026-11-30", "--confirm", value,
    "--copy-to", device.root .. "/copy" }, device.root .. "/copy")
  assert_true(not device.reached(), "refused before ssh: " .. output)
  local refusal = output:match("device%.sh: ([^\n]*working trees[^\n]*)") or ""
  assert_true(status ~= 0 and refusal:find("the fake git failed", 1, true) ~= nil, "refused, naming git's failure: " .. output)
  assert_equal(device.text("dust/data/strata/scenes.data"), "first run", "nothing removed")
end)

test("restore from an exported copy, with no repository, guards only the script's own folder", function()
  local device = earlier_day()
  local export = device.root .. "/export"
  mkdir(export .. "/tools/factory")
  os.execute("cp " .. shell_quote(DEVICE) .. " " .. shell_quote(REPL) .. " " .. shell_quote(export .. "/tools/factory/"))
  local script = export .. "/tools/factory/device.sh"
  assert_true(command_output("git -C " .. shell_quote(export) .. " rev-parse --git-dir 2>&1"):find("not a git repository", 1, true)
    ~= nil, "the export is in no repository")
  local value = confirm_value((device.run({ HOST, "restore", "--kept", "2026-11-30" }, nil, script)))
  assert_true(value ~= nil)
  write_text(device.log, "")
  device.ssh_fails()
  local output, status = device.run({ HOST, "restore", "--kept", "2026-11-30", "--confirm", value,
    "--copy-to", export .. "/copy" }, nil, script)
  os.remove(device.root .. "/ssh-fails")
  assert_true(status ~= 0 and output:find("working tree", 1, true) ~= nil, "its own folder refused: " .. output)
  assert_true(not exists(export .. "/copy"), "nothing made in it")
  output, status = device.run({ HOST, "restore", "--kept", "2026-11-30", "--confirm", value,
    "--copy-to", device.root .. "/copy" }, nil, script)
  assert_equal(status, 0, "a copy elsewhere goes ahead: " .. output)
  assert_equal(file_text(device.root .. "/copy/scenes.data"), "first run")
  assert_equal(device.text("dust/data/strata/strata-01.pset"), "older")
end)

-- The case the guard is for: a session ended with the data set aside, and
-- the player used the norns for a week
test("an earlier day's restore, the player's week between: every file of the week is in the copy (#1359)", function()
  local device = fake_device()
  device.today("2026-11-30")
  device.file("dust/data/strata/strata-01.pset", "the player's PSET")
  device.file("dust/data/strata/scenes.data", "the player's scenes before the session")
  local output, status = device.run({ HOST, "set-aside" })
  assert_equal(status, 0, output)
  assert_true(device.has("dust/data/strata-kept-2026-11-30/strata-01.pset"), output)
  -- the session ends without restore; a week of the player's own files,
  -- every one a name a first run writes
  local week = {}
  for _, name in ipairs({ "scenes.data", "macros.data", "sequences.data", "gestures.data", "samples.data",
      "buffers.data", "notes.data", "factory.data", "pset-last.txt", "buf3.peaks" }) do
    week[name] = "the player's " .. name .. " of the week\n" .. string.rep(name, 50)
    device.file("dust/data/strata/" .. name, week[name])
  end
  mkdir(device.home .. "/dust/data/strata/tunings")
  os.execute("touch -d '2026-12-06 18:00' " .. shell_quote(device.home .. "/dust/data/strata/scenes.data"))
  device.today("2026-12-07")
  output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0 and output:find("--kept 2026-11-30", 1, true) ~= nil, "restore alone refused: " .. output)
  output, status = device.run({ HOST, "restore", "--kept", "2026-11-30", "--yes" })
  assert_true(status ~= 0, "the old way refused: " .. output)
  for name, text in pairs(week) do assert_equal(device.text("dust/data/strata/" .. name), text, name .. " untouched") end
  output, status = device.run({ HOST, "restore", "--kept", "2026-11-30" })
  assert_true(output:find("2026-12-06", 1, true) ~= nil, "the listing shows the week's dates: " .. output)
  local value = confirm_value(output)
  assert_true(value ~= nil, output)
  local copy = device.root .. "/the-week"
  output, status = device.run({ HOST, "restore", "--kept", "2026-11-30", "--confirm", value, "--copy-to", copy })
  assert_equal(status, 0, output)
  assert_true(output:find(copy, 1, true) ~= nil, "the copy's path printed: " .. output)
  for name, text in pairs(week) do assert_equal(file_text(copy .. "/" .. name), text, name .. " in the copy, byte for byte") end
  assert_equal(device.text("dust/data/strata/strata-01.pset"), "the player's PSET", "the kept folder is back")
  assert_equal(device.text("dust/data/strata/scenes.data"), "the player's scenes before the session")
end)

test("restore accepts the engine's peaks files, buf1.peaks to buf8.peaks", function()
  local device = fake_device()
  device.file("dust/data/strata-kept-" .. today() .. "/strata-01.pset", "mine")
  for slot = 1, 8 do device.file("dust/data/strata/buf" .. slot .. ".peaks") end
  device.file("dust/data/strata/buf9.peaks")
  local output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0 and output:find("buf9.peaks", 1, true) ~= nil, "buf9.peaks is no slot's: " .. output)
  os.remove(device.home .. "/dust/data/strata/buf9.peaks")
  output, status = device.run({ HOST, "restore" })
  assert_equal(status, 0, output)
  assert_equal(device.text("dust/data/strata/strata-01.pset"), "mine")
end)

test("restore removes a first run's folder and renames the kept one back", function()
  local device = fake_device()
  device.file("dust/data/strata/strata-01.pset", "mine")
  device.file("dust/data/strata/scenes.data", "my scenes")
  local output, status = device.run({ HOST, "set-aside" })
  assert_equal(status, 0, output)
  assert_true(device.has("dust/data/strata-kept-" .. today() .. "/strata-01.pset"), "set aside under today's date")
  assert_true(not device.has("dust/data/strata"))
  device.file("dust/data/strata/scenes.data", "first run")
  device.file("dust/data/strata/factory.data")
  device.file("dust/data/strata/performance_active.data")
  mkdir(device.home .. "/dust/data/strata/tunings")
  write_text(device.log, "")
  output, status = device.run({ HOST, "restore" })
  assert_equal(status, 0, output)
  local clear, delete, rename = device.first_call(CLEAR), device.first_call("rm -f"), device.first_call("mv --")
  assert_true(clear ~= nil and delete ~= nil and rename ~= nil and clear < delete and delete < rename,
    "the clear is sent and answered before the delete and the rename: " .. table.concat(device.calls(), "\n"))
  assert_equal(device.text("dust/data/strata/scenes.data"), "my scenes", "the kept folder is back")
  assert_equal(table.concat(device.listing("dust/data/strata"), " "), "scenes.data strata-01.pset",
    "and only it")
  assert_true(not device.has("dust/data/strata-kept-" .. today()), "no kept folder left")
end)

test("restore refuses when nothing was set aside", function()
  local device = fake_device()
  device.file("dust/data/strata/scenes.data", "mine")
  local output, status = device.run({ HOST, "restore" })
  assert_true(status ~= 0, output)
  assert_true(output:find("nothing was set aside", 1, true) ~= nil, output)
  assert_equal(device.text("dust/data/strata/scenes.data"), "mine")
end)

-- The list is not written from memory: a first run on the stubs, a minute
-- of it and its cleanup, then restore over the folder it wrote. The first
-- run is the shipped one (the repository's factory/, its index's first-run
-- set) once factory/ is there, and the fixture's (dusk) until then (#1363)
test("restore's list holds every file a first run on the stubs writes", function()
  local script_dir = data_root .. "device-first-run-script/"
  mkdir(script_dir .. "factory")
  local shipped = exists(h.repo_root .. "/factory/index.data")
  local sets = h.repo_root .. (shipped and "/factory/" or "/test/fixtures/factory/")
  os.execute("cp -R " .. shell_quote(sets) .. ". " .. shell_quote(script_dir .. "factory/"))
  assert_true(exists(script_dir .. "factory/index.data"), "the first run's sets from " .. sets)
  h.write_performance_active({ tier = "standard", buffer_seconds = 16, max_grains = 128, history_seconds = 4,
    reason = "test" })
  local context = load_strata({ script_dir = script_dir })
  context.clock.run_for(60)
  assert_true(local_value("S").lib.factory.loading() == false, "the first run's load ended")
  cleanup()
  local written = context.data_dir .. "strata"
  assert_true(exists(written .. "/factory.data"), "the first run marked its load")
  local device = fake_device()
  device.file("dust/data/strata-kept-" .. today() .. "/strata-01.pset", "mine")
  mkdir(device.home .. "/dust/data")
  os.execute("cp -R " .. shell_quote(written) .. " " .. shell_quote(device.home .. "/dust/data/strata"))
  local found = device.listing("dust/data/strata")
  local output, status = device.run({ HOST, "restore" })
  assert_equal(status, 0, "the first run wrote " .. table.concat(found, " ") .. ": " .. output)
  assert_equal(device.text("dust/data/strata/strata-01.pset"), "mine")
end)

---------------------------------------------------------------------------
-- run and the REPL client
---------------------------------------------------------------------------

test("run sends Lua to port 5555 and sclang to port 5556 through repl.py", function()
  local device = fake_device()
  device.repl("fake reply\n")
  local script = device.root .. "/probe.lua"
  write_text(script, "return 1\n")
  local cases = { { { "lua", "print(1)" }, "[5555] [lua]", "[--text=print(1)]" },
    { { "sc", "--wait", "5", "s.queryAllNodes" }, "[5556] [sc] [--wait] [5]", "[--text=s.queryAllNodes]" },
    { { "lua", "--file", script }, "[5555] [lua]", "[--file=" .. script .. "]" } }
  for _, case in ipairs(cases) do
    local args = { HOST, "run" }
    for _, word in ipairs(case[1]) do args[#args + 1] = word end
    local output, status = device.run(args)
    assert_equal(status, 0, output)
    assert_true(output:find("fake reply", 1, true) ~= nil, "the reply printed: " .. output)
    local calls = device.calls()
    local call = calls[#calls]
    assert_true(call:find("[" .. REPL .. "] [" .. HOST .. "] " .. case[2], 1, true) ~= nil
      and call:find(case[3], 1, true) ~= nil, call)
  end
  local output, status = device.run({ HOST, "run", "js", "1" })
  assert_true(status ~= 0 and output:find("usage", 1, true) ~= nil, "only lua or sc: " .. output)
end)

-- A WebSocket server on 127.0.0.1 standing for a norns' REPL: it checks
-- the client's handshake asks for bus.sp.nanomsg.org, keeps the one text
-- frame it is sent and answers with one text frame
local SERVER = [[
import base64, hashlib, socket, struct, sys
port_file, payload_file = sys.argv[1], sys.argv[2]
server = socket.socket()
server.bind(("127.0.0.1", 0))
server.listen(1)
server.settimeout(20)
with open(port_file + ".part", "w") as f:
    f.write(str(server.getsockname()[1]))
import os
os.rename(port_file + ".part", port_file)
conn, _ = server.accept()
conn.settimeout(20)
request = b""
while b"\r\n\r\n" not in request:
    request += conn.recv(4096)
headers = dict(line.split(": ", 1) for line in request.decode().split("\r\n")[1:] if ": " in line)
assert headers.get("Sec-WebSocket-Protocol") == "bus.sp.nanomsg.org", headers
accept = base64.b64encode(hashlib.sha1((headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
conn.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
              "Sec-WebSocket-Accept: " + accept + "\r\nSec-WebSocket-Protocol: bus.sp.nanomsg.org\r\n\r\n").encode())
def read(n):
    data = b""
    while len(data) < n:
        chunk = conn.recv(n - len(data))
        if not chunk:
            raise SystemExit("closed")
        data += chunk
    return data
first, second = read(2)
assert first == 0x81 and second & 0x80, (first, second)
length = second & 0x7F
if length == 126:
    length = struct.unpack(">H", read(2))[0]
elif length == 127:
    length = struct.unpack(">Q", read(8))[0]
mask = read(4)
payload = bytes(b ^ mask[i % 4] for i, b in enumerate(read(length)))
with open(payload_file, "wb") as f:
    f.write(payload)
# the reply: the frames argv[3] lists (JSON), else one frame of the size
import json
frames = json.loads(sys.argv[3]) if len(sys.argv) > 3 else ["received %d bytes\n" % len(payload)]
for frame in frames:
    data = frame.encode()
    conn.sendall(bytes([0x81, len(data)]) + data)
conn.close()
]]

-- repl.py run against SERVER with these arguments after the host and
-- port; returns its output and exit status, and the payload SERVER kept
local function run_repl(name, args, frames)
  local folder = data_root .. "repl-" .. name
  mkdir(folder)
  write_text(folder .. "/server.py", SERVER)
  local port_file, payload_file = folder .. "/port", folder .. "/payload"
  local python = real_tool("python3")
  local words = {}
  for i, word in ipairs(args) do words[i] = shell_quote(word) end
  local output = command_output("( " .. shell_quote(python) .. " -I " .. shell_quote(folder .. "/server.py") .. " "
    .. shell_quote(port_file) .. " " .. shell_quote(payload_file) .. " " .. (frames and shell_quote(frames) or "") .. " > " .. shell_quote(folder .. "/server.log") .. " 2>&1 & "
    .. "n=0; while [ ! -s " .. shell_quote(port_file) .. " ] && [ $n -lt 100 ]; do sleep 0.1; n=$((n+1)); done; "
    .. shell_quote(python) .. " -I " .. shell_quote(REPL) .. " 127.0.0.1 \"$(cat " .. shell_quote(port_file) .. ")\" "
    .. table.concat(words, " ") .. " 2>&1; echo \"exit=$?\"; wait )")
  local status = tonumber(output:match("exit=(%d+)"))
  local payload = exists(payload_file) and file_text(payload_file) or nil
  return output:gsub("exit=%d+%s*$", ""), status, payload, file_text(folder .. "/server.log")
end

test("repl.py offers bus.sp.nanomsg.org, sends one text frame and prints the reply", function()
  local output, status, payload, log = run_repl("text", { "lua", "--wait", "5", "--text=print('hi')" })
  assert_equal(status, 0, output .. log)
  assert_equal(payload, "print('hi')\n", "a line of Lua ends in a newline")
  assert_true(output:find("received 12 bytes", 1, true) ~= nil, "the reply printed: " .. output)
  output, status, payload, log = run_repl("sc", { "sc", "--wait", "5", "--text=1 + 1" })
  assert_equal(status, 0, output .. log)
  assert_equal(payload, "1 + 1\27", "sclang's code ends in ESC, as maiden sends it")
end)

-- device.sh's clear waits for matron's answer line, and a REPL that sends
-- none is a refusal
test("repl.py --until stops at the line it names, and exits 3 when it never comes", function()
  local output, status, _, log = run_repl("until", { "lua", "--wait", "10", "--until", "received", "--text=x" })
  assert_equal(status, 0, output .. log)
  assert_true(output:find("received 2 bytes", 1, true) ~= nil, output)
  output, status, _, log = run_repl("until-missed", { "lua", "--wait", "2", "--until", "strata-device: script=",
    "--text=x" })
  assert_equal(status, 3, "no such line: " .. output .. log)
end)

-- restart's wait tells a refused connection (nothing listens yet) from one
-- taken with no answer (#1381)
test("repl.py exits 4, saying so, when the connection is refused", function()
  local python = real_tool("python3")
  local port = command_output(shell_quote(python) .. " -I -c 'import socket; s = socket.socket(); "
    .. "s.bind((\"127.0.0.1\", 0)); print(s.getsockname()[1]); s.close()'"):gsub("%s+$", "")
  -- as a file, and as restart runs it on the device: its text through -c
  for _, form in ipairs({ shell_quote(REPL), "-c \"$(cat " .. shell_quote(REPL) .. ")\"" }) do
    local output = command_output(shell_quote(python) .. " -I " .. form .. " 127.0.0.1 " .. port
      .. " lua --wait 1 --until x --text=x 2>&1; echo \"exit=$?\"")
    assert_equal(tonumber(output:match("exit=(%d+)")), 4, output)
    assert_true(output:find("refused", 1, true) ~= nil and output:find("Traceback", 1, true) == nil, output)
  end
end)

-- matron's answer can come in two frames, split inside its line: --until
-- waits for the line's end (#1363)
test("repl.py --until waits for the whole line when a frame ends inside it", function()
  local output, status, _, log = run_repl("until-split", { "lua", "--wait", "10", "--until", "strata-device: script=",
    "--text=x" }, '["# script clear\\nstrata-device: script=", "none\\n"]')
  assert_equal(status, 0, output .. log)
  assert_true(output:find("strata-device: script=none", 1, true) ~= nil, "the whole line: " .. output .. log)
  output, status, _, log = run_repl("until-unended", { "lua", "--wait", "2", "--until", "strata-device: script=",
    "--text=x" }, '["strata-device: script=no"]')
  assert_equal(status, 3, "a line that never ends is no answer: " .. output .. log)
end)

-- matron's REPL reads a line at a time (RX_BUF_LEN, 4096 bytes) and runs
-- each line that parses alone, so a file is sent as lines that each parse
-- and together load the file's chunk, run once into strata_file
test("repl.py sends a Lua file as lines of at most 4096 bytes that load its chunk", function()
  local entries = {}
  for i = 1, 400 do entries[i] = string.format("%q", "entry " .. i .. " \"quoted\" \\ é\t") end
  local file = data_root .. "repl-file.lua"
  write_text(file, "-- a comment\nlocal entries = {" .. table.concat(entries, ",\n") .. "}\n"
    .. "return function(n) return n * 2, #entries, entries[400] end\n")
  local output, status, payload, log = run_repl("file", { "lua", "--wait", "5", "--file=" .. file })
  assert_equal(status, 0, output .. log)
  assert_true(#file_text(file) > 4096, "the file is longer than one of matron's lines")
  local env = setmetatable({}, { __index = _G })
  local lines = 0
  for line in payload:gmatch("([^\n]*)\n") do
    lines = lines + 1
    assert_true(#line + 1 <= 4096, "line " .. lines .. " fits matron's buffer: " .. #line)
    local chunk = assert(load(line, "=line", "t", env), "line " .. lines .. " parses alone")
    chunk()
  end
  assert_true(lines > 2, "sent as several lines")
  local doubled, count, last = env.strata_file(21)
  assert_equal(doubled, 42)
  assert_equal(count, 400)
  assert_equal(last, "entry 400 \"quoted\" \\ é\t", "every byte arrives")
end)

---------------------------------------------------------------------------
-- #1272's measurement
---------------------------------------------------------------------------

-- preset_reload.lua loaded with print kept and /proc absent (the stubs
-- may run where it is): returns the trial and its printed lines
local function reload_trial(context)
  local lines = {}
  local real_open = io.open
  local env = setmetatable({
    print = function(line) lines[#lines + 1] = tostring(line); context.printed[#context.printed + 1] = tostring(line) end,
    io = setmetatable({ open = function(path, mode)
      if tostring(path):match("^/proc/") then return nil, "absent" end
      return real_open(path, mode)
    end }, { __index = io }),
  }, { __index = _G })
  return assert(loadfile(h.repo_root .. "/test/hardware/preset_reload.lua", "t", env))(), lines
end

-- The measurements run inside the set-aside window: the bank replaces the
-- live scenes and patterns, which are then the first run's, not the player's
test("preset_reload refuses unless the data folder is set aside, and runs when it is", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  S.lib.scenes.save(3)
  local trial, lines = reload_trial(context)
  local kept = "strata-kept-" .. today()
  local ok, why = pcall(trial, 0, kept)
  assert_true(not ok and tostring(why):find("device.sh set-aside", 1, true) ~= nil, "refused: " .. tostring(why))
  assert_true(S.scenes[3].populated, "the live scenes are left alone")
  assert_true(not exists(norns.state.data .. "strata-97.pset"), "nothing written")
  mkdir(context.data_dir .. kept)
  trial(0, kept)
  context.clock.run_for(30)
  assert_true((lines[#lines] or ""):match("^preset reload scenes=0 ") ~= nil, "the guard passes: " .. table.concat(lines, "\n"))
end)

-- The kept folder is the session's own, named by set-aside, which made it
-- (#1363): any other, an earlier day's beside the player's live data
-- included, is refused, naming both; run by hand with no name, it says how
test("preset_reload requires the kept folder it is given, and only that one", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  S.lib.scenes.save(3)
  local trial, lines = reload_trial(context)
  local yesterday = "strata-kept-" .. os.date("%Y-%m-%d", os.time() - 86400)
  local kept = "strata-kept-" .. today()
  mkdir(context.data_dir .. yesterday)
  local ok, why = pcall(trial, 0)
  assert_true(not ok and tostring(why):find('(0, "strata-kept-<YYYY-MM-DD>")', 1, true) ~= nil
    and tostring(why):find("set-aside", 1, true) ~= nil, "no name: says how to run it: " .. tostring(why))
  ok, why = pcall(trial, 0, kept)
  assert_true(not ok and tostring(why):find(yesterday, 1, true) ~= nil and tostring(why):find(kept, 1, true) ~= nil,
    "another kept folder refused, naming both: " .. tostring(why))
  ok, why = pcall(trial, 0, "strata-kept-x")
  assert_true(not ok and tostring(why):find("strata-kept-x", 1, true) ~= nil, "a name that is no kept folder's: " .. tostring(why))
  assert_true(S.scenes[3].populated, "the live scenes are left alone")
  assert_true(not exists(norns.state.data .. "strata-97.pset"), "nothing written")
  -- set-aside's own output gives the name, with dust/data/ before it
  trial(0, "dust/data/" .. yesterday)
  context.clock.run_for(30)
  assert_true((lines[#lines] or ""):match("^preset reload scenes=0 ") ~= nil, "the named folder passes: " .. table.concat(lines, "\n"))
end)

test("preset_reload refuses when PSET 98 exists, and removes its own files after a run", function()
  local context = load_strata(); finish_startup(context)
  local S = local_value("S")
  local kept = "strata-kept-" .. today()
  mkdir(context.data_dir .. kept)
  S.lib.scenes.save(3)  -- live scenes no PSET holds: never kept as a .bak, they are the first run's
  local pset_last = norns.state.data .. "pset-last.txt"
  write_text(pset_last, "3\n")
  -- norns' PSET menu marks the PSET it writes as the last used
  local write = params.write
  params.write = function(self, filename, name)
    write(self, filename, name)
    write_text(pset_last, tostring(filename) .. "\n")
  end
  local trial, lines = reload_trial(context)
  local pset = norns.state.data .. "strata-98.pset"
  write_text(pset, "-- the player's\n")
  local ok, why = pcall(trial, 8, kept)
  assert_true(not ok and tostring(why):find("PSET 98 exists", 1, true) ~= nil, tostring(why))
  assert_equal(file_text(pset), "-- the player's\n", "the player's PSET is left alone")
  assert_true(not exists(norns.state.data .. "strata-98.scenes.data"), "nothing written")
  os.remove(pset)
  trial(8, kept)
  context.clock.run_for(30)
  params.write = write
  local line = lines[#lines] or ""
  assert_true(line:match("^preset reload scenes=8 tier=standard median_ms=[%d%.]+ hwm_before_kb=n/a hwm_after_kb=n/a$") ~= nil,
    "the measurement's line: " .. table.concat(lines, "\n"))
  for _, suffix in ipairs({ ".pset", ".scenes.data", ".macros.data", ".matrix.data", ".gestures.data", ".sequences.data" }) do
    assert_true(not exists(norns.state.data .. "strata-98" .. suffix), "strata-98" .. suffix .. " removed")
  end
  assert_equal(file_text(pset_last), "3\n", "pset-last.txt names no removed PSET")
  local listed = command_output("ls -a " .. shell_quote(norns.state.data))
  assert_true(not listed:find(".bak", 1, true), "no backup left beside the data: " .. listed)
  local populated = 0
  for slot = 1, 16 do if S.scenes[slot].populated then populated = populated + 1 end end
  assert_equal(populated, 8, "the bank held 8 scenes")
  assert_true(S.scene_file.pset == nil, "no mark names the removed PSET")
  local notes = S.lib.sequencer.step_attr(7, 13, "notes")
  assert_equal(notes and #notes, 3, "voice 7's step 13 holds three notes")
  assert_true(not S.pattern_playing, "the patterns stopped at the end")
end)

end
