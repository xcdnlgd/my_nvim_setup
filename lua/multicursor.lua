if false then
  return
end

local mc_ns = vim.api.nvim_create_namespace("nvim.multicursor")
-- 私有命名空间：用 extmark 跟踪“第一个多光标”的位置。
local undo_ns = vim.api.nvim_create_namespace("nvim.multicursor.undo")

vim.api.nvim_set_hl(0, "MCursor", { link = "Cursor" })

-- 每个 buffer 的添加方向：1 = 向下，2 = 向上，nil = 未知。
-- 用于实现 <M-C-j>/<M-C-k> 的反方向删除行为：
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

-- 第一个光标被编辑删掉时，退回现存最早的光标。
---@param buf integer
---@return { [1]: integer, [2]: integer }|nil
local function current_first_cursor(buf)
  local pos = first_cursor_pos(buf)
  if pos then
    return pos
  end

  local marks = vim.api.nvim_buf_get_extmarks(buf, mc_ns, 0, -1, {})
  if #marks == 0 then
    return nil
  end
  table.sort(marks, function(x, y)
    return x[1] < y[1]
  end)
  vim.b[buf].mc_first_cursor_id = marks[1][1]
  return { marks[1][2], marks[1][3] }
end

-- 开始一个新的多光标会话：清理上一次的状态，并在第一个光标的位置
-- 放一个左重力 live anchor。
local function begin_session(buf, row, col)
  direction[buf] = nil

  local b = vim.b[buf]
  if b.mc_undo_anchor then
    vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_undo_anchor)
  end
  if b.mc_live_anchor then
    vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_live_anchor)
  end
  if b.mc_origin_anchor then
    vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_origin_anchor)
  end
  b.mc_undo_anchor = nil
  b.mc_live_anchor = nil
  b.mc_origin_anchor = nil
  b.mc_origin_id = nil
  b.mc_first_cursor_id = nil

  -- 每次发生改动时，live anchor 会被提升为 undo anchor，
  -- 用于 Esc 退出多光标后定位 u。
  b.mc_live_anchor = vim.api.nvim_buf_set_extmark(buf, undo_ns, row, col, {
    right_gravity = false,
  })

  -- 记录本次会话第一个光标的位置。即使它后续被编辑删除，
  -- Esc 仍然应该回到这里。
  b.mc_origin_anchor = vim.api.nvim_buf_set_extmark(buf, undo_ns, row, col, {})
end

-- 添加一个多光标；如果是新会话，顺便记录第一个光标和 undo 跟踪点。
local function add_cursor_at(row, col)
  local buf = vim.api.nvim_get_current_buf()
  local new_session = not has_multicursor()
  if new_session then
    begin_session(buf, row, col)
  end

  local id = vim.api.nvim_buf_set_extmark(buf, mc_ns, row, col, {})
  if new_session then
    vim.b[buf].mc_first_cursor_id = id
    vim.b[buf].mc_origin_id = id
  end
  return id
end

-- 添加光标并移动，向下为 down=true。
-- 同方向是添加；反方向是移动并删除。
local function add_cursor_and_move(down, count)
  local buf = vim.api.nvim_get_current_buf()
  local dir = down and 1 or 2
  local new_session = not has_multicursor()

  if new_session then
    local row, col = vim.pos.cursor(0):to_extmark()
    begin_session(buf, row, col)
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
        if b.mc_origin_anchor then
          vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_origin_anchor)
        end
        b.mc_live_anchor = nil
        b.mc_origin_anchor = nil
        b.mc_origin_id = nil
        b.mc_first_cursor_id = nil
        break
      end
    end
  else
    direction[buf] = dir
    for i = 1, count do
      local id = add_cursor_here()
      if new_session and i == 1 then
        vim.b[buf].mc_first_cursor_id = id
        vim.b[buf].mc_origin_id = id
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
      -- 第一个 cursor 还在时，同步会话起点 anchor，避免它移动后
      -- 被编辑删除时 Esc 回到旧位置。
      local origin_id = b.mc_origin_id
      local origin = b.mc_origin_anchor
      if origin_id and origin then
        local origin_pos = vim.api.nvim_buf_get_extmark_by_id(buf, mc_ns, origin_id, {})
        if origin_pos[1] then
          vim.api.nvim_buf_set_extmark(buf, undo_ns, origin_pos[1], origin_pos[2], {
            id = origin,
            right_gravity = true,
          })
        end
      end

      local live = b.mc_live_anchor
      if not live then
        return
      end
      if #vim.api.nvim_buf_get_extmarks(buf, mc_ns, 0, -1, { limit = 1 }) == 0 then
        return
      end
      local pos = current_first_cursor(buf)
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

    -- 为下一次改动重建 live anchor。
    local pos = current_first_cursor(buf)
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

