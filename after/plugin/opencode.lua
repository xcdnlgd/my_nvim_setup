local disabled = false
if disabled then
  return
end
-- 独立的 opencode tmux 集成（不依赖 opencode.nvim）。
-- <leader>a：确保右侧有 opencode 面板，不抢 nvim 焦点。
-- 退出 nvim 时关闭本会话创建的 opencode 面板。

local opencode_pane -- 只记录本 nvim 创建的 pane id

-- 以下 tmux 逻辑和插件配置保持一致，避免首次创建 pane 时闪烁。
-- 当前 pane 里是否有 opencode 子进程。
-- tmux 可能把 `fish -c opencode` 的 pane_current_command 报成 fish，
-- 所以除了命令名，还要看进程树。
local function pane_runs_opencode(pane_pid)
  return vim.trim(vim.fn.system("pgrep -P " .. pane_pid .. " -x opencode 2>/dev/null")) ~= ""
end

local function find_opencode_pane()
  local fmt = "#{pane_id}\t#{pane_current_command}\t#{pane_pid}"
  local out = vim.fn.system("tmux list-panes -F '" .. fmt .. "' 2>/dev/null")
  for _, line in ipairs(vim.split(out, "\n", { trimempty = true })) do
    local id, cmd, pid = line:match("^(%%%d+)\t([^\t]*)\t(%d+)$")
    if id and (cmd == "opencode" or pane_runs_opencode(pid)) then
      return id
    end
  end
end

-- 确保右侧有 opencode 面板；focus=false 时不抢 nvim 焦点。
---@param focus boolean
---@return string|nil pane
---@return boolean created
local function ensure_opencode_pane(focus)
  if vim.env.TMUX == nil then
    return nil, false
  end

  local existing = find_opencode_pane()
  if existing then
    if focus then
      vim.fn.system("tmux select-pane -t " .. existing)
    end
    return existing, false
  end

  local detach = focus and "" or "-d "
  local pane = vim.trim(vim.fn.system(
    "tmux split-window " .. detach .. "-h -l 80 -P -F '#{pane_id}' 'opencode --continue'"
  ))
  if pane ~= "" then
    vim.fn.system("tmux set-option -t " .. pane .. " -p allow-passthrough off")
    return pane, true
  end
  return nil, false
end

local visual_ns = vim.api.nvim_create_namespace("opencode.visual")

-- 以下选区读取/高亮逻辑抄自 opencode.nvim 的 context/init.lua。
---@class VisualRange
---@field from integer[] { line, col } (1,0-based)
---@field to integer[] { line, col } (1,0-based)
---@field kind "char" | "line" | "block"

---@param buf integer
---@return VisualRange|nil
local function get_visual_range(buf)
  local mode = vim.fn.mode()
  local kind = (mode == "V" and "line") or (mode == "v" and "char") or (mode == "\22" and "block")
  if not kind then
    return nil
  end

  -- Exit visual mode for consistent marks
  if vim.fn.mode():match("[vV\22]") then
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<esc>", true, false, true), "x", true)
  end

  local from = vim.api.nvim_buf_get_mark(buf, "<")
  local to = vim.api.nvim_buf_get_mark(buf, ">")
  if from[1] > to[1] or (from[1] == to[1] and from[2] > to[2]) then
    from, to = to, from
  end
  if kind == "block" and from[2] > to[2] then
    from[2], to[2] = to[2], from[2]
  end

  return { from = { from[1], from[2] }, to = { to[1], to[2] }, kind = kind }
end

