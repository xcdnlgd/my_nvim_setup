if false then
  return
end

local mc_ns = vim.api.nvim_create_namespace("nvim.multicursor")
-- 私有命名空间：用 extmark 跟踪“第一个多光标”的位置。
local undo_ns = vim.api.nvim_create_namespace("nvim.multicursor.undo")

vim.api.nvim_set_hl(0, "MCursor", { link = "Cursor" })

-- 每个 buffer 的添加方向：1 = 向下，2 = 向上，nil = 未知。
-- 用于复刻旧插件 remove_in_opposite_direction 的行为：
-- 向下加过光标后，再按向上会移动并删除光标，而不是继续添加。
---@type table<integer, integer>
local direction = {}

local function has_multicursor()
  return #vim.api.nvim_buf_get_extmarks(0, mc_ns, 0, -1, { limit = 1 }) > 0
end

-- 在当前主光标处添加一个多光标，返回 extmark id。
local function add_cursor_here()
  local row, col = vim.pos.cursor(0):to_extmark() -- 0-based
  return vim.api.nvim_buf_set_extmark(0, mc_ns, row, col, {})
end

-- 删除指定行上的所有多光标（旧插件 remove_by_lnum 的行为）。
local function remove_cursors_on_row(row)
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, mc_ns, 0, -1, {})) do
    if mark[2] == row then
      vim.api.nvim_buf_del_extmark(0, mc_ns, mark[1])
    end
  end
end

-- 只移动主光标。'follow' 开着时 j/k 会带着所有光标一起动，这里临时关掉。
local function move_primary(down, count)
  local follow = vim.bo.follow
  vim.bo.follow = false
  vim.cmd("normal! " .. count .. (down and "j" or "k"))
  vim.bo.follow = follow
end

-- 第一个多光标当前的位置（0-based）。
---@param buf integer
---@return { [1]: integer, [2]: integer }|nil
local function first_cursor_pos(buf)
  local id = vim.b[buf].mc_first_cursor_id
  if not id then
    return nil
  end
  local mark = vim.api.nvim_buf_get_extmark_by_id(buf, mc_ns, id, {})
  if mark[1] then
    return mark
  end
  return nil
end

-- 添加光标并移动，向下为 down=true。
local function add_cursor_and_move(down, count)
  local buf = vim.api.nvim_get_current_buf()
  local dir = down and 1 or 2
  local new_session = not has_multicursor()

  if new_session then
    direction[buf] = nil

    -- 清掉上一次会话残留的 extmark。
    local b = vim.b[buf]
    if b.mc_undo_anchor then
      vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_undo_anchor)
    end
    if b.mc_live_anchor then
      vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_live_anchor)
    end
    b.mc_undo_anchor = nil
    b.mc_live_anchor = nil
    b.mc_first_cursor_id = nil

    -- 第一个多光标的初始位置。每次发生改动时，live anchor
    -- 会被提升为 undo anchor，用于 Esc 退出多光标后定位 u。
    local row, col = vim.pos.cursor(0):to_extmark()
    b.mc_live_anchor = vim.api.nvim_buf_set_extmark(buf, undo_ns, row, col, {
      right_gravity = false,
    })
  end

  if direction[buf] and direction[buf] ~= dir then
    -- 反方向：移动主光标，并移除移动后所在行的多光标。
    for _ = 1, count do
      move_primary(down, 1)
      local row = vim.api.nvim_win_get_cursor(0)[1] - 1
      remove_cursors_on_row(row)
      if not has_multicursor() then
        direction[buf] = nil
        vim.bo.follow = false
        local b = vim.b[buf]
        if b.mc_live_anchor then
          vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_live_anchor)
        end
        b.mc_live_anchor = nil
        b.mc_first_cursor_id = nil
        break
      end
    end
  else
    direction[buf] = dir
    for i = 1, count do
      local id = add_cursor_here()
      if new_session and i == 1 then
        vim.b.mc_first_cursor_id = id
      end
      move_primary(down, 1)
    end
    -- 旧插件会镜像后续的 j/w 等移动；原生通过 'follow' 实现同样的效果。
    vim.bo.follow = true
  end
end

