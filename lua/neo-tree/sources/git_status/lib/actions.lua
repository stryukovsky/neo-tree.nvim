local M = {}
local queues = {}

M.is_pending = function(root)
  return queues[root] ~= nil
end

M.after_pending = function(root, callback)
  local queue = queues[root]
  if queue then
    queue.callbacks = queue.callbacks or {}
    queue.callbacks[#queue.callbacks + 1] = callback
  end
end

-- Serialize index writes per worktree. Keymaps capture paths now, never the cursor later.
M.enqueue = function(state, action, all, selected_nodes)
  local paths = {}
  if not all then
    local nodes = selected_nodes or { state.tree and state.tree:get_node() }
    local seen = {}
    local function add_path(path)
      if path and not seen[path] then
        seen[path] = true
        paths[#paths + 1] = path
      end
    end
    for _, node in ipairs(nodes) do
      if node.type ~= "message" then
        add_path(node.path)
        local extra = node.extra or {}
        local worktree_rename = extra.git_status == ".R" or extra.git_status == ".C"
        if action == "unstage" or worktree_rename then
          add_path(extra.original_path)
        end
      end
    end
    if #paths == 0 then
      return
    end
  end
  local root = state.path
  local queue = queues[root]
  if not queue then
    queue = { pending = {} }
    queues[root] = queue
    require("neo-tree.sources.git_status.lib.watch").pause(root)
  end
  queue.pending[#queue.pending + 1] = { action = action, paths = paths, all = all }
  local items = require("neo-tree.sources.git_status.lib.items")
  require("neo-tree.sources.manager")._for_each_state("git_status", function(target)
    if target.path == root then
      items.apply_action(target, action, paths, all)
    end
  end)

  if queue.running or queue.scheduled then
    return
  end
  queue.scheduled = true
  vim.defer_fn(function()
    queue.scheduled = false
    local function next_action()
      local entry = table.remove(queue.pending, 1)
      if not entry then
        queue.running = false
        queues[root] = nil
        require("neo-tree.sources.git_status.lib.watch").resume(root)
        if queue.failed then
          require("neo-tree.events").fire_event(require("neo-tree.events").GIT_EVENT)
        end
        for _, callback in ipairs(queue.callbacks or {}) do
          callback()
        end
        return
      end
      queue.running = true
      local cmd = { "git", "-C", root }
      if entry.action == "stage" then
        vim.list_extend(cmd, { "add", "-A" })
      else
        -- Remove only index entries when there is no HEAD yet; keep working files.
        vim.list_extend(cmd, { "rm", "--cached", "-r", "-f", "--ignore-unmatch" })
      end
      local function run(args, callback)
        local ok, err = pcall(vim.system, args, { text = true }, function(result)
          vim.schedule(function()
            if result.code ~= 0 then
              queue.failed = true
              vim.notify(result.stderr or "Git action failed", vim.log.levels.ERROR)
            end
            callback()
          end)
        end)
        if not ok then
          queue.failed = true
          vim.notify(tostring(err), vim.log.levels.ERROR)
          callback()
        end
      end
      local function execute()
        cmd[#cmd + 1] = "--"
        vim.list_extend(cmd, entry.all and { root } or entry.paths)
        run(cmd, next_action)
      end
      if entry.action == "unstage" then
        local ok, err = pcall(
          vim.system,
          { "git", "-C", root, "rev-parse", "--verify", "HEAD" },
          {},
          function(result)
            vim.schedule(function()
              if result.code == 0 then
                cmd = { "git", "-C", root, "reset", "-q", "HEAD" }
              end
              execute()
            end)
          end
        )
        if not ok then
          queue.failed = true
          vim.notify(tostring(err), vim.log.levels.ERROR)
          next_action()
        end
      else
        execute()
      end
    end
    next_action()
  end, 25)
end

return M