---@param buf integer
---@param range VisualRange
local function highlight_visual(buf, range)
  local from_row = range.from[1] - 1
  local from_col = range.from[2]

  if range.kind == "block" then
    local start_row = range.from[1] - 1
    local end_row = range.to[1] - 1
    local start_col = range.from[2]
    local end_col = range.to[2]
    for row = start_row, end_row do
      local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
      local clamp_col = math.min(end_col + 1, #line)
      if clamp_col > start_col then
        vim.api.nvim_buf_set_extmark(buf, visual_ns, row, start_col, {
          end_col = clamp_col,
          hl_group = "Visual",
        })
      end
    end
  else
    local end_row = range.kind ~= "line" and range.to[1] - 1 or range.to[1]
    local end_col = nil
    if range.kind ~= "line" then
      local line = vim.api.nvim_buf_get_lines(buf, end_row, end_row + 1, false)[1] or ""
      end_col = math.min(range.to[2] + 1, #line)
    end
    vim.api.nvim_buf_set_extmark(buf, visual_ns, from_row, from_col, {
      end_row = end_row,
      end_col = end_col,
      hl_group = "Visual",
    })
  end
end

-- 退出 Visual，读取选区并用 extmark 保持高亮。
---@return { buf: integer, range: VisualRange }|nil
local function capture_visual()
  local buf = vim.api.nvim_get_current_buf()
  local range = get_visual_range(buf)
  if not range then
    return nil
  end
  highlight_visual(buf, range)
  return { buf = buf, range = range }
end

-- 和插件 @this 的格式一致：
--   path:L{line}:C{col}
--   path:L{from_line}:C{from_col}-L{to_line}:C{to_col}
---@param buf integer
---@param range VisualRange|nil
---@param cursor integer[]
---@return string|nil
local function format_location(buf, range, cursor)
  local filepath = vim.api.nvim_buf_get_name(buf)
  if filepath == "" then
    return nil
  end

  local result = vim.fn.fnamemodify(filepath, ":p")
  local cwd = vim.fn.getcwd()
  local prefix = cwd:match("/$") and cwd or cwd .. "/"
  if result:find(prefix, 1, true) == 1 then
    result = result:sub(#prefix + 1)
  end

  ---@type integer[]
  local from
  ---@type integer[]|nil
  local to
  if range then
    from = { range.from[1], range.from[2] + 1 }
    to = { range.to[1], range.to[2] + 1 }
    if range.kind == "line" then
      from = { range.from[1] }
      to = { range.to[1] }
    end
  else
    from = { cursor[1], cursor[2] + 1 }
  end

  result = result .. ":L" .. from[1]
  if from[2] then
    result = result .. ":C" .. from[2]
  end
  if to then
    result = result .. "-L" .. to[1]
    if to[2] then
      result = result .. ":C" .. to[2]
    end
  end
  return result
end

-- 用 tmux send-keys 把文本作为普通按键发到 opencode pane。
-- -l 表示按字面发送，不会把 "C-c" 之类解释成特殊键；不发回车。
---@param pane string
---@param text string
local function send_to_opencode(pane, text)
  vim.fn.system({ "tmux", "send-keys", "-t", pane, "-l", "--", text })
  if vim.v.shell_error ~= 0 then
    vim.notify("opencode: failed to send keys to pane " .. pane, vim.log.levels.ERROR)
  end
end

---@param pane string|nil
---@param visual { buf: integer, range: VisualRange }|nil
---@param location string|nil
local function ask_opencode(pane, visual, location)
  vim.ui.input({ prompt = "Ask opencode: " }, function(input)
    if visual then
      -- 和插件 Context:resume() 一致：清掉占位高亮，取消时再恢复 Visual。
      pcall(vim.api.nvim_buf_clear_namespace, visual.buf, visual_ns, 0, -1)
      if input == nil then
        pcall(vim.cmd, "normal! gv")
      end
    end

    -- nil = 取消；空字符串 = 回车确认，仍然发送位置。
    if input == nil then
      return
    end

    local text
    if location then
      text = input == "" and location or (location .. ": " .. input)
    else
      text = input
    end
    if text == "" then
      return
    end
    if not pane then
      vim.notify("opencode: no tmux pane available", vim.log.levels.WARN)
      return
    end

    send_to_opencode(pane, text)
  end)
end

vim.keymap.set({ "n", "x" }, "<leader>a", function()
  ---@type string|nil
  local pane
  local created = false

  if vim.env.TMUX == nil or vim.env.TMUX == "" then
    vim.notify("opencode: not running inside tmux", vim.log.levels.WARN)
  else
    pane, created = ensure_opencode_pane(false)
    if created and pane and pane ~= "" then
      opencode_pane = pane
    end
  end

  local function open()
    -- resize 期间保持真实 Visual 选区；等 tmux 完成 resize 后再退出 Visual、
    -- 加 extmark 高亮并立即弹输入框（和插件顺序一致）。
    local visual = capture_visual()
    local buf = visual and visual.buf or vim.api.nvim_get_current_buf()
    local cursor = vim.api.nvim_win_get_cursor(0)
    local location = format_location(buf, visual and visual.range or nil, cursor)
    ask_opencode(pane, visual, location)
  end

  if created then
    vim.defer_fn(open, 200)
  else
    open()
  end
end, { desc = "Send to opencode" })

vim.api.nvim_create_autocmd("VimLeavePre", {
  callback = function()
    if opencode_pane and opencode_pane ~= "" then
      vim.fn.system({ "tmux", "kill-pane", "-t", opencode_pane })
      opencode_pane = nil
    end
  end,
})
