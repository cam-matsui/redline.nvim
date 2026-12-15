local M = {}

local function session()
    return require('redline.session')
end
local function need()
    local s = session().current
    if not s then
        vim.notify('redline: no active review', vim.log.levels.WARN)
    end
    return s
end

local function start_local(kind, ref)
    require('redline.git').root(function(root)
        if not root then
            return
        end
        local function begin(src)
            if src then
                session().start(src, root)
            end
        end
        if kind == 'branch' then
            require('redline.source.branch').create(ref, root, begin)
        else
            require('redline.source.worktree').create(root, begin)
        end
    end)
end

local function start_history(kind, ref)
    local git = require('redline.git')
    git.root(function(root)
        if not root then
            return
        end
        local function start(base, head, inclusive)
            require('redline.source.history').create(root, base, head, function(src, err)
                if src then
                    session().start(src, src.workspace.root)
                else
                    vim.notify('redline: ' .. tostring(err), vim.log.levels.ERROR)
                end
            end, inclusive)
        end
        if ref then
            if kind == 'commit' then
                start(ref)
                return
            end
            local a, b = ref:match('^([^%.].-)%.%.([^%.].*)$')
            if not a then
                vim.notify('redline: expected :Review range A..B')
                return
            end
            start(a, b)
            return
        end
        git.run({ 'log', '--first-parent', '-200', '--format=%H %s' }, { cwd = root }, function(entries)
            if not entries then
                return
            end
            local function pick(options, prompt, cb)
                vim.ui.select(options, {
                    prompt = prompt,
                    format_item = function(line)
                        return line:sub(1, 8) .. '  ' .. (line:match('^%S+ (.*)$') or '')
                    end,
                }, function(choice, index)
                    if choice then
                        cb(choice:match('^%S+'), index)
                    end
                end)
            end
            if kind == 'commit' then
                pick(entries, 'Review commit', function(oid)
                    start(oid)
                end)
                return
            end
            pick(entries, 'Last commit (inclusive)', function(tip, index)
                pick(vim.list_slice(entries, index), 'First commit (inclusive)', function(first)
                    start(first, tip, true)
                end)
            end)
        end)
    end)
end

local function comments()
    return require('redline.comments')
end
local function back()
    local s = need()
    if not s then
        return
    end
    session().goto_file(s.file_index)
end
local function files()
    local s = need()
    if s then
        require('redline.render.split').panel(s)
    end
end
local function split()
    local s = need()
    if s then
        require('redline.render.split').toggle(s)
    end
end

local subcommands = {
    branch = function(cmd)
        start_local('branch', cmd.fargs[2])
    end,
    commit = function(cmd)
        start_history('commit', cmd.fargs[2])
    end,
    range = function(cmd)
        start_history('range', cmd.fargs[2])
    end,
    pr = function(cmd)
        require('redline.source.pr').start(cmd.fargs[2])
    end,
    requests = function()
        require('redline.source.pr').requests()
    end,
    comment = function(cmd)
        if cmd.range > 0 then
            comments().add(cmd.line1, cmd.line2)
        else
            comments().add()
        end
    end,
    ['comment-file'] = function()
        comments().add(nil, nil, true)
    end,
    suggest = function(cmd)
        if cmd.range > 0 then
            comments().suggest(cmd.line1, cmd.line2)
        else
            vim.notify('redline: select a line range')
        end
    end,
    edit = function()
        comments().edit_at_cursor()
    end,
    delete = function()
        comments().delete_at_cursor()
    end,
    reply = function()
        comments().reply_at_cursor()
    end,
    resolve = function()
        comments().resolve_at_cursor()
    end,
    next = function()
        comments().jump(1)
    end,
    prev = function()
        comments().jump(-1)
    end,
    list = function()
        comments().pick()
    end,
    export = function(cmd)
        require('redline.export').export(cmd.fargs[2])
    end,
    ['export-patch'] = function()
        local s = need()
        if s then
            require('redline.patch').open(s)
        end
    end,
    submit = function()
        require('redline.gh').submit_review()
    end,
    refresh = function()
        session().refresh()
    end,
    files = files,
    back = back,
    split = split,
    overview = function()
        require('redline.ui.overview').open()
    end,
    ['toggle-threads'] = function()
        require('redline.ui.threads').toggle()
    end,
    mine = function()
        session().set_filter_owned(nil)
    end,
    close = function()
        session().stop()
    end,
    sync = function()
        local s = need()
        if s and s.pr then
            require('redline.sync').retry(s)
        end
    end,
    status = function()
        local s = need()
        if s and s.pr then
            require('redline.ui.conflict').open(s)
        end
    end,
    latest = function()
        local s = need()
        if s and s.pr then
            require('redline.latest').open(s)
        end
    end,
}

