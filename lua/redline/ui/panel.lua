local api = vim.api
local util = require('redline.ui.util')
local footer = require('redline.ui.panel_footer')
local M = {}
local ns = api.nvim_create_namespace('redline.panel')
for name, link in pairs({
    Title = 'Title',
    PanelDir = 'Directory',
    PanelMeta = 'Comment',
    PanelActive = 'CursorLine',
    PanelStatus = 'Special',
}) do
    api.nvim_set_hl(0, 'Redline' .. name, { link = link, default = true })
end

function M.setup(s)
    local l = s.layout
    vim.bo[l.panel_buf].modifiable = false
    vim.b[l.panel_buf].redline_panel = true
    local wo = vim.wo[l.panel_win]
    wo.number, wo.relativenumber, wo.signcolumn, wo.foldcolumn = false, false, 'no', '0'
    wo.cursorline, wo.wrap, wo.winbar = true, false, ''
    footer.watch(s)
    if not require('redline.config').get().keymaps.enabled then
        return
    end
    require('redline.command').apply_panel_keymaps(l.panel_buf)
    local function map(lhs, action, fn)
        vim.keymap.set('n', lhs, fn, { buffer = l.panel_buf, silent = true, desc = 'Redline panel: ' .. action })
    end
    local function collapse(case)
        local row = s.panel_rows and s.panel_rows[api.nvim_win_get_cursor(l.panel_win)[1]]
        if row and row.dir then
            s.folds = s.folds or {}
            s.folds[row.dir] = case
            M.render(s)
        end
    end
    map('h', 'Collapse', function()
        collapse(true)
    end)
    map('l', 'Expand', function()
        collapse(false)
    end)
    map('/', 'Filter', function()
        vim.ui.input({ prompt = 'Filter review paths: ', default = s.filter_path or '' }, function(value)
            if value then
                s.filter_path = value
                M.render(s)
            end
        end)
    end)
    map('v', 'Viewed', function()
        local i = M.file_at(s, api.nvim_win_get_cursor(l.panel_win)[1])
        if not i then
            return
        end
        s.viewed = s.viewed or {}
        local path = s.files[i].path
        s.viewed[path] = not s.viewed[path]
        M.render(s)
    end)
    map('u', 'Unresolved', function()
        s.only_unresolved = not s.only_unresolved
        M.render(s)
    end)
    map('d', 'Drafts', function()
        s.only_drafts = not s.only_drafts
        M.render(s)
    end)
    map('?', 'Help', function()
        local lines = {
            'Enter  Open file or toggle folder     h / l  Collapse / expand',
            '/  Search paths     m  CODEOWNERS     u  Unresolved',
            'd  Drafts     a  Clear filters     P  Overview     R  Refresh',
            'v  Toggle viewed     q  Hide     :Review help  All review shortcuts',
            '•  Drafts     ◇  Unresolved threads     ✓  Viewed',
        }
        require('redline.ui.overview').show(lines, {}, ' Changed files · keys ')
    end)
    map('a', 'Clear', function()
        s.filter_path, s.filter_owned, s.only_unresolved, s.only_drafts = nil, false, false, false
        M.render(s)
    end)
end

function M.file_at(s, lnum)
    local row = s.panel_rows and s.panel_rows[lnum]
    if not row then
        return
    end
    if row.dir then
        s.folds = s.folds or {}
        s.folds[row.dir] = not s.folds[row.dir]
        M.render(s)
        return
    end
    return row.index
end

local function tree()
    return { groups = {}, files = {} }
end

function M.render(s)
    local buf, win = s.layout.panel_buf, s.layout.panel_win
    if not buf or not api.nvim_buf_is_valid(buf) or not win or not api.nvim_win_is_valid(win) then
        return
    end
    local width = math.max(1, api.nvim_win_get_width(win) - 1)
    local active = s.active and s.active.shown and s.active.shown.entry.path
    local view = api.nvim_win_call(win, vim.fn.winsaveview)
    local indices, counts = require('redline.session').visible_indices(s)
    local root = tree()
    local added, removed, viewed, visible = 0, 0, 0, 0
    for _, i in ipairs(indices) do
        local e = s.files[i]
        local t, prefix, label = root, '', nil
        for part in e.path:gmatch('[^/]+') do
            if label then
                prefix = prefix .. label .. '/'
                t.groups[label] = t.groups[label] or tree()
                t = t.groups[label]
                t.dir = prefix
            end
            label = part
        end
        t.files[#t.files + 1] = { index = i, label = label or e.path }
        added, removed = added + e.additions, removed + e.deletions
        visible = visible + 1
        if s.viewed and s.viewed[e.path] then
            viewed = viewed + 1
        end
    end
    local lines = {
        util.truncate(' ' .. s.source.title, width),
        util.truncate((' %d/%d viewed · +%d −%d'):format(viewed, visible, added, removed), width),
        util.truncate(
            (s.only_drafts and '  • drafts' or '')
                .. (s.only_unresolved and '  ◇ open' or '')
                .. (s.filter_owned and '  mine' or '')
                .. (s.filter_path and s.filter_path ~= '' and '  /' .. s.filter_path or ''),
            width
        ),
    }
    local rowmap, styles = {}, { [1] = 'RedlineTitle', [2] = 'RedlinePanelMeta', [3] = 'RedlinePanelMeta' }
    local function emit(text, row, hl)
        lines[#lines + 1] = util.truncate(text:gsub('[\r\n\t]', ' '), width)
        rowmap[#lines], styles[#lines] = row, hl
    end
    local function visit(t, indent)
        local groups = vim.tbl_keys(t.groups)
        table.sort(groups)
        for _, name in ipairs(groups) do
            local group = t.groups[name]
            while #group.files == 0 and vim.tbl_count(group.groups) == 1 and not (s.folds and s.folds[group.dir]) do
                local child = next(group.groups)
                name, group = name .. '/' .. child, group.groups[child]
            end
            local closed = s.folds and s.folds[group.dir]
            emit(indent .. (closed and '▸ ' or '▾ ') .. name .. '/', { dir = group.dir }, 'RedlinePanelDir')
            if not closed then
                visit(group, indent .. '  ')
            end
        end
        for _, file in ipairs(t.files) do
            local e, count = s.files[file.index], counts[s.files[file.index].path]
            local badges = count
                    and ((count.draft > 0 and (' •' .. count.draft) or '') .. (count.unresolved > 0 and (' ◇' .. count.unresolved) or ''))
                or ''
            if s.viewed and s.viewed[e.path] then
                badges = badges .. ' ✓'
            end
            local prefix = indent .. (active == e.path and '▸' or ' ') .. e.status .. ' '
            local suffix = (' +%d −%d%s'):format(e.additions, e.deletions, badges)
            emit(
                prefix
                    .. util.truncate(file.label, math.max(1, width - vim.fn.strdisplaywidth(prefix .. suffix)))
                    .. suffix,
                { index = file.index },
                active == e.path and 'RedlinePanelActive' or nil
            )
        end
    end
    visit(root, '')
    if visible == 0 then
        emit(' No matches · a clears filters', nil, 'RedlinePanelMeta')
    end
    if s.sync_status then
        emit('', nil)
        emit(' ' .. s.sync_status, nil, 'RedlinePanelStatus')
    end
    s.panel_rows = rowmap
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for row, group in pairs(styles) do
        api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { line_hl_group = group })
    end
    view.lnum = math.min(view.lnum, #lines)
    api.nvim_win_call(win, function()
        vim.fn.winrestview(view)
    end)
    footer.render(s)
end

return M