-- CmdAtom 是每次用户操作后触发的事件：
-- - 没有文本改动（motion）：把 live anchor 同步到第一个光标的当前位置；
-- - 有文本改动：live anchor（左重力）已经被这次改动带到了改动起点，
--   提升为 undo anchor，再为下一次改动重建 live anchor。
local augroup = vim.api.nvim_create_augroup("nvim_multicursor", { clear = true })
vim.api.nvim_create_autocmd("CmdAtom", {
  group = augroup,
  callback = function(ev)
    local buf = ev.buf
    local b = vim.b[buf]

    if not ev.data.changed then
      local live = b.mc_live_anchor
      if not live then
        return
      end
      if #vim.api.nvim_buf_get_extmarks(buf, mc_ns, 0, -1, { limit = 1 }) == 0 then
        return
      end
      local pos = first_cursor_pos(buf)
      if pos then
        vim.api.nvim_buf_set_extmark(buf, undo_ns, pos[1], pos[2], {
          id = live,
          right_gravity = false,
        })
      end
      return
    end

    local live = b.mc_live_anchor
    if not live then
      return
    end
    if b.mc_undo_anchor then
      vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_undo_anchor)
    end
    b.mc_undo_anchor = live
    b.mc_live_anchor = nil

    -- 为下一次改动重建 live anchor。如果第一个光标被整行改动
    -- 删掉了（例如 dd），退回到现存最早的那个光标。
    local pos = first_cursor_pos(buf)
    if not pos then
      local marks = vim.api.nvim_buf_get_extmarks(buf, mc_ns, 0, -1, {})
      if #marks > 0 then
        table.sort(marks, function(x, y)
          return x[1] < y[1]
        end)
        b.mc_first_cursor_id = marks[1][1]
        pos = { marks[1][2], marks[1][3] }
      end
    end
    if pos then
      b.mc_live_anchor = vim.api.nvim_buf_set_extmark(buf, undo_ns, pos[1], pos[2], {
        right_gravity = false,
      })
    else
      b.mc_first_cursor_id = nil
    end
  end,
})

-- 返回最早放置的那个多光标的位置；没有则返回 nil。
---@return { row: integer, col: integer }|nil
local function first_placed_cursor()
  local marks = vim.api.nvim_buf_get_extmarks(0, mc_ns, 0, -1)
  if #marks == 0 then
    return nil
  end
  -- extmark id 在 buffer 内单调递增，按 id 排序即放置顺序。
  table.sort(marks, function(a, b)
    return a[1] < b[1]
  end)
  return { row = marks[1][2], col = marks[1][3] }
end

vim.keymap.set("n", "<Esc>", function()
  local buf = vim.api.nvim_get_current_buf()
  local b = vim.b[buf]
  local pos = first_placed_cursor()

  if pos then
    local line = vim.api.nvim_buf_get_lines(buf, pos.row, pos.row + 1, false)[1] or ""
    vim.api.nvim_buf_clear_namespace(buf, mc_ns, 0, -1)
    direction[buf] = nil
    vim.bo.follow = false

    -- undo anchor 由 CmdAtom 维护，保留给 u 使用。
    if b.mc_live_anchor then
      vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_live_anchor)
      b.mc_live_anchor = nil
    end
    b.mc_first_cursor_id = nil

    vim.api.nvim_win_set_cursor(0, { pos.row + 1, math.min(pos.col, #line) })
    vim.cmd("normal! zv")
  else
    vim.bo.follow = false

    -- 改动（例如 dd）把多光标全删了；undo anchor 已经记录好。
    if b.mc_live_anchor then
      vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_live_anchor)
      b.mc_live_anchor = nil
    end
    b.mc_first_cursor_id = nil

    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "n", false)
  end
end, { desc = "Clear multicursors" })

vim.keymap.set("n", "<M-C-j>", function()
  add_cursor_and_move(true, vim.v.count1)
end, { desc = "Add cursor and move down" })

vim.keymap.set("n", "<M-C-k>", function()
  add_cursor_and_move(false, vim.v.count1)
end, { desc = "Add cursor and move up" })

-- 多光标还在时：保持原生行为，u 回到当前（主）光标的改动处。
-- 已用 Esc 清掉多光标时：u 回到第一个多光标的改动处。
vim.keymap.set("n", "u", function()
  local count = vim.v.count1
  local buf = vim.api.nvim_get_current_buf()
  local b = vim.b[buf]
  local id = b.mc_undo_anchor

  if has_multicursor() or not id then
    vim.cmd("normal! " .. count .. "u")
    return
  end

  vim.cmd("normal! " .. count .. "u")

  local mark = vim.api.nvim_buf_get_extmark_by_id(buf, undo_ns, id, {})
  vim.api.nvim_buf_del_extmark(buf, undo_ns, id)
  b.mc_undo_anchor = nil
  b.mc_live_anchor = nil
  b.mc_first_cursor_id = nil

  if mark[1] then
    local line = vim.api.nvim_buf_get_lines(buf, mark[1], mark[1] + 1, false)[1] or ""
    vim.api.nvim_win_set_cursor(0, { mark[1] + 1, math.min(mark[2], #line) })
  end
end, { desc = "Undo (first multicursor position)" })