function M.dispatch(cmd)
    local sub = cmd.fargs[1]
    if not sub then
        start_local('worktree')
        return
    end
    if subcommands[sub] then
        subcommands[sub](cmd)
    else
        vim.notify('redline: unknown subcommand ' .. sub)
    end
end

function M.complete(arglead, cmdline)
    local before = cmdline:gsub('%S*$', '')
    if before:find('^%s*%S+%s+%S') then
        return {}
    end
    local names = vim.tbl_keys(subcommands)
    table.sort(names)
    return vim.tbl_filter(function(name)
        return vim.startswith(name, arglead)
    end, names)
end

local mapping = {
    { 'Comment', 'comment', 'comment' },
    { 'Edit', 'edit', 'edit' },
    { 'Delete', 'delete', 'delete' },
    { 'Reply', 'reply', 'reply' },
    { 'Resolve', 'resolve', 'resolve' },
    { 'NextComment', 'next', 'next_comment' },
    { 'PrevComment', 'prev', 'prev_comment' },
    { 'OpenFile', 'back', 'open_file' },
    { 'Export', 'export', 'export' },
    { 'Submit', 'submit', 'submit' },
    { 'Refresh', 'refresh', 'refresh' },
    { 'ToggleThreads', 'toggle-threads', 'toggle_threads' },
    { 'FilterOwned', 'mine', 'filter_owned' },
    { 'Overview', 'overview', 'overview' },
    { 'Close', 'close', 'close' },
    { 'Split', 'split', 'split' },
    { 'Files', 'files', 'files' },
    { 'Sync', 'sync', 'sync' },
}

function M.setup_plug()
    for _, spec in ipairs(mapping) do
        local plug, sub = spec[1], spec[2]
        vim.keymap.set('n', '<Plug>(Review' .. plug .. ')', function()
            if session().current then
                subcommands[sub]({ fargs = { sub }, range = 0 })
            end
        end, { silent = true, desc = '[review] ' .. sub })
    end
    vim.keymap.set('n', '<Plug>(ReviewNextFile)', function()
        session().next_file()
    end)
    vim.keymap.set('n', '<Plug>(ReviewPrevFile)', function()
        session().prev_file()
    end)
    vim.keymap.set(
        'x',
        '<Plug>(ReviewComment)',
        ':<C-u>lua require("redline.comments").add_visual()<CR>',
        { silent = true }
    )
    vim.keymap.set(
        'x',
        '<Plug>(ReviewSuggest)',
        ':<C-u>lua require("redline.comments").suggest_visual()<CR>',
        { silent = true }
    )
    M.install_defaults()
end

local installed = {}
function M.install_defaults()
    local keys = require('redline.config').get().keymaps
    for _, m in ipairs(installed) do
        local actual = vim.fn.maparg(m[2], m[1], false, true)
        if actual.rhs == m[3] and actual.buffer == 0 then
            pcall(vim.keymap.del, m[1], m[2])
        end
    end
    installed = {}
    if not keys.enabled then
        return
    end
    local function install(mode, key, name, desc)
        -- Prefix-only maps on normal source buffers. Legacy single-keystroke
        -- mappings can still be configured manually via the <Plug> targets.
        if not key or not key:lower():match('^<leader>') or vim.fn.maparg(key, mode) ~= '' then
            return
        end
        local rhs = '<Plug>(Review' .. name .. ')'
        vim.keymap.set(mode, key, rhs, { remap = true, silent = true, desc = '[review] ' .. desc })
        installed[#installed + 1] = { mode, key, rhs }
    end
    for _, spec in ipairs(mapping) do
        install('n', keys[spec[3]], spec[1], spec[2])
    end
    install('n', keys.next_file, 'NextFile', 'next matching file')
    install('n', keys.prev_file, 'PrevFile', 'previous matching file')
    install('x', keys.comment, 'Comment', 'comment on selected range')
    install('x', keys.suggest, 'Suggest', 'suggest a replacement')
end

function M.apply_panel_keymaps(buf)
    if not require('redline.config').get().keymaps.enabled then
        return
    end
    local function map(lhs, fn)
        vim.keymap.set('n', lhs, fn, { buffer = buf, silent = true, nowait = true })
    end
    map('<CR>', function()
        local s = session().current
        if not s then
            return
        end
        local index = require('redline.ui.panel').file_at(s, vim.api.nvim_win_get_cursor(0)[1])
        if index then
            session().goto_file(index)
        end
    end)
    map('q', function()
        vim.cmd.close()
    end)
    map('P', subcommands.overview)
    map('R', subcommands.refresh)
    map('m', subcommands.mine)
    map(']f', function()
        session().next_file()
    end)
    map('[f', function()
        session().prev_file()
    end)
end

return M
