-- One animation clock for all GitHub operations. It never enters a window.
local M = {}
local active, next_id, frame = {}, 0, 0
local timer, win, buf, last_host
local frames = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' }
local priorities = { submit = 1, sync = 2, thread = 3, open = 4, refresh = 5, metadata = 6 }

local function close_chip()
    if win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
    end
    win, last_host = nil, nil
end

local function target()
    local tab = vim.api.nvim_get_current_tabpage()
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.w[w].redline_modal then
            return w
        end
    end
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.b[vim.api.nvim_win_get_buf(w)].redline_panel then
            return w
        end
    end
end

local function tick()
    local best, count = nil, 0
    for _, op in pairs(active) do
        count = count + 1
        if not best or op.priority < best.priority or (op.priority == best.priority and op.id < best.id) then
            best = op
        end
    end
    if not best then
        close_chip()
        return
    end
    frame = frame % #frames + 1
    local host = target()
    local available = host and vim.api.nvim_win_get_width(host) or math.max(1, vim.o.columns - 2)
    local message = frames[frame] .. ' ' .. best.label .. (count > 1 and (' +' .. (count - 1)) or '')
    message = require('redline.ui.util').truncate(message, available)
    local width = math.max(1, vim.fn.strdisplaywidth(message))
    local conf = host and { relative = 'win', win = host, row = 0, col = available - width }
        or { relative = 'editor', row = 0, col = math.max(0, vim.o.columns - width) }
    conf.width, conf.height, conf.focusable, conf.zindex = width, 1, false, 160
    local changed_tab = win
        and vim.api.nvim_win_is_valid(win)
        and vim.api.nvim_win_get_tabpage(win) ~= vim.api.nvim_get_current_tabpage()
    if win and (host ~= last_host or changed_tab) then
        close_chip()
    end
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
        buf = vim.api.nvim_create_buf(false, true)
    end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { message })
    if not win or not vim.api.nvim_win_is_valid(win) then
        conf.style = 'minimal'
        conf.noautocmd = true
        win = vim.api.nvim_open_win(buf, false, conf)
        last_host = host
    else
        vim.api.nvim_win_set_config(win, conf)
    end
end

function M.begin(kind, label)
    next_id = next_id + 1
    local id = next_id
    active[id] = { id = id, label = label or 'Loading GitHub', priority = priorities[kind] or priorities.open }
    if not timer then
        timer = vim.uv.new_timer()
        timer:start(0, 90, vim.schedule_wrap(tick))
    end
    return function()
        active[id] = nil
        if not next(active) and timer then
            timer:stop()
            timer:close()
            timer = nil
            close_chip()
        end
    end
end

function M.count()
    return vim.tbl_count(active)
end

return M
