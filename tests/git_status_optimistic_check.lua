-- From plugin checkout: nvim --headless -u NONE -i NONE -l tests/git_status_optimistic_check.lua
local plugin = vim.fn.getcwd()
vim.opt.rtp:append(plugin)
for _, name in ipairs({ "nui.nvim", "plenary.nvim" }) do
  vim.opt.rtp:append(vim.fn.fnamemodify(plugin, ":h") .. "/" .. name)
end
local root = vim.fn.tempname()
vim.fn.mkdir(root .. "/dir", "p")
local system = vim.system
local function git(args)
  local result = system(vim.list_extend({ "git", "-C", root }, args), { text = true }):wait()
  assert(result.code == 0, result.stderr)
  return result.stdout
end
git({ "init", "-q" })
vim.fn.writefile({ "base" }, root .. "/tracked.txt")
git({ "add", "." })
git({ "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", "base" })
for _, path in ipairs({ "one.txt", "failure.txt", "dir/a.txt", "dir/b.txt" }) do
  vim.fn.writefile({ path }, root .. "/" .. path)
end
vim.cmd("cd " .. vim.fn.fnameescape(root))
require("neo-tree").setup({ enable_diagnostics = false, enable_modified_markers = false })
require("neo-tree.command").execute({ source = "git_status", dir = root })
local state = require("neo-tree.sources.manager").get_state("git_status")
local renderer = require("neo-tree.ui.renderer")
local commands = require("neo-tree.sources.git_status.commands")
local actions = require("neo-tree.sources.git_status.lib.actions")
local items = require("neo-tree.sources.git_status.lib.items")
local events = require("neo-tree.events")
local function id(group, path)
  return "git_status:" .. group .. ":" .. root .. (path and "/" .. path or "")
end
local function node(group, path)
  return state.tree and state.tree:get_node(id(group, path))
end
local function wait_for(predicate)
  assert(vim.wait(5000, predicate, 10), "Timed out waiting for optimistic Git action")
end
local function select(group, path)
  assert(renderer.focus_node(state, id(group, path)) ~= false)
end
wait_for(function()
  return node("unstaged", "one.txt")
end)

-- Hold index writes indefinitely: intent must render before Git is even launched.
local held, launched, status_scans, refreshes, notifications = nil, 0, 0, 0, 0
local hold_status, stale_scan = false, nil
local fail_spawn = false
vim.system = function(cmd, opts, callback)
  local verb = cmd[4]
  if verb == "add" or verb == "reset" or verb == "rm" then
    if fail_spawn then
      fail_spawn = false
      error("simulated Git spawn failure")
    end
    assert(not held, "Index writes must remain serialized")
    launched = launched + 1
    held = { cmd = cmd, opts = opts, callback = callback }
    return {}
  end
  for _, arg in ipairs(cmd) do
    if arg == "status" then
      status_scans = status_scans + 1
      if hold_status then
        return system(cmd, opts, function(result)
          stale_scan = function()
            callback(result)
          end
        end)
      end
    end
  end
  return system(cmd, opts, callback)
end
local fire = events.fire_event
events.fire_event = function(event, ...)
  if event == events.GIT_EVENT then
    refreshes = refreshes + 1
  end
  return fire(event, ...)
end
vim.notify = function(_, level)
  if level == vim.log.levels.ERROR then
    notifications = notifications + 1
  end
end
local function release(fail)
  local entry = assert(held, "No pending index write")
  held = nil
  if fail then
    entry.callback({ code = 1, stderr = "simulated index lock failure" })
  else
    system(entry.cmd, entry.opts, entry.callback)
  end
end
local function idle()
  return not actions.is_pending(root)
end

-- A scan started before the keypress must not undo the later intent.
hold_status = true
items.get_git_status(state)
wait_for(function()
  return stale_scan ~= nil
end)
hold_status, status_scans = false, 0
select("unstaged", "one.txt")
commands.git_add_file(state)
assert(node("staged", "one.txt") and not node("unstaged", "one.txt"))
assert(launched == 0 and git({ "diff", "--cached", "--name-only" }) == "")
stale_scan()
wait_for(function()
  return held ~= nil
end)
items.get_git_status(state) -- Incidental refresh must not revert pending intent.
assert(status_scans == 0 and node("staged", "one.txt"))
release()
wait_for(idle)
assert(git({ "diff", "--cached", "--name-only" }) == "one.txt\n")
assert(refreshes == 0 and status_scans == 0, "Success must not refresh the tree")

select("staged", "one.txt")
commands.git_unstage_file(state)
assert(node("unstaged", "one.txt") and not node("staged", "one.txt"))
wait_for(function()
  return held ~= nil
end)
assert(git({ "diff", "--cached", "--name-only" }) == "one.txt\n")
release()
wait_for(idle)
assert(git({ "diff", "--cached", "--name-only" }) == "")

-- Rapid opposite intents are drawn in order while Git writes stay serialized.
select("unstaged", "one.txt")
commands.git_add_file(state)
select("staged", "one.txt")
commands.git_unstage_file(state)
assert(node("unstaged", "one.txt") and not node("staged", "one.txt"))
wait_for(function()
  return held ~= nil
end)
release()
wait_for(function()
  return held ~= nil
end)
release()
wait_for(idle)
assert(git({ "diff", "--cached", "--name-only" }) == "")
assert(refreshes == 0 and status_scans == 0)

-- Directory selection moves descendants without reopening collapsed folders.
node("unstaged", "dir"):collapse()
select("unstaged", "dir")
commands.git_add_file(state)
assert(node("staged", "dir/a.txt") and node("staged", "dir/b.txt"))
assert(not node("unstaged", "dir"))
assert(not node("staged", "dir"):is_expanded())
wait_for(function()
  return held ~= nil
end)
release()
wait_for(idle)
assert(refreshes == 0 and status_scans == 0)

-- A failed write is the only action completion that reconciles against Git.
select("unstaged", "failure.txt")
commands.git_add_file(state)
assert(node("staged", "failure.txt") and not node("unstaged", "failure.txt"))
wait_for(function()
  return held ~= nil
end)
release(true)
wait_for(function()
  return idle() and node("unstaged", "failure.txt") and not node("staged", "failure.txt")
end)
assert(notifications == 1 and refreshes == 1 and status_scans > 0)

-- Watchers resume after success/failure and still observe external index writes.
git({ "add", "--", "failure.txt" })
wait_for(function()
  return node("staged", "failure.txt") and not node("unstaged", "failure.txt")
end)

local before_failure = refreshes
fail_spawn = true
select("unstaged", "one.txt")
commands.git_add_file(state)
assert(node("staged", "one.txt"))
wait_for(function()
  return idle() and node("unstaged", "one.txt") and not node("staged", "one.txt")
end)
assert(notifications == 2 and refreshes == before_failure + 1)

-- Stage-all predicts every outstanding change without waiting for its write.
local before_success = refreshes
commands.git_add_all(state)
assert(node("staged", "one.txt") and not node("unstaged", "one.txt"))
wait_for(function()
  return held ~= nil
end)
release()
wait_for(idle)
assert(refreshes == before_success)

require("neo-tree.sources.git_status.lib.watch").stop_all()
require("neo-tree.command").execute({ action = "close", source = "git_status" })
vim.cmd("cd " .. vim.fn.fnameescape(plugin))
vim.fn.delete(root, "rf")
print("Optimistic Git status checks passed")
