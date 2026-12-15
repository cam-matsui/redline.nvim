-- Review status doubles as the decision point for paused reconciliation.
-- Edits in this preview are local until an explicit choice is confirmed.
local api = vim.api
local sync = require('redline.sync')
local overview = require('redline.ui.overview')
local M = {}

local function patch(s, path)
    require('redline.git').raw({
        '--literal-pathspecs',
        'diff',
        '--binary',
        '--no-ext-diff',
        '--no-textconv',
        '--no-color',
        s.pr.head_oid,
        '--',
        path,
    }, { cwd = s.root }, function(result)
        if s.closed or require('redline.session').current ~= s then
            return
        end
        if result.code ~= 0 or result.stdout == '' then
            vim.notify('redline: no tracked reviewer patch available for this file')
            return
        end
        local lines = vim.split(result.stdout:gsub('\n$', ''), '\n', { plain = true })
        local buf = overview.show(lines, {}, ' Reviewer patch · :write {path} to export ')
        vim.bo[buf].filetype = 'diff'
        vim.bo[buf].fileformat = 'unix'
    end)
end

local function label(p)
    if not p.line then
        return p.path
    end
    local first = p.start_line and p.start_line ~= p.line and (p.start_line .. '–') or ''
    return ('%s:%s%d'):format(p.path, first, p.line)
end

function M.open(s, edited)
    local w = s.writer
    local issue, generation = w.data.pause, w.generation
    local lines = sync.status(s)
    local proposed = issue and (edited or vim.deepcopy(issue.proposed))
    local rows = {}
    local function body(text, key)
        for _, line in ipairs(vim.split(text, '\n', { plain = true })) do
            lines[#lines + 1] = '  ' .. line
            rows[#lines] = key
        end
    end
    local function section(title, items, editable)
        vim.list_extend(lines, { '', title })
        if not next(items) then
            lines[#lines + 1] = '  (none)'
        end
        local keys = vim.tbl_keys(items)
        table.sort(keys)
        for _, key in ipairs(keys) do
            local p = items[key]
            lines[#lines + 1] = label(p)
            rows[#lines] = editable and key or nil
            body(p.body, rows[#lines])
        end
    end
    vim.list_extend(lines, { '', 'r  Reconcile     gx  Open PR     q  Decide later' })
    if issue then
        if next(w.data.saved) then
            lines[#lines + 1] = 'Newer save waiting. Reconcile before choosing.'
        else
            lines[#lines + 1] = 'g  Keep GitHub     p  Tracked file patch'
            if issue.allow_local then
                lines[#lines + 1] = 'l  Use local proposals     e  Edit selected explanation or comment'
            end
        end
        section('Previously tracked', issue.previous)
        if not issue.file then
            vim.list_extend(lines, { '', 'Current GitHub draft' })
            body(issue.remote and issue.remote.body or '(not present)')
        end
        section('Proposed after save', proposed, true)
    end
    for i, line in ipairs(lines) do
        lines[i] = line:gsub('[\r\n]', ' ')
    end
    local buf, win = overview.show(lines, {}, issue and ' Suggestion conflict ' or ' Draft synchronization ')
    local function map(lhs, callback)
        vim.keymap.set('n', lhs, callback, { buffer = buf, nowait = lhs ~= 'g', silent = true })
    end
    local function close()
        if api.nvim_win_is_valid(win) then
            api.nvim_win_close(win, false)
        end
    end
    map('gx', function()
        vim.ui.open(s.pr.url)
    end)
    map('r', function()
        close()
        sync.retry(s, function()
            if not s.closed and require('redline.session').current == s then
                M.open(s)
            end
        end)
    end)
    if not issue then
        return
    end
    map('p', function()
        patch(s, issue.path)
    end)
    if next(w.data.saved) then
        return
    end
    local function choose(choice, prompt)
        if vim.fn.confirm(prompt, '&Continue\n&Cancel', 2) ~= 1 then
            return
        end
        if sync.resolve(s, issue, generation, choice, proposed) then
            close()
            if s.source and s.source.threads then
                require('redline.session').reload_threads(s)
            end
        end
    end
    map('g', function()
        choose(
            'github',
            issue.file and 'Stop tracking generated drafts for this file? GitHub and local files stay unchanged.'
                or 'Keep the GitHub version and stop syncing this draft? Local files stay unchanged.'
        )
    end)
    if not issue.allow_local then
        return
    end
    map('l', function()
        choose(
            'local',
            'Sync the proposed set? Superseded owned drafts and explanations not shown in it may be removed.'
        )
    end)
    map('e', function()
        local p = proposed[rows[api.nvim_win_get_cursor(win)[1]]]
        if not p then
            return vim.notify('redline: select a proposed item first')
        end
        local initial = p.generated and (p.prose or '') or p.body
        require('redline.ui.input').open({
            title = p.generated and ' Edit explanation ' or ' Edit comment ',
            initial = vim.split(initial, '\n', { plain = true }),
            on_confirm = function(input)
                if
                    s.closed
                    or not api.nvim_win_is_valid(win)
                    or w.generation ~= generation
                    or w.data.pause ~= issue
                then
                    return
                end
                local text = table.concat(input, '\n')
                if p.generated then
                    p.prose = vim.trim(text) ~= '' and text or nil
                    p.body = (p.prose and (text .. '\n\n') or '') .. require('redline.suggestions').body(p.replacement)
                elseif vim.trim(text) ~= '' then
                    p.body = text
                end
                close()
                M.open(s, proposed)
            end,
        })
    end)
end

return M