-- Esc 回到本次会话最初放置光标的位置。
-- 优先用第一个 cursor 的 extmark（跟随文本和移动）；它被编辑
-- 删除后，用 private origin anchor。
---@param buf integer
---@param b table
---@return { [1]: integer, [2]: integer }|nil
local function session_origin(buf, b)
  if b.mc_origin_id then
    local mark = vim.api.nvim_buf_get_extmark_by_id(buf, mc_ns, b.mc_origin_id, {})
    if mark[1] then
      return mark
    end
  end
  if b.mc_origin_anchor then
    local mark = vim.api.nvim_buf_get_extmark_by_id(buf, undo_ns, b.mc_origin_anchor, {})
    if mark[1] then
      return mark
    end
  end

  local first = first_placed_cursor()
  if first then
    return { first.row, first.col }
  end
  return nil
end

vim.keymap.set("n", "<Esc>", function()
  local buf = vim.api.nvim_get_current_buf()
  local b = vim.b[buf]
  local pos = has_multicursor() and session_origin(buf, b) or nil

  if pos then
    local row = math.min(pos[1], vim.api.nvim_buf_line_count(buf) - 1)
    local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""

    vim.api.nvim_buf_clear_namespace(buf, mc_ns, 0, -1)
    direction[buf] = nil
    vim.bo.follow = false

    -- undo anchor 由 CmdAtom 维护，保留给 u 使用。
    if b.mc_live_anchor then
      vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_live_anchor)
      b.mc_live_anchor = nil
    end
    if b.mc_origin_anchor then
      vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_origin_anchor)
      b.mc_origin_anchor = nil
    end
    b.mc_origin_id = nil
    b.mc_first_cursor_id = nil

    vim.api.nvim_win_set_cursor(0, { row + 1, math.min(pos[2], #line) })
    vim.cmd("normal! zv")
  else
    direction[buf] = nil
    vim.bo.follow = false

    -- 改动（例如 dd）把多光标全删了；undo anchor 已经记录好。
    if b.mc_live_anchor then
      vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_live_anchor)
      b.mc_live_anchor = nil
    end
    if b.mc_origin_anchor then
      vim.api.nvim_buf_del_extmark(buf, undo_ns, b.mc_origin_anchor)
      b.mc_origin_anchor = nil
    end
    b.mc_origin_id = nil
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

local function get_line(row)
  return vim.api.nvim_buf_get_lines(0, row, row + 1, false)[1] or ""
end

-- Vim regex 字面量：\V 下只有反斜杠需要转义。
local function literal_pattern(text)
  return "\\C\\V" .. vim.fn.escape(text, "\\")
end

-- 光标下的 token：
-- - keyword 字符 → 整个词（带词内偏移）
-- - 标点 → 单个字符
-- - 空白 → nil
local function token_at_cursor(line, col)
  if col >= #line then
    return nil
  end
  local ci = vim.fn.charidx(line, col)
  if ci < 0 then
    return nil
  end

  local function char_at(idx)
    return vim.fn.strcharpart(line, idx, 1)
  end

  local ch = char_at(ci)
  if ch == "" then
    return nil
  end

  if vim.fn.match(ch, "\\k") >= 0 then
    local n = vim.fn.strchars(line)
    local s = ci
    while s > 0 and vim.fn.match(char_at(s - 1), "\\k") >= 0 do
      s = s - 1
    end
    local e = ci
    while e + 1 < n and vim.fn.match(char_at(e + 1), "\\k") >= 0 do
      e = e + 1
    end
    return {
      text = vim.fn.strcharpart(line, s, e - s + 1),
      start_byte = vim.fn.byteidx(line, s),
      offset = ci - s,
      whole_word = true,
    }
  end

  if vim.fn.match(ch, "\\s") >= 0 then
    return nil
  end

  return {
    text = ch,
    start_byte = vim.fn.byteidx(line, ci),
    offset = 0,
    whole_word = false,
  }
end

-- Normal 模式：keyword 匹配整词；标点匹配单个字符。
-- 在当前位置留一个多光标，主光标跳到下一个匹配。
vim.keymap.set("n", "<C-n>", function()
  local cursor = vim.api.nvim_win_get_cursor(0)
  local row, col = cursor[1] - 1, cursor[2]
  local line = get_line(row)
  local token = token_at_cursor(line, col)
  if not token then
    return
  end

  local pattern
  if token.whole_word then
    pattern = "\\C\\V\\<" .. vim.fn.escape(token.text, "\\") .. "\\>"
  else
    pattern = literal_pattern(token.text)
  end

  local nxt = vim.fn.searchpos(pattern, "nw")
  if nxt[1] == 0 then
    return
  end
  local nrow, ncol = nxt[1] - 1, nxt[2] - 1
  if nrow == row and ncol == token.start_byte then
    return -- 只有当前这一个匹配
  end

  local target_col = ncol
  if token.whole_word then
    local nline = get_line(nrow)
    local n_start_char = vim.fn.charidx(nline, ncol)
    if n_start_char < 0 then
      return
    end
    target_col = vim.fn.byteidx(nline, n_start_char + token.offset)
  end

  add_cursor_at(row, col)
  vim.api.nvim_win_set_cursor(0, { nrow + 1, target_col })
  vim.bo.follow = true
end, { desc = "Add cursor and jump to next match" })

-- Visual 模式：在选区起点留一个多光标，匹配选区文本，
-- 主选区跳到下一个匹配。
vim.keymap.set("x", "<C-n>", function()
  local mode = vim.fn.mode()
  if mode ~= "v" then
    vim.notify("multicursor: only charwise Visual selection is supported", vim.log.levels.WARN)
    return
  end

  local vpos = vim.fn.getpos("v")
  local cpos = vim.fn.getcurpos()
  local l1, c1, l2, c2 = vpos[2], vpos[3], cpos[2], cpos[3]
  if l1 == 0 or l2 == 0 then
    return
  end
  if l1 ~= l2 then
    vim.notify("multicursor: selection must be single-line", vim.log.levels.WARN)
    return
  end

  local row = l1 - 1
  local line = get_line(row)
  local anchor_col = c1 - 1
  local cursor_col = c2 - 1
  local forward = cursor_col >= anchor_col
  local start_byte = math.min(anchor_col, cursor_col)
  local end_byte = math.min(math.max(anchor_col, cursor_col), #line - 1)
  if start_byte > end_byte then
    return
  end

  local start_char = vim.fn.charidx(line, start_byte)
  local end_char = vim.fn.charidx(line, end_byte)
  if start_char < 0 or end_char < 0 then
    return
  end
  local text = vim.fn.strcharpart(line, start_char, end_char - start_char + 1)
  if text == "" then
    return
  end
  local chars = vim.fn.strchars(text)

  local pattern = literal_pattern(text)
  local nxt = vim.fn.searchpos(pattern, "nw")
  if nxt[1] == 0 then
    return
  end
  local nrow, ncol = nxt[1] - 1, nxt[2] - 1
  if nrow == row and ncol == start_byte then
    return -- 只有当前这一个匹配
  end

  -- 保持方向：正向选区把 cursor 放在匹配左端，反向放在右端。
  local nline = get_line(nrow)
  local n_start_char = vim.fn.charidx(nline, ncol)
  if n_start_char < 0 then
    return
  end
  local target_col = forward and ncol or vim.fn.byteidx(nline, n_start_char + chars - 1)

  add_cursor_at(row, forward and start_byte or end_byte)

  local keys = "v"
  if chars > 1 then
    keys = keys .. (chars - 1) .. (forward and "l" or "h")
  end

  -- 一次性喂入 <Esc> + 移动 + 选区按键；这样退出/重新进入 visual
  -- 发生在同一批输入里，不会在中间插入一次重绘。
  local move = ("<Esc><Cmd>lua vim.api.nvim_win_set_cursor(0, {%d, %d})<CR>"):format(
    nrow + 1,
    target_col
  )
  vim.bo.follow = true

  -- 防止 <Esc> 到重新进入 visual 之间出现一帧 normal 模式。
  local lazyredraw = vim.o.lazyredraw
  vim.o.lazyredraw = true
  vim.api.nvim_feedkeys(vim.keycode(move) .. keys, "n", false)
  vim.schedule(function()
    vim.o.lazyredraw = lazyredraw
  end)
end, { desc = "Add cursor and jump to next selection match" })

-- 在 [line1, line2] 范围内查找 Vim 正则 pattern 的所有匹配。
-- matchbufline() 与 :g/ 使用同一套匹配语义，零宽匹配（^、$、\< 等）
-- 只返回真实位置，不会因为从偏移处继续搜索而重复。
-- 返回 { row, start_col, end_col }（0-based；end_col 为开区间）。
---@param buf integer
---@param line1 integer
---@param line2 integer
---@param pattern string
---@return { [1]: integer, [2]: integer, [3]: integer }[]
local function find_matches(buf, line1, line2, pattern)
  local matches = {}
  if pattern == "" then
    return matches
  end
  for _, m in ipairs(vim.fn.matchbufline(buf, pattern, line1, line2)) do
    matches[#matches + 1] = { m.lnum - 1, m.byteidx, m.byteidx + #m.text }
  end
  return matches
end

-- 高亮一个匹配。零宽匹配（start == end）用 inclusive 高亮一个字符，
-- 保证 ^、$ 之类的预览也能看见。
local function hl_match(buf, ns, row, start_col, end_col)
  vim.hl.range(buf, ns, "Substitute", { row, start_col }, { row, end_col }, {
    inclusive = end_col == start_col,
  })
end

-- :MCursor 的实时预览：把范围内的匹配高亮成 Substitute。
local function mcursor_preview(opts, preview_ns, preview_buf)
  local pattern = opts.args
  if pattern == "" then
    return 0
  end

  local buf = vim.api.nvim_get_current_buf()
  local ok, matches = pcall(find_matches, buf, opts.line1, opts.line2, pattern)
  if not ok or #matches == 0 then
    return 0
  end

  for _, m in ipairs(matches) do
    hl_match(buf, preview_ns, m[1], m[2], m[3])
  end

  -- inccommand=split 时把范围内的行放进预览窗口，并在预览里高亮。
  if preview_buf then
    local lines = vim.api.nvim_buf_get_lines(buf, opts.line1 - 1, opts.line2, false)
    vim.api.nvim_buf_set_lines(preview_buf, 0, -1, false, lines)
    local offset = opts.line1 - 1
    for _, m in ipairs(matches) do
      hl_match(preview_buf, preview_ns, m[1] - offset, m[2], m[3])
    end
  end

  return 2
end

-- :[range]MCursor {pattern}
-- 在每个匹配的开头放一个多光标，主光标停在第一个匹配处，并开启 follow。
vim.api.nvim_create_user_command("MCursor", function(opts)
  local pattern = opts.args
  if pattern == "" then
    return
  end

  local buf = vim.api.nvim_get_current_buf()
  local ok, matches = pcall(find_matches, buf, opts.line1, opts.line2, pattern)
  if not ok then
    vim.notify("MCursor: " .. tostring(matches), vim.log.levels.ERROR)
    return
  end
  if #matches == 0 then
    vim.notify("MCursor: no matches for " .. pattern, vim.log.levels.WARN)
    return
  end

  -- 结束上一次多光标会话，重新开始。
  vim.api.nvim_buf_clear_namespace(buf, mc_ns, 0, -1)
  direction[buf] = nil
  vim.bo.follow = false

  -- 第一个匹配会通过 add_cursor_at 建立新会话并成为第一个多光标。
  for _, m in ipairs(matches) do
    add_cursor_at(m[1], m[2])
  end

  -- 主光标停在第一个匹配处。
  vim.api.nvim_win_set_cursor(0, { matches[1][1] + 1, matches[1][2] })
  vim.bo.follow = true
end, {
  nargs = 1,
  range = "%",
  desc = "Add a multicursor at every match of a pattern",
  preview = mcursor_preview,
})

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

vim.keymap.set("n", "<leader>s", ":MCursor ", { desc = "Multicursor by pattern" })
vim.keymap.set("x", "<leader>s", ":'<,'>MCursor ", { desc = "Multicursor in selection" })
