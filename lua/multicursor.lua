if true then
  return
end

local mc_ns = vim.api.nvim_create_namespace("nvim.multicursor")

local function has_multicursor()
  return #vim.api.nvim_buf_get_extmarks(0, mc_ns, 0, -1, { limit = 1 }) > 0
end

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
  local pos = first_placed_cursor()
  if pos then
    local line = vim.api.nvim_buf_get_lines(0, pos.row, pos.row + 1, false)[1] or ""
    vim.api.nvim_buf_clear_namespace(0, mc_ns, 0, -1)
    vim.bo.follow = false
    vim.api.nvim_win_set_cursor(0, { pos.row + 1, math.min(pos.col, #line) })
    vim.cmd("normal! zv")
  else
    vim.bo.follow = false
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "n", false)
  end
end, { desc = "Clear multicursors" })
